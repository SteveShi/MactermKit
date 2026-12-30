import AppKit
import Darwin
import Foundation
import os
import UniformTypeIdentifiers
import MactermKitCore

private extension NSWorkspace {
    func defaultApplicationURL(for utType: UTType) -> URL? {
        urlForApplication(toOpen: utType)
    }
}

// Use a top-level function for the C callback to ensure NO implicit actor isolation.
// This is critical because this function is called from Ghostty's background renderer thread.
private func ghostty_wakeup_callback(userdata: UnsafeMutableRawPointer?) {
    guard let userdata else { return }
    let runtime = Unmanaged<GhosttyRuntime>.fromOpaque(userdata).takeUnretainedValue()
    runtime.scheduleTick()
}

@MainActor
private func getPasteboardString() -> String? {
    let pasteboard = NSPasteboard.general
    if let text = pasteboard.string(forType: .string) {
        return text
    }
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
        return urls.map { $0.isFileURL ? $0.path : $0.absoluteString }.joined(separator: " ")
    }
    return nil
}

@MainActor
private func completeClipboardRequest(
    surface: ghostty_surface_t,
    statePtr: UnsafeMutableRawPointer,
    contents: [(mime: String, data: Data)],
    available: [String],
    confirmed: Bool,
    remember: Bool
) {
    let availableCStrings = available.map { strdup($0) }
    defer {
        for ptr in availableCStrings {
            if let ptr { free(ptr) }
        }
    }
    let availPtrs: [UnsafePointer<CChar>?] = availableCStrings.map { $0.map { UnsafePointer($0) } }

    var nsDatas: [NSData] = []
    var mimeCStrings: [UnsafeMutablePointer<CChar>?] = []
    defer {
        for ptr in mimeCStrings {
            if let ptr { free(ptr) }
        }
    }

    var emptyByte: CChar = 0
    withUnsafePointer(to: &emptyByte) { emptyPtr in
        var cContents: [ghostty_clipboard_content_s] = []
        for item in contents {
            guard let mimePtr = strdup(item.mime) else { continue }
            mimeCStrings.append(mimePtr)
            let bytesPtr: UnsafePointer<CChar>
            if item.data.isEmpty {
                bytesPtr = emptyPtr
            } else {
                let nsData = item.data as NSData
                nsDatas.append(nsData)
                bytesPtr = nsData.bytes.assumingMemoryBound(to: CChar.self)
            }
            cContents.append(ghostty_clipboard_content_s(
                mime: mimePtr,
                data: bytesPtr,
                len: item.data.count
            ))
        }

        withExtendedLifetime(nsDatas) {
            cContents.withUnsafeBufferPointer { cContentsBuf in
                availPtrs.withUnsafeBufferPointer { availBuf in
                    var complete = ghostty_clipboard_complete_s(
                        contents: cContentsBuf.isEmpty ? nil : cContentsBuf.baseAddress,
                        contents_len: cContentsBuf.count,
                        available: availBuf.isEmpty ? nil : availBuf.baseAddress,
                        available_len: availBuf.count,
                        confirmed: confirmed,
                        remember: remember
                    )
                    ghostty_surface_complete_clipboard_request(surface, &complete, statePtr)
                }
            }
        }
    }
}

private func ghostty_read_clipboard_callback(
    userdata: UnsafeMutableRawPointer?,
    location: ghostty_clipboard_e,
    state: UnsafeMutableRawPointer?,
    mimes: UnsafePointer<UnsafePointer<CChar>?>?,
    mimesLen: Int,
    list: Bool
) -> ghostty_clipboard_read_result_e {
    guard location == GHOSTTY_CLIPBOARD_STANDARD else {
        return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
    }
    guard let userdata, let state else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
    let surfaceToken = UInt64(UInt(bitPattern: userdata))
    let stateAddress = Int(bitPattern: state)

    var requestedMimes: [String] = []
    if let mimes, mimesLen > 0 {
        for i in 0..<mimesLen {
            if let cStr = mimes[i] {
                requestedMimes.append(String(cString: cStr))
            }
        }
    }
    if requestedMimes.isEmpty && !list {
        requestedMimes = ["text/plain"]
    }

    DispatchQueue.main.async {
        GhosttyRuntime.shared.handleReadClipboard(
            surfaceToken: surfaceToken,
            stateAddress: stateAddress,
            requestedMimes: requestedMimes,
            list: list
        )
    }
    return GHOSTTY_CLIPBOARD_READ_STARTED
}

