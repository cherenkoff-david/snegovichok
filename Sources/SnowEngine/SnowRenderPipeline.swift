import Foundation
import Metal
import MetalKit
import simd

/// Привязка Metal-конвейера: буфер частиц + uniform. Общий ресурс для всех оверлеев.
public final class SnowRenderPipeline {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private let computePipeline: MTLComputePipelineState
    private let renderPipeline: MTLRenderPipelineState
    /// По одному буферу на экран: у каждого оверлея своя симуляция и свои леджи.
    private let particleBuffers: [MTLBuffer]
    private let ledgeBuffers: [MTLBuffer]
    /// Полные прямоугольники окон (тело), чтобы прятать снег ВНУТРИ них.
    private let bodyBuffers: [MTLBuffer]
    private let maxParticles: Int
    private let maxLedges = 32
    private let maxBodies = 32

    public init(device: MTLDevice,
                maxParticles: Int = 120_000,
                slotCount: Int = 4) throws {
        self.device = device
        self.maxParticles = maxParticles

        guard let queue = device.makeCommandQueue() else {
            throw SnowEngineError.noCommandQueue
        }
        self.commandQueue = queue

        let library = try SnowRenderPipeline.makeLibrary(device: device)
        guard let computeFn = library.makeFunction(name: "simulateFlakes"),
              let vertexFn = library.makeFunction(name: "snowVertex"),
              let fragmentFn = library.makeFunction(name: "snowFragment") else {
            throw SnowEngineError.missingFunction
        }

        self.computePipeline = try device.makeComputePipelineState(function: computeFn)

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].rgbBlendOperation = .add
        desc.colorAttachments[0].alphaBlendOperation = .add
        desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        self.renderPipeline = try device.makeRenderPipelineState(descriptor: desc)

