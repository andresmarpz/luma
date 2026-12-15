import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import Vision

struct Reading {
    var ev: Double = 0
    var balance: Double = 0
    var clipping: Double = 0
    var luma: Double = 0
    var face: CGRect? = nil
}

final class Meter {
    private let queue = DispatchQueue(label: "Luma.Meter", qos: .userInitiated)

    private let gridColumns = 128
    private let gridRows = 72
    private let cheekColumns = 9
    private let cheekRows = 9
    private let fallbackFace = CGRect(x: 0.35, y: 0.26, width: 0.30, height: 0.48)
    private let faceInterval = 0.35
    private let faceGrace = 1.0
    private let faceTau = 0.16

    private let attackTau = 0.08
    private let releaseTau = 0.20
    private let fastTau = 0.04
    private let evLargeStep = 0.16
    private let balanceLargeStep = 0.25
    private let lumaLargeStep = 0.12
    private let clippingLargeStep = 0.08

    private static let midtoneLinear = srgbToLinear(0.55)
    private static let sceneLinear = srgbToLinear(0.62)
    private static let highlightLinear = srgbToLinear(0.94)
    private static let minLinear = 1e-4

    private let minEV = -1.35
    private let maxEV = 1.15
    private let maxBalance = 0.34
    private let clipLevel: UInt8 = 250

    private var lastTime: Double?
    private var hasState = false
    private var smoothedEV = 0.0
    private var sceneSlow = 0.0
    private var faceSlow = 0.0
    private let evDeadband = 0.08
    private var smoothedBalance = 0.0
    private var smoothedClipping = 0.0
    private var smoothedLuma = 0.0
    private var lastReading = Reading()

    private var faceRect: CGRect?
    private var faceLastSeen: Double?
    private var faceLastUpdate: Double?
    private var lastFaceAttempt: Double?
    private var previousActiveFace: CGRect?
    private var balanceSettleUntil: Double = -.infinity

    init() {}

    func measure(_ pixel: CVPixelBuffer, time: Double) -> Reading {
        queue.sync {
            autoreleasepool {
                self.process(pixel, time: time)
            }
        }
    }

