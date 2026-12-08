import AppKit
import ChapReelASR
import SwiftUI

extension NSColor {
    fileprivate convenience init(crHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

private func crDynamicColor(dark: UInt32, light: UInt32, darkAlpha: CGFloat = 1, lightAlpha: CGFloat = 1) -> Color {
    Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(crHex: dark, alpha: darkAlpha) : NSColor(crHex: light, alpha: lightAlpha)
    })
}

extension ASRModelPreset {
    var crShortName: String {
        switch self {
        case .tiny: return "Tiny"; case .base: return "Base"; case .small: return "Small"; case .largeV3Turbo: return "Large v3 Turbo"
        }
    }
}

enum CRTheme {
    static let windowBackground = crDynamicColor(dark: 0x1E1E20, light: 0xFFFFFF)
    static let librarySidebar = crDynamicColor(dark: 0x1A1A1D, light: 0xF4F4F6, darkAlpha: 0.55, lightAlpha: 0.55)
    static let playerSidebar = crDynamicColor(dark: 0x1D1E21, light: 0xF5F5F7)
    static let inspector = crDynamicColor(dark: 0x1E1E20, light: 0xF5F5F7)
    static let controlBar = crDynamicColor(dark: 0x1E1F22, light: 0xF5F5F7)
    static let sidebar = crDynamicColor(dark: 0x252528, light: 0xF5F5F7)
    static let card = crDynamicColor(dark: 0x2C2C2E, light: 0xFFFFFF)
    static let inset = crDynamicColor(dark: 0x3A3A3C, light: 0xE8E8ED)
    static let stage = Color(red: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x16 / 255.0)
    static let surfaceHover = crDynamicColor(dark: 0xFFFFFF, light: 0x000000, darkAlpha: 0.06, lightAlpha: 0.04)
    static let sidebarSelection = crDynamicColor(dark: 0xFFFFFF, light: 0x000000, darkAlpha: 0.10, lightAlpha: 0.07)
    static let controlFill = crDynamicColor(dark: 0xFFFFFF, light: 0x000000, darkAlpha: 0.07, lightAlpha: 0.05)
    static let thumbnailPlaceholder = crDynamicColor(dark: 0x262629, light: 0xEAEAEF)
    static let thumbnailBorder = crDynamicColor(dark: 0xFFFFFF, light: 0x000000, darkAlpha: 0.08, lightAlpha: 0.08)
    static let textPrimary = crDynamicColor(dark: 0xF5F5F7, light: 0x1D1D1F)
    static let textBodyMuted = crDynamicColor(dark: 0xC0C6D6, light: 0x48484A)
    static let textSecondary = crDynamicColor(dark: 0x98989D, light: 0x6E6E73)
    static let textTertiary = crDynamicColor(dark: 0x88888F, light: 0x717178)
    static let accent = Color(nsColor: .controlAccentColor)
    static let accentText = crDynamicColor(dark: 0x64AEFF, light: 0x005EBB)
    static let green = crDynamicColor(dark: 0x30D158, light: 0x18753B)
    static let amber = crDynamicColor(dark: 0xFFB340, light: 0x935200)
    static let gold = crDynamicColor(dark: 0xFFD60A, light: 0x845600)
    static let red = crDynamicColor(dark: 0xFF6057, light: 0xBC2521)
    static let hairline = crDynamicColor(dark: 0xFFFFFF, light: 0x000000, darkAlpha: 0.08, lightAlpha: 0.08)
    static let radiusChip: CGFloat = 5, radiusControl: CGFloat = 6, radiusCard: CGFloat = 8, radiusPanel: CGFloat = 12
    static let controlHeight: CGFloat = 28, controlHeightLarge: CGFloat = 32, contentPadding: CGFloat = 24
    static let sectionSpacing: CGFloat = 28, cardSpacingH: CGFloat = 18, cardSpacingV: CGFloat = 22
}

