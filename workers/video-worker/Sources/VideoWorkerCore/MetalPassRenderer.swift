import CoreGraphics
import Foundation
import ImageIO
import Metal
import MetalKit
import ModelIO
import StudioContract
import UniformTypeIdentifiers
import simd

public struct RenderedPasses: Sendable {
    public var depth: URL?
    public var lineart: URL?
    public var normal: URL?
    public var mask: URL?
    public var usedMetal: Bool

    public init(depth: URL? = nil, lineart: URL? = nil, normal: URL? = nil, mask: URL? = nil, usedMetal: Bool) {
        self.depth = depth
        self.lineart = lineart
        self.normal = normal
        self.mask = mask
        self.usedMetal = usedMetal
    }
}

public enum MetalPassRenderer {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn {
        float3 position [[attribute(0)]];
        float3 normal   [[attribute(1)]];
    };

    struct Uniforms {
        float4x4 mvp;
        float4x4 view;
        float4   maskColor;
        float    nearZ;
        float    farZ;
        float2   _pad;
    };

    struct VertexOut {
        float4 position [[position]];
        float3 normal;
        float  viewDepth;
    };

    struct FragOut {
        float4 depth  [[color(0)]];
        float4 normal [[color(1)]];
        float4 mask   [[color(2)]];
    };

    vertex VertexOut pass_vertex(VertexIn in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
        VertexOut out;
        out.position = u.mvp * float4(in.position, 1.0);
        out.normal = normalize(in.normal);
        float4 vp = u.view * float4(in.position, 1.0);
        out.viewDepth = -vp.z;
        return out;
    }

