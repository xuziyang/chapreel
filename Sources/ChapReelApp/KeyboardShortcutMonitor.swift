import AppKit

/// Local keyboard shortcut monitor for playback controls that yields whenever a
/// text field or text editor is focused.
@MainActor
final class KeyboardShortcutMonitor {
    private var monitor: Any?

    func start(
        onTogglePlayPause: @escaping @MainActor () -> Void,
        onSeekRelative: @escaping @MainActor (Int64) -> Void,
        onPreviousChapter: @escaping @MainActor () -> Void = {},
        onNextChapter: @escaping @MainActor () -> Void = {},
        onStepRate: @escaping @MainActor (Double) -> Void,
        onResetRate: @escaping @MainActor () -> Void,
        onToggleMute: @escaping @MainActor () -> Void,
        onToggleFullscreen: @escaping @MainActor () -> Void
    ) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Allow normal typing when focus is inside a text field or editor.
            if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
                return event
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Ignore shortcuts with Command/Control/Option modifiers so system menu items work normally.
            guard flags.isDisjoint(with: [.command, .control, .option]) else {
                return event
            }

            switch event.keyCode {
            case 49: // Space
                onTogglePlayPause()
                return nil
            case 123: // Left arrow (Shift+Left jumps chapter)
                if flags.contains(.shift) {
                    onPreviousChapter()
                } else {
                    onSeekRelative(-5_000)
                }
                return nil
            case 124: // Right arrow (Shift+Right jumps chapter)
                if flags.contains(.shift) {
                    onNextChapter()
                } else {
                    onSeekRelative(5_000)
                }
                return nil
            case 51: // Backspace / Delete
                onResetRate()
                return nil
            default:
                break
            }

            guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
                return event
            }

            switch chars {
            case "[":
                onStepRate(-0.25)
                return nil
            case "]":
                onStepRate(0.25)
                return nil
            case "m":
                onToggleMute()
                return nil
            case "f":
                onToggleFullscreen()
                return nil
            default:
                return event
            }
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
