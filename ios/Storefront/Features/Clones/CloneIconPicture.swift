import UIKit

/// A clone icon the customer chose: the PNG that is sent, and the picture to preview it with.
struct CloneIconPicture: Equatable {
    let data: Data
    let preview: UIImage
}
