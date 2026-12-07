import AppKit
import SwiftUI

/// Native `NSSearchField` wrapper supporting programmatic `⌘F` focus without
/// relying on SwiftUI `@FocusState`.
struct FocusableSearchField: NSViewRepresentable {
    @Binding var text: String
    var focusNonce: Int
    var placeholder: String = "搜索当前视频字幕 (⌘F)..."

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.controlSize = .small
        field.delegate = context.coordinator
        context.coordinator.searchField = field
        context.coordinator.lastFocusNonce = focusNonce
        return field
    }

    func updateNSView(_ nsView: NSSearchField, context: Context) {
        context.coordinator.searchField = nsView
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async { [weak nsView] in
                guard let nsView else { return }
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        @Binding var text: String
        weak var searchField: NSSearchField?
        var lastFocusNonce: Int = 0

        init(text: Binding<String>) {
            _text = text
        }

        nonisolated func controlTextDidChange(_ obj: Notification) {
            MainActor.assumeIsolated {
                guard let field = searchField else { return }
                if text != field.stringValue {
                    text = field.stringValue
                }
            }
        }
    }
}