enum CRMediaIcon {
    static let subtitles = "captions.bubble"
    static let chapters = "list.bullet.rectangle"
    static let summary = "doc.text"
}

enum CRFont {
    static let pageTitle = Font.system(size: 23, weight: .semibold), sectionTitle = Font.system(size: 17, weight: .semibold)
    static let cardTitle = Font.system(size: 13.5, weight: .medium), meta = Font.system(size: 11.5)
    static let titleLarge = Font.system(size: 22, weight: .semibold), titleMedium = sectionTitle
    static let headline = Font.system(size: 14, weight: .semibold), body = Font.system(size: 13)
    static let bodyMedium = Font.system(size: 13, weight: .medium), bodySmall = Font.system(size: 12)
    static let bodySmallMedium = Font.system(size: 12, weight: .medium), sidebarHeader = Font.system(size: 11, weight: .medium)
    static let mono = Font.system(size: 11, weight: .medium, design: .monospaced)
    static let monoSmall = Font.system(size: 10, weight: .medium, design: .monospaced)
}

enum CRMotion {
    static var prefersReducedMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var hover: Animation? { prefersReducedMotion ? nil : .easeOut(duration: 0.14) }
    static var layout: Animation? { prefersReducedMotion ? nil : .easeInOut(duration: 0.18) }
}

extension View {
    func crSurface(fill: Color = CRTheme.card, radius: CGFloat = CRTheme.radiusControl, stroke: Color = CRTheme.hairline, lineWidth: CGFloat = 1) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(stroke, lineWidth: lineWidth) }
    }

    func crCard(padding: CGFloat = 12, fill: Color = CRTheme.card, radius: CGFloat = CRTheme.radiusCard, stroke: Color = CRTheme.hairline) -> some View {
        self.padding(padding).crSurface(fill: fill, radius: radius, stroke: stroke)
    }
}

struct CRPrimaryButtonStyle: ButtonStyle {
    var height: CGFloat = CRTheme.controlHeight, horizontalPadding: CGFloat = 10
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(CRFont.bodyMedium).foregroundStyle(.white).padding(.horizontal, horizontalPadding).frame(height: height)
            .background(CRTheme.accent.opacity(configuration.isPressed ? 0.78 : 1), in: RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous))
    }
}

struct CRSecondaryButtonStyle: ButtonStyle {
    var height: CGFloat = CRTheme.controlHeight, horizontalPadding: CGFloat = 10
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(CRFont.bodySmallMedium).foregroundStyle(CRTheme.textPrimary).padding(.horizontal, horizontalPadding).frame(height: height)
            .crSurface(fill: CRTheme.inset.opacity(configuration.isPressed ? 0.9 : 0.72), radius: CRTheme.radiusControl)
            .contentShape(RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous))
    }
}

struct CRIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var size: CGFloat = CRTheme.controlHeight, isActive = false, tint: Color = CRTheme.textSecondary
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium)).foregroundStyle(isActive ? CRTheme.accentText : tint)
            .frame(width: size, height: size)
            .background(
                isActive ? CRTheme.accent.opacity(configuration.isPressed ? 0.26 : 0.18) : (configuration.isPressed ? CRTheme.controlFill : .clear),
                in: RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous)
            )
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
    }
}

struct CRChip: View {
    let text: String; var icon: String? = nil; var tint: Color = CRTheme.textSecondary; var filled = false; var strokeColor: Color? = nil
    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
            Text(text).font(CRFont.mono).lineLimit(1)
        }
        .foregroundStyle(tint).padding(.horizontal, 6).padding(.vertical, 2)
        .background(tint.opacity(filled ? 0.22 : 0.14), in: RoundedRectangle(cornerRadius: CRTheme.radiusChip, style: .continuous))
        .overlay { if let strokeColor { RoundedRectangle(cornerRadius: CRTheme.radiusChip, style: .continuous).strokeBorder(strokeColor, lineWidth: 1) } }
    }
}

