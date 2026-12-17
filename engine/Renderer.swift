import CoreImage
import Metal
import VideoToolbox

struct Grade: Codable, Equatable {
    var adaptive = true
    var evenLight = true
    var exposure = 0.0
    var warmth = 3.0
    var tint = 0.0
    var contrast = 4.0
    var highlights = 4.0
    var shadows = 8.0
    var blacks = -2.0
    var vibrance = 2.0
    var saturation = 0.0
    var detail = 4.0
    var portrait: Double? = 18.0
    var blurAmount: Double { portrait ?? 18.0 }
    var skin: Double? = 12.0
    var skinAmount: Double { skin ?? 12.0 }
    var steadyColor: Bool? = true
    var steadyColorOn: Bool { steadyColor ?? true }
    var denoise: Double? = 40
    var denoiseAmount: Double { denoise ?? 40 }

    static let daylight = Grade()
    static let overcast = Grade(exposure: 0.2, shadows: 14)
    static let evening = Grade(exposure: 0.15, warmth: -4)

    func applyingProfile(_ target: Grade) -> Grade {
        var next = self
        next.exposure = target.exposure
        next.warmth = target.warmth
        next.tint = target.tint
        next.contrast = target.contrast
        next.highlights = target.highlights
        next.shadows = target.shadows
        next.blacks = target.blacks
        next.vibrance = target.vibrance
        next.saturation = target.saturation
        next.detail = target.detail
        next.portrait = target.portrait
        next.skin = target.skin
        return next
    }

    func matchesProfile(_ target: Grade) -> Bool {
        exposure == target.exposure && warmth == target.warmth && tint == target.tint
            && contrast == target.contrast && highlights == target.highlights
            && shadows == target.shadows && blacks == target.blacks
            && vibrance == target.vibrance && saturation == target.saturation
            && detail == target.detail && blurAmount == target.blurAmount
            && skinAmount == target.skinAmount
    }
}

enum Profile: String, CaseIterable {
    case daylight, overcast, evening

    init?(index: Int) {
        guard Profile.allCases.indices.contains(index) else { return nil }
        self = Profile.allCases[index]
    }

    static func matching(_ grade: Grade) -> Profile? {
        allCases.first { grade.matchesProfile($0.grade) }
    }

    var index: Int { Profile.allCases.firstIndex(of: self) ?? 0 }

    var grade: Grade {
        switch self {
        case .daylight: return Grade.daylight
        case .overcast: return Grade.overcast
        case .evening: return Grade.evening
        }
    }
}

enum PipelineError: LocalizedError {
    case metal, command
    case buffer(String, CVReturn)

    var errorDescription: String? {
        switch self {
        case .metal: return "Metal device or grade shader unavailable"
        case .command: return "Cannot start Metal compute pass"
        case .buffer(let operation, let code):
            let detail = code == kCVReturnWouldExceedAllocationThreshold ? "12-buffer limit reached" : "Core Video failure"
            return "\(operation): \(detail) (\(code))"
        }
    }
}
final class Renderer {
    var portrait = Portrait()
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let denoisePipeline: MTLComputePipelineState
    private let context: CIContext
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let pool: CVPixelBufferPool
    private let cache: CVMetalTextureCache
    private var history: CVPixelBuffer?

