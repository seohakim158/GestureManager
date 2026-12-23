import Cocoa
import Foundation
import SwiftUI
import Combine

/// Temporary diagnostic trace, enabled by the existence of a marker file.
/// Remove together with the marker once the workspace-picker flicker is fixed.
enum GMTrace {
    static let markerPath = "/private/var/folders/hn/kj4796xx3d59f1kx_rkpm9x80000gn/T/opencode/gm-trace-on"
    static let logPath = "/private/var/folders/hn/kj4796xx3d59f1kx_rkpm9x80000gn/T/opencode/gm-trace.log"
    private static let queue = DispatchQueue(label: "gm.trace")

    static func log(_ message: @autoclosure () -> String) {
        guard FileManager.default.fileExists(atPath: markerPath) else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let line = "\(formatter.string(from: Date())) \(message())\n"
        queue.async {
            if let handle = FileHandle(forWritingAtPath: logPath) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? line.write(toFile: logPath, atomically: true, encoding: .utf8)
            }
        }
    }
}

enum DirectionSwipe {
    case next
    case prev

    var value: String {
        switch self {
        case .next: return "next"
        case .prev: return "prev"
        }
    }
}

enum PreviewError: Error {
    case ExecutionError(String)
}

struct AeroWindow {
    let windowID: String
    let appName: String
    let windowTitle: String
    /// Workspace the window lives on, used to group the app switcher.
    var workspace: String = ""
    /// Rift identifies windows by pid + index; only set when Rift is the active WM.
    var riftWindowID: String? = nil
}

/// Display and navigation order for workspaces: numbers first (1, 2, ... 9),
/// then letters (A ... Z, case-insensitive), then anything else last.
enum WorkspaceOrder {
    static func sorted(_ names: [String]) -> [String] {
        names.sorted { lhs, rhs in
            let lhsRank = rank(lhs)
            let rhsRank = rank(rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }

            switch lhsRank {
            case 0:
                return (Int(lhs) ?? 0) < (Int(rhs) ?? 0)
            case 1:
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            default:
                return lhs < rhs
            }
        }
    }

    private static func rank(_ name: String) -> Int {
        if Int(name) != nil { return 0 }
        if let first = name.first, first.isLetter { return 1 }
        return 2
    }
}

enum WindowManagerKind: String, CaseIterable, Identifiable {
    case aerospace
    case rift

    static let defaultsKey = "windowManagerKind"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .aerospace: return "AeroSpace"
        case .rift: return "Rift"
        }
    }

    /// The window manager selected in the menu bar, falling back to AeroSpace.
    static var current: WindowManagerKind {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let saved = WindowManagerKind(rawValue: raw) else { return .aerospace }
        return saved
    }

    /// Persists an initial choice on first launch: Rift if it is running, AeroSpace otherwise.
    static func resolveInitialChoiceIfNeeded() {
        guard UserDefaults.standard.string(forKey: defaultsKey) == nil else { return }
        let detected: WindowManagerKind = isProcessRunning("rift") ? .rift : .aerospace
        UserDefaults.standard.set(detected.rawValue, forKey: defaultsKey)
    }

    private static func isProcessRunning(_ name: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-x", name]
        task.standardOutput = Pipe()
        task.standardError = Pipe()
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }
}

private struct RiftWindowID: Decodable {
    let idx: Int
    let pid: Int
}

private struct RiftWindowInfo: Decodable {
    let appName: String
    let title: String
    let windowServerID: Int?
    let isFocused: Bool
    let id: RiftWindowID

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case title
        case windowServerID = "window_server_id"
        case isFocused = "is_focused"
        case id
    }
}

private struct RiftWorkspaceInfo: Decodable {
    let index: Int
    let name: String
    let isActive: Bool
    let isFocused: Bool
    let windowCount: Int
    let windows: [RiftWindowInfo]

    enum CodingKeys: String, CodingKey {
        case index, name, windows
        case isActive = "is_active"
        case isFocused = "is_focused"
        case windowCount = "window_count"
    }
}

@MainActor
class PreviewManager: ObservableObject {

    private enum FingerDirection {
        case left; case right; case up; case down
    }

    @Published var workspaceApps: [String: [String]] = [:]
    @Published var openWindows: [AeroWindow] = []
    @Published var showPreview = false
    @Published var selectedWorkspace: String = ""
    @Published var selectedWindowID: String = ""
    @Published var windowSwitcherMode = false

    var onShowPreview: (() -> Void)?
    var onHidePreview: (() -> Void)?

    private var eventTap: CFMachPort? = nil
    private var accDisY: Float = 0
    private var accDisX: Float = 0
    private var prevTouchPositions: [String: NSPoint] = [:]
    private var gestureInProgress = false
    private var verticalLocked = false
    private var gestureStartTime: Date?
    private var previewThresholdMs: Double = 100.0
    private var navigationMode = false
    private var ignoreNextDown = false
    private var gestureActionTriggered = false
    /// True once the current 3-finger gesture did something macOS must not
    /// also react to (a workspace switch); the rest of the gesture is
    /// swallowed so it can't be read as a double tap (Accessibility zoom).
    private var swallowGestureEvents = false
    private var lastNavigatedDate: Date = Date()
    private var dynamicFingerCount = 3
    private var cursorLockPosition: NSPoint? = nil
    private var lastTapReleaseTime: Date? = nil
    /// Movement of the last finished gesture. A new 3-finger drag right after a
    /// near-motionless tap is that tap's follow-through; one right after a real
    /// swipe is the user swiping again (quick back-and-forth), so it must run.
    private var lastGestureMovement: Float = 0
    private var isTapDragBypassActive = false
    /// The trackpad alternates real touch events with "all touches gone"
    /// events while fingers stay down, so a gesture only ends once the stream
    /// stays quiet for a moment instead of on the first empty event.
    private var pendingGestureEnd: DispatchWorkItem?
    /// When the last touch event arrived; gesture duration is measured against
    /// this, not against the (debounced) moment handleGestureEnd runs - a short
    /// swipe must stay short or the quick back-and-forth is skipped.
    private var gestureEndTimestamp: Date?
    private let gestureEndDebounce: TimeInterval = 0.06
    /// When the preview last closed; gesture "action" switches are ignored for a
    /// short grace period so swipe momentum right after the picker closes can't
    /// switch the workspace back.
    private var previewClosedAt: Date?
    private let postPreviewGrace: TimeInterval = 0.35
    private var isInPostPreviewGrace: Bool {
        guard let previewClosedAt else { return false }
        return Date().timeIntervalSince(previewClosedAt) < postPreviewGrace
    }
    /// Pace of the switchers' selection movement, shared by the app switcher
    /// and the workspace picker so both move at the same speed: a step needs
    /// this much finger travel and steps are this far apart.
    private let navigationStride: Float = 0.12
    private let navigationCooldown: TimeInterval = 0.10
    // MARK: Workspace picker state
    // A picker session is one record: created when the picker opens, resolved
    // exactly once (commit or cancel). Everything else only reads it, so no
    // stale flag can re-trigger a switch afterwards.
    private enum PickerTrigger {
        case fjChord
        case gesture

