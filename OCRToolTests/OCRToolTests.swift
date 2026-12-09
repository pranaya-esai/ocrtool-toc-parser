import Testing
import Foundation
import Vision
@testable import OCRTool

struct OCRToolTests {
    @Test func printSupportedOCRLanguages() {
        let req = RecognizeTextRequest()
        for lang in req.supportedRecognitionLanguages {
            let name = Locale.current.localizedString(forIdentifier: lang.minimalIdentifier) ?? ""
            print("\(lang.minimalIdentifier) - \(name)")
        }
    }
    @Test func example() async throws {
        // Write your test here and use APIs like `#expect(...)` to check expected conditions.
    }
}
