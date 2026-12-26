import SwiftUI

/// A library the app is built from, with the licence it is used under.
private struct LicensedLibrary: Identifiable {
    let name: String
    let licence: String
    let text: String

    var id: String { name }

    private static func apache(_ name: String) -> LicensedLibrary {
        LicensedLibrary(name: name, licence: "Apache License 2.0", text: LicenceTexts.apache)
    }

    private static func mit(_ name: String, _ holder: String) -> LicensedLibrary {
        LicensedLibrary(name: name, licence: "MIT License", text: LicenceTexts.mit(holder))
    }

    /// The app, OpenCV and the engine's Rust crates (`cargo tree -p easyscanner-ios`,
    /// build-time ones aside). Crates offered under MIT or Apache are used under Apache.
    static let all: [LicensedLibrary] = [
        LicensedLibrary(name: "Easy Scanner", licence: "Apache License 2.0",
                        text: "Copyright (c) 2026 EasyScanner contributors\n\n" + LicenceTexts.apache),
        apache("OpenCV 4.14.0"),
        mit("opencv (Rust bindings)", "Copyright 2016-2018 — The OpenCV-Rust binding developpers"),
        apache("Rust standard library"),
        apache("rayon, rayon-core"),
        apache("crossbeam-deque, crossbeam-epoch, crossbeam-utils"),
        apache("either"),
        apache("serde, serde_core, serde_json"),
        apache("itoa"),
        apache("log"),
        apache("libc"),
        apache("num-traits"),
        mit("memchr", "Copyright (c) 2015 Andrew Gallant"),
        mit("zmij", "Author: David Tolnay"),
    ]
}

/// The open-source libraries in the app.
struct LicencesView: View {
    var body: some View {
        List {
            Section {
                ForEach(LicensedLibrary.all) { library in
                    NavigationLink {
                        LicenceTextView(library: library)
                    } label: {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            Text(verbatim: library.name)
                            Text(verbatim: library.licence)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text("OpenCV's own third-party parts carry their licences in OpenCV's source distribution.")
            }
        }
        .navigationTitle("Licences")
    }
}

private struct LicenceTextView: View {
    let library: LicensedLibrary

    /// The hard line breaks of the licence files would wrap badly on a phone.
    private var paragraphs: [String] {
        library.text.components(separatedBy: "\n\n").map { paragraph in
            paragraph.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.m) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(verbatim: paragraph)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(Theme.Spacing.l)
        }
        .navigationTitle(Text(verbatim: library.name))
        .navigationBarTitleDisplayMode(.inline)
    }
}