    fragment FragOut pass_fragment(VertexOut in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
        FragOut out;
        float d = saturate((in.viewDepth - u.nearZ) / max(0.001, (u.farZ - u.nearZ)));
        float inv = 1.0 - d; // near = bright (ControlNet MiDaS/DepthAnything convention)
        out.depth = float4(inv, inv, inv, 1.0);
        float3 n = normalize(in.normal) * 0.5 + 0.5;
        out.normal = float4(n, 1.0);
        out.mask = u.maskColor;
        return out;
    }
    """

    private struct Uniforms {
        var mvp: simd_float4x4
        var view: simd_float4x4
        var maskColor: SIMD4<Float>
        var nearZ: Float
        var farZ: Float
        var pad: SIMD2<Float> = .zero
    }

    private struct MetalSceneContext {
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
        let depthState: MTLDepthStencilState?
        let meshes: [MTKMesh]
        let depthColorTex: MTLTexture
        let normalTex: MTLTexture
        let maskTex: MTLTexture
        let rpd: MTLRenderPassDescriptor
        let width: Int
        let height: Int
    }

    private static let maskPalette: [SIMD4<Float>] = [
        SIMD4(1, 0.25, 0.25, 1), SIMD4(0.25, 1, 0.25, 1), SIMD4(0.25, 0.45, 1, 1),
        SIMD4(1, 0.85, 0.2, 1), SIMD4(0.85, 0.3, 1, 1), SIMD4(0.2, 0.9, 0.9, 1)
    ]

    /// Name of the graphics chip this process can draw with, or nil when it has none.
    public static func deviceName() -> String? {
        MTLCreateSystemDefaultDevice()?.name
    }

    public static func interpolatedCamera(_ cam: CameraSpec, t: Double) -> CameraSpec {
        let clamped = max(0.0, min(1.0, t))
        func lerp(_ a: [Double], _ b: [Double]?) -> [Double] {
            guard let b, a.count == 3, b.count == 3 else { return a }
            return [
                a[0] + (b[0] - a[0]) * clamped,
                a[1] + (b[1] - a[1]) * clamped,
                a[2] + (b[2] - a[2]) * clamped
            ]
        }
        return CameraSpec(
            lensMM: cam.lensMM,
            eyeM: lerp(cam.eyeM, cam.endEyeM),
            targetM: lerp(cam.targetM, cam.endTargetM),
            up: cam.up,
            rollDeg: cam.rollDeg,
            endEyeM: cam.endEyeM,
            endTargetM: cam.endTargetM,
            framing: cam.framing
        )
    }

    private static func buildSceneContext(objURL: URL, width: Int, height: Int) throws -> MetalSceneContext? {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              FileManager.default.fileExists(atPath: objURL.path) else {
            return nil
        }

        let library = try device.makeLibrary(source: shaderSource, options: nil)
        let mtlDesc = MTLVertexDescriptor()
        mtlDesc.attributes[0].format = .float3
        mtlDesc.attributes[0].offset = 0
        mtlDesc.attributes[0].bufferIndex = 0
        mtlDesc.attributes[1].format = .float3
        mtlDesc.attributes[1].offset = MemoryLayout<SIMD3<Float>>.stride
        mtlDesc.attributes[1].bufferIndex = 0
        mtlDesc.layouts[0].stride = MemoryLayout<SIMD3<Float>>.stride * 2

        let mdlDesc = MTKModelIOVertexDescriptorFromMetal(mtlDesc)
        (mdlDesc.attributes[0] as? MDLVertexAttribute)?.name = MDLVertexAttributePosition
        (mdlDesc.attributes[1] as? MDLVertexAttribute)?.name = MDLVertexAttributeNormal

        let allocator = MTKMeshBufferAllocator(device: device)
        let asset = MDLAsset(url: objURL, vertexDescriptor: mdlDesc, bufferAllocator: allocator)
        for i in 0..<asset.count {
            if let mesh = asset.object(at: i) as? MDLMesh {
                mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
            }
        }
        let (_, mtkMeshes) = try MTKMesh.newMeshes(asset: asset, device: device)

        let pipeDesc = MTLRenderPipelineDescriptor()
        pipeDesc.vertexFunction = library.makeFunction(name: "pass_vertex")
        pipeDesc.fragmentFunction = library.makeFunction(name: "pass_fragment")
        pipeDesc.vertexDescriptor = mtlDesc
        pipeDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
        pipeDesc.colorAttachments[1].pixelFormat = .rgba8Unorm
        pipeDesc.colorAttachments[2].pixelFormat = .rgba8Unorm
        pipeDesc.depthAttachmentPixelFormat = .depth32Float
        let pipeline = try device.makeRenderPipelineState(descriptor: pipeDesc)

        let dsDesc = MTLDepthStencilDescriptor()
        dsDesc.depthCompareFunction = .less
        dsDesc.isDepthWriteEnabled = true
        let depthState = device.makeDepthStencilState(descriptor: dsDesc)

        func makeColorTex() -> MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]
            td.storageMode = .shared
            return device.makeTexture(descriptor: td)!
        }

        let depthColorTex = makeColorTex()
        let normalTex = makeColorTex()
        let maskTex = makeColorTex()

        let zDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        zDesc.usage = .renderTarget
        zDesc.storageMode = .private
        let zTex = device.makeTexture(descriptor: zDesc)!

        let rpd = MTLRenderPassDescriptor()
        for (idx, tex) in [depthColorTex, normalTex, maskTex].enumerated() {
            rpd.colorAttachments[idx].texture = tex
            rpd.colorAttachments[idx].loadAction = .clear
            rpd.colorAttachments[idx].storeAction = .store
            rpd.colorAttachments[idx].clearColor = MTLClearColorMake(0, 0, 0, 1)
        }
        rpd.depthAttachment.texture = zTex
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.storeAction = .dontCare
        rpd.depthAttachment.clearDepth = 1.0

        return MetalSceneContext(
            queue: queue,
            pipeline: pipeline,
            depthState: depthState,
            meshes: mtkMeshes,
            depthColorTex: depthColorTex,
            normalTex: normalTex,
            maskTex: maskTex,
            rpd: rpd,
            width: width,
            height: height
        )
    }

    private static func drawFrame(context: MetalSceneContext, camera: CameraSpec) throws {
        let eye = SIMD3<Float>(Float(camera.eyeM[0]), Float(camera.eyeM[1]), Float(camera.eyeM[2]))
        let target = SIMD3<Float>(Float(camera.targetM[0]), Float(camera.targetM[1]), Float(camera.targetM[2]))
        let upArr = camera.up ?? [0, 0, 1]
        let up = SIMD3<Float>(Float(upArr[0]), Float(upArr[1]), Float(upArr[2]))
        let dist = max(0.5, simd_length(target - eye))
        let nearZ: Float = max(0.05, dist * 0.05)
        let farZ: Float = max(nearZ + 2.0, dist * 4.0)
        let fovY = Float(2.0 * atan(12.0 / max(12.0, camera.lensMM)))
        let aspect = Float(context.width) / Float(max(1, context.height))

        let baseView = lookAtRH(eye: eye, target: target, up: up)
        let view: simd_float4x4
        if let rollDeg = camera.rollDeg, abs(rollDeg) > 0.001 {
            let rad = Float(rollDeg * .pi / 180.0)
            let c = cosf(rad), s = sinf(rad)
            let rollMat = simd_float4x4(
                SIMD4(c, s, 0, 0),
                SIMD4(-s, c, 0, 0),
                SIMD4(0, 0, 1, 0),
                SIMD4(0, 0, 0, 1)
            )
            view = rollMat * baseView
        } else {
            view = baseView
        }
        let proj = perspectiveRH(fovY: fovY, aspect: aspect, nearZ: nearZ, farZ: farZ)
        let mvp = proj * view

        guard let cmd = context.queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: context.rpd) else {
            throw NSError(domain: "VideoWorker", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to create Metal command encoder."])
        }

        enc.setRenderPipelineState(context.pipeline)
        if let depthState = context.depthState { enc.setDepthStencilState(depthState) }
        enc.setCullMode(.none)

        for (meshIdx, mesh) in context.meshes.enumerated() {
            var u = Uniforms(mvp: mvp, view: view, maskColor: maskPalette[meshIdx % maskPalette.count], nearZ: nearZ, farZ: farZ)
            enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            for (bi, vb) in mesh.vertexBuffers.enumerated() {
                enc.setVertexBuffer(vb.buffer, offset: vb.offset, index: bi)
            }
            for sub in mesh.submeshes {
                enc.drawIndexedPrimitives(
                    type: sub.primitiveType,
                    indexCount: sub.indexCount,
                    indexType: sub.indexType,
                    indexBuffer: sub.indexBuffer.buffer,
                    indexBufferOffset: sub.indexBuffer.offset
                )
            }
        }
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
    }

    /// Renders a multi-frame depth sequence compiling the Metal pipeline & loading `.obj` ONCE
    /// across all `frameCount` frames (10×–30× faster than per-frame setup).
    public static func renderSequence(
        objURL: URL,
        camera: CameraSpec,
        width: Int,
        height: Int,
        frameCount: Int,
        depthDir: URL,
        allowPlaceholder: Bool
    ) throws -> Bool {
        try FileManager.default.createDirectory(at: depthDir, withIntermediateDirectories: true)
        let denom = Double(max(1, frameCount - 1))

        let ctx: MetalSceneContext?
        do {
            ctx = try buildSceneContext(objURL: objURL, width: width, height: height)
        } catch {
            if allowPlaceholder {
                ctx = nil
            } else {
                throw error
            }
        }

        guard let ctx else {
            if !allowPlaceholder {
                throw NSError(domain: "VideoWorker", code: 10, userInfo: [NSLocalizedDescriptionKey: "No Metal device available or mesh missing at \(objURL.path)."])
            }
            for i in 0..<frameCount {
                let name = String(format: "frame_%04d", i)
                _ = try writePlaceholders(width: width, height: height, passes: [.depth], outDir: depthDir, fileStemOverride: name)
            }
            return false
        }

        for i in 0..<frameCount {
            let t = Double(i) / denom
            let camT = interpolatedCamera(camera, t: t)
            try drawFrame(context: ctx, camera: camT)
            let depthBytes = readRGBA(ctx.depthColorTex, width: width, height: height)
            let dst = depthDir.appendingPathComponent(String(format: "frame_%04d.png", i))
            try writeRGBA(depthBytes, width: width, height: height, to: dst)
        }
        return true
    }

    public static func render(
        objURL: URL,
        camera: CameraSpec,
        width: Int,
        height: Int,
        passes: [RenderPass],
        outDir: URL,
        fileSuffix: String = "",
        fileStemOverride: String? = nil,
        allowPlaceholder: Bool
    ) throws -> RenderedPasses {
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let ctx: MetalSceneContext?
        do {
            ctx = try buildSceneContext(objURL: objURL, width: width, height: height)
        } catch {
            if allowPlaceholder {
                return try writePlaceholders(width: width, height: height, passes: passes, outDir: outDir, fileSuffix: fileSuffix, fileStemOverride: fileStemOverride)
            }
            throw error
        }

        guard let ctx else {
            if allowPlaceholder {
                return try writePlaceholders(width: width, height: height, passes: passes, outDir: outDir, fileSuffix: fileSuffix, fileStemOverride: fileStemOverride)
            }
            throw NSError(domain: "VideoWorker", code: 10, userInfo: [NSLocalizedDescriptionKey: "No Metal device available or mesh missing at \(objURL.path)."])
        }

        do {
            try drawFrame(context: ctx, camera: camera)
        } catch {
            if allowPlaceholder {
                return try writePlaceholders(width: width, height: height, passes: passes, outDir: outDir, fileSuffix: fileSuffix, fileStemOverride: fileStemOverride)
            }
            throw error
        }

        func passFile(_ base: String) -> URL {
            let name = fileStemOverride ?? "\(base)\(fileSuffix)"
            return outDir.appendingPathComponent("\(name).png")
        }

        let depthBytes = readRGBA(ctx.depthColorTex, width: width, height: height)
        let needNormal = passes.contains(.normal) || passes.contains(.lineart)
        let needMask = passes.contains(.mask) || passes.contains(.lineart)
        let normalBytes = needNormal ? readRGBA(ctx.normalTex, width: width, height: height) : []
        let maskBytes = needMask ? readRGBA(ctx.maskTex, width: width, height: height) : []
        var result = RenderedPasses(usedMetal: true)

        if passes.contains(.depth) {
            let url = passFile("depth")
            try writeRGBA(depthBytes, width: width, height: height, to: url)
            result.depth = url
        }
        if passes.contains(.normal) {
            let url = passFile("normal")
            try writeRGBA(normalBytes, width: width, height: height, to: url)
            result.normal = url
        }
        if passes.contains(.mask) {
            let url = passFile("mask")
            try writeRGBA(maskBytes, width: width, height: height, to: url)
            result.mask = url
        }
        if passes.contains(.lineart) {
            let url = passFile("lineart")
            let edges = combinedEdges(depthRGBA: depthBytes, normalRGBA: normalBytes, maskRGBA: maskBytes, width: width, height: height)
            try writeRGBA(edges, width: width, height: height, to: url)
            result.lineart = url
        }
        return result
    }

    public static func writePlaceholders(
        width: Int,
        height: Int,
        passes: [RenderPass],
        outDir: URL,
        fileSuffix: String = "",
        fileStemOverride: String? = nil
    ) throws -> RenderedPasses {
        func passFile(_ base: String) -> URL {
            let name = fileStemOverride ?? "\(base)\(fileSuffix)"
            return outDir.appendingPathComponent("\(name).png")
        }
        var result = RenderedPasses(usedMetal: false)
        if passes.contains(.depth) {
            let url = passFile("depth")
            try writePlaceholderPNG(width: width, height: height, rgb: (140, 140, 140), to: url)
            result.depth = url
        }
        if passes.contains(.lineart) {
            let url = passFile("lineart")
            try writePlaceholderPNG(width: width, height: height, rgb: (240, 240, 240), to: url)
            result.lineart = url
        }
        if passes.contains(.normal) {
            let url = passFile("normal")
            try writePlaceholderPNG(width: width, height: height, rgb: (128, 128, 255), to: url)
            result.normal = url
        }
        if passes.contains(.mask) {
            let url = passFile("mask")
            try writePlaceholderPNG(width: width, height: height, rgb: (255, 80, 80), to: url)
            result.mask = url
        }
        return result
    }

    public static func writePlaceholderPNG(width: Int, height: Int, rgb: (UInt8, UInt8, UInt8), to url: URL) throws {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let shade = Float(y) / Float(max(1, height - 1))
            let r = UInt8(clamping: Int(Float(rgb.0) * (0.5 + 0.5 * shade)))
            let g = UInt8(clamping: Int(Float(rgb.1) * (0.5 + 0.5 * shade)))
            let b = UInt8(clamping: Int(Float(rgb.2) * (0.5 + 0.5 * shade)))
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = r
                bytes[i + 1] = g
                bytes[i + 2] = b
                bytes[i + 3] = 255
            }
        }
        try writeRGBA(bytes, width: width, height: height, to: url)
    }

    private static func readRGBA(_ tex: MTLTexture, width: Int, height: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        tex.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes
    }

    /// Combines Depth Sobel + Surface Normal crease edges + Object Mask silhouettes into crisp dark-on-white lineart.
    public static func combinedEdges(
        depthRGBA: [UInt8],
        normalRGBA: [UInt8],
        maskRGBA: [UInt8],
        width: Int,
        height: Int
    ) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: width * height * 4)
        let expected = width * height * 4
        guard width > 2, height > 2, depthRGBA.count == expected else { return out }
        let hasNormal = (normalRGBA.count == expected)
        let hasMask = (maskRGBA.count == expected)

        func depth(_ x: Int, _ y: Int) -> Int { Int(depthRGBA[(y * width + x) * 4]) }
        func normalDiff(_ i1: Int, _ i2: Int) -> Int {
            abs(Int(normalRGBA[i1]) - Int(normalRGBA[i2]))
                + abs(Int(normalRGBA[i1 + 1]) - Int(normalRGBA[i2 + 1]))
                + abs(Int(normalRGBA[i1 + 2]) - Int(normalRGBA[i2 + 2]))
        }
        func maskChanged(_ i1: Int, _ i2: Int) -> Bool {
            maskRGBA[i1] != maskRGBA[i2] || maskRGBA[i1 + 1] != maskRGBA[i2 + 1] || maskRGBA[i1 + 2] != maskRGBA[i2 + 2]
        }

        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let gx = -depth(x - 1, y - 1) + depth(x + 1, y - 1)
                    - 2 * depth(x - 1, y) + 2 * depth(x + 1, y)
                    - depth(x - 1, y + 1) + depth(x + 1, y + 1)
                let gy = -depth(x - 1, y - 1) - 2 * depth(x, y - 1) - depth(x + 1, y - 1)
                    + depth(x - 1, y + 1) + 2 * depth(x, y + 1) + depth(x + 1, y + 1)
                var mag = Int(sqrt(Double(gx * gx + gy * gy)) * 2.0)

                let c = (y * width + x) * 4
                let r = (y * width + (x + 1)) * 4
                let d = ((y + 1) * width + x) * 4
                if hasNormal {
                    let nEdge = max(normalDiff(c, r), normalDiff(c, d))
                    if nEdge > 45 {
                        mag = max(mag, min(255, nEdge * 2))
                    }
                }
                if hasMask && (maskChanged(c, r) || maskChanged(c, d)) {
                    mag = 255
                }

                let v = UInt8(255 - min(255, mag)) // crisp dark lines on white background
                out[c] = v; out[c + 1] = v; out[c + 2] = v; out[c + 3] = 255
            }
        }
        return out
    }

    private static func writeRGBA(_ bytes: [UInt8], width: Int, height: Int, to url: URL) throws {
        var copy = bytes
        guard let ctx = CGContext(
            data: &copy,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "VideoWorker", code: 12, userInfo: [NSLocalizedDescriptionKey: "Failed to write PNG \(url.path)"])
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "VideoWorker", code: 13, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG \(url.path)"])
        }
    }

    /// Right-handed lookAt matrix with gimbal-lock protection for straight-down overhead cameras.
    public static func lookAtRH(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let rawZ = eye - target
        let z = simd_length_squared(rawZ) > 1e-8 ? simd_normalize(rawZ) : SIMD3<Float>(0, 0, 1)
        var safeUp = simd_length_squared(up) > 1e-8 ? simd_normalize(up) : SIMD3<Float>(0, 0, 1)
        if simd_length_squared(simd_cross(safeUp, z)) < 1e-6 {
            safeUp = abs(z.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        }
        let x = simd_normalize(simd_cross(safeUp, z))
        let y = simd_cross(z, x)
        return simd_float4x4(
            SIMD4(x.x, y.x, z.x, 0),
            SIMD4(x.y, y.y, z.y, 0),
            SIMD4(x.z, y.z, z.z, 0),
            SIMD4(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
        )
    }

    public static func perspectiveRH(fovY: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let ys = 1.0 / tanf(fovY * 0.5)
        let xs = ys / aspect
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(
            SIMD4(xs, 0, 0, 0),
            SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, zs, -1),
            SIMD4(0, 0, nearZ * zs, 0)
        )
    }
}
