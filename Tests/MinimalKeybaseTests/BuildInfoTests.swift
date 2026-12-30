import XCTest
@testable import MinimalKeybase

final class BuildInfoTests: XCTestCase {
    private let revision = "0123456789abcdef0123456789abcdef01234567"

    func testPackagedBuildShowsFixedRevisionAndModifiedSource() {
        var info: [String: Any] = ["CFBundleShortVersionString": "0.1.0",
                                  "KeybaseMinimalSourceRevision": revision,
                                  "KeybaseMinimalSourceState": "clean"]
        XCTAssertEqual(BuildInfo.displayVersion(info: info), "0.1.0 (0123456789ab)")
        info["KeybaseMinimalSourceState"] = "modified"
        XCTAssertEqual(BuildInfo.displayVersion(info: info), "0.1.0 (0123456789ab, modified source)")
    }

    func testSourceArchiveAndUnpackagedExecutableHaveHonestFallback() {
        XCTAssertEqual(BuildInfo.displayVersion(info: ["CFBundleShortVersionString": "0.1.0",
                                                       "KeybaseMinimalSourceState": "unavailable"]),
                       "0.1.0 (revision unavailable)")
        XCTAssertEqual(BuildInfo.displayVersion(info: [:]), "Development build (revision unavailable)")
    }

    func testMalformedOrNonASCIIValuesNeverBecomeDisplayText() {
        for badRevision in ["main", revision + "\n", String(repeating: "a", count: 65), "\u{202E}" + revision] {
            XCTAssertEqual(BuildInfo.displayVersion(info: ["CFBundleShortVersionString": "0.1.0",
                                                           "KeybaseMinimalSourceRevision": badRevision,
                                                           "KeybaseMinimalSourceState": "clean"]),
                           "0.1.0 (revision unavailable)")
        }
        for badVersion in ["0.1.0\n", "1.0\u{202E}", String(repeating: "9", count: 50)] {
            XCTAssertEqual(BuildInfo.displayVersion(info: ["CFBundleShortVersionString": badVersion]),
                           "Development build (revision unavailable)")
        }
        XCTAssertEqual(BuildInfo.displayVersion(info: ["CFBundleShortVersionString": "0.1.0",
                                                       "KeybaseMinimalSourceRevision": revision,
                                                       "KeybaseMinimalSourceState": true]),
                       "0.1.0 (revision unavailable)")
    }
}