        var isModifierDriven: Bool { self != .gesture }
    }

    private struct PickerSession {
        let id: Int
        let trigger: PickerTrigger
        /// Workspace that was focused when the picker opened.
        let origin: String
        let workspaces: [String]
        var selection: String
    }

    private var pickerSession: PickerSession?
    private var pickerSessionCounter = 0
    private var pickerNavAccumulator: Float = 0
    private var pickerLastNavDate = Date()

    // F+J chord: short press simulates Cmd+Tab, long press (fjChordHoldDuration)
    // opens the workspace switcher.
    private let fjKeyCodes: Set<Int64> = [3, 38] // kVK_ANSI_F, kVK_ANSI_J
    private let fjReplayTag: Int64 = 0x464A4654
    private let fjChordWindowDuration: DispatchTimeInterval = .milliseconds(200)
    private let fjChordHoldDuration: DispatchTimeInterval = .milliseconds(350)
    private let fjModifierFlags: CGEventFlags = [
        .maskCommand, .maskControl, .maskShift, .maskAlternate, .maskSecondaryFn
    ]
    private var fjHeldKeyCodes: Set<Int64> = []
    private var fjSwallowedKeyCodes: Set<Int64> = []
    private var fjPendingSoloKeyCode: Int64? = nil
    private var fjPendingSoloFlags: CGEventFlags = []
    private var fjPendingSoloTimer: DispatchSourceTimer?
    private var fjChordTimer: DispatchSourceTimer?
    private var fjChordIsActive = false
    private var fjChordWasCancelled = false

    private var windowManagerKind: WindowManagerKind { WindowManagerKind.current }

    private func runCLI(_ executablePath: String, args: [String], stdin: String = "") -> Result<String, PreviewError> {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executablePath)
        task.arguments = args

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = errorPipe

        if !stdin.isEmpty {
            let inputPipe = Pipe()
            task.standardInput = inputPipe
            if let data = stdin.data(using: .utf8) {
                try? inputPipe.fileHandleForWriting.write(contentsOf: data)
                try? inputPipe.fileHandleForWriting.close()
            }
        }

