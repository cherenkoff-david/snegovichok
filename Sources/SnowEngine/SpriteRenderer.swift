import Foundation
import Metal
import simd

/// Рисует спрайты котёнка и снеговика поверх снега. Один общий pipeline на всё приложение.
public final class SpriteRenderer {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let maxSprites: Int
    private var buffers: [MTLBuffer]

    public init(device: MTLDevice, commandQueue: MTLCommandQueue, slotCount: Int = 4) throws {
        self.device = device
        self.commandQueue = commandQueue
        self.maxSprites = 4096

        let library = try SnowRenderPipeline.makeLibraryPublic(device: device)
        guard let v = library.makeFunction(name: "spriteVertex"),
              let f = library.makeFunction(name: "spriteFragment") else {
            throw SnowEngineError.missingFunction
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = v
        desc.fragmentFunction = f
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].rgbBlendOperation = .add
        desc.colorAttachments[0].alphaBlendOperation = .add
        desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        self.pipeline = try device.makeRenderPipelineState(descriptor: desc)

        var bufs: [MTLBuffer] = []
        let len = MemoryLayout<SpriteVertex>.stride * maxSprites
        for _ in 0..<max(1, slotCount) {
            guard let b = device.makeBuffer(length: len, options: .storageModeShared) else {
                throw SnowEngineError.noBuffer
            }
            bufs.append(b)
        }
        self.buffers = bufs
    }

    public var slotCount: Int { buffers.count }

    /// Записать спрайты в буфер слота и вернуть (pipeline, buffer) для единого render-pass.
    public func stage(_ sprites: [SpriteVertex], slot: Int) -> (MTLRenderPipelineState, MTLBuffer, Int)? {
        guard !sprites.isEmpty, buffers.indices.contains(slot) else { return nil }
        let n = min(sprites.count, maxSprites)
        let buf = buffers[slot]
        let ptr = buf.contents().bindMemory(to: SpriteVertex.self, capacity: n)
        sprites.withUnsafeBufferPointer { src in
            ptr.update(from: src.baseAddress!, count: n)
        }
        return (pipeline, buf, n)
    }
}
