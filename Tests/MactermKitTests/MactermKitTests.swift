import AppKit
import XCTest
import MactermKitCore
@testable import MactermKit

final class MactermKitTests: XCTestCase {

    // MARK: - ScrollMods Bitfield ABI (#28)

    func testEncodeScrollModsAllPhases() {
        let cases: [(NSEvent.Phase, UInt32)] = [
            ([], GHOSTTY_MOUSE_MOMENTUM_NONE.rawValue),
            (.began, GHOSTTY_MOUSE_MOMENTUM_BEGAN.rawValue),
            (.stationary, GHOSTTY_MOUSE_MOMENTUM_STATIONARY.rawValue),
            (.changed, GHOSTTY_MOUSE_MOMENTUM_CHANGED.rawValue),
            (.ended, GHOSTTY_MOUSE_MOMENTUM_ENDED.rawValue),
            (.cancelled, GHOSTTY_MOUSE_MOMENTUM_CANCELLED.rawValue),
            (.mayBegin, GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN.rawValue),
        ]

        for (phase, expectedMomentum) in cases {
            for precise in [false, true] {
                let encoded = GhosttySurfaceView.encodeScrollMods(
                    hasPreciseScrollingDeltas: precise,
                    momentumPhase: phase
                )
                let precisionBit = encoded & 0b0000_0001
                let momentumBits = (encoded >> 1) & 0b0000_0111
                let upperBits = encoded & ~0b0000_1111

                XCTAssertEqual(precisionBit, precise ? 1 : 0, "Precision bit mismatch for phase=\(phase), precise=\(precise)")
                XCTAssertEqual(UInt32(momentumBits), expectedMomentum, "Momentum mismatch for phase=\(phase)")
                XCTAssertTrue((0...6).contains(momentumBits), "Momentum enum bits must be in 0...6, never invalid 7")
                XCTAssertEqual(upperBits, 0, "Padding bits must always be 0")
            }
        }
    }

    func testEncodeScrollModsCombinedPhaseNeverProducesInvalidEnum7() {
        let combinedPhases: [NSEvent.Phase] = [
            [.began, .ended],
            [.changed, .cancelled],
            [.began, .changed, .ended, .mayBegin],
        ]
        for phase in combinedPhases {
            for precise in [false, true] {
                let encoded = GhosttySurfaceView.encodeScrollMods(
                    hasPreciseScrollingDeltas: precise,
                    momentumPhase: phase
                )
                let momentumBits = (encoded >> 1) & 0b0000_0111
                XCTAssertEqual(momentumBits, 0, "Unrecognized combined phase must fall back to .none (0)")
                XCTAssertNotEqual(momentumBits, 7, "Momentum bits must never equal invalid Zig enum value 7")
            }
        }
    }

    // MARK: - POSIX Single-Quote Path Escaping (#28)

    func testShellEscapePath() {
        XCTAssertEqual(GhosttySurfaceView.shellEscapePath(""), "''")
        XCTAssertEqual(
            GhosttySurfaceView.shellEscapePath("/Users/steve/Documents/file_1.txt"),
            "/Users/steve/Documents/file_1.txt"
        )
        XCTAssertEqual(
            GhosttySurfaceView.shellEscapePath("/Users/steve/My Folder/hello world.txt"),
            "'/Users/steve/My Folder/hello world.txt'"
        )
        XCTAssertEqual(
            GhosttySurfaceView.shellEscapePath("/tmp/it's here"),
            "'/tmp/it'\\''s here'"
        )
        XCTAssertEqual(
            GhosttySurfaceView.shellEscapePath("/tmp/line1\nline2"),
            "'/tmp/line1\nline2'"
        )
        XCTAssertEqual(
            GhosttySurfaceView.shellEscapePath("/tmp/$HOME/$(whoami)/`id`"),
            "'/tmp/$HOME/$(whoami)/`id`'"
        )
        XCTAssertEqual(
            GhosttySurfaceView.shellEscapePath("/tmp/a;rm -rf /"),
            "'/tmp/a;rm -rf /'"
        )
    }