    private func process(_ pixel: CVPixelBuffer, time: Double) -> Reading {
        guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA else {
            return lastReading
        }
        let width = CVPixelBufferGetWidth(pixel)
        let height = CVPixelBufferGetHeight(pixel)
        guard width > 0, height > 0 else { return lastReading }

        let shouldDetect = lastFaceAttempt.map { time - $0 >= faceInterval } ?? true
        if shouldDetect {
            var faceInput: CVPixelBuffer?
            if CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess {
                if let base = CVPixelBufferGetBaseAddress(pixel) {
                    let rowBytes = CVPixelBufferGetBytesPerRow(pixel)
                    if rowBytes >= width * 4 {
                        faceInput = downscaledFaceBuffer(
                            pixel, base: base, width: width, height: height, rowBytes: rowBytes)
                    }
                }
                CVPixelBufferUnlockBaseAddress(pixel, .readOnly)
            }
            lastFaceAttempt = time
            let detected = detectFace(in: faceInput ?? pixel)
            updateFace(detected, time: time)
        }
        if let seen = faceLastSeen, time - seen > faceGrace {
            faceRect = nil
        }

        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess,
            let base = CVPixelBufferGetBaseAddress(pixel)
        else {
            return lastReading
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixel)
        guard rowBytes >= width * 4 else {
            CVPixelBufferUnlockBaseAddress(pixel, .readOnly)
            return lastReading
        }

        let bytes = UnsafePointer(base.assumingMemoryBound(to: UInt8.self))
        let stats = sampleRegion(
            bytes, width: width, height: height, rowBytes: rowBytes, region: faceRect ?? fallbackFace)
        let activeFace = faceRect
        let roi = activeFace ?? fallbackFace
        let cheeks = cheekRects(for: roi)
        let leftLuma = robustLuma(in: cheeks.left, bytes: bytes, width: width, height: height, rowBytes: rowBytes)
        let rightLuma = robustLuma(
            in: cheeks.right, bytes: bytes, width: width, height: height, rowBytes: rowBytes)
        CVPixelBufferUnlockBaseAddress(pixel, .readOnly)

        let center =
            activeFace == nil ? stats.median : 0.65 * min(leftLuma, rightLuma) + 0.35 * max(leftLuma, rightLuma)
        let scene = sampleRegion(bytes, width: width, height: height, rowBytes: rowBytes,
            region: CGRect(x: 0, y: 0, width: 1, height: 1))
        let faceEV = exposureTarget(median: center, p97: stats.p97)
        // Upper quartile tracks walls and windows, not dark clothes or chairs.
        let sceneEV = clamp(log2(Meter.sceneLinear / max(Meter.srgbToLinear(scene.p75), Meter.minLinear)), minEV, maxEV)
        // Weight the room so the face does not look key-lit. Keep the face within 0.3 EV of its own target.
        let dtFace = lastTime.map { max(0.0, time - $0) } ?? 0.0
        // Brighten fast only for a scene-wide change, such as a cloud. Expressions move the face alone.
        // Darken fast whenever the face gets much brighter, to protect highlights.
        let sceneMoved = hasState && abs(sceneEV - sceneSlow) > 0.2
        faceSlow = hasState ? faceSlow + (faceEV - faceSlow) * (1 - exp(-dtFace / (sceneMoved || faceEV < faceSlow - 0.12 ? 0.04 : 2.0))) : faceEV
        let targetEV = clamp(0.65 * faceSlow + 0.35 * sceneEV, faceSlow - 0.3, min(faceSlow + 0.3, maxEV))
        let targetBalance = activeFace == nil ? 0 : balanceTarget(left: leftLuma, right: rightLuma)
        let targetClipping = stats.clipping
        let targetLuma = center

        let faceChanged = activeFaceChanged(activeFace)
        if faceChanged {
            balanceSettleUntil = time + 0.5
        }
        let settlingBalance = time < balanceSettleUntil
        let dt = lastTime.map { max(0.0, time - $0) } ?? 0.0

        if !hasState {
            smoothedEV = targetEV
            sceneSlow = sceneEV
            smoothedBalance = targetBalance
            smoothedClipping = targetClipping
            smoothedLuma = targetLuma
            hasState = true
        } else if dt > 0 {
            sceneSlow += (sceneEV - sceneSlow) * (1 - exp(-dt / 3.0))
            let fast = sceneMoved || targetEV < smoothedEV - evLargeStep
            if fast || abs(targetEV - smoothedEV) > evDeadband {
                smoothedEV = smooth(
                    smoothedEV, targetEV, dt: dt,
                    attack: targetEV < smoothedEV, largeStep: evLargeStep, fastAllowed: fast,
                    minimumTau: fast ? 0 : 0.45
                )
            }
            smoothedBalance = smooth(
                smoothedBalance, targetBalance, dt: dt,
                attack: abs(targetBalance) > abs(smoothedBalance),
                largeStep: balanceLargeStep, fastAllowed: !settlingBalance,
                minimumTau: settlingBalance ? releaseTau : 0.0
            )
            smoothedLuma = smooth(
                smoothedLuma, targetLuma, dt: dt,
                attack: targetLuma < smoothedLuma, largeStep: lumaLargeStep
            )
            smoothedClipping = smooth(
                smoothedClipping, targetClipping, dt: dt,
                attack: targetClipping > smoothedClipping, largeStep: clippingLargeStep
            )
        }
        lastTime = time

        let reading = Reading(
            ev: smoothedEV,
            balance: smoothedBalance,
            clipping: min(max(smoothedClipping, 0.0), 1.0),
            luma: min(max(smoothedLuma, 0.0), 1.0),
            face: faceRect
        )
        lastReading = reading
        return reading
    }

    private static func srgbToLinear(_ value: Double) -> Double {
        let v = min(max(value, 0.0), 1.0)
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    private func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        min(max(value, low), high)
    }

    private func exposureTarget(median: Double, p97: Double) -> Double {
        let midLinear = max(Meter.srgbToLinear(median), Meter.minLinear)
        let highLinear = max(Meter.srgbToLinear(p97), Meter.minLinear)
        let midEV = log2(Meter.midtoneLinear / midLinear)
        let highEV = log2(Meter.highlightLinear / highLinear)
        return clamp(min(midEV, highEV), minEV, maxEV)
    }

