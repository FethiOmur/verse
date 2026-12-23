import AppKit
import SwiftUI
import VerseVoice

// The home window's colours and building blocks (spec 2 and 4; the approved mockups in design/mockups/.../Home.swift).
// Everything on the window glass is a fill, never another glass layer.

// MARK: - Environment

struct HomeInkKey: EnvironmentKey {
    static var defaultValue: VT.Window { VT.Window(dark: false) }
}

extension EnvironmentValues {
    /// The window colours for the current appearance, Increase Contrast and Reduce Transparency.
    var homeInk: VT.Window {
        get { self[HomeInkKey.self] }
        set { self[HomeInkKey.self] = newValue }
    }
}

/// Accessibility state forced by a render (`--render-home`); nil in the app, which reads the system settings.
struct HomeA11yOverride: Equatable, Sendable {
    var reduceTransparency = false
    var increaseContrast = false
}

// MARK: - Text that is either a catalog key or data

/// A component's text: a `LocalizedStringKey` looked up in the module bundle (the language follows `\.locale`), or a string that is
/// data and is shown as it is (session titles, file names, values the brain wrote). Components take a key by default and offer a
/// `verbatim:` overload for data, so a dynamic `String` never reaches the catalog by accident.
struct HomeText {
    private enum Source {
        case key(LocalizedStringKey)
        case verbatim(String)
    }

    private var source: Source

    init(_ key: LocalizedStringKey) { source = .key(key) }
    init(verbatim string: String) { source = .verbatim(string) }

    var text: Text {
        switch source {
        case .key(let key): Text(key, bundle: .module)
        case .verbatim(let string): Text(verbatim: string)
        }
    }
}

// Tokens the shared file doesn't carry. Kept private to the home window.
extension VT.Window {
    /// Segmented control: the selected segment.
    var segmentSelected: Color { dark ? .white.opacity(0.18) : .white }
    /// Plain controls' hairline under Increase Contrast.
    var controlBorder: Color { separator }
}

// MARK: - Buttons

/// Dims a little while pressed; the look comes from the label.
struct HomePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// The page's one primary action: mint fill, `onMint` label, 9 pt radius, 30 pt tall.
struct HomePrimaryButton: View {
    var title: HomeText
    var symbol: String?
    /// A key hint such as "⌘↩": symbols, not words, so it is never looked up.
    var hint: String?
    var shortcut: KeyboardShortcut?
    var action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: LocalizedStringKey, symbol: String? = nil, hint: String? = nil, shortcut: KeyboardShortcut? = nil, action: @escaping () -> Void) {
        self.title = HomeText(title)
        self.symbol = symbol
        self.hint = hint
        self.shortcut = shortcut
        self.action = action
    }

    init(verbatim title: String, symbol: String? = nil, hint: String? = nil, shortcut: KeyboardShortcut? = nil, action: @escaping () -> Void) {
        self.title = HomeText(verbatim: title)
        self.symbol = symbol
        self.hint = hint
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        let button = Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                title.text.lineLimit(1).fixedSize()
                if let hint { Text(verbatim: hint).opacity(0.55) }
            }
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(VT.onMint)
            .padding(.horizontal, 14).frame(height: 30)
            .background(VT.mint, in: RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous))
            .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(HomePressStyle())
        if let shortcut { button.keyboardShortcut(shortcut) } else { button }
    }
}

/// Neutral secondary action.
struct HomeSecondaryButton: View {
    var title: HomeText
    var symbol: String?
    var destructive = false
    /// True: the label may shrink (down to 70%) when its container is narrower than the text, instead of keeping its natural width.
    var flexible = false
    var action: () -> Void
    @Environment(\.homeInk) private var ink
    @Environment(\.isEnabled) private var enabled

    init(_ title: LocalizedStringKey, symbol: String? = nil, destructive: Bool = false, flexible: Bool = false, action: @escaping () -> Void) {
        self.title = HomeText(title)
        self.symbol = symbol
        self.destructive = destructive
        self.flexible = flexible
        self.action = action
    }

