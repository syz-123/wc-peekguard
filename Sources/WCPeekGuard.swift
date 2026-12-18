import AppKit
import SwiftUI
import ServiceManagement
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import CoreGraphics
import CoreAudio
import UniformTypeIdentifiers
import os

private func localized(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

// Pure session rules: no message text or keystrokes are collected.
struct Session {
    static let idleOptions = [5, 15, 30, 60]
    static let defaultIdleSeconds = 15
    var idleSeconds = defaultIdleSeconds

    mutating func setIdleSeconds(_ seconds: Int, now: TimeInterval) {
        guard Self.idleOptions.contains(seconds), seconds != idleSeconds else { return }
        idleSeconds = seconds
        if !covered { lastInteraction = now }
    }
    var isPublic = true
    var covered = true
    var lastInteraction: TimeInterval = 0
    mutating func beginPublic(now: TimeInterval) {
        isPublic = true; covered = false; lastInteraction = now
    }
    mutating func tick(now: TimeInterval, wechatActive: Bool, latestInput: TimeInterval, voiceInputActive: Bool = false) {
        guard isPublic && !covered else { return }
        if wechatActive && voiceInputActive {
            lastInteraction = now
            return
        }
        // Expiration wins over an event arriving after an idle session has ended.
        if now - lastInteraction >= TimeInterval(idleSeconds) { covered = true; return }
        if wechatActive && latestInput > lastInteraction && latestInput <= now {
            lastInteraction = latestInput
        }
    }
    mutating func revealed(now: TimeInterval) { covered = false; lastInteraction = now }
    mutating func makePrivate() { isPublic = false; covered = false }
}

// The visible target stays active. These rules never require a focus handoff.
struct OverlayPolicy {
    enum Action: Equatable { case present, keepDuringAuthentication, hideInactiveTarget }
    static func action(targetActive: Bool, helperActive: Bool, authenticating: Bool) -> Action {
        if targetActive || helperActive { return .present }
        if authenticating { return .keepDuringAuthentication }
        return .hideInactiveTarget
    }
}
struct PromptGate {
    private(set) var attempted = false
    mutating func claim() -> Bool {
        guard !attempted else { return false }
        attempted = true; return true
    }
    mutating func reset() { attempted = false }
}
final class CoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
struct TargetWindow {
    var id: Int
    var frame: NSRect
}
@MainActor final class Privacy: NSObject, ObservableObject, NSApplicationDelegate, NSMenuDelegate {
    @Published var authenticating = false
    @Published var message = ""
    private var session = Session()
    private let idlePreferenceKey = "idleCoverSeconds"
    private var idleDurationLabel: String {
        String.localizedStringWithFormat(localized("%lld sec"), Int64(session.idleSeconds))
    }
    private var protectionPaused = false
    private var readingUntil: TimeInterval?
    private let readingDuration: TimeInterval = 300
    private let voiceAppsPreferenceKey = "voiceInputApps"
    private let anyVoiceInputPreferenceKey = "anyVoiceInput"
    private var anyVoiceInput: Bool { UserDefaults.standard.bool(forKey: anyVoiceInputPreferenceKey) }
    private let builtInVoiceApps: Set<String> = [
        "com.tencent.xinWeChat", "com.bytedance.inputmethod.doubaoime",
        "com.apple.corespeechd", "com.apple.DictationIM",
        "com.apple.inputmethod.ironwood", "com.apple.siri.embeddedspeech",
        "com.apple.SpeechRecognitionCore.speechrecognitiond"
    ]
    private var customVoiceApps: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: voiceAppsPreferenceKey) ?? [])
    }
    private var statusItem: NSStatusItem!
    private weak var loginItem: NSMenuItem?
    private var panels: [Int: CoverPanel] = [:]
    private var timer: Timer?
    private var context: LAContext?
    @Published private(set) var embeddedContext: LAContext?
    @Published private(set) var authenticationPanelID: Int?
    private var embeddedReady = false
    private let authLog = Logger(subsystem: "local.wc.peekguard", category: "authentication")
    private var generation = UUID()
    private var hiddenByUs = Set<pid_t>()
    private var seenPID: pid_t?
    private var observers: [NSObjectProtocol] = []
    private var promptGate = PromptGate()
    private var updating = false
    private var forcePresent = false
    private var emptyWindowListSince: TimeInterval?
    private let bundle = "com.tencent.xinWeChat"
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var targets: [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: bundle) }
    private var targetActive: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier!).count > 1 {
            NSApp.terminate(nil); return
        }
        let savedSeconds = UserDefaults.standard.integer(forKey: idlePreferenceKey)
        session.setIdleSeconds(savedSeconds, now: now)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateMenu()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                // Authentication agents are not user visits to another regular app.
                // A failed/cancelled prompt must not immediately prompt again.
                if let app = app, app.activationPolicy == .regular,
                   app.bundleIdentifier != self.bundle,
                   app.bundleIdentifier != Bundle.main.bundleIdentifier {
                    if self.embeddedContext != nil { self.cancelAuthentication() }
                    if !self.authenticating { self.promptGate.reset() }
                    self.forcePresent = false
                }
                self.tick()
            }
        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cover(prompt: false) }
            })
        }
        timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer!, forMode: .common)
        tick()
    }
    func windows() -> [TargetWindow]? {
        guard let data = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let screen = NSScreen.screens.first else { return nil }
        let apps = targets
        let pids = Set(apps.map { Int($0.processIdentifier) })
        return data.compactMap { item in
            guard let pid = item[kCGWindowOwnerPID as String] as? Int else { return nil }
            let owner = NSRunningApplication(processIdentifier: pid_t(pid))
            let isTarget = pids.contains(pid) || apps.contains { app in
                guard let root = app.bundleURL?.path, let path = owner?.bundleURL?.path else { return false }
                return path.hasPrefix(root + "/")
            }
            guard isTarget, (item[kCGWindowLayer as String] as? Int) == 0,
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = item[kCGWindowNumber as String] as? Int,
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.width >= 80, rect.height >= 60 else { return nil }
            return TargetWindow(id: id,
                frame: NSRect(x: rect.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height))
        }
    }
    func makePanel(for target: TargetWindow) -> CoverPanel {
        let panel = CoverPanel(contentRect: target.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "WC PeekGuard"
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: CoverView(privacy: self, panelID: target.id).clipped())
        // WindowServer bounds own the panel size, including on the first layout.
        content.sizingOptions = []
        panel.contentView = content
        panel.setFrame(target.frame, display: false)
        return panel
    }
    // Query only the system's input-stream status. No audio is opened or read.
    func voiceInputActive() -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &listAddress, 0, nil, &size) == noErr,
              size > 0 else { return false }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let result = objects.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(systemObject, &listAddress, 0, nil, &size, bytes.baseAddress!)
        }
        guard result == noErr else { return false }
        let voiceInputBundles = builtInVoiceApps.union(customVoiceApps)
        for object in objects {
            var inputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(object, &inputAddress, 0, nil, &runningSize, &running) == noErr,
                  running != 0 else { continue }
            if anyVoiceInput { return true }
            var bundleAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var identifier: Unmanaged<CFString>?
            var identifierSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(object, &bundleAddress, 0, nil, &identifierSize, &identifier) == noErr,
                  let identifier else { continue }
            let name = identifier.takeRetainedValue() as String
            if voiceInputBundles.contains(where: { name == $0 || name.hasPrefix($0 + ".") }) {
                return true
            }
        }
        return false
    }
    func latestInput() -> TimeInterval {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .leftMouseDragged, .rightMouseDragged]
        var age = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
        let moveAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
        if moveAge < age && moveAge < TimeInterval(session.idleSeconds),
           windows()?.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) == true {
            age = moveAge
        }
        return now - age
    }
    func hidePanels() { for panel in panels.values { panel.orderOut(nil) } }
    func hideInactiveTargets() {
        // Never hide the active WeChat process: that was the source of the race.
        guard !targetActive else { return }
        for app in targets where !app.isHidden && !app.isActive {
            if app.hide() { hiddenByUs.insert(app.processIdentifier) }
        }
        // Wait for hiding to finish before taking the covers away.
        if targets.allSatisfy({ $0.isHidden }) { hidePanels() }
    }
    func presentPanels(prompt: Bool) {
        guard let frames = windows() else {
            emptyWindowListSince = nil
            return
        }
        if frames.isEmpty {
            // WindowServer can report no visible windows during a transition.
            let sampledAt = now
            let firstEmpty = emptyWindowListSince ?? sampledAt
            emptyWindowListSince = firstEmpty
            guard sampledAt - firstEmpty >= 0.45 else { return }
        } else {
            emptyWindowListSince = nil
        }
        let ids = Set(frames.map { $0.id })
        if let id = authenticationPanelID, !ids.contains(id) {
            cancelAuthentication()
            // A replaced cover can take over the pending prompt.
            promptGate.reset()
        }
        for id in Array(panels.keys) where !ids.contains(id) {
            panels.removeValue(forKey: id)?.orderOut(nil)
        }
        // WindowServer lists windows front to back. Order new covers back to front.
        for entry in frames.reversed() {
            let panel = panels[entry.id] ?? makePanel(for: entry)
            panels[entry.id] = panel
            if panel.frame != entry.frame { panel.setFrame(entry.frame, display: false) }
            // No NSApp.activate and no makeKeyAndOrderFront in the polling loop.
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        if let front = frames.first, prompt, targetActive, !authenticating, promptGate.claim() {
            unlock(panelID: front.id)
        }
    }
    func tick() {
        guard !protectionPaused, !updating else { return }
        if let deadline = readingUntil {
            if targetActive && now < deadline { return }
            readingUntil = nil
            cover(prompt: false)
        }
        updating = true; defer { updating = false }
        let apps = targets
        guard !apps.isEmpty else {
            if seenPID != nil { cancelAuthentication() }
            seenPID = nil; forcePresent = false; emptyWindowListSince = nil
            hidePanels(); return
        }
        if seenPID != apps.first?.processIdentifier {
            cancelAuthentication()
            seenPID = apps.first?.processIdentifier
            session.covered = true; promptGate.reset()
            updateMenu()
        }
        let active = targetActive
        let wasCovered = session.covered
        let voiceActive = active && !session.covered && voiceInputActive()
        session.tick(now: now, wechatActive: active, latestInput: active && !session.covered ? latestInput() : 0, voiceInputActive: voiceActive)
        guard session.covered else { return }
        if !wasCovered {
            // A new cover must prompt even when WeChat never lost focus.
            promptGate.reset()
            message = ""
        }
        switch OverlayPolicy.action(targetActive: active, helperActive: forcePresent || NSApp.isActive, authenticating: authenticating) {
        case .present: presentPanels(prompt: true)
        case .keepDuringAuthentication: emptyWindowListSince = nil
        case .hideInactiveTarget:
            emptyWindowListSince = nil
            hideInactiveTargets()
        }
        if !wasCovered { updateMenu() }
    }
    private func cancelAuthentication() {
        generation = UUID(); context?.invalidate(); context = nil
        embeddedContext = nil; authenticationPanelID = nil; embeddedReady = false
        authenticating = false
    }
    func cover(prompt: Bool) {
        guard !protectionPaused else { return }
        readingUntil = nil
        cancelAuthentication()
        emptyWindowListSince = nil
        message = ""
        session.covered = true; promptGate.reset()
        forcePresent = prompt
        if prompt { presentPanels(prompt: true) }
        else { hideInactiveTargets() }
        updateMenu()
    }
    func restoreWeChat() {
        forcePresent = false
        emptyWindowListSince = nil
        hidePanels()
        // No application activation is needed: the overlay left WeChat active.
        // If it was explicitly opened from the menu, only restore our own hiding.
        for app in targets where hiddenByUs.contains(app.processIdentifier) { app.unhide() }
        hiddenByUs.removeAll()
        // Authentication temporarily activates this helper; hand focus back once.
        if NSApp.isActive, let target = targets.first {
            NSApp.yieldActivation(to: target)
            target.activate(options: [.activateAllWindows])
        }
    }
    func embeddedViewReady(_ auth: LAContext) {
        guard context === auth else { return }
        embeddedReady = true
    }
    func authenticate(panelID: Int? = nil, policy: LAPolicy, then completion: @escaping () -> Void) {
        guard !authenticating else { return }
        let panel = panelID.flatMap { panels[$0] }
        let auth = LAContext()
        var error: NSError?
        guard auth.canEvaluatePolicy(policy, error: &error) else {
            message = policy == .deviceOwnerAuthenticationWithBiometrics ? localized("Touch ID isn’t available. Use your Mac password on the cover.") : localized("Mac authentication isn’t available. Check your login settings.")
            return
        }
        generation = UUID(); let token = generation
        let targetPIDs = Set(targets.map(\.processIdentifier))
        context = auth; authenticating = true; message = ""
        embeddedReady = false
        if panel != nil {
            authenticationPanelID = panelID
            embeddedContext = auth
        } else {
            embeddedContext = nil; authenticationPanelID = nil
            // Only explicit menu actions may activate the helper.
            NSApp.activate()
        }
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            // Pair the real system authentication view with this exact context
            // and attach it to the window before beginning policy evaluation.
            @MainActor func ready() -> Bool {
                if let panel {
                    // A nonactivating panel may not report key status until clicked.
                    return self.embeddedReady && panel.isVisible
                }
                return NSApp.isActive
            }
            for _ in 0..<100 {
                guard self.generation == token else { return }
                if ready() { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            guard self.generation == token else { return }
            guard ready() else {
                self.authLog.info("Authentication UI did not become ready")
                self.cancelAuthentication()
                self.message = localized("Authentication couldn’t start. Tap the fingerprint or use your Mac password.")
                return
            }
            if let panel {
                if !panel.isKeyWindow { panel.makeKey() }
                self.authLog.info("Starting embedded Touch ID; key window: \(panel.isKeyWindow, privacy: .public)")
            }
            auth.evaluatePolicy(policy, localizedReason: localized("Reveal WeChat behind your privacy cover.")) { [weak self] success, error in
                let code = (error as? LAError)?.code
                Task { @MainActor in
                    guard let self = self, self.generation == token else { return }
                    guard Set(self.targets.map(\.processIdentifier)) == targetPIDs else {
                        self.cancelAuthentication()
                        return
                    }
                    self.authenticating = false; self.context = nil; self.embeddedContext = nil
                    self.authenticationPanelID = nil; self.embeddedReady = false
                    if let code { self.authLog.info("Authentication result: \(code.rawValue, privacy: .public)") }
                    if success { completion() }
                    else if code == .biometryLockout {
                        self.message = localized("Touch ID is locked. Use your Mac password.")
                    } else if code == .systemCancel {
                        self.message = localized("macOS interrupted Touch ID. Try again or use your Mac password.")
                    } else {
                        self.message = localized("Still tucked away. Tap the fingerprint or use your Mac password.")
                    }
                }
            }
        }
    }

    func unlock(panelID: Int) {
        guard session.covered, panels[panelID]?.isVisible == true else { return }
        authenticate(panelID: panelID, policy: .deviceOwnerAuthenticationWithBiometrics, then: reveal)
    }
    private func reveal() {
        session.revealed(now: now)
        restoreWeChat()
        updateMenu()
    }
    @objc func unlockWithTouchID() {
        guard session.covered, !targets.isEmpty else { return }
        if embeddedContext != nil { cancelAuthentication() }
        authenticate(policy: .deviceOwnerAuthenticationWithBiometrics, then: reveal)
    }
    func unlockWithPassword() {
        guard session.covered else { return }
        if embeddedContext != nil { cancelAuthentication() }
        authenticate(policy: .deviceOwnerAuthentication, then: reveal)
    }
    @objc func lockNow() { cover(prompt: true) }
    @objc func toggleProtection() {
        if protectionPaused {
            protectionPaused = false
            seenPID = targets.first?.processIdentifier
            session.revealed(now: now)
            promptGate.reset()
            updateMenu()
        } else if session.covered && !targets.isEmpty {
            if embeddedContext != nil { cancelAuthentication() }
            authenticate(policy: .deviceOwnerAuthentication, then: pauseProtection)
        } else {
            pauseProtection()
        }
    }
    @objc func toggleReadingMode() {
        if readingUntil != nil {
            cover(prompt: true)
        } else if session.covered && !targets.isEmpty {
            if embeddedContext != nil { cancelAuthentication() }
            authenticate(policy: .deviceOwnerAuthentication, then: startReadingMode)
        } else {
            startReadingMode()
        }
    }
    private func startReadingMode() {
        guard !protectionPaused, !targets.isEmpty else { return }
        session.revealed(now: now)
        readingUntil = now + readingDuration
        promptGate.reset()
        restoreWeChat()
        updateMenu()
    }
    @objc private func addVoiceApp() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        picker.message = localized("Select your voice typing apps.")
        NSApp.activate()
        guard picker.runModal() == .OK else { return }
        let identifiers = picker.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        UserDefaults.standard.set(customVoiceApps.union(identifiers).sorted(), forKey: voiceAppsPreferenceKey)
        updateMenu()
    }
    @objc private func toggleAnyVoiceInput() {
        UserDefaults.standard.set(!anyVoiceInput, forKey: anyVoiceInputPreferenceKey)
        updateMenu()
    }
    @objc private func resetVoiceApps() {
        UserDefaults.standard.removeObject(forKey: voiceAppsPreferenceKey)
        updateMenu()
    }
    private func pauseProtection() {
        readingUntil = nil
        protectionPaused = true
        cancelAuthentication()
        session.revealed(now: now)
        promptGate.reset()
        message = ""
        restoreWeChat()
        updateMenu()
    }
    @objc func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled, .requiresApproval:
                try service.unregister()
            default:
                try service.register()
            }
        } catch {
            showLoginItemAlert(localized("Couldn’t change the login item."), detail: error.localizedDescription)
            return
        }
        if service.status == .requiresApproval {
            showLoginItemAlert(localized("Allow WC PeekGuard to start at login."),
                               detail: localized("Open System Settings → General → Login Items & Extensions and enable WC PeekGuard."))
        }
    }
    private func showLoginItemAlert(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: localized("OK"))
        NSApp.activate()
        alert.runModal()
    }
    func menuWillOpen(_ menu: NSMenu) {
        switch SMAppService.mainApp.status {
        case .enabled: loginItem?.state = .on
        case .requiresApproval: loginItem?.state = .mixed
        default: loginItem?.state = .off
        }
    }
    @objc func openCover() {
        if session.covered {
            unlockWithTouchID()
        } else {
            let alert = NSAlert()
            alert.messageText = "🙈 WC PeekGuard"
            alert.informativeText = protectionPaused
                ? localized("Protection is paused. Choose Resume protection from the menu bar to turn it back on.")
                : String.localizedStringWithFormat(localized("WeChat is covered after %@ of inactivity. Use Touch ID to reveal it."), idleDurationLabel)
            alert.addButton(withTitle: localized("OK")); alert.runModal()
        }
    }
    @objc func quitHelper() {
        if embeddedContext != nil { cancelAuthentication() }
        authenticate(policy: .deviceOwnerAuthentication) { [weak self] in
            guard let self = self else { return }
            self.restoreWeChat(); NSApp.terminate(nil)
        }
    }
    @objc private func selectIdleSeconds(_ sender: NSMenuItem) {
        guard session.idleSeconds != sender.tag else { return }
        session.setIdleSeconds(sender.tag, now: now)
        UserDefaults.standard.set(session.idleSeconds, forKey: idlePreferenceKey)
        updateMenu()
    }
    func updateMenu() {
        statusItem.button?.title = protectionPaused || readingUntil != nil ? "🐵" : "🙈"
        statusItem.button?.font = .systemFont(ofSize: 14)
        statusItem.button?.toolTip = readingUntil != nil
            ? localized("WC PeekGuard · Reading mode (up to 5 minutes)")
            : protectionPaused ? localized("WC PeekGuard · Protection paused") : String.localizedStringWithFormat(localized("WC PeekGuard · Cover after %@"), idleDurationLabel)
        statusItem.button?.setAccessibilityLabel(statusItem.button?.toolTip)
        let menu = NSMenu()
        menu.delegate = self
        if !protectionPaused {
            menu.addItem(withTitle: localized("Cover WeChat now"), action: #selector(lockNow), keyEquivalent: "")
            menu.addItem(withTitle: localized(readingUntil == nil ? "Read for 5 minutes" : "End reading mode"),
                         action: #selector(toggleReadingMode), keyEquivalent: "")
        }
        menu.addItem(withTitle: protectionPaused ? localized("Resume protection") : localized("Pause protection…"),
                     action: #selector(toggleProtection), keyEquivalent: "")
        let timing = NSMenu()
        for seconds in Session.idleOptions {
            let option = timing.addItem(
                withTitle: String.localizedStringWithFormat(localized("%lld sec"), Int64(seconds)),
                action: #selector(selectIdleSeconds(_:)), keyEquivalent: "")
            option.target = self
            option.tag = seconds
            option.state = seconds == session.idleSeconds ? .on : .off
        }
        let timingItem = menu.addItem(
            withTitle: String.localizedStringWithFormat(localized("Cover after: %@"), idleDurationLabel),
            action: nil, keyEquivalent: "")
        timingItem.submenu = timing
        if #available(macOS 14.2, *) {
            let voiceMenu = NSMenu()
            voiceMenu.addItem(withTitle: localized("Add voice typing apps…"), action: #selector(addVoiceApp), keyEquivalent: "").target = self
            let anyInputItem = voiceMenu.addItem(withTitle: localized("Any microphone app (compatibility mode)"),
                                                action: #selector(toggleAnyVoiceInput), keyEquivalent: "")
            anyInputItem.target = self
            anyInputItem.state = anyVoiceInput ? .on : .off
            for identifier in customVoiceApps.sorted() {
                voiceMenu.addItem(withTitle: identifier, action: nil, keyEquivalent: "")
            }
            if !customVoiceApps.isEmpty {
                voiceMenu.addItem(withTitle: localized("Reset voice typing apps"), action: #selector(resetVoiceApps), keyEquivalent: "").target = self
            }
            menu.addItem(withTitle: localized("Voice typing"), action: nil, keyEquivalent: "").submenu = voiceMenu
        }
        loginItem = menu.addItem(withTitle: localized("Launch at login"), action: #selector(toggleLoginItem), keyEquivalent: "")
        menu.addItem(withTitle: session.covered ? localized("Unlock with Touch ID…") : localized("About WC PeekGuard…"), action: #selector(openCover), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: localized("Quit WC PeekGuard…"), action: #selector(quitHelper), keyEquivalent: "")
        for item in menu.items { item.target = self }
        statusItem.menu = menu
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { openCover(); return true }
}

// Mount the system-owned fingerprint view in the cover. Its paired LAContext
// controls authentication, keeping biometric processing entirely in macOS.
final class EmbeddedAuthHost: NSView {
    let icon: LAAuthenticationView
    let ready: () -> Void
    init(auth: LAContext, ready: @escaping () -> Void) {
        icon = LAAuthenticationView(context: auth, controlSize: .large)
        self.ready = ready
        super.init(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { ready() }
    }
}
struct EmbeddedFingerprint: NSViewRepresentable {
    let auth: LAContext
    let ready: () -> Void
    func makeNSView(context: Context) -> EmbeddedAuthHost { EmbeddedAuthHost(auth: auth, ready: ready) }
    func updateNSView(_ nsView: EmbeddedAuthHost, context: Context) {}
}
struct CoverView: View {
    @ObservedObject var privacy: Privacy
    let panelID: Int
    var body: some View {
        VStack(spacing: 24) {
            Text("🙈").font(.system(size: 100)).accessibilityLabel(localized("Privacy cover"))
            Text(localized("Hey, don’t you try to peek."))
                .font(.system(size: 27, weight: .medium, design: .rounded)).multilineTextAlignment(.center)
            if let auth = privacy.embeddedContext, privacy.authenticationPanelID == panelID {
                EmbeddedFingerprint(auth: auth) { privacy.embeddedViewReady(auth) }
                    .id(ObjectIdentifier(auth)).frame(width: 64, height: 64)
                    .accessibilityLabel(localized("Rest your finger on Touch ID to reveal WeChat"))
            } else {
                Button { privacy.unlock(panelID: panelID) } label: {
                    Image(systemName: "touchid").font(.system(size: 29)).padding(12)
                }.buttonStyle(.plain).disabled(privacy.authenticating)
                    .help(localized("Retry Touch ID")).accessibilityLabel(localized("Retry Touch ID"))
            }
            Button(localized("Use Mac password…")) { privacy.unlockWithPassword() }
                .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                .disabled(privacy.authenticating && privacy.embeddedContext == nil)
            if !privacy.message.isEmpty { Text(privacy.message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(Color(red: 0.32, green: 0.25, blue: 0.22))
            .background(Color(red: 0.98, green: 0.96, blue: 0.92))
            .preferredColorScheme(.light)
    }
}

func selfTest() {
    var s = Session()
    s.revealed(now: 100)
    s.tick(now: 114, wechatActive: true, latestInput: 100); precondition(!s.covered)
    s.tick(now: 115, wechatActive: true, latestInput: 115); precondition(s.covered)
    s.revealed(now: 200)
    s.tick(now: 210, wechatActive: true, latestInput: 209)
    s.tick(now: 223, wechatActive: false, latestInput: 223); precondition(!s.covered)
    s.tick(now: 224, wechatActive: false, latestInput: 224); precondition(s.covered)
    precondition(OverlayPolicy.action(targetActive: true, helperActive: false, authenticating: false) == .present)
    precondition(OverlayPolicy.action(targetActive: true, helperActive: false, authenticating: true) == .present)
    precondition(OverlayPolicy.action(targetActive: false, helperActive: false, authenticating: true) == .keepDuringAuthentication)
    precondition(OverlayPolicy.action(targetActive: false, helperActive: false, authenticating: false) == .hideInactiveTarget)
    precondition(OverlayPolicy.action(targetActive: false, helperActive: true, authenticating: false) == .present)
    var prompt = PromptGate()
    precondition(prompt.claim())
    for _ in 0..<100 { precondition(!prompt.claim()) }
    prompt.reset(); precondition(prompt.claim()); precondition(!prompt.claim())
    for seconds in Session.idleOptions {
        s.revealed(now: 300)
        s.setIdleSeconds(seconds, now: 301)
        let deadline = s.lastInteraction + TimeInterval(seconds)
        s.tick(now: deadline - 0.01, wechatActive: true, latestInput: 300)
        precondition(!s.covered)
        s.tick(now: deadline, wechatActive: true, latestInput: 300)
        precondition(s.covered)
    }
    s.setIdleSeconds(5, now: 400)
    precondition(s.covered && s.idleSeconds == 5)
    s.setIdleSeconds(99, now: 401)
    precondition(s.idleSeconds == 5)
    var dictation = Session()
    dictation.setIdleSeconds(5, now: 0)
    dictation.revealed(now: 600)
    dictation.tick(now: 605, wechatActive: true, latestInput: 600, voiceInputActive: true)
    dictation.tick(now: 610, wechatActive: true, latestInput: 600, voiceInputActive: true)
    precondition(!dictation.covered)
    dictation.tick(now: 614, wechatActive: true, latestInput: 600)
    precondition(!dictation.covered)
    dictation.tick(now: 615, wechatActive: true, latestInput: 600)
    precondition(dictation.covered)
    dictation.revealed(now: 620)
    dictation.tick(now: 625, wechatActive: false, latestInput: 620, voiceInputActive: true)
    precondition(dictation.covered)
    print("PASS: voice input extends the foreground idle deadline")
    if Bundle.main.bundleURL.pathExtension == "app" {
        precondition(Bundle.main.localizations.contains("en"))
        precondition(Bundle.main.localizations.contains("zh-Hans"))
        let title = localized("Cover WeChat now")
        precondition(title == "Cover WeChat now" || title == "立即遮住微信")
        print("PASS: packaged menu localization — \(title)")
    }
    print("PASS: 15-second deadline; the green bubble resets the deadline; other-app activity does not")
    print("PASS: active green bubble uses overlay; background hides inactive target; authentication retains cover")
    print("PASS: one automatic prompt per visit; cancellation cannot cause repeated polling prompts; returning allows another prompt")
}
if CommandLine.arguments.contains("--self-test") { selfTest(); exit(0) }
let app = NSApplication.shared
let privacy = MainActor.assumeIsolated { Privacy() }
app.delegate = privacy
app.setActivationPolicy(.accessory)
app.run()
