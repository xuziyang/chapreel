import AppKit
import CLibmpv
import OpenGL.GL3
import QuartzCore
import SwiftUI

private func mpvOpenGLGetProcAddress(
    _ ctx: UnsafeMutableRawPointer?,
    _ name: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
    guard let name else { return nil }
    let symbolName = String(cString: name) as CFString
    guard let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString) else {
        return nil
    }
    return CFBundleGetFunctionPointerForName(bundle, symbolName)
}

private struct WeakLayerBox: @unchecked Sendable {
    weak var layer: MPVOpenGLLayer?
}

private func mpvRenderUpdateCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let layer = Unmanaged<MPVOpenGLLayer>.fromOpaque(ctx).takeUnretainedValue()
    let box = WeakLayerBox(layer: layer)
    DispatchQueue.main.async {
        box.layer?.setNeedsDisplay()
    }
}

/// CoreAnimation OpenGL layer driving `libmpv`'s `vo=libmpv` render context.
public final class MPVOpenGLLayer: CAOpenGLLayer, @unchecked Sendable {
    private let lock = NSLock()
    private var mpvHandle: OpaquePointer?
    private var renderContext: OpaquePointer?
    private var cglContext: CGLContextObj?

    public override init() {
        super.init()
        isAsynchronous = false
        autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
    }

    public override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        detachRenderContext()
    }

    public func attach(mpv: OpaquePointer) {
        lock.lock()
        let isSameHandle = mpvHandle == mpv
        if !isSameHandle {
            let oldRenderCtx = renderContext
            let oldCGL = cglContext
            renderContext = nil
            mpvHandle = mpv
            lock.unlock()
            freeRenderContext(oldRenderCtx, cglContext: oldCGL)
        } else {
            lock.unlock()
        }

        let box = WeakLayerBox(layer: self)
        DispatchQueue.main.async {
            box.layer?.setNeedsDisplay()
        }
    }

    /// Destroys `mpv_render_context` safely before `mpv_terminate_destroy` is called.
    public func detachRenderContext() {
        lock.lock()
        let oldRenderCtx = renderContext
        let oldCGL = cglContext
        renderContext = nil
        mpvHandle = nil
        cglContext = nil
        lock.unlock()

        freeRenderContext(oldRenderCtx, cglContext: oldCGL)
    }

    public override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let attributes: [CGLPixelFormatAttribute] = [
            kCGLPFAAccelerated,
            kCGLPFAOpenGLProfile,
            CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFADoubleBuffer,
            kCGLPFAAllowOfflineRenderers,
            CGLPixelFormatAttribute(0)
        ]
        var pixelFormat: CGLPixelFormatObj?
        var numPixelFormats: GLint = 0
        CGLChoosePixelFormat(attributes, &pixelFormat, &numPixelFormats)
        if let pixelFormat {
            return pixelFormat
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    public override func canDraw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) -> Bool {
        lock.lock()
        let ready = mpvHandle != nil
        lock.unlock()
        return ready
    }

    public override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        CGLSetCurrentContext(ctx)

        lock.lock()
        cglContext = ctx
        let handle = mpvHandle
        var rc = renderContext
        lock.unlock()

        if rc == nil, let handle {
            rc = createRenderContext(for: handle)
            if let rc {
                lock.lock()
                if mpvHandle == handle && renderContext == nil {
                    renderContext = rc
                } else {
                    lock.unlock()
                    freeRenderContext(rc, cglContext: ctx)
                    return
                }
                lock.unlock()
            }
        }

        let width = GLint(max(0, bounds.width * contentsScale))
        let height = GLint(max(0, bounds.height * contentsScale))

        if let rc, width > 0, height > 0 {
            var fboID: GLint = 0
            glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fboID)

            var fbo = mpv_opengl_fbo(
                fbo: fboID,
                w: width,
                h: height,
                internal_format: 0
            )
            var flipY: CInt = 1

            withUnsafeMutablePointer(to: &fbo) { fboPtr in
                withUnsafeMutablePointer(to: &flipY) { flipPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_OPENGL_FBO,
                            data: UnsafeMutableRawPointer(fboPtr)
                        ),
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_FLIP_Y,
                            data: UnsafeMutableRawPointer(flipPtr)
                        ),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    _ = mpv_render_context_render(rc, &params)
                }
            }
            glFlush()
        } else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
            glFlush()
        }

        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    }

    private func createRenderContext(for handle: OpaquePointer) -> OpaquePointer? {
        var initParams = mpv_opengl_init_params(
            get_proc_address: mpvOpenGLGetProcAddress,
            get_proc_address_ctx: nil
        )
        var advControl: CInt = 1
        var createdContext: OpaquePointer?

        let status: CInt = "opengl".withCString { apiPtr in
            withUnsafeMutablePointer(to: &initParams) { initPtr in
                withUnsafeMutablePointer(to: &advControl) { advPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_API_TYPE,
                            data: UnsafeMutableRawPointer(mutating: apiPtr)
                        ),
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,
                            data: UnsafeMutableRawPointer(initPtr)
                        ),
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_ADVANCED_CONTROL,
                            data: UnsafeMutableRawPointer(advPtr)
                        ),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    return mpv_render_context_create(&createdContext, handle, &params)
                }
            }
        }

        guard status >= 0, let createdContext else {
            return nil
        }

        mpv_render_context_set_update_callback(
            createdContext,
            mpvRenderUpdateCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        return createdContext
    }

    private func freeRenderContext(_ rc: OpaquePointer?, cglContext: CGLContextObj?) {
        guard let rc else { return }
        mpv_render_context_set_update_callback(rc, nil, nil)
        if let cglContext {
            CGLSetCurrentContext(cglContext)
        }
        mpv_render_context_free(rc)
        if cglContext != nil {
            CGLSetCurrentContext(nil)
        }
    }
}

/// Layer-backed NSView hosting an `MPVOpenGLLayer` for `libmpv` playback.
@MainActor
public final class MPVVideoView: NSView {
    public var openGLLayer: MPVOpenGLLayer {
        guard let glLayer = layer as? MPVOpenGLLayer else {
            let fallback = MPVOpenGLLayer()
            layer = fallback
            return fallback
        }
        return glLayer
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func makeBackingLayer() -> CALayer {
        let glLayer = MPVOpenGLLayer()
        glLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        return glLayer
    }

    public override func layout() {
        super.layout()
        updateLayerScale()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerScale()
    }

    private func updateLayerScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        openGLLayer.contentsScale = scale
        openGLLayer.setNeedsDisplay()
    }
}

/// SwiftUI wrapper around `MPVVideoView` that binds the OpenGL render layer to `LibMPVEngine`.
public struct MPVVideoRepresentable: NSViewRepresentable {
    public let engine: LibMPVEngine

    public init(engine: LibMPVEngine) {
        self.engine = engine
    }

    public func makeNSView(context: Context) -> MPVVideoView {
        let view = MPVVideoView(frame: .zero)
        engine.attach(renderLayer: view.openGLLayer)
        return view
    }

    public func updateNSView(_ nsView: MPVVideoView, context: Context) {
        engine.attach(renderLayer: nsView.openGLLayer)
    }
}
