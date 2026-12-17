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
    var fill: Double? = 50
    var fillAmount: Double { fill ?? 50 }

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
    private let gpu: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let gatherPipeline: MTLComputePipelineState
    private let blurHPipeline: MTLComputePipelineState
    private let blurVPipeline: MTLComputePipelineState
    private let denoisePipeline: MTLComputePipelineState
    private let context: CIContext
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let pool: CVPixelBufferPool
    private let cache: CVMetalTextureCache
    private var lightA: MTLTexture?
    private var lightB: MTLTexture?
    private var dummyMask: MTLTexture?
    private var dummyLight: MTLTexture?
    private var history: CVPixelBuffer?

    // LUMA_RESOURCES points tools such as replay at the shaders in the source tree.
    static func resource(_ name: String, _ ext: String) -> URL? {
        if let folder = ProcessInfo.processInfo.environment["LUMA_RESOURCES"] {
            return URL(fileURLWithPath: folder).appendingPathComponent("\(name).\(ext)")
        }
        return Bundle.main.url(forResource: name, withExtension: ext)
    }

    init() throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let url = Self.resource("Grade", "metal"),
              let denoiseURL = Self.resource("Denoise", "metal") else { throw PipelineError.metal }
        let library = try gpu.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        let temporal = try gpu.makeLibrary(source: String(contentsOf: denoiseURL, encoding: .utf8), options: nil)
        func makePipeline(_ name: String, in library: MTLLibrary) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw PipelineError.metal }
            return try gpu.makeComputePipelineState(function: function)
        }
        pipeline = try makePipeline("grade", in: library)
        gatherPipeline = try makePipeline("lightGather", in: library)
        blurHPipeline = try makePipeline("lightBlurH", in: library)
        blurVPipeline = try makePipeline("lightBlurV", in: library)
        denoisePipeline = try makePipeline("denoise", in: temporal)
        self.gpu = gpu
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

    private func texture(
        _ pixel: CVPixelBuffer, _ role: String, _ format: MTLPixelFormat = .bgra8Unorm,
        width: Int = 1920, height: Int = 1080
    ) throws -> CVMetalTexture {
        var tex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixel, nil, format, width, height, 0, &tex)
        guard status == kCVReturnSuccess, let tex, CVMetalTextureGetTexture(tex) != nil else {
            throw PipelineError.buffer("Map " + role + " texture", status)
        }
        return tex
    }

    func resetHistory() { history = nil }

    private func lightTextures() throws -> (MTLTexture, MTLTexture) {
        if let lightA, let lightB { return (lightA, lightB) }
        // Half-float stays filterable by the shader's linear sampler; 32-bit float is not.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg16Float, width: 240, height: 135, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let a = gpu.makeTexture(descriptor: descriptor),
              let b = gpu.makeTexture(descriptor: descriptor) else { throw PipelineError.metal }
        lightA = a
        lightB = b
        return (a, b)
    }

    private func dummyTexture(_ format: MTLPixelFormat) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: 1, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        return gpu.makeTexture(descriptor: descriptor)
    }

    private func dispatch(
        _ cmd: MTLCommandBuffer, _ state: MTLComputePipelineState, _ textures: [MTLTexture?],
        _ width: Int, _ height: Int
    ) throws {
        guard let pass = cmd.makeComputeCommandEncoder() else { throw PipelineError.command }
        pass.setComputePipelineState(state)
        for (index, texture) in textures.enumerated() { pass.setTexture(texture, index: index) }
        pass.dispatchThreads(.init(width: width, height: height, depth: 1),
                             threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
        pass.endEncoding()
    }

    func render(_ src: CVPixelBuffer, _ g: Grade, _ r: Reading, live: Bool = false) throws -> CVPixelBuffer {
        let wantsFill = g.evenLight && g.fillAmount > 0
        // The light map is low frequency, so a mask up to a second old still fits. Blur edges need a fresh one.
        let mask = g.blurAmount > 0 || wantsFill ? portrait.mask(for: src, live: live, maxAge: wantsFill ? 1.0 : 0.12) : nil
        guard let cmd = queue.makeCommandBuffer() else { throw PipelineError.command }
        let source = try texture(src, "source")
        var graded = source
        var denoised: CVPixelBuffer?
        var kept = [CVMetalTexture]()
        if live && g.denoiseAmount > 0 {
            let next = try allocate("denoise")
            let previous = try texture(history ?? src, "history")
            let output = try texture(next, "denoise")
            guard let pass = cmd.makeComputeCommandEncoder() else { throw PipelineError.command }
            let strength = [Float(0.7 * g.denoiseAmount / 100), 0.012, 0.05]
            pass.setComputePipelineState(denoisePipeline)
            pass.setTexture(CVMetalTextureGetTexture(source), index: 0)
            pass.setTexture(CVMetalTextureGetTexture(previous), index: 1)
            pass.setTexture(CVMetalTextureGetTexture(output), index: 2)
            strength.withUnsafeBytes { pass.setBytes($0.baseAddress!, length: $0.count, index: 0) }
            pass.dispatchThreads(.init(width: 1920, height: 1080, depth: 1),
                                 threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
            pass.endEncoding()
            graded = output
            denoised = next
            kept = [previous, output]
        }
        let dst = try allocate("grade")
        let target = try texture(dst, "grade")
        let maskTex = try mask.map {
            try texture($0.buffer, "mask", .r8Unorm,
                        width: CVPixelBufferGetWidth($0.buffer), height: CVPixelBufferGetHeight($0.buffer))
        }
        let fill = wantsFill && maskTex != nil ? g.fillAmount / 100 : 0
        let face = r.face ?? CGRect(x: 0.35, y: 0.26, width: 0.3, height: 0.48)
        let params: [Double] = [
            g.exposure + (g.adaptive ? r.ev : 0), g.evenLight ? r.balance : 0,
            face.midX, 1 - face.midY, face.width, face.height,
            g.warmth/100, g.tint/100, g.contrast/100, g.highlights/100,
            g.shadows/100, g.blacks/100, g.vibrance/100, g.saturation/100, g.detail/100, g.skinAmount/100,
            fill, g.steadyColorOn ? r.colorShift.x : 0, g.steadyColorOn ? r.colorShift.y : 0
        ]
        let maskTexture: MTLTexture
        let lightTexture: MTLTexture
        if fill > 0, let maskTex, let maskMetal = CVMetalTextureGetTexture(maskTex) {
            let (a, b) = try lightTextures()
            try dispatch(cmd, gatherPipeline, [CVMetalTextureGetTexture(graded), maskMetal, a], 240, 135)
            try dispatch(cmd, blurHPipeline, [a, b], 240, 135)
            try dispatch(cmd, blurVPipeline, [b, a], 240, 135)
            maskTexture = maskMetal
            lightTexture = a
        } else {
            if dummyMask == nil { dummyMask = dummyTexture(.r8Unorm) }
            if dummyLight == nil { dummyLight = dummyTexture(.rg16Float) }
            guard let fallbackMask = dummyMask, let fallbackLight = dummyLight else { throw PipelineError.metal }
            maskTexture = fallbackMask
            lightTexture = fallbackLight
        }
        guard let pass = cmd.makeComputeCommandEncoder() else { throw PipelineError.command }
        pass.setComputePipelineState(pipeline)
        pass.setTexture(CVMetalTextureGetTexture(graded), index: 0)
        pass.setTexture(CVMetalTextureGetTexture(target), index: 1)
        pass.setTexture(maskTexture, index: 2)
        pass.setTexture(lightTexture, index: 3)
        let values = params.map(Float.init)
        values.withUnsafeBytes { pass.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        pass.dispatchThreads(.init(width: 1920, height: 1080, depth: 1),
                             threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
        pass.endEncoding()
        withExtendedLifetime((kept, source, target, maskTex, mask)) { cmd.commit(); cmd.waitUntilCompleted() }
        if let error = cmd.error { throw error }
        history = denoised
        guard g.blurAmount > 0, let mask, mask.age < 0.12 else { return dst }
        let output = try allocate("portrait")
        let composed = portrait.composite(dst, mask: mask.image, amount: g.blurAmount)
        context.render(composed, to: output, bounds: composed.extent, colorSpace: space)
        return output
    }
}

func previewImage(_ pixel: CVPixelBuffer) -> CGImage? {
    var image: CGImage?
    VTCreateCGImageFromCVPixelBuffer(pixel, options: nil, imageOut: &image)
    return image
}