    private func balanceTarget(left: Double, right: Double) -> Double {
        let leftLinear = max(Meter.srgbToLinear(left), Meter.minLinear)
        let rightLinear = max(Meter.srgbToLinear(right), Meter.minLinear)
        return clamp(0.38 * log2(rightLinear / leftLinear), -maxBalance, maxBalance)
    }

    private func smooth(
        _ current: Double,
        _ target: Double,
        dt: Double,
        attack: Bool,
        largeStep: Double,
        fastAllowed: Bool = true,
        minimumTau: Double = 0.0
    ) -> Double {
        let delta = target - current
        guard dt > 0, abs(delta) > 1e-12 else { return current }
        var tau = fastAllowed && abs(delta) > largeStep ? fastTau : (attack ? attackTau : releaseTau)
        if minimumTau > 0 {
            tau = max(tau, minimumTau)
        }
        let alpha = 1.0 - exp(-dt / tau)
        return current + delta * alpha
    }

    private func sampleRegion(
        _ bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        rowBytes: Int, region: CGRect
    ) -> (median: Double, p75: Double, p97: Double, clipping: Double) {
        let nx = min(gridColumns, width)
        let ny = min(gridRows, height)
        var samples = [Double]()
        samples.reserveCapacity(nx * ny)
        var clipped = 0
        let inverse = 1.0 / 255.0
        let clip = clipLevel

        for row in 0..<ny {
            let fy = 0.18 + 0.64 * (Double(row) + 0.5) / Double(ny)
            let py = min(height - 1, max(0, Int((1 - region.minY - fy * region.height) * Double(height))))
            let rowOffset = py * rowBytes
            for col in 0..<nx {
                let fx = 0.14 + 0.72 * (Double(col) + 0.5) / Double(nx)
                let px = min(width - 1, max(0, Int((region.minX + fx * region.width) * Double(width))))
                let offset = rowOffset + px * 4
                let b = bytes[offset]
                let g = bytes[offset + 1]
                let r = bytes[offset + 2]
                if r >= clip || g >= clip || b >= clip {
                    clipped += 1
                }
                let luma = (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) * inverse
                samples.append(luma)
            }
        }

        samples.sort()
        let median = percentile(samples, 0.50)
        let p97 = percentile(samples, 0.97)
        let clipping = samples.isEmpty ? 0.0 : Double(clipped) / Double(samples.count)
        return (median, percentile(samples, 0.75), p97, clipping)
    }

