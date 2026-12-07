import ChapReelCore
import CLibmpv
import Foundation
import QuartzCore

/// Video output mode for `LibMPVEngine`.
public enum MPVRenderMode: Sendable {
    case embedded
    case headless
}

/// Errors thrown by `LibMPVEngine` during initialization, loading, or commands.
public enum PlaybackEngineError: Error, Equatable, Sendable {
    case initializationFailed(Int32)
    case fileNotFound(String)
    case commandFailed(String, Int32)
}

private func mpvWakeupCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let bridge = Unmanaged<MPVWakeupBridge>.fromOpaque(ctx).takeUnretainedValue()
    bridge.handleWakeup()
}

/// Thread-safe handle box used only to route `mpv_set_wakeup_callback` onto the
/// dedicated serial event queue without violating Swift 6 concurrency checks.
private final class MPVWakeupBridge: @unchecked Sendable {
    let queue: DispatchQueue
    weak var engine: LibMPVEngine?

    init(queue: DispatchQueue, engine: LibMPVEngine) {
        self.queue = queue
        self.engine = engine
    }

    func handleWakeup() {
        queue.async { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.engine?.drainPendingEvents()
            }
        }
    }
}

/// Owns the raw `mpv_handle` and wakeup bridge pointer so `nonisolated deinit`
/// can safely tear down C resources on any Swift 6 deployment target.
private final class MPVHandleHolder: @unchecked Sendable {
    var mpv: OpaquePointer?
    var retainedBridgePtr: UnsafeMutableRawPointer?
    weak var renderLayer: MPVOpenGLLayer?

    func destroyNow() {
        renderLayer?.detachRenderContext()
        renderLayer = nil
        if let mpv {
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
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

    private var mpv: OpaquePointer? {
        get { handleHolder.mpv }
        set { handleHolder.mpv = newValue }
    }

    private var retainedBridgePtr: UnsafeMutableRawPointer? {
        get { handleHolder.retainedBridgePtr }
        set { handleHolder.retainedBridgePtr = newValue }
    }

    private var attachedRenderLayer: MPVOpenGLLayer? {
        get { handleHolder.renderLayer }
        set { handleHolder.renderLayer = newValue }
    }

    public init(
        renderMode: MPVRenderMode = .embedded,
        configuration: PlayerConfiguration = PlayerConfiguration()
    ) {
        self.renderMode = renderMode
        self.configuration = configuration
        self.currentState = PlaybackState(playbackRate: configuration.defaultPlaybackRate)

        var continuation: AsyncStream<PlaybackState>.Continuation!
        self.stateStream = AsyncStream { cont in
            continuation = cont
        }
        self.stateContinuation = continuation

        if renderMode == .headless {
            try? initializeMPV()
        }
    }

    deinit {
        stateContinuation.finish()
        handleHolder.destroyNow()
    }

    /// Attaches the `MPVOpenGLLayer` from `MPVVideoView` and initializes `libmpv`.
    public func attach(renderLayer: MPVOpenGLLayer) {
        guard renderMode == .embedded else { return }
        if attachedRenderLayer === renderLayer, mpv != nil {
            return
        }
        attachedRenderLayer = renderLayer

        if mpv == nil {
            do {
                try initializeMPV()
            } catch {
                return
            }
        }

        if let mpv {
            renderLayer.attach(mpv: mpv)
        }

        if let pendingLoad {
            self.pendingLoad = nil
            Task { @MainActor [weak self] in
                try? await self?.load(url: pendingLoad.url, startPositionMs: pendingLoad.startPositionMs)
            }
        }
    }

    public func load(url: URL, startPositionMs: Int64 = 0) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PlaybackEngineError.fileNotFound(url.path)
        }

        if mpv == nil {
            if renderMode == .embedded, attachedRenderLayer == nil {
                pendingLoad = (url, startPositionMs)
                return
            }
            try initializeMPV()
            if renderMode == .embedded, let mpv, let attachedRenderLayer {
                attachedRenderLayer.attach(mpv: mpv)
            }
        }

        guard let mpv else {
            throw PlaybackEngineError.initializationFailed(-1)
        }

        currentState.positionMs = max(0, startPositionMs)
        currentState.durationMs = 0
        currentState.videoSize = nil
        audioTracks = []
        subtitleTracks = []
        emitState()

        var args = [url.path, "replace", "-1"]
        if startPositionMs > 0 {
            let startSeconds = Double(startPositionMs) / 1000.0
            args.append(String(format: "start=%.3f", startSeconds))
        }
        try runCommand("loadfile", args: args)

        setFlag("pause", false)
        setDouble("speed", configuration.defaultPlaybackRate)
        await applySubtitleStyle(
            fontSize: configuration.subtitleFontSize,
            bottomOffset: configuration.subtitleBottomOffset
        )

        drainPendingEvents()
        refreshTracks(mpv: mpv)
        emitState()
    }

