import ChapReelCore
import CLibmpv
import Foundation
import QuartzCore

/// Video output mode for `LibMPVEngine`.
public enum MPVRenderMode: Sendable { case embedded, headless }

/// Errors thrown by `LibMPVEngine` during initialization, loading, or commands.
public enum PlaybackEngineError: Error, Equatable, Sendable {
    case initializationFailed(Int32), fileNotFound(String), commandFailed(String, Int32)
}

private func mpvWakeupCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    Unmanaged<MPVWakeupBridge>.fromOpaque(ctx).takeUnretainedValue().handleWakeup()
}

/// Thread-safe handle box that coalesces high-frequency `mpv` wakeups onto MainActor.
private final class MPVWakeupBridge: @unchecked Sendable {
    let queue: DispatchQueue
    weak var engine: LibMPVEngine?
    private let lock = NSLock()
    private var drainScheduled = false

    init(queue: DispatchQueue, engine: LibMPVEngine) { self.queue = queue; self.engine = engine }

    func handleWakeup() {
        let shouldDispatch = lock.withLock { () -> Bool in
            guard !drainScheduled else { return false }
            drainScheduled = true; return true
        }
        guard shouldDispatch else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.drainScheduled = false }
            Task { @MainActor [weak self] in self?.engine?.drainPendingEvents() }
        }
    }
}

/// Owns raw C handles so `nonisolated deinit` can tear down safely.
private final class MPVHandleHolder: @unchecked Sendable {
    var mpv: OpaquePointer?
    var retainedBridgePtr: UnsafeMutableRawPointer?
    weak var renderLayer: MPVOpenGLLayer?

    func destroyNow(terminateHandle: Bool = true) {
        renderLayer?.detachRenderContext(); renderLayer = nil
        if let mpv {
            mpv_set_wakeup_callback(mpv, nil, nil)
            if terminateHandle { mpv_terminate_destroy(mpv) }
            self.mpv = nil
        }
        if let retainedBridgePtr {
            Unmanaged<MPVWakeupBridge>.fromOpaque(retainedBridgePtr).release()
            self.retainedBridgePtr = nil
        }
    }
}

/// `PlaybackEngine` implementation backed by dynamic `libmpv` (LGPL-2.1+).
@MainActor
public final class LibMPVEngine: PlaybackEngine {
    public private(set) var currentState: PlaybackState
    public let stateStream: AsyncStream<PlaybackState>
    public private(set) var audioTracks: [MediaTrackInfo] = []
    public private(set) var subtitleTracks: [MediaTrackInfo] = []

    private let renderMode: MPVRenderMode
    private let configuration: PlayerConfiguration
    private let stateContinuation: AsyncStream<PlaybackState>.Continuation
    private let eventQueue = DispatchQueue(label: "chapreel.mpv.events", qos: .userInitiated)
    private let handleHolder = MPVHandleHolder()
    private var wakeupBridge: MPVWakeupBridge?
    private var pendingLoad: (url: URL, startPositionMs: Int64)?
    private var currentLoadedURL: URL?
    private var pendingPlaybackRate: Double?
    private var desiredSubtitleFontSize: Double
    private var desiredSubtitleBottomOffset: Double
    private var pendingWidth = 0, pendingHeight = 0

    private var mpv: OpaquePointer? {
        get { handleHolder.mpv }
        set { handleHolder.mpv = newValue }
    }

    public init(renderMode: MPVRenderMode = .embedded, configuration: PlayerConfiguration = PlayerConfiguration()) {
        self.renderMode = renderMode; self.configuration = configuration
        self.desiredSubtitleFontSize = configuration.subtitleFontSize
        self.desiredSubtitleBottomOffset = configuration.subtitleBottomOffset
        self.currentState = PlaybackState(playbackRate: configuration.defaultPlaybackRate)
        var continuation: AsyncStream<PlaybackState>.Continuation!
        self.stateStream = AsyncStream { continuation = $0 }
        self.stateContinuation = continuation
        if renderMode == .headless { try? initializeMPV() }
    }

    deinit { stateContinuation.finish(); handleHolder.destroyNow() }

