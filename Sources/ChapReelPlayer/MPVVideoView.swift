import AppKit
import ChapReelCore
import CLibmpv
import Darwin
import OpenGL.GL3
import QuartzCore
import SwiftUI

private func mpvOpenGLGetProcAddress(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let name else { return nil }
    if let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString),
       let fn = CFBundleGetFunctionPointerForName(bundle, String(cString: name) as CFString) {
        return fn
    }
    return dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)
}

/// Thread-safe coalescing bridge for `mpv_render_context` update notifications.
private final class MPVRenderCallbackBridge: @unchecked Sendable {
    weak var layer: MPVOpenGLLayer?
    private let lock = NSLock()
    private var displayScheduled = false

    init(layer: MPVOpenGLLayer) {
        self.layer = layer
    }

    func handleUpdate() {
        let shouldDispatch = lock.withLock { () -> Bool in
            guard !displayScheduled else { return false }
            displayScheduled = true
            return true
        }
        guard shouldDispatch else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.displayScheduled = false }
            self.layer?.setNeedsDisplay()
        }
    }
}

private func mpvRenderUpdateCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    Unmanaged<MPVRenderCallbackBridge>.fromOpaque(ctx).takeUnretainedValue().handleUpdate()
}

/// CoreAnimation OpenGL layer driving `libmpv`'s `vo=libmpv` render context.
public final class MPVOpenGLLayer: CAOpenGLLayer, @unchecked Sendable {
    private let lock = NSLock()
    private let renderLock = NSRecursiveLock()
    private var mpvHandle: OpaquePointer?
    private var renderContext: OpaquePointer?
    private var ownedPixelFormat: CGLPixelFormatObj?
    private var ownedCGLContext: CGLContextObj?
    private var retainedCallbackBridgePtr: UnsafeMutableRawPointer?

    public var hasRenderContext: Bool {
        lock.withLock { renderContext != nil }
    }

    public override init() {
        super.init()
        isAsynchronous = false
        isOpaque = true
        needsDisplayOnBoundsChange = true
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
        renderLock.lock()
        let ctx = ownedCGLContext
        let pf = ownedPixelFormat
        ownedCGLContext = nil
        ownedPixelFormat = nil
        renderLock.unlock()
        if let ctx { CGLReleaseContext(ctx) }
        if let pf { CGLReleasePixelFormat(pf) }
    }

    /// Synchronously creates `mpv_render_context` on an owned OpenGL 3.2 Core CGL context before `loadfile` starts.
    @discardableResult
    public func attach(mpv: OpaquePointer) -> Bool {
        renderLock.lock()
        let alreadyAttached = lock.withLock { mpvHandle == mpv && renderContext != nil }
        if alreadyAttached {
            renderLock.unlock()
            requestDisplay()
            return true
        }

        detachRenderContextLocked()

        guard let ctx = ensureCGLContextLocked() else {
            renderLock.unlock()
            return false
        }

        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
        defer {
            CGLSetCurrentContext(nil)
            CGLUnlockContext(ctx)
            renderLock.unlock()
        }

        guard let (created, bridgePtr) = createRenderContext(for: mpv) else {
            return false
        }

        lock.withLock {
            mpvHandle = mpv
            renderContext = created
            retainedCallbackBridgePtr = bridgePtr
        }
        AppLog.player.debug("Created mpv OpenGL render context")
        requestDisplay()
        return true
    }

    /// Destroys `mpv_render_context` safely before `mpv_terminate_destroy` is called.
    public func detachRenderContext() {
        renderLock.lock()
        defer { renderLock.unlock() }
        detachRenderContextLocked()
    }

    public func requestDisplay() {
        if Thread.isMainThread {
            setNeedsDisplay()
        } else {
            let box = WeakLayerRef(layer: self)
            DispatchQueue.main.async { box.layer?.setNeedsDisplay() }
        }
    }

    public override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        renderLock.lock()
        defer { renderLock.unlock() }
        _ = ensureCGLContextLocked()
        if let pf = ownedPixelFormat {
            return CGLRetainPixelFormat(pf)
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    public override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        renderLock.lock()
        defer { renderLock.unlock() }
        if let ctx = ensureCGLContextLocked() {
            return CGLRetainContext(ctx)
        }
        return super.copyCGLContext(forPixelFormat: pf)
    }

