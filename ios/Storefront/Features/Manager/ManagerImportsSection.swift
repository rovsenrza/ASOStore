import SwiftUI

/// The customer's imports as rows: uploads running on this device, then the imports on the
/// server (redesign spec §4.4). The «Импорт IPA» title is the caller's.
struct ManagerImportsSection: View {
    @EnvironmentObject private var imports: ImportCenter

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(imports.uploads.enumerated()), id: \.element.id) { index, upload in
                if index > 0 { RowSeparator() }
                UploadRow(upload: upload)
            }
            ForEach(Array(imports.visibleImports.enumerated()), id: \.element.id) { index, item in
                if index > 0 || !imports.uploads.isEmpty { RowSeparator() }
                ImportRow(item: item)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, AppSpacing.standard)
        .animation(Motion.state, value: imports.visibleImports)
    }
}

/// A 60 pt `fill` tile with an `accent` glyph: an import has no icon of its own.
private struct ImportIcon: View {
    var symbol = "shippingbox.fill"
    var tint: Color = AppPalette.accent

    var body: some View {
        Image(systemName: symbol)
            .font(.title2)
            .foregroundStyle(tint)
            .frame(width: IconSize.row, height: IconSize.row)
            .background(AppPalette.fill, in: AppRadius.shape(AppRadius.icon(IconSize.row)))
            .accessibilityHidden(true)
    }
}

/// A file being sent from this device.
private struct UploadRow: View {
    let upload: ImportCenter.Upload
    @EnvironmentObject private var imports: ImportCenter
    @ScaledMetric(relativeTo: .subheadline) private var slotWidth = 92.0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        AppRowLayout(title: upload.name, status: status) {
            ImportIcon(
                symbol: isFailed ? "exclamationmark.triangle.fill" : "arrow.up.doc.fill",
                tint: isFailed ? AppPalette.warning : AppPalette.accent
            )
        } trailing: {
            trailing
        }
        .contextMenu {
            Button("Отменить импорт", systemImage: "xmark", role: .destructive) { cancel() }
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if isFailed {
            // The capsule is the button's own style, so the whole capsule is the hit area.
            Button("Повторить") { imports.retry(upload.id) }
                .buttonStyle(.capsule(.tinted))
                .accessibilityLabel("Повторить \(upload.name)")
        } else {
            ProgressRing(progress: upload.progress, lineWidth: 3)
                .frame(width: 24, height: 24)
                .frame(minWidth: slotWidth, minHeight: 44, alignment: dynamicTypeSize.stacksRows ? .leading : .center)
                .animation(.linear(duration: 0.3), value: upload.progress)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Загрузка \(upload.name)")
                .accessibilityValue("\(percent) %")
                .accessibilityAction(named: "Отменить импорт") { cancel() }
        }
    }

    private func cancel() {
        Task { await imports.cancel(upload.id) }
    }

    private var isFailed: Bool {
        if case .failed = upload.phase { true } else { false }
    }

    private var percent: Int {
        Int((upload.progress * 100).rounded())
    }

    private var status: RowStatus {
        switch upload.phase {
        case .checking: RowStatus(text: "Подготовка файла…", tone: .neutral)
        case .uploading: RowStatus(text: "Загрузка на сервер · \(percent) %", tone: .neutral)
        case .finishing: RowStatus(text: "Завершение загрузки…", tone: .neutral)
        case .paused: RowStatus(text: "Пауза — продолжится в приложении", tone: .neutral)
        case .failed(let reason): RowStatus(text: reason, tone: .negative)
        }
    }
}

/// One import on the server: downloading, being checked, ready to install, or failed.
private struct ImportRow: View {
    let item: ImportDTO
    @EnvironmentObject private var imports: ImportCenter
    @EnvironmentObject private var installations: InstallationCoordinator
    @State private var confirmsDelete = false
    @State private var isWorking = false

    private var installState: InstallState? {
        installations.installations[.app(item.id)]?.installState
    }

    private var isPreparing: Bool {
        if case .preparing = installState { true } else { false }
    }

    var body: some View {
        AppRowLayout(title: item.name, status: status, meta: details) {
            ImportIcon(
                symbol: item.isFailed ? "exclamationmark.triangle.fill" : "shippingbox.fill",
                tint: item.isFailed ? AppPalette.warning : AppPalette.accent
            )
        } trailing: {
            trailing
        }
        .contextMenu {
            Button("Удалить импорт", systemImage: "trash", role: .destructive) { confirmsDelete = true }
        }
        .confirmationDialog("Удалить «\(item.name)»?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                Task { await imports.delete(item) }
            }
        } message: {
            Text("Файл будет удалён с сервера. Уже установленное приложение останется на iPhone, но переустановить его отсюда будет нельзя.")
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if isPreparing || item.installable {
            InstallButton(state: installState ?? .get, isBusy: isWorking, subject: item.name) {
                Task { await install() }
            }
            .accessibilityAction(named: "Удалить импорт") { confirmsDelete = true }
        } else if item.isProcessing {
            ProgressView()
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("Проверяется")
        } else if item.isFailed || item.isUnfinishedUpload {
            Button {
                confirmsDelete = true
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(AppPalette.negative)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            .accessibilityLabel("Удалить импорт \(item.name)")
        }
    }

    private func install() async {
        // Ready on the server already: open the install link, like the catalog CTA.
        if installState == .readyToInstall {
            let app = StoreApp(
                id: item.id, name: item.name, subtitle: "", category: "", developer: "",
                systemImage: "shippingbox.fill", artwork: .derived(from: item.id),
                installState: .readyToInstall, iconURL: nil
            )
            await installations.act(on: app)
            return
        }
        isWorking = true
        await imports.install(item)
        isWorking = false
    }

    private var details: String? {
        let text = [item.version.map { "v\($0)" }, item.sizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }]
            .compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    private var status: RowStatus {
        if item.isFailed {
            return RowStatus(text: ImportCenter.failureText(for: item), tone: .negative)
        }
        switch installState {
        case .preparing: return RowStatus(text: "Подписываем для вашего iPhone", tone: .neutral)
        case .readyToInstall: return RowStatus(text: "Готово к установке", tone: .positive)
        case .delivered: return RowStatus(text: "Загружено — проверьте экран «Домой»", tone: .neutral)
        default: break
        }
        switch item.status {
        case "DOWNLOADING": return RowStatus(text: "Сервер скачивает файл…", tone: .neutral)
        case "UPLOADING" where item.isUploadingInBackground:
            return RowStatus(text: "Загружается в фоне — \(Int(((item.uploadProgress ?? 0) * 100).rounded())) %", tone: .neutral)
        case "UPLOADING":
            return RowStatus(text: "Загрузка прервана. Выберите этот файл снова — она продолжится с того же места.", tone: .neutral)
        case "PUBLISHED", "PROVENANCE_REVIEW", "READY":
            return RowStatus(text: "Проверено", tone: item.installable ? .positive : .neutral)
        default: return RowStatus(text: "Проверяем файл…", tone: .neutral)
        }
    }
}