private func ghostty_confirm_read_clipboard_callback(
    userdata: UnsafeMutableRawPointer?,
    confirmPtr: UnsafePointer<ghostty_clipboard_confirm_s>?,
    state: UnsafeMutableRawPointer?,
    requestKind: ghostty_clipboard_request_e
) {
    guard let userdata, let state else { return }
    let surfaceToken = UInt64(UInt(bitPattern: userdata))
    let stateAddress = Int(bitPattern: state)

    let maxCopiedItemBytes = 16 * 1024 * 1024
    var copiedContents: [(mime: String, data: Data)] = []
    var copiedAvailable: [String] = []
    var programName: String? = nil

    if let confirm = confirmPtr?.pointee {
        if let contents = confirm.contents, confirm.contents_len > 0 {
            for i in 0..<confirm.contents_len {
                let item = contents[i]
                let mime = item.mime.map { String(cString: $0) } ?? "text/plain"
                let data: Data
                if let dataPtr = item.data, item.len > 0 {
                    let boundedLen = min(item.len, maxCopiedItemBytes)
                    data = Data(bytes: dataPtr, count: boundedLen)
                } else {
                    data = Data()
                }
                copiedContents.append((mime: mime, data: data))
            }
        }
        if let avail = confirm.available, confirm.available_len > 0 {
            for i in 0..<confirm.available_len {
                if let cStr = avail[i] {
                    copiedAvailable.append(String(cString: cStr))
                }
            }
        }
        if let namePtr = confirm.name {
            programName = String(cString: namePtr)
        }
    }

    DispatchQueue.main.async {
        GhosttyRuntime.shared.handleConfirmClipboardRequest(
            surfaceToken: surfaceToken,
            stateAddress: stateAddress,
            requestKind: requestKind,
            copiedContents: copiedContents,
            copiedAvailable: copiedAvailable,
            programName: programName
        )
    }
}

private func ghostty_write_clipboard_callback(
    userdata: UnsafeMutableRawPointer?,
    clipboard: ghostty_clipboard_e,
    content: UnsafePointer<ghostty_clipboard_content_s>?,
    contentLen: Int,
    confirm: Bool
) {
    // Only write to NSPasteboard.general for the standard clipboard.
    // Ignore selection/primary clipboard writes so they cannot clobber the macOS clipboard.
    guard clipboard == GHOSTTY_CLIPBOARD_STANDARD else { return }
    guard let content, contentLen > 0 else { return }

    // Bound each clipboard item to at most 16 MiB
    let maxClipboardItemBytes = 16 * 1024 * 1024

    // String and Data are Sendable, so we copy them out on the calling background thread
    // before sending to the MainActor
    var textToCopy: String? = nil
    var htmlDataToCopy: Data? = nil
    var pngDataToCopy: Data? = nil
    var mimeTypes: [String] = []

    var didReceiveClearText = false

    for i in 0..<contentLen {
        let item = content[i]
        guard item.len >= 0, item.len <= maxClipboardItemBytes else { continue }
        let mime = item.mime.map { String(cString: $0) } ?? "text/plain"
        if item.len == 0 {
            if (mime == "text/plain" || mime.hasPrefix("text/plain;")) && !didReceiveClearText {
                didReceiveClearText = true
                textToCopy = ""
                mimeTypes.append("text/plain")
            }
            continue
        }
        guard let dataPtr = item.data else { continue }
        let data = Data(bytes: dataPtr, count: item.len)
        if mime == "text/html" {
            if htmlDataToCopy == nil {
                htmlDataToCopy = data
                mimeTypes.append("text/html")
            }
        } else if mime == "image/png" {
            if pngDataToCopy == nil {
                pngDataToCopy = data
                mimeTypes.append("image/png")
            }
        } else if mime == "text/plain" || mime.hasPrefix("text/plain;") {
            if textToCopy == nil, let str = String(data: data, encoding: .utf8) {
                textToCopy = str
                mimeTypes.append("text/plain")
            }
        }
    }

    if textToCopy == nil && htmlDataToCopy == nil && pngDataToCopy == nil {
        return
    }

    DispatchQueue.main.async {
        GhosttyRuntime.shared.handleWriteClipboard(
            text: textToCopy,
            htmlData: htmlDataToCopy,
            pngData: pngDataToCopy,
            mimeTypes: mimeTypes,
            confirm: confirm
        )
    }
}

/// Program status report state (OSC 7501).
public enum GhosttyProgramStatusState: Int, Sendable, Equatable {
    case idle = 0
    case working = 1
    case done = 2
    case blocked = 3
    case error = 4
    case clear = 5
}

/// Program status report kind (OSC 7501).
public enum GhosttyProgramStatusKind: Int, Sendable, Equatable {
    case none = -1
    case permission = 0
    case question = 1
    case auth = 2
}

/// Detailed Program Status Report (OSC 7501).
public struct GhosttyProgramStatusReport: Sendable, Equatable {
    public let state: GhosttyProgramStatusState
    public let kind: GhosttyProgramStatusKind
    public let progress: Int16
    public let id: String
    public let app: String
    public let title: String
    public let message: String

    public init(
        state: GhosttyProgramStatusState,
        kind: GhosttyProgramStatusKind,
        progress: Int16,
        id: String,
        app: String,
        title: String,
        message: String
    ) {
        self.state = state
        self.kind = kind
        self.progress = progress
        self.id = id
        self.app = app
        self.title = title
        self.message = message
    }
}

/// Progress report state (ConEmu OSC 9;4).
public enum GhosttyProgressReportState: Int, Sendable, Equatable {
    case remove = 0
    case set = 1
    case error = 2
    case indeterminate = 3
    case pause = 4
}

/// ConEmu OSC 9;4 progress report.
public struct GhosttyProgressReport: Sendable, Equatable {
    public let state: GhosttyProgressReportState
    public let progress: Int8

    public init(state: GhosttyProgressReportState, progress: Int8) {
        self.state = state
        self.progress = progress
    }
}

