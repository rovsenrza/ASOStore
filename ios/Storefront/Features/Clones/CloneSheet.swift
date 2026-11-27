import PhotosUI
import SwiftUI

/// «Новый клон» and «Клон»: a name, an icon, and one button. Presented large, in its own navigation
/// stack, so the crop view can push onto it.
struct CloneSheet: View {
    let mode: CloneSheetMode
    let app: StoreApp
    @ObservedObject var store: CloneStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var name: String
    @State private var picture: CloneIconPicture?
    /// Edit mode: the clone's own icon was sent back to the original.
    @State private var resetsIcon = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var showsPicker = false
    @State private var cropSource: UIImage?
    @State private var showsCrop = false
    /// A picked picture is being read (off the main actor): a spinner sits on the icon.
    @State private var isReadingPicture = false
    @State private var errorText: String?
    @State private var isSaving = false
    @State private var confirmsRemoval = false
    @FocusState private var nameFocused: Bool

    /// The icon preview, as in the spec (§4.6).
    private static let iconSize = 96.0

    init(mode: CloneSheetMode, app: StoreApp, store: CloneStore) {
        self.mode = mode
        self.app = app
        self.store = store
        switch mode {
        case .create: _name = State(initialValue: store.suggestedName)
        case .edit(let clone): _name = State(initialValue: clone.name)
        }
    }

