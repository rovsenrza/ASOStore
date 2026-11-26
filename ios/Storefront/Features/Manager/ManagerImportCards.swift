import SwiftUI
import UniformTypeIdentifiers

/// The two ways in, as two rows in one card: an IPA from Files (or sent here from another app),
/// or a link the server downloads (redesign spec §4.4). The legal sentence is said once, under the card.
struct ManagerImportCards: View {
    @EnvironmentObject private var imports: ImportCenter
    @State private var showsFilePicker = false
    @State private var showsLinkSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
            VStack(spacing: 0) {
                ImportEntryRow(
                    symbol: "folder",
                    title: "Файл с iPhone",
                    description: "Из Файлов или через «Поделиться»",
                    hint: "Откроет Файлы для выбора IPA."
                ) {
                    showsFilePicker = true
                }
                RowSeparator(iconSize: 28)
                    .padding(.leading, AppSpacing.standard)
                ImportEntryRow(
                    symbol: "link",
                    title: "По ссылке",
                    description: "Прямая ссылка, Dropbox или Google Диск",
                    hint: "Откроет поле для ссылки."
                ) {
                    showsLinkSheet = true
                }
            }
            .background(AppPalette.surface, in: AppRadius.shape(AppRadius.card))
            .padding(.horizontal, AppSpacing.standard)

            Text("Импортируя файл, вы подтверждаете, что вправе его устанавливать. Импорт видите только вы.")
                .font(.meta)
                .foregroundStyle(.secondary)
                .padding(.horizontal, AppSpacing.standard)
        }
        .fileImporter(isPresented: $showsFilePicker, allowedContentTypes: [.ipa], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                imports.importFile(at: url)
            }
        }
        .sheet(isPresented: $showsLinkSheet) {
            ImportLinkSheet()
        }
    }
}

/// A glyph, a title, one line of description and a chevron.
private struct ImportEntryRow: View {
    let symbol: String
    let title: String
    let description: String
    let hint: String
    let action: () -> Void
    @ScaledMetric(relativeTo: .title2) private var glyphWidth = 28.0

    var body: some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.cozy) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(AppPalette.accent)
                    .frame(width: glyphWidth)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: AppSpacing.tight) {
                    Text(title)
                        .font(.rowTitle)
                        .foregroundStyle(.primary)
                    Text(description)
                        .font(.rowSubtitle)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.vertical, AppSpacing.cozy)
            .frame(minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
        .accessibilityHint(hint)
    }
}

extension UTType {
    /// Declared in Info.plist (UTImportedTypeDeclarations), so Files and the share sheet offer .ipa files to us.
    static let ipa = UTType(importedAs: "com.apple.itunes.ipa", conformingTo: .zip)
}

/// Paste a link; the server downloads and inspects the file, and the import appears in the list.
struct ImportLinkSheet: View {
    @EnvironmentObject private var imports: ImportCenter
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var isSending = false
    @FocusState private var focused: Bool

    private var isValid: Bool {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.hasPrefix("https://") && text.count > 10
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $link, axis: .vertical)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .lineLimit(1...4)
                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first { link = first }
                    }
                    .labelStyle(.titleAndIcon)
                } header: {
                    Text("Ссылка на IPA")
                } footer: {
                    Text("Подойдёт прямая ссылка на файл .ipa или общедоступная ссылка Dropbox и Google Диска. Файл до 3 ГБ скачивается на сервере — приложение можно закрыть.")
                }
            }
            .navigationTitle("Импорт по ссылке")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending {
                        ProgressView()
                    } else {
                        Button("Импортировать") {
                            Task { await send() }
                        }
                        .disabled(!isValid)
                    }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func send() async {
        isSending = true
        let accepted = await imports.importLink(link)
        isSending = false
        if accepted {
            dismiss()
        }
    }
}

#Preview {
    ScrollView {
        ManagerImportCards()
            .padding(.vertical)
    }
    .background(AppPalette.canvas)
    .previewEnvironment()
}
