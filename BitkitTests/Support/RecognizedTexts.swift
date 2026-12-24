import Vision
import XCTest

@MainActor
extension XCTestCase {
    /// The lines that text recognition reads in `view` once `text` is among them. Fails the test at the caller's line when it
    /// isn't within `timeout`, which leaves room for a slow test machine.
    func recognizedTexts(
        once text: String,
        name: String,
        timeout: Duration = .seconds(30),
        file: StaticString = #filePath,
        line: UInt = #line,
        in view: () -> UIView?
    ) async -> [String] {
        var image: UIImage?
        var texts: [String] = []
        await eventually("\"\(text)\" shows", timeout: timeout, pollEvery: .milliseconds(100), file: file, line: line) {
            guard let view = view() else { return false }
            let shown = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            guard let cgImage = shown.cgImage, (try? VNImageRequestHandler(cgImage: cgImage).perform([request])) != nil else { return false }
            image = shown
            texts = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
            return texts.joined(separator: " ").contains(text)
        }
        if let image {
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        return texts
    }
}