    private var editedClone: AppClone? {
        if case .edit(let clone) = mode { clone } else { nil }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the icon is the clone's own picture, and so can be sent back to the original.
    private var hasCustomIcon: Bool {
        picture != nil || (editedClone?.iconURL != nil && !resetsIcon)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: AppSpacing.section) {
                    iconBlock
                    nameBlock
                    notes
                    if editedClone != nil { removeButton }
                }
                .padding(.horizontal, AppSpacing.standard)
                .padding(.top, AppSpacing.standard)
                .padding(.bottom, AppSpacing.generous)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(AppPalette.canvas)
            .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
            .navigationTitle(editedClone == nil ? "Новый клон" : "Клон")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .disabled(isSaving)
                }
            }
            .navigationDestination(isPresented: $showsCrop) {
                if let cropSource {
                    SquareCropView(image: cropSource, onCancel: { showsCrop = false }) { picked in
                        picture = picked
                        resetsIcon = false
                        showsCrop = false
                    }
                }
            }
            .photosPicker(isPresented: $showsPicker, selection: $pickerItem, matching: .images)
            .onChangeCompat(of: pickerItem) { item in
                guard let item else { return }
                Task { await load(item) }
            }
            .onChangeCompat(of: name) { value in
                if value.count > CloneStore.maxNameLength {
                    name = CloneStore.clamped(value)
                }
            }
            .confirmationDialog(
                "Убрать «\(editedClone?.name ?? "")» из списка?",
                isPresented: $confirmsRemoval,
                titleVisibility: .visible
            ) {
                Button("Убрать из списка", role: .destructive) { Task { await remove() } }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Значок останется на экране «Домой». Удалите его там, как обычное приложение.")
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(isSaving)
        #if DEBUG
        .task { await runDemoHooks() }
        #endif
    }

    #if DEBUG
    /// `-demoClonePicture`, `-demoCloneCrop`, `-demoCloneFocus`, `-demoCloneRemove` (see `CloneDemoHooks`).
    private func runDemoHooks() async {
        let sample = CloneDemoHooks.samplePicture()
        if CloneDemoHooks.has("-demoClonePicture"), let data = sample.pngData() {
            picture = CloneIconPicture(data: data, preview: sample)
        }
        if CloneDemoHooks.has("-demoCloneCrop") {
            cropSource = sample
            showsCrop = true
        }
        if CloneDemoHooks.has("-demoCloneFocus") {
            nameFocused = true
        }
        if CloneDemoHooks.has("-demoCloneRemove"), editedClone != nil {
            try? await Task.sleep(for: .milliseconds(600))
            confirmsRemoval = true
        }
    }
    #endif

    // MARK: Icon

    private var iconBlock: some View {
        VStack(spacing: AppSpacing.compact) {
            Button {
                showsPicker = true
            } label: {
                icon
                    .opacity(isReadingPicture ? 0.4 : 1)
                    .overlay { if isReadingPicture { ProgressView() } }
            }
            .disabled(isReadingPicture)
            .buttonStyle(PressableStyle(scale: 0.96))
            .accessibilityLabel("Значок клона. Сменить")
            .accessibilityIdentifier("clone-icon")

            Button {
                showsPicker = true
            } label: {
                Text("Сменить значок")
                    .font(.buttonCompact)
                    .foregroundStyle(AppPalette.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(isReadingPicture)
            .buttonStyle(RowPressStyle())
            .accessibilityHidden(true)

            if hasCustomIcon {
                Button {
                    picture = nil
                    if editedClone?.iconURL != nil { resetsIcon = true }
                } label: {
                    Text("Вернуть оригинальную")
                        .font(.buttonCompact)
                        .foregroundStyle(AppPalette.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle())
                .accessibilityIdentifier("clone-icon-reset")
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var icon: some View {
        if let picture {
            PickedIconView(image: picture.preview, size: Self.iconSize)
        } else if let clone = editedClone, !resetsIcon {
            CloneIconView(clone: clone, app: app, size: Self.iconSize)
        } else {
            AppIconView(app: app, size: Self.iconSize)
        }
    }

    // MARK: Name

    private var nameBlock: some View {
        VStack(alignment: .leading, spacing: AppSpacing.compact) {
            nameField
            if name.count >= CloneStore.maxNameLength {
                Text("\(name.count)/\(CloneStore.maxNameLength)")
                    .font(.meta)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var nameField: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppSpacing.tight))
            : AnyLayout(HStackLayout(spacing: AppSpacing.cozy))
        return HStack(spacing: 0) {
            layout {
                Text("Название")
                    .foregroundStyle(.secondary)
                    .fixedSize()
                TextField("Название", text: $name)
                    .focused($nameFocused)
                    .submitLabel(.done)
                    .onSubmit { nameFocused = false }
                    .autocorrectionDisabled()
                    .accessibilityLabel("Название клона")
                    .accessibilityIdentifier("clone-name")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !name.isEmpty {
                Button {
                    name = ""
                    nameFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Очистить")
            }
        }
        .font(.body)
        .padding(.leading, AppSpacing.cozy)
        .frame(minHeight: 44)
        .background(AppPalette.surface, in: AppRadius.shape(AppRadius.control))
    }

    // MARK: Notes

    private var notes: some View {
        VStack(alignment: .leading, spacing: AppSpacing.compact) {
            Text(editedClone == nil
                ? "Отдельное приложение со своим аккаунтом. Уведомления в клонах не приходят."
                : "Новое название и значок появятся после переустановки клона.")
                .font(.meta)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let errorText {
                Text(errorText)
                    .font(.meta)
                    .foregroundStyle(AppPalette.negative)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("clone-error")
            }
        }
    }

    private var removeButton: some View {
        Button {
            confirmsRemoval = true
        } label: {
            Text("Убрать из списка")
                .font(.buttonCompact)
                .foregroundStyle(AppPalette.negative)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
        .disabled(isSaving)
        .accessibilityIdentifier("clone-remove")
    }

    // MARK: Button

    /// Pinned under the content: the keyboard lifts it, so it is always in reach.
    private var actionBar: some View {
        Button {
            Task { await submit() }
        } label: {
            ZStack {
                Text(editedClone == nil ? "Установить" : "Сохранить")
                    .opacity(isSaving ? 0 : 1)
                if isSaving {
                    ProgressView().tint(AppPalette.onAccent)
                }
            }
        }
        .buttonStyle(.capsule(.filled, size: .large))
        .disabled(trimmedName.isEmpty || isSaving)
        .accessibilityIdentifier("clone-submit")
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, AppSpacing.cozy)
        .background(AppPalette.canvas)
    }

    // MARK: Actions

    private func load(_ item: PhotosPickerItem) async {
        defer {
            pickerItem = nil
            isReadingPicture = false
        }
        errorText = nil
        isReadingPicture = true
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw CloneIconError.unreadable }
            cropSource = try await SquareCrop.decode(data)
            showsCrop = true
        } catch let error as CloneIconError {
            errorText = error.message
        } catch {
            errorText = CloneIconError.unreadable.message
        }
    }

    /// What to say when the server gave no wording of its own: creating and saving fail differently.
    private var failureFallback: String {
        editedClone == nil ? CloneError.fallback : CloneError.saveFallback
    }

    private func submit() async {
        nameFocused = false
        errorText = nil
        isSaving = true
        defer { isSaving = false }
        do {
            switch mode {
            case .create:
                try await store.create(name: name, icon: picture?.data)
            case .edit(let clone):
                let change: CloneIconChange = picture.map { .replace($0.data) } ?? (resetsIcon ? .reset : .keep)
                try await store.update(clone, name: name, icon: change)
            }
            dismiss()
        } catch is CancellationError {
            return
        } catch let error as APIError {
            errorText = CloneError.message(for: error, fallback: failureFallback)
        } catch {
            errorText = failureFallback
        }
    }

    private func remove() async {
        guard let clone = editedClone else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.delete(clone)
            dismiss()
        } catch let error as APIError {
            errorText = CloneError.message(for: error, fallback: CloneError.removeFallback)
        } catch {
            errorText = CloneError.removeFallback
        }
    }
}