struct CRTimestampPill: View {
    let text: String; var isActive = false; var inactiveFill: Color = CRTheme.card
    var body: some View {
        Text(text).font(CRFont.mono).foregroundStyle(isActive ? CRTheme.accentText : CRTheme.textSecondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(isActive ? CRTheme.accent.opacity(0.22) : inactiveFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

struct CRTabOption<Value: Hashable> { let value: Value; let title: String }

struct CRSegmentedControl<Value: Hashable>: View {
    let options: [CRTabOption<Value>]; @Binding var selection: Value
    var height: CGFloat = 28, trackFill: Color = CRTheme.controlFill, activeFill: Color = CRTheme.card

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let isSelected = selection == option.value
                Button { withAnimation(.snappy(duration: 0.16)) { selection = option.value } } label: {
                    Text(option.title).font(isSelected ? CRFont.bodySmallMedium : CRFont.bodySmall)
                        .foregroundStyle(isSelected ? CRTheme.textPrimary : CRTheme.textSecondary)
                        .frame(maxWidth: .infinity).frame(height: height - 4)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: CRTheme.radiusControl - 1, style: .continuous).fill(activeFill).shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                            }
                        }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }.padding(2).crSurface(fill: trackFill, radius: CRTheme.radiusControl + 1)
    }
}

struct CRProgressBar: View {
    let value: Double; var tint: Color = CRTheme.accent; var height: CGFloat = 4
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(CRTheme.textPrimary.opacity(0.12))
                Capsule().fill(tint).frame(width: max(0, proxy.size.width * min(1, max(0, value))))
            }
        }.frame(height: height)
    }
}

struct CREmptyState: View {
    let icon: String; let title: String; let detail: String
    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 8)
            Image(systemName: icon).font(.system(size: 26, weight: .light)).foregroundStyle(CRTheme.textTertiary).accessibilityHidden(true)
            Text(title).font(CRFont.headline).foregroundStyle(CRTheme.textPrimary)
            Text(detail).font(CRFont.bodySmall).foregroundStyle(CRTheme.textSecondary).multilineTextAlignment(.center).padding(.horizontal, 24)
            Spacer(minLength: 8)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct CRSearchField: View {
    @Binding var text: String; var placeholder: String; var shortcutHint: String? = "⌘F"; var focusNonce = 0; var fill: Color = CRTheme.sidebar.opacity(0.85)
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(CRTheme.textSecondary)
            CRPlainTextField(text: $text, placeholder: placeholder, focusNonce: focusNonce).frame(height: 18)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(CRTheme.textSecondary)
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("清除搜索").help("清除搜索")
            } else if let shortcutHint {
                Text(shortcutHint).font(CRFont.monoSmall).foregroundStyle(CRTheme.textTertiary)
                    .padding(.horizontal, 4).padding(.vertical, 1).crSurface(fill: CRTheme.windowBackground.opacity(0.85), radius: 3)
            }
        }.padding(.horizontal, 8).frame(height: CRTheme.controlHeight).crSurface(fill: fill, radius: CRTheme.radiusControl)
    }
}

/// Shared AppKit coordinator handling text sync, programmatic focus, and Escape dismissal without SwiftUI `@FocusState`.
@MainActor
final class CRTextFieldCoordinator: NSObject, NSTextFieldDelegate, NSSearchFieldDelegate {
    @Binding var text: String
    weak var control: NSTextField?
    var lastFocusNonce = 0
    let dismissOnEscape: Bool

    init(text: Binding<String>, dismissOnEscape: Bool = false) { _text = text; self.dismissOnEscape = dismissOnEscape }

    func syncFocus(nonce: Int, on view: NSTextField) {
        control = view
        if view.stringValue != text { view.stringValue = text }
        if lastFocusNonce != nonce {
            lastFocusNonce = nonce
            DispatchQueue.main.async { [weak view] in view?.window?.makeFirstResponder(view) }
        }
    }

