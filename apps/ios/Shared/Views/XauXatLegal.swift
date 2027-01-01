// XauXat release documentation. Available before opening the chat store.
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private struct XauXatLegalCopy: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        bytes = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

enum XauXatLegalDocument: String, Identifiable {
    case privacy, terms, network, licence, notices

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .privacy: return "Privacy policy"
        case .terms: return "Terms of use and Plus"
        case .network: return "Network terms"
        case .licence: return "GNU AGPLv3 licence"
        case .notices: return "Third-party notices"
        }
    }

    // Only an archive's validated, full commit ID may become a URL component.
    // Local simulator builds point to the public branch instead.
    static var sourceRevision: String {
        guard let sha = Bundle.main.object(forInfoDictionaryKey: "XauXatSourceRevision") as? String,
              sha.utf8.count == 40, sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return "xauxat/main" }
        return sha
    }

    static var sourceURL: URL {
        URL(string: "https://github.com/eXsoria/XauXat/tree/\(sourceRevision)")!
    }

    private var path: String {
        let language = Bundle.main.preferredLocalizations.first?.hasPrefix("pt") == true ? "pt" : "en"
        switch self {
        case .privacy: return "docs/xauxat/legal/Privacy-\(language).txt"
        case .terms: return "docs/xauxat/legal/Terms-\(language).txt"
        case .network: return "PRIVACY.md"
        case .licence: return "LICENSE"
        case .notices: return "docs/xauxat/legal/ThirdParty.txt"
        }
    }

    var webURL: URL {
        URL(string: "https://github.com/eXsoria/XauXat/blob/\(Self.sourceRevision)/\(path)")!
    }

    var localURL: URL? {
        Bundle.main.url(forResource: (path as NSString).lastPathComponent, withExtension: nil)
    }

    static let providerNotice: String? = {
        guard let first = XauXatLegalDocument.terms.paragraphs().first,
              first.hasPrefix("AVISO IMPORTANTE · ARTIGO 110.º") ||
              first.hasPrefix("IMPORTANT NOTICE · ARTICLE 110") else { return nil }
        return first
    }()

    func paragraphs() -> [String] {
        guard let url = localURL,
              var text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        // Discard site metadata, not the operator policy. Never render remote media.
        if self == .network, text.hasPrefix("---\n"), let end = text.range(of: "\n---\n") {
            text = String(text[end.upperBound...])
        }
        return text.components(separatedBy: "\n\n").filter { !$0.isEmpty }
    }
}

struct XauXatDocumentReader: View {
    let document: XauXatLegalDocument
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var copy: XauXatLegalCopy?
    @State private var exporting = false
    @State private var exportFailed = false
    @State private var paragraphs: [String]?

    var body: some View {
        NavigationView {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let url = document.localURL {
                        Button {
                            do {
                                copy = XauXatLegalCopy(try Data(contentsOf: url))
                                exporting = true
                            } catch { exportFailed = true }
                        } label: {
                            Label("Save a copy", systemImage: "square.and.arrow.down")
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("legal-save-copy")
                    }
                    Link(destination: document.webURL) {
                        Label("Open on GitHub", systemImage: "arrow.up.right.square")
                            .frame(minHeight: 44)
                    }
                    if let paragraphs {
                        if paragraphs.isEmpty {
                            Text("The offline copy is unavailable. You can open this document on GitHub.")
                        } else {
                            let results = paragraphs.indices.filter { query.isEmpty || paragraphs[$0].localizedCaseInsensitiveContains(query) }
                            if results.isEmpty {
                                Text("No matching paragraphs")
                            }
                            ForEach(results, id: \.self) { i in
                                Text(verbatim: paragraphs[i])
                                    .font(.body)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } else {
                        ProgressView()
                    }
                }
                .padding()
            }
            .navigationTitle(document.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { paragraphs = document.paragraphs() }
            .fileExporter(isPresented: $exporting, document: copy, contentType: .plainText,
                          defaultFilename: "XauXat-" + document.rawValue + "-" + String(XauXatLegalDocument.sourceRevision.prefix(6))) { result in
                if case .failure = result { exportFailed = true }
                copy = nil
            }
            .alert("Could not save this document.", isPresented: $exportFailed) {
                Button("OK") { exportFailed = false }
            }
        }
        .navigationViewStyle(.stack)
    }
}

/// Used before onboarding and in StoreKit sheets, including ones without a navigation stack.
struct XauXatLegalLinks: View {
    @State private var document: XauXatLegalDocument?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let notice = XauXatLegalDocument.providerNotice {
                Text(verbatim: notice)
                    .font(.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("legal-provider-notice")
            }
            ForEach([XauXatLegalDocument.privacy, .terms]) { item in
                Button { document = item } label: {
                    Text(item.title)
                        .underline()
                        .multilineTextAlignment(.leading)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("legal-\(item.rawValue)")
            }
        }
        .buttonStyle(.plain)
        .sheet(item: $document) { XauXatDocumentReader(document: $0) }
    }
}

struct XauXatAboutDocuments: View {
    let palette: XauXatPalette
    @State private var document: XauXatLegalDocument?

    private func row(_ item: XauXatLegalDocument, _ symbol: String, last: Bool = false) -> some View {
        Button { document = item } label: {
            XauXatSettingsRow(palette: palette, symbol: symbol, title: item.title, showSeparator: !last)
        }
        .accessibilityIdentifier("about-\(item.rawValue)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("XauXat is an independent app for the SimpleX network. It is not affiliated with SimpleX Chat Ltd.")
                Text("The SimpleX network configuration lists SimpleX Chat Ltd and InFlux Technologies Limited (Flux). Calls require a relay outside Tor.")
            }
            .font(.subheadline)
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 5)
            .padding(.top, 22)

            XauXatSectionTitle("PRIVACY AND TERMS", palette: palette)
                .padding(.top, 26)
            XauXatSettingsCard(palette: palette) {
                row(.privacy, "hand.raised")
                row(.terms, "doc.text")
                row(.network, "network", last: true)
            }

            XauXatSectionTitle("Source code and licences", palette: palette)
                .padding(.top, 26)
            XauXatSettingsCard(palette: palette) {
                Link(destination: XauXatLegalDocument.sourceURL) {
                    XauXatSettingsRow(
                        palette: palette,
                        symbol: "arrow.up.right.square",
                        title: "Source code on GitHub",
                        value: String(XauXatLegalDocument.sourceRevision.prefix(9)),
                        showsChevron: false
                    )
                }
                row(.licence, "doc.plaintext")
                row(.notices, "books.vertical", last: true)
            }

            Text("XauXat is distributed under GNU AGPLv3. The source includes the original copyright notices, changes and warranty disclaimer.")
                .font(.footnote)
                .foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 5)
                .padding(.top, 12)

            XauXatSettingsCard(palette: palette) {
                NavigationLink { XauXatSupportHomeView() } label: {
                    XauXatSettingsRow(palette: palette, symbol: "bubble.left.and.bubble.right", title: "Contact XauXat support", showSeparator: false)
                }
            }
            .padding(.top, 26)
        }
        .buttonStyle(.plain)
        .sheet(item: $document) { XauXatDocumentReader(document: $0) }
    }
}
