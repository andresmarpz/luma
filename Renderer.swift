import CoreImage
import Metal
import VideoToolbox

struct Grade: Codable, Equatable {
    var adaptive = true
    var evenLight = true
    var exposure = 0.0
    var warmth = 0.0
    var tint = 0.0
    var contrast = 5.0
    var highlights = -12.0
    var shadows = 5.0
    var blacks = -1.5
    var vibrance = 14.0
    var saturation = 3.0
    var detail = 5.0

    static let natural = Grade(contrast: 0, highlights: 0, shadows: 0, blacks: 0,
                               vibrance: 0, saturation: 0, detail: 0)
    static let studio = Grade(warmth: 3, contrast: 5, highlights: -20, shadows: 10,
                              blacks: -2, vibrance: 10, saturation: 2, detail: 3)
    static let night = Grade(warmth: -3, contrast: 4, highlights: -8, shadows: 2,
                             blacks: -1, vibrance: 8, saturation: 0, detail: 0)
}

enum PipelineError: Error { case metal, buffer, command }
final class Renderer {
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let context: CIContext
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let pool: CVPixelBufferPool
    private let cache: CVMetalTextureCache

    init() throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let url = Bundle.main.url(forResource: "Grade", withExtension: "metal") else { throw PipelineError.metal }
        let library = try gpu.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        guard let function = library.makeFunction(name: "grade") else { throw PipelineError.metal }
        pipeline = try gpu.makeComputePipelineState(function: function)
        self.queue = queue
        context = CIContext(mtlDevice: gpu, options: [.cacheIntermediates: false])
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 1920, kCVPixelBufferHeightKey as String: 1080,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, gpu, nil, &cache)
        guard let pool, let cache else { throw PipelineError.buffer }
        self.pool = pool
        self.cache = cache
    }

    private func allocate() throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 12] as CFDictionary
        CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &pixel)
        guard let pixel else { throw PipelineError.buffer }
        CVBufferSetAttachment(pixel, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        return pixel
    }

    func prepare(_ image: CIImage) throws -> CVPixelBuffer {
        let pixel = try allocate()
        let scale = 1920 / image.extent.width
        let scaled = image.transformed(by: .init(scaleX: scale, y: scale), highQualityDownsample: true)
        context.render(scaled, to: pixel, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), colorSpace: space)
        return pixel
    }

    private func texture(_ pixel: CVPixelBuffer) throws -> CVMetalTexture {
        var tex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixel, nil, .bgra8Unorm, 1920, 1080, 0, &tex)
        guard let tex else { throw PipelineError.buffer }
        return tex
    }

    func render(_ src: CVPixelBuffer, _ g: Grade, _ r: Reading) throws -> CVPixelBuffer {
        let dst = try allocate()
        let source = try texture(src), target = try texture(dst)
        guard let cmd = queue.makeCommandBuffer(), let pass = cmd.makeComputeCommandEncoder() else {
            throw PipelineError.command
        }
        let face = r.face ?? CGRect(x: 0.35, y: 0.26, width: 0.3, height: 0.48)
        let params: [Double] = [
            g.exposure + (g.adaptive ? r.ev : 0), g.evenLight ? r.balance : 0,
            face.midX, 1 - face.midY, face.width, face.height,
            g.warmth/100, g.tint/100, g.contrast/100, g.highlights/100,
            g.shadows/100, g.blacks/100, g.vibrance/100, g.saturation/100, g.detail/100
        ]
        pass.setComputePipelineState(pipeline)
        pass.setTexture(CVMetalTextureGetTexture(source), index: 0)
        pass.setTexture(CVMetalTextureGetTexture(target), index: 1)
        let values = params.map(Float.init)
        values.withUnsafeBytes { pass.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        pass.dispatchThreads(.init(width: 1920, height: 1080, depth: 1),
                             threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
        pass.endEncoding()
        withExtendedLifetime((source, target)) { cmd.commit(); cmd.waitUntilCompleted() }
        if let error = cmd.error { throw error }
        return dst
    }
}

func previewImage(_ pixel: CVPixelBuffer) -> CGImage? {
    var image: CGImage?
    VTCreateCGImageFromCVPixelBuffer(pixel, options: nil, imageOut: &image)
    return image
}