    init(verbatim title: String, symbol: String? = nil, destructive: Bool = false, flexible: Bool = false, action: @escaping () -> Void) {
        self.title = HomeText(verbatim: title)
        self.symbol = symbol
        self.destructive = destructive
        self.flexible = flexible
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                if flexible { title.text.lineLimit(1).minimumScaleFactor(0.7) } else { title.text.lineLimit(1).fixedSize() }
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(destructive ? VT.coral : ink.primary)
            .padding(.horizontal, 12).frame(height: 28)
            .background(ink.fill, in: RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous))
            .overlay {
                if ink.increaseContrast {
                    RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous).strokeBorder(ink.controlBorder)
                }
            }
            .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(HomePressStyle())
    }
}

// MARK: - Shared parts with all their states

// One button, one header and one empty state for the pages that have been reworked. The older buttons above stay on the others until
// their page changes.

enum HomeButtonRole {
    /// The one lime action of a view.
    case primary
    case secondary
    /// Text only, for small steps such as "Show all".
    case quiet
}

/// How a control looks in one state: the pointer on it, pressed, with the keyboard, off.
struct HomeControlChrome: ViewModifier {
    var role: HomeButtonRole
    var hover = false
    var pressed = false
    var focused = false
    var enabled = true
    @Environment(\.homeInk) private var ink

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous)
        content
            .font(role == .primary ? VT.Font.controlStrong : role == .quiet ? VT.Font.sectionLabel : VT.Font.control)
            .foregroundStyle(role == .primary ? VT.onMint : role == .quiet && !hover && !pressed ? ink.secondary : ink.primary)
            .padding(.horizontal, role == .quiet ? VT.Space.s : VT.Space.m).frame(minWidth: 28).frame(height: role == .quiet ? 24 : 28)
            .background { shape.fill(role == .primary ? VT.mint : role == .secondary ? ink.fill : .clear) }
            .background { if role != .primary { shape.fill(wash) } }
            .overlay { if role == .primary { shape.fill(wash).allowsHitTesting(false) } }
            .overlay {
                if role == .primary { shape.strokeBorder(ink.accentEdge, lineWidth: 0.5) }
                if ink.increaseContrast, role != .quiet { shape.strokeBorder(ink.controlBorder) }
            }
            .overlay {
                if focused { RoundedRectangle(cornerRadius: VT.Radius.control + 3, style: .continuous).strokeBorder(ink.focusRing, lineWidth: 2).padding(-3) }
            }
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.4)
    }

    private var wash: Color {
        guard enabled, hover || pressed else { return .clear }
        // Lime is a light colour in both appearances: only black shows on it.
        if role == .primary { return .black.opacity(pressed ? 0.14 : 0.06) }
        return pressed ? ink.pressed : ink.hover
    }
}

/// The states as they happen. Hover fades in 120 ms, at once under Reduce Motion.
struct HomeButtonStyle: ButtonStyle {
    var role: HomeButtonRole = .secondary

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, role: role) }

    private struct Label: View {
        var configuration: Configuration
        var role: HomeButtonRole
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .modifier(HomeControlChrome(role: role, hover: hover, pressed: configuration.isPressed, focused: focused, enabled: enabled))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hover)
                .onHover { hover = $0 }
        }
    }
}

struct HomeButton: View {
    var title: HomeText
    var symbol: String?
    var role: HomeButtonRole
    var action: () -> Void

    init(_ title: LocalizedStringKey, symbol: String? = nil, role: HomeButtonRole = .secondary, action: @escaping () -> Void) {
        self.title = HomeText(title)
        self.symbol = symbol
        self.role = role
        self.action = action
    }

    init(verbatim title: String, symbol: String? = nil, role: HomeButtonRole = .secondary, action: @escaping () -> Void) {
        self.title = HomeText(verbatim: title)
        self.symbol = symbol
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                title.text.lineLimit(1).fixedSize()
            }
        }
        .buttonStyle(HomeButtonStyle(role: role)).focusEffectDisabled()
    }
}