    private func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let position = fraction * Double(sorted.count - 1)
        let low = Int(position)
        let high = min(low + 1, sorted.count - 1)
        let weight = position - Double(low)
        return sorted[low] + (sorted[high] - sorted[low]) * weight
    }

    private func cheekRects(for face: CGRect) -> (left: CGRect, right: CGRect) {
        let w = face.width
        let h = face.height
        let left = CGRect(
            x: face.minX + w * 0.24,
            y: face.minY + h * 0.42,
            width: w * 0.19,
            height: h * 0.24
        )
        let right = CGRect(
            x: face.minX + w * 0.57,
            y: face.minY + h * 0.42,
            width: w * 0.19,
            height: h * 0.24
        )
        return (left, right)
    }

    private func robustLuma(
        in rect: CGRect,
        bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        rowBytes: Int
    ) -> Double {
        let minX = clamp(Double(rect.minX), 0.0, 1.0)
        let maxX = clamp(Double(rect.maxX), 0.0, 1.0)
        let minY = clamp(Double(rect.minY), 0.0, 1.0)
        let maxY = clamp(Double(rect.maxY), 0.0, 1.0)
        guard maxX > minX, maxY > minY else { return 0.0 }

        let nx = cheekColumns
        let ny = cheekRows
        var samples = [Double]()
        samples.reserveCapacity(nx * ny)
        let inverse = 1.0 / 255.0

        for row in 0..<ny {
            let ciY = minY + (Double(row) + 0.5) / Double(ny) * (maxY - minY)
            let py = min(height - 1, max(0, Int((1.0 - ciY) * Double(height))))
            let rowOffset = py * rowBytes
            for col in 0..<nx {
                let ciX = minX + (Double(col) + 0.5) / Double(nx) * (maxX - minX)
                let px = min(width - 1, max(0, Int(ciX * Double(width))))
                let offset = rowOffset + px * 4
                let b = bytes[offset]
                let g = bytes[offset + 1]
                let r = bytes[offset + 2]
                samples.append((0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) * inverse)
            }
        }

        // Skin sits above beard and shadow pixels, which a smile pushes into the patch.
        samples.sort()
        let low = samples.count * 45 / 100
        let high = max(low + 1, samples.count * 90 / 100)
        var sum = 0.0
        for index in low..<high {
            sum += samples[index]
        }
        return sum / Double(high - low)
    }

    private func activeFaceChanged(_ activeFace: CGRect?) -> Bool {
        defer { previousActiveFace = activeFace }
        guard let previous = previousActiveFace, let current = activeFace else {
            return (previousActiveFace != nil) != (activeFace != nil)
        }
        let dx = Double(current.midX - previous.midX)
        let dy = Double(current.midY - previous.midY)
        let shift = sqrt(dx * dx + dy * dy)
        let previousArea = max(Double(previous.width * previous.height), 1e-6)
        let currentArea = max(Double(current.width * current.height), 1e-6)
        let ratio = max(previousArea / currentArea, currentArea / previousArea)
        return shift > 0.08 || ratio > 1.35
    }

    private func updateFace(_ detected: CGRect?, time: Double) {
        guard let detected else { return }
        if let previous = faceRect, let updated = faceLastUpdate {
            let elapsed = max(0.0, time - updated)
            let alpha = clamp(1.0 - exp(-elapsed / faceTau), 0.0, 1.0)
            let t = CGFloat(alpha)
            faceRect = CGRect(
                x: previous.minX + (detected.minX - previous.minX) * t,
                y: previous.minY + (detected.minY - previous.minY) * t,
                width: previous.width + (detected.width - previous.width) * t,
                height: previous.height + (detected.height - previous.height) * t
            )
        } else {
            faceRect = detected
        }
        faceLastSeen = time
        faceLastUpdate = time
    }

    private func detectFace(in pixel: CVPixelBuffer) -> CGRect? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixel, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observations = request.results, !observations.isEmpty else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        var best: CGRect?
        var bestScore = 0.0
        for observation in observations {
            let box = observation.boundingBox.intersection(bounds)
            guard !box.isNull, !box.isEmpty, box.width >= 0.04, box.height >= 0.04 else { continue }
            let area = Double(box.width * box.height)
            let dx = Double(box.midX - 0.5)
            let dy = Double(box.midY - 0.5)
            let score = area * (1.0 - 0.35 * sqrt(dx * dx + dy * dy))
            if score > bestScore {
                bestScore = score
                best = box
            }
        }
        return best
    }

    private func downscaledFaceBuffer(
        _ pixel: CVPixelBuffer,
        base: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        rowBytes: Int
    ) -> CVPixelBuffer? {
        let maxSide = 640.0
        let factor = max(1, Int(ceil(Double(max(width, height)) / maxSide)))
        guard factor > 1 else { return nil }
        let downWidth = width / factor
        let downHeight = height / factor
        guard downWidth >= 64, downHeight >= 64 else { return nil }

        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: downWidth,
            kCVPixelBufferHeightKey as String: downHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var output: CVPixelBuffer?
        guard
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                downWidth,
                downHeight,
                kCVPixelFormatType_32BGRA,
                attributes as CFDictionary,
                &output
            ) == kCVReturnSuccess, let output
        else { return nil }

        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let destination = CVPixelBufferGetBaseAddress(output) else { return nil }

        var sourceBuffer = vImage_Buffer(
            data: base,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: rowBytes
        )
        var destinationBuffer = vImage_Buffer(
            data: destination,
            height: vImagePixelCount(downHeight),
            width: vImagePixelCount(downWidth),
            rowBytes: CVPixelBufferGetBytesPerRow(output)
        )
        let error = vImageScale_ARGB8888(
            &sourceBuffer,
            &destinationBuffer,
            nil,
            vImage_Flags(kvImageNoFlags)
        )
        guard error == kvImageNoError else { return nil }
        return output
    }
}
