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
}