/// The top of a detail column: the title on its own line, what it is under it, then the actions. The actions never share the title's line:
/// in three languages and at the smallest window there is no room for both.
struct HomeDetailHeader<Accessory: View, Actions: View>: View {
    /// Data: a name, a date.
    var title: String
    var meta: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var actions: Actions
    @Environment(\.homeInk) private var ink

    var body: some View {
        VStack(alignment: .leading, spacing: VT.Space.m) {
            VStack(alignment: .leading, spacing: VT.Space.xs) {
                Text(verbatim: title).font(VT.Font.detailTitle).tracking(-0.3).foregroundStyle(ink.primary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: title)).accessibilityAddTraits(.isHeader)
                Text(verbatim: meta).font(VT.Font.callout).foregroundStyle(ink.secondary)
                accessory
            }
            AskFlow(space: VT.Space.s, lineSpacing: VT.Space.s, uniformSpace: true) { actions }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Text on a plate is at most this wide: a longer line is hard to follow back to the next one.
enum HomeReading {
    static let width: CGFloat = 760
}

/// Nothing to show, and what to do about it.
struct HomeEmptyState: View {
    var symbol: String
    var title: HomeText
    var text: HomeText
    @Environment(\.homeInk) private var ink

    init(symbol: String, title: LocalizedStringKey, text: LocalizedStringKey) {
        self.symbol = symbol
        self.title = HomeText(title)
        self.text = HomeText(text)
    }

    var body: some View {
        VStack(spacing: VT.Space.s) {
            Image(systemName: symbol).font(.system(size: 24, weight: .light)).foregroundStyle(ink.tertiary).padding(.bottom, VT.Space.xs).accessibilityHidden(true)
            title.text.font(VT.Font.title).foregroundStyle(ink.primary)
            text.text.font(VT.Font.body).foregroundStyle(ink.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center).frame(maxWidth: 380)
        .frame(maxWidth: .infinity).padding(.vertical, VT.Space.xxxl)
        .accessibilityElement(children: .combine)
    }
}

/// The first `cap` items and a button for the rest. One item over the cap is shown: a button would take its place.
struct HomeCappedList<Item, Row: View>: View {
    var items: [Item]
    var cap: Int
    var spacing: CGFloat
    @ViewBuilder var row: (Item) -> Row
    @State private var all = false

    init(_ items: [Item], cap: Int, spacing: CGFloat = 14, @ViewBuilder row: @escaping (Item) -> Row) {
        self.items = items
        self.cap = cap
        self.spacing = spacing
        self.row = row
    }

    /// How many show before he asks for the rest.
    static func shown(_ count: Int, cap: Int) -> Int { count <= cap + 1 ? count : cap }

    var body: some View {
        let first = Self.shown(items.count, cap: cap)
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(0..<(all ? items.count : first), id: \.self) { row(items[$0]) }
            if first < items.count {
                HomeButton(all ? "Show fewer" : "Show all \(items.count)", role: .quiet) { all.toggle() }
                    // The words line up with the text above them, not the button's edge.
                    .padding(.leading, -VT.Space.s)
            }
        }
    }
}

// MARK: - Groups and rows

/// Grouped rows on the window glass (System Settings pattern). `plate` is the reading plate for long text.
struct HomeGroup<Content: View>: View {
    var plate = false
    @ViewBuilder var content: Content
    @Environment(\.homeInk) private var ink

    init(plate: Bool = false, @ViewBuilder content: () -> Content) {
        self.plate = plate
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VT.Radius.group, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(plate ? ink.plate : ink.group, in: shape)
            .overlay { shape.strokeBorder(ink.groupEdge, lineWidth: 1) }
    }
}

struct HomeRowDivider: View {
    var inset: CGFloat = 14
    @Environment(\.homeInk) private var ink
    var body: some View { Rectangle().fill(ink.separator).frame(height: 1).padding(.leading, inset) }
}

/// Label left, value or control right, 40 pt minimum.
struct HomeRow<Trailing: View>: View {
    var label: HomeText
    var detail: HomeText?
    @ViewBuilder var trailing: Trailing
    @Environment(\.homeInk) private var ink

    init(_ label: LocalizedStringKey, detail: LocalizedStringKey? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.label = HomeText(label)
        self.detail = detail.map { HomeText($0) }
        self.trailing = trailing()
    }

    /// A label that is data, with data (or nothing) under it.
    init(verbatim label: String, detail: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.label = HomeText(verbatim: label)
        self.detail = detail.map { HomeText(verbatim: $0) }
        self.trailing = trailing()
    }

    init(label: HomeText, detail: HomeText?, @ViewBuilder trailing: () -> Trailing) {
        self.label = label
        self.detail = detail
        self.trailing = trailing()
    }

    /// A fixed label with a detail line that is data.
    init(_ label: LocalizedStringKey, verbatimDetail detail: String?, @ViewBuilder trailing: () -> Trailing) {
        self.label = HomeText(label)
        self.detail = detail.map { HomeText(verbatim: $0) }
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                label.text.font(VT.Font.body).foregroundStyle(ink.primary)
                if let detail { detail.text.font(VT.Font.callout).foregroundStyle(ink.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 16)
            trailing
        }
        .padding(.horizontal, 14).padding(.vertical, detail == nil ? 0 : 8).frame(minHeight: 40)
    }
}

extension HomeRow where Trailing == Text {
    /// `value` is data (a count, a name, a formatted date), shown as it is.
    init(_ label: LocalizedStringKey, value: String) {
        self.init(label) { Text(verbatim: value) }
    }

    init(verbatim label: String, value: String) {
        self.init(verbatim: label) { Text(verbatim: value) }
    }
}

struct HomeSectionHeader: View {
    var text: HomeText
    @Environment(\.homeInk) private var ink
    init(_ text: LocalizedStringKey) { self.text = HomeText(text) }
    init(verbatim text: String) { self.text = HomeText(verbatim: text) }
    var body: some View {
        text.text.font(.system(size: 12, weight: .semibold)).foregroundStyle(ink.secondary)
            .padding(.leading, 4).padding(.top, 20).padding(.bottom, 7)
    }
}

/// A small note under a group.
struct HomeFootnote: View {
    var text: HomeText
    @Environment(\.homeInk) private var ink
    init(_ text: LocalizedStringKey) { self.text = HomeText(text) }
    init(verbatim text: String) { self.text = HomeText(verbatim: text) }
    var body: some View {
        text.text.font(VT.Font.callout).foregroundStyle(ink.tertiary)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, 4).padding(.top, 7)
    }
}

struct HomePageHeader<Actions: View>: View {
    var title: HomeText
    var subtitle: HomeText?
    @ViewBuilder var actions: Actions
    @Environment(\.homeInk) private var ink

