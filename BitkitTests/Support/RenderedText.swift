import Vision
import XCTest

@MainActor
extension XCTestCase {
    /// The text of the front screen of `window`, in lower case.
    func renderedText(_ window: UIWindow) throws -> String {
        var front = try XCTUnwrap(window.rootViewController)
        while let presented = front.presentedViewController {
            front = presented
        }
        let view = try XCTUnwrap(front.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string.lowercased() }.joined(separator: " ")
    }

    /// Fails unless the front screen of `window` comes to show a spinner, or something else without words, at its center.
    func assertSpinner(_ window: UIWindow, _ name: String, line: UInt = #line) async throws {
        // It fades in, which takes a runner that stands still longer.
        var pixels = 0
        for _ in 0 ..< 60 {
            pixels = try brightPixels(atTheCenterOf: window)
            guard pixels <= 50 else { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(pixels, 50, "Blank: \(name)", line: line)
    }

    private func brightPixels(atTheCenterOf window: UIWindow) throws -> Int {
        let view = try XCTUnwrap(window.rootViewController?.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds.insetBy(dx: 150, dy: 250)).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let center = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: center.width * center.height)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: center.width, height: center.height,
                bitsPerComponent: 8, bytesPerRow: center.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
            ))
            context.draw(center, in: CGRect(x: 0, y: 0, width: center.width, height: center.height))
        }
        return pixels.filter { $0 > 64 }.count
    }
}