    nonisolated func controlTextDidChange(_ obj: Notification) {
        MainActor.assumeIsolated { guard let control, text != control.stringValue else { return }; text = control.stringValue }
    }

    nonisolated func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        return MainActor.assumeIsolated {
            guard dismissOnEscape else { return false }
            if !text.isEmpty { text = ""; self.control?.stringValue = "" }
            self.control?.window?.makeFirstResponder(nil)
            return true
        }
    }
}

struct CRPlainTextField: NSViewRepresentable {
    @Binding var text: String; var placeholder: String; var focusNonce = 0; var font: NSFont = .systemFont(ofSize: 12)
    private static let primaryColor = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(crHex: 0xF5F5F7) : NSColor(crHex: 0x1D1D1F) }
    private static let placeholderColor = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(crHex: 0x98989D) : NSColor(crHex: 0x6E6E73) }

    func makeCoordinator() -> CRTextFieldCoordinator { CRTextFieldCoordinator(text: $text) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none; field.textColor = Self.primaryColor
        field.font = font; field.lineBreakMode = .byTruncatingTail; field.cell?.usesSingleLineMode = true; field.delegate = context.coordinator
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [.foregroundColor: Self.placeholderColor, .font: font])
        context.coordinator.control = field; context.coordinator.lastFocusNonce = focusNonce
        return field
    }
    func updateNSView(_ nsView: NSTextField, context: Context) {
        nsView.textColor = Self.primaryColor
        if nsView.placeholderAttributedString?.string != placeholder {
            nsView.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [.foregroundColor: Self.placeholderColor, .font: font])
        }
        context.coordinator.syncFocus(nonce: focusNonce, on: nsView)
    }
}

struct CRToolbarSearchField: NSViewRepresentable {
    @Binding var text: String; var placeholder = "搜索视频或文件夹…"; var focusNonce = 0
    func makeCoordinator() -> CRTextFieldCoordinator { CRTextFieldCoordinator(text: $text, dismissOnEscape: true) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField(); field.placeholderString = placeholder; field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false; field.controlSize = .regular; field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: 12.5); field.delegate = context.coordinator
        context.coordinator.control = field; context.coordinator.lastFocusNonce = focusNonce
        return field
    }
    func updateNSView(_ nsView: NSSearchField, context: Context) {
        if nsView.placeholderString != placeholder { nsView.placeholderString = placeholder }
        context.coordinator.syncFocus(nonce: focusNonce, on: nsView)
    }
}

struct CRMenuTrigger<Label: View, MenuContent: View>: View {
    let title: String
    @ViewBuilder var menu: MenuContent
    @ViewBuilder var label: Label

    var body: some View {
        // The macOS borderless style rewrites the visual label. Keep the native menu
        // on top so it still owns the click target and accessibility.
        label.accessibilityHidden(true).overlay {
            Menu { menu } label: {
                Rectangle().fill(Color.primary.opacity(0.001)).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(title)
        }
    }
}

struct CRDropdownButton<Content: View>: View {
    let title: String
    let accessibilityName: String
    var height: CGFloat = CRTheme.controlHeight
    var fill: Color = CRTheme.card.opacity(0.85)
    @ViewBuilder var menu: Content

    var body: some View {
        CRMenuTrigger(title: accessibilityName) { menu } label: {
            HStack(spacing: 5) {
                Text(title).font(CRFont.bodySmall).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(CRTheme.textSecondary)
            }
            .foregroundStyle(CRTheme.textPrimary).padding(.horizontal, 9).frame(height: height)
            .crSurface(fill: fill, radius: CRTheme.radiusControl)
            .contentShape(RoundedRectangle(cornerRadius: CRTheme.radiusControl, style: .continuous))
        }.fixedSize()
    }
}

struct CRVisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar; var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView(); view.material = material; view.blendingMode = blendingMode; view.state = .followsWindowActiveState; return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) { nsView.material = material; nsView.blendingMode = blendingMode }
}