    public override func canDraw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) -> Bool {
        lock.withLock { renderContext != nil } && bounds.width > 0 && bounds.height > 0
    }

    public override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        renderLock.lock()
        defer { renderLock.unlock() }
        CGLLockContext(ctx)
        defer { CGLUnlockContext(ctx) }
        CGLSetCurrentContext(ctx)

        let (handle, existingRC) = lock.withLock { (mpvHandle, renderContext) }
        var rc = existingRC
        if rc == nil, let handle, let (created, bridgePtr) = createRenderContext(for: handle) {
            let adopted = lock.withLock { () -> Bool in
                guard mpvHandle == handle, renderContext == nil else { return false }
                renderContext = created
                retainedCallbackBridgePtr = bridgePtr
                return true
            }
            if adopted {
                rc = created
            } else {
                mpv_render_context_set_update_callback(created, nil, nil)
                mpv_render_context_free(created)
                Unmanaged<MPVRenderCallbackBridge>.fromOpaque(bridgePtr).release()
                return
            }
        }

        var w = GLint((bounds.width * contentsScale).rounded())
        var h = GLint((bounds.height * contentsScale).rounded())
        if w <= 0 || h <= 0 {
            var viewport: [GLint] = [0, 0, 0, 0]
            glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
            w = viewport[2]
            h = viewport[3]
        }

        if let rc, w > 0, h > 0 {
            _ = mpv_render_context_update(rc)
            var fboID: GLint = 0
            glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fboID)
            var fbo = mpv_opengl_fbo(fbo: fboID, w: w, h: h, internal_format: 0)
            var flipY: CInt = 1
            withUnsafeMutablePointer(to: &fbo) { fboPtr in
                withUnsafeMutablePointer(to: &flipY) { flipPtr in
                    var params = [
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(fboPtr)),
                        mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(flipPtr)),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    _ = mpv_render_context_render(rc, &params)
                }
            }
        } else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        }
        glFlush()
        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    }

    /// Renders the current frame into a temporary offscreen FBO and returns the center pixel RGBA for testing.
    internal func renderOffscreenCenterPixelRGBA(width: Int = 160, height: Int = 120) -> [UInt8]? {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard width > 0, height > 0,
              let rc = lock.withLock({ renderContext }),
              let ctx = ensureCGLContextLocked() else {
            return nil
        }

        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
        defer {
            CGLSetCurrentContext(nil)
            CGLUnlockContext(ctx)
        }

        var prevFBO: GLint = 0
        glGetIntegerv(GLenum(GL_FRAMEBUFFER_BINDING), &prevFBO)

        var fbo: GLuint = 0
        var tex: GLuint = 0
        glGenFramebuffers(1, &fbo)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glGenTextures(1, &tex)
        glBindTexture(GLenum(GL_TEXTURE_2D), tex)
        glTexImage2D(GLenum(GL_TEXTURE_2D), 0, GL_RGBA8, GLsizei(width), GLsizei(height), 0, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), nil)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), tex, 0)
        defer {
            glBindFramebuffer(GLenum(GL_FRAMEBUFFER), GLuint(prevFBO))
            glDeleteFramebuffers(1, &fbo)
            glDeleteTextures(1, &tex)
        }

        _ = mpv_render_context_update(rc)
        var glFBO = mpv_opengl_fbo(fbo: GLint(fbo), w: GLint(width), h: GLint(height), internal_format: 0)
        var flipY: CInt = 1
        let status: CInt = withUnsafeMutablePointer(to: &glFBO) { fboPtr in
            withUnsafeMutablePointer(to: &flipY) { flipPtr in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(fboPtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(flipPtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                ]
                return mpv_render_context_render(rc, &params)
            }
        }
        guard status >= 0 else { return nil }
        glFinish()

        var pixel: [UInt8] = [0, 0, 0, 0]
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), fbo)
        glReadPixels(GLint(width / 2), GLint(height / 2), 1, 1, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), &pixel)
        return pixel
    }

    private func detachRenderContextLocked() {
        let (rc, bridgePtr) = lock.withLock { () -> (OpaquePointer?, UnsafeMutableRawPointer?) in
            let pair = (renderContext, retainedCallbackBridgePtr)
            renderContext = nil
            mpvHandle = nil
            retainedCallbackBridgePtr = nil
            return pair
        }
        if let rc {
            AppLog.player.debug("Releasing mpv OpenGL render context")
            mpv_render_context_set_update_callback(rc, nil, nil)
            if let ctx = ownedCGLContext {
                CGLLockContext(ctx)
                CGLSetCurrentContext(ctx)
                mpv_render_context_free(rc)
                CGLSetCurrentContext(nil)
                CGLUnlockContext(ctx)
            } else {
                mpv_render_context_free(rc)
            }
        }
        if let bridgePtr {
            Unmanaged<MPVRenderCallbackBridge>.fromOpaque(bridgePtr).release()
        }
    }

    private func ensureCGLContextLocked() -> CGLContextObj? {
        if let ownedCGLContext { return ownedCGLContext }
        guard let pf = ownedPixelFormat ?? Self.createPixelFormat() else {
            AppLog.player.error("Failed to create OpenGL 3.2 Core CGLPixelFormat")
            return nil
        }
        ownedPixelFormat = pf
        var ctx: CGLContextObj?
        let err = CGLCreateContext(pf, nil, &ctx)
        guard err == kCGLNoError, let ctx else {
            AppLog.player.error("CGLCreateContext failed with error=\(err.rawValue)")
            return nil
        }
        ownedCGLContext = ctx
        return ctx
    }

    private static func createPixelFormat() -> CGLPixelFormatObj? {
        let coreProfile = CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue)
        let candidates: [[CGLPixelFormatAttribute]] = [
            [kCGLPFAOpenGLProfile, coreProfile, kCGLPFAAccelerated, kCGLPFADoubleBuffer, kCGLPFAAllowOfflineRenderers, CGLPixelFormatAttribute(0)],
            [kCGLPFAOpenGLProfile, coreProfile, kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, CGLPixelFormatAttribute(0)],
            [kCGLPFAOpenGLProfile, coreProfile, kCGLPFADoubleBuffer, CGLPixelFormatAttribute(0)],
            [kCGLPFAOpenGLProfile, coreProfile, CGLPixelFormatAttribute(0)]
        ]
        for attrs in candidates {
            var pf: CGLPixelFormatObj?
            var count: GLint = 0
            if CGLChoosePixelFormat(attrs, &pf, &count) == kCGLNoError, let pf {
                return pf
            }
        }
        return nil
    }

    private func createRenderContext(for handle: OpaquePointer) -> (OpaquePointer, UnsafeMutableRawPointer)? {
        var initParams = mpv_opengl_init_params(get_proc_address: mpvOpenGLGetProcAddress, get_proc_address_ctx: nil)
        var created: OpaquePointer?
        let status: CInt = "opengl".withCString { apiPtr in
            withUnsafeMutablePointer(to: &initParams) { initPtr in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: apiPtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(initPtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                ]
                return mpv_render_context_create(&created, handle, &params)
            }
        }
        guard status >= 0, let created else {
            AppLog.player.error("mpv_render_context_create failed with status=\(status)")
            return nil
        }
        let bridge = MPVRenderCallbackBridge(layer: self)
        let bridgePtr = Unmanaged.passRetained(bridge).toOpaque()
        mpv_render_context_set_update_callback(created, mpvRenderUpdateCallback, bridgePtr)
        return (created, bridgePtr)
    }
}