    static func resource(_ name: String, _ ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) { return url }
        guard let folder = ProcessInfo.processInfo.environment["LUMA_RESOURCES"] else { return nil }
        return URL(fileURLWithPath: folder).appendingPathComponent("\(name).\(ext)")
    }

    init() throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let url = Self.resource("Grade", "metal"),
              let denoiseURL = Self.resource("Denoise", "metal") else { throw PipelineError.metal }
        let library = try gpu.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        guard let function = library.makeFunction(name: "grade") else { throw PipelineError.metal }
        pipeline = try gpu.makeComputePipelineState(function: function)
        let temporal = try gpu.makeLibrary(source: String(contentsOf: denoiseURL, encoding: .utf8), options: nil)
        guard let denoiseFunction = temporal.makeFunction(name: "denoise") else { throw PipelineError.metal }
        denoisePipeline = try gpu.makeComputePipelineState(function: denoiseFunction)
        self.queue = queue
        context = CIContext(mtlDevice: gpu, options: [.cacheIntermediates: false])
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 1920, kCVPixelBufferHeightKey as String: 1080,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let poolStatus = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard poolStatus == kCVReturnSuccess, let pool else { throw PipelineError.buffer("Create pool", poolStatus) }
        var cache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(nil, nil, gpu, nil, &cache)
        guard cacheStatus == kCVReturnSuccess, let cache else { throw PipelineError.buffer("Create texture cache", cacheStatus) }
        self.pool = pool
        self.cache = cache
    }

    func resetHistory() { history = nil }

    private func allocate(_ role: String) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 12] as CFDictionary
        var status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixel)
        if status == kCVReturnWouldExceedAllocationThreshold {
            CVMetalTextureCacheFlush(cache, 0)
            context.clearCaches()
            status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixel)
        }
        guard status == kCVReturnSuccess, let pixel else { throw PipelineError.buffer("Allocate " + role, status) }
        // Recycled buffers can keep the camera's labels from an earlier frame.
        CVBufferRemoveAllAttachments(pixel)
        CVBufferSetAttachment(pixel, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        return pixel
    }

    func prepare(_ image: CIImage) throws -> CVPixelBuffer {
        let pixel = try allocate("source")
        let scale = 1920 / image.extent.width
        let scaled = scale < 1
            ? image.clampedToExtent().applyingFilter("CILanczosScaleTransform",
                parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
            : image.transformed(by: .init(scaleX: scale, y: scale))
        context.render(scaled, to: pixel, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), colorSpace: space)
        return pixel
    }

    private func texture(_ pixel: CVPixelBuffer, _ role: String) throws -> CVMetalTexture {
        var tex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixel, nil, .bgra8Unorm, 1920, 1080, 0, &tex)
        guard status == kCVReturnSuccess, let tex, CVMetalTextureGetTexture(tex) != nil else {
            throw PipelineError.buffer("Map " + role + " texture", status)
        }
        return tex
    }

    func render(_ src: CVPixelBuffer, _ g: Grade, _ r: Reading, live: Bool = false) throws -> CVPixelBuffer {
        let mask = g.blurAmount > 0 ? portrait.mask(for: src, live: live) : nil
        guard let cmd = queue.makeCommandBuffer() else { throw PipelineError.command }
        var graded = src
        var denoised: CVPixelBuffer?
        var kept = [CVMetalTexture]()
        if live && g.denoiseAmount > 0 {
            let next = try allocate("denoise")
            let current = try texture(src, "source")
            let previous = try texture(history ?? src, "history")
            let output = try texture(next, "denoise")
            guard let pass = cmd.makeComputeCommandEncoder() else { throw PipelineError.command }
            let strength = [Float(0.7 * g.denoiseAmount / 100), 0.012, 0.05]
            pass.setComputePipelineState(denoisePipeline)
            pass.setTexture(CVMetalTextureGetTexture(current), index: 0)
            pass.setTexture(CVMetalTextureGetTexture(previous), index: 1)
            pass.setTexture(CVMetalTextureGetTexture(output), index: 2)
            strength.withUnsafeBytes { pass.setBytes($0.baseAddress!, length: $0.count, index: 0) }
            pass.dispatchThreads(.init(width: 1920, height: 1080, depth: 1),
                                 threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
            pass.endEncoding()
            graded = next
            denoised = next
            kept = [current, previous, output]
        }
        let dst = try allocate("grade")
        let source = try texture(graded, "source"), target = try texture(dst, "grade")
        guard let pass = cmd.makeComputeCommandEncoder() else { throw PipelineError.command }
        let face = r.face ?? CGRect(x: 0.35, y: 0.26, width: 0.3, height: 0.48)
        let params: [Double] = [
            g.exposure + (g.adaptive ? r.ev : 0), g.evenLight ? r.balance : 0,
            face.midX, 1 - face.midY, face.width, face.height,
            g.warmth/100, g.tint/100, g.contrast/100, g.highlights/100,
            g.shadows/100, g.blacks/100, g.vibrance/100, g.saturation/100, g.detail/100, g.skinAmount/100,
            // Keep p[16] unused so the color shift stays at 17 and 18.
            0, g.steadyColorOn ? r.colorShift.x : 0, g.steadyColorOn ? r.colorShift.y : 0
        ]
        pass.setComputePipelineState(pipeline)
        pass.setTexture(CVMetalTextureGetTexture(source), index: 0)
        pass.setTexture(CVMetalTextureGetTexture(target), index: 1)
        let values = params.map(Float.init)
        values.withUnsafeBytes { pass.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        pass.dispatchThreads(.init(width: 1920, height: 1080, depth: 1),
                             threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
        pass.endEncoding()
        withExtendedLifetime((kept, source, target)) { cmd.commit(); cmd.waitUntilCompleted() }
        if let error = cmd.error { throw error }
        history = denoised
        guard let mask else { return dst }
        let output = try allocate("portrait")
        let composed = portrait.composite(dst, mask: mask, amount: g.blurAmount)
        context.render(composed, to: output, bounds: composed.extent, colorSpace: space)
        return output
    }
}

func previewImage(_ pixel: CVPixelBuffer) -> CGImage? {
    var image: CGImage?
    VTCreateCGImageFromCVPixelBuffer(pixel, options: nil, imageOut: &image)
    return image
}