    /// Attaches the `MPVOpenGLLayer` from `MPVVideoView`, initializes `libmpv`, and creates the render context before loading.
    public func attach(renderLayer: MPVOpenGLLayer) {
        guard renderMode == .embedded else { return }
        if handleHolder.renderLayer === renderLayer, mpv != nil, renderLayer.hasRenderContext {
            renderLayer.requestDisplay()
            return
        }
        if let previous = handleHolder.renderLayer, previous !== renderLayer {
            previous.detachRenderContext()
        }
        let hadExistingMPV = (mpv != nil)
        handleHolder.renderLayer = renderLayer
        if mpv == nil {
            do { try initializeMPV() } catch {
                AppLog.player.error("Failed to initialize libmpv during render layer attach: \(AppLog.truncate(String(describing: error)))")
                return
            }
        }
        guard let mpv, renderLayer.attach(mpv: mpv) else {
            AppLog.player.error("Failed to attach MPVOpenGLLayer render context")
            return
        }
        AppLog.player.debug("Attached MPVOpenGLLayer render context (hadExistingMPV=\(hadExistingMPV))")

        if let pending = pendingLoad {
            pendingLoad = nil
            Task { @MainActor [weak self] in try? await self?.load(url: pending.url, startPositionMs: pending.startPositionMs) }
        } else if hadExistingMPV, let url = currentLoadedURL, FileManager.default.fileExists(atPath: url.path) {
            let resumePos = currentState.positionMs
            let wasPlaying = currentState.isPlaying
            let rate = currentState.playbackRate
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingPlaybackRate = rate
                try? await self.load(url: url, startPositionMs: resumePos)
                if !wasPlaying { await self.pause() }
            }
        }
    }

    /// Detaches an unmounted `MPVOpenGLLayer` and destroys its render context while keeping playback state intact.
    public func detach(renderLayer: MPVOpenGLLayer) {
        guard handleHolder.renderLayer === renderLayer else { return }
        AppLog.player.debug("Detaching MPVOpenGLLayer render context")
        renderLayer.detachRenderContext()
        handleHolder.renderLayer = nil
    }

    public func load(url: URL, startPositionMs: Int64 = 0) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            AppLog.player.error("Cannot load missing media file: \(url.lastPathComponent)")
            throw PlaybackEngineError.fileNotFound(url.path)
        }
        let targetMPV: OpaquePointer
        if renderMode == .embedded {
            guard let layer = handleHolder.renderLayer else {
                AppLog.player.debug("Deferring load for \(url.lastPathComponent) until render layer attaches")
                pendingLoad = (url, startPositionMs)
                return
            }
            if mpv == nil { try initializeMPV() }
            guard let initializedMPV = mpv else { throw PlaybackEngineError.initializationFailed(-1) }
            if !layer.hasRenderContext {
                guard layer.attach(mpv: initializedMPV) else { throw PlaybackEngineError.initializationFailed(-1) }
            }
            targetMPV = initializedMPV
        } else {
            if mpv == nil { try initializeMPV() }
            guard let initializedMPV = mpv else { throw PlaybackEngineError.initializationFailed(-1) }
            targetMPV = initializedMPV
        }

        AppLog.player.info("Loading media \(url.lastPathComponent) startMs=\(startPositionMs)")
        currentLoadedURL = url
        let targetRate = pendingPlaybackRate ?? configuration.defaultPlaybackRate
        pendingPlaybackRate = nil
        pendingWidth = 0; pendingHeight = 0
        currentState.positionMs = max(0, startPositionMs); currentState.durationMs = 0
        currentState.playbackRate = targetRate; currentState.videoSize = nil
        audioTracks = []; subtitleTracks = []; emitState()

        var args = [url.path, "replace", "-1"]
        if startPositionMs > 0 { args.append(String(format: "start=%.3f", Double(startPositionMs) / 1000.0)) }
        try runCommand("loadfile", args: args)
        setFlag("pause", false); setDouble("speed", targetRate)
        await applySubtitleStyle(fontSize: desiredSubtitleFontSize, bottomOffset: desiredSubtitleBottomOffset)
        drainPendingEvents(); refreshTracks(mpv: targetMPV); emitState()
        if renderMode == .embedded { handleHolder.renderLayer?.requestDisplay() }
    }

    public func play() async { setFlag("pause", false); currentState.isPlaying = true; emitState() }
    public func pause() async { setFlag("pause", true); currentState.isPlaying = false; emitState() }
    public func togglePlayPause() async { currentState.isPlaying ? await pause() : await play() }

    public func seek(toMs positionMs: Int64) async {
        let clampedMs = max(0, positionMs)
        do {
            try runCommand("seek", args: [String(format: "%.3f", Double(clampedMs) / 1000.0), "absolute", "exact"])
        } catch {
            AppLog.player.warning("Seek to \(clampedMs)ms failed: \(AppLog.truncate(String(describing: error)))")
        }
        currentState.positionMs = clampedMs; emitState()
    }

    public func setRate(_ rate: Double) async {
        let clamped = rate.isFinite ? min(4.0, max(0.25, rate)) : 1.0
        if pendingLoad != nil { pendingPlaybackRate = clamped }
        setDouble("speed", clamped); currentState.playbackRate = clamped; emitState()
    }

    public func setVolume(_ volume: Double) async {
        let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        setDouble("volume", clamped * 100.0); currentState.volume = clamped; emitState()
    }

    public func setMuted(_ muted: Bool) async { setFlag("mute", muted); currentState.isMuted = muted; emitState() }

    public func selectAudioTrack(id: Int) async {
        setInt64("aid", Int64(id)); currentState.currentAudioTrackId = id
        if let mpv { refreshTracks(mpv: mpv) }; emitState()
    }

    public func selectSubtitleTrack(id: Int?) async {
        if let id { setInt64("sid", Int64(id)) } else { setString("sid", "no") }
        currentState.currentSubtitleTrackId = id
        if let mpv { refreshTracks(mpv: mpv) }; emitState()
    }

    public func addExternalSubtitle(url: URL) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            AppLog.player.error("External subtitle file not found: \(url.lastPathComponent)")
            throw PlaybackEngineError.fileNotFound(url.path)
        }
        try runCommand("sub-add", args: [url.path, "select"])
        AppLog.player.info("Added external subtitle \(url.lastPathComponent)")
        if let mpv { drainPendingEvents(); refreshTracks(mpv: mpv) }
        emitState()
    }

    public func applySubtitleStyle(fontSize: Double, bottomOffset: Double) async {
        desiredSubtitleFontSize = fontSize
        desiredSubtitleBottomOffset = bottomOffset
        setDouble("sub-font-size", min(72.0, max(12.0, fontSize)))
        setInt64("sub-pos", Int64(max(50, min(100, 100 - Int(bottomOffset * 0.2)))))
    }

    public func stop() async {
        pendingLoad = nil; currentLoadedURL = nil; pendingPlaybackRate = nil
        handleHolder.renderLayer?.detachRenderContext()
        guard let handle = mpv else { return }
        AppLog.player.info("Stopping libmpv engine")
        mpv_set_wakeup_callback(handle, nil, nil); eventQueue.sync {}
        handleHolder.destroyNow(terminateHandle: true); wakeupBridge = nil
        currentState.isPlaying = false; currentState.positionMs = 0; currentState.durationMs = 0; currentState.videoSize = nil
        audioTracks = []; subtitleTracks = []; emitState()
    }

    private func initializeMPV() throws {
        guard let handle = mpv_create() else {
            AppLog.player.error("mpv_create() returned nil")
            throw PlaybackEngineError.initializationFailed(-1)
        }
        for (k, v) in [("keep-open", "yes"), ("osc", "no"), ("osd-level", "0"), ("input-default-bindings", "no"),
                       ("input-vo-keyboard", "no"), ("subs-match-os-language", "yes"), ("subs-fallback", "yes"), ("ytdl", "no")] {
            mpv_set_option_string(handle, k, v)
        }
        switch renderMode {
        case .embedded:
            mpv_set_option_string(handle, "vo", "libmpv")
            mpv_set_option_string(handle, "hwdec", "auto-safe")
            mpv_set_option_string(handle, "video-timing-offset", "0")
        case .headless: mpv_set_option_string(handle, "vo", "null"); mpv_set_option_string(handle, "ao", "null"); mpv_set_option_string(handle, "terminal", "no")
        }
        let status = mpv_initialize(handle)
        guard status >= 0 else {
            AppLog.player.error("mpv_initialize failed with status=\(status)")
            mpv_terminate_destroy(handle)
            throw PlaybackEngineError.initializationFailed(status)
        }

        for (prop, fmt) in [("time-pos", MPV_FORMAT_DOUBLE), ("duration", MPV_FORMAT_DOUBLE), ("pause", MPV_FORMAT_FLAG),
                             ("speed", MPV_FORMAT_DOUBLE), ("volume", MPV_FORMAT_DOUBLE), ("mute", MPV_FORMAT_FLAG),
                             ("aid", MPV_FORMAT_INT64), ("sid", MPV_FORMAT_INT64), ("width", MPV_FORMAT_INT64),
                             ("height", MPV_FORMAT_INT64), ("track-list", MPV_FORMAT_NONE)] {
            mpv_observe_property(handle, 0, prop, fmt)
        }
        let bridge = MPVWakeupBridge(queue: eventQueue, engine: self)
        let ptr = Unmanaged.passRetained(bridge).toOpaque()
        self.wakeupBridge = bridge; handleHolder.retainedBridgePtr = ptr; self.mpv = handle
        mpv_set_wakeup_callback(handle, mpvWakeupCallback, ptr)
        AppLog.player.info("Initialized libmpv (mode=\(String(describing: renderMode)))")
    }

    fileprivate func drainPendingEvents() {
        guard let mpv else { return }
        var stateChanged = false, needsTrackRefresh = false
        while let event = mpv_wait_event(mpv, 0), event.pointee.event_id != MPV_EVENT_NONE {
            switch event.pointee.event_id {
            case MPV_EVENT_PROPERTY_CHANGE:
                if let p = UnsafePointer<mpv_event_property>(OpaquePointer(event.pointee.data)) {
                    let res = handlePropertyChange(p.pointee)
                    stateChanged = stateChanged || res.changed
                    needsTrackRefresh = needsTrackRefresh || res.refreshTracks
                }
            case MPV_EVENT_FILE_LOADED:
                AppLog.player.debug("libmpv file loaded")
                needsTrackRefresh = true; stateChanged = true
            case MPV_EVENT_END_FILE:
                let endFile = UnsafePointer<mpv_event_end_file>(OpaquePointer(event.pointee.data))?.pointee
                let reason = endFile?.reason
                if reason == MPV_END_FILE_REASON_ERROR {
                    AppLog.player.warning("libmpv end-file error code=\(endFile?.error ?? 0)")
                } else {
                    AppLog.player.debug("libmpv end-file reason=\(reason?.rawValue ?? 0)")
                }
                if reason != MPV_END_FILE_REASON_STOP { currentState.isPlaying = false; stateChanged = true }
            case MPV_EVENT_SHUTDOWN:
                AppLog.player.info("libmpv shutdown event received")
                handleHolder.destroyNow(terminateHandle: true); wakeupBridge = nil
                currentState.isPlaying = false; emitState(); return
            default: break
            }
        }
        if needsTrackRefresh { refreshTracks(mpv: mpv) }
        if stateChanged { emitState() }
    }

    private func handlePropertyChange(_ prop: mpv_event_property) -> (changed: Bool, refreshTracks: Bool) {
        guard let nameC = prop.name else { return (false, false) }
        func dbl() -> Double? {
            guard prop.format == MPV_FORMAT_DOUBLE, let d = prop.data else { return nil }
            let v = d.assumingMemoryBound(to: Double.self).pointee; return v.isFinite ? v : nil
        }
        func flg() -> Bool? { prop.format == MPV_FORMAT_FLAG ? prop.data?.assumingMemoryBound(to: Int32.self).pointee != 0 : nil }
        func i64() -> Int64? { prop.format == MPV_FORMAT_INT64 ? prop.data?.assumingMemoryBound(to: Int64.self).pointee : nil }
        func msFrom(_ s: Double) -> Int64 { Int64(max(0.0, min(Double(Int64.max / 2), s * 1000.0))) }

        switch String(cString: nameC) {
        case "time-pos": guard let s = dbl(), msFrom(s) != currentState.positionMs else { return (false, false) }; currentState.positionMs = msFrom(s); return (true, false)
        case "duration": guard let s = dbl(), msFrom(s) != currentState.durationMs else { return (false, false) }; currentState.durationMs = msFrom(s); return (true, false)
        case "pause": guard let p = flg(), !p != currentState.isPlaying else { return (false, false) }; currentState.isPlaying = !p; return (true, false)
        case "speed": guard let s = dbl(), s != currentState.playbackRate else { return (false, false) }; currentState.playbackRate = s; return (true, false)
        case "volume": guard let r = dbl() else { return (false, false) }; let v = min(1.0, max(0.0, r / 100.0)); guard v != currentState.volume else { return (false, false) }; currentState.volume = v; return (true, false)
        case "mute": guard let m = flg(), m != currentState.isMuted else { return (false, false) }; currentState.isMuted = m; return (true, false)
        case "aid": let a = i64().map(Int.init); guard a != currentState.currentAudioTrackId else { return (false, false) }; currentState.currentAudioTrackId = a; return (true, true)
        case "sid": let s = i64().map(Int.init); guard s != currentState.currentSubtitleTrackId else { return (false, false) }; currentState.currentSubtitleTrackId = s; return (true, true)
        case "width": guard let w = i64(), w > 0 else { return (false, false) }; pendingWidth = Int(w); return syncVideoSize()
        case "height": guard let h = i64(), h > 0 else { return (false, false) }; pendingHeight = Int(h); return syncVideoSize()
        case "track-list": return (true, true)
        default: return (false, false)
        }
    }

    private func syncVideoSize() -> (Bool, Bool) {
        guard pendingWidth > 0, pendingHeight > 0 else { return (false, false) }
        currentState.videoSize = VideoDimensions(width: pendingWidth, height: pendingHeight); return (true, false)
    }

    private func refreshTracks(mpv: OpaquePointer) {
        var node = mpv_node()
        guard mpv_get_property(mpv, "track-list", MPV_FORMAT_NODE, &node) >= 0 else { return }
        defer { mpv_free_node_contents(&node) }
        guard node.format == MPV_FORMAT_NODE_ARRAY, let listPtr = node.u.list else { return }

        var nextAudio: [MediaTrackInfo] = [], nextSub: [MediaTrackInfo] = []
        for idx in 0..<Int(listPtr.pointee.num) {
            let entry = listPtr.pointee.values[idx]
            guard entry.format == MPV_FORMAT_NODE_MAP, let mapPtr = entry.u.list else { continue }
            var trackId: Int?; var trackType: String?; var title: String?; var lang: String?; var selected = false
            for k in 0..<Int(mapPtr.pointee.num) {
                guard let keyC = mapPtr.pointee.keys[k] else { continue }
                let val = mapPtr.pointee.values[k]
                switch String(cString: keyC) {
                case "id" where val.format == MPV_FORMAT_INT64: trackId = Int(val.u.int64)
                case "type" where val.format == MPV_FORMAT_STRING: trackType = val.u.string.map { String(cString: $0) }
                case "title" where val.format == MPV_FORMAT_STRING: title = val.u.string.map { String(cString: $0) }
                case "lang" where val.format == MPV_FORMAT_STRING: lang = val.u.string.map { String(cString: $0) }
                case "selected" where val.format == MPV_FORMAT_FLAG: selected = val.u.flag != 0
                default: break
                }
            }
            guard let trackId, let trackType else { continue }
            let info = MediaTrackInfo(id: trackId, title: title, language: lang, isSelected: selected)
            if trackType == "audio" { nextAudio.append(info); if selected { currentState.currentAudioTrackId = trackId } }
            else if trackType == "sub" { nextSub.append(info); if selected { currentState.currentSubtitleTrackId = trackId } }
        }
        audioTracks = nextAudio; subtitleTracks = nextSub
    }

    private func runCommand(_ command: String, args: [String]) throws {
        guard let mpv else { throw PlaybackEngineError.initializationFailed(-1) }
        var cStrings: [UnsafePointer<CChar>?] = ([command] + args.map(Optional.some) + [nil]).map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
        defer { for p in cStrings where p != nil { free(UnsafeMutablePointer(mutating: p!)) } }
        let status = mpv_command(mpv, &cStrings)
        if status < 0 {
            AppLog.player.error("mpv_command(\(command)) failed with status=\(status)")
            throw PlaybackEngineError.commandFailed(command, status)
        }
    }

    private func setFlag(_ name: String, _ flag: Bool) { guard let mpv else { return }; var v: Int32 = flag ? 1 : 0; mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &v) }
    private func setDouble(_ name: String, _ value: Double) { guard let mpv else { return }; var v = value; mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &v) }
    private func setInt64(_ name: String, _ value: Int64) { guard let mpv else { return }; var v = value; mpv_set_property(mpv, name, MPV_FORMAT_INT64, &v) }
    private func setString(_ name: String, _ value: String) { guard let mpv else { return }; mpv_set_property_string(mpv, name, value) }
    private func emitState() { stateContinuation.yield(currentState) }
}
