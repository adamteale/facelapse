import AppKit
import Metal
import MetalKit
import ImageIO
import FacelapseCore

/// Real-time timelapse renderer: draws the playlist as aligned crops with a
/// cross-fade tail on each frame, at ~display refresh rate. Textures load
/// asynchronously with a forward prefetch window and LRU eviction.
final class TimelapseRenderer: NSObject, MTKViewDelegate {
    static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float blend;
            float blend2;
            float blend3;
            float zoom;
            float2 pan;
        };

        struct Varyings {
            float4 position [[position]];
            float2 uv;
        };

        // Fullscreen triangle, no buffers.
        vertex Varyings passthrough(uint vid [[vertex_id]]) {
            float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
            Varyings v;
            v.position = float4(p[vid], 0.0, 1.0);
            v.uv = float2(p[vid].x * 0.5 + 0.5, 0.5 - p[vid].y * 0.5);
            return v;
        }

        fragment float4 crossfade(Varyings v         [[stage_in]],
                                  texture2d<float> a [[texture(0)]],
                                  texture2d<float> b [[texture(1)]],
                                  constant Uniforms &u [[buffer(0)]],
                                  sampler s            [[sampler(0)]]) {
            // Camera drift: sample a zoomed/panned window (stays inside the
            // crop margin — no background fill needed).
            float2 uv = (v.uv - 0.5) / u.zoom + u.pan + 0.5;
            float4 c = a.sample(s, uv);
            if (u.blend > 0.001) {
                c = mix(c, b.sample(s, uv), u.blend);
            }
            return float4(c.rgb, 1.0);
        }

        // Temporal weighted mix ("never a single image", 2026-10-11): up to
        // three playlist frames blended by a normalized raised-cosine
        // kernel computed on the CPU (FacelapseCore.TemporalBlend). The
        // mesh-morph overlay still redraws the dominant pair's face.
        fragment float4 triblend(Varyings v          [[stage_in]],
                                 texture2d<float> a  [[texture(0)]],
                                 texture2d<float> b  [[texture(1)]],
                                 texture2d<float> c2 [[texture(2)]],
                                 constant Uniforms &u [[buffer(0)]],
                                 sampler s            [[sampler(0)]]) {
            float2 uv = (v.uv - 0.5) / u.zoom + u.pan + 0.5;
            float4 c = a.sample(s, uv) * u.blend
                     + b.sample(s, uv) * u.blend2
                     + c2.sample(s, uv) * u.blend3;
            return float4(c.rgb, 1.0);
        }
        """

    struct Uniforms {
        var blend: Float = 0      // triblend: weight of texture 0 (dominant)
        var blend2: Float = 0     // weight of texture 1
        var blend3: Float = 0     // weight of texture 2
        var zoom: Float = 1
        var pan: SIMD2<Float> = [0, 0]
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var triPipelineState: MTLRenderPipelineState?
    private let textureLoader: MTKTextureLoader

    /// Where crops and landmarks are read from. Tests point it at a sandbox.
    private let cache: CropCache

    // Playlist (chronological frames).
    private(set) var playlist: [Frame] = []
    var playlistCount: Int { playlist.count }

    // Playback state: `position` in playlist-frame units (fractional).
    private(set) var position: Double = 0
    var contentFPS: Double = Pacing().photosPerSecond { didSet { refreshFadeLength() } }
    /// Blend length in 60 Hz display frames.
    var fadeFrames: Double = Pacing().fadeFrames { didSet { refreshFadeLength() } }
    private var fadeLengthInFrameUnits: Double = 0.3

    /// Camera drift: slow zoom + pan sampled INSIDE the crop margin (no
    /// background fill needed). Deterministic per timeline position.
    var cameraDrift = false
    /// Tier-play compare stream: pin all texture loads to one tier
    /// ("fixed", "frontal", "relit-window"…), falling through the serve
    /// chain where the tier lacks the frame (and respecting the
    /// strangeness gate for frontal-derived pins). nil = serve normally.
    var streamTier: String?
    /// Tier-play follower: copies the master's position every draw — one
    /// clock, N synchronous streams rendered in lockstep. The
    /// master keeps its own playing advance; followers never advance.
    var positionFollower: TimelapseRenderer? {
        didSet { if positionFollower != nil { suppressPlayingNotifications = true } }
    }
    /// Tier-play sheet streams set this (via the follower didSet): a
    /// stream's clock must not rewrite the MAIN player's play/pause label.
    var suppressPlayingNotifications = false
    private var debugFollowerDraws = 0
    /// Single source of truth for playing state. Every mutation posts
    /// .facelapsePlaying so UI labels can't go stale — the end-of-playlist
    /// auto-pause used to mutate this silently (stale "Pause" label).
    private var _isPlaying = true
    /// Internal playing state. Accessible to the tier-play sheet (master
    /// clock control); follower streams post nothing when toggled so their
    /// playing state never leaks into the main player's UI labels.
    var isPlaying: Bool {
        get { _isPlaying }
        set {
            guard newValue != _isPlaying else { return }
            _isPlaying = newValue
            if !suppressPlayingNotifications {
                NotificationCenter.default.post(name: .facelapsePlaying, object: newValue)
                onPlayingChange?(newValue)
            }
        }
    }
    private var lastFrameDate: Double = 0
    var onFrameDate: ((String) -> Void)?
    var onFrameUNIX: ((Double) -> Void)?
    /// TEMP feature overlay: normalized (0–1, top-left origin) landmark
    /// dense points for the CURRENT frame (empty when it has none),
    /// emitted once per frame-index change for the SwiftUI debug overlay.
    var overlayHook: (([SIMD2<Float>]) -> Void)?
    private var lastOverlayIndex = -1
    /// Canonical view: the person's template geometry — overlay emits it
    /// verbatim (dots identical every frame, matching the baked pixels).
    var overlayTemplateProvider: (() -> [CGPoint]?)?

    /// Force the next draw tick to re-emit the current frame's overlay
    /// points (the emission is otherwise edge-triggered on index change —
    /// toggling the overlay while holding a frame would never fire).
    func requestOverlayPush() { lastOverlayIndex = -1 }

    /// The frame currently DOMINATING the temporal mix (largest kernel
    /// weight) — what the compare grid and labels should present.
    var currentDominantFrame: Frame? {
        guard !playlist.isEmpty else { return nil }
        let ws = TemporalBlend.weights(
            position: min(position, Double(playlist.count - 1)),
            count: playlist.count, halfWidth: fadeLengthInFrameUnits)
        let idx = ws.first?.index ?? min(playlist.count - 1, Int(position))
        return playlist.indices.contains(idx) ? playlist[idx] : nil
    }

    // Texture cache.
    private var textures: [String: MTLTexture] = [:]
    private var touchOrder: [String] = []
    private var inflight: Set<String> = []
    private let textureLock = NSLock()
    private let maxTextures = 96
    private let prefetchAhead = 6
    private var samplerState: MTLSamplerState?

    // Mesh-warp morph state (see MeshWarp.swift). Memos are keyed by
    // faceUUID and guarded by textureLock like the texture dict: the async
    // warm path writes them off-thread, draw() reads them on-thread.
    private enum LandmarkMemoEntry {
        case pending              // async landmark lookup in flight
        case ready([CGPoint])
        case failed               // lookup failed; stays failed this session
    }
    private var landmarkMemo: [String: LandmarkMemoEntry] = [:]
    private var meshMemo: [String: CanonicalFaceMesh] = [:]
    private var meshOverlay: MeshWarpOverlay?

    /// Canonical-lock pose normalization for morph fades. When true, each
    /// pass's destination geometry lerps from its own landmarks toward the
    /// pair mesh's reference layout (`CanonicalFaceMesh.points`) on a
    /// triangle ramp k(t) = min(2t, 2(1-t)) — both faces meet exactly at
    /// the canonical pose mid-fade ("nose centered") instead of at a
    /// halfway sheared geometry, then return to their own poses at the
    /// fade's ends. Default false: the original shared linear-lerp morph.

    init(cache: CropCache = CropCache()) {
        self.cache = cache
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else {
            fatalError("Metal unavailable on this machine")
        }
        self.device = device
        self.commandQueue = queue
        self.textureLoader = MTKTextureLoader(device: device)

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            fatalError("Shader compile error: \(error)")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "passthrough")
        descriptor.fragmentFunction = library.makeFunction(name: "crossfade")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            fatalError("Pipeline error: \(error)")
        }
        do {
            meshOverlay = try MeshWarpOverlay(device: device)
        } catch {
            // Morphing is an enhancement: on any pipeline failure fall back
            // to the plain crossfade quad instead of crashing.
            NSLog("facelapse: mesh warp unavailable, morphs disabled: \(error)")
            meshOverlay = nil
        }
        // Tri-blend pipeline for the temporal mix; falls back to the legacy
        // crossfade quad if unavailable.
        let triDescriptor = descriptor.copy() as! MTLRenderPipelineDescriptor
        triDescriptor.fragmentFunction = library.makeFunction(name: "triblend")
        if triDescriptor.fragmentFunction != nil {
            do {
                triPipelineState = try device.makeRenderPipelineState(
                    descriptor: triDescriptor)
            } catch {
                NSLog("facelapse: triblend pipeline unavailable: \(error)")
                triPipelineState = nil
            }
        }
        super.init()
        refreshFadeLength()
    }

    func adopt(_ pacing: Pacing) {
        contentFPS = pacing.photosPerSecond
        fadeFrames = pacing.fadeFrames
    }

    private func refreshFadeLength() {
        // A playlist frame lasts 1/contentFPS seconds = 60/contentFPS display
        // frames at 60 Hz. The fade knob IS the temporal-kernel half-width in
        // display frames (TemporalBlend): L = fadeFrames / displayFPF, capped
        // at 1.9 slots so at most 3 frames are ever live in the tri-blend.
        // L ≥ 1.0 ⇒ never a single frame on screen (the 2026-10-11 design);
        // L > 1.5 ⇒ three frames mixed.
        // Shared mapping with the exporter (TemporalBlend.halfWidth) — the
        // ExporterFadeParityTests pin it. L ≤ 1.4 ⇒ ≤3 frames live.
        fadeLengthInFrameUnits = TemporalBlend.halfWidth(
            fadeFrames: fadeFrames, contentFPS: contentFPS)
    }

    /// Compiles the Metal source against the default device. The shader
    /// source is a runtime STRING the Swift compiler cannot see — shader
    /// edits must be validated here (the 2026-10-11 Uniforms mismatch
    /// crashed the app on first person selection). Wired to the player's
    /// --check-shaders startup flag.
    static func validateShaders(
        device: MTLDevice = MTLCreateSystemDefaultDevice()!
    ) -> String? {
        do {
            _ = try device.makeLibrary(source: shaderSource, options: nil)
            return nil
        } catch {
            return "\(error)"
        }
    }

    // MARK: - Setup

    func setPlaylist(_ frames: [Frame], preservePosition: Bool = false) {
        let fraction = playlistCount > 1 ? position / Double(max(1, playlistCount - 1)) : 0
        playlist = frames
        position = preservePosition
            ? fraction * Double(max(0, frames.count - 1)) : 0
        let keep = Set(frames.map { $0.faceUUID })
        for key in textures.keys where !keep.contains(key) {
            textures.removeValue(forKey: key)   // evicted playlist frames drop out
        }
        touchOrder.removeAll { !keep.contains($0) }
        inflight = inflight.filter { keep.contains($0) }
        textureLock.lock()
        landmarkMemo = landmarkMemo.filter { keep.contains($0.key) }
        meshMemo = meshMemo.filter { keep.contains($0.key) }
        textureLock.unlock()
        for frame in frames.prefix(2) {
            syncTexture(for: frame)
        }
    }

    /// Toggle play/pause; restart from the start if at the end.
    @discardableResult
    func togglePlaying() -> Bool {
        if !isPlaying && position >= Double(playlist.count - 1) && playlistCount > 1 {
            position = 0
        }
        isPlaying = !isPlaying
        return isPlaying
    }
    /// Drop all cached textures; the next draw re-decodes from disk
    /// (used when the color tier flips under the player).
    func reloadTextures() {
        textureLock.lock()
        textures.removeAll()
        touchOrder.removeAll()
        inflight.removeAll()
        denseMemo.removeAll()
        textureGeneration += 1  // orphan in-flight loads from the old tier
        textureLock.unlock()
        if !playlist.isEmpty {
            let index = min(playlist.count - 1, Int(position.rounded(.down)))
            _ = syncTexture(for: playlist[index])
        }
    }

    func setPlaying(_ playing: Bool) {
        isPlaying = playing
    }
    func pause() { isPlaying = false }
    var onPlayingChange: ((Bool) -> Void)?

    func scrub(to index: Double) {
        position = max(0, min(Double(max(0, playlist.count - 1)), index))
    }

    // MARK: - Textures

    private func texture(for frame: Frame) -> MTLTexture? {
        textureLock.lock()
        defer { textureLock.unlock() }
        guard let tex = textures[frame.faceUUID] else { return nil }
        touch(frame.faceUUID)
        return tex
    }

    private func touch(_ faceUUID: String) {
        touchOrder.removeAll { $0 == faceUUID }
        touchOrder.append(faceUUID)
    }

    private func loadTexture(for frame: Frame) -> (data: Data, image: CGImage)? {
        let url = cache.playbackURL(
            for: frame, preferRaw: CropCache.preferRawTier, pinTier: streamTier)
        guard let data = try? Data(contentsOf: url),
              let image = CGImage.fromJPEGData(data)
        else { return nil }
        return (data, image)
    }

    /// Pixel values as stored. Left to itself the loader has Metal turn them
    /// into linear light, which nothing turns back: the player then showed
    /// every photo darker and harsher than it is.
    private static let textureOptions: [MTKTextureLoader.Option: Any] = [
        .textureUsage: Int(MTLTextureUsage.shaderRead.rawValue), .SRGB: false]

    private func syncTexture(for frame: Frame) -> MTLTexture? {
        guard let loaded = loadTexture(for: frame) else { return nil }
        guard let tex = try? textureLoader.newTexture(
            cgImage: loaded.image,
            options: Self.textureOptions)
        else { return nil }
        textureLock.lock()
        textures[frame.faceUUID] = tex
        touch(frame.faceUUID)
        textureLock.unlock()
        evictIfNeeded()
        return tex
    }

    /// Bumped on reloadTextures: async loads capture it at request time and
    /// discard their result if a reload happened mid-flight — otherwise a
    /// stale-tier texture lands AFTER the clear and its non-nil presence
    /// blocks every later re-read (tier flips appeared to do nothing).
    private var textureGeneration = 0

    private func requestTextureAsync(for frame: Frame) {
        textureLock.lock()
        if textures[frame.faceUUID] != nil || inflight.contains(frame.faceUUID) {
            textureLock.unlock()
            return
        }
        inflight.insert(frame.faceUUID)
        let generation = textureGeneration
        textureLock.unlock()

        let loader = textureLoader
        let pinTier = streamTier
        DispatchQueue.global(qos: .userInitiated).async { [weak self, cache] in
            let loaded = cache.playbackURLReadback(for: frame, preferRaw: CropCache.preferRawTier, pinTier: pinTier)
            var newTexture: MTLTexture?
            if let image = loaded.image {
                newTexture = try? loader.newTexture(
                    cgImage: image,
                    options: Self.textureOptions)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.textureLock.lock()
                defer { self.textureLock.unlock() }
                guard generation == self.textureGeneration else {
                    self.inflight.remove(frame.faceUUID)
                    return  // stale tier — a reload happened; drop, don't insert
                }
                self.inflight.remove(frame.faceUUID)
                if let tex = newTexture {
                    self.textures[frame.faceUUID] = tex
                    self.touch(frame.faceUUID)
                }
                self.evictIfNeeded()
            }
        }
    }

    private func evictIfNeeded() {
        while textures.count > maxTextures, let oldest = touchOrder.first {
            textures.removeValue(forKey: oldest)
            touchOrder.removeFirst()
        }
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard !playlist.isEmpty else { return }

        // Tier-play follower: the master's DOMINANT frame (floored) — the
        // judge panels show ONE clean frame each (the master keeps its own
        // tri-blend/morph look; a fractional master position would ghost
        // every panel with a cross-fade of two dates — 'all look bad and
        // smeared', 2026-10-13).
        if let master = positionFollower {
            position = master.position.rounded(.down)
            debugFollowerDraws += 1
            if debugFollowerDraws % 120 == 1 {
                SelectDebug.log("follow: pos=\(String(format: "%.1f", position)) " +
                    "master=\(String(format: "%.1f", master.position)) " +
                    "textures=\(textures.count) view=\(Int(view.drawableSize.width))x\(Int(view.drawableSize.height))")
            }
        }

        if isPlaying {
            position += contentFPS / 60.0
            if position >= Double(playlist.count - 1) {
                position = Double(playlist.count - 1)
                isPlaying = false  // reached the end; hold the last frame
                onPlayingChange?(false)
            }
        }

        let count = playlist.count
        // Temporal weighted mix (TemporalBlend): up to three frames with
        // normalized weights; `index` below is the DOMINANT frame (drives
        // the date label, overlay emission, and mesh morph anchor).
        let ws = TemporalBlend.weights(
            position: position, count: count, halfWidth: fadeLengthInFrameUnits)
        let index = ws.first?.index ?? min(count - 1, Int(position.rounded(.down)))
        let secondIndex = ws.count > 1 ? ws[1].index : index
        let thirdIndex = ws.count > 2 ? ws[2].index : secondIndex
        let w0: Float = ws.count > 0 ? Float(ws[0].weight) : 1
        let w1: Float = ws.count > 1 ? Float(ws[1].weight) : 0
        let w2: Float = ws.count > 2 ? Float(ws[2].weight) : 0
        let blend = w1 / max(w0 + w1, 1e-6)   // dominant-pair progress (morph t)
        let nextIndex = secondIndex

        // The photos on show first: after a jump while paused, nothing else
        // would load them and an old photo would stay up under the new date.
        for shown in ws where shown.index < count {
            requestTextureAsync(for: playlist[shown.index])
        }
        // Prefetch forward window.
        (1..<max(2, prefetchAhead)).forEach { offset in
            let j = index + offset
            if j < count { requestTextureAsync(for: playlist[j]) }
        }
        // Warm the landmark memo across the same window so an upcoming
        // crossfade finds both sides ready. First sight marks the entry
        // pending and kicks one async lookup; that frame stays on the quad
        // path, later frames are morph-eligible.
        (1..<max(2, prefetchAhead)).forEach { offset in
            let j = index + offset
            if j < count { _ = memoizedLandmarks(for: playlist[j]) }
        }

        let current = texture(for: playlist[index])
            ?? nearestLoadedTexture(backFrom: index)
        let nextTex = (index == nextIndex)
            ? current
            : (texture(for: playlist[nextIndex]) ?? nearestLoadedTexture(backFrom: index))
        // third live frame of the temporal mix (may equal nextTex; its
        // weight is 0 whenever the kernel leaves it out)
        var thirdTex: MTLTexture?
        if ws.count > 2, let t3 = texture(for: playlist[thirdIndex]) {
            thirdTex = t3
        }

        // Feathered linear morph: shared lerped geometry (ONE coherent face
        // at every t) + per-vertex hull feather. Non-rigid canonicalization
        // ("locked head") was tried and REMOVED 2026-10-09: a shared target
        // distorts expressions (mouth forced to template), a per-pair target
        // jitters between frames — the rigid alignment FaceAligner already
        // does IS the stable head; real pose correction needs 3D (S3/S1).
        var morphDraw: (mesh: MorphMeshData, key: String, texA: MTLTexture, texB: MTLTexture)? = nil
        if blend > 0.001, index != nextIndex {
            let frameA = playlist[index]
            let frameB = playlist[nextIndex]
            // Dense landmarks on both sides and a modest head turn, or the
            // pair just dissolves (morphPoints memoizes, so this is cheap).
            if abs(frameA.yaw - frameB.yaw) <= MorphMeshData.maxYawGap,
               let texA = texture(for: frameA), let texB = texture(for: frameB), texA !== texB,
               let pointsA = morphPoints(for: frameA),
               let pointsB = morphPoints(for: frameB),
               pointsA.count == pointsB.count,
               let mesh = canonicalMesh(for: frameA, points: pointsA) {
                morphDraw = MorphMeshData(
                    pointsA: pointsA, pointsB: pointsB, triangles: mesh.triangles,
                    size: DenseLandmarkSidecar.space,
                    t: Double(blend)
                ).map { ($0, frameA.faceUUID, texA, texB) }
            }
        }

        let frame = playlist[index]
        if index != lastOverlayIndex {
            lastOverlayIndex = index
            let pts: [CGPoint]?
            if CropCache.preferCanonicalTier, let provide = overlayTemplateProvider {
                pts = provide()  // template = the baked pixels' geometry
            } else {
                pts = morphPoints(for: frame)
            }
            if let pts, !pts.isEmpty {
                // Normalize by the canonical crop size (textures are the
                // same 512-class crops the geometry was measured on).
                let w: Float = 512, h: Float = 512
                let uv = pts.map { SIMD2<Float>(Float($0.x) / w, Float($0.y) / h) }
                overlayHook?(uv)
            } else {
                overlayHook?([])
            }
        }
        if abs(frame.dateUNIX - lastFrameDate) > 1e-9 {
            lastFrameDate = frame.dateUNIX
            let fmt = DateFormatter()
            fmt.dateFormat = "MMMM yyyy"
            onFrameDate?(fmt.string(from: Date(timeIntervalSince1970: frame.dateUNIX)))
            onFrameUNIX?(frame.dateUNIX)
        }

        guard let current, let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass)
        else { return }

        pass.colorAttachments[0].loadAction = .dontCare

        let useTri = triPipelineState != nil && (w2 > 0.001 || w1 > 0.001)
        if useTri {
            encoder.setRenderPipelineState(triPipelineState!)
        } else {
            encoder.setRenderPipelineState(pipelineState)
        }
        encoder.setFragmentTexture(current, index: 0)
        if let nextTex { encoder.setFragmentTexture(nextTex, index: 1) }
        if let thirdTex { encoder.setFragmentTexture(thirdTex, index: 2) }
        else { encoder.setFragmentTexture(nextTex, index: 2) }
        var uniforms = Uniforms(blend: useTri ? w0 : blend,
                                blend2: useTri ? w1 : 0,
                                blend3: useTri ? w2 : 0)
        if cameraDrift {
            let phase = position / Double(max(6, count)) * 2 * Double.pi
            uniforms.zoom = Float(1.08 + 0.02 * sin(phase * 1.31 + 1.0))
            uniforms.pan = SIMD2<Float>(
                Float(0.018 * sin(phase)),
                Float(0.012 * cos(phase * 0.83)))
        }
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        if samplerState == nil {
            samplerState = makeSampler()
        }
        if let samplerState { encoder.setFragmentSamplerState(samplerState, index: 0) }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        // Morph overlay: redraws the face interior as a warped A→B mesh on
        // top of the crossfaded background. The background quad still drew
        // the full crossfade, so the hull exterior (no landmarks to warp)
        // dissolves as before; the mesh's edgeAlpha ramps its contribution
        // in/out at the fade's ends where the warp displacement ~ 0. The
        // per-vertex feather alpha dissolves the mesh into the background
        // at the hull rim (no visible seam), and in canonical-lock mode the
        // overlay draws both passes' geometries (see MeshWarpOverlay.encode).
        if let morphDraw, let meshOverlay, let samplerState, w1 > 0.001 {
            let (zoom, pan) = cameraDrift
                ? (uniforms.zoom, uniforms.pan) : (Float(1), SIMD2<Float>(0, 0))
            _ = meshOverlay.encode(
                into: encoder, mesh: morphDraw.mesh, meshKey: morphDraw.key,
                morphBlend: blend,
                edgeAlpha: MorphMeshData.compositeAlpha(t: Double(blend)),
                sampler: samplerState,
                textureA: morphDraw.texA, textureB: morphDraw.texB,
                cameraZoom: zoom, cameraPan: pan)
        }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func makeSampler() -> MTLSamplerState? {
        let descriptor = MTLSamplerDescriptor()
        descriptor.minFilter = .linear
        descriptor.magFilter = .linear
        descriptor.mipFilter = .notMipmapped
        descriptor.sAddressMode = .clampToEdge
        descriptor.tAddressMode = .clampToEdge
        return device.makeSamplerState(descriptor: descriptor)
    }

    private func nearestLoadedTexture(backFrom index: Int) -> MTLTexture? {
        for i in stride(from: min(index, playlist.count - 1), through: 0, by: -1) {
            if let tex = texture(for: playlist[i]) { return tex }
        }
        return nil
    }

    /// MARK: - Mesh-warp landmarks

    /// Morph geometry: the MediaPipe 468-pt sidecar (nostril/mouth/brow-grade
    /// correspondence), or nil when the batch pass hasn't covered this frame,
    /// in which case its fades dissolve. Vision's 76-pt sidecars are never
    /// used here: their stored points don't line up with the picture.
    /// Memoized (negative results too): this runs per render tick.
    private var denseMemo: [String: [CGPoint]?] = [:]
    private func morphPoints(for frame: Frame) -> [CGPoint]? {
        textureLock.lock()
        if let memoed = denseMemo[frame.faceUUID] {
            textureLock.unlock()
            return memoed
        }
        textureLock.unlock()
        let dense = cache.denseLandmarks(faceUUID: frame.faceUUID)
        textureLock.lock()
        denseMemo[frame.faceUUID] = dense
        textureLock.unlock()
        return dense
    }

    /// Memoized 76-point landmarks for a frame's crop. A memo hit is free.
    /// On first sight: if the on-disk sidecar already exists, the lookup is
    /// a small JSON read done inline (once per face); otherwise the render
    /// thread NEVER runs Vision — the entry is marked pending, one
    /// background cropLandmarks call warms the sidecar + memo, and nil is
    /// returned so this frame uses the quad path.
    private func memoizedLandmarks(for frame: Frame) -> [CGPoint]? {
        textureLock.lock()
        if let entry = landmarkMemo[frame.faceUUID] {
            textureLock.unlock()
            switch entry {
            case .ready(let points): return points
            case .pending, .failed: return nil
            }
        }
        let sidecarExists = FileManager.default.fileExists(
            atPath: cache.landmarksURL(for: frame.faceUUID).path)
        textureLock.unlock()

        if sidecarExists {
            let points = cache.cropLandmarks(faceUUID: frame.faceUUID)
            textureLock.lock()
            landmarkMemo[frame.faceUUID] = points.map { LandmarkMemoEntry.ready($0) } ?? .failed
            textureLock.unlock()
            return points
        }

        textureLock.lock()
        landmarkMemo[frame.faceUUID] = .pending
        textureLock.unlock()
        let faceUUID = frame.faceUUID
        DispatchQueue.global(qos: .userInitiated).async { [weak self, cache] in
            let points = cache.cropLandmarks(faceUUID: faceUUID)
            guard let self else { return }
            self.textureLock.lock()
            self.landmarkMemo[faceUUID] = points.map { LandmarkMemoEntry.ready($0) } ?? .failed
            self.textureLock.unlock()
        }
        return nil
    }

    /// Canonical triangulation memoized per face — Delaunay over ~76 points
    /// runs at most once per face per session.
    private func canonicalMesh(for frame: Frame, points: [CGPoint]) -> CanonicalFaceMesh? {
        textureLock.lock()
        if let mesh = meshMemo[frame.faceUUID] {
            textureLock.unlock()
            return mesh
        }
        textureLock.unlock()
        let mesh = FaceLandmarks.mesh(for: points)
        textureLock.lock()
        meshMemo[frame.faceUUID] = mesh
        textureLock.unlock()
        return mesh
    }
}

private extension CGImage {
    static func fromJPEGData(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

extension CropCache {
    func playbackURLReadback(for frame: Frame, preferRaw: Bool, pinTier: String? = nil) -> (url: URL, image: CGImage?) {
        let url = playbackURL(for: frame, preferRaw: preferRaw, pinTier: pinTier)
        guard let data = try? Data(contentsOf: url) else { return (url, nil) }
        return (url, CGImage.fromJPEGData(data))
    }
}