    public func play() async {
        setFlag("pause", false)
        currentState.isPlaying = true
        emitState()
    }

    public func pause() async {
        setFlag("pause", true)
        currentState.isPlaying = false
        emitState()
    }

    public func togglePlayPause() async {
        if currentState.isPlaying {
            await pause()
        } else {
            await play()
        }
    }

    public func seek(toMs positionMs: Int64) async {
        let clampedMs = max(0, positionMs)
        let seconds = Double(clampedMs) / 1000.0
        try? runCommand("seek", args: [String(format: "%.3f", seconds), "absolute", "exact"])
        currentState.positionMs = clampedMs
        emitState()
    }

    public func setRate(_ rate: Double) async {
        let clamped = min(4.0, max(0.25, rate))
        setDouble("speed", clamped)
        currentState.playbackRate = clamped
        emitState()
    }

    public func setVolume(_ volume: Double) async {
        let clamped = min(1.0, max(0.0, volume))
        setDouble("volume", clamped * 100.0)
        currentState.volume = clamped
        emitState()
    }

    public func setMuted(_ muted: Bool) async {
        setFlag("mute", muted)
        currentState.isMuted = muted
        emitState()
    }

    public func selectAudioTrack(id: Int) async {
        setInt64("aid", Int64(id))
        currentState.currentAudioTrackId = id
        if let mpv {
            refreshTracks(mpv: mpv)
        }
        emitState()
    }

    public func selectSubtitleTrack(id: Int?) async {
        if let id {
            setInt64("sid", Int64(id))
        } else {
            setString("sid", "no")
        }
        currentState.currentSubtitleTrackId = id
        if let mpv {
            refreshTracks(mpv: mpv)
        }
        emitState()
    }

