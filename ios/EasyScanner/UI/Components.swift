import SwiftUI
import UIKit

// MARK: - Surfaces

private struct OnGlassKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set inside a `CameraPanel`: controls there draw no glass of their own.
    var onGlass: Bool {
        get { self[OnGlassKey.self] }
        set { self[OnGlassKey.self] = newValue }
    }
}

/// Liquid Glass for one element of the control layer over the camera, opaque
/// with Reduce Transparency, and nothing inside a panel that is glass already.
private struct ControlSurface<S: Shape>: ViewModifier {
    let shape: S
    let glass: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.onGlass) private var onGlass

    func body(content: Content) -> some View {
        if !glass || onGlass {
            content.background(Color(uiColor: .tertiarySystemFill), in: shape)
        } else if reduceTransparency {
            content.background(Color(uiColor: .secondarySystemBackground), in: shape)
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

/// The panel of controls and live status that floats over the camera picture.
/// Use at most one or two per screen.
struct CameraPanel<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        // the environment goes to the content only: the panel itself draws the glass
        content
            .environment(\.onGlass, true)
            .padding(Theme.Spacing.l)
            .modifier(ControlSurface(shape: RoundedRectangle(cornerRadius: Theme.Radius.l, style: .continuous), glass: true))
    }
}

// MARK: - Status

/// A short status: symbol and text. Only the symbol carries the tone's colour.
struct StatusChip: View {
    private let text: String
    private let tone: Tone
    private let symbol: String?
    private let overCamera: Bool

    init(_ text: String, tone: Tone = .neutral, symbol: String? = nil, overCamera: Bool = false) {
        self.text = text
        self.tone = tone
        self.symbol = symbol
        self.overCamera = overCamera
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
            Image(systemName: symbol ?? tone.symbol)
                .foregroundStyle(tone.color)
            Text(text)
                .foregroundStyle(.primary)
                .monospacedDigit()
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, Theme.Spacing.m)
        .padding(.vertical, Theme.Spacing.s)
        .modifier(ControlSurface(shape: Capsule(), glass: overCamera))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tone.spokenName.map { "\($0): \(text)" } ?? text)
    }
}

// MARK: - Steps

enum StepState: Hashable {
    case done, current, open, locked

    var symbol: String {
        switch self {
        case .done: return "checkmark.circle.fill"
        case .current: return "record.circle"
        case .open: return "circle"
        case .locked: return "lock.fill"
        }
    }

    var spoken: String {
        switch self {
        case .done: return String(localized: "done")
        case .current: return String(localized: "current step")
        case .open: return String(localized: "available")
        case .locked: return String(localized: "locked")
        }
    }
}

struct StepItem: Identifiable, Equatable {
    let id: Int
    let title: String
    let state: StepState
}

/// The guided steps. Every step can be tapped, a locked one too, so that the
/// screen can say what it waits for. Where the titles do not fit (large text,
/// narrow window) it shows the symbols and the current step's title.
struct StepStrip: View {
    private let items: [StepItem]
    private let overCamera: Bool
    private let onSelect: (Int) -> Void

    init(_ items: [StepItem], overCamera: Bool = false, onSelect: @escaping (Int) -> Void) {
        self.items = items
        self.overCamera = overCamera
        self.onSelect = onSelect
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.xs) {
                ForEach(items) { item in cell(item, titled: true) }
            }
            VStack(spacing: Theme.Spacing.xs) {
                HStack(spacing: 0) {
                    ForEach(items) { item in cell(item, titled: false) }
                }
                if let i = items.firstIndex(where: { $0.state == .current }) {
                    Text("Step \(i + 1) of \(items.count): \(items[i].title)")
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.s)
        .padding(.vertical, Theme.Spacing.xs)
        .modifier(ControlSurface(shape: RoundedRectangle(cornerRadius: Theme.Radius.m, style: .continuous), glass: overCamera))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Steps"))
    }

