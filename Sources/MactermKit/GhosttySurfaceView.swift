import AppKit
import Foundation
import QuartzCore
import MactermKitCore

@MainActor
public class GhosttySurfaceView: NSView, @preconcurrency NSTextInputClient {
    public let runtime: GhosttyRuntime
    public let surfaceToken: UInt64
    public var isReadOnly: Bool = false
    public var menuBuilder: (@MainActor (GhosttySurfaceView, NSEvent) -> NSMenu?)?
    /// Optional keyboard interceptor invoked before Ghostty processes a keyDown event
    /// (skipped when read-only or composing IME preedit text). Return `true` to consume the event.
    public var keyEventInterceptor: (@MainActor (GhosttySurfaceView, NSEvent) -> Bool)?
    /// Optional notification fired after a keyDown event is forwarded to Ghostty.
    public var onKeyInputCommitted: (@MainActor (GhosttySurfaceView, NSEvent) -> Void)?
    /// Whether Ghostty has enabled secure input (e.g. during password entry).
    public private(set) var isSecureInput: Bool = false
    private nonisolated(unsafe) var surface: ghostty_surface_t? = nil
    private var surfaceConfig = GhosttySurfaceConfiguration()
    private var markedText: String? = nil
    private var markedSelectedRange: NSRange = NSRange(location: NSNotFound, length: 0)
    private var pendingLeadSurrogate: unichar? = nil
    private var accumulatedTexts: [String]? = nil
    private var interpretedCommandSelector: Selector? = nil
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    private var rightMouseForwardedToGhostty: Bool = false

    public var rawSurface: ghostty_surface_t? {
        surface
    }

    /// The root pid of the process running in this surface's PTY.
    /// Best-effort: returns nil before the child spawns or after it is cleaned up.
    /// Requires the patched MactermKitCore build (ghostty_surface_pid).
    @available(macOS 15.0, *)
    public var processID: pid_t? {
        guard let surface = rawSurface else { return nil }
        let pid = ghostty_surface_pid(surface)
        return pid > 0 ? pid_t(pid) : nil
    }

    /// The pid of the child process running in this surface's PTY, if available.
    /// Backward-compatible alias for `processID`.
    @available(macOS 15.0, *)
    public var ptyPID: pid_t? {
        processID
    }

    /// The PID of the current foreground process running in the terminal, if available.
    public var foregroundProcessID: pid_t? {
        guard let surface = rawSurface else { return nil }
        let pid = ghostty_surface_foreground_pid(surface)
        return pid > 0 ? pid_t(pid) : nil
    }