/// Terminal events surfaced from Ghostty's action callback that a host app may
/// want to react to (e.g. system notifications, CWD updates, title changes).
public enum GhosttyTerminalEvent: Sendable, Equatable {
    /// A program rang the terminal bell (BEL).
    case bell
    /// A program requested a desktop notification (OSC 9 / OSC 777).
    case desktopNotification(title: String, body: String)
    /// The surface's child process exited with the given code.
    case childExited(exitCode: UInt32)
    /// The current working directory changed (OSC 7).
    case currentDirectoryChanged(url: String)
    /// The terminal window title changed (OSC 0 / OSC 2).
    case titleChanged(title: String)
    /// The terminal tab title changed.
    case tabTitleChanged(title: String)
    /// A command finished executing (OSC 133 D).
    case commandFinished(exitCode: Int16, durationNs: UInt64)
    /// Program status report updated (OSC 7501).
    case programStatus(GhosttyProgramStatusReport)
    /// Progress report updated (ConEmu OSC 9;4).
    case progressReport(GhosttyProgressReport)
    /// Terminal secure keyboard input mode toggled (e.g. password prompt).
    case secureInputChanged(Bool)
    /// Shell edit line state reported via OSC 7502.
    case shellEditState(String)
    /// Pointer hovered over or exited a link.
    case hoverLink(String?)
}

/// Validation outcome for a terminal open-URL action (`GHOSTTY_ACTION_OPEN_URL`).
internal enum OpenURLDecision: Equatable, Sendable {
    case reject
    case openExternal(URL, isOSC8: Bool)
    case openLocalTextFile(URL)
    case revealInFinder(URL)
}

private let emittedChildExitLock = OSAllocatedUnfairLock(initialState: Set<UInt64>())

private func ghostty_close_surface_callback(
    userdata: UnsafeMutableRawPointer?,
    processAlive: Bool
) {
    guard let userdata, !processAlive else { return }
    let targetSurfaceToken = UInt64(UInt(bitPattern: userdata))
    let alreadyEmitted = emittedChildExitLock.withLock { $0.contains(targetSurfaceToken) }
    guard !alreadyEmitted else { return }
    dispatchTerminalEvent(.childExited(exitCode: 0), targetSurfaceToken: targetSurfaceToken)
}