        let length = MemoryLayout<Snowflake>.stride * maxParticles
        let ledgeLength = MemoryLayout<CollisionRect>.stride * maxLedges
        let bodyLength = MemoryLayout<CollisionRect>.stride * maxBodies
        var pBuffers: [MTLBuffer] = []
        var lBuffers: [MTLBuffer] = []
        var bBuffers: [MTLBuffer] = []
        for _ in 0..<max(1, slotCount) {
            guard let p = device.makeBuffer(length: length, options: .storageModeShared),
                  let l = device.makeBuffer(length: ledgeLength, options: .storageModeShared),
                  let b = device.makeBuffer(length: bodyLength, options: .storageModeShared) else {
                throw SnowEngineError.noBuffer
            }
            pBuffers.append(p)
            lBuffers.append(l)
            bBuffers.append(b)
        }
        self.particleBuffers = pBuffers
        self.ledgeBuffers = lBuffers
        self.bodyBuffers = bBuffers
    }

    /// Сколько экранных слотов (буферов) доступно.
    public var slotCount: Int { particleBuffers.count }

    /// Считать снимок частиц с GPU-буфера (Cpu copy через storageModeShared).
    /// Используется редко (≈2 Гц) только для того, чтобы понять, где лежит снег.
    public func readbackParticles(slot: Int, count: Int) -> [Snowflake]? {
        guard particleBuffers.indices.contains(slot) else { return nil }
        let n = min(count, maxParticles)
        guard n > 0 else { return [] }
        let ptr = particleBuffers[slot].contents().bindMemory(to: Snowflake.self, capacity: n)
        return Array(UnsafeBufferPointer(start: ptr, count: n))
    }

    /// Публичный фасад над makeLibrary — используется SpriteRenderer.
    public static func makeLibraryPublic(device: MTLDevice) throws -> MTLLibrary {
        try makeLibrary(device: device)
    }

    private static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        let candidates = [
            Bundle.module.url(forResource: "Shaders", withExtension: "metallib"),
            Bundle.module.url(forResource: "default", withExtension: "metallib")
        ]
        for url in candidates {
            if let url, let lib = try? device.makeLibrary(URL: url) {
                return lib
            }
        }

        // Фолбэк: компилируем исходник из ресурса во время работы (SPM-поток).
        if let metalURL = Bundle.module.url(forResource: "Shaders", withExtension: "metal"),
           let source = try? String(contentsOf: metalURL, encoding: .utf8) {
            let options = MTLCompileOptions()
            options.fastMathEnabled = true
            if let lib = try? device.makeLibrary(source: source, options: options) {
                return lib
            }
        }

        if let lib = try? device.makeDefaultLibrary(bundle: Bundle.module) {
            return lib
        }
        if let lib = try? device.makeDefaultLibrary() {
            return lib
        }
        throw SnowEngineError.noLibrary
    }

    /// Обновить буфер частиц данными.
    public func upload(particles: [Snowflake], ledges: [CGRect] = [], bodies: [CGRect] = [], scale: Float = 2, slot: Int = 0) {
        let count = min(particles.count, maxParticles)
        guard count > 0, particleBuffers.indices.contains(slot) else { return }
        let ptr = particleBuffers[slot].contents().bindMemory(to: Snowflake.self, capacity: count)
        particles.withUnsafeBufferPointer { src in
            ptr.update(from: src.baseAddress!, count: count)
        }
        uploadLedges(ledges: ledges, scale: scale, slot: slot)
        uploadBodies(bodies: bodies, scale: scale, slot: slot)
    }

    /// Обновить буфер полных прямоугольников окон (тело) — снег внутри них прячется.
    public func uploadBodies(bodies: [CGRect], scale: Float = 2, slot: Int = 0) {
        guard bodyBuffers.indices.contains(slot) else { return }
        var rects = bodies.map {
            CollisionRect(minX: Float($0.minX) * scale,
                          minY: Float($0.minY) * scale,
                          maxX: Float($0.maxX) * scale,
                          maxY: Float($0.maxY) * scale)
        }
        rects = Array(rects.prefix(maxBodies))
        while rects.count < maxBodies {
            rects.append(CollisionRect(minX: -1, minY: -1, maxX: -1, maxY: -1))
        }
        bodyBuffers[slot].contents().copyMemory(from: rects, byteCount: MemoryLayout<CollisionRect>.stride * maxBodies)
    }

    /// Обновить только буфер коллизий-леджей (без перетирания позиций частиц).
    public func uploadLedges(ledges: [CGRect], scale: Float = 2, slot: Int = 0) {
        // Переводим леджи в пиксели и сохраняем в буфер коллизий.
        var rects = ledges.map {
            CollisionRect(minX: Float($0.minX) * scale,
                          minY: Float($0.minY) * scale,
                          maxX: Float($0.maxX) * scale,
                          maxY: Float($0.maxY) * scale)
        }
        rects = Array(rects.prefix(maxLedges))
        while rects.count < maxLedges {
            rects.append(CollisionRect(minX: -1, minY: -1, maxX: -1, maxY: -1))
        }
        guard ledgeBuffers.indices.contains(slot) else { return }
        ledgeBuffers[slot].contents().copyMemory(from: rects, byteCount: MemoryLayout<CollisionRect>.stride * maxLedges)
    }

    /// Инициализировать буфер случайными снежинками.
    public func seedRandom(in size: SIMD2<Float>, count: Int, slot: Int = 0) {
        let n = min(count, maxParticles)
        guard n > 0, particleBuffers.indices.contains(slot) else { return }
        let ptr = particleBuffers[slot].contents().bindMemory(to: Snowflake.self, capacity: n)
        for i in 0..<n {
            ptr[i] = SnowSimulation.randomFlake(in: size)
        }
    }

    /// Выполнить один кадр: compute-симуляцию и отрисовку в заданный render pass.
    public func render(in descriptor: MTLRenderPassDescriptor,
                       drawable: MTLDrawable,
                       uniforms: SnowUniforms,
                       particleCount: Int,
                       slot: Int = 0,
                       spriteCount: Int = 0,
                       spriteUniforms: SpriteUniforms? = nil,
                       spritePipeline: MTLRenderPipelineState? = nil,
                       spriteBuffer: MTLBuffer? = nil) {
        guard particleCount > 0,
              particleBuffers.indices.contains(slot),
              ledgeBuffers.indices.contains(slot),
              bodyBuffers.indices.contains(slot) else { return }
        let count = min(particleCount, maxParticles)
        let particleBuffer = particleBuffers[slot]
        let ledgeBuffer = ledgeBuffers[slot]
        let bodyBuffer = bodyBuffers[slot]

        var u = uniforms
        guard let cmd = commandQueue.makeCommandBuffer() else { return }

        if let compute = cmd.makeComputeCommandEncoder() {
            compute.setComputePipelineState(computePipeline)
            compute.setBuffer(particleBuffer, offset: 0, index: 0)
            compute.setBytes(&u, length: MemoryLayout<SnowUniforms>.stride, index: 1)
            compute.setBuffer(ledgeBuffer, offset: 0, index: 2)
            compute.setBuffer(bodyBuffer, offset: 0, index: 3)
            let threadsPerGroup = MTLSize(width: 256, height: 1, depth: 1)
            let groups = MTLSize(width: (count + 255) / 256, height: 1, depth: 1)
            compute.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
            compute.endEncoding()
        }

        if let render = cmd.makeRenderCommandEncoder(descriptor: descriptor) {
            render.setRenderPipelineState(renderPipeline)
            render.setVertexBuffer(particleBuffer, offset: 0, index: 0)
            render.setVertexBytes(&u, length: MemoryLayout<SnowUniforms>.stride, index: 1)
            render.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count)

            // Спрайты (котёнок/снеговик) в ТОМ ЖЕ проходе — иначе отдельный
            // проход с повторным present затирает уже нарисованный снег.
            if spriteCount > 0, let spritePipeline, let spriteBuffer, var su = spriteUniforms {
                render.setRenderPipelineState(spritePipeline)
                render.setVertexBuffer(spriteBuffer, offset: 0, index: 0)
                render.setVertexBytes(&su, length: MemoryLayout<SpriteUniforms>.stride, index: 1)
                render.drawPrimitives(type: .point, vertexStart: 0, vertexCount: spriteCount)
            }

            render.endEncoding()
        }

        cmd.present(drawable)
        cmd.commit()
    }

    /// Презентует прозрачный кадр без продвижения симуляции (пауза).
    public func presentClear(in descriptor: MTLRenderPassDescriptor,
                             drawable: MTLDrawable) {
        guard let cmd = commandQueue.makeCommandBuffer() else {
            drawable.present()
            return
        }
        if let render = cmd.makeRenderCommandEncoder(descriptor: descriptor) {
            render.endEncoding()
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

public enum SnowEngineError: Error {
    case noCommandQueue
    case noLibrary
    case missingFunction
    case noBuffer
}