    private func cell(_ item: StepItem, titled: Bool) -> some View {
        Button {
            onSelect(item.id)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: item.state.symbol)
                    .foregroundStyle(symbolColor(item.state))
                    .imageScale(.medium)
                if titled {
                    Text(item.title)
                        .font(.caption.weight(item.state == .current ? .semibold : .regular))
                        .foregroundStyle(item.state == .current ? Color.primary : Color.secondary)
                        .lineLimit(1)
                }
                Capsule()
                    .fill(item.state == .current ? Theme.accent : Color.clear)
                    .frame(height: 3)
            }
            .frame(maxWidth: .infinity, minHeight: Theme.minTarget)
            .frame(minWidth: titled ? Theme.minTarget : 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.state.spoken)
        .accessibilityAddTraits(item.state == .current ? .isSelected : [])
    }

    private func symbolColor(_ s: StepState) -> Color {
        switch s {
        case .done: return Theme.success
        case .current: return Theme.accent
        case .open, .locked: return Theme.neutral
        }
    }
}

// MARK: - Progress

/// A task under way: a title, a bar (determinate when `value`, 0...1, is
/// known) and a line of detail.
struct ProgressPanel: View {
    private let title: String
    private let detail: String?
    private let value: Double?
    private let tone: Tone
    /// Where the height is short the detail takes the percentage's place.
    @Environment(\.lowActions) private var low

    init(title: String, detail: String? = nil, value: Double?, tone: Tone = .accent) {
        self.title = title
        self.detail = detail
        self.value = value
        self.tone = tone
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
                if tone != .accent && tone != .neutral {
                    Image(systemName: tone.symbol)
                        .foregroundStyle(tone.color)
                }
                Text(title).font(.headline)
                Spacer(minLength: Theme.Spacing.s)
                if low, let detail {
                    Text(detail)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if let value {
                    Text(clamped(value), format: .percent.precision(.fractionLength(0)))
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            if let value {
                ProgressView(value: clamped(value))
                    .tint(tone.color)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
            if let detail, !low {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func clamped(_ v: Double) -> Double {
        v.isFinite ? min(max(v, 0), 1) : 0
    }
}

// MARK: - Buttons

extension EnvironmentValues {
    /// Less tall buttons, still 44 points, where the height is short.
    @Entry var lowActions = false
    /// Labels keep to one line: for buttons side by side.
    @Entry var oneLineActions = false
}

private struct ActionLabel: View {
    let title: String
    let symbol: String?
    let fullWidth: Bool
    @Environment(\.lowActions) private var low
    @Environment(\.oneLineActions) private var oneLine

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            if let symbol { Image(systemName: symbol) }
            Text(title)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: oneLine, vertical: false)
        }
        .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: low ? 30 : 28)
    }
}

/// The one main action of a view. Glass when it floats over the camera,
/// otherwise the system's bordered prominent button.
struct PrimaryActionButton: View {
    private let title: String
    private let symbol: String?
    private let tone: Tone
    private let overCamera: Bool
    private let fullWidth: Bool
    private let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.onGlass) private var onGlass
    @Environment(\.lowActions) private var low

    /// `tone` is `.accent`, or `.danger` for an action that destroys.
    init(_ title: String, symbol: String? = nil, tone: Tone = .accent, overCamera: Bool = false, fullWidth: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.tone = tone
        self.overCamera = overCamera
        self.fullWidth = fullWidth
        self.action = action
    }

