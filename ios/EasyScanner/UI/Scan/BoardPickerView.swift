import SwiftUI
import UIKit

/// Which board lies on the table: a printed preset or one's own numbers.
struct BoardPickerView: View {
    let model: ScanModel
    @Environment(\.dismiss) private var dismiss

    private static let boards = URL(string: "https://github.com/maggo1404/easyscanner/tree/main/charuco/boards")

    init(model: ScanModel) {
        self.model = model
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("The Board You Printed") {
                    ForEach(model.boardPresets) { preset in
                        row(preset)
                    }
                }
                Section {
                    NavigationLink("Another Board") {
                        CustomBoardView(model: model)
                    }
                }
                Section("Printing a Board") {
                    Text("Print a board at 100 % (\u{201C}Actual size\u{201D}), never \u{201C}Fit to page\u{201D}, check the 100 mm scale bar with a ruler and glue the sheet flat onto something stiff.")
                    if let url = Self.boards {
                        Link("Boards to Print, A4 to A0 (PDF)", destination: url)
                    }
                }
            }
            .navigationTitle("Board")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func row(_ preset: AppSettings.BoardPreset) -> some View {
        let chosen = preset.board == model.currentBoard
        return Button {
            model.pickBoard(preset)
        } label: {
            HStack {
                Text(preset.label)
                    .foregroundStyle(.primary)
                Spacer()
                if chosen {
                    Image(systemName: "checkmark")
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A board of the user's own numbers.
private struct CustomBoardView: View {
    let model: ScanModel

    @State private var squaresX = ""
    @State private var squaresY = ""
    @State private var squareMm = ""
    @State private var markerMm = ""
    @State private var dict = 5
    @State private var problem: String?
    @State private var filled = false
    /// The number pads have no return key: the keyboard gets a Done button.
    @FocusState private var typing: Bool

    var body: some View {
        Form {
            Section {
                field("Squares across (X)", $squaresX, .numberPad)
                field("Squares up (Y)", $squaresY, .numberPad)
                field("Square (mm)", $squareMm, .decimalPad)
                field("Marker (mm)", $markerMm, .decimalPad)
                Picker("Marker dictionary", selection: $dict) {
                    ForEach(SettingsCatalog.arucoDictionaries.indices, id: \.self) { i in
                        Text(SettingsCatalog.dictName(i)).tag(i)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: Theme.Spacing.s) {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.danger)
                    }
                    Text("The numbers are printed on the sheet. If it printed slightly off, enter what you measure.")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Another Board")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { typing = false }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
            }
        }
        .onAppear(perform: fill)
    }

    private func field(_ title: LocalizedStringKey, _ text: Binding<String>, _ keyboard: UIKeyboardType) -> some View {
        LabeledContent(title) {
            // the row has the name already: no placeholder that repeats it
            TextField(title, text: text, prompt: Text(verbatim: ""))
                .focused($typing)
                .keyboardType(keyboard)
                .multilineTextAlignment(.trailing)
        }
    }

    private func fill() {
        if filled { return }
        filled = true
        let board = model.currentBoard
        squaresX = String(board.squaresX)
        squaresY = String(board.squaresY)
        squareMm = AppSettings.shownNumber(board.squareMm)
        markerMm = AppSettings.shownNumber(board.markerMm)
        dict = board.dict
    }

    private func number(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }

    private func save() {
        let x = Int(squaresX.trimmingCharacters(in: .whitespaces))
        let y = Int(squaresY.trimmingCharacters(in: .whitespaces))
        guard let x, let y, let square = number(squareMm), let marker = number(markerMm) else {
            problem = String(localized: "Enter a number in every field.")
            return
        }
        let board = AppSettings.Board(squaresX: x, squaresY: y, squareMm: square, markerMm: marker, dict: dict)
        problem = model.saveCustomBoard(board)
        if let problem { AccessibilityNotification.Announcement(problem).post() }
    }
}
