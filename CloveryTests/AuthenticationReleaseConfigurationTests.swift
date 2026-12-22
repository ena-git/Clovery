import Foundation
import XCTest
@testable import Clovery

final class AuthenticationReleaseConfigurationTests: XCTestCase {
    func testDebugAcceptsLocalDevelopmentAPI() throws {
        let configuration = APIConfiguration(
            baseURL: URL(string: "http://127.0.0.1:8080")!
        )

        XCTAssertNoThrow(try configuration.validate(for: .debug))
    }

    func testDebugBuildEmbedsCompleteAPIURL() throws {
        let rawURL = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "CloveryAPIBaseURL") as? String
        )

        // The xcconfig `//` workaround must yield a complete absolute URL
        // (scheme + host), not a truncated "https:" value.
        let url = try XCTUnwrap(URL(string: rawURL))
        XCTAssertTrue(["http", "https"].contains(url.scheme ?? ""))
        XCTAssertFalse((url.host ?? "").isEmpty)
    }

    func testReleaseRejectsNonHTTPSAPI() {
        let configuration = APIConfiguration(
            baseURL: URL(string: "http://127.0.0.1:8080")!
        )

        XCTAssertThrowsError(try configuration.validate(for: .release))
    }

    func testReleaseRejectsStagingAPI() {
        let configuration = APIConfiguration(
            baseURL: URL(string: "https://staging.api.clovery.example")!
        )

        XCTAssertThrowsError(try configuration.validate(for: .release))
    }

    func testReleaseEnvironmentProvidesVerifiedAPIURL() throws {
        let rawURL = ProcessInfo.processInfo.environment["CLOVERY_RELEASE_API_BASE_URL"] ??
            (Bundle.main.object(forInfoDictionaryKey: "CloveryReleaseAPIBaseURL") as? String ?? "")
        #if DEBUG
        // Release gate: Debug builds do not define the release API URL. It is
        // enforced when the suite runs against the Release configuration or
        // when CLOVERY_RELEASE_API_BASE_URL is supplied explicitly.
        try XCTSkipIf(
            rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "Set CLOVERY_RELEASE_API_BASE_URL or run with the Release configuration."
        )
        #endif
        XCTAssertFalse(
            rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "Release verification requires CLOVERY_RELEASE_API_BASE_URL."
        )
        let configuration = try APIConfiguration(
            baseURL: XCTUnwrap(URL(string: rawURL))
        )
        XCTAssertNoThrow(try configuration.validate(for: .release))
    }

    func testUnconfiguredWebProviderIsUnavailable() {
        XCTAssertNil(
            WebAuthenticationConfiguration.current(
                provider: .google,
                bundle: Bundle(for: Self.self)
            )
        )
    }
}
