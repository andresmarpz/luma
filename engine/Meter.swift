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
    var colorShift = SIMD2<Double>(0, 0)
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
    // Meter only a face seen in the last detection or two. A stale box may cover a hand.
    private let faceFresh = 0.5
    // Hold exposure this long without a face, so a hand over the lens or a look away changes nothing.
    private let faceHold = 3.0
    // Past these angles one cheek turns away from the camera and the side balance reads wrong.
    private let maxYaw = 0.3
    private let maxPitch = 0.35
    private let faceTau = 0.16

    // Exposure follows the face and the room slowly and evenly in both directions,
    // so a turn of the head or a hand does not pump the picture.
    private let faceLevelTau = 1.2
    private let roomTau = 2.5
    private let exposureTau = 0.6
    private let exposureSlew = 0.6
    private let evDeadband = 0.08
    // Only a sustained change across the whole room, such as a cloud, moves faster.
    private let lightChangeEV = 0.35
    private let lightChangeHold = 0.4
    private let lightChangeTau = 0.3
    private let lightChangeSlew = 2.5
    // Pull down at most this much for a hot cheek. The shader rolls off the rest locally.
    private let highlightReach = 0.35
    private let balanceTau = 0.6
    private let balanceReleaseTau = 3.0
    private let readingTau = 0.3
    // Follow slow light changes, not a passing hand or object that shifts the camera's white balance.
    private let colorFastTau = 0.6
    private let colorSlowTau = 20.0
    private let colorLightTau = 3.0
    private let colorReleaseTau = 3.0
    private let maxColorShift = 0.12

    private static let midtoneLinear = srgbToLinear(0.55)
    private static let sceneLinear = srgbToLinear(0.62)
    private static let highlightLinear = srgbToLinear(0.94)
    private static let minLinear = 1e-4

    private let minEV = -1.0
    private let maxEV = 0.9
    private let maxBalance = 0.5
    private let clipLevel: UInt8 = 250

    private var lastTime: Double?
    private var hasState = false
    private var smoothedEV = 0.0
    private var faceLevel = 0.0
    private var roomFast = 0.0
    private var roomSlow = 0.0
    private var lightChangeSince: Double?
    private var smoothedBalance = 0.0
    private var smoothedClipping = 0.0
    private var smoothedLuma = 0.0
    private var colorFast: SIMD2<Double>?
    private var colorSlow: SIMD2<Double>?
    private var smoothedColorShift = SIMD2<Double>(0, 0)
    private var lastReading = Reading()

    private var faceRect: CGRect?
    private var faceLastSeen: Double?
    private var faceLastUpdate: Double?
    private var lastFaceAttempt: Double?
    private var faceTurned = false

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
            updateFace(detected?.box, time: time)
            if let detected { faceTurned = detected.turned }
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
        let leftColor = skinColor(in: cheeks.left, bytes: bytes, width: width, height: height, rowBytes: rowBytes)
        let rightColor = skinColor(in: cheeks.right, bytes: bytes, width: width, height: height, rowBytes: rowBytes)
        let scene = sampleRegion(bytes, width: width, height: height, rowBytes: rowBytes,
            region: CGRect(x: 0, y: 0, width: 1, height: 1))
        CVPixelBufferUnlockBaseAddress(pixel, .readOnly)

        let center =
            activeFace == nil ? stats.median : 0.65 * min(leftLuma, rightLuma) + 0.35 * max(leftLuma, rightLuma)
        // Upper quartile tracks walls and windows, not dark clothes or chairs.
        let sceneEV = log2(Meter.sceneLinear / max(Meter.srgbToLinear(scene.p75), Meter.minLinear))
        // Hold the face level while the face is lost, so looking away does not chase the shirt or the cap.
        let unseen = faceLastSeen.map { time - $0 } ?? .infinity
        let fresh = activeFace != nil && unseen <= faceFresh
        let holding = hasState && !fresh && unseen <= faceHold
        // Hold the face level while the face is lost, so looking away does not chase the shirt or the cap.
        let faceEV = !fresh && hasState ? faceLevel : exposureTarget(median: center, p97: stats.p97)
        let targetBalance =
            fresh && !faceTurned
            ? balanceTarget(left: leftLuma, right: rightLuma) : holding || fresh ? smoothedBalance : 0
        let dt = lastTime.map { max(0.0, time - $0) } ?? 0.0
        let cheekColors = [leftColor, rightColor].compactMap { $0 }
        let skin = cheekColors.reduce(SIMD3<Double>(0, 0, 0), +) / Double(max(cheekColors.count, 1))
        let chroma: SIMD2<Double>? =
            skin.x > 0 && skin.y > 0 && skin.z > 0
            ? SIMD2<Double>(log2(skin.x / skin.y), log2(skin.z / skin.y)) : nil

        if !hasState {
            faceLevel = faceEV
            roomFast = sceneEV
            roomSlow = sceneEV
            smoothedEV = exposureMix(face: faceEV, room: clamp(sceneEV, minEV, maxEV))
            smoothedBalance = targetBalance
            smoothedClipping = stats.clipping
            smoothedLuma = center
            smoothedColorShift = SIMD2<Double>(0, 0)
            if fresh && !faceTurned {
                colorFast = chroma
                colorSlow = chroma
            }
            hasState = true
        } else if dt > 0 {
            // A hand over the lens is not the room. Freeze the room while the face is lost.
            if !holding {
                roomFast = follow(roomFast, sceneEV, dt: dt, tau: lightChangeTau)
                roomSlow = follow(roomSlow, sceneEV, dt: dt, tau: roomTau)
            }
            // A cloud or a lamp moves the whole room for a while. A hand or a turn of the head does not.
            if abs(roomFast - roomSlow) > lightChangeEV {
                lightChangeSince = lightChangeSince ?? time
            } else {
                lightChangeSince = nil
            }
            let lightChanged = lightChangeSince.map { time - $0 >= lightChangeHold } ?? false
            if fresh && !faceTurned {
                if let chroma {
                    let fast = colorFast.map { follow($0, chroma, dt: dt, tau: colorFastTau) } ?? chroma
                    let slow =
                        colorSlow.map {
                            follow($0, chroma, dt: dt, tau: lightChanged ? colorLightTau : colorSlowTau)
                        } ?? chroma
                    colorFast = fast
                    colorSlow = slow
                    smoothedColorShift = SIMD2(
                        clamp(slow.x - fast.x, -maxColorShift, maxColorShift),
                        clamp(slow.y - fast.y, -maxColorShift, maxColorShift))
                }
            } else if !holding && !fresh {
                smoothedColorShift = SIMD2(
                    follow(smoothedColorShift.x, 0, dt: dt, tau: colorReleaseTau),
                    follow(smoothedColorShift.y, 0, dt: dt, tau: colorReleaseTau))
            }
            faceLevel = follow(faceLevel, faceEV, dt: dt, tau: lightChanged ? lightChangeTau : faceLevelTau)
            let targetEV = exposureMix(face: faceLevel, room: clamp(lightChanged ? roomFast : roomSlow, minEV, maxEV))
            if !holding && (lightChanged || abs(targetEV - smoothedEV) > evDeadband) {
                let step = follow(smoothedEV, targetEV, dt: dt, tau: lightChanged ? lightChangeTau : exposureTau) - smoothedEV
                let limit = (lightChanged ? lightChangeSlew : exposureSlew) * dt
                smoothedEV += clamp(step, -limit, limit)
            }
            // The window stays on one side, so a reversal is a misreading until it lasts.
            let reversing = targetBalance * smoothedBalance < 0
            smoothedBalance = follow(
                smoothedBalance, targetBalance, dt: dt, tau: fresh && !reversing ? balanceTau : balanceReleaseTau)
            smoothedClipping = follow(smoothedClipping, stats.clipping, dt: dt, tau: readingTau)
            smoothedLuma = follow(smoothedLuma, center, dt: dt, tau: readingTau)
        }
        lastTime = time

        let reading = Reading(
            ev: smoothedEV,
            balance: smoothedBalance,
            clipping: min(max(smoothedClipping, 0.0), 1.0),
            luma: min(max(smoothedLuma, 0.0), 1.0),
            face: faceRect,
            colorShift: smoothedColorShift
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
        return clamp(min(midEV, max(highEV, midEV - highlightReach)), minEV, maxEV)
    }

    // Weight the room so the face does not look key-lit. Keep the face within 0.3 EV of its own target.
    private func exposureMix(face: Double, room: Double) -> Double {
        clamp(0.5 * face + 0.5 * room, face - 0.3, min(face + 0.3, maxEV))
    }

    private func follow(_ current: Double, _ target: Double, dt: Double, tau: Double) -> Double {
        current + (target - current) * (1 - exp(-dt / tau))
    }

    private func follow(_ current: SIMD2<Double>, _ target: SIMD2<Double>, dt: Double, tau: Double) -> SIMD2<Double> {
        current + (target - current) * (1 - exp(-dt / tau))
    }

    private func balanceTarget(left: Double, right: Double) -> Double {
        let leftLinear = max(Meter.srgbToLinear(left), Meter.minLinear)
        let rightLinear = max(Meter.srgbToLinear(right), Meter.minLinear)
        return clamp(0.45 * log2(rightLinear / leftLinear), -maxBalance, maxBalance)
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

    private func skinColor(
        in rect: CGRect,
        bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        rowBytes: Int
    ) -> SIMD3<Double>? {
        let minX = clamp(Double(rect.minX), 0.0, 1.0)
        let maxX = clamp(Double(rect.maxX), 0.0, 1.0)
        let minY = clamp(Double(rect.minY), 0.0, 1.0)
        let maxY = clamp(Double(rect.maxY), 0.0, 1.0)
        guard maxX > minX, maxY > minY else { return nil }

        let nx = cheekColumns
        let ny = cheekRows
        var samples = [(luma: Double, red: Double, green: Double, blue: Double)]()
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
                samples.append((
                    luma: (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) * inverse,
                    red: Meter.srgbToLinear(Double(r) * inverse),
                    green: Meter.srgbToLinear(Double(g) * inverse),
                    blue: Meter.srgbToLinear(Double(b) * inverse)
                ))
            }
        }

        // Match robustLuma's band so beard, shadow and highlight pixels do not tint the skin average.
        samples.sort { $0.luma < $1.luma }
        let low = samples.count * 45 / 100
        let high = max(low + 1, samples.count * 90 / 100)
        var sum = SIMD3<Double>(0, 0, 0)
        for index in low..<high {
            sum += SIMD3(samples[index].red, samples[index].green, samples[index].blue)
        }
        return sum / Double(high - low)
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

    private func detectFace(in pixel: CVPixelBuffer) -> (box: CGRect, turned: Bool)? {
        let request = VNDetectFaceRectanglesRequest()
        // Revision 3 reports continuous yaw and pitch.
        request.revision = VNDetectFaceRectanglesRequestRevision3
        let handler = VNImageRequestHandler(cvPixelBuffer: pixel, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observations = request.results, !observations.isEmpty else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        var best: (box: CGRect, turned: Bool)?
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
                let yaw = abs(observation.yaw?.doubleValue ?? 0)
                let pitch = abs(observation.pitch?.doubleValue ?? 0)
                best = (box, yaw > maxYaw || pitch > maxPitch)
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
