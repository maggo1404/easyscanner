import SwiftUI

/// Asked before every scan: photos, object size, laser colour.
struct SetupFormView: View {
    @Bindable var model: ScanModel
    /// The navigation bar has the title already.
    let titleInBar: Bool

    var body: some View {
        Form {
            if !titleInBar {
                Section {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        Text(model.panel.kicker)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(model.panel.title)
                            .font(.title2.bold())
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                .listRowBackground(Color.clear)
            }

            Section {
                Toggle("Photos", isOn: $model.setup.photos)
                if model.setup.photos {
                    Picker("Take one", selection: $model.setup.trigger) {
                        Text("By Time").tag(SetupForm.Trigger.interval)
                        Text("On Move").tag(SetupForm.Trigger.motion)
                        Text("Either").tag(SetupForm.Trigger.both)
                    }
                    Picker("How often", selection: $model.setup.rate) {
                        Text("Fewer").tag(SetupForm.Rate.fewer)
                        Text("Normal").tag(SetupForm.Rate.normal)
                        Text("More").tag(SetupForm.Rate.more)
                    }
                }
            } footer: {
                Text("Photos are for a textured mesh.")
            }

            Section {
                Picker("Object", selection: $model.setup.size) {
                    Text("Up to 80 mm High").tag(SetupForm.ObjectSize.small)
                    Text("Up to 160 mm High").tag(SetupForm.ObjectSize.medium)
                    Text("Board Size").tag(SetupForm.ObjectSize.boardSize)
                    if model.setup.size == .custom {
                        Text("Up to \(Int(model.setup.customHeightMm.rounded())) mm High").tag(SetupForm.ObjectSize.custom)
                    }
                }
                Picker("Laser", selection: $model.setup.laser) {
                    Text("Red").tag(SetupForm.Laser.red)
                    Text("Green").tag(SetupForm.Laser.green)
                    Text("Auto").tag(SetupForm.Laser.auto)
                }
            }

            Section {
                Toggle("Keep raw data", isOn: $model.setup.keepRaw)
            } footer: {
                Text("Saves what the camera and sensors gave, to replay the scan on a computer. It takes much more space.")
            }
        }
    }
}