    init(_ title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = HomeText(title)
        self.subtitle = subtitle.map { HomeText($0) }
        self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 5) {
                title.text.font(VT.Font.largeTitle).tracking(VT.Font.largeTitleTracking).foregroundStyle(ink.primary)
                if let subtitle { subtitle.text.font(VT.Font.body).foregroundStyle(ink.secondary) }
            }
            Spacer()
            HStack(spacing: 8) { actions }
        }
    }
}

extension HomePageHeader where Actions == EmptyView {
    init(_ title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil) {
        self.init(title, subtitle: subtitle) { EmptyView() }
    }
}

// MARK: - Controls

/// The mockup's segmented control: neutral track, the selected segment lifted, no accent.
struct HomeSegmented<T: Hashable>: View {
    var items: [(label: HomeText, value: T)]
    @Binding var selection: T
    @State private var hovered: Int?
    @Environment(\.homeInk) private var ink

    init(_ items: [(label: LocalizedStringKey, value: T)], selection: Binding<T>) {
        self.items = items.map { (HomeText($0.label), $0.value) }
        _selection = selection
    }

    /// Labels that are data (enum raw values, names).
    init(verbatim items: [(label: String, value: T)], selection: Binding<T>) {
        self.items = items.map { (HomeText(verbatim: $0.label), $0.value) }
        _selection = selection
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items.indices, id: \.self) { i in
                let on = items[i].value == selection
                Button { selection = items[i].value } label: {
                    items[i].label.text.font(.system(size: 12, weight: on ? .semibold : .medium))
                        .foregroundStyle(on || hovered == i ? ink.primary : ink.secondary)
                        .padding(.horizontal, 11).frame(height: 24).contentShape(Rectangle())
                        .background(on ? ink.segmentSelected : .clear, in: RoundedRectangle(cornerRadius: VT.Radius.chip, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { if $0 { hovered = i } else if hovered == i { hovered = nil } }
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(ink.fill, in: RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous))
        .overlay {
            if ink.increaseContrast {
                RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous).strokeBorder(ink.controlBorder)
            }
        }
    }
}

/// One choice in a popup.
struct HomeOption<T: Hashable> {
    var label: HomeText
    var value: T
    var enabled = true