    /// The name of the TTY associated with this surface (e.g. "/dev/ttys001").
    public var ttyName: String? {
        guard let surface = rawSurface else { return nil }
        let str = ghostty_surface_tty_name(surface)
        defer { ghostty_string_free(str) }
        guard let ptr = str.ptr, str.len > 0 else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(str.len)), as: UTF8.self)
    }

    /// Whether this surface is currently marked as occluded.
    public private(set) var isOccluded: Bool = false

    /// Whether the surface is currently displaying the alternate screen buffer (e.g. vim, htop, less).
    public var isAltScreen: Bool {
        guard let surface = surface else { return false }
        return ghostty_surface_is_alt_screen(surface)
    }

    /// Current 0-based cursor position (column, row) within the active terminal area.
    public var cursorGridPosition: (column: Int, row: Int)? {
        guard let surface = surface else { return nil }
        var col: UInt32 = 0
        var row: UInt32 = 0
        guard ghostty_surface_cursor_pos(surface, &col, &row) else { return nil }
        return (Int(col), Int(row))
    }

    internal func applySecureInputState(_ enabled: Bool) {
        isSecureInput = enabled
    }

    /// Informs Ghostty whether the surface is occluded (hidden by other windows or off-screen).
    public func setOccluded(_ occluded: Bool) {
        isOccluded = occluded
        guard let surface = surface else { return }
        ghostty_surface_set_occlusion(surface, !occluded)
    }

    /// Sets the color scheme (light or dark) for this surface.
    public func setColorScheme(isDark: Bool) {
        guard let surface = surface else { return }
        ghostty_surface_set_color_scheme(surface, isDark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
    }

    func applyMouseShape(_ shape: ghostty_action_mouse_shape_e) {
        if let window {
            let loc = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            guard bounds.contains(loc) else { return }
        } else {
            return
        }
        let cursor: NSCursor
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_DEFAULT:
            cursor = .arrow
        case GHOSTTY_MOUSE_SHAPE_POINTER:
            cursor = .pointingHand
        case GHOSTTY_MOUSE_SHAPE_TEXT:
            cursor = .iBeam
        case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT:
            cursor = .iBeamCursorForVerticalLayout
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR:
            cursor = .crosshair
        case GHOSTTY_MOUSE_SHAPE_GRAB:
            cursor = .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING:
            cursor = .closedHand
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP:
            cursor = .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_COL_RESIZE, GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_E_RESIZE, GHOSTTY_MOUSE_SHAPE_W_RESIZE:
            cursor = .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_ROW_RESIZE, GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_N_RESIZE, GHOSTTY_MOUSE_SHAPE_S_RESIZE:
            cursor = .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_COPY:
            cursor = .dragCopy
        default:
            cursor = .arrow
        }
        cursor.set()
    }

    /// Invoked on the main thread when a terminal event specific to this surface occurs.
    public var onEvent: ((GhosttyTerminalEvent) -> Void)?

    private static let fallbackBackingScaleFactor: CGFloat = 2.0

    private static let terminalControlKeyCodes: Set<UInt16> = [
        51, 117,            // Delete, Forward Delete
        36, 76,             // Return, Enter
        53, 48,             // Escape, Tab
        123, 124, 125, 126, // Left, Right, Down, Up arrows
        115, 119, 116, 121, // Home, End, Page Up, Page Down
    ]

    public init(runtime: GhosttyRuntime = .shared, config: GhosttySurfaceConfiguration = GhosttySurfaceConfiguration()) {
        self.runtime = runtime
        self.surfaceToken = runtime.allocateSurfaceToken()
        self.surfaceConfig = config
        super.init(frame: .zero)
        // Do NOT set `wantsLayer = true` before `setupSurfaceIfPossible()`:
        // Ghostty's Metal renderer makes this NSView layer-hosting by setting
        // `view.layer` BEFORE setting `view.wantsLayer = true`.
        setAccessibilityRole(.textArea)
        registerForDraggedTypes([.fileURL, .URL, .string])
        setupSurfaceIfPossible()
    }

    public required init?(coder: NSCoder) {
        fatalError("GhosttySurfaceView must be created programmatically; init(coder:) is not supported")
    }

    /// Explicitly tears down the underlying Ghostty surface synchronously on the main actor.
    /// Safe to call multiple times; subsequent calls and `deinit` become no-ops for the surface.
    @MainActor
    public func tearDown() {
        resizeWork?.cancel()
        resizeWork = nil
        pendingDebouncedSize = .zero
        pendingLeadSurrogate = nil
        let surfaceToFree = surface
        surface = nil
        runtime.unregisterSurfaceView(token: surfaceToken)
        if let surfaceToFree {
            if runtime.activeSurface == surfaceToFree {
                runtime.activeSurface = nil
            }
            ghostty_surface_free(surfaceToFree)
        }
    }

    deinit {
        let surfaceToFree = surface
        let token = surfaceToken
        // Synchronously unregister before freeing or dispatching so no C callback
        // can ever resolve this dying view again (prevents UAF & ABA).
        runtime.unregisterSurfaceView(token: token)

        guard let surfaceToFree else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if runtime.activeSurface == surfaceToFree {
                    runtime.activeSurface = nil
                }
                ghostty_surface_free(surfaceToFree)
            }
        } else {
            let surfaceAddress = Int(bitPattern: surfaceToFree)
            DispatchQueue.main.async { [runtime] in
                guard let ptr = UnsafeMutableRawPointer(bitPattern: surfaceAddress) else { return }
                if runtime.activeSurface == ptr {
                    runtime.activeSurface = nil
                }
                ghostty_surface_free(ptr)
            }
        }
    }

    override public var acceptsFirstResponder: Bool { true }

    override public func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result, let surface = surface {
            ghostty_surface_set_focus(surface, true)
            runtime.activeSurface = surface
            runtime.onSurfaceFocused?()
        }
        return result
    }

    override public func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result, let surface = surface {
            ghostty_surface_set_focus(surface, false)
            if runtime.activeSurface == surface {
                runtime.activeSurface = nil
            }
            runtime.onSurfaceResigned?()
        }
        return result
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        updateContentScale()
        // First async pass: size may not be final yet (SwiftUI layout in-flight)
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.updateSurfaceSize()
            if window.firstResponder == nil || window.firstResponder === window {
                window.makeFirstResponder(self)
            }
        }
        // Second pass with a short delay: ensures the PTY receives the correct
        // TIOCSWINSZ *after* Auto Layout has fully resolved the view frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.updateSurfaceSize()
        }
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateSurfaceSize()
    }

    override public func layout() {
        super.layout()
        updateSurfaceSize()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentScale()
        updateSurfaceSize()
    }

    override public func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        resizeWork?.cancel()
        resizeWork = nil
        pendingDebouncedSize = .zero
        applySurfaceSizeNow()
    }

    override public func keyDown(with event: NSEvent) {
        if isReadOnly { return }
        guard let surface = surface else { return }

        let markedTextBefore = self.hasMarkedText()
        if !markedTextBefore, let interceptor = keyEventInterceptor, interceptor(self, event) {
            return
        }

        let hasControlModifiers = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control)
        let isControlKey = Self.terminalControlKeyCodes.contains(event.keyCode)

        // If not in preedit, and this is a control key or command/ctrl shortcut,
        // bypass interpretKeyEvents to prevent macOS text system from intercepting it.
        if !markedTextBefore && (isControlKey || hasControlModifiers) {
            sendDirectKey(event, to: surface)
            NSAccessibility.post(element: self, notification: .valueChanged)
            onKeyInputCommitted?(self, event)
            return
        }

        self.accumulatedTexts = []
        self.interpretedCommandSelector = nil

        self.interpretKeyEvents([event])

        let collected = self.accumulatedTexts
        self.accumulatedTexts = nil

        // Case 1: Preedit was active and has now been committed by IME
        if markedTextBefore, let collectedText = collected, !collectedText.isEmpty {
            for text in collectedText {
                sendCommittedText(text, to: surface)
            }
            NSAccessibility.post(element: self, notification: .valueChanged)
            onKeyInputCommitted?(self, event)
            return
        }

        // Case 2: Normal typing committed text through IME / text system
        if let collectedText = collected, !collectedText.isEmpty {
            for text in collectedText {
                sendKeyWithText(text, event: event, to: surface)
            }
            NSAccessibility.post(element: self, notification: .valueChanged)
            onKeyInputCommitted?(self, event)
            return
        }

        // Case 3: An interpreted command selector was triggered
        if self.interpretedCommandSelector != nil {
            self.interpretedCommandSelector = nil
            if !self.hasMarkedText() && !markedTextBefore {
                sendDirectKey(event, to: surface)
            }
            NSAccessibility.post(element: self, notification: .valueChanged)
            onKeyInputCommitted?(self, event)
            return
        }

        // Case 4: interpretKeyEvents produced no text and no command selector.
        // If we're not composing IME preedit text, send the key directly so it is never dropped!
        if !self.hasMarkedText() && !markedTextBefore {
            sendDirectKey(event, to: surface)
            onKeyInputCommitted?(self, event)
        }

        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    private func sendDirectKey(_ event: NSEvent, to surface: ghostty_surface_t) {
        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        var keyEvent = event.ghosttyKeyEvent(action)
        if let text = event.ghosttyCharacters {
            text.withCString { cString in
                keyEvent.text = cString
                ghostty_surface_key(surface, keyEvent)
            }
        } else {
            ghostty_surface_key(surface, keyEvent)
        }
    }

    private func sendKeyWithText(_ text: String, event: NSEvent, to surface: ghostty_surface_t) {
        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        var keyEvent = event.ghosttyKeyEvent(action)
        text.withCString { cString in
            keyEvent.text = cString
            ghostty_surface_key(surface, keyEvent)
        }
    }

    private func sendCommittedText(_ text: String, to surface: ghostty_surface_t) {
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = GHOSTTY_ACTION_PRESS
        keyEvent.keycode = 0
        keyEvent.text = nil
        keyEvent.composing = false
        keyEvent.mods = GHOSTTY_MODS_NONE
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.unshifted_codepoint = 0

        text.withCString { cString in
            keyEvent.text = cString
            ghostty_surface_key(surface, keyEvent)
        }
    }

    override public func doCommand(by selector: Selector) {
        self.interpretedCommandSelector = selector
    }

    override public func keyUp(with event: NSEvent) {
        if isReadOnly { return }
        guard let surface = surface else { return }
        let keyEvent = event.ghosttyKeyEvent(GHOSTTY_ACTION_RELEASE)
        ghostty_surface_key(surface, keyEvent)
    }

    /// Computes whether a `flagsChanged` event represents a press or release by comparing
    /// `currentFlags` against `previousFlags` for the changed modifier key.
    nonisolated internal static func modifierKeyAction(
        keyCode: UInt16,
        currentFlags: NSEvent.ModifierFlags,
        previousFlags: NSEvent.ModifierFlags
    ) -> ghostty_input_action_e {
        let currentRaw = currentFlags.rawValue
        let previousRaw = previousFlags.rawValue

        // Check device-specific L/R modifier bit first when available so simultaneous
        // left+right modifier presses/releases are tracked accurately.
        let deviceMask: UInt?
        let genericFlag: NSEvent.ModifierFlags?
        switch keyCode {
        case 56: // Left Shift
            deviceMask = UInt(NX_DEVICELSHIFTKEYMASK)
            genericFlag = .shift
        case 60: // Right Shift
            deviceMask = UInt(NX_DEVICERSHIFTKEYMASK)
            genericFlag = .shift
        case 59: // Left Control
            deviceMask = UInt(NX_DEVICELCTLKEYMASK)
            genericFlag = .control
        case 62: // Right Control
            deviceMask = UInt(NX_DEVICERCTLKEYMASK)
            genericFlag = .control
        case 58: // Left Option
            deviceMask = UInt(NX_DEVICELALTKEYMASK)
            genericFlag = .option
        case 61: // Right Option
            deviceMask = UInt(NX_DEVICERALTKEYMASK)
            genericFlag = .option
        case 55: // Left Command
            deviceMask = UInt(NX_DEVICELCMDKEYMASK)
            genericFlag = .command
        case 54: // Right Command
            deviceMask = UInt(NX_DEVICERCMDKEYMASK)
            genericFlag = .command
        case 57: // Caps Lock
            deviceMask = nil
            genericFlag = .capsLock
        case 63: // Fn
            deviceMask = nil
            genericFlag = .function
        default:
            deviceMask = nil
            genericFlag = nil
        }

        if let deviceMask, (currentRaw & deviceMask) != (previousRaw & deviceMask) {
            return (currentRaw & deviceMask) != 0 ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE
        }

        if let genericFlag, currentFlags.contains(genericFlag) != previousFlags.contains(genericFlag) {
            return currentFlags.contains(genericFlag) ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE
        }

        let tracked: NSEvent.ModifierFlags = [.shift, .control, .option, .command, .capsLock, .function]
        let added = currentFlags.intersection(tracked).subtracting(previousFlags.intersection(tracked))
        return added.isEmpty ? GHOSTTY_ACTION_RELEASE : GHOSTTY_ACTION_PRESS
    }

    override public func flagsChanged(with event: NSEvent) {
        let currentFlags = event.modifierFlags
        let action = Self.modifierKeyAction(
            keyCode: event.keyCode,
            currentFlags: currentFlags,
            previousFlags: lastModifierFlags
        )
        lastModifierFlags = currentFlags

        if isReadOnly { return }
        guard let surface = surface else { return }
        let keyEvent = event.ghosttyKeyEvent(action)
        ghostty_surface_key(surface, keyEvent)
    }

    // MARK: - Mouse events

    /// Forward the current mouse location to Ghostty. Ghostty's origin is top-left
    /// while AppKit's is bottom-left, so the Y axis is flipped (same convention as
    /// `scrollWheel`).
    private func sendMousePos(_ event: NSEvent) {
        guard let surface = surface else { return }
        if isReadOnly && ghostty_surface_mouse_captured(surface) {
            return
        }
        let loc = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, loc.x, bounds.height - loc.y, event.ghosttyMouseMods)
    }

    /// Forward a mouse button press/release to Ghostty. The position is sent first
    /// so the core resolves the click against the correct cell.
    private func sendMouseButton(_ state: ghostty_input_mouse_state_e,
                                 _ button: ghostty_input_mouse_button_e,
                                 with event: NSEvent) {
        guard let surface = surface else { return }
        if isReadOnly && ghostty_surface_mouse_captured(surface) {
            return
        }
        sendMousePos(event)
        _ = ghostty_surface_mouse_button(surface, state, button, event.ghosttyMouseMods)
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil))
    }

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouseButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, with: event)
    }

    override public func mouseDragged(with event: NSEvent) {
        sendMousePos(event)
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }

    override public func mouseUp(with event: NSEvent) {
        sendMouseButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, with: event)
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }

    override public func mouseEntered(with event: NSEvent) {
        sendMousePos(event)
    }

    override public func mouseMoved(with event: NSEvent) {
        sendMousePos(event)
    }

    override public func mouseExited(with event: NSEvent) {
        guard let surface = surface else { return }
        if NSEvent.pressedMouseButtons == 0 {
            ghostty_surface_mouse_pos(surface, -1, -1, event.ghosttyMouseMods)
        }
    }

    override public func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)

        // When the terminal app has captured mouse reporting (e.g. tmux, vim, htop)
        // and Shift is not held to override, forward right-click to Ghostty instead
        // of opening the context menu.
        let isShiftHeld = event.modifierFlags.contains(.shift)
        if let surface, ghostty_surface_mouse_captured(surface), !isShiftHeld {
            rightMouseForwardedToGhostty = true
            if !isReadOnly {
                sendMouseButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, with: event)
            }
            return
        }

        rightMouseForwardedToGhostty = false
        let targetMenu: NSMenu?
        if let custom = menuBuilder {
            targetMenu = custom(self, event)
        } else {
            targetMenu = self.menu(for: event)
        }

        if let targetMenu {
            NSMenu.popUpContextMenu(targetMenu, with: event, for: self)
        }
    }

    override public func rightMouseUp(with event: NSEvent) {
        if rightMouseForwardedToGhostty {
            rightMouseForwardedToGhostty = false
            if !isReadOnly {
                sendMouseButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, with: event)
            }
        }
    }

    override public func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()

        let copyItem = NSMenuItem(
            title: String(localized: "Copy"),
            action: #selector(copyAction(_:)),
            keyEquivalent: "c"
        )
        copyItem.target = self
        copyItem.isEnabled = selectedText != nil
        menu.addItem(copyItem)

        let searchItem = NSMenuItem(
            title: String(localized: "Search with Google"),
            action: #selector(searchWithGoogleAction(_:)),
            keyEquivalent: ""
        )
        searchItem.target = self
        searchItem.isEnabled = selectedText != nil
        menu.addItem(searchItem)

        let pasteItem = NSMenuItem(
            title: String(localized: "Paste"),
            action: #selector(pasteAction(_:)),
            keyEquivalent: "v"
        )
        pasteItem.target = self
        pasteItem.isEnabled = !isReadOnly
        menu.addItem(pasteItem)

        return menu
    }

    public func resetTerminal() {
        guard !isReadOnly, surface != nil else { return }
        _ = performBindingAction("reset")
    }

    public func writeText(_ text: String) {
        guard !isReadOnly, let surface = surface else { return }
        text.withCString { cStr in
            ghostty_surface_text(surface, cStr, UInt(text.utf8.count))
        }
    }

    /// Pastes text into the terminal using Ghostty's paste machinery
    /// (bracketed paste, Kitty paste mode, and paste safety protections).
    public func pasteText(_ text: String) {
        guard !isReadOnly, let surface = surface else { return }
        text.utf8CString.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { cStr in
                ghostty_surface_paste_text(surface, cStr, UInt(text.utf8.count))
            }
        }
    }

    nonisolated internal static func googleSearchURL(for query: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.google.com"
        components.path = "/search"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        // URLComponents leaves '+' unencoded in query items, but Google Search treats '+'
        // as a space under application/x-www-form-urlencoded.
        if let encodedQuery = components.percentEncodedQuery {
            components.percentEncodedQuery = encodedQuery.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url
    }

    @objc public func searchWithGoogleAction(_ sender: Any) {
        guard let selectedText = self.selectedText,
              let url = Self.googleSearchURL(for: selectedText) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    @objc public func copyAction(_ sender: Any) {
        guard let selectedText = self.selectedText else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(selectedText, forType: .string)
    }

    /// Escapes a filesystem path for safe pasting into a POSIX shell using single-quoting.
    /// Safe unquoted ASCII paths are returned unchanged; any other path is wrapped in `'...'`
    /// with embedded single quotes escaped as `'\''`.
    nonisolated public static func shellEscapePath(_ path: String) -> String {
        guard !path.isEmpty else { return "''" }

        let isSimpleSafePath = path.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x2F // /
                || v == 0x2E // .
                || v == 0x5F // _
                || v == 0x2D // -
                || v == 0x2B // +
                || v == 0x40 // @
                || v == 0x3A // :
        }
        if isSimpleSafePath {
            return path
        }

        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    @objc public func pasteAction(_ sender: Any) {
        guard !isReadOnly else { return }
        let pasteboard = NSPasteboard.general
        if let text = pasteboard.string(forType: .string) {
            pasteText(text)
        } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
            let pathString = urls.map {
                Self.shellEscapePath($0.isFileURL ? $0.path : $0.absoluteString)
            }.joined(separator: " ")
            pasteText(pathString)
        }
    }

    // MARK: - Drag and Drop (NSDraggingDestination)

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if isReadOnly { return [] }
        let pboard = sender.draggingPasteboard
        if pboard.availableType(from: [.fileURL, .string, .URL]) != nil {
            return .copy
        }
        return []
    }

    override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if isReadOnly { return [] }
        let pboard = sender.draggingPasteboard
        if pboard.availableType(from: [.fileURL, .string, .URL]) != nil {
            return .copy
        }
        return []
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if isReadOnly { return false }
        let pboard = sender.draggingPasteboard
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
            let pathString = urls.map {
                Self.shellEscapePath($0.isFileURL ? $0.path : $0.absoluteString)
            }.joined(separator: " ")
            pasteText(pathString)
            return true
        } else if let str = pboard.string(forType: .string), !str.isEmpty {
            pasteText(str)
            return true
        }
        return false
    }

    override public func otherMouseDown(with event: NSEvent) {
        sendMouseButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE, with: event)
    }

    override public func otherMouseUp(with event: NSEvent) {
        sendMouseButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE, with: event)
    }

    /// Encodes `ghostty_input_scroll_mods_t` matching Ghostty's `input.mouse.ScrollMods`
    /// packed struct (`bit 0 = precision`, `bits 1..3 = Momentum` enum `0...6`).
    nonisolated internal static func encodeScrollMods(
        hasPreciseScrollingDeltas: Bool,
        momentumPhase: NSEvent.Phase
    ) -> Int32 {
        var scrollMods: Int32 = 0
        if hasPreciseScrollingDeltas {
            scrollMods |= 0b0000_0001
        }

        let momentum: Int32
        switch momentumPhase {
        case .began:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_BEGAN.rawValue)
        case .stationary:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_STATIONARY.rawValue)
        case .changed:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_CHANGED.rawValue)
        case .ended:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_ENDED.rawValue)
        case .cancelled:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_CANCELLED.rawValue)
        case .mayBegin:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN.rawValue)
        default:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_NONE.rawValue)
        }
        scrollMods |= (momentum & 0b0000_0111) << 1
        return scrollMods
    }

    override public func scrollWheel(with event: NSEvent) {
        guard let surface = surface else { return }
        if isReadOnly && ghostty_surface_mouse_captured(surface) {
            return
        }

        // First tell Ghostty where the mouse is so it can resolve the correct surface
        let loc = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, loc.x, bounds.height - loc.y, event.ghosttyMouseMods)

        // Reduce tiny jitter during .mayBegin to better match NSScrollView feel
        if event.phase == .mayBegin {
            let threshold: CGFloat = 0.5
            if abs(event.scrollingDeltaX) < threshold && abs(event.scrollingDeltaY) < threshold {
                return
            }
        }

        let isPrecise = event.hasPreciseScrollingDeltas
        let scrollMods = Self.encodeScrollMods(
            hasPreciseScrollingDeltas: isPrecise,
            momentumPhase: event.momentumPhase
        )

        // macOS scrollingDeltaY is already adjusted for the "Natural Scrolling"
        // preference, so pass it directly. Ghostty's Y axis is positive-up
        // (same convention as macOS), so no negation needed.
        let deltaX = event.scrollingDeltaX
        let deltaY: CGFloat
        if isPrecise {
            deltaY = event.scrollingDeltaY
        } else {
            let lineScale: CGFloat = 10.0
            deltaY = (event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.deltaY) * lineScale
        }

        ghostty_surface_mouse_scroll(surface,
                                     deltaX,
                                     deltaY,
                                     scrollMods)
    }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    private func setupSurfaceIfPossible() {
        guard let app = runtime.app else { return }
        var config = ghostty_surface_config_new()

        // Store the monotonic surface token (never a raw object pointer) as userdata
        // to eliminate pointer-reuse ABA and dangling-pointer UAF in C callbacks.
        config.userdata = UnsafeMutableRawPointer(bitPattern: UInt(surfaceToken))
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(
            nsview: Unmanaged.passUnretained(self).toOpaque()
        ))
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? Self.fallbackBackingScaleFactor
        config.scale_factor = Double(scale)
        config.font_size = surfaceConfig.fontSize > 0 ? max(10.0, surfaceConfig.fontSize) : 0
        config.wait_after_command = surfaceConfig.waitAfterCommand
        config.context = surfaceConfig.context

        let workingDirectory = surfaceConfig.workingDirectory
        let command = surfaceConfig.command
        let initialInput = surfaceConfig.initialInput

        var envVars = surfaceConfig.environmentVariables.map { key, value in
            ghostty_env_var_s(key: strdup(key), value: strdup(value))
        }

        // Bind the three optional C strings (each valid only within its closure)
        // then create the surface. This collapses the previous 8-way branch into
        // a single nested binding that scales with the optionals.
        Self.withOptionalCString(workingDirectory) { wd in
            Self.withOptionalCString(command) { cmd in
                Self.withOptionalCString(initialInput) { input in
                    if let wd { config.working_directory = wd }
                    if let cmd { config.command = cmd }
                    if let input { config.initial_input = input }
                    envVars.withUnsafeMutableBufferPointer { buffer in
                        config.env_vars = buffer.baseAddress
                        config.env_var_count = buffer.count
                        self.surface = ghostty_surface_new(app, &config)
                    }
                }
            }
        }

        for env in envVars {
            if let key = env.key { free(UnsafeMutableRawPointer(mutating: key)) }
            if let value = env.value { free(UnsafeMutableRawPointer(mutating: value)) }
        }

        // Register for cross-thread C callbacks only once a surface exists.
        if surface != nil {
            runtime.registerSurfaceView(self, token: surfaceToken)
        }
    }

    /// Invokes `body` with a C string pointer for `string`, or `nil` when the
    /// string is absent. The pointer is valid only for the duration of `body`.
    private static func withOptionalCString(
        _ string: String?,
        _ body: (UnsafePointer<CChar>?) -> Void
    ) {
        if let string {
            string.withCString { body($0) }
        } else {
            body(nil)
        }
    }

    private func updateContentScale() {
        guard window != nil, let surface = surface else { return }
        let unitBacking = convertToBacking(NSSize(width: 1, height: 1))
        guard unitBacking.width > 0, unitBacking.height > 0 else { return }
        ghostty_surface_set_content_scale(surface, unitBacking.width, unitBacking.height)
    }

    internal enum ResizeDispatchStrategy: Equatable {
        case none
        case throttle
        case debounce
    }

    nonisolated internal static func resizeDispatchStrategy(
        targetSize: CGSize,
        lastReportedSize: CGSize,
        inLiveResize: Bool
    ) -> ResizeDispatchStrategy {
        guard targetSize.width > 0, targetSize.height > 0 else { return .none }
        guard targetSize != lastReportedSize else { return .none }
        return inLiveResize ? .throttle : .debounce
    }

    private var lastReportedSize: CGSize = .zero
    private var lastResizeDispatchTime: CFTimeInterval = 0
    private var resizeWork: DispatchWorkItem?
    private var pendingDebouncedSize: CGSize = .zero
    private static let liveResizeThrottleInterval: CFTimeInterval = 0.03
    private static let animatedResizeDebounceInterval: CFTimeInterval = 0.08

    private func applySurfaceSizeNow() {
        guard window != nil, let surface = surface else { return }
        let size = convertToBacking(bounds.size)
        guard size.width > 0, size.height > 0 else { return }
        guard size != lastReportedSize else { return }
        lastReportedSize = size
        pendingDebouncedSize = .zero
        lastResizeDispatchTime = CACurrentMediaTime()
        ghostty_surface_set_size(surface, UInt32(size.width), UInt32(size.height))
    }

    private func updateSurfaceSize() {
        guard let window = self.window, surface != nil else { return }
        let size = convertToBacking(bounds.size)
        let inLiveResize = window.inLiveResize

        switch Self.resizeDispatchStrategy(
            targetSize: size,
            lastReportedSize: lastReportedSize,
            inLiveResize: inLiveResize
        ) {
        case .none:
            if size == lastReportedSize {
                resizeWork?.cancel()
                resizeWork = nil
                pendingDebouncedSize = .zero
            }
            return

        case .throttle:
            pendingDebouncedSize = .zero
            let now = CACurrentMediaTime()
            let elapsed = now - lastResizeDispatchTime
            if elapsed >= Self.liveResizeThrottleInterval {
                resizeWork?.cancel()
                resizeWork = nil
                applySurfaceSizeNow()
                return
            }
            guard resizeWork == nil else { return }
            let remaining = max(0.005, Self.liveResizeThrottleInterval - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.resizeWork = nil
                self.applySurfaceSizeNow()
            }
            resizeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)

        case .debounce:
            // Coalesce SwiftUI sidebar/.inspector() animations into a single SIGWINCH
            // once the layout settles; skip rescheduling if the target size is identical.
            if resizeWork != nil, pendingDebouncedSize == size {
                return
            }
            resizeWork?.cancel()
            pendingDebouncedSize = size
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.resizeWork = nil
                self.pendingDebouncedSize = .zero
                self.applySurfaceSizeNow()
            }
            resizeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.animatedResizeDebounceInterval, execute: work)
        }
    }

    /// Strips line breaks (`\r`, `\n`) and NUL (`\0`) from Ghostty config values to
    /// prevent config directive injection (e.g. `"#000000\ncommand = evil"`).
    nonisolated internal static func sanitizeConfigValue(_ value: String) -> String {
        String(value.unicodeScalars.filter { scalar in
            scalar.value != 0x0A && scalar.value != 0x0D && scalar.value != 0x00
        })
    }
}