    // MARK: - Theme Config Sanitization (#28)

    func testSanitizeConfigValueStripsLineBreaksAndNul() {
        XCTAssertEqual(GhosttySurfaceView.sanitizeConfigValue("#282a36"), "#282a36")
        XCTAssertEqual(
            GhosttySurfaceView.sanitizeConfigValue("#000000\ncommand = evil"),
            "#000000command = evil"
        )
        XCTAssertEqual(
            GhosttySurfaceView.sanitizeConfigValue("#ffffff\r\nclipboard-read = allow\0"),
            "#ffffffclipboard-read = allow"
        )
        XCTAssertFalse(GhosttySurfaceView.sanitizeConfigValue("a\nb\rc\0d").contains("\n"))
        XCTAssertFalse(GhosttySurfaceView.sanitizeConfigValue("a\nb\rc\0d").contains("\r"))
        XCTAssertFalse(GhosttySurfaceView.sanitizeConfigValue("a\nb\rc\0d").contains("\0"))
    }

    // MARK: - Open URL Validation (#8)

    func testValidateOpenURLRejectsRemoteFileHost() {
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("file://evil.com/a", kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT),
            .reject
        )
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("file://192.168.1.10/share/doc.txt", kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT),
            .reject
        )
    }

    func testValidateOpenURLRejectsOSC8FileURLs() {
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("file:///tmp/notes.txt", kind: GHOSTTY_ACTION_OPEN_URL_KIND_OSC8),
            .reject
        )
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("file:///tmp/notes.txt", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN),
            .reject
        )
    }

    func testValidateOpenURLFlagsDangerousFileExtensions() {
        let dangerousPaths = [
            "file:///tmp/payload.command",
            "file:///Applications/Evil.app",
            "file:///tmp/run.scpt",
            "file:///tmp/run.applescript",
            "file:///tmp/profile.terminal",
            "file:///tmp/installer.dmg",
            "file:///tmp/installer.pkg",
            "file:///tmp/link.inetloc",
            "file:///tmp/link.webloc",
            "file:///tmp/auto.workflow",
            "file:///tmp/UPPER.COMMAND",
            "file:///Applications/Foo.app/Contents/MacOS/Foo",
        ]

        for raw in dangerousPaths {
            let decision = GhosttyRuntime.validateOpenURL(raw, kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT)
            XCTAssertEqual(
                decision,
                .revealInFinder(URL(string: raw)!),
                "Expected .revealInFinder for dangerous file URL: \(raw)"
            )
        }
    }

    func testValidateOpenURLAllowsPlainTextLocalFile() {
        let decision = GhosttyRuntime.validateOpenURL(
            "file:///tmp/notes.txt",
            kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT
        )
        XCTAssertEqual(decision, .openLocalTextFile(URL(string: "file:///tmp/notes.txt")!))

        let localhostDecision = GhosttyRuntime.validateOpenURL(
            "file://localhost/tmp/notes.md",
            kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT
        )
        XCTAssertEqual(localhostDecision, .openLocalTextFile(URL(string: "file://localhost/tmp/notes.md")!))
    }

    func testValidateOpenURLStripsBidiAndControlScalars() {
        // U+202E (RLO), U+2066 (LRI), U+2069 (PDI), and ASCII BEL (\u{0007})
        let spoofed = "https://example.com/\u{202E}txt.exe\u{2066}\u{2069}\u{0007}"
        let decision = GhosttyRuntime.validateOpenURL(spoofed, kind: GHOSTTY_ACTION_OPEN_URL_KIND_OSC8)
        XCTAssertEqual(
            decision,
            .openExternal(URL(string: "https://example.com/txt.exe")!, isOSC8: true)
        )

        let plainTextDecision = GhosttyRuntime.validateOpenURL(
            "https://example.com/path",
            kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT
        )
        XCTAssertEqual(
            plainTextDecision,
            .openExternal(URL(string: "https://example.com/path")!, isOSC8: false)
        )
    }

    func testValidateOpenURLRejectsCredentialsAndUnsupportedSchemes() {
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("https://user:pass@example.com", kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT),
            .reject
        )
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("javascript:alert(1)", kind: GHOSTTY_ACTION_OPEN_URL_KIND_OSC8),
            .reject
        )
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("ssh://root@example.com", kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT),
            .reject
        )
    }

    // MARK: - Additional Helper Tests

    func testGoogleSearchURLEncodesSpecialCharacters() throws {
        let url = try XCTUnwrap(GhosttySurfaceView.googleSearchURL(for: "c++ & a=b #1"))
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "www.google.com")
        XCTAssertEqual(url.path, "/search")
        let query = try XCTUnwrap(url.query)
        XCTAssertTrue(query.contains("%2B%2B"), "Expected '+' to be percent-encoded as %2B, got: \(query)")
        XCTAssertTrue(query.contains("%26"), "Expected '&' to be percent-encoded, got: \(query)")
        XCTAssertTrue(query.contains("%3D"), "Expected '=' to be percent-encoded, got: \(query)")
        XCTAssertTrue(query.contains("%23"), "Expected '#' to be percent-encoded, got: \(query)")
    }

    func testSanitizeDisplayText() {
        let dirty = "\u{202E}evil\nprogram\tname\u{0007}"
        XCTAssertEqual(GhosttyRuntime.sanitizeDisplayText(dirty, maxLength: 64), "evil program name")

        let longName = String(repeating: "a", count: 80)
        let clamped = GhosttyRuntime.sanitizeDisplayText(longName, maxLength: 64)
        XCTAssertEqual(clamped?.count, 65) // 64 chars + ellipsis
        XCTAssertTrue(clamped?.hasSuffix("…") == true)
    }

    func testModifierKeyActionPressAndRelease() {
        let lShift = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK))
        let rShift = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICERSHIFTKEYMASK))
        let bothShift = NSEvent.ModifierFlags(rawValue: lShift.rawValue | rShift.rawValue)

        // Press Left Shift
        XCTAssertEqual(
            GhosttySurfaceView.modifierKeyAction(keyCode: 56, currentFlags: lShift, previousFlags: []),
            GHOSTTY_ACTION_PRESS
        )
        // Press Right Shift while Left Shift held
        XCTAssertEqual(
            GhosttySurfaceView.modifierKeyAction(keyCode: 60, currentFlags: bothShift, previousFlags: lShift),
            GHOSTTY_ACTION_PRESS
        )
        // Release Left Shift while Right Shift held
        XCTAssertEqual(
            GhosttySurfaceView.modifierKeyAction(keyCode: 56, currentFlags: rShift, previousFlags: bothShift),
            GHOSTTY_ACTION_RELEASE
        )
        // Release Right Shift
        XCTAssertEqual(
            GhosttySurfaceView.modifierKeyAction(keyCode: 60, currentFlags: [], previousFlags: rShift),
            GHOSTTY_ACTION_RELEASE
        )
    }

    func testResizeDispatchStrategy() {
        let oldSize = CGSize(width: 1200, height: 800)
        let newSize = CGSize(width: 960, height: 800)

        XCTAssertEqual(
            GhosttySurfaceView.resizeDispatchStrategy(targetSize: .zero, lastReportedSize: oldSize, inLiveResize: false),
            .none
        )
        XCTAssertEqual(
            GhosttySurfaceView.resizeDispatchStrategy(targetSize: oldSize, lastReportedSize: oldSize, inLiveResize: false),
            .none
        )
        XCTAssertEqual(
            GhosttySurfaceView.resizeDispatchStrategy(targetSize: newSize, lastReportedSize: oldSize, inLiveResize: false),
            .debounce
        )
        XCTAssertEqual(
            GhosttySurfaceView.resizeDispatchStrategy(targetSize: newSize, lastReportedSize: oldSize, inLiveResize: true),
            .throttle
        )
    }
}