    init(_ label: LocalizedStringKey, _ value: T, enabled: Bool = true) {
        self.label = HomeText(label)
        self.value = value
        self.enabled = enabled
    }

    /// A label that is data (a voice name, a language name, a session).
    init(verbatim label: String, _ value: T, enabled: Bool = true) {
        self.label = HomeText(verbatim: label)
        self.value = value
        self.enabled = enabled
    }
}

/// A titled group of popup choices ("Next meetings", "Other sessions"); a nil title draws the choices without a header.
struct HomeOptionSection<T: Hashable>: Identifiable {
    var title: HomeText?
    var options: [HomeOption<T>]
    var id: Int

    init(_ title: LocalizedStringKey?, id: Int, options: [HomeOption<T>]) {
        self.title = title.map { HomeText($0) }
        self.options = options
        self.id = id
    }
}

/// A value with up/down chevrons that opens a menu (the mockup's popup).
struct HomePopup<T: Hashable>: View {
    @Binding var selection: T
    var options: [HomeOption<T>]
    /// The options in titled groups; empty: `options` as one list.
    var sections: [HomeOptionSection<T>] = []
    /// What the closed popup shows for `selection`, when that differs from its row (rows can carry a mark).
    var current: HomeText?
    /// Shown when `selection` is none of the options.
    var fallback: HomeText = HomeText(verbatim: "")
    @Environment(\.homeInk) private var ink

    init(selection: Binding<T>, options: [HomeOption<T>], fallback: LocalizedStringKey) {
        _selection = selection
        self.options = options
        self.fallback = HomeText(fallback)
    }

    init(selection: Binding<T>, options: [HomeOption<T>]) {
        _selection = selection
        self.options = options
    }

    init(selection: Binding<T>, sections: [HomeOptionSection<T>], current: String?, fallback: LocalizedStringKey) {
        _selection = selection
        self.sections = sections
        self.options = sections.flatMap(\.options)
        self.current = current.map { HomeText(verbatim: $0) }
        self.fallback = HomeText(fallback)
    }

    private func choices(_ list: [HomeOption<T>]) -> some View {
        ForEach(list, id: \.value) { $0.label.text.tag($0.value).disabled(!$0.enabled) }
    }

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                if sections.isEmpty {
                    choices(options)
                } else {
                    ForEach(sections) { section in
                        if let title = section.title {
                            Section { choices(section.options) } header: { title.text }
                        } else {
                            choices(section.options)
                        }
                    }
                }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 5) {
                (options.first { $0.value == selection }.map { current ?? $0.label } ?? fallback).text.font(VT.Font.body).foregroundStyle(ink.primary)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(ink.secondary)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}

/// A menu drawn as a secondary button ("Use for this meeting"): the same label, size and fill as `HomeSecondaryButton`.
struct HomeMenuButton<Content: View>: View {
    var title: HomeText
    @ViewBuilder var content: Content
    @Environment(\.homeInk) private var ink
    @Environment(\.isEnabled) private var enabled

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = HomeText(title)
        self.content = content()
    }

