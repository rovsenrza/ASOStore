import SwiftUI

/// Places a picked picture in a square: aspect-filled in a viewport as wide as the screen minus
/// 32, pinch to zoom and drag to move (the square always stays covered). «Готово» renders the
/// 1024 × 1024 PNG. Untouched, it crops the centre, so it works without gestures (VoiceOver).
struct SquareCropView: View {
    let image: UIImage
    let onCancel: () -> Void
    let onDone: (CloneIconPicture) -> Void

    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag: CGSize = .zero
    @State private var failed = false
    /// «Готово» is drawing the 1024 px PNG (off the main actor).
    @State private var isRendering = false

    var body: some View {
        GeometryReader { proxy in
            let viewport = max(0, min(proxy.size.width, proxy.size.height) - 2 * AppSpacing.standard)
            VStack(spacing: AppSpacing.section) {
                Spacer(minLength: 0)
                cropArea(viewport: viewport)
                VStack(spacing: AppSpacing.compact) {
                    Text("Двигайте и увеличивайте картинку пальцами.")
                        .font(.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if failed {
                        Text("Не удалось обработать картинку. Выберите другую.")
                            .font(.rowSubtitle)
                            .foregroundStyle(AppPalette.negative)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, AppSpacing.standard)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isRendering {
                        ProgressView()
                    } else {
                        Button("Готово") { Task { await finish(viewport: viewport) } }
                            .fontWeight(.semibold)
                    }
                }
            }
        }
        .background(AppPalette.canvas)
        .navigationTitle("Значок")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
    }

    private func cropArea(viewport: CGFloat) -> some View {
        let currentZoom = min(max(zoom * pinch, 1), SquareCrop.maxZoom)
        let currentOffset = SquareCrop.clamp(
            CGSize(width: offset.width + drag.width, height: offset.height + drag.height),
            imageSize: image.size, viewport: viewport, zoom: currentZoom
        )
        let scale = SquareCrop.fillScale(imageSize: image.size, viewport: viewport) * currentZoom

        return Image(uiImage: image)
            .resizable()
            .frame(width: image.size.width * scale, height: image.size.height * scale)
            .offset(currentOffset)
            .frame(width: viewport, height: viewport)
            .clipShape(AppRadius.shape(AppRadius.icon(viewport)))
            .overlay { AppRadius.shape(AppRadius.icon(viewport)).strokeBorder(AppPalette.separator, lineWidth: 0.5) }
            .contentShape(Rectangle())
            .gesture(
                MagnificationGesture()
                    .updating($pinch) { value, state, _ in state = value }
                    .onEnded { value in
                        zoom = min(max(zoom * value, 1), SquareCrop.maxZoom)
                        offset = SquareCrop.clamp(offset, imageSize: image.size, viewport: viewport, zoom: zoom)
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        offset = SquareCrop.clamp(
                            CGSize(width: offset.width + value.translation.width, height: offset.height + value.translation.height),
                            imageSize: image.size, viewport: viewport, zoom: zoom
                        )
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Область значка")
            .accessibilityHint("Без жестов берётся центр картинки. Нажмите «Готово».")
    }

    private func finish(viewport: CGFloat) async {
        guard !isRendering else { return }
        isRendering = true
        defer { isRendering = false }
        let rect = SquareCrop.cropRect(imageSize: image.size, viewport: viewport, zoom: zoom, offset: offset)
        guard let data = await SquareCrop.render(image, crop: rect), let preview = UIImage(data: data) else {
            failed = true
            return
        }
        onDone(CloneIconPicture(data: data, preview: preview))
    }
}
