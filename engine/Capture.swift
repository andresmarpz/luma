import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore

final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private static let deviceName = "Insta360 Link 2C"
    private static let maxWidth: Int32 = 3840
    private static let maxHeight: Int32 = 2160
    private static let preferredFPS = 30.0
    private static let restartDelays: [TimeInterval] = [5, 20, 60]

    private let sessionQueue = DispatchQueue(label: "com.luma.capture.session", qos: .userInitiated)
    private let frameQueue = DispatchQueue(label: "com.luma.capture.frames", qos: .userInitiated)
    private static let sessionQueueKey = DispatchSpecificKey<UInt8>()

    private let stateLock = NSLock()
    private var _onFrame: ((CVPixelBuffer, Double) -> Void)?
    private var _onStatus: ((String) -> Void)?
    private var frameOutput: AVCaptureVideoDataOutput?
    private var acceptsFrames = false
    private var lastFrameTimestamp: Double?
    private var measuredWidth = 0, measuredHeight = 0, intervals = 0
    private var intervalStart = 0.0, measuredFPS = 0.0

    var summary: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard lastFrameTimestamp != nil else { return "Waiting for video" }
        let fps = measuredFPS > 0 ? String(format: "%.1f fps", measuredFPS) : "measuring fps"
        let fallback = measuredWidth == 3840 && measuredHeight == 2160 ? "" : " (below 4K)"
        return "Link 2C  ·  \(measuredWidth) × \(measuredHeight)\(fallback)  ·  \(fps)  →  1920 × 1080 SDR"
    }

    // Accessed only on sessionQueue.
    private var desiredRunning = false
    private var permissionRequestInFlight = false
    private var activeSession: AVCaptureSession?
    private var activeOutput: AVCaptureVideoDataOutput?
    private var activeDevice: AVCaptureDevice?
    private var activeChoice: FormatChoice?
    private var lockedDevice: AVCaptureDevice?
    private var reassertTried = false
    private var restartCount = 0
    private var stayingLogged = false
    private var retryToken: UInt64 = 0

    var onFrame: ((CVPixelBuffer, Double) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onFrame
        }
        set {
            stateLock.lock()
            _onFrame = newValue
            stateLock.unlock()
        }
    }

    var onStatus: ((String) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onStatus
        }
        set {
            stateLock.lock()
            _onStatus = newValue
            stateLock.unlock()
        }
    }

    override init() {
        super.init()
        sessionQueue.setSpecific(key: Self.sessionQueueKey, value: 1)
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(deviceDisconnected(_:)),
            name: AVCaptureDevice.wasDisconnectedNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(deviceConnected(_:)),
            name: AVCaptureDevice.wasConnectedNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(sessionRuntimeError(_:)),
            name: AVCaptureSession.runtimeErrorNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if DispatchQueue.getSpecific(key: Self.sessionQueueKey) != nil {
            teardownInternal()
        } else {
            sessionQueue.sync {
                teardownInternal()
            }
        }
    }

    func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.desiredRunning = true
            self.restartCount = 0
            self.stayingLogged = false
            self.ensureRunning()
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let wasActive = self.desiredRunning || self.activeSession != nil
            self.desiredRunning = false
            self.cancelRetry()
            self.teardownInternal()
            if wasActive {
                self.emit("Insta360 Link 2C stopped")
            }
        }
    }

    // MARK: - Frame output

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        var timestamp = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        if !timestamp.isFinite {
            timestamp = CACurrentMediaTime()
        }

        stateLock.lock()
        guard acceptsFrames, let currentOutput = frameOutput, currentOutput === output else {
            stateLock.unlock()
            return
        }
        if let last = lastFrameTimestamp, timestamp <= last {
            stateLock.unlock()
            return
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if lastFrameTimestamp == nil || width != measuredWidth || height != measuredHeight {
            measuredWidth = width
            measuredHeight = height
            intervalStart = timestamp
            intervals = 0
            measuredFPS = 0
        } else {
            intervals += 1
            let elapsed = timestamp - intervalStart
            if elapsed >= 1 {
                measuredFPS = Double(intervals) / elapsed
                intervals = 0
                intervalStart = timestamp
            }
        }
        lastFrameTimestamp = timestamp
        let callback = _onFrame
        stateLock.unlock()

        callback?(pixelBuffer, timestamp)
    }

    // MARK: - Session queue

    private func ensureRunning() {
        guard desiredRunning else { return }

        if let session = activeSession {
            if session.isRunning { return }
            teardownInternal()
        }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startCapture()
        case .notDetermined:
            guard !permissionRequestInFlight else { return }
            permissionRequestInFlight = true
            emit("Requesting camera permission")
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                self.sessionQueue.async {
                    self.permissionRequestInFlight = false
                    guard self.desiredRunning else { return }
                    if granted {
                        self.ensureRunning()
                    } else {
                        self.emit("Camera permission denied. Enable access in System Settings > Privacy & Security > Camera.")
                    }
                }
            }
        case .denied:
            emit("Camera permission denied. Enable access in System Settings > Privacy & Security > Camera.")
        case .restricted:
            emit("Camera access is restricted on this device.")
        @unknown default:
            emit("Camera access is unavailable.")
        }
    }

    private func startCapture() {
        guard desiredRunning else { return }
        if let session = activeSession, session.isRunning { return }

        guard let device = findTargetDevice() else {
            emit("Insta360 Link 2C not connected")
            return
        }
        guard let choice = Self.selectFormat(for: device) else {
            emit("Insta360 Link 2C has no 16:9 format at or under 3840x2160 supporting 30 fps")
            return
        }

        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            emit("Failed to open Insta360 Link 2C: \(error.localizedDescription)")
            return
        }

        session.beginConfiguration()

        guard session.canAddInput(input) else {
            session.commitConfiguration()
            emit("Failed to configure Insta360 Link 2C: cannot add input")
            return
        }
        session.addInput(input)
        if choice.width == 3840, session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
        }

        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            emit("Failed to configure Insta360 Link 2C: cannot add output")
            return
        }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: frameQueue)

        do {
            try configureDevice(device, choice: choice)
            session.commitConfiguration()
        } catch {
            session.commitConfiguration()
            output.setSampleBufferDelegate(nil, queue: nil)
            emit("Failed to configure Insta360 Link 2C: \(error.localizedDescription)")
            return
        }

        activeSession = session
        activeOutput = output
        activeDevice = device
        activeChoice = choice
        reassertTried = false
        stateLock.lock()
        frameOutput = output
        acceptsFrames = false
        lastFrameTimestamp = nil
        stateLock.unlock()

        session.startRunning()
        lockedDevice?.activeFormat = choice.format

        guard desiredRunning, session.isRunning else {
            teardownInternal()
            if desiredRunning {
                emit("Failed to start Insta360 Link 2C")
            }
            return
        }

        stateLock.lock()
        acceptsFrames = true
        stateLock.unlock()

        emit("Insta360 Link 2C ready: requesting \(choice.width)x\(choice.height) at 30 fps")
        if !stayingLogged {
            scheduleWatchdog(after: 4.0)
        }
    }

    private func teardownInternal() {
        cancelRetry()
        stateLock.lock()
        acceptsFrames = false
        frameOutput = nil
        lastFrameTimestamp = nil
        stateLock.unlock()

        if let output = activeOutput {
            output.setSampleBufferDelegate(nil, queue: nil)
        }
        if let session = activeSession {
            if session.isRunning {
                session.stopRunning()
            }
            session.beginConfiguration()
            for output in session.outputs {
                session.removeOutput(output)
            }
            for input in session.inputs {
                session.removeInput(input)
            }
            session.commitConfiguration()
        }

        if let device = lockedDevice {
            device.unlockForConfiguration()
            lockedDevice = nil
        }

        activeSession = nil
        activeOutput = nil
        activeDevice = nil
        activeChoice = nil
        reassertTried = false
    }

    private func cancelRetry() {
        retryToken &+= 1
    }

    private func scheduleRetry(after delay: TimeInterval) {
        guard desiredRunning else { return }
        cancelRetry()
        let token = retryToken
        sessionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, token == self.retryToken, self.desiredRunning, self.activeSession == nil else { return }
            self.ensureRunning()
        }
    }

    private func scheduleWatchdog(after delay: TimeInterval) {
        guard desiredRunning else { return }
        cancelRetry()
        let token = retryToken
        sessionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, token == self.retryToken, self.desiredRunning, self.activeSession != nil else { return }
            self.checkCapture()
        }
    }

    private func checkCapture() {
        guard let choice = activeChoice, let device = activeDevice else { return }
        stateLock.lock()
        let width = measuredWidth, height = measuredHeight, fps = measuredFPS
        stateLock.unlock()

        guard width < choice.width || height < choice.height || fps < 27 else {
            reassertTried = false
            restartCount = 0
            stayingLogged = false
            return
        }

        let active = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let minDuration = device.activeVideoMinFrameDuration.seconds
        let activeFPS = minDuration > 0 ? 1 / minDuration : 0
        Diagnostics.write("capture: got \(width)x\(height) at \(String(format: "%.1f", fps)) fps, wanted \(choice.width)x\(choice.height) at 30; active format \(active.width)x\(active.height) at \(String(format: "%.1f", activeFPS)) fps, in use by another app: \(device.isInUseByAnotherApplication)")

        if !reassertTried {
            reassertTried = true
            lockedDevice?.activeFormat = choice.format
            scheduleWatchdog(after: 3.0)
            return
        }

        guard restartCount < Self.restartDelays.count else {
            if !stayingLogged {
                stayingLogged = true
                Diagnostics.write("capture: staying at \(width)x\(height)")
            }
            return
        }

        let delay = Self.restartDelays[restartCount]
        restartCount += 1
        teardownInternal()
        scheduleRetry(after: delay)
    }

    // MARK: - Device and format selection

    private func findTargetDevice() -> AVCaptureDevice? {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external],
            mediaType: .video,
            position: .unspecified
        )
        return session.devices.first { Self.isTargetDevice($0) }
    }

    private static func isTargetDevice(_ device: AVCaptureDevice) -> Bool {
        guard device.deviceType == .external else { return false }
        guard device.isConnected else { return false }
        let name = device.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.compare(deviceName, options: [.caseInsensitive]) == .orderedSame else { return false }
        return device.modelID == "UVC Camera VendorID_11802 ProductID_19459"
    }

    private struct FormatChoice {
        let format: AVCaptureDevice.Format
        let width: Int32
        let height: Int32
    }

    private static func selectFormat(for device: AVCaptureDevice) -> FormatChoice? {
        var best: FormatChoice?

        for format in device.formats {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dimensions.width > 0, dimensions.height > 0 else { continue }
            guard Int(dimensions.width) * 9 == Int(dimensions.height) * 16 else { continue }
            guard dimensions.width <= maxWidth, dimensions.height <= maxHeight else { continue }
            guard supportsPreferredFPS(format) else { continue }

            let candidate = FormatChoice(
                format: format,
                width: dimensions.width,
                height: dimensions.height
            )
            if let current = best {
                if isBetter(candidate, than: current) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        return best
    }

    private static func supportsPreferredFPS(_ format: AVCaptureDevice.Format) -> Bool {
        for range in format.videoSupportedFrameRateRanges {
            if range.minFrameRate <= preferredFPS + 0.001 && range.maxFrameRate >= preferredFPS - 0.001 {
                return true
            }
        }
        return false
    }

    private static func formatRank(width: Int32, height: Int32) -> Int {
        if width == 3840 && height == 2160 { return 0 }
        if width == 1920 && height == 1080 { return 1 }
        return 2
    }

    private static func isBetter(_ lhs: FormatChoice, than rhs: FormatChoice) -> Bool {
        let lhsRank = formatRank(width: lhs.width, height: lhs.height)
        let rhsRank = formatRank(width: rhs.width, height: rhs.height)
        if lhsRank != rhsRank {
            return lhsRank < rhsRank
        }
        let lhsArea = Int(lhs.width) * Int(lhs.height)
        let rhsArea = Int(rhs.width) * Int(rhs.height)
        if lhsArea != rhsArea { return lhsArea > rhsArea }
        // Prefer 4:2:2 over 4:2:0 when the driver offers both at the same cadence.
        return lhs.format.formatDescription.mediaSubType.rawValue == kCVPixelFormatType_422YpCbCr8 &&
               rhs.format.formatDescription.mediaSubType.rawValue != kCVPixelFormatType_422YpCbCr8
    }

    private func configureDevice(_ device: AVCaptureDevice, choice: FormatChoice) throws {
        try device.lockForConfiguration()
        // Keep the lock while the session runs so other apps cannot change the format.
        lockedDevice = device
        // The Link's discrete 30 fps interval differs from 1/30. Let the driver negotiate it.
        device.activeFormat = choice.format
    }

    // MARK: - Notifications

    @objc private func deviceDisconnected(_ notification: Notification) {
        guard let device = notification.object as? AVCaptureDevice else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let current = self.activeDevice, current.uniqueID == device.uniqueID else { return }
            self.cancelRetry()
            self.teardownInternal()
            if self.desiredRunning {
                self.emit("Insta360 Link 2C disconnected; waiting for reconnect")
            }
        }
    }

    @objc private func deviceConnected(_ notification: Notification) {
        guard let device = notification.object as? AVCaptureDevice else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.desiredRunning, Self.isTargetDevice(device), self.activeSession == nil else { return }
            self.ensureRunning()
        }
    }

    @objc private func sessionRuntimeError(_ notification: Notification) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let session = notification.object as? AVCaptureSession, session === self.activeSession else { return }
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
            let detail = error?.localizedDescription ?? "unknown error"
            self.teardownInternal()
            guard self.desiredRunning else { return }
            self.emit("Insta360 Link 2C capture error: \(detail); retrying")
            self.scheduleRetry(after: 1.0)
        }
    }

    // MARK: - Status

    private func emit(_ message: String) {
        stateLock.lock()
        let callback = _onStatus
        stateLock.unlock()
        callback?(message)
    }
}