    var body: some View {
        Menu { content } label: {
            title.text.lineLimit(1).fixedSize()
                .font(.system(size: 13, weight: .medium)).foregroundStyle(ink.primary)
                .padding(.horizontal, 12).frame(height: 28)
                .background(ink.fill, in: RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous))
                .overlay {
                    if ink.increaseContrast {
                        RoundedRectangle(cornerRadius: VT.Radius.control, style: .continuous).strokeBorder(ink.controlBorder)
                    }
                }
                .opacity(enabled ? 1 : 0.4)
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}

/// A field that reads as a value: right-aligned, no frame. `lines` lets it grow to a few lines.
struct HomeValueField: View {
    var prompt: HomeText
    @Binding var text: String
    var lines: ClosedRange<Int> = 1...1
    var onSubmit: (() -> Void)?
    @Environment(\.homeInk) private var ink

    init(_ prompt: LocalizedStringKey, text: Binding<String>, lines: ClosedRange<Int> = 1...1, onSubmit: (() -> Void)? = nil) {
        self.prompt = HomeText(prompt)
        _text = text
        self.lines = lines
        self.onSubmit = onSubmit
    }

    init(verbatim prompt: String, text: Binding<String>, lines: ClosedRange<Int> = 1...1, onSubmit: (() -> Void)? = nil) {
        self.prompt = HomeText(verbatim: prompt)
        _text = text
        self.lines = lines
        self.onSubmit = onSubmit
    }

    var body: some View {
        TextField("", text: $text, prompt: prompt.text.foregroundStyle(ink.tertiary), axis: lines.upperBound > 1 ? .vertical : .horizontal)
            .textFieldStyle(.plain).font(VT.Font.body).foregroundStyle(ink.secondary)
            .multilineTextAlignment(.trailing).lineLimit(lines)
            .onSubmit { onSubmit?() }
    }
}

/// A multi-line text area with a placeholder, transparent so it sits on a group or a plate.
struct HomeTextArea: View {
    @Binding var text: String
    var placeholder: HomeText
    var minHeight: CGFloat = 60
    var font: Font = VT.Font.body
    var lineSpacing: CGFloat = 3
    @Environment(\.homeInk) private var ink

    init(text: Binding<String>, placeholder: LocalizedStringKey, minHeight: CGFloat = 60, font: Font = VT.Font.body, lineSpacing: CGFloat = 3) {
        _text = text
        self.placeholder = HomeText(placeholder)
        self.minHeight = minHeight
        self.font = font
        self.lineSpacing = lineSpacing
    }

    init(text: Binding<String>, verbatimPlaceholder placeholder: String, minHeight: CGFloat = 60, font: Font = VT.Font.body, lineSpacing: CGFloat = 3) {
        _text = text
        self.placeholder = HomeText(verbatim: placeholder)
        self.minHeight = minHeight
        self.font = font
        self.lineSpacing = lineSpacing
    }

    var body: some View {
        TextEditor(text: $text)
            .font(font).lineSpacing(lineSpacing).foregroundStyle(ink.secondary)
            .scrollContentBackground(.hidden)
            .frame(minHeight: minHeight)
            .padding(.horizontal, -5).padding(.vertical, -4)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    placeholder.text.font(font).foregroundStyle(ink.tertiary).allowsHitTesting(false)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
    }
}

/// The mockup's switch: accent (lime) when on, a neutral track when off. Drawn here (not `NSSwitch`) so it stays lime when the
/// window is not key; VoiceOver sees a normal toggle.
struct HomeSwitch: View {
    @Binding var isOn: Bool
    @Environment(\.homeInk) private var ink
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button { isOn.toggle() } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? VT.mint : ink.fill).frame(width: 34, height: 20)
                    .overlay { if isOn { Capsule().strokeBorder(ink.accentEdge, lineWidth: 0.5) } }
                    .overlay { if ink.increaseContrast { Capsule().strokeBorder(ink.controlBorder) } }
                Circle().fill(Color.white).frame(width: 16, height: 16).padding(2)
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
            }
            .animation(.easeOut(duration: 0.12), value: isOn)
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle("", isOn: $isOn).labelsHidden() }
    }
}

