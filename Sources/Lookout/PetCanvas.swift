import AppKit
import Metal
import QuartzCore
import simd

/// Native Metal pipeline. Every vertex carries its original sampled sRGB fur
/// color, plus jaw, pucker, spread, lid and smile offsets in model space.
final class RooRenderer {
    private struct Uniform {
        var transform: simd_float4x4
        var shapes: SIMD4<Float>
        var camera: SIMD4<Float>
        var projection: SIMD4<Float>
    }
    private struct Buffers {
        var vertices, triangles: MTLBuffer
    }
    let device: MTLDevice
    let mesh: RooMesh
    let silhouette: PetSilhouette
    private let buffers: [Buffers]
    private let commands: MTLCommandQueue
    private let pipeline, floorPipeline: MTLRenderPipelineState
    private let depthTest: MTLDepthStencilState
    private var depth, color: MTLTexture?
    private let samples: Int
    private let inFlight = DispatchSemaphore(value: 2)
    private static let program = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 p, rgb, jaw, round, wide, blink, smile; };
    struct Uniform { float4x4 world; float4 shapes; float4 cam; float4 proj; };
    struct Point { float4 position [[position]]; half4 color; };
    vertex Point roo(uint id [[vertex_id]], const device Vertex *v [[buffer(0)]], constant Uniform &u [[buffer(1)]]) {
        Vertex a = v[id];
        float4 p = a.p + a.jaw*u.shapes.x + a.round*u.shapes.y + a.wide*u.shapes.z + a.blink*u.shapes.w + a.smile*u.cam.w;
        p = u.world*p;
        return { float4((p.xy-u.cam.xy)*u.proj.xy/u.cam.z,0.52-p.z*0.00027,1),half4(a.rgb) };
    }
    fragment half4 surface(Point p [[stage_in]]) { return p.color; }
    struct Ground { float4 position [[position]]; float2 p; float visibility; };
    vertex Ground shadow(uint id [[vertex_id]], constant Uniform &u [[buffer(1)]]) {
        float2 v = float2(id%2,id/2);
        float2 p = v*float2(3560,900)+float2(-245,2515);
        return { float4((p-u.cam.xy)*u.proj.xy/u.cam.z,0.97,1),p,u.proj.z };
    }
    float shade(float2 p,float2 anchor,float2 rad,float slope) {
        float2 xy=p-anchor; xy.y-=slope*xy.x;
        return exp(-dot(xy/rad,xy/rad));
    }
    fragment half4 contact(Ground g [[stage_in]]) {
        float2 p=g.p;
        float a=.27*shade(p,float2(1860,3070),float2(670,77),0.18)
          + .22*shade(p,float2(2370,2920),float2(716,59),0.12)
          + .15*shade(p,float2(880,2852),float2(610,61),0.11)
          + .12*shade(p,float2(1630,2900),float2(976,212),0.10);
        return half4(half4(.16,.10,.07,1)*half(a*g.visibility));
    }
    """
    init(data:Data) throws {
        let info = try RooMesh(data:data)
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw RooMesh.Problem.noGPU }
        mesh = info
        silhouette = PetSilhouette(mesh: info, data: data)
        self.device = device
        commands = queue
        let count = device.supportsTextureSampleCount(4) ? 4 : 1
        samples = count
        let lib = try device.makeLibrary(source:Self.program, options:nil)
        func build(_ vert:String, _ pix:String) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name:vert)
            d.fragmentFunction = lib.makeFunction(name:pix)
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            d.depthAttachmentPixelFormat = .depth32Float
            d.rasterSampleCount = count
            if pix == "contact", let blend = d.colorAttachments[0] {
                blend.isBlendingEnabled = true
                blend.sourceRGBBlendFactor = .one
                blend.sourceAlphaBlendFactor = .one
                blend.destinationRGBBlendFactor = .oneMinusSourceAlpha
                blend.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor:d)
        }
        pipeline = try build("roo","surface")
        floorPipeline = try build("shadow","contact")
        let state = MTLDepthStencilDescriptor()
        state.depthCompareFunction = .lessEqual
        state.isDepthWriteEnabled = true
        guard let test = device.makeDepthStencilState(descriptor:state) else { throw RooMesh.Problem.noGPU }
        depthTest = test
        buffers = try data.withUnsafeBytes { bytes in
            guard let ptr = bytes.baseAddress else { throw RooMesh.Problem.invalidGeometry }
            return try info.ranges.map { ranges in
                func buffer(_ r:Range<Int>) throws -> MTLBuffer {
                    guard let result = device.makeBuffer(bytes:ptr.advanced(by:r.lowerBound),length:r.count,options:.storageModeShared) else {
                        throw RooMesh.Problem.noGPU
                    }
                    return result
                }
                return try Buffers(vertices:buffer(ranges.vertices),triangles:buffer(ranges.triangles))
            }
        }
    }

    @discardableResult
    func render(_ frame:RooFrame, into target:MTLTexture, drawable:CAMetalDrawable? = nil,
                camera:SIMD3<Float> = [1480,1620,3600], clear:MTLClearColor = MTLClearColorMake(0,0,0,0)) -> Bool {
        guard inFlight.wait(timeout:drawable == nil ? .distantFuture : .now()) == .success else { return false }
        var committed = false
        defer { if !committed { inFlight.signal() } }
        guard let cmd = commands.makeCommandBuffer() else { return false }
        if depth?.width != target.width || depth?.height != target.height || (samples > 1 && color == nil) {
            func attachment(_ format:MTLPixelFormat) -> MTLTexture? {
                let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:target.width,height:target.height,mipmapped:false)
                if samples > 1 { desc.textureType = .type2DMultisample }
                desc.sampleCount = samples
                desc.storageMode = .private
                desc.usage = .renderTarget
                return device.makeTexture(descriptor:desc)
            }
            depth = attachment(.depth32Float)
            if samples > 1 { color = attachment(.bgra8Unorm) }
        }
        guard let depth, let output = samples > 1 ? color : target else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = clear
        if samples > 1 {
            pass.colorAttachments[0].resolveTexture = target
            pass.colorAttachments[0].storeAction = .multisampleResolve
        } else { pass.colorAttachments[0].storeAction = .store }
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard let enc = cmd.makeRenderCommandEncoder(descriptor:pass) else { return false }
        var uniforms = Uniform(transform:matrix_identity_float4x4,shapes:frame.weights,camera:SIMD4(camera,frame.smile),
                               projection: SIMD4(2*Float(target.height)/Float(target.width),-2,frame.shadow,0))
        enc.setDepthStencilState(depthTest)
        enc.setRenderPipelineState(floorPipeline)
        enc.setVertexBytes(&uniforms,length:MemoryLayout<Uniform>.stride,index:1)
        enc.drawPrimitives(type:.triangleStrip,vertexStart:0,vertexCount:4)
        enc.setRenderPipelineState(pipeline)
        for (i,part) in mesh.parts.enumerated() {
            uniforms.transform = frame.matrices[part.name] ?? matrix_identity_float4x4
            enc.setVertexBytes(&uniforms,length:MemoryLayout<Uniform>.stride,index:1)
            enc.setVertexBuffer(buffers[i].vertices,offset:0,index:0)
            enc.drawIndexedPrimitives(type:.triangle,indexCount:part.indices,indexType:.uint32,indexBuffer:buffers[i].triangles,indexBufferOffset:0)
        }
        enc.endEncoding()
        if let drawable { cmd.present(drawable) }
        cmd.addCompletedHandler { [inFlight] _ in inFlight.signal() }
        committed = true
        cmd.commit()
        if drawable == nil { cmd.waitUntilCompleted(); return cmd.status == .completed }
        return true
    }
}

/// One producer on the main actor, one serial Metal consumer. The lock only
/// protects the latest small pose and a flag, never a layer or GPU operation.
final class RooPresenter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Lookout.pet.frames", qos: .userInitiated,
                                      autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var latest: PetPose?
    private var rendered: RooFrame?

    func contains(_ point: NSPoint) -> Bool {
        let last = lock.withLock { rendered }
        return renderer.silhouette.contains(x:point.x, y:point.y, frame:last)
    }
    private var busy = false
    private let layer: CAMetalLayer
    private let renderer: RooRenderer
    private var motion = RooAnimator() // accessed only on queue
    @MainActor private var size = CGSize.zero
    @MainActor private var scale: CGFloat = 0

    init(renderer: RooRenderer, layer: CAMetalLayer) {
        self.renderer = renderer
        self.layer = layer
    }

    @MainActor func cancelPending() { lock.withLock { latest = nil } }

    @MainActor @discardableResult
    func submit(_ pose: PetPose, size: CGSize, scale: CGFloat) -> Bool {
        let idle = lock.withLock {
            latest = pose
            guard !busy else { return false }
            busy = true
            return true
        }
        guard idle else { return false }
        // AppKit owns layer configuration. Change it only between acquisitions,
        // and don't read layer state on every audio/animation tick.
        if self.size != size || self.scale != scale {
            layer.contentsScale = scale
            layer.drawableSize = size
            self.size = size
            self.scale = scale
        }
        queue.async { [self] in
            defer { lock.withLock { latest = nil; busy = false } }
            // nextDrawable can wait even when the GPU command queue is empty.
            // Sample the newest mouth position *after* that wait, not before.
            guard let drawable = layer.nextDrawable(),
                  let current = lock.withLock({ latest }) else { return }
            let frame = motion.sample(current, parts: renderer.mesh.parts)
            if renderer.render(frame, into: drawable.texture, drawable: drawable) {
                lock.withLock { rendered = frame }
            }
        }
        return true
    }
}

@MainActor final class PetCanvas: NSView {
    private let view = CAMetalLayer()
    private var presenter: RooPresenter?
    private(set) var preparing = true

    private nonisolated static func loadRenderer() throws -> RooRenderer {
        let asset = Bundle.main.url(forResource:"Kangaroo",withExtension:"rig")
        #if DEBUG
        let url = asset ?? URL(fileURLWithPath:#filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Kangaroo.rig")
        #else
        guard let url = asset else { throw RooMesh.Problem.missingResources }
        #endif
        return try RooRenderer(data:Data(contentsOf:url,options:.mappedIfSafe))
    }

    override init(frame:NSRect) {
        super.init(frame:frame)
        view.pixelFormat = .bgra8Unorm
        view.isOpaque = false
        view.backgroundColor = NSColor.clear.cgColor
        view.colorspace = CGColorSpace(name:CGColorSpace.sRGB)
        view.framebufferOnly = true
        view.allowsNextDrawableTimeout = true
        // Keep the Metal drawable off the NSView backing layer. AppKit may
        // reconfigure that backing when the window moves or changes scale.
        // Composite premultiplied pixels over a separate clear host instead.
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        view.frame = bounds
        view.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        layer?.addSublayer(view)
        // The user can first enable the pet in the middle of a voice session.
        // File I/O, shader compilation and mesh uploads must not block it.
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try PetCanvas.loadRenderer() }
            await self?.prepared(result)
        }
    }

    private func prepared(_ result: sending Result<RooRenderer, Error>) {
        preparing = false
        switch result {
        case .success(let renderer):
            view.device = renderer.device
            presenter = RooPresenter(renderer: renderer, layer: view)
        case .failure(let error):
            NSLog("Lookout – 桌宠启动失败 %@",error.localizedDescription)
            let label = NSTextField(labelWithString:"桌宠资源不可用，请检查安装包")
            label.frame = bounds
            label.alignment = .center
            label.autoresizingMask = [.width,.height]
            addSubview(label)
        }
    }
    required init?(coder:NSCoder) { fatalError("PetCanvas is created programmatically") }
    override var isOpaque: Bool { false }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.frame = bounds
        CATransaction.commit()
    }

    func containsPet(at point: NSPoint) -> Bool {
        presenter?.contains(point) ?? false
    }

    func cancelPending() { presenter?.cancelPending() }
    func show(_ pose:PetPose) {
        guard let presenter, bounds.width > 0, bounds.height > 0 else { return }
        // Bound the four-sample color/depth attachments on large displays.
        let scale = min(window?.backingScaleFactor ?? 2, 1536 / max(bounds.width,bounds.height))
        let size = CGSize(width:round(bounds.width*scale),height:round(bounds.height*scale))
        presenter.submit(pose, size: size, scale: scale)
    }
}