/// Top-level C action callback (no actor isolation — may be invoked from
/// Ghostty's app tick). Relevant actions are translated to a `Sendable`
/// `GhosttyTerminalEvent` and delivered on the main thread; all other actions
/// keep the previous no-op behavior (`return false`).
private func ghostty_action_callback(
    _ app: ghostty_app_t?,
    _ target: ghostty_target_s,
    _ action: ghostty_action_s
) -> Bool {
    var targetSurfaceToken: UInt64? = nil
    if target.tag == GHOSTTY_TARGET_SURFACE,
       let surface = target.target.surface,
       let ud = ghostty_surface_userdata(surface) {
        targetSurfaceToken = UInt64(UInt(bitPattern: ud))
    }

    switch action.tag {
    case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
        let notification = action.action.desktop_notification
        let event = GhosttyTerminalEvent.desktopNotification(
            title: notification.title.map { String(cString: $0) } ?? "",
            body: notification.body.map { String(cString: $0) } ?? ""
        )
        dispatchTerminalEvent(event, targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_RING_BELL:
        dispatchTerminalEvent(.bell, targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
        if let targetSurfaceToken {
            emittedChildExitLock.withLock { _ = $0.insert(targetSurfaceToken) }
        }
        let event = GhosttyTerminalEvent.childExited(exitCode: action.action.child_exited.exit_code)
        dispatchTerminalEvent(event, targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_PWD:
        let pwd = action.action.pwd.pwd.map { String(cString: $0) } ?? ""
        dispatchTerminalEvent(.currentDirectoryChanged(url: pwd), targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_SET_TITLE:
        let title = action.action.set_title.title.map { String(cString: $0) } ?? ""
        dispatchTerminalEvent(.titleChanged(title: title), targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_SET_TAB_TITLE:
        let title = action.action.set_tab_title.title.map { String(cString: $0) } ?? ""
        dispatchTerminalEvent(.tabTitleChanged(title: title), targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_COMMAND_FINISHED:
        let finished = action.action.command_finished
        let event = GhosttyTerminalEvent.commandFinished(exitCode: finished.exit_code, durationNs: finished.duration)
        dispatchTerminalEvent(event, targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_PROGRAM_STATUS:
        guard let reportPtr = action.action.program_status.report else { return false }
        let r = reportPtr.pointee
        let report = GhosttyProgramStatusReport(
            state: GhosttyProgramStatusState(rawValue: Int(r.state.rawValue)) ?? .idle,
            kind: GhosttyProgramStatusKind(rawValue: Int(r.kind.rawValue)) ?? .none,
            progress: r.progress,
            id: r.id.map { String(cString: $0) } ?? "",
            app: r.app.map { String(cString: $0) } ?? "",
            title: r.title.map { String(cString: $0) } ?? "",
            message: r.msg.map { String(cString: $0) } ?? ""
        )
        dispatchTerminalEvent(.programStatus(report), targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_PROGRESS_REPORT:
        let p = action.action.progress_report
        let report = GhosttyProgressReport(
            state: GhosttyProgressReportState(rawValue: Int(p.state.rawValue)) ?? .remove,
            progress: p.progress
        )
        dispatchTerminalEvent(.progressReport(report), targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_SECURE_INPUT:
        let mode = action.action.secure_input
        DispatchQueue.main.async {
            if let targetSurfaceToken, let view = GhosttyRuntime.shared.surfaceView(forToken: targetSurfaceToken) {
                let nextState: Bool
                switch mode {
                case GHOSTTY_SECURE_INPUT_ON:
                    nextState = true
                case GHOSTTY_SECURE_INPUT_OFF:
                    nextState = false
                case GHOSTTY_SECURE_INPUT_TOGGLE:
                    nextState = !view.isSecureInput
                default:
                    return
                }
                view.applySecureInputState(nextState)
                view.onEvent?(.secureInputChanged(nextState))
            }
        }
        return true

    case GHOSTTY_ACTION_SHELL_EDIT_STATE:
        let edit = action.action.shell_edit_state
        let payload: String
        if let ptr = edit.payload, edit.len > 0 {
            payload = String(bytes: UnsafeRawBufferPointer(start: ptr, count: edit.len), encoding: .utf8) ?? ""
        } else {
            payload = ""
        }
        dispatchTerminalEvent(.shellEditState(payload), targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_MOUSE_SHAPE:
        let shape = action.action.mouse_shape
        DispatchQueue.main.async {
            if let targetSurfaceToken, let view = GhosttyRuntime.shared.surfaceView(forToken: targetSurfaceToken) {
                view.applyMouseShape(shape)
            }
        }
        return true

    case GHOSTTY_ACTION_MOUSE_OVER_LINK:
        let linkAction = action.action.mouse_over_link
        let urlStr: String?
        if let urlPtr = linkAction.url, linkAction.len > 0 {
            urlStr = String(bytes: UnsafeRawBufferPointer(start: urlPtr, count: linkAction.len), encoding: .utf8)
        } else {
            urlStr = nil
        }
        dispatchTerminalEvent(.hoverLink(urlStr), targetSurfaceToken: targetSurfaceToken)
        return true

    case GHOSTTY_ACTION_OPEN_URL:
        let openUrl = action.action.open_url
        guard let urlPtr = openUrl.url, openUrl.len > 0,
              let urlStr = String(bytes: UnsafeRawBufferPointer(start: urlPtr, count: Int(openUrl.len)), encoding: .utf8) else {
            return true
        }

        let decision = GhosttyRuntime.validateOpenURL(urlStr, kind: openUrl.kind)
        switch decision {
        case .reject:
            return true

        case .openExternal(let url, let isOSC8):
            DispatchQueue.main.async {
                if let handler = GhosttyRuntime.shared.openURLHandler {
                    handler(url, isOSC8)
                } else {
                    NSWorkspace.shared.open(url)
                }
            }
            return true

        case .openLocalTextFile(let url):
            DispatchQueue.main.async {
                if let textEditor = NSWorkspace.shared.defaultApplicationURL(for: .plainText) {
                    NSWorkspace.shared.open([url], withApplicationAt: textEditor, configuration: NSWorkspace.OpenConfiguration())
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            return true

        case .revealInFinder(let url):
            DispatchQueue.main.async {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            return true
        }

    default:
        return false
    }
}

private func dispatchTerminalEvent(_ event: GhosttyTerminalEvent, targetSurfaceToken: UInt64?) {
    DispatchQueue.main.async {
        if let targetSurfaceToken, let view = GhosttyRuntime.shared.surfaceView(forToken: targetSurfaceToken) {
            view.onEvent?(event)
        }
        GhosttyRuntime.shared.onTerminalEvent?(event)
    }
}

/// Weak wrapper so the runtime registry never extends a surface view's lifetime.
private final class WeakSurfaceView: @unchecked Sendable {
    weak var value: GhosttySurfaceView?
    init(_ value: GhosttySurfaceView) { self.value = value }
}

private struct SurfaceRegistryState: @unchecked Sendable {
    var viewsByToken: [UInt64: WeakSurfaceView] = [:]
    var nextToken: UInt64 = 1
}

@MainActor
public final class GhosttyRuntime {
    public static let shared = GhosttyRuntime()
    nonisolated internal static var resourceBundle: Bundle { Bundle.module }

    /// Maximum total bytes served to a terminal program per clipboard read request (4 MiB).
    nonisolated internal static let maxClipboardReadBytes = 4 * 1024 * 1024

    /// Secure baseline Ghostty config directives enforced on initialization and theme updates.
    nonisolated internal static let secureBaseConfigLines: [String] = [
        "clipboard-read = ask",
        "clipboard-write = ask",
    ]

    /// Extensions that represent macOS executables, bundles, scripts, installers, or
    /// launchable shortcuts and must never be opened directly from terminal URL actions.
    nonisolated internal static let dangerousFileExtensions: Set<String> = [
        "app", "command", "terminal", "scpt", "scptd", "applescript",
        "dmg", "pkg", "mpkg", "inetloc", "webloc", "fileloc",
        "workflow", "action", "tool",
    ]

    public private(set) var app: ghostty_app_t?
    public private(set) var config: ghostty_config_t?
    public var activeSurface: ghostty_surface_t?

    /// Invoked when a program requests to write the system clipboard and the
    /// configuration requires confirmation. Return `true` to allow the write.
    /// If no handler is installed, a confirmation `NSAlert` is presented.
    public var clipboardWriteConfirmationHandler: ((String) -> Bool)?

    /// Invoked on the main thread when a terminal requests opening an external
    /// URL (`http`, `https`, `mailto`). The second argument is `true` when the
    /// link originated from an OSC 8 hyperlink and `false` for plain-text links.
    /// If `nil`, `NSWorkspace.shared.open(_:)` is used.
    public var openURLHandler: (@MainActor (URL, Bool) -> Void)?

    /// Invoked on the main thread when a terminal surface emits a notable event
    /// (bell, app-requested desktop notification, child process exit).
    public var onTerminalEvent: ((GhosttyTerminalEvent) -> Void)?

    /// Invoked on the main thread when a terminal surface gains first-responder focus.
    public var onSurfaceFocused: (() -> Void)?

    /// Invoked on the main thread when a terminal surface resigns first-responder focus.
    public var onSurfaceResigned: (() -> Void)?

    /// Reentrancy guard preventing flooded OSC 52 / Kitty clipboard requests from
    /// stacking modal alerts on the main thread.
    private var isShowingClipboardAlert: Bool = false

    /// Thread-safe, ABA-resistant registry of live surface views keyed by a
    /// strictly monotonic `UInt64` token.
    private let registryLock = OSAllocatedUnfairLock(initialState: SurfaceRegistryState())

    /// Coalesces bursts of `wakeup_cb` notifications from background renderer/I/O threads
    /// so the main run loop never gets flooded with redundant `appTick()` closures.
    private let tickPendingLock = OSAllocatedUnfairLock(initialState: false)

    private init() {
        _ = ghostty_init(0, nil)

        let cfg = ghostty_config_new()
        if let cfg {
            // Do NOT load untrusted ~/.config/ghostty/config files which could weaken
            // remote SSH security (e.g. `clipboard-read = allow`).
            Self.applySecureBaseConfig(to: cfg)
            ghostty_config_finalize(cfg)
        }
        self.config = cfg

        // ghostty_runtime_config_s members are @convention(c)
        var runtimeCfg = ghostty_runtime_config_s()
        runtimeCfg.userdata = Unmanaged.passUnretained(self).toOpaque()
        runtimeCfg.supports_selection_clipboard = false
        runtimeCfg.wakeup_cb = ghostty_wakeup_callback
        runtimeCfg.action_cb = ghostty_action_callback
        runtimeCfg.read_clipboard_cb = ghostty_read_clipboard_callback
        runtimeCfg.confirm_read_clipboard_cb = ghostty_confirm_read_clipboard_callback
        runtimeCfg.write_clipboard_cb = ghostty_write_clipboard_callback
        runtimeCfg.close_surface_cb = ghostty_close_surface_callback

        if let cfg {
            self.app = ghostty_app_new(&runtimeCfg, cfg)
        }
    }

    // MARK: - Secure configuration helpers

    /// Loads MactermKit's explicit secure baseline configuration (`clipboard-read = ask`,
    /// `clipboard-write = ask`) into a Ghostty config object without reading user dotfiles.
    static func applySecureBaseConfig(to config: ghostty_config_t) {
        loadConfigLines(secureBaseConfigLines, into: config)
    }

    /// Writes `lines` to an exclusive `0o600` temporary file, loads it into `config`,
    /// and removes the temporary file immediately afterwards.
    static func loadConfigLines(_ lines: [String], into config: ghostty_config_t) {
        let contents = lines.joined(separator: "\n") + "\n"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactermkit-cfg-\(UUID().uuidString)")
            .appendingPathExtension("conf")
        let path = tempURL.path

        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            NSLog("MactermKit: failed to create temporary config file (errno=%d)", errno)
            return
        }
        defer {
            _ = unlink(path)
        }

        let writeSucceeded: Bool = contents.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            var remaining = bytes.count
            var offset = 0
            guard let base = bytes.baseAddress else { return true }
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
                remaining -= written
            }
            return true
        } ?? {
            let data = Data(contents.utf8)
            return data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return true }
                var remaining = rawBuf.count
                var offset = 0
                while remaining > 0 {
                    let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += written
                    remaining -= written
                }
                return true
            }
        }()

        _ = close(fd)
        guard writeSucceeded else {
            NSLog("MactermKit: failed to write temporary config file")
            return
        }

        ghostty_config_load_file(config, path)
    }

    // MARK: - Sanitization & URL Validation Helpers

    /// Strips ASCII control characters (`< 0x20`, `0x7F`) and Unicode bidi override /
    /// isolate controls (`U+202A...U+202E`, `U+2066...U+2069`, `U+200E`, `U+200F`, `U+061C`).
    nonisolated internal static func stripControlAndBidiScalars(_ string: String) -> String {
        String(string.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v < 0x20 || v == 0x7F { return false }
            if (0x202A...0x202E).contains(v) { return false }
            if (0x2066...0x2069).contains(v) { return false }
            if v == 0x200E || v == 0x200F || v == 0x061C { return false }
            return true
        })
    }

    /// Sanitizes untrusted display strings (e.g. program names or clipboard previews)
    /// for safe presentation in confirmation dialogs, stripping control/bidi characters
    /// and clamping to `maxLength` characters.
    nonisolated internal static func sanitizeDisplayText(_ string: String?, maxLength: Int) -> String? {
        guard let string else { return nil }
        // Collapse CR/LF/tab into spaces first so multi-line previews remain readable
        // before stripping remaining control and bidi scalars.
        let normalized = string
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let cleaned = stripControlAndBidiScalars(normalized)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > maxLength {
            return String(cleaned.prefix(maxLength)) + "…"
        }
        return cleaned
    }

    /// Validates and classifies a terminal `GHOSTTY_ACTION_OPEN_URL` target.
    nonisolated internal static func validateOpenURL(
        _ rawURL: String,
        kind: ghostty_action_open_url_kind_e
    ) -> OpenURLDecision {
        let cleaned = stripControlAndBidiScalars(rawURL)
        guard !cleaned.isEmpty,
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              url.user == nil,
              url.password == nil else {
            return .reject
        }

        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else {
                return .reject
            }
            return .openExternal(url, isOSC8: kind == GHOSTTY_ACTION_OPEN_URL_KIND_OSC8)

        case "mailto":
            return .openExternal(url, isOSC8: kind == GHOSTTY_ACTION_OPEN_URL_KIND_OSC8)

        case "file":
            // Only allow plain-text auto-detected URLs, never OSC 8 or unknown kinds.
            guard kind == GHOSTTY_ACTION_OPEN_URL_KIND_TEXT else {
                return .reject
            }
            // Reject remote SMB/UNC-style file hosts; only empty host or localhost is permitted.
            if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
                return .reject
            }
            guard !url.path.isEmpty else {
                return .reject
            }
            let ext = url.pathExtension.lowercased()
            if dangerousFileExtensions.contains(ext) {
                return .revealInFinder(url)
            }
            // Also reveal in Finder if any path component is a macOS executable/bundle
            // (e.g. a file inside Foo.app or Foo.workflow).
            let hasDangerousBundleComponent = url.pathComponents.contains { component in
                let lower = component.lowercased()
                return lower.hasSuffix(".app") || lower.hasSuffix(".workflow") || lower.hasSuffix(".scptd")
            }
            if hasDangerousBundleComponent {
                return .revealInFinder(url)
            }
            return .openLocalTextFile(url)

        default:
            return .reject
        }
    }

    /// Sets the color scheme (light or dark) across all surfaces of the Ghostty app.
    public func setColorScheme(isDark: Bool) {
        guard let app = app else { return }
        ghostty_app_set_color_scheme(app, isDark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
    }

    public func setPendingTick() {
        scheduleTick()
    }

    /// Coalesces multiple concurrent wakeups into a single pending `DispatchQueue.main.async` tick.
    /// Resets the pending flag *before* executing `appTick()` so wakeups arriving during `ghostty_app_tick`
    /// schedule one follow-up tick and are never dropped.
    nonisolated public func scheduleTick() {
        let shouldDispatch = tickPendingLock.withLock { isPending -> Bool in
            if isPending { return false }
            isPending = true
            return true
        }
        guard shouldDispatch else { return }

        let bitPattern = Int(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        DispatchQueue.main.async {
            guard let opaque = UnsafeMutableRawPointer(bitPattern: bitPattern) else { return }
            let runtime = Unmanaged<GhosttyRuntime>.fromOpaque(opaque).takeUnretainedValue()
            runtime.tickPendingLock.withLock { $0 = false }
            runtime.appTick()
        }
    }

    // MARK: - ABA-safe Surface View Registry

    nonisolated func allocateSurfaceToken() -> UInt64 {
        registryLock.withLock { state in
            let token = state.nextToken
            state.nextToken &+= 1
            if state.nextToken == 0 {
                state.nextToken = 1
            }
            return token
        }
    }

    func registerSurfaceView(_ view: GhosttySurfaceView, token: UInt64) {
        let weakRef = WeakSurfaceView(view)
        registryLock.withLock { state in
            state.viewsByToken[token] = weakRef
        }
    }

    nonisolated func unregisterSurfaceView(token: UInt64) {
        registryLock.withLock { state in
            state.viewsByToken.removeValue(forKey: token)
        }
        emittedChildExitLock.withLock { _ = $0.remove(token) }
    }

    nonisolated func recordShowChildExited(token: UInt64) {
        emittedChildExitLock.withLock { _ = $0.insert(token) }
    }

    nonisolated func shouldEmitCloseSurfaceChildExit(token: UInt64) -> Bool {
        emittedChildExitLock.withLock { !$0.contains(token) }
    }

    func surfaceView(forToken token: UInt64) -> GhosttySurfaceView? {
        let weakRef = registryLock.withLock { state in
            state.viewsByToken[token]
        }
        return weakRef?.value
    }

    public func appTick() {
        guard let app = app else { return }
        ghostty_app_tick(app)
    }

    // MARK: - Clipboard Handling

    func handleReadClipboard(
        surfaceToken: UInt64,
        stateAddress: Int,
        requestedMimes: [String],
        list: Bool
    ) {
        guard let statePtr = UnsafeMutableRawPointer(bitPattern: stateAddress) else { return }
        guard let surfaceView = surfaceView(forToken: surfaceToken),
              let surface = surfaceView.rawSurface else {
            return
        }

        let pasteboard = NSPasteboard.general
        var servedContents: [(mime: String, data: Data)] = []
        var servedMimes: Set<String> = []
        var totalServedBytes = 0

        for mime in requestedMimes {
            let item: (mime: String, data: Data)?
            if mime == "text/html" {
                if !servedMimes.contains("text/html"), let data = pasteboard.data(forType: .html) {
                    item = (mime: "text/html", data: data)
                } else {
                    item = nil
                }
            } else if mime == "text/plain" || mime.hasPrefix("text/") {
                if !servedMimes.contains("text/plain"), let text = getPasteboardString(), let data = text.data(using: .utf8) {
                    item = (mime: "text/plain", data: data)
                } else {
                    item = nil
                }
            } else if mime == "image/png" {
                if !servedMimes.contains("image/png"), let data = pasteboard.data(forType: .png) {
                    item = (mime: "image/png", data: data)
                } else {
                    item = nil
                }
            } else if mime == "image/tiff" {
                if !servedMimes.contains("image/tiff"), let data = pasteboard.data(forType: .tiff) {
                    item = (mime: "image/tiff", data: data)
                } else {
                    item = nil
                }
            } else {
                item = nil
            }

            if let item,
               item.data.count <= Self.maxClipboardReadBytes,
               totalServedBytes + item.data.count <= Self.maxClipboardReadBytes {
                servedContents.append(item)
                servedMimes.insert(item.mime)
                totalServedBytes += item.data.count
            }
        }

        var availableMimes: [String] = []
        if list, let types = pasteboard.types {
            let typeSet = Set(types)
            if typeSet.contains(.string) || typeSet.contains(.fileURL) || typeSet.contains(.URL) {
                availableMimes.append("text/plain")
            }
            if typeSet.contains(.html) {
                availableMimes.append("text/html")
            }
            if typeSet.contains(.png) {
                availableMimes.append("image/png")
            }
            if typeSet.contains(.tiff) {
                availableMimes.append("image/tiff")
            }
        }

        completeClipboardRequest(
            surface: surface,
            statePtr: statePtr,
            contents: servedContents,
            available: availableMimes,
            confirmed: false,
            remember: false
        )
    }

    func handleConfirmClipboardRequest(
        surfaceToken: UInt64,
        stateAddress: Int,
        requestKind: ghostty_clipboard_request_e,
        copiedContents: [(mime: String, data: Data)],
        copiedAvailable: [String],
        programName: String?
    ) {
        guard let statePtr = UnsafeMutableRawPointer(bitPattern: stateAddress) else { return }
        guard let initialView = surfaceView(forToken: surfaceToken),
              let initialSurface = initialView.rawSurface else {
            return
        }

        // Prevent modal alert stacking if flooded by rapid OSC 52 / Kitty requests.
        if isShowingClipboardAlert {
            ghostty_surface_deny_clipboard_request(initialSurface, statePtr)
            return
        }
        isShowingClipboardAlert = true
        defer { isShowingClipboardAlert = false }

        let safeProgramName = Self.sanitizeDisplayText(programName, maxLength: 64)
            ?? NSLocalizedString("A command-line program", bundle: .module, comment: "")

        let alert = NSAlert()
        switch requestKind {
        case GHOSTTY_CLIPBOARD_REQUEST_PASTE:
            alert.messageText = NSLocalizedString("Unsafe Paste Warning", bundle: .module, comment: "")
            alert.informativeText = NSLocalizedString(
                "The text you are pasting contains newlines or carriage returns that may execute commands immediately. Do you want to paste anyway?",
                bundle: .module,
                comment: ""
            )
            let pasteBtn = alert.addButton(withTitle: NSLocalizedString("Paste", bundle: .module, comment: ""))
            let cancelBtn = alert.addButton(withTitle: NSLocalizedString("Cancel", bundle: .module, comment: ""))
            pasteBtn.keyEquivalent = ""
            cancelBtn.keyEquivalent = "\r"

        case GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE, GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE:
            alert.messageText = NSLocalizedString("Clipboard Write Request", bundle: .module, comment: "")
            let preview = Self.clipboardWritePreview(from: copiedContents)
            if let preview {
                alert.informativeText = String(
                    format: NSLocalizedString("%@ is requesting to write to your clipboard.\n\n%@", bundle: .module, comment: ""),
                    safeProgramName,
                    preview
                )
            } else {
                alert.informativeText = String(
                    format: NSLocalizedString("%@ is requesting to write to your clipboard. Do you want to allow this?", bundle: .module, comment: ""),
                    safeProgramName
                )
            }
            let allowBtn = alert.addButton(withTitle: NSLocalizedString("Allow", bundle: .module, comment: ""))
            let denyBtn = alert.addButton(withTitle: NSLocalizedString("Deny", bundle: .module, comment: ""))
            allowBtn.keyEquivalent = ""
            denyBtn.keyEquivalent = "\r"

        case GHOSTTY_CLIPBOARD_REQUEST_LIST:
            alert.messageText = NSLocalizedString("Clipboard Access Request", bundle: .module, comment: "")
            alert.informativeText = String(
                format: NSLocalizedString("%@ is requesting to inspect the formats on your clipboard. Do you want to allow this?", bundle: .module, comment: ""),
                safeProgramName
            )
            let allowBtn = alert.addButton(withTitle: NSLocalizedString("Allow", bundle: .module, comment: ""))
            let denyBtn = alert.addButton(withTitle: NSLocalizedString("Deny", bundle: .module, comment: ""))
            allowBtn.keyEquivalent = ""
            denyBtn.keyEquivalent = "\r"

        default:
            alert.messageText = NSLocalizedString("Clipboard Access Request", bundle: .module, comment: "")
            alert.informativeText = String(
                format: NSLocalizedString("%@ is requesting to read your clipboard. Do you want to allow this?", bundle: .module, comment: ""),
                safeProgramName
            )
            let allowBtn = alert.addButton(withTitle: NSLocalizedString("Allow", bundle: .module, comment: ""))
            let denyBtn = alert.addButton(withTitle: NSLocalizedString("Deny", bundle: .module, comment: ""))
            allowBtn.keyEquivalent = ""
            denyBtn.keyEquivalent = "\r"
        }

        let response = alert.runModal()

        // CRITICAL UAF FIX: Re-lookup the live view by monotonic surfaceToken after the
        // nested modal run loop returns. If the surface was torn down during the modal,
        // never touch the freed ghostty_surface_t or fall back to activeSurface.
        guard let liveView = surfaceView(forToken: surfaceToken),
              let liveSurface = liveView.rawSurface else {
            return
        }

        if response == .alertFirstButtonReturn {
            completeClipboardRequest(
                surface: liveSurface,
                statePtr: statePtr,
                contents: copiedContents,
                available: copiedAvailable,
                confirmed: true,
                // Never silently grant persistent clipboard access across future requests.
                remember: false
            )
        } else {
            ghostty_surface_deny_clipboard_request(liveSurface, statePtr)
        }
    }

    func handleWriteClipboard(
        text: String?,
        htmlData: Data?,
        pngData: Data?,
        mimeTypes: [String],
        confirm: Bool
    ) {
        if confirm {
            if let handler = clipboardWriteConfirmationHandler {
                let handlerPayload = text ?? Self.clipboardWriteSummary(
                    text: text,
                    htmlData: htmlData,
                    pngData: pngData,
                    mimeTypes: mimeTypes
                )
                guard handler(handlerPayload) else { return }
            } else {
                // Reentrancy guard: auto-deny while another clipboard alert is already open.
                guard !isShowingClipboardAlert else { return }
                isShowingClipboardAlert = true
                defer { isShowingClipboardAlert = false }

                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Clipboard Write Request", comment: "")
                let summary = Self.clipboardWriteSummary(
                    text: text,
                    htmlData: htmlData,
                    pngData: pngData,
                    mimeTypes: mimeTypes
                )
                alert.informativeText = String(
                    format: NSLocalizedString("A terminal program is requesting to write to your clipboard.\n\n%@", comment: ""),
                    summary
                )
                let allowBtn = alert.addButton(withTitle: NSLocalizedString("Allow", comment: ""))
                let denyBtn = alert.addButton(withTitle: NSLocalizedString("Deny", comment: ""))
                allowBtn.keyEquivalent = ""
                denyBtn.keyEquivalent = "\r"

                guard alert.runModal() == .alertFirstButtonReturn else {
                    return
                }
            }
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let text {
            pasteboard.setString(text, forType: .string)
        }
        if let htmlData {
            pasteboard.setData(htmlData, forType: .html)
        }
        if let pngData {
            pasteboard.setData(pngData, forType: .png)
        }
    }

    private static func clipboardWritePreview(from contents: [(mime: String, data: Data)]) -> String? {
        guard !contents.isEmpty else { return nil }
        let mimes = contents.map { sanitizeDisplayText($0.mime, maxLength: 32) ?? "unknown" }
        var textPreview: String? = nil
        for item in contents {
            if item.mime == "text/plain" || item.mime.hasPrefix("text/plain;"),
               let str = String(data: item.data, encoding: .utf8) {
                textPreview = sanitizeDisplayText(str, maxLength: 200)
                break
            }
        }
        let typesLine = "Types: \(mimes.joined(separator: ", "))"
        if let textPreview {
            return "\(typesLine)\nPreview: \"\(textPreview)\""
        }
        return typesLine
    }

    private static func clipboardWriteSummary(
        text: String?,
        htmlData: Data?,
        pngData: Data?,
        mimeTypes: [String]
    ) -> String {
        let typesText = mimeTypes.isEmpty ? "unknown" : mimeTypes.joined(separator: ", ")
        if let preview = sanitizeDisplayText(text, maxLength: 200) {
            return "Types: \(typesText)\nPreview: \"\(preview)\""
        }
        if let htmlData {
            return "Types: \(typesText) (\(htmlData.count) bytes)"
        }
        if let pngData {
            return "Types: \(typesText) (\(pngData.count) bytes)"
        }
        return "Types: \(typesText)"
    }
}
