#if DEBUG
import UIKit

/// DEBUG launch arguments that put the clones UI in a state a screenshot needs, without a tap
/// (there is no UI-test run for screenshots). Never compiled into Release.
///
///     -demoCloneSheet create|edit   opens the sheet (edit: for the first clone)
///     -demoClonePicture             the sheet starts with a picked picture
///     -demoCloneCrop                the sheet pushes the crop view
///     -demoCloneFocus               the name field is focused (keyboard up)
///     -demoCloneRemove              edit mode shows the removal dialog
///     -demoCloneCreate              creates a clone as soon as the section loads (ring, then ready)
enum CloneDemoHooks {
    private static let arguments = ProcessInfo.processInfo.arguments

    static func value(_ name: String) -> String? {
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    static func has(_ name: String) -> Bool { arguments.contains(name) }

    /// A picture that is visibly not the app's icon: diagonal bands.
    static func samplePicture(side: CGFloat = 1024) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side * 1.5, height: side), format: format).image { context in
            let colors: [UIColor] = [.systemPink, .systemOrange, .systemYellow, .systemTeal, .systemIndigo]
            let band = side * 1.5 / CGFloat(colors.count)
            for (index, color) in colors.enumerated() {
                color.setFill()
                context.fill(CGRect(x: CGFloat(index) * band, y: 0, width: band, height: side))
            }
        }
    }
}
#endif
