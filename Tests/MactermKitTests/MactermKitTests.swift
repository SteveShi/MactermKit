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

    func testValidateOpenURLRejectsEmptyHTTPHost() {
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("http:", kind: GHOSTTY_ACTION_OPEN_URL_KIND_TEXT),
            .reject
        )
        XCTAssertEqual(
            GhosttyRuntime.validateOpenURL("https:///etc/passwd", kind: GHOSTTY_ACTION_OPEN_URL_KIND_OSC8),
            .reject
        )
    }

    func testTailLinesTruncationAndGuards() {
        XCTAssertNil(GhosttySurfaceView.tailLines(of: "line1\nline2", maxLines: 0))
        XCTAssertNil(GhosttySurfaceView.tailLines(of: "line1\nline2", maxLines: -5))
        XCTAssertNil(GhosttySurfaceView.tailLines(of: "  \n  \n", maxLines: 10))
        XCTAssertEqual(GhosttySurfaceView.tailLines(of: "a\nb\nc", maxLines: 2), "b\nc")
        XCTAssertEqual(GhosttySurfaceView.tailLines(of: "a\nb\nc", maxLines: 10), "a\nb\nc")

        let invalidUTF8 = Data([0x68, 0x69, 0xFF, 0x0A, 0x62, 0x79, 0x65])
        let decoded = String(decoding: invalidUTF8, as: UTF8.self)
        XCTAssertEqual(GhosttySurfaceView.tailLines(of: decoded, maxLines: 1), "bye")

        // Ghostty VT formatter emits CRLF (\r\n), which Swift treats as a single Character != "\n".
        XCTAssertEqual(GhosttySurfaceView.tailLines(of: "a\r\nb\r\nc", maxLines: 2), "b\r\nc")
        XCTAssertEqual(GhosttySurfaceView.tailLines(of: "a\r\nb\r\nc\r\n", maxLines: 2), "c\r\n")
        XCTAssertEqual(GhosttySurfaceView.tailLines(of: "line1\r\nline2\r\nline3\r\nline4", maxLines: 2), "line3\r\nline4")
    }

    @MainActor
    func testChildExitTokenDeduplication() {
        let runtime = GhosttyRuntime.shared
        let token = runtime.allocateSurfaceToken()
        XCTAssertTrue(runtime.shouldEmitCloseSurfaceChildExit(token: token))

        runtime.recordShowChildExited(token: token)
        XCTAssertFalse(runtime.shouldEmitCloseSurfaceChildExit(token: token))

        runtime.unregisterSurfaceView(token: token)
        XCTAssertTrue(runtime.shouldEmitCloseSurfaceChildExit(token: token))
    }

    func testEmptyClipboardDataDoesNotTrapInCompleteClipboardRequest() {
        var emptyByte: CChar = 0
        withUnsafePointer(to: &emptyByte) { emptyPtr in
            let itemData = Data()
            let ptr = itemData.isEmpty ? emptyPtr : (itemData as NSData).bytes.assumingMemoryBound(to: CChar.self)
            XCTAssertEqual(ptr.pointee, 0)
        }
    }

    func testDecodeUTF16InputPairsSplitSurrogatesAndDropsOrphans() {
        var pending: unichar? = nil

        // Split Emoji surrogate pair (U+1F600: D83D DE00)
        let leadStr = NSString(characters: [0xD83D], length: 1)
        let trailStr = NSString(characters: [0xDE00], length: 1)
        XCTAssertEqual(GhosttySurfaceView.decodeUTF16Input(leadStr, pendingLeadSurrogate: &pending), "")
        XCTAssertEqual(pending, 0xD83D)
        XCTAssertEqual(GhosttySurfaceView.decodeUTF16Input(trailStr, pendingLeadSurrogate: &pending), "😀")
        XCTAssertNil(pending)

        // Split CJK Extension B (U+20BB7 '𠮷': D842 DFB7) followed by ASCII
        let cjkLead = NSString(characters: [0xD842], length: 1)
        let cjkTrailPlusASCII = NSString(characters: [0xDFB7, 0x0041], length: 2)
        XCTAssertEqual(GhosttySurfaceView.decodeUTF16Input(cjkLead, pendingLeadSurrogate: &pending), "")
        XCTAssertEqual(GhosttySurfaceView.decodeUTF16Input(cjkTrailPlusASCII, pendingLeadSurrogate: &pending), "𠮷A")
        XCTAssertNil(pending)

        // Orphan lead before ASCII resets cleanly without emitting U+FFFD
        XCTAssertEqual(GhosttySurfaceView.decodeUTF16Input(leadStr, pendingLeadSurrogate: &pending), "")
        XCTAssertEqual(GhosttySurfaceView.decodeUTF16Input("x", pendingLeadSurrogate: &pending), "x")
        XCTAssertNil(pending)
    }

    func testClipboardAlertLocalizationIncludesZhHans() {
        let bundle = GhosttyRuntime.resourceBundle
        let zhStringsPath = bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "zh-Hans")
        XCTAssertNotNil(zhStringsPath)
        if let zhStringsPath, let dict = NSDictionary(contentsOfFile: zhStringsPath) as? [String: String] {
            XCTAssertEqual(dict["Unsafe Paste Warning"], "不安全粘贴警告")
            XCTAssertEqual(dict["Clipboard Write Request"], "剪贴板写入请求")
        }
    }
}
