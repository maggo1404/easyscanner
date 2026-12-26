import SwiftUI

/// One row of the catalog, by its kind.
struct SettingRow: View {
    let item: SettingItem
    let store: SettingsStore
    var typing: FocusState<String?>.Binding
    /// A note to show after a switch was flipped.
    let warn: (String) -> Void

    var body: some View {
        switch item.kind {
        case .toggle:
            toggle
        case .slider(let range, let step, let unit):
            SliderSettingRow(item: item, store: store, range: range, step: step, unit: unit)
        case .choice(let options):
            ChoiceSettingRow(item: item, store: store, options: options)
        case .camera:
            CameraSettingRow(item: item, store: store)
        case .number(let spec):
            NumberSettingRow(item: item, store: store, spec: spec, typing: typing)
        case .text(let message):
            TextSettingRow(item: item, store: store, message: message, typing: typing)
        case .link(let destination):
            link(destination)
        case .info:
            info
        }
    }

    private var toggle: some View {
        Toggle(isOn: Binding(get: { store.value(item.key) == .bool(true) }, set: { on in
            store.set(item.key, .bool(on))
            if let note = SettingsCatalog.warning(afterSetting: item.key, to: on) { warn(note) }
        })) {
            SettingLabel(item: item)
        }
    }

    private func link(_ destination: SettingDestination) -> some View {
        NavigationLink(value: destination) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(item.title)
                if let summary {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// What a link leads to holds now, else what it is for.
    private var summary: String? {
        switch item.key {
        case "screen_board": return SettingsCatalog.boardSummary(store.settings)
        case "screen_photos": return SettingsCatalog.photoSummary(store.settings)
        case "screen_about": return String(localized: "Version \(AppFiles.version)")
        default: return item.explanation.map { String(localized: $0) }
        }
    }

    @ViewBuilder private var info: some View {
        if let explanation = item.explanation {
            LabeledContent {
                Text(explanation)
            } label: {
                Text(item.title)
            }
        } else {
            // a note without a value says why the rows below are greyed
            Label {
                Text(item.title)
            } icon: {
                Image(systemName: "lock")
            }
            .foregroundStyle(.secondary)
        }
    }
}

/// A row's title with its explanation below.
private struct SettingLabel: View {
    let item: SettingItem

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(item.title)
            if let explanation = item.explanation {
                Text(explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Whole numbers in steps, with what the number means beside the title.
private struct SliderSettingRow: View {
    let item: SettingItem
    let store: SettingsStore
    let range: ClosedRange<Int>
    let step: Int
    let unit: LocalizedStringResource?

    private var value: Int {
        if case .int(let v)? = store.value(item.key) { return v }
        return range.lowerBound
    }

    /// The nearest step inside the range.
    private func put(_ v: Double) {
        let steps = ((v - Double(range.lowerBound)) / Double(step)).rounded()
        let snapped = min(max(range.lowerBound + Int(steps) * step, range.lowerBound), range.upperBound)
        if snapped != value { store.set(item.key, .int(snapped)) }
    }

    var body: some View {
        let text = SettingsCatalog.sliderText(item.key, value, unit: unit)
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.title).lineLimit(1)
                    Spacer(minLength: Theme.Spacing.s)
                    Text(verbatim: text).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                VStack(alignment: .leading) {
                    Text(item.title)
                    Text(verbatim: text).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .accessibilityHidden(true)
            // no `step:`: hundreds of tick marks would be noise, so `put` snaps
            Slider(value: Binding(get: { Double(value) }, set: { put($0) }),
                   in: Double(range.lowerBound)...Double(range.upperBound)) {
                Text(item.title)
            }
            .accessibilityValue(Text(verbatim: text))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: put(Double(value + step))
                case .decrement: put(Double(value - step))
                @unknown default: break
                }
            }
            if let explanation = item.explanation {
                Text(explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ChoiceSettingRow: View {
    let item: SettingItem
    let store: SettingsStore
    let options: [SettingOption]

    private var selection: Binding<SettingValue> {
        Binding(get: { store.value(item.key) ?? .string("") }, set: { store.set(item.key, $0) })
    }

    /// Long lists and long labels get a screen of their own; short ones a menu.
    private var isLong: Bool {
        options.count > 5 || options.contains { String(localized: $0.label).count > 24 }
    }

    var body: some View {
        if isLong {
            picker.pickerStyle(.navigationLink)
        } else {
            picker.pickerStyle(.menu)
        }
    }

    private var picker: some View {
        Picker(selection: selection) {
            ForEach(options) { option in
                Text(option.label).tag(option.value)
            }
        } label: {
            SettingLabel(item: item)
        }
    }
}

/// The back camera; nothing stored means the first one.
private struct CameraSettingRow: View {
    let item: SettingItem
    let store: SettingsStore
    @State var options: [SettingOption] = []

    var body: some View {
        Group {
            if options.isEmpty {
                LabeledContent {
                    Text("No back camera")
                } label: {
                    Text(item.title)
                }
            } else {
                Picker(selection: Binding(get: { selected }, set: { store.set(item.key, $0) })) {
                    ForEach(options) { option in
                        Text(option.label).tag(option.value)
                    }
                } label: {
                    Text(item.title)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        .onAppear { options = SettingsCatalog.cameraOptions() }
    }

    private var selected: SettingValue {
        let stored = store.value(item.key)
        if let stored, options.contains(where: { $0.value == stored }) { return stored }
        return options.first?.value ?? .string("")
    }
}

/// A typed number: taken when the field is left, refused with the reason.
private struct NumberSettingRow: View {
    let item: SettingItem
    let store: SettingsStore
    let spec: NumberSpec
    var typing: FocusState<String?>.Binding
    @State var text = ""
    @State var refusal: String?
    @Environment(\.isEnabled) var isEnabled
    @Environment(\.dynamicTypeSize) var typeSize

    private var storedText: String {
        switch store.value(item.key) {
        case .int(let v)?: return String(v)
        case .double(let v)?: return AppSettings.shownNumber(v)
        default: return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.s))
                : AnyLayout(HStackLayout(alignment: .center, spacing: Theme.Spacing.m))
            layout {
                SettingLabel(item: item)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
                field
            }
            if item.key == SettingKey.boardDict, let id = Int(storedText) {
                Text(verbatim: SettingsCatalog.dictName(id))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let refusal {
                Label {
                    Text(verbatim: refusal)
                } icon: {
                    Image(systemName: Tone.danger.symbol)
                }
                .font(.footnote)
                .foregroundStyle(Theme.danger)
            }
        }
        .onAppear { if refusal == nil { text = storedText } }
        .onDisappear { commit() }
        .onChange(of: typing.wrappedValue) { old, _ in
            if old == item.key { commit() }
        }
    }

    private var field: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
            if !spec.bound.isEmpty {
                Text(verbatim: spec.bound).foregroundStyle(.secondary)
            }
            TextField(text: $text) { Text(item.title) }
                .keyboardType(spec.integer ? .numberPad : .decimalPad)
                .focused(typing, equals: item.key)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .textFieldStyle(.roundedBorder)
                .frame(width: typeSize.isAccessibilitySize ? 180 : 96)
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
                .accessibilityValue(Text(verbatim: SettingsCatalog.withUnit(text, unitText, spec.bound)))
                .accessibilityHint(item.explanation.map { Text($0) } ?? Text(verbatim: ""))
            if !unitText.isEmpty {
                Text(verbatim: unitText).foregroundStyle(.secondary)
            }
        }
    }

    private var unitText: String {
        spec.unit.map { String(localized: $0) } ?? ""
    }

    private func commit() {
        if text == storedText {
            refusal = nil
            return
        }
        if var why = SettingsCatalog.store(text, for: item) {
            if let range = spec.range {
                why += " " + String(localized: "(\(AppSettings.shownNumber(range.lowerBound)) to \(AppSettings.shownNumber(range.upperBound)))")
            }
            refusal = why
            AccessibilityNotification.Announcement(why).post()
        } else {
            refusal = nil
            store.changed()
            text = storedText
        }
    }
}

/// Free text (the PC's address): taken on return or when the field is left.
private struct TextSettingRow: View {
    let item: SettingItem
    let store: SettingsStore
    let message: LocalizedStringResource
    var typing: FocusState<String?>.Binding
    @State var text = ""
    @State var refusal: String?

    private var storedText: String {
        if case .string(let s)? = store.value(item.key) { return s }
        return ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            SettingLabel(item: item)
                .accessibilityHidden(true)
            TextField(text: $text, prompt: Text(verbatim: "192.168.0.215:8090")) { Text(item.title) }
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused(typing, equals: item.key)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commit() }
            if let refusal {
                Label {
                    Text(verbatim: refusal)
                } icon: {
                    Image(systemName: Tone.danger.symbol)
                }
                .font(.footnote)
                .foregroundStyle(Theme.danger)
            }
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .onAppear { if refusal == nil { text = storedText } }
        .onDisappear { commit() }
        .onChange(of: typing.wrappedValue) { old, _ in
            if old == item.key { commit() }
        }
    }

    private func commit() {
        if text == storedText {
            refusal = nil
            return
        }
        refusal = SettingsCatalog.store(text, for: item)
        if let refusal {
            AccessibilityNotification.Announcement(refusal).post()
        } else {
            store.changed()
            text = storedText
        }
    }
}