struct HomeToggleRow: View {
    var label: HomeText
    var detail: HomeText?
    @Binding var isOn: Bool

    init(_ label: LocalizedStringKey, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        self.label = HomeText(label)
        self.detail = detail.map { HomeText($0) }
        _isOn = isOn
    }

    /// A fixed label with a detail line that is data (a status the model wrote).
    init(_ label: LocalizedStringKey, verbatimDetail detail: String?, isOn: Binding<Bool>) {
        self.label = HomeText(label)
        self.detail = detail.map { HomeText(verbatim: $0) }
        _isOn = isOn
    }

    var body: some View {
        HomeRow(label: label, detail: detail) { HomeSwitch(isOn: $isOn) }
            .accessibilityElement(children: .combine)
    }
}

/// The mockup's slider: a 5 pt track filled with the accent and a white pill knob. Drawn here for the same reason as `HomeSwitch`.
struct HomeSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double?
    var width: CGFloat = 220
    @Environment(\.homeInk) private var ink
    @Environment(\.isEnabled) private var enabled

    private var fraction: CGFloat { CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound)).clamped(to: 0...1) }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(ink.fill).frame(width: width, height: 5)
            Capsule().fill(VT.mint).frame(width: width * fraction, height: 5)
                .overlay { Capsule().strokeBorder(ink.accentEdge, lineWidth: 0.5) }
            Capsule().fill(Color.white).frame(width: 22, height: 15)
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                .offset(x: width * fraction - 11)
        }
        .frame(width: width, height: 20)
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.4)
        .gesture(DragGesture(minimumDistance: 0).onChanged { g in
            guard enabled else { return }
            let f = Double((g.location.x / width).clamped(to: 0...1))
            var v = range.lowerBound + f * (range.upperBound - range.lowerBound)
            if let step { v = ((v / step).rounded() * step).clamped(to: range) }
            if v != value { value = v }
        })
        .accessibilityRepresentation { Slider(value: $value, in: range).labelsHidden() }
    }
}

struct HomeSliderRow: View {
    var label: HomeText
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double?
    /// The formatted value ("62 %", "45 s"): data.
    var text: String
    @Environment(\.homeInk) private var ink

    init(label: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>, step: Double? = nil, text: String) {
        self.label = HomeText(label)
        _value = value
        self.range = range
        self.step = step
        self.text = text
    }

    var body: some View {
        HomeRow(label: label, detail: nil) {
            HomeSlider(value: $value, range: range, step: step)
            Text(verbatim: text).font(VT.Font.body).foregroundStyle(ink.secondary).monospacedDigit().frame(width: 54, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Status line such as "Saved" or an error.
struct HomeNote: View {
    var text: HomeText
    var isError = false
    @Environment(\.homeInk) private var ink

    init(text: LocalizedStringKey, isError: Bool = false) {
        self.text = HomeText(text)
        self.isError = isError
    }

    /// A message that is data or was built by a model (an error, a status line).
    init(verbatim text: String, isError: Bool = false) {
        self.text = HomeText(verbatim: text)
        self.isError = isError
    }

    var body: some View {
        text.text.font(VT.Font.callout).foregroundStyle(isError ? VT.coral : ink.secondary)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}

// MARK: - Scroll container for single-column pages

/// A single-column page: 28 pt side padding, 22 top, content at most 760 wide.
struct HomeColumnPage<Content: View>: View {
    @ViewBuilder var content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { content }
                .padding(.horizontal, 28).padding(.top, 22).padding(.bottom, 28)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }
}

// MARK: - Cloud voice keys

/// Which cloud voices have a key saved. Shares `HomeVoiceKeyAvailability` (SettingsView.swift), which reads the Keychain
/// off the main thread and then publishes.
typealias HomeVoiceKeys = HomeVoiceKeyAvailability
