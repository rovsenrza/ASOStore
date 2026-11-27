import Foundation
import Testing
import UIKit
@testable import Storefront

/// The crop geometry and the PNG it renders (what the server's icon check sees).
@Suite("Square crop")
struct SquareCropTests {
    private func photo(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    @Test func anUntouchedCropTakesTheCentre() {
        let rect = SquareCrop.cropRect(imageSize: CGSize(width: 3000, height: 2000), viewport: 300, zoom: 1, offset: .zero)
        #expect(rect == CGRect(x: 500, y: 0, width: 2000, height: 2000))
    }

    @Test func theSquareStaysCovered() {
        let size = CGSize(width: 3000, height: 2000)
        // At zoom 1 the picture (450 x 300 pt) only moves along its long side: 75 pt of slack on each side.
        #expect(SquareCrop.clamp(CGSize(width: 900, height: 900), imageSize: size, viewport: 300, zoom: 1) == CGSize(width: 75, height: 0))
        // Zoomed 2x it is 900 x 600 pt: 300 pt of slack sideways, 150 pt up and down.
        #expect(SquareCrop.clamp(CGSize(width: -900, height: 900), imageSize: size, viewport: 300, zoom: 2) == CGSize(width: -300, height: 150))
    }

    @Test func zoomingInShrinksTheCrop() {
        let rect = SquareCrop.cropRect(imageSize: CGSize(width: 2000, height: 2000), viewport: 300, zoom: 4, offset: .zero)
        #expect(rect == CGRect(x: 750, y: 750, width: 500, height: 500))
    }

    @Test func rendersASquare1024By1024SRGBPNG() async throws {
        let image = photo(width: 1600, height: 900)
        let rect = SquareCrop.cropRect(imageSize: image.size, viewport: 300, zoom: 1, offset: .zero)
        let data = try #require(await SquareCrop.render(image, crop: rect))

        #expect(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        let decoded = try #require(UIImage(data: data)?.cgImage)
        #expect(decoded.width == 1024)
        #expect(decoded.height == 1024)
        #expect(decoded.bitsPerComponent == 8)
        #expect(data.count <= SquareCrop.maxBytes)
    }

    @Test func refusesAPictureUnder180Pixels() async throws {
        let small = try #require(photo(width: 170, height: 400).pngData())
        await #expect(throws: CloneIconError.tooSmall) {
            _ = try await SquareCrop.decode(small)
        }
        let enough = try #require(photo(width: 180, height: 400).pngData())
        let image = try await SquareCrop.decode(enough)
        #expect(image.size.width == 180)
    }

    @Test func notAPictureIsUnreadable() async {
        await #expect(throws: CloneIconError.unreadable) {
            _ = try await SquareCrop.decode(Data("nope".utf8))
        }
    }
}