private struct WeakLayerRef: @unchecked Sendable {
    weak var layer: MPVOpenGLLayer?
}

/// Layer-hosting NSView presenting `MPVOpenGLLayer` for `libmpv` playback.
@MainActor
public final class MPVVideoView: NSView {
    public let openGLLayer: MPVOpenGLLayer

    public override init(frame frameRect: NSRect) {
        let glLayer = MPVOpenGLLayer()
        self.openGLLayer = glLayer
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
        glLayer.frame = bounds
        layer = glLayer
        wantsLayer = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerGeometry()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayerGeometry()
    }

    public override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerGeometry()
    }

    private func updateLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        openGLLayer.frame = bounds
        openGLLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.commit()
        openGLLayer.setNeedsDisplay()
    }
}

/// SwiftUI wrapper around `MPVVideoView` that binds the OpenGL render layer to `LibMPVEngine`.
public struct MPVVideoRepresentable: NSViewRepresentable {
    public let engine: LibMPVEngine

    @MainActor
    public final class Coordinator {
        weak var engine: LibMPVEngine?
    }

    public init(engine: LibMPVEngine) {
        self.engine = engine
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> MPVVideoView {
        let view = MPVVideoView(frame: .zero)
        context.coordinator.engine = engine
        engine.attach(renderLayer: view.openGLLayer)
        return view
    }

    public func updateNSView(_ nsView: MPVVideoView, context: Context) {
        context.coordinator.engine = engine
        engine.attach(renderLayer: nsView.openGLLayer)
    }

    public static func dismantleNSView(_ nsView: MPVVideoView, coordinator: Coordinator) {
        coordinator.engine?.detach(renderLayer: nsView.openGLLayer)
        coordinator.engine = nil
    }
}