public struct GhosttySurfaceConfiguration: Sendable {
    public var fontSize: Float = 0
    public var workingDirectory: String?
    public var command: String?
    public var environmentVariables: [String: String] = [:]
    public var initialInput: String?
    public var waitAfterCommand: Bool = false
    public var context: ghostty_surface_context_e = GHOSTTY_SURFACE_CONTEXT_WINDOW

    public init(
        fontSize: Float = 0,
        workingDirectory: String? = nil,
        command: String? = nil,
        environmentVariables: [String: String] = [:],
        initialInput: String? = nil,
        waitAfterCommand: Bool = false,
        context: ghostty_surface_context_e = GHOSTTY_SURFACE_CONTEXT_WINDOW
    ) {
        self.fontSize = fontSize
        self.workingDirectory = workingDirectory
        self.command = command
        self.environmentVariables = environmentVariables
        self.initialInput = initialInput
        self.waitAfterCommand = waitAfterCommand
        self.context = context
    }
}

// MARK: - NSTextInputClient Implementation
extension GhosttySurfaceView {
    nonisolated internal static func decodeUTF16Input(
        _ nsString: NSString,
        pendingLeadSurrogate: inout unichar?
    ) -> String {
        let len = nsString.length
        var units: [unichar] = []
        units.reserveCapacity(len + (pendingLeadSurrogate != nil ? 1 : 0))

        for i in 0..<len {
            let unit = nsString.character(at: i)
            if UTF16.isLeadSurrogate(unit) {
                pendingLeadSurrogate = unit
            } else if UTF16.isTrailSurrogate(unit) {
                if let lead = pendingLeadSurrogate {
                    pendingLeadSurrogate = nil
                    units.append(lead)
                    units.append(unit)
                }
            } else {
                pendingLeadSurrogate = nil
                units.append(unit)
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        if isReadOnly { return }
        guard let surface = surface else { return }
        let rawNSString: NSString
        if let nsStr = string as? NSString {
            rawNSString = nsStr
        } else if let attrStr = string as? NSAttributedString {
            rawNSString = attrStr.string as NSString
        } else {
            return
        }

        self.markedText = nil
        self.markedSelectedRange = NSRange(location: NSNotFound, length: 0)
        ghostty_surface_preedit(surface, nil, 0)

        let text = Self.decodeUTF16Input(rawNSString, pendingLeadSurrogate: &pendingLeadSurrogate)
        guard !text.isEmpty else { return }

        if accumulatedTexts != nil {
            accumulatedTexts?.append(text)
        } else {
            sendCommittedText(text, to: surface)
        }
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    public func setMarkedText(_ markedText: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if isReadOnly {
            unmarkText()
            return
        }
        guard let surface = surface else { return }
        let text: String
        if let attrStr = markedText as? NSAttributedString {
            text = attrStr.string
        } else if let str = markedText as? String {
            text = str
        } else {
            return
        }

        if text.isEmpty {
            self.unmarkText()
            return
        }

        self.markedText = text
        let utf16Length = text.utf16.count
        if selectedRange.location == NSNotFound {
            self.markedSelectedRange = NSRange(location: utf16Length, length: 0)
        } else {
            let clampedLocation = min(max(0, selectedRange.location), utf16Length)
            let clampedLength = min(max(0, selectedRange.length), utf16Length - clampedLocation)
            self.markedSelectedRange = NSRange(location: clampedLocation, length: clampedLength)
        }

        text.withCString { cStr in
            ghostty_surface_preedit(surface, cStr, UInt(text.utf8.count))
        }
    }

    public func unmarkText() {
        self.markedText = nil
        self.markedSelectedRange = NSRange(location: NSNotFound, length: 0)
        self.pendingLeadSurrogate = nil
        guard let surface = surface else { return }
        ghostty_surface_preedit(surface, nil, 0)
    }

    public func hasMarkedText() -> Bool {
        return markedText != nil
    }

    public func markedRange() -> NSRange {
        if let text = markedText {
            return NSRange(location: 0, length: text.utf16.count)
        }
        return NSRange(location: NSNotFound, length: 0)
    }

    public var selectedText: String? {
        guard let surface = surface else { return nil }
        guard ghostty_surface_has_selection(surface) else { return nil }
        var textStruct = ghostty_text_s()
        if ghostty_surface_read_selection(surface, &textStruct) {
            defer {
                ghostty_surface_free_text(surface, &textStruct)
            }
            if let textPtr = textStruct.text {
                return String(decoding: UnsafeRawBufferPointer(start: textPtr, count: Int(textStruct.text_len)), as: UTF8.self)
            }
        }
        return nil
    }

    nonisolated internal static func tailLines(of fullText: String, maxLines: Int) -> String? {
        guard maxLines > 0 else { return nil }
        let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Scan UTF-8 LF (0x0A) bytes rather than Swift Characters so CRLF ("\r\n")
        // sequences emitted by Ghostty's VT formatter are counted as line breaks.
        let utf8 = fullText.utf8
        var newlineCount = 0
        var idx = utf8.endIndex
        while idx > utf8.startIndex {
            idx = utf8.index(before: idx)
            if utf8[idx] == 0x0A {
                newlineCount += 1
                if newlineCount == maxLines {
                    let start = utf8.index(after: idx)
                    return String(fullText[start...])
                }
            }
        }
        return fullText
    }

    private func readFullContent(vt: Bool, maxLines: Int) -> String? {
        guard maxLines > 0, let surface = surface else { return nil }

        let topLeft = ghostty_point_s(
            tag: GHOSTTY_POINT_SCREEN,
            coord: GHOSTTY_POINT_COORD_TOP_LEFT,
            x: 0,
            y: 0
        )
        let bottomRight = ghostty_point_s(
            tag: GHOSTTY_POINT_SCREEN,
            coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
            x: 0,
            y: 0
        )
        let selection = ghostty_selection_s(
            top_left: topLeft,
            bottom_right: bottomRight,
            rectangle: false
        )

        var textStruct = ghostty_text_s()
        let ok = vt
            ? ghostty_surface_read_vt_text(surface, selection, &textStruct)
            : ghostty_surface_read_text(surface, selection, &textStruct)
        guard ok else { return nil }
        defer {
            ghostty_surface_free_text(surface, &textStruct)
        }

        guard let textPtr = textStruct.text else { return nil }
        let rawBytes = UnsafeRawBufferPointer(start: textPtr, count: Int(textStruct.text_len))
        let fullText = String(decoding: rawBytes, as: UTF8.self)
        return Self.tailLines(of: fullText, maxLines: maxLines)
    }

    /// Reads the entire scrollback buffer and active screen content as plain text.
    public func readFullText(maxLines: Int = 10000) -> String? {
        readFullContent(vt: false, maxLines: maxLines)
    }

    /// Reads the entire scrollback buffer and active screen content with VT formatting (ANSI SGR escape sequences).
    public func readFullVTText(maxLines: Int = 10000) -> String? {
        readFullContent(vt: true, maxLines: maxLines)
    }

    /// Reads the text of a specific 0-based row in the active terminal area.
    public func readActiveLineText(row: Int) -> String? {
        guard row >= 0, let surface = surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, row < Int(size.rows) else { return nil }
        let maxCol = UInt32(size.columns - 1)
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: UInt32(row)),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_EXACT, x: maxCol, y: UInt32(row)),
            rectangle: false
        )
        var textStruct = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &textStruct) else { return nil }
        defer { ghostty_surface_free_text(surface, &textStruct) }
        guard let textPtr = textStruct.text else { return "" }
        let rawBytes = UnsafeRawBufferPointer(start: textPtr, count: Int(textStruct.text_len))
        return String(decoding: rawBytes, as: UTF8.self)
    }

    /// Reads the active terminal line currently containing the cursor, along with its 0-based column.
    public func readCursorLineText() -> (line: String, cursorColumn: Int)? {
        guard let pos = cursorGridPosition,
              let line = readActiveLineText(row: pos.row) else {
            return nil
        }
        return (line, pos.column)
    }

    /// Returns the live terminal cursor rect in this view's AppKit coordinates (origin at bottom-left).
    public func cursorRectInView() -> NSRect? {
        guard let surface = surface else { return nil }
        var x: Double = 0
        var y: Double = 0
        var w: Double = 0
        var h: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let logicalW = CGFloat(w)
        let logicalH = max(CGFloat(h), CGFloat(surfaceConfig.fontSize > 0 ? surfaceConfig.fontSize : 14))
        let logicalX = CGFloat(x)
        let logicalY = bounds.height - CGFloat(y)
        return NSRect(x: logicalX, y: logicalY, width: logicalW, height: logicalH)
    }

    /// Returns the live terminal cursor rect in macOS screen coordinates.
    public func cursorRectInScreen() -> NSRect? {
        guard let rectInView = cursorRectInView() else { return nil }
        let rectInWindow = self.convert(rectInView, to: nil)
        return self.window?.convertToScreen(rectInWindow) ?? rectInWindow
    }

    /// Executes a Ghostty binding action by its string name (e.g. "clear_screen", "reset").
    @discardableResult
    public func performBindingAction(_ action: String) -> Bool {
        guard let surface = surface else { return false }
        return action.withCString { cStr in
            ghostty_surface_binding_action(surface, cStr, UInt(action.utf8.count))
        }
    }

    /// Clears the terminal screen and its scrollback buffer immediately.
    public func clearScreen() {
        _ = performBindingAction("clear_screen")
    }

    public func selectedRange() -> NSRange {
        if hasMarkedText() {
            if markedSelectedRange.location != NSNotFound {
                return markedSelectedRange
            }
            return NSRange(location: markedText?.utf16.count ?? 0, length: 0)
        }
        if let selectedText = self.selectedText {
            return NSRange(location: 0, length: selectedText.utf16.count)
        }
        return NSRange(location: NSNotFound, length: 0)
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        return []
    }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let sourceText: String? = hasMarkedText() ? markedText : self.selectedText
        guard let sourceText else { return nil }
        let nsStr = sourceText as NSString
        let fullRange = NSRange(location: 0, length: nsStr.length)
        let safeRange = NSIntersectionRange(range, fullRange)
        guard safeRange.location != NSNotFound, safeRange.length > 0 else { return nil }

        // Expand to composed character sequence boundaries so UTF-16 surrogate pairs
        // (e.g. emoji or CJK Extension B) are never split.
        let composedRange = nsStr.rangeOfComposedCharacterSequences(for: safeRange)
        actualRange?.pointee = composedRange
        return NSAttributedString(string: nsStr.substring(with: composedRange))
    }

    public func characterIndex(for point: NSPoint) -> Int {
        return NSNotFound
    }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface = surface else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return .zero
        }

        // When composing IME preedit text, always prioritize the live IME cursor point
        // over any existing selection so the candidate window tracks the cursor.
        if !hasMarkedText(), ghostty_surface_has_selection(surface) {
            var textStruct = ghostty_text_s()
            if ghostty_surface_read_selection(surface, &textStruct) {
                defer {
                    ghostty_surface_free_text(surface, &textStruct)
                }
                if textStruct.tl_px_x >= 0, textStruct.tl_px_y >= 0 {
                    let selectionLength: Int
                    if let textPtr = textStruct.text {
                        let str = String(decoding: UnsafeRawBufferPointer(start: textPtr, count: Int(textStruct.text_len)), as: UTF8.self)
                        selectionLength = str.utf16.count
                    } else {
                        selectionLength = 0
                    }
                    let fullSelectionRange = NSRange(location: 0, length: selectionLength)
                    let resolvedRange = range.location == NSNotFound
                        ? fullSelectionRange
                        : NSIntersectionRange(range, fullSelectionRange)
                    actualRange?.pointee = resolvedRange

                    let textHeight = CGFloat(surfaceConfig.fontSize > 0 ? surfaceConfig.fontSize : 14)
                    let logicalX = CGFloat(textStruct.tl_px_x)
                    let logicalY = bounds.height - CGFloat(textStruct.tl_px_y)

                    let rectInView = NSRect(x: logicalX, y: logicalY, width: 100, height: textHeight)
                    let rectInWindow = self.convert(rectInView, to: nil)
                    return self.window?.convertToScreen(rectInWindow) ?? rectInWindow
                }
            }
        }

        // IME cursor point (already in view logical points, y-down from top of viewport).
        var x: Double = 0
        var y: Double = 0
        var w: Double = 0
        var h: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)

        if hasMarkedText() {
            let fullMarked = markedRange()
            actualRange?.pointee = range.location == NSNotFound
                ? fullMarked
                : NSIntersectionRange(range, fullMarked)
        } else {
            actualRange?.pointee = NSRange(location: 0, length: 0)
        }

        let logicalW = CGFloat(w)
        let logicalH = max(CGFloat(h), CGFloat(surfaceConfig.fontSize > 0 ? surfaceConfig.fontSize : 14))
        let logicalX = CGFloat(x)
        // `ghostty_surface_ime_point` returns `y` at the bottom of the cursor cell (y-down).
        let logicalY = bounds.height - CGFloat(y)

        let rectInView = NSRect(x: logicalX, y: logicalY, width: logicalW, height: logicalH)
        let rectInWindow = self.convert(rectInView, to: nil)
        return self.window?.convertToScreen(rectInWindow) ?? rectInWindow
    }
}