        do {
            try task.run()
            task.waitUntilExit()

            if task.terminationStatus != 0 {
                let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let errorString = String(data: errorData, encoding: .utf8) ?? "Unknown CLI Error"
                return .failure(.ExecutionError(errorString))
            }

            let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
            let outputString = String(data: outputData, encoding: .utf8) ?? ""
            return .success(outputString)
        } catch {
            return .failure(.ExecutionError(error.localizedDescription))
        }
    }

    private func runAerospaceCLI(args: [String], stdin: String = "") -> Result<String, PreviewError> {
        runCLI("/opt/homebrew/bin/aerospace", args: args, stdin: stdin)
    }

    private func runRiftCLI(args: [String]) -> Result<String, PreviewError> {
        runCLI("/opt/homebrew/bin/rift-cli", args: args)
    }

    /// Route Rift workspace changes through the sticky helper so a sticky
    /// floating window is carried along and focused. Returns true when the
    /// helper reported success.
    @discardableResult
    private func switchRiftWorkspace(_ target: String) -> Bool {
        if case .success = runCLI(
            "/bin/bash",
            args: [NSHomeDirectory() + "/.config/rift/sticky-switch.sh", target]
        ) {
            return true
        }
        return false
    }

    private func decodeRift<T: Decodable>(_ type: T.Type, from output: String) -> T? {
        guard let data = output.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func start() {
        if eventTap != nil { return }

        WindowManagerKind.resolveInitialChoiceIfNeeded()

        let mask = NSEvent.EventTypeMask.gesture.rawValue
            | NSEvent.EventTypeMask.keyDown.rawValue
            | NSEvent.EventTypeMask.keyUp.rawValue
            | NSEvent.EventTypeMask.flagsChanged.rawValue
            | NSEvent.EventTypeMask.scrollWheel.rawValue

        eventTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, cgEvent, me in
                let wrapper = Unmanaged<PreviewManager>.fromOpaque(me!).takeUnretainedValue()
                return wrapper.eventHandler(proxy: proxy, eventType: type, cgEvent: cgEvent)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let eventTap else { return }

        let runLoopSource = CFMachPortCreateRunLoopSource(nil, eventTap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, CFRunLoopMode.commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.runSketchybarTrigger()
        }
    }

    private func eventHandler(proxy: CGEventTapProxy, eventType: CGEventType, cgEvent: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = cgEvent.getIntegerValueField(.keyboardEventKeycode)

        // Events replayed by the F+J buffering below must never be re-processed.
        if (eventType == .keyDown || eventType == .keyUp),
           cgEvent.getIntegerValueField(.eventSourceUserData) == fjReplayTag {
            return Unmanaged.passUnretained(cgEvent)
        }

        // 3/4-finger drags are gestures, not scrolls: while a gesture or its
        // switcher is active, keep the scroll events away from the app below.
        if eventType == .scrollWheel {
            if gestureInProgress || showPreview || pickerSession != nil {
                return nil
            }
            return Unmanaged.passUnretained(cgEvent)
        }

        if eventType == .flagsChanged {
            if (fjPendingSoloKeyCode != nil || fjChordIsActive),
               !cgEvent.flags.intersection(fjModifierFlags).isEmpty {
                if fjPendingSoloKeyCode != nil {
                    flushFJPendingSolo(includeKeyUp: false)
                }
                if fjChordIsActive {
                    cancelFJChord()
                }
            }
        }

        if eventType == .keyDown {
            // Any key while the picker is up means the user wants a shortcut,
            // not the picker. F/J keydowns are the chord itself (.fjChord).
            if pickerSession != nil && !fjKeyCodes.contains(keyCode) {
                cancelWorkspacePicker()
            }

            if fjKeyCodes.contains(keyCode) {
                if handleFJKeyDown(cgEvent: cgEvent, keyCode: keyCode) {
                    return nil
                }
            } else {
                handleFJThirdKeyDown()
            }
        }

        if eventType == .keyUp && fjKeyCodes.contains(keyCode) {
            if handleFJKeyUp(keyCode: keyCode) {
                return nil
            }
        }

        if eventType == .keyDown && showPreview && windowSwitcherMode {
            if let nsEvent = NSEvent(cgEvent: cgEvent) {
                if nsEvent.charactersIgnoringModifiers?.lowercased() == "q" {
                    closeSelectedWindow()
                    return nil
                }
            }
        }

        if eventType.rawValue == NSEvent.EventType.gesture.rawValue, let nsEvent = NSEvent(cgEvent: cgEvent) {
            touchEventHandler(nsEvent)
            // 3-finger gestures belong to GestureManager: swallow them so
            // macOS can't also act on them (Accessibility zoom's 3-finger
            // double tap, double-tap-to-zoom, ...).
            if swallowGestureEvents {
                return nil
            }
        } else if eventType == .tapDisabledByUserInput || eventType == .tapDisabledByTimeout {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        }

        return Unmanaged.passUnretained(cgEvent)
    }

    // MARK: - F+J chord

    /// Returns true if the event was swallowed.
    private func handleFJKeyDown(cgEvent: CGEvent, keyCode: Int64) -> Bool {
        let isRepeat = cgEvent.getIntegerValueField(.keyboardEventAutorepeat) != 0

        // Repeats / duplicates of a held key: only pass through if its down was.
        if isRepeat || fjHeldKeyCodes.contains(keyCode) {
            return fjSwallowedKeyCodes.contains(keyCode)
        }

        fjHeldKeyCodes.insert(keyCode)

        // Shortcuts (Cmd/Ctrl/Shift/Option+F, ...), capitals, and F/J pressed while
        // another preview is already open are never captured as a chord.
        if !cgEvent.flags.intersection(fjModifierFlags).isEmpty
            || (showPreview && pickerSession?.trigger != .fjChord) {
            if fjPendingSoloKeyCode != nil {
                flushFJPendingSolo(includeKeyUp: false)
            }
            return false
        }

        // Partner key arrived while the first is still held: the chord begins and
        // the first key's buffered down is discarded instead of typed.
        if let pending = fjPendingSoloKeyCode, pending != keyCode {
            fjPendingSoloKeyCode = nil
            fjPendingSoloTimer?.cancel()
            fjPendingSoloTimer = nil
            fjSwallowedKeyCodes.insert(keyCode)
            fjChordIsActive = true
            fjChordWasCancelled = false
            startFJChordTimer()
            return true
        }

        // A previous chord was resolved/cancelled but a key is still held:
        // swallow until both keys are released.
        if !fjSwallowedKeyCodes.isEmpty {
            fjSwallowedKeyCodes.insert(keyCode)
            return true
        }

        // Solo F/J: buffer the down (swallow it) until release, partner key,
        // another key, or the chord window expires, so holding one of the keys
        // doesn't leak a stray letter when it turns out to be a chord.
        fjPendingSoloKeyCode = keyCode
        fjPendingSoloFlags = cgEvent.flags
        fjSwallowedKeyCodes.insert(keyCode)
        startFJPendingSoloTimer(keyCode: keyCode)
        return true
    }

    /// Returns true if the event was swallowed.
    private func handleFJKeyUp(keyCode: Int64) -> Bool {
        guard fjHeldKeyCodes.contains(keyCode) else { return false }
        fjHeldKeyCodes.remove(keyCode)

        // Releasing a buffered solo key is just typing that key.
        if fjPendingSoloKeyCode == keyCode {
            flushFJPendingSolo(includeKeyUp: true)
            resetFJStateIfAllReleased()
            return true
        }

        // Releasing either chord key resolves the chord: Cmd+Tab if it was
        // short, switch to the selected workspace if the switcher was open.
        if fjChordIsActive && fjSwallowedKeyCodes.contains(keyCode) {
            fjChordTimer?.cancel()
            fjChordTimer = nil
            let openedPicker = pickerSession?.trigger == .fjChord
            let wasCancelled = fjChordWasCancelled
            fjChordIsActive = false
            fjChordWasCancelled = false
            fjSwallowedKeyCodes.remove(keyCode)

            if !wasCancelled {
                if openedPicker {
                    commitWorkspacePicker()
                } else {
                    switchToLastUsedApp()
                }
            }
            resetFJStateIfAllReleased()
            return true
        }

        if fjSwallowedKeyCodes.contains(keyCode) {
            fjSwallowedKeyCodes.remove(keyCode)
            resetFJStateIfAllReleased()
            return true
        }

        resetFJStateIfAllReleased()
        return false
    }

    private func handleFJThirdKeyDown() {
        if fjPendingSoloKeyCode != nil {
            flushFJPendingSolo(includeKeyUp: false)
        }
        if fjChordIsActive {
            cancelFJChord()
        }
    }

    private func cancelFJChord() {
        fjChordTimer?.cancel()
        fjChordTimer = nil
        fjChordIsActive = false
        fjChordWasCancelled = true
        if pickerSession?.trigger == .fjChord {
            cancelWorkspacePicker()
        }
    }

    private func startFJChordTimer() {
        fjChordTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + fjChordHoldDuration)
        timer.setEventHandler { [weak self] in
            guard let self,
                  self.fjChordIsActive,
                  !self.fjChordWasCancelled,
                  self.fjHeldKeyCodes == self.fjKeyCodes else { return }

            if self.showPreview {
                self.cancelFJChord()
                return
            }

            self.openWorkspacePicker(trigger: .fjChord)
        }
        fjChordTimer = timer
        timer.resume()
    }

    private func startFJPendingSoloTimer(keyCode: Int64) {
        fjPendingSoloTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + fjChordWindowDuration)
        timer.setEventHandler { [weak self] in
            guard let self,
                  self.fjPendingSoloKeyCode == keyCode,
                  self.fjHeldKeyCodes.contains(keyCode) else { return }
            self.flushFJPendingSolo(includeKeyUp: false)
        }
        fjPendingSoloTimer = timer
        timer.resume()
    }

    private func flushFJPendingSolo(includeKeyUp: Bool) {
        guard let keyCode = fjPendingSoloKeyCode else { return }
        let flags = fjPendingSoloFlags
        fjPendingSoloKeyCode = nil
        fjPendingSoloFlags = []
        fjPendingSoloTimer?.cancel()
        fjPendingSoloTimer = nil
        fjSwallowedKeyCodes.remove(keyCode)
        replayFJKey(keyCode: keyCode, flags: flags, includeKeyUp: includeKeyUp)
    }

    private func replayFJKey(keyCode: Int64, flags: CGEventFlags, includeKeyUp: Bool) {
        let src = CGEventSource(stateID: .combinedSessionState)

        let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(keyCode), keyDown: true)
        down?.flags = flags
        down?.setIntegerValueField(.eventSourceUserData, value: fjReplayTag)
        down?.post(tap: .cgSessionEventTap)

        guard includeKeyUp else { return }
        let up = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(keyCode), keyDown: false)
        up?.flags = flags
        up?.setIntegerValueField(.eventSourceUserData, value: fjReplayTag)
        up?.post(tap: .cgSessionEventTap)
    }

    private func resetFJStateIfAllReleased() {
        guard fjHeldKeyCodes.isEmpty else { return }
        fjPendingSoloKeyCode = nil
        fjPendingSoloTimer?.cancel()
        fjPendingSoloTimer = nil
        fjChordTimer?.cancel()
        fjChordTimer = nil
        fjSwallowedKeyCodes.removeAll()
        fjChordIsActive = false
        fjChordWasCancelled = false
    }

    private func closeSelectedWindow() {
        let windowIDToClose = selectedWindowID
        guard !windowIDToClose.isEmpty else { return }
        
        guard let currentIndex = openWindows.firstIndex(where: { $0.windowID == windowIDToClose }) else { return }

        if windowManagerKind == .rift {
            _ = runRiftCLI(args: ["execute", "window", "close", "--window-id", windowIDToClose])
        } else {
            _ = runAerospaceCLI(args: ["close", "--quit-if-last-window", "--window-id", windowIDToClose])
        }
        
        var nextSelectedID = ""
        if openWindows.count > 1 {
            if currentIndex < openWindows.count - 1 {
                nextSelectedID = openWindows[currentIndex + 1].windowID
            } else {
                nextSelectedID = openWindows[currentIndex - 1].windowID
            }
        }
        
        fetchOpenWindows()
        
        DispatchQueue.main.async {
            if !nextSelectedID.isEmpty {
                self.selectedWindowID = nextSelectedID
            }
        }
    }

    private func touchEventHandler(_ nsEvent: NSEvent) {
        let touches = nsEvent.allTouches()
        
        let activeTouches = touches.filter {
            switch $0.phase {
            case .began, .moved, .stationary: return true
            default: return false
            }
        }
        let count = activeTouches.count

        if activeTouches.isEmpty {
            if gestureInProgress {
                scheduleGestureEnd()
            }
            return
        }

        // Touches are still on the pad: whatever end was pending was a blip.
        pendingGestureEnd?.cancel()
        pendingGestureEnd = nil

        if navigationMode {
            if count < 1 || count > 4 { return }
            if let lockPos = cursorLockPosition {
                CGWarpMouseCursorPosition(lockPos)
            }
        } else {
            if count == 1 && !gestureInProgress {
                return
            }
            if count != 3 && count != 4 {
                if count == 0 { resetGesture() }
                return
            }
        }

        if !gestureInProgress {
            gestureInProgress = true
            dynamicFingerCount = count
            gestureActionTriggered = false
            
            accDisX = 0; accDisY = 0
            prevTouchPositions.removeAll()
            gestureStartTime = Date()
            navigationMode = showPreview
            verticalLocked = false
            GMTrace.log("gesture start count=\(count) navMode=\(navigationMode) showPreview=\(showPreview) picker=\(pickerSession != nil)")
        } else if !navigationMode && count > dynamicFingerCount {
            dynamicFingerCount = count
        }
        
        if isTapDragBypassActive && !navigationMode && pickerSession == nil { return }
        
        if dynamicFingerCount == 3 && ignoreNextDown {
            var downCountTemp = 0
            for touch in activeTouches {
                let id = "\(touch.identity)"
                if let prev = prevTouchPositions[id] {
                    if Float(touch.normalizedPosition.y - prev.y) < 0 {
                        downCountTemp += 1
                    }
                }
            }
            
            if downCountTemp >= 2 {
                gestureActionTriggered = true
                ignoreNextDown = false
                return
            }
        }

        if gestureActionTriggered && !navigationMode && pickerSession == nil { return }

        var directions: [FingerDirection] = []
        var totalX: Float = 0
        var totalY: Float = 0
        let velocityMultiplier = 4.0 / Float(count)

        for touch in activeTouches {
            let id = "\(touch.identity)"
            let pos = touch.normalizedPosition

            guard let prev = prevTouchPositions[id] else {
                prevTouchPositions[id] = pos
                continue
            }

            let dx = Float(pos.x - prev.x)
            let dy = Float(pos.y - prev.y)
            
            totalX += dx * velocityMultiplier
            totalY += dy * velocityMultiplier

            let direction: FingerDirection = abs(dx) > abs(dy) ? (dx > 0 ? .right : .left) : (dy > 0 ? .up : .down)
            directions.append(direction)
            prevTouchPositions[id] = pos
        }

        if directions.count < count || count == 0 { return }

        let leftCount  = directions.filter { $0 == .left }.count
        let rightCount = directions.filter { $0 == .right }.count
        let upCount    = directions.filter { $0 == .up }.count
        let downCount  = directions.filter { $0 == .down }.count

        // The workspace picker owns the gesture while it is up: navigation only,
        // never workspace actions, and lifting fingers never commits a
        // modifier-held picker (the modifier release commits it).
        if pickerSession != nil {
            navigateWorkspacePicker(totalX: totalX, leftCount: leftCount, rightCount: rightCount, fingerCount: count)
            return
        }

        if abs(totalY) > abs(totalX) && !navigationMode {
            verticalLocked = true
            
            if let lastRelease = lastTapReleaseTime {
                let elapsedMs = Date().timeIntervalSince(lastRelease) * 1000
                // Only a tap (no real movement) followed by a drag is one
                // physical gesture split in two. A swipe followed by another
                // swipe within 300ms is two deliberate gestures - e.g. the
                // quick workspace back-and-forth - and must not be swallowed.
                if elapsedMs < 300.0 && dynamicFingerCount == 3 && lastGestureMovement < 0.05 {
                    isTapDragBypassActive = true
                    return
                }
            }
        }

        accDisX += totalX
        accDisY += totalY

        if downCount == dynamicFingerCount {
            guard let startTime = gestureStartTime else { return }
            let elapsed = Date().timeIntervalSince(startTime) * 1000

            if elapsed > previewThresholdMs {
                if !showPreview {
                    let totalMovement = abs(accDisX) + abs(accDisY)
                    if totalMovement < 0.015 { return }

                    gestureActionTriggered = true
                    windowSwitcherMode = (dynamicFingerCount == 4)

                    // Both switchers lock the pointer: navigating with a
                    // finger must not drag the cursor across the screen.
                    let currentMouseLocation = NSEvent.mouseLocation
                    if let screens = NSScreen.screens.first {
                        cursorLockPosition = NSPoint(x: currentMouseLocation.x, y: screens.frame.height - currentMouseLocation.y)
                    }

                    if windowSwitcherMode {
                        fetchOpenWindows()
                    } else {
                        openWorkspacePicker(trigger: .gesture)
                    }
                    navigationMode = true
                }
                return
            }
        }

        let movementThreshold: Float = 0.008
        if abs(totalX) < movementThreshold && abs(totalY) < movementThreshold { return }

        if navigationMode {
            let now = Date()

            if now.timeIntervalSince(lastNavigatedDate) > navigationCooldown {
                // Most fingers and the net movement must agree on the direction:
                // a single finger jittering the other way used to bounce the
                // selection back to the previous item.
                let majority = count / 2 + 1
                let wantsPrev = totalX < -navigationStride || (leftCount >= majority && totalX < 0)
                let wantsNext = totalX > navigationStride || (rightCount >= majority && totalX > 0)

                if wantsPrev && !wantsNext {
                    navigateItems(direction: .prev)
                    accDisX = 0
                    prevTouchPositions.removeAll()
                    lastNavigatedDate = now
                } else if wantsNext && !wantsPrev {
                    navigateItems(direction: .next)
                    accDisX = 0
                    prevTouchPositions.removeAll()
                    lastNavigatedDate = now
                }
            }
            return
        }

        if dynamicFingerCount == 3 {
            // 3-finger up is Mission Control when macOS has it enabled: ignore
            // the downward recoil that follows it. Only a real upward sweep
            // arms this, and resetGestureState clears it when the gesture ends,
            // so it can never swallow the next 3/4-finger down gesture.
            if upCount == 3 {
                gestureActionTriggered = true
                if accDisY > 0.02 {
                    ignoreNextDown = true
                }
                return
            }

            if abs(accDisX) > 0.02 && !isInPostPreviewGrace {
                if leftCount >= 2 && !verticalLocked {
                    gestureActionTriggered = true
                    // Only hide the gesture from macOS once the workspace
                    // actually switched - that switch is what macOS would
                    // otherwise read as a double tap (Accessibility zoom).
                    swallowGestureEvents = switchWorkspaceDirectional(direction: .prev)
                    return
                }

                if rightCount >= 2 && !verticalLocked {
                    gestureActionTriggered = true
                    swallowGestureEvents = switchWorkspaceDirectional(direction: .next)
                    return
                }
            }
        }
    }

    private func handleGestureEnd() {
        guard gestureInProgress else { return }

        // Duration is measured to the last touch event, not to now - the end
        // is debounced and would otherwise turn short swipes into long ones.
        let endTime = gestureEndTimestamp ?? Date()

        GMTrace.log("handleGestureEnd showPreview=\(showPreview) picker=\(pickerSession != nil) actionTriggered=\(gestureActionTriggered) accDisY=\(accDisY)")

        // While a picker session is open the gesture only navigates it. A
        // modifier-held picker outlives the gesture (the modifier release
        // commits it); the down-swipe picker commits when the fingers lift.
        if let session = pickerSession {
            if session.trigger == .gesture {
                commitWorkspacePicker()
            }
            resetGestureState()
            return
        }

        if !showPreview {
            lastTapReleaseTime = endTime
            lastGestureMovement = abs(accDisX) + abs(accDisY)
        }

        if showPreview {
            // Window switcher (a workspace picker session was handled above).
            if let startTime = gestureStartTime, endTime.timeIntervalSince(startTime) * 1000 < previewThresholdMs {
                if selectedWindowID.isEmpty || abs(accDisY) > 0.05 {
                    hidePreview()
                    resetGesture()
                    return
                }
            }

            if !selectedWindowID.isEmpty {
                switchToWindow(selectedWindowID)
            }
            resetGesture()
        } else {
            if let startTime = gestureStartTime, !gestureActionTriggered {
                let durationMs = endTime.timeIntervalSince(startTime) * 1000
                
                if durationMs < previewThresholdMs {
                    if dynamicFingerCount == 3 {
                        if accDisY < -0.01 && !isInPostPreviewGrace {
                            resetGesture()
                            quickSwitchWorkspace()
                            return
                        }
                    } else if dynamicFingerCount == 4 {
                        if abs(accDisY) > 0.01 {
                            resetGesture()
                            switchToLastUsedApp()
                            return
                        }
                    }
                }
            }
            resetGesture()
        }
    }

    private func navigateItems(direction: DirectionSwipe) {
        // Window switcher only - workspace picker navigation lives in
        // moveWorkspaceSelection.
        guard !openWindows.isEmpty, !selectedWindowID.isEmpty else { return }

        let currentIndex = openWindows.firstIndex(where: { $0.windowID == selectedWindowID }) ?? 0
        let newIndex: Int
        switch direction {
        case .next: newIndex = min(currentIndex + 1, openWindows.count - 1)
        case .prev:  newIndex = max(currentIndex - 1, 0)
        }

        if openWindows.indices.contains(newIndex) {
            selectedWindowID = openWindows[newIndex].windowID
        }
    }
    
    private func resetGesture() {
        resetGestureState()
        showPreview = false
    }

    /// The trackpad interleaves "no touches" events with real ones while
    /// fingers stay down, so wait for the stream to go quiet before treating
    /// the gesture as finished - otherwise the picker opened and committed
    /// within a millisecond.
    private func scheduleGestureEnd() {
        pendingGestureEnd?.cancel()
        gestureEndTimestamp = Date()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingGestureEnd = nil
            self.cursorLockPosition = nil
            let pickerIsHeld = self.pickerSession?.trigger.isModifierDriven ?? false
            self.handleGestureEnd()
            if self.showPreview && !pickerIsHeld {
                self.hidePreview()
            }
        }
        pendingGestureEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + gestureEndDebounce, execute: work)
    }

    private func resetGestureState() {
        gestureInProgress = false
        isTapDragBypassActive = false
        accDisY = 0; accDisX = 0
        prevTouchPositions.removeAll()
        verticalLocked = false
        gestureStartTime = nil
        navigationMode = false
        gestureActionTriggered = false
        pendingGestureEnd?.cancel()
        pendingGestureEnd = nil
        gestureEndTimestamp = nil
        // Mission Control recoil guard is per-gesture: keeping it across
        // gestures swallowed the down swipe that opens the picker.
        ignoreNextDown = false
        swallowGestureEvents = false
    }

    private func quickSwitchWorkspace() {
        GMTrace.log("quickSwitchWorkspace")
        if windowManagerKind == .rift {
            // The sticky helper resolves "last" itself; querying the workspace
            // list here first just added a second CLI round trip to every
            // switch.
            switchRiftWorkspace("last")
            return
        }

        let res = runAerospaceCLI(args: ["list-workspaces", "--monitor", "focused", "--empty", "no", "--count"])
        guard case .success(let stdout) = res else { return }

        let countString = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = Int(countString) ?? 0

        if count >= 2 {
            _ = runAerospaceCLI(args: ["workspace-back-and-forth"])
        }
    }
    
    private func switchToLastUsedApp() {
        let src = CGEventSource(stateID: .combinedSessionState)
        
        let cmdDown = CGEvent(keyboardEventSource: src, virtualKey: 55, keyDown: true)
        let tabDown = CGEvent(keyboardEventSource: src, virtualKey: 48, keyDown: true)
        let tabUp = CGEvent(keyboardEventSource: src, virtualKey: 48, keyDown: false)
        let cmdUp = CGEvent(keyboardEventSource: src, virtualKey: 55, keyDown: false)
        
        tabDown?.flags = .maskCommand
        tabUp?.flags = .maskCommand
        
        cmdDown?.post(tap: .cgSessionEventTap)
        tabDown?.post(tap: .cgSessionEventTap)
        tabUp?.post(tap: .cgSessionEventTap)
        cmdUp?.post(tap: .cgSessionEventTap)
    }

    // MARK: - Workspace picker

    private struct WorkspaceSnapshot {
        let apps: [String: [String]]
        let origin: String
    }

    private func workspaceSnapshot() -> WorkspaceSnapshot? {
        if windowManagerKind == .rift {
            guard case .success(let stdout) = runRiftCLI(args: ["query", "workspaces"]),
                  let workspaces = decodeRift([RiftWorkspaceInfo].self, from: stdout) else { return nil }

            var apps: [String: [String]] = [:]
            for workspace in workspaces where workspace.windowCount > 0 {
                apps[workspace.name, default: []].append(contentsOf: workspace.windows.map { $0.appName })
            }
            let origin = (workspaces.first(where: { $0.isFocused })
                ?? workspaces.first(where: { $0.isActive }))?.name ?? ""
            return WorkspaceSnapshot(apps: apps, origin: origin)
        }

        guard case .success(let stdout) = runAerospaceCLI(args: ["list-windows", "--all", "--format", "workspace=%{workspace}, app=%{app-name}"]) else { return nil }

        var apps: [String: [String]] = [:]
        stdout.split(separator: "\n").forEach { line in
            let comps = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard comps.count == 2 else { return }

            let ws = comps[0].replacingOccurrences(of: "workspace=", with: "")
            let app = comps[1].replacingOccurrences(of: "app=", with: "")
            apps[ws, default: []].append(app)
        }

        var origin = ""
        if case .success(let ws) = runAerospaceCLI(args: ["list-workspaces", "--focused"]) {
            origin = ws.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return WorkspaceSnapshot(apps: apps, origin: origin)
    }

    private func openWorkspacePicker(trigger: PickerTrigger) {
        guard pickerSession == nil else { return }
        guard let snapshot = workspaceSnapshot() else { return }

        let ordered = WorkspaceOrder.sorted(snapshot.apps.keys.filter { !(snapshot.apps[$0] ?? []).isEmpty })
        guard !ordered.isEmpty else { return }

        let initial = ordered.contains(snapshot.origin) ? snapshot.origin : (ordered.first ?? snapshot.origin)

        pickerSessionCounter += 1
        pickerSession = PickerSession(
            id: pickerSessionCounter,
            trigger: trigger,
            origin: snapshot.origin,
            workspaces: ordered,
            selection: initial
        )
        pickerNavAccumulator = 0
        pickerLastNavDate = Date()
        workspaceApps = snapshot.apps.filter { ordered.contains($0.key) }
        selectedWorkspace = initial
        windowSwitcherMode = false
        showPreview = true
        onShowPreview?()
        GMTrace.log("picker open trigger=\(trigger) origin=\(snapshot.origin) selection=\(initial) workspaces=\(ordered)")
    }

    /// Resolves the picker and switches at most once. Safe to call repeatedly:
    /// the session is cleared before anything else can observe it.
    private func commitWorkspacePicker() {
        guard let session = pickerSession else { return }
        pickerSession = nil
        GMTrace.log("picker commit trigger=\(session.trigger) selection=\(session.selection) origin=\(session.origin)")

        hidePreview()

        // Re-selecting the workspace you were on is a no-op - Rift's
        // back-and-forth would otherwise take you to the previous workspace.
        guard session.selection != session.origin else { return }
        performWorkspaceSwitch(session.selection)
    }

    private func cancelWorkspacePicker() {
        guard pickerSession != nil else { return }
        GMTrace.log("picker cancel selection=\(selectedWorkspace)")
        pickerSession = nil
        hidePreview()
    }

    private func navigateWorkspacePicker(totalX: Float, leftCount: Int, rightCount: Int, fingerCount: Int) {
        pickerNavAccumulator += totalX

        let now = Date()
        guard now.timeIntervalSince(pickerLastNavDate) > navigationCooldown else { return }

        // Require both a majority of fingers and accumulated distance in the
        // same direction, so a single jittering finger or the recoil at the end
        // of a swipe can't bounce the selection back.
        let majority = fingerCount / 2 + 1

        if pickerNavAccumulator > navigationStride && rightCount >= majority {
            moveWorkspaceSelection(.next)
            pickerNavAccumulator = 0
            pickerLastNavDate = now
        } else if pickerNavAccumulator < -navigationStride && leftCount >= majority {
            moveWorkspaceSelection(.prev)
            pickerNavAccumulator = 0
            pickerLastNavDate = now
        }
    }

    private func moveWorkspaceSelection(_ direction: DirectionSwipe) {
        guard var session = pickerSession,
              let index = session.workspaces.firstIndex(of: session.selection) else { return }

        let newIndex: Int
        switch direction {
        case .next: newIndex = min(index + 1, session.workspaces.count - 1)
        case .prev: newIndex = max(index - 1, 0)
        }
        guard newIndex != index else { return }

        session.selection = session.workspaces[newIndex]
        pickerSession = session
        selectedWorkspace = session.selection
        GMTrace.log("picker navigate \(direction.value) -> \(session.selection)")
    }

    private func hidePreview() {
        previewClosedAt = Date()
        GMTrace.log("hidePreview showPreview=\(showPreview)")
        DispatchQueue.main.async {
            self.showPreview = false
            self.onHidePreview?()
        }
    }

    func fetchOpenWindows() {
        if windowManagerKind == .rift {
            fetchRiftOpenWindows()
            return
        }

        let res = runAerospaceCLI(args: ["list-windows", "--all", "--format", "window-id=%{window-id},app-name=%{app-name},window-title=%{window-title},workspace=%{workspace}"])
        guard case .success(let stdout) = res else { return }

        var intermediateWindows: [(window: AeroWindow, workspace: String)] = []
        
        stdout.split(separator: "\n").forEach { line in
            let parts = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var wID = "", app = "", title = "", ws = ""
            for part in parts {
                if part.hasPrefix("window-id=") { wID = part.replacingOccurrences(of: "window-id=", with: "") }
                if part.hasPrefix("app-name=") { app = part.replacingOccurrences(of: "app-name=", with: "") }
                if part.hasPrefix("window-title=") { title = part.replacingOccurrences(of: "window-title=", with: "") }
                if part.hasPrefix("workspace=") { ws = part.replacingOccurrences(of: "workspace=", with: "") }
            }
            if !wID.isEmpty {
                let windowItem = AeroWindow(windowID: wID, appName: app, windowTitle: title, workspace: ws)
                intermediateWindows.append((window: windowItem, workspace: ws))
            }
        }

        // Every workspace's windows are shown, grouped in workspace display
        // order (1, 2, ..., A, B, ...), then by app name inside a workspace.
        let workspaceOrder = WorkspaceOrder.sorted(Array(Set(intermediateWindows.map { $0.workspace })))
        let workspaceRank = Dictionary(uniqueKeysWithValues: workspaceOrder.enumerated().map { ($1, $0) })

        intermediateWindows.sort {
            let lhsRank = workspaceRank[$0.workspace] ?? Int.max
            let rhsRank = workspaceRank[$1.workspace] ?? Int.max
            if lhsRank != rhsRank { return lhsRank < rhsRank }

            let byApp = $0.window.appName.localizedStandardCompare($1.window.appName)
            if byApp != .orderedSame { return byApp == .orderedAscending }
            return $0.window.windowTitle.localizedStandardCompare($1.window.windowTitle) == .orderedAscending
        }

        let parsedWindows = intermediateWindows.map { $0.window }

        let focusRes = runAerospaceCLI(args: ["list-windows", "--focused", "--format", "%{window-id}"])
        var focusedID = ""
        if case .success(let out) = focusRes {
            focusedID = out.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        DispatchQueue.main.async {
            self.openWindows = parsedWindows
            self.selectedWindowID = parsedWindows.first(where: { $0.windowID == focusedID })?.windowID ?? parsedWindows.first?.windowID ?? ""
            self.showPreview = true
            self.onShowPreview?()
        }
    }

    private func fetchRiftOpenWindows() {
        // `query windows` only lists the active macOS space's windows. Walking
        // the workspaces instead shows apps from every workspace, grouped in
        // workspace order like the workspace picker.
        guard case .success(let stdout) = runRiftCLI(args: ["query", "workspaces"]),
              let workspaces = decodeRift([RiftWorkspaceInfo].self, from: stdout) else { return }

        var windowsByWorkspace: [String: [RiftWindowInfo]] = [:]
        for workspace in workspaces {
            windowsByWorkspace[workspace.name, default: []].append(contentsOf: workspace.windows)
        }

        let orderedWindows = WorkspaceOrder.sorted(Array(windowsByWorkspace.keys)).flatMap { workspace in
            (windowsByWorkspace[workspace] ?? []).sorted {
                let byApp = $0.appName.localizedStandardCompare($1.appName)
                if byApp != .orderedSame { return byApp == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            .map { (workspace: workspace, window: $0) }
        }

        let parsedWindows = orderedWindows.map { entry in
            AeroWindow(
                windowID: entry.window.windowServerID.map(String.init) ?? String(entry.window.id.idx),
                appName: entry.window.appName,
                windowTitle: entry.window.title,
                workspace: entry.workspace,
                riftWindowID: "{\"pid\":\(entry.window.id.pid),\"idx\":\(entry.window.id.idx)}"
            )
        }

        let focusedID = orderedWindows.first(where: { $0.window.isFocused })
            .map { $0.window.windowServerID.map(String.init) ?? String($0.window.id.idx) } ?? ""

        DispatchQueue.main.async {
            self.openWindows = parsedWindows
            self.selectedWindowID = parsedWindows.first(where: { $0.windowID == focusedID })?.windowID ?? parsedWindows.first?.windowID ?? ""
            self.showPreview = true
            self.onShowPreview?()
        }
    }

    /// Switches workspace without picker bookkeeping; callers decide when to
    /// hide the panel.
    private func performWorkspaceSwitch(_ workspace: String) {
        GMTrace.log("performWorkspaceSwitch target=\(workspace) wm=\(windowManagerKind.rawValue)")
        if windowManagerKind == .rift {
            if let index = riftWorkspaceIndexToSwitch(to: workspace) {
                GMTrace.log("  rift switch idx=\(index)")
                switchRiftWorkspace(String(index))
            } else {
                GMTrace.log("  rift switch skipped (current or unknown)")
            }
        } else {
            _ = runAerospaceCLI(args: ["workspace", workspace])
        }
    }

    func switchToWorkspace(_ workspace: String) {
        // A click on a tile resolves the picker too.
        pickerSession = nil
        performWorkspaceSwitch(workspace)
        hidePreview()
    }
    /// Index of the workspace to switch to, or nil when it is already current
    /// (Rift's back-and-forth would otherwise toggle to the previous workspace).
    private func riftWorkspaceIndexToSwitch(to name: String) -> Int? {
        guard case .success(let stdout) = runRiftCLI(args: ["query", "workspaces"]),
              let workspaces = decodeRift([RiftWorkspaceInfo].self, from: stdout) else { return nil }
        let current = workspaces.first(where: { $0.isFocused })
            ?? workspaces.first(where: { $0.isActive })
        guard let target = workspaces.first(where: { $0.name == name }),
              target.name != current?.name else { return nil }
        return target.index
    }

    func switchToWindow(_ windowID: String) {
        if windowManagerKind == .rift {
            if let window = openWindows.first(where: { $0.windowID == windowID }) {
                // Rift silently ignores `window focus` for windows on a
                // workspace that isn't active (the app switcher lists them
                // all), so switch to the window's workspace first. Switching
                // to the current workspace is a no-op.
                performWorkspaceSwitch(window.workspace)
                if let riftWindowID = window.riftWindowID {
                    _ = runRiftCLI(args: ["execute", "window", "focus", "--window-id", riftWindowID])
                }
            }
        } else {
            _ = runAerospaceCLI(args: ["focus", "--window-id", windowID])
        }
        hidePreview()
        // Same as switchToWorkspace: resolve the picker so a finger lift can't
        // focus the window a second time.
        selectedWindowID = ""
    }

    nonisolated private func runSketchybarTrigger() {
        let task = Process()
        task.launchPath = "/bin/bash"
        task.arguments = ["-c", "/opt/homebrew/bin/sketchybar --trigger aerospace_workspace_change"]
        try? task.run()
    }

    /// Returns true when a workspace switch was actually issued.
    private func switchWorkspaceDirectional(direction: DirectionSwipe) -> Bool {
        GMTrace.log("switchWorkspaceDirectional \(direction.value)")
        if windowManagerKind == .rift {
            return switchRiftWorkspaceDirectional(direction: direction)
        }

        let listResult = runAerospaceCLI(args: ["list-workspaces", "--monitor", "focused", "--empty", "no"])
        guard case .success(let output) = listResult else { return false }

        let filtered = output
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\n")
        guard !filtered.isEmpty else { return false }

        if case .success = runAerospaceCLI(args: ["workspace", direction.value, "--stdin"], stdin: filtered) {
            return true
        }
        return false
    }

    /// Returns true when a workspace switch was actually issued.
    private func switchRiftWorkspaceDirectional(direction: DirectionSwipe) -> Bool {
        guard case .success(let stdout) = runRiftCLI(args: ["query", "workspaces"]),
              let workspaces = decodeRift([RiftWorkspaceInfo].self, from: stdout) else { return false }

        guard let currentIndex = (workspaces.first(where: { $0.isFocused })
            ?? workspaces.first(where: { $0.isActive }))?.index else { return false }

        let candidates = workspaces
            .filter { $0.windowCount > 0 }
            .map { $0.index }
            .sorted()

        let target: Int?
        switch direction {
        case .next: target = candidates.first(where: { $0 > currentIndex })
        case .prev: target = candidates.last(where: { $0 < currentIndex })
        }

        if let target {
            return switchRiftWorkspace(String(target))
        }
        return false
    }
}
