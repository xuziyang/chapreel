import AppKit

enum LibraryNavigationDirection { case left, right, up, down }

/// Playback rate actions that can be rebound from Settings.
enum PlaybackShortcutAction: String, CaseIterable, Identifiable {
    case slower, faster, reset
    var id: String { rawValue }
    var title: String {
        switch self {
        case .slower: return "减慢播放速度"
        case .faster: return "加快播放速度"
        case .reset: return "恢复 1.0x 播放速度"
        }
    }
    var shortTitle: String {
        switch self {
        case .slower: return "慢放"
        case .faster: return "快放"
        case .reset: return "恢复"
        }
    }
    var defaultKey: String {
        switch self {
        case .slower: return "x"
        case .faster: return "c"
        case .reset: return "z"
        }
    }
}

/// User-customizable single-key bindings for playback rate shortcuts.
struct PlaybackShortcutBindings: Equatable {
    var slowerKey: String
    var fasterKey: String
    var resetKey: String

    static let defaults = PlaybackShortcutBindings(slowerKey: "x", fasterKey: "c", resetKey: "z")

    /// Lowercase keys eligible for rate shortcuts. `m` (mute) and `f` (fullscreen)
    /// remain fixed, and arrows/space stay reserved for navigation and playback.
    static let selectableKeys: [String] = {
        let letters = "abcdefghijklmnopqrstuvwxyz".map(String.init).filter { $0 != "m" && $0 != "f" }
        return letters + "0123456789".map(String.init) + ["[", "]", "-", "="]
    }()

    func key(for action: PlaybackShortcutAction) -> String {
        switch action {
        case .slower: return slowerKey
        case .faster: return fasterKey
        case .reset: return resetKey
        }
    }

    func action(forKey key: String) -> PlaybackShortcutAction? {
        let key = key.lowercased()
        if slowerKey == key { return .slower }
        if fasterKey == key { return .faster }
        if resetKey == key { return .reset }
        return nil
    }

    /// Assigns `key`, swapping it with whichever action currently owns it so the
    /// three bindings always stay distinct.
    mutating func setKey(_ key: String, for action: PlaybackShortcutAction) {
        let key = key.lowercased()
        guard Self.selectableKeys.contains(key) else { return }
        if let owner = self.action(forKey: key), owner != action {
            assign(self.key(for: action), to: owner)
        }
        assign(key, to: action)
    }

    private mutating func assign(_ key: String, to action: PlaybackShortcutAction) {
        switch action {
        case .slower: slowerKey = key
        case .faster: fasterKey = key
        case .reset: resetKey = key
        }
    }

    static func load(
        slower: String?, faster: String?, reset: String?
    ) -> PlaybackShortcutBindings {
        let keys = [slower, faster, reset].map { $0?.lowercased() }
        guard let s = keys[0], let f = keys[1], let r = keys[2],
              [s, f, r].allSatisfy(selectableKeys.contains),
              Set([s, f, r]).count == 3
        else { return .defaults }
        return PlaybackShortcutBindings(slowerKey: s, fasterKey: f, resetKey: r)
    }
}

/// Local keyboard shortcut monitor for playback and library controls that yields to focused text inputs.
@MainActor
final class KeyboardShortcutMonitor {
    static let seekIntervalSeconds: Int64 = 10
    private var monitor: Any?

    func start(
        isPlayerActive: @escaping @MainActor () -> Bool,
        onTogglePlayPause: @escaping @MainActor () -> Void,
        onSeekRelative: @escaping @MainActor (Int64) -> Void,
        onPreviousChapter: @escaping @MainActor () -> Void = {},
        onNextChapter: @escaping @MainActor () -> Void = {},
        onStepRate: @escaping @MainActor (Double) -> Void,
        onResetRate: @escaping @MainActor () -> Void,
        onToggleMute: @escaping @MainActor () -> Void,
        onToggleFullscreen: @escaping @MainActor () -> Void,
        shortcutBindings: @escaping @MainActor () -> PlaybackShortcutBindings = { .defaults },
        onLibraryNavigate: @escaping @MainActor (LibraryNavigationDirection) -> Void = { _ in },
        onLibraryConfirm: @escaping @MainActor () -> Void = {},
        onLibraryEscape: @escaping @MainActor () -> Bool = { false }
    ) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if NSApp.modalWindow != nil || NSApp.keyWindow?.isSheet == true { return event }
            if NSApp.keyWindow?.firstResponder is NSTextView { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.isDisjoint(with: [.command, .control, .option]) else { return event }

            if !isPlayerActive() {
                switch event.keyCode {
                case 36, 76: onLibraryConfirm(); return nil
                case 53: return onLibraryEscape() ? nil : event
                case 123: onLibraryNavigate(.left); return nil
                case 124: onLibraryNavigate(.right); return nil
                case 125: onLibraryNavigate(.down); return nil
                case 126: onLibraryNavigate(.up); return nil
                default: return event
                }
            }

            switch event.keyCode {
            case 49:
                if NSApp.keyWindow?.firstResponder is NSControl { return event }
                onTogglePlayPause()
                return nil
            case 123: if flags.contains(.shift) { onPreviousChapter() } else { onSeekRelative(-Self.seekIntervalSeconds * 1_000) }; return nil
            case 124: if flags.contains(.shift) { onNextChapter() } else { onSeekRelative(Self.seekIntervalSeconds * 1_000) }; return nil
            default: break
            }

            guard let character = event.charactersIgnoringModifiers?.lowercased() else { return event }
            if let action = shortcutBindings().action(forKey: character) {
                switch action {
                case .slower: onStepRate(-0.25)
                case .faster: onStepRate(0.25)
                case .reset: onResetRate()
                }
                return nil
            }

            switch character {
            case "m": onToggleMute(); return nil
            case "f": onToggleFullscreen(); return nil
            default: return event
            }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }
}