    var body: some View {
        if overCamera && !onGlass {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    private var button: some View {
        Button(role: tone == .danger ? .destructive : nil, action: action) {
            ActionLabel(title: title, symbol: symbol, fullWidth: fullWidth)
                .fontWeight(.semibold)
                .foregroundStyle(isEnabled ? (tone == .danger ? Theme.onDanger : Theme.onAccent) : Color.secondary)
        }
        .controlSize(low ? .regular : .large)
        .tint(tone == .danger ? Theme.danger : Theme.accentFill)
    }
}

/// Any other action: monochrome glass over the camera, otherwise bordered.
struct SecondaryActionButton: View {
    private let title: String
    private let symbol: String?
    private let role: ButtonRole?
    private let overCamera: Bool
    private let fullWidth: Bool
    private let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.onGlass) private var onGlass
    @Environment(\.lowActions) private var low

    init(_ title: String, symbol: String? = nil, role: ButtonRole? = nil, overCamera: Bool = false, fullWidth: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.role = role
        self.overCamera = overCamera
        self.fullWidth = fullWidth
        self.action = action
    }

    var body: some View {
        if overCamera && !onGlass {
            button.buttonStyle(.glass)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private var button: some View {
        Button(role: role, action: action) {
            ActionLabel(title: title, symbol: symbol, fullWidth: fullWidth)
                .foregroundStyle(labelColor)
        }
        .controlSize(low ? .regular : .large)
        .tint(role == .destructive ? Theme.danger : Theme.neutral)
    }

    private var labelColor: Color {
        if !isEnabled { return Color.secondary }
        return role == .destructive ? Theme.danger : Color.primary
    }
}

/// All the actions of a panel that is short of height, the main one last: in
/// one row, else in pairs, else stacked, the first that fits the width.
struct PackedActions<Item: Identifiable, Label: View>: View {
    private let items: [Item]
    private let button: (Item) -> Label

    init(_ items: [Item], @ViewBuilder button: @escaping (Item) -> Label) {
        self.items = items
        self.button = button
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(items).environment(\.oneLineActions, true)
            VStack(spacing: Theme.Spacing.s) {
                ForEach(pairs, id: \.first?.id) { row($0) }
            }
            .environment(\.oneLineActions, true)
            VStack(spacing: Theme.Spacing.s) {
                ForEach(items) { button($0) }
            }
        }
        .environment(\.lowActions, true)
    }

    private var pairs: [[Item]] {
        stride(from: 0, to: items.count, by: 2).map { Array(items[$0..<min($0 + 2, items.count)]) }
    }

    private func row(_ items: [Item]) -> some View {
        HStack(spacing: Theme.Spacing.s) {
            ForEach(items) { button($0) }
        }
    }
}

/// Buttons side by side, stacked when the text is large or they do not fit.
/// Over the camera their glass shapes blend as one group.
struct ActionRow<Content: View>: View {
    private let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        GlassEffectContainer(spacing: Theme.Spacing.m) {
            if typeSize.isAccessibilitySize {
                VStack(spacing: Theme.Spacing.m) { content }
            } else {
                // stacked too where a narrow panel would break the labels
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Spacing.m) { content }
                    VStack(spacing: Theme.Spacing.m) { content }
                }
            }
        }
    }
}

// MARK: - Toast

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let tone: Tone

    init(_ text: String, tone: Tone = .neutral) {
        self.text = text
        self.tone = tone
    }
}

/// A passing message over the view.
struct Toast: View {
    private let message: ToastMessage

    init(_ message: ToastMessage) {
        self.message = message
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
            Image(systemName: message.tone.symbol)
                .foregroundStyle(message.tone.color)
            Text(message.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.m)
        .frame(minHeight: Theme.minTarget)
        .modifier(ControlSurface(shape: RoundedRectangle(cornerRadius: Theme.Radius.l, style: .continuous), glass: true))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(message.tone.spokenName.map { "\($0): \(message.text)" } ?? message.text)
    }
}

private struct ToastModifier: ViewModifier {
    @Binding var message: ToastMessage?
    let haptics: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let shown = message {
                    Button {
                        message = nil
                    } label: {
                        Toast(shown)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("Dismisses the message"))
                    .padding(Theme.Spacing.l)
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.3), value: message)
            .sensoryFeedback(trigger: message) { _, new in
                haptics ? new?.tone.feedback : nil
            }
            .task(id: message?.id) {
                guard let shown = message else { return }
                AccessibilityNotification.Announcement(shown.text).post()
                // an error stays until it is dismissed
                if shown.tone == .danger { return }
                let seconds: Double = UIAccessibility.isVoiceOverRunning ? 10 : 4
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled && message?.id == shown.id { message = nil }
            }
    }
}

