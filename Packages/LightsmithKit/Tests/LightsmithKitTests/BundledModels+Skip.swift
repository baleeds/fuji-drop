@testable import LightsmithKit
import XCTest

extension XCTestCase {
    /// Skips the test when the bundled models' weights aren't checked out (CI without Git LFS).
    func requireBundledModels() throws {
        let missing = BundledModel.missingWeights
        guard missing.isEmpty else {
            throw XCTSkip("Model weights not checked out (Git LFS): \(missing.joined(separator: ", "))")
        }
    }
}
