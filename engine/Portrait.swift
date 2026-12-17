import CoreImage
import Vision

// Keep at most one Vision job in flight so a slow mask never delays a video frame.
final class Portrait {
    private let queue = DispatchQueue(label: "Luma.portrait", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var latest: (image: CIImage, buffer: CVPixelBuffer, time: Double)?
    private var lastError = -Double.infinity
    private let request: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()

    func mask(for pixel: CVPixelBuffer, live: Bool, maxAge: Double = 0.12)
        -> (image: CIImage, buffer: CVPixelBuffer, age: Double)?
    {
        if !live { return queue.sync { detect(pixel) }.map { ($0.image, $0.buffer, 0) } }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        if !busy {
            busy = true
            queue.async {
                let mask = autoreleasepool { self.detect(pixel) }
                self.lock.lock()
                self.latest = mask.map { ($0.image, $0.buffer, now) }
                self.busy = false
                self.lock.unlock()
            }
        }
        guard let latest, now - latest.time < maxAge else { return nil }
        return (latest.image, latest.buffer, now - latest.time)
    }

    private func detect(_ pixel: CVPixelBuffer) -> (image: CIImage, buffer: CVPixelBuffer)? {
        do {
            try VNImageRequestHandler(cvPixelBuffer: pixel, orientation: .up).perform([request])
            guard let buffer = request.results?.first?.pixelBuffer,
                CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            var hits = 0
            for y in stride(from: 0, to: h, by: 8) {
                for x in stride(from: 0, to: w, by: 8) where bytes[y * row + x] > 180 { hits += 1 }
            }
            guard hits > w * h / 6400 else { return nil }
            return (CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]), buffer)
        } catch {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastError > 30 {
                Diagnostics.write("portrait unavailable: \(error.localizedDescription)")
                lastError = now
            }
            return nil
        }
    }

    func composite(_ pixel: CVPixelBuffer, mask: CIImage, amount: Double) -> CIImage {
        let image = CIImage(cvPixelBuffer: pixel, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        let bounds = image.extent
        let radius = amount * 0.14
        let matte = mask.transformed(by: .init(scaleX: bounds.width / mask.extent.width,
                                                y: bounds.height / mask.extent.height))
            .clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: min(5, radius * 0.65)])
            .applyingGaussianBlur(sigma: 2.5)
            .cropped(to: bounds)
        let soft = image.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: bounds)
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: soft, kCIInputMaskImageKey: matte
        ])
    }
}