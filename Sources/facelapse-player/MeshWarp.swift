import Metal
import FacelapseCore

/// Mesh-warp morph overlay. Drawn ON TOP of the existing fullscreen
/// crossfade quad: the quad keeps dissolving the whole crop (face hull
/// exterior has no landmarks to warp), while the mesh redraws the face
/// interior as a true geometry morph.
///
/// Single-pass choice (vs two warp passes blended by the rasterizer): the
/// existing crossfade fragment already proves the "two textures + weight"
/// shape, one indexed draw of ~140 triangles is cheaper than two, and both
/// frames' UVs ride in one interleaved vertex. Documented per the design
/// contract as the accepted alternative.
///
/// Canonical-lock mode draws the SAME index buffer twice over two vertex
/// regions (pass A geometry, pass B geometry): pass A samples texA only at
/// full edgeAlpha, then pass B samples texB only at edgeAlpha·t. At
/// edgeAlpha = 1 that composites to exactly (1−t)·A + t·B — identical to
/// the single-pass mix — with zero background leak mid-fade. passSelect
/// selects the texture path; pass A simply runs the mixed path with
/// morphBlend = 0.
///
/// Shader source lives in FacelapseCore (`MeshWarpShader.meshShaderSource`)
/// next to the geometry that produces its vertex payload.

/// Swift-side uniforms matching MeshUniforms in `MeshWarpShader`.
struct MeshWarpUniforms {
    var morphBlend: Float = 0
    var edgeAlpha: Float = 0
    var passSelect: Float = 0
    var zoom: Float = 1
    var pan: SIMD2<Float> = [0, 0]
}

/// Owns the mesh pipeline and the tiny GPU buffers for the morph overlay.
/// Encoder-facing like `samplerState`: only touched from draw() (main
/// thread, MTKView delegate). The vertex buffer is allocated once and
/// rewritten in place each morph frame (76 verts = 1.8 KB per region).
final class MeshWarpOverlay {
    private let device: MTLDevice
    private let pipelineState: MTLRenderPipelineState
    private let vertexBuffer: MTLBuffer
    /// Per-vertex feather alpha (one float per vertex, one region per pass
    /// in canonical-lock mode). Separate buffer so MorphMeshData's
    /// interleaved vertex payload keeps its documented 6-float layout.
    private let alphaBuffer: MTLBuffer
    private var indexCache: (key: String, buffer: MTLBuffer, indexCount: Int)?

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: MeshWarpShader.meshShaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "meshVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "meshFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        // Premultiplied-free alpha blend: mesh composites over the
        // crossfaded background by edgeAlpha.
        descriptor.colorAttachments[0].isBlendingEnabled = true
        descriptor.colorAttachments[0].rgbBlendOperation = .add
        descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        descriptor.colorAttachments[0].alphaBlendOperation = .add
        descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        // Interleaved layout produced by MorphMeshData.interleavedVertices().
        // Region stride is a vertex count × 24 bytes; draws bind regions via
        // 256-byte-aligned buffer offsets (see encode).
        let vertexDescriptor = MTLVertexDescriptor()
        vertexDescriptor.attributes[0].format = .float2
        vertexDescriptor.attributes[0].offset = 0
        vertexDescriptor.attributes[0].bufferIndex = 0
        vertexDescriptor.attributes[1].format = .float2
        vertexDescriptor.attributes[1].offset = 8
        vertexDescriptor.attributes[1].bufferIndex = 0
        vertexDescriptor.attributes[2].format = .float2
        vertexDescriptor.attributes[2].offset = 16
        vertexDescriptor.attributes[2].bufferIndex = 0
        vertexDescriptor.attributes[3].format = .float
        vertexDescriptor.attributes[3].offset = 0
        vertexDescriptor.attributes[3].bufferIndex = 1
        vertexDescriptor.layouts[0].stride = 24
        vertexDescriptor.layouts[1].stride = 4
        descriptor.vertexDescriptor = vertexDescriptor