    public func addExternalSubtitle(url: URL) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PlaybackEngineError.fileNotFound(url.path)
        }
        try runCommand("sub-add", args: [url.path, "select"])
        if let mpv {
            drainPendingEvents()
            refreshTracks(mpv: mpv)
        }
        emitState()
    }

    public func applySubtitleStyle(fontSize: Double, bottomOffset: Double) async {
        let clampedSize = min(72.0, max(12.0, fontSize))
        let subPos = Int64(max(50, min(100, 100 - Int(bottomOffset * 0.2))))
        setDouble("sub-font-size", clampedSize)
        setInt64("sub-pos", subPos)
    }

    public func stop() async {
        pendingLoad = nil
        attachedRenderLayer?.detachRenderContext()

        guard let mpv else { return }

        mpv_set_wakeup_callback(mpv, nil, nil)
        eventQueue.sync {}
        mpv_terminate_destroy(mpv)
        self.mpv = nil

        if let retainedBridgePtr {
            Unmanaged<MPVWakeupBridge>.fromOpaque(retainedBridgePtr).release()
            self.retainedBridgePtr = nil
        }
        wakeupBridge = nil

        currentState.isPlaying = false
        currentState.positionMs = 0
        currentState.durationMs = 0
        currentState.videoSize = nil
        audioTracks = []
        subtitleTracks = []
        emitState()
    }

    // MARK: - Private MPV Lifecycle & Events

    private func initializeMPV() throws {
        guard let handle = mpv_create() else {
            throw PlaybackEngineError.initializationFailed(-1)
        }

        mpv_set_option_string(handle, "keep-open", "yes")
        mpv_set_option_string(handle, "osc", "no")
        mpv_set_option_string(handle, "osd-level", "0")
        mpv_set_option_string(handle, "input-default-bindings", "no")
        mpv_set_option_string(handle, "input-vo-keyboard", "no")
        mpv_set_option_string(handle, "subs-match-os-language", "yes")
        mpv_set_option_string(handle, "subs-fallback", "yes")
        mpv_set_option_string(handle, "ytdl", "no")

        switch renderMode {
        case .embedded:
            mpv_set_option_string(handle, "vo", "libmpv")
            mpv_set_option_string(handle, "hwdec", "videotoolbox")
        case .headless:
            mpv_set_option_string(handle, "vo", "null")
            mpv_set_option_string(handle, "ao", "null")
            mpv_set_option_string(handle, "terminal", "no")
        }

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            throw PlaybackEngineError.initializationFailed(initStatus)
        }

        observeProperties(on: handle)

        let bridge = MPVWakeupBridge(queue: eventQueue, engine: self)
        let bridgePtr = Unmanaged.passRetained(bridge).toOpaque()
        self.wakeupBridge = bridge
        self.retainedBridgePtr = bridgePtr
        self.mpv = handle

        mpv_set_wakeup_callback(handle, mpvWakeupCallback, bridgePtr)
    }

    private func observeProperties(on handle: OpaquePointer) {
        mpv_observe_property(handle, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "volume", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 0, "mute", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "aid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 0, "sid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 0, "width", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 0, "height", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 0, "track-list", MPV_FORMAT_NONE)
    }

    fileprivate func drainPendingEvents() {
        guard let mpv else { return }
        var stateChanged = false

        while true {
            guard let event = mpv_wait_event(mpv, 0) else { break }
            let eventID = event.pointee.event_id
            if eventID == MPV_EVENT_NONE {
                break
            }

            switch eventID {
            case MPV_EVENT_PROPERTY_CHANGE:
                if let propPtr = UnsafePointer<mpv_event_property>(OpaquePointer(event.pointee.data)) {
                    if handlePropertyChange(propPtr.pointee) {
                        stateChanged = true
                    }
                }
            case MPV_EVENT_FILE_LOADED:
                refreshTracks(mpv: mpv)
                stateChanged = true
            case MPV_EVENT_END_FILE:
                currentState.isPlaying = false
                stateChanged = true
            case MPV_EVENT_SHUTDOWN:
                attachedRenderLayer?.detachRenderContext()
                self.mpv = nil
                currentState.isPlaying = false
                emitState()
                return
            default:
                break
            }
        }

        if stateChanged {
            emitState()
        }
    }

    private func handlePropertyChange(_ prop: mpv_event_property) -> Bool {
        guard let nameC = prop.name else { return false }
        let name = String(cString: nameC)

        switch name {
        case "time-pos":
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return false }
            let seconds = data.assumingMemoryBound(to: Double.self).pointee
            let ms = Int64(max(0, seconds * 1000.0))
            if ms != currentState.positionMs {
                currentState.positionMs = ms
                return true
            }
        case "duration":
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return false }
            let seconds = data.assumingMemoryBound(to: Double.self).pointee
            let ms = Int64(max(0, seconds * 1000.0))
            if ms != currentState.durationMs {
                currentState.durationMs = ms
                return true
            }
        case "pause":
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return false }
            let paused = data.assumingMemoryBound(to: Int32.self).pointee != 0
            let isPlaying = !paused
            if isPlaying != currentState.isPlaying {
                currentState.isPlaying = isPlaying
                return true
            }
        case "speed":
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return false }
            let speed = data.assumingMemoryBound(to: Double.self).pointee
            if speed != currentState.playbackRate {
                currentState.playbackRate = speed
                return true
            }
        case "volume":
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return false }
            let volume = min(1.0, max(0.0, data.assumingMemoryBound(to: Double.self).pointee / 100.0))
            if volume != currentState.volume {
                currentState.volume = volume
                return true
            }
        case "mute":
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return false }
            let muted = data.assumingMemoryBound(to: Int32.self).pointee != 0
            if muted != currentState.isMuted {
                currentState.isMuted = muted
                return true
            }
        case "aid":
            let newAid: Int? = (prop.format == MPV_FORMAT_INT64 && prop.data != nil)
                ? Int(prop.data.assumingMemoryBound(to: Int64.self).pointee)
                : nil
            if newAid != currentState.currentAudioTrackId {
                currentState.currentAudioTrackId = newAid
                if let mpv { refreshTracks(mpv: mpv) }
                return true
            }
        case "sid":
            let newSid: Int? = (prop.format == MPV_FORMAT_INT64 && prop.data != nil)
                ? Int(prop.data.assumingMemoryBound(to: Int64.self).pointee)
                : nil
            if newSid != currentState.currentSubtitleTrackId {
                currentState.currentSubtitleTrackId = newSid
                if let mpv { refreshTracks(mpv: mpv) }
                return true
            }
        case "width":
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return false }
            let w = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            if w > 0 {
                let h = currentState.videoSize?.height ?? 0
                currentState.videoSize = VideoDimensions(width: w, height: h)
                return true
            }
        case "height":
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return false }
            let h = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            if h > 0 {
                let w = currentState.videoSize?.width ?? 0
                currentState.videoSize = VideoDimensions(width: w, height: h)
                return true
            }
        case "track-list":
            if let mpv {
                refreshTracks(mpv: mpv)
                return true
            }
        default:
            break
        }
        return false
    }

    private func refreshTracks(mpv: OpaquePointer) {
        var node = mpv_node()
        let status = mpv_get_property(mpv, "track-list", MPV_FORMAT_NODE, &node)
        guard status >= 0 else { return }
        defer { mpv_free_node_contents(&node) }

        guard node.format == MPV_FORMAT_NODE_ARRAY, let listPtr = node.u.list else {
            return
        }

        var nextAudio: [MediaTrackInfo] = []
        var nextSub: [MediaTrackInfo] = []

        let count = Int(listPtr.pointee.num)
        for idx in 0..<count {
            let entry = listPtr.pointee.values[idx]
            guard entry.format == MPV_FORMAT_NODE_MAP, let mapPtr = entry.u.list else { continue }

            var trackId: Int?
            var trackType: String?
            var title: String?
            var lang: String?
            var selected = false

            let keyCount = Int(mapPtr.pointee.num)
            for k in 0..<keyCount {
                guard let keyC = mapPtr.pointee.keys[k] else { continue }
                let key = String(cString: keyC)
                let val = mapPtr.pointee.values[k]

                switch key {
                case "id" where val.format == MPV_FORMAT_INT64:
                    trackId = Int(val.u.int64)
                case "type" where val.format == MPV_FORMAT_STRING:
                    if let cstr = val.u.string { trackType = String(cString: cstr) }
                case "title" where val.format == MPV_FORMAT_STRING:
                    if let cstr = val.u.string { title = String(cString: cstr) }
                case "lang" where val.format == MPV_FORMAT_STRING:
                    if let cstr = val.u.string { lang = String(cString: cstr) }
                case "selected" where val.format == MPV_FORMAT_FLAG:
                    selected = val.u.flag != 0
                default:
                    break
                }
            }

            guard let trackId, let trackType else { continue }
            let info = MediaTrackInfo(id: trackId, title: title, language: lang, isSelected: selected)
            if trackType == "audio" {
                nextAudio.append(info)
                if selected { currentState.currentAudioTrackId = trackId }
            } else if trackType == "sub" {
                nextSub.append(info)
                if selected { currentState.currentSubtitleTrackId = trackId }
            }
        }

        audioTracks = nextAudio
        subtitleTracks = nextSub
    }

    private func runCommand(_ command: String, args: [String]) throws {
        guard let mpv else {
            throw PlaybackEngineError.initializationFailed(-1)
        }
        let allArgs: [String?] = [command] + args.map(Optional.some) + [nil]
        var cStrings: [UnsafePointer<CChar>?] = allArgs.map { str in
            str.flatMap { UnsafePointer<CChar>(strdup($0)) }
        }
        defer {
            for ptr in cStrings where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr!))
            }
        }

        let status = mpv_command(mpv, &cStrings)
        if status < 0 {
            throw PlaybackEngineError.commandFailed(command, status)
        }
    }

    private func setFlag(_ name: String, _ flag: Bool) {
        guard let mpv else { return }
        var value: Int32 = flag ? 1 : 0
        mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &value)
    }

    private func setDouble(_ name: String, _ value: Double) {
        guard let mpv else { return }
        var mutable = value
        mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &mutable)
    }

    private func setInt64(_ name: String, _ value: Int64) {
        guard let mpv else { return }
        var mutable = value
        mpv_set_property(mpv, name, MPV_FORMAT_INT64, &mutable)
    }

    private func setString(_ name: String, _ value: String) {
        guard let mpv else { return }
        mpv_set_property_string(mpv, name, value)
    }

    private func emitState() {
        stateContinuation.yield(currentState)
    }
}
