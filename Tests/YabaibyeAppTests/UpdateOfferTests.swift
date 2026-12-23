import XCTest
@testable import Yabaibye

final class UpdateOfferTests: XCTestCase {
    @MainActor func testAutomaticDownloadPrecedesPromptAndLaterKeepsPackage() async throws {
        var events: [String] = []
        let result = try await UpdateOffer.decide(automatic: true, manual: false) {
            events.append("download and verify")
        } confirm: { ready in
            XCTAssertTrue(ready)
            events.append("prompt")
            return false
        }
        XCTAssertEqual(events, ["download and verify", "prompt"])
        XCTAssertEqual(result, .later)
    }

    @MainActor func testNoDownloadWithoutOptInOrManualConsent() async throws {
        for manual in [false, true] {
            let result = try await UpdateOffer.decide(automatic: false, manual: manual) {
                XCTFail("Should not download")
            } confirm: { ready in
                XCTAssertTrue(manual)
                XCTAssertFalse(ready)
                return false
            }
            XCTAssertEqual(result, .declined)
        }
    }

    @MainActor func testOneDownloadAndOneConfirmationPerInstall() async throws {
        for automatic in [true, false] {
            var downloads = 0, prompts = 0
            let result = try await UpdateOffer.decide(automatic: automatic, manual: true) {
                downloads += 1
            } confirm: { ready in
                prompts += 1
                XCTAssertEqual(downloads, automatic ? 1 : 0)
                XCTAssertEqual(ready, automatic)
                return true
            }
            XCTAssertEqual(result, .install)
            XCTAssertEqual(downloads, 1)
            XCTAssertEqual(prompts, 1)
        }
    }

    @MainActor func testFailureNeverOffersInstall() async {
        do {
            _ = try await UpdateOffer.decide(automatic: true, manual: false) {
                throw AppFailure("verification failed")
            } confirm: { _ in XCTFail("Unverified update"); return true }
            XCTFail("Failure should reach caller")
        } catch { XCTAssertEqual(error.localizedDescription, "verification failed") }
    }

    @MainActor func testOnlyPackageFailureWaitsForNextDailyCheck() async {
        var deferred = 0
        _ = try? await UpdateOffer.decide(automatic: true, manual: false) {
            throw AppFailure("verification failed")
        } confirm: { _ in true } packageFailed: { deferred += 1 }
        XCTAssertEqual(deferred, 1)

        let quitting = Task { @MainActor in
            _ = try await UpdateOffer.decide(automatic: true, manual: false) {
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            } confirm: { _ in true } packageFailed: { deferred += 1 }
        }
        _ = try? await quitting.value
        XCTAssertEqual(deferred, 1, "Quitting must leave the update due")
    }
}