        self.device = device
        pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        // 76 verts x 24 B = 1.8 KB per pass region; 64 KB leaves room for
        // any denser mesh and both canonical-lock regions.
        vertexBuffer = device.makeBuffer(length: 64 * 1024, options: .storageModeShared)!
        alphaBuffer = device.makeBuffer(length: 64 * 1024, options: .storageModeShared)!
    }

    /// Rounds `bytes` up to a 256-byte boundary — the safe alignment for
    /// binding sub-ranges of a vertex/attribute buffer.
    private static func alignedStride(_ bytes: Int) -> Int {
        (bytes + 255) / 256 * 256
    }

    /// Encodes the morph mesh draw(s). Returns false (drawing nothing) when
    /// the payload doesn't fit the cached buffers; the caller's background
    /// quad remains correct in that case.
    ///
    /// Linear mesh (`usesCanonicalTargets == false`): one indexed draw of
    /// the shared lerped geometry, sampling mix(A, B, morphBlend).
    ///
    /// Canonical-lock mesh: the same index buffer drawn twice over two
    /// vertex regions — pass A (positionsA, featherAlphaA) at full
    /// edgeAlpha, then pass B (positionsB, featherAlphaB) at
    /// edgeAlpha·morphBlend. At edgeAlpha = 1 the composite is exactly
    /// (1−t)·warpedA + t·warpedB, matching the single-pass mix.
    func encode(
        into encoder: MTLRenderCommandEncoder,
        mesh: MorphMeshData,
        meshKey: String,
        morphBlend: Float,
        edgeAlpha: Float,
        sampler: MTLSamplerState,
        textureA: MTLTexture,
        textureB: MTLTexture,
        cameraZoom: Float = 1,
        cameraPan: SIMD2<Float> = [0, 0]
    ) -> Bool {
        let split = mesh.usesCanonicalTargets
        let floats: [Float]
        let floatsPerRegion: Int
        if split {
            let regions = mesh.interleavedVerticesSplit()
            floats = regions.payload
            floatsPerRegion = regions.floatsPerRegion
        } else {
            floats = mesh.interleavedVertices()
            floatsPerRegion = floats.count
        }
        let vertexBytes = floats.count * MemoryLayout<Float>.stride
        guard vertexBytes > 0, vertexBytes <= vertexBuffer.length else { return false }

        let alphas = split ? mesh.featherAlphaA + mesh.featherAlphaB : mesh.featherAlphaA
        let alphaBytes = alphas.count * MemoryLayout<Float>.stride
        guard alphaBytes > 0, alphaBytes <= alphaBuffer.length else { return false }

        let indexCount = mesh.triangleIndices.count
        guard indexCount >= 3 else { return false }
        let indexBuffer: MTLBuffer
        if let cached = indexCache, cached.key == meshKey, cached.indexCount == indexCount {
            indexBuffer = cached.buffer
        } else {
            guard let built = mesh.triangleIndices.withUnsafeBytes({ raw in
                device.makeBuffer(bytes: raw.baseAddress!, length: indexCount * MemoryLayout<UInt16>.stride)
            }) else { return false }
            indexBuffer = built
            indexCache = (meshKey, built, indexCount)
        }

        memcpy(vertexBuffer.contents(), floats, vertexBytes)
        vertexBuffer.didModifyRange(0..<vertexBytes)
        memcpy(alphaBuffer.contents(), alphas, alphaBytes)
        alphaBuffer.didModifyRange(0..<alphaBytes)

        // Per-pass region strides, 256-byte aligned for buffer-offset binding.
        let vertexRegionStride = Self.alignedStride(floatsPerRegion * MemoryLayout<Float>.stride)
        let alphaRegionStride = Self.alignedStride(mesh.positionsA.count * MemoryLayout<Float>.stride)
        guard split == false || (2 * vertexRegionStride <= vertexBuffer.length
                                 && 2 * alphaRegionStride <= alphaBuffer.length)
        else { return false }

        func drawPass(_ pass: Int, passSelect: Float, blend: Float, alpha: Float) {
            var uniforms = MeshWarpUniforms(
                morphBlend: blend, edgeAlpha: alpha, passSelect: passSelect)
        uniforms.zoom = cameraZoom
        uniforms.pan = cameraPan
            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBuffer(vertexBuffer, offset: pass * vertexRegionStride, index: 0)
            encoder.setVertexBuffer(alphaBuffer, offset: pass * alphaRegionStride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MeshWarpUniforms>.stride, index: 0)
            encoder.setFragmentTexture(textureA, index: 0)
            encoder.setFragmentTexture(textureB, index: 1)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawIndexedPrimitives(
                type: .triangle,
                indexCount: indexCount,
                indexType: .uint16,
                indexBuffer: indexBuffer,
                indexBufferOffset: 0)
        }

        if split {
            // Pass A: texA warped to lerp(A→canonical), fully opaque under.
            drawPass(0, passSelect: 0, blend: 0, alpha: edgeAlpha)
            // Pass B: texB warped to lerp(B→canonical), over it at weight t.
            drawPass(1, passSelect: 1, blend: morphBlend, alpha: edgeAlpha * morphBlend)
        } else {
            drawPass(0, passSelect: 0, blend: morphBlend, alpha: edgeAlpha)
        }
        return true
    }
}