extension View {
    /// Shows `message` at the top until it times out or is tapped. Leave
    /// `haptics` off while the camera and the motion sensors measure.
    func toast(_ message: Binding<ToastMessage?>, haptics: Bool = false) -> some View {
        modifier(ToastModifier(message: message, haptics: haptics))
    }
}

// MARK: - Rows and states

/// A named value; the two stack when they do not fit side by side.
struct MetricRow: View {
    private let label: String
    private let value: String
    private let tone: Tone?

    init(_ label: String, _ value: String, tone: Tone? = nil) {
        self.label = label
        self.value = value
        self.tone = tone
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.m) {
                Text(label).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: Theme.Spacing.s)
                valueView.lineLimit(1)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(label).foregroundStyle(.secondary)
                valueView
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(tone?.spokenName.map { "\($0), \(value)" } ?? value)
    }

    private var valueView: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
            if let tone {
                Image(systemName: tone.symbol).foregroundStyle(tone.color)
            }
            Text(value).monospacedDigit()
        }
    }
}

/// Nothing to show yet, and what to do about it.
struct EmptyState: View {
    private let title: String
    private let symbol: String
    private let message: String?
    private let actionTitle: String?
    private let action: (() -> Void)?

    init(_ title: String, symbol: String, message: String? = nil, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            if let message { Text(message) }
        } actions: {
            if let actionTitle, let action {
                PrimaryActionButton(actionTitle, fullWidth: false, action: action)
            }
        }
    }
}

// MARK: - Legends

/// What the cloud's colours mean: more of the circle is filled the more
/// viewpoints agreed.
struct CloudLevelLegend: View {
    private let counts: [Int]?
    private let overCamera: Bool

    /// `counts`, if known, has the number of points of each level, pending first.
    init(counts: [Int]? = nil, overCamera: Bool = false) {
        self.counts = counts
        self.overCamera = overCamera
    }

    private static let symbols = ["circle.dashed", "circle.bottomhalf.filled", "circle.inset.filled", "circle.fill"]

    private static var names: [String] {
        [String(localized: "Pending"), String(localized: "Confirmed"), String(localized: "+1 view"), String(localized: "+2 views")]
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.m) { entries(0..<4) }
            Grid(alignment: .leading, horizontalSpacing: Theme.Spacing.m, verticalSpacing: Theme.Spacing.xs) {
                GridRow { entries(0..<2) }
                GridRow { entries(2..<4) }
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) { entries(0..<4) }
        }
        .font(.footnote)
        .padding(.horizontal, Theme.Spacing.m)
        .padding(.vertical, Theme.Spacing.s)
        .modifier(ControlSurface(shape: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous), glass: overCamera))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Cloud"))
    }

    private func entries(_ range: Range<Int>) -> some View {
        ForEach(range, id: \.self) { i in
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: Self.symbols[i]).foregroundStyle(Theme.level(i))
                Text(text(i)).monospacedDigit().lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func text(_ i: Int) -> String {
        let name = Self.names[i]
        guard let counts, i < counts.count else { return name }
        return "\(name) \(counts[i].formatted())"
    }
}

/// The height colouring's scale, low to high, in millimetres.
struct HeightLegend: View {
    private let lo: Float
    private let hi: Float
    @Environment(\.colorScheme) private var scheme

    init(lo: Float, hi: Float) {
        self.lo = lo
        self.hi = hi
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            Text(verbatim: String(format: "%.0f", lo))
            LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing)
                .frame(minWidth: 80, maxWidth: 200)
                .frame(height: 8)
                .clipShape(Capsule())
            Text(verbatim: String(format: "%.0f mm", hi))
        }
        .font(.footnote)
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Height colours"))
        .accessibilityValue(Text("from \(Int(lo.rounded())) to \(Int(hi.rounded())) millimetres"))
    }

    private var stops: [Color] {
        HeightRamp.legend(onLight: scheme == .light).map { c in
            Color(.sRGB, red: Double(c.x) / 255, green: Double(c.y) / 255, blue: Double(c.z) / 255, opacity: 1)
        }
    }
}
