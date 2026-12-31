import Cocoa
import MetalKit
import Carbon.HIToolbox
import ServiceManagement
import IOKit
import IOKit.ps

// MARK: - Kill switch: `xdr-boost --kill` terminates any running instance
if CommandLine.arguments.contains("--kill") || CommandLine.arguments.contains("-k") {
    // Match the exact process name: `-f` also matched editors, shells, and
    // builds whose command line mentions the xdr-boost checkout.
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    proc.arguments = ["-x", "xdr-boost"]
    proc.standardOutput = pipe
    try? proc.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    proc.waitUntilExit()
    // Skip ourselves so the confirmation below is always printed.
    let pids = output.split(whereSeparator: \.isNewline)
        .compactMap { pid_t($0) }
        .filter { $0 != getpid() }
    pids.forEach { kill($0, SIGTERM) }
    fputs("Killed \(pids.count) xdr-boost instance(s)\n", stderr)
    exit(0)
}

class Renderer: NSObject, MTKViewDelegate {
    var commandQueue: MTLCommandQueue
    init(device: MTLDevice) { self.commandQueue = device.makeCommandQueue()! }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let desc = view.currentRenderPassDescriptor,
              let buf = commandQueue.makeCommandBuffer(),
              let enc = buf.makeRenderCommandEncoder(descriptor: desc) else { return }
        enc.endEncoding()
        if let drawable = view.currentDrawable {
            buf.present(drawable)
        }
        buf.commit()
    }
}

// MARK: - Boost method

// On macOS 27 the multiply overlay still unlocks EDR headroom, but pixels
// above SDR white come out clamped, so the screen gets no brighter (tested on
// an M2 Pro MacBook Pro). There the app scales the display's gamma table
// instead, and a tiny EDR square keeps the headroom unlocked. `--multiply`
// forces the overlay method.
let usesGamma = !CommandLine.arguments.contains("--multiply")
    && ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27

/// The scaled gamma table for one display. macOS restores the ColorSync table
/// when the process exits, even after a crash or `kill -9`, so only turning the
/// boost off needs an explicit restore.
final class GammaBoost {
    // Entries above 1.0 reach into the EDR headroom. Gains up to 3.0 looked
    // right in a visual test at 80% brightness with 5.35x headroom.
    static let maxGain = 3.0
    static let sampleCount = 256
    let display: CGDirectDisplayID
    private let original: [[CGGammaValue]]
    private let baseline: [[CGGammaValue]]
    private var gain: Float = 1

    init?(display: CGDirectDisplayID) {
        let capacity = max(Int(CGDisplayGammaTableCapacity(display)), Self.sampleCount)
        guard let original = Self.read(display, capacity: capacity),
              let baseline = Self.read(display, capacity: Self.sampleCount),
              baseline[0].count == Self.sampleCount,
              // A table above 1.0 is already boosted by another app, so using it
              // as the baseline would compound the boost
              (original + baseline).allSatisfy({ $0.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1.01 } })
        else { return nil }
        self.display = display
        self.original = original
        self.baseline = baseline
    }

    static func read(_ display: CGDirectDisplayID, capacity: Int) -> [[CGGammaValue]]? {
        var r = [CGGammaValue](repeating: 0, count: capacity), g = r, b = r
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, UInt32(capacity), &r, &g, &b, &count) == .success,
              count > 1 else { return nil }
        return [r, g, b].map { Array($0.prefix(Int(count))) }
    }

    @discardableResult
    func apply(gain newGain: Double) -> Bool {
        let g = Float(min(max(newGain, 1), Self.maxGain))
        let t = baseline.map { $0.map { $0 * g } }
        guard CGSetDisplayTransferByTable(display, UInt32(Self.sampleCount), t[0], t[1], t[2]) == .success else {
            return false
        }
        gain = g
        return true
    }

    /// False after macOS resets the table, for example on wake
    var isApplied: Bool {
        guard let now = Self.read(display, capacity: Self.sampleCount),
              let last = now[0].last, let expected = baseline[0].last else { return false }
        return abs(last - expected * gain) < 0.005
    }

    func restore() {
        _ = CGSetDisplayTransferByTable(display, UInt32(original[0].count), original[0], original[1], original[2])
        gain = 1
    }
}

/// The built-in panel's SDR white in nits and its EDR headroom. The backlight runs at
/// white × headroom (matches WindowServer's logged SDR nits); the key is undocumented.
func builtInWhite() -> (nits: Double, headroom: Double)? {
    guard let screen = NSScreen.screens.first(where: {
        guard let id = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
        return CGDisplayIsBuiltin(id) != 0
    }) else { return nil }
    let headroom = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
    guard headroom > 1 else { return nil }

    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iterator) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iterator) }
    var service = IOIteratorNext(iterator)
    while service != 0 {
        defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
        // Only the framebuffer that drives a backlight carries a nits cap
        func fixed(_ key: String) -> Double? {
            (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber).map { $0.doubleValue / 65536 }
        }
        guard let cap = fixed("BLNitsCap"), let backlight = fixed("IOMFBBrightnessLevel"),
              backlight > 0, backlight <= cap * 1.1 else { continue }
        return (backlight / headroom, headroom)
    }
    return nil
}

/// The boost for one XDR display. In multiply mode the window covers the
/// display. In gamma mode the window is a tiny EDR square and `gamma` boosts.
struct Overlay {
    let window: NSWindow
    let view: MTKView
    let maxEDR: CGFloat
    let screenFrame: NSRect
    let gamma: GammaBoost?
}

class XDRApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    // One overlay per XDR display, keyed by display ID. SDR displays never get one.
    var overlays: [CGDirectDisplayID: Overlay] = [:]
    var device: MTLDevice!
    // Shared by every overlay. MTKView.delegate is weak, so the app keeps it alive.
    var renderer: Renderer!
    var shouldBeActive = false  // tracks user intent across sleep/lock cycles and display changes
    var boostLevel: Double = usesGamma ? 2.2 : 2.0
    // The two methods use different scales, so each keeps its own saved level
    let boostLevelKey = usesGamma ? "gammaGain" : "boostLevel"
    var hotkeyRef: EventHotKeyRef?
    var watchdogTimer: Timer?
    var overlayRefreshTimer: Timer?

    // The boost drives the backlight hard, so it pauses on battery by default.
    // `resumeOnPower` records that the pause, not the user, turned it off.
    let pauseOnBatteryKey = "pauseOnBattery"
    var pauseOnBattery = true
    var resumeOnPower = false
    var wasOnBattery = false
    var powerSource: CFRunLoopSource?
    var pauseOnBatteryItem: NSMenuItem!

    var screenshotTap: CFMachPort?
    var didRequestScreenshotPermission = false
    var screenshotPermissionWatch: Timer?
    var screenshotPermissionItem: NSMenuItem!
    var loginItem: NSMenuItem!
    var suppressedForScreenshot = false
    var screenshotRestoreTimer: Timer?

    var toggleItem: NSMenuItem!
    var shortcutItem: NSMenuItem!
    var levelSlider: NSSlider!
    var levelLabel: NSTextField!
    // Read each time the menu opens, since the brightness keys change it
    var white: (nits: Double, headroom: Double)?
    // The user tested gamma gains up to 3.0. The multiply overlay keeps upstream's 4x.
    let maxLevel = usesGamma ? GammaBoost.maxGain : 4.0

    var isActive: Bool { !overlays.isEmpty }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            fputs("No Metal device\n", stderr); exit(1)
        }
        device = dev
        renderer = Renderer(device: dev)

        // The last level picked from the menu survives relaunches
        let saved = UserDefaults.standard.double(forKey: boostLevelKey)
        if saved >= 1.0 { boostLevel = usesGamma ? min(saved, GammaBoost.maxGain) : saved }

        // A level on the command line overrides it for this run. It can sit
        // anywhere, so `--off 2.2` and `2.2 --off` both work. The upper bound is
        // applied per display, since each has its own EDR headroom. In gamma
        // mode the level is the table gain, from 1.0 to 3.0.
        if let v = CommandLine.arguments.dropFirst().compactMap(Double.init).first {
            boostLevel = usesGamma ? min(max(v, 1.0), GammaBoost.maxGain) : max(v, 1.0)
        }

        setupStatusBar()
        registerGlobalHotkey()
        observeSleepWake()
        fputs(usesGamma ? "Boost method: gamma table\n" : "Boost method: multiply overlay\n", stderr)
        observeScreenshots()
        if screenshotTap == nil && !usesGamma {
            fputs("Screenshot detection needs Input Monitoring access (System Settings > Privacy & Security > Input Monitoring)\n", stderr)
        }
        fputs("XDR Boost ready — click menu bar icon or press Ctrl+Option+Cmd+V to toggle\n", stderr)
        fputs("Emergency kill: run `xdr-boost --kill` or press Ctrl+Option+Cmd+V\n", stderr)
        logDisplays()

        // The boost starts on, so a login item brings it back after a restart.
        // `--off` starts it off. Ctrl+Option+Cmd+V or `--kill` still turns it
        // off, and on macOS 27 a crash restores the gamma table.
        if !CommandLine.arguments.contains("--off") {
            shouldBeActive = true
            activate()
        }

        if UserDefaults.standard.object(forKey: pauseOnBatteryKey) != nil {
            pauseOnBattery = UserDefaults.standard.bool(forKey: pauseOnBatteryKey)
        }
        observePowerSource()
        handlePowerChange(force: true)
    }

    // MARK: - Battery

    var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSBatteryPowerValue
    }

    func observePowerSource() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<XDRApp>.fromOpaque(context).takeUnretainedValue().handlePowerChange()
        }, context)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSource = source
    }

    /// Pauses the boost when the Mac switches to battery, and resumes it on
    /// power only if the pause turned it off. It acts on switches only, so
    /// turning the boost on by hand while on battery sticks until the next switch.
    func handlePowerChange(force: Bool = false) {
        let battery = onBattery
        guard force || battery != wasOnBattery else { return }
        wasOnBattery = battery
        if pauseOnBattery && battery {
            // Moving the power cable between a charger and a monitor reports
            // battery for under a second, so wait before pausing to avoid a flash
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.pauseOnBattery, self.onBattery, self.shouldBeActive else { return }
                self.shouldBeActive = false
                self.deactivate()
                self.resumeOnPower = true
                self.updateStatusUI()
                fputs("On battery — boost paused\n", stderr)
            }
        } else if resumeOnPower {
            shouldBeActive = true
            activate()
            fputs("Boost resumed\n", stderr)
        }
    }

    @objc func togglePauseOnBattery() {
        pauseOnBattery.toggle()
        UserDefaults.standard.set(pauseOnBattery, forKey: pauseOnBatteryKey)
        handlePowerChange(force: true)
    }

    // MARK: - Display selection

    /// Displays with EDR headroom. SDR displays report 1.0 and can't be boosted.
    func xdrScreens() -> [CGDirectDisplayID: NSScreen] {
        var result: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens where screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0 {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                result[id] = screen
            }
        }
        return result
    }

    func logDisplays() {
        for screen in NSScreen.screens {
            let edr = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
            let note = edr > 1.0 ? "" : " — no XDR, skipped"
            fputs("Display \(screen.localizedName): max EDR \(edr)x\(note)\n", stderr)
        }
        if xdrScreens().isEmpty {
            fputs("No XDR display connected — boost applies when one appears\n", stderr)
        }
    }

    // MARK: - Global Hotkey (Ctrl+Option+Cmd+V)

    func registerGlobalHotkey() {
        let hotkeyID = EventHotKeyID(signature: OSType(0x58445242), id: 1) // "XDRB"
        var ref: EventHotKeyRef?

        // Ctrl+Option+Cmd+V  (kVK_ANSI_V = 0x09)
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(controlKey | optionKey | cmdKey),
            hotkeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )

        if status == noErr {
            hotkeyRef = ref
            // Install Carbon event handler for hotkey
            var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { (_, event, userData) -> OSStatus in
                let app = Unmanaged<XDRApp>.fromOpaque(userData!).takeUnretainedValue()
                DispatchQueue.main.async { app.toggleXDR() }
                return noErr
            }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)
        } else {
            fputs("Could not register global hotkey (Ctrl+Option+Cmd+V)\n", stderr)
        }
    }

    // MARK: - Status Bar

    func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()

        toggleItem = NSMenuItem(title: "Turn On", action: #selector(toggleXDR), keyEquivalent: "b")
        toggleItem.target = self
        menu.addItem(toggleItem)

        shortcutItem = NSMenuItem(title: "Shortcut: Ctrl+Option+Cmd+V", action: nil, keyEquivalent: "")
        shortcutItem.isEnabled = false
        menu.addItem(shortcutItem)

        menu.addItem(NSMenuItem.separator())

        // A slider row: the label shows the boosted white in nits, the slider sets the gain
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 46))
        row.autoresizingMask = [.width]
        levelLabel = NSTextField(labelWithString: "")
        levelLabel.font = NSFont.menuFont(ofSize: 0)
        levelLabel.frame = NSRect(x: 20, y: 25, width: 206, height: 17)
        levelLabel.autoresizingMask = [.width]
        row.addSubview(levelLabel)
        levelSlider = NSSlider(value: boostLevel, minValue: 1.0, maxValue: maxLevel,
                               target: self, action: #selector(levelSliderChanged(_:)))
        levelSlider.isContinuous = true
        levelSlider.controlSize = .small
        levelSlider.frame = NSRect(x: 18, y: 4, width: 208, height: 18)
        levelSlider.autoresizingMask = [.width]
        levelSlider.setAccessibilityLabel("Boost level")
        row.addSubview(levelSlider)
        let levelItem = NSMenuItem()
        levelItem.view = row
        menu.addItem(levelItem)

        menu.addItem(NSMenuItem.separator())

        // Shown only while screenshot detection lacks Input Monitoring access
        screenshotPermissionItem = NSMenuItem(
            title: "Allow Screenshot Hiding…", action: #selector(requestScreenshotPermission), keyEquivalent: "")
        screenshotPermissionItem.target = self
        menu.addItem(screenshotPermissionItem)

        // Login items need an app bundle and macOS 13, so a bare CLI binary or
        // an older macOS hides this item
        loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        if #available(macOS 13, *) {
            loginItem.isHidden = Bundle.main.bundleIdentifier == nil
        } else {
            loginItem.isHidden = true
        }
        menu.addItem(loginItem)

        pauseOnBatteryItem = NSMenuItem(title: "Pause on Battery", action: #selector(togglePauseOnBattery), keyEquivalent: "")
        pauseOnBatteryItem.target = self
        menu.addItem(pauseOnBatteryItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
        updateStatusUI()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Picks up access granted while running
        observeScreenshots()
        screenshotPermissionItem.isHidden = usesGamma || screenshotTap != nil
        if #available(macOS 13, *) {
            loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        pauseOnBatteryItem.state = pauseOnBattery ? .on : .off
        white = builtInWhite()
        levelSlider.doubleValue = boostLevel
        updateLevelLabel()
    }

    /// A step-wedge test showed the gain scales light linearly up to the headroom.
    /// Past it light grays clip to white, so the label says "max", not more nits.
    func updateLevelLabel() {
        let gain = String(format: "%g×", boostLevel)
        guard let white else {
            levelLabel.stringValue = "Brightness: \(gain)"
            return
        }
        // The reading is an estimate, so round to 10 nits, or to 1 on a dim screen
        let exact = white.nits * min(boostLevel, white.headroom)
        let nits = exact < 100 ? exact.rounded() : (exact / 10).rounded() * 10
        let note = boostLevel > white.headroom ? ", max" : ""
        levelLabel.stringValue = String(format: "Brightness: %.0f nits (%@%@)", nits, gain, note)
    }

    // Starts the app at login with the boost off, like any other launch
    @objc func toggleLoginItem() {
        guard #available(macOS 13, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            fputs("Login item toggle failed: \(error)\n", stderr)
        }
        fputs("Login item: \(SMAppService.mainApp.status == .enabled ? "on" : "off")\n", stderr)
    }

    func updateStatusUI() {
        statusItem.button?.title = shouldBeActive ? "\u{2600}\u{FE0E}" : "\u{2600}"
        toggleItem.title = shouldBeActive ? "Turn Off" : (resumeOnPower ? "Turn On (Paused on Battery)" : "Turn On")
    }

    // MARK: - Watchdog & Display Changes

    func observeSleepWake() {
        // Display config changed (resolution, arrangement, external monitors)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleDisplayChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        // Restore right after wake or unlock instead of waiting up to 3 s for the watchdog
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(handleWake), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleWake),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc func handleWake(_ notification: Notification) {
        guard shouldBeActive else { return }
        fputs("\(notification.name.rawValue) — checking overlays\n", stderr)
        // Displays can still be reconfiguring right at wake, so give them a moment
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.shouldBeActive, !self.suppressedForScreenshot else { return }
            self.syncOverlays(context: "Wake")
            self.overlays.values.forEach { $0.view.draw() }
        }
    }

    // Watchdog: every 3 seconds, make sure each XDR display has a visible overlay.
    // This handles sleep/wake, lid close/open, lock/unlock — all of them.
    // It runs only while boost is wanted, so the idle app never wakes the CPU.
    func startWatchdog() {
        guard watchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, self.shouldBeActive, !self.suppressedForScreenshot else { return }
            self.syncOverlays(context: "Watchdog")
        }
        timer.tolerance = 1.0  // lets macOS coalesce the wakeup with others
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    /// Matches overlays to the connected XDR displays: drops overlays whose display
    /// left, restores hidden ones, and creates missing ones. It never rebuilds an
    /// existing overlay, because rebuilding makes the screen flash.
    func syncOverlays(context: String) {
        let screens = xdrScreens()
        for (id, overlay) in overlays where screens[id] == nil {
            overlay.gamma?.restore()
            overlay.window.orderOut(nil)
            overlays[id] = nil
            fputs("\(context) — overlay removed (display gone)\n", stderr)
        }
        for (id, screen) in screens {
            if let overlay = overlays[id] {
                if !overlay.window.isVisible {
                    overlay.view.draw()
                    overlay.window.orderFrontRegardless()
                    overlay.view.draw()
                    fputs("\(context) — overlay restored on \(screen.localizedName)\n", stderr)
                }
                if let gamma = overlay.gamma, !gamma.isApplied {
                    gamma.apply(gain: boostLevel)
                    fputs("\(context) — gamma boost re-applied on \(screen.localizedName)\n", stderr)
                }
            } else if let overlay = makeOverlay(on: screen) {
                overlays[id] = overlay
                fputs("\(context) — overlay created on \(screen.localizedName)\n", stderr)
            }
        }
        if overlays.isEmpty { stopOverlayRefresh() } else { startOverlayRefresh() }
    }

    // About 1.5 s after an overlay stops presenting, macOS frees the
    // full-screen composite behind its multiply filter and the boost vanishes
    // while EDR headroom still reads as active. Presenting the tiny frame at
    // 2 Hz keeps it well inside that window. Common modes keep it running
    // during menu tracking. In gamma mode the same refresh keeps the EDR
    // square presenting, so the headroom stays unlocked.
    func startOverlayRefresh() {
        guard overlayRefreshTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.overlays.values.forEach { $0.view.draw() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        overlayRefreshTimer = timer
    }

    func stopOverlayRefresh() {
        overlayRefreshTimer?.invalidate()
        overlayRefreshTimer = nil
    }

    @objc func handleDisplayChange() {
        guard shouldBeActive else { return }
        let screens = xdrScreens()
        var needsSync = screens.keys.contains { overlays[$0] == nil }

        // Rebuild only overlays whose display left or changed frame (resolution or
        // arrangement). Brightness changes also fire this notification but keep the
        // frame, so those overlays stay put and don't flash.
        for (id, overlay) in overlays where screens[id].map({ $0.frame != overlay.screenFrame }) ?? true {
            overlay.gamma?.restore()
            overlay.window.orderOut(nil)
            overlays[id] = nil
            needsSync = true
        }

        guard needsSync else { return }
        // Give the new display configuration a moment to settle before rebuilding
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.shouldBeActive, !self.suppressedForScreenshot else { return }
            self.syncOverlays(context: "Display changed")
        }
    }

    // MARK: - Screenshot suppression
    //
    // The overlay uses a `multiply` compositing filter, which can't be excluded
    // from screen capture without turning the shot black (see makeOverlay). So to
    // keep screenshots looking normal we briefly hide the overlays while a capture
    // is in progress, then restore them.
    //
    // Detection: a listen-only event tap watches for the system screenshot
    // shortcuts (⌘⇧3/4/5/6, with or without ⌃ for the clipboard). A listen-only
    // tap needs Input Monitoring access. An NSEvent global key monitor needs
    // Accessibility instead, and it installs without access but never receives
    // events. Creating the tap fails without access, so a live tap doubles as
    // the permission check.

    func observeScreenshots() {
        // Screenshots capture pixels before the gamma table, so gamma mode needs
        // no hiding. Only create the tap once access exists, so launching never prompts.
        guard !usesGamma, screenshotTap == nil,
              CGPreflightListenEventAccess() || AXIsProcessTrusted() else { return }
        let keyDownMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: keyDownMask,
            callback: { _, type, event, userInfo in
                if let userInfo {
                    let app = Unmanaged<XDRApp>.fromOpaque(userInfo).takeUnretainedValue()
                    app.handleScreenshotTapEvent(type: type, event: event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        screenshotTap = tap
        fputs("Screenshot detection on\n", stderr)
    }

    func handleScreenshotTapEvent(type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS turns off a tap whose callback stalls, so switch it back on
            if let screenshotTap {
                CGEvent.tapEnable(tap: screenshotTap, enable: true)
            }
        case .keyDown:
            // keyCodes: 3 = 20, 4 = 21, 5 = 23, 6 = 22
            let shotKeys: Set<Int64> = [20, 21, 23, 22]
            let flags = event.flags
            if flags.contains(.maskCommand), flags.contains(.maskShift),
               !flags.contains(.maskAlternate),
               shotKeys.contains(event.getIntegerValueField(.keyboardEventKeycode)) {
                suppressForScreenshot()
            }
        default:
            break
        }
    }

    /// Asks for Input Monitoring the first time boost turns on, since hiding
    /// the boost for screenshots only matters then. macOS shows its prompt
    /// once per app, so the menu item is the way in after that.
    func requestScreenshotPermissionIfNeeded() {
        guard !usesGamma, screenshotTap == nil, !didRequestScreenshotPermission else { return }
        didRequestScreenshotPermission = true
        _ = CGRequestListenEventAccess()
        watchForScreenshotPermission()
    }

    /// Starts detection as soon as access is granted in System Settings.
    /// Gives up after two minutes.
    func watchForScreenshotPermission() {
        screenshotPermissionWatch?.invalidate()
        var checks = 0
        screenshotPermissionWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            checks += 1
            self.observeScreenshots()
            if self.screenshotTap != nil || checks >= 60 {
                timer.invalidate()
                self.screenshotPermissionWatch = nil
            }
        }
    }

    @objc func requestScreenshotPermission() {
        // Adds the app to the Input Monitoring list (prompting once), then
        // opens that pane so the user can switch it on.
        didRequestScreenshotPermission = true
        _ = CGRequestListenEventAccess()
        watchForScreenshotPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    func suppressForScreenshot() {
        guard !usesGamma, isActive, !suppressedForScreenshot else { return }
        suppressedForScreenshot = true
        for overlay in overlays.values { overlay.window.orderOut(nil) }
        fputs("Screenshot detected — overlay hidden\n", stderr)
        scheduleScreenshotRestore()
    }

    // Matches the interactive screenshot UI process. The bundle id has moved
    // around between macOS versions (e.g. Tahoe), so fall back to the bundle/
    // executable path — otherwise a renamed id breaks detection and the overlay
    // gets restored mid-capture (which is what corrupts ⌘⇧4-Space window shots).
    func isCaptureUI(_ app: NSRunningApplication) -> Bool {
        let captureBundleIDs: Set = [
            "com.apple.screencaptureui",
            "com.apple.screenshot",
            "com.apple.screenshot.launcher",  // Screenshot.app on macOS 27
        ]
        if let id = app.bundleIdentifier, captureBundleIDs.contains(id) {
            return true
        }
        // Only trust the path for Apple's apps on the system volume: a bare
        // "screenshot" match also caught third-party apps that stay running,
        // keeping the overlay hidden until the 30 s cap after every capture.
        let path = (app.bundleURL ?? app.executableURL)?.path.lowercased() ?? ""
        guard path.hasPrefix("/system/") else { return false }
        return path.contains("screencaptureui") || path.contains("screenshot")
    }

    /// True while Apple's capture tools show a window above normal app levels.
    /// screencaptureui stays running between captures with only a status-level
    /// window, so its process alone kept the boost hidden until the 30 s cap.
    /// Region and window picks run in /usr/sbin/screencapture, which is not an
    /// app, so it is matched by window owner name. Owner and layer need no
    /// Screen Recording access.
    func captureInProgress() -> Bool {
        let uiPIDs = Set(NSWorkspace.shared.runningApplications.filter { isCaptureUI($0) }.map { $0.processIdentifier })
        let minLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            guard let layer = window[kCGWindowLayer as String] as? Int, layer >= minLayer else { return false }
            let pid = window[kCGWindowOwnerPID as String] as? pid_t ?? -1
            let owner = window[kCGWindowOwnerName as String] as? String ?? ""
            return uiPIDs.contains(pid) || owner == "screencapture"
        }
    }

    func scheduleScreenshotRestore() {
        screenshotRestoreTimer?.invalidate()
        var ticks = 0
        var sawCaptureUI = false
        // Keep the overlay hidden for the WHOLE capture session. Interactive
        // captures (⌘⇧4 region, ⌘⇧4-Space window pick, ⌘⇧5 panel) spawn the
        // capture UI — wait until we've seen it appear AND go away, so a slow
        // window pick can't trigger an early restore. Instant captures (⌘⇧3/6)
        // never spawn a UI, so a ticks>=3 (~1.2s) grace covers them. The grace
        // also absorbs the brief lag before the UI first shows up. Hard cap
        // (~30s) guarantees the overlay always returns.
        screenshotRestoreTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            ticks += 1
            if self.captureInProgress() {
                sawCaptureUI = true
                return  // stay hidden while the capture UI is up
            }
            let interactiveDone = sawCaptureUI
            let instantDone = !sawCaptureUI && ticks >= 3
            if interactiveDone || instantDone || ticks > 75 {
                timer.invalidate()
                self.screenshotRestoreTimer = nil
                self.restoreAfterScreenshot()
            }
        }
    }

    func restoreAfterScreenshot() {
        guard suppressedForScreenshot else { return }
        suppressedForScreenshot = false
        guard shouldBeActive else { return }
        syncOverlays(context: "Screenshot done")
    }

    // MARK: - Toggle

    @objc func toggleXDR() {
        if shouldBeActive {
            shouldBeActive = false
            deactivate()
        } else {
            shouldBeActive = true
            activate()
        }
    }

    // Fires on every step of a drag, so the screen follows the slider
    @objc func levelSliderChanged(_ sender: NSSlider) {
        // Steps of 0.1 keep the saved level and the label short
        let level = (sender.doubleValue * 10).rounded() / 10
        guard level != boostLevel || !shouldBeActive else { return }
        boostLevel = level
        UserDefaults.standard.set(boostLevel, forKey: boostLevelKey)
        updateLevelLabel()
        if shouldBeActive {
            // Update in-place — no teardown, no flash
            for overlay in overlays.values {
                if let gamma = overlay.gamma {
                    gamma.apply(gain: boostLevel)
                    continue
                }
                let level = min(boostLevel, Double(overlay.maxEDR))
                overlay.view.clearColor = MTLClearColor(red: level, green: level, blue: level, alpha: 1.0)
                overlay.view.draw()  // force immediate frame so there's no black gap
            }
        } else {
            shouldBeActive = true
            activate()
        }
    }

    // MARK: - XDR Overlay

    func makeOverlay(on screen: NSScreen) -> Overlay? {
        let maxEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        let level = min(boostLevel, Double(maxEDR))
        var gamma: GammaBoost?
        if usesGamma {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let session = GammaBoost(display: id) else {
                fputs("Could not read an unboosted gamma table for \(screen.localizedName). Quit other apps that change display color, then try again.\n", stderr)
                return nil
            }
            gamma = session
        }
        // In gamma mode the window is a transparent 1-point square in the
        // bottom-left corner. An EDR layer on screen keeps the headroom
        // unlocked even when it draws nothing, so the square stays invisible.
        let frame = usesGamma
            ? NSRect(x: screen.frame.minX, y: screen.frame.minY, width: 1, height: 1)
            : screen.frame

        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        // Sit above every other window, including third-party input-method
        // candidate panels, which use high window levels and showed grey next
        // to the boosted desktop. The overlay is transparent, ignores mouse
        // events, and only multiplies, so covering system UI blocks nothing.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        // NOTE: Do NOT set sharingType = .none on the multiply overlay. Its
        // compositing filter is still applied during screen capture, and
        // multiplying by an excluded (black) window makes the screenshot go
        // black. The gamma-mode square has no filter, so it stays out of shots.
        if usesGamma { window.sharingType = .none }
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        // Single MTKView that both triggers EDR and provides the boost
        let boostView = MTKView(frame: NSRect(origin: .zero, size: frame.size), device: device)
        boostView.colorPixelFormat = .rgba16Float
        boostView.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        boostView.layer?.isOpaque = false
        // The boost is one uniform colour, so render it into a tiny drawable
        // that the layer stretches across the screen instead of a pool of
        // full-resolution float buffers. Frames come from the overlay refresh
        // timer and from level changes rather than the view's own display link.
        boostView.isPaused = true
        boostView.enableSetNeedsDisplay = false
        boostView.autoResizeDrawable = false
        boostView.drawableSize = CGSize(width: 16, height: 16)
        boostView.clearColor = usesGamma
            ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            : MTLClearColor(red: level, green: level, blue: level, alpha: 1.0)
        if let layer = boostView.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = true
        }
        boostView.delegate = renderer

        // Multiply compositing on the content view layer — composites with
        // the desktop content BEHIND the window, not within it
        boostView.wantsLayer = true
        window.contentView = boostView
        if !usesGamma { window.contentView?.layer?.compositingFilter = "multiply" }
        // Pin the window to this display's frame so it never drifts onto another screen
        window.setFrame(frame, display: false)
        // Draw before showing, so the window never appears without a boost frame
        boostView.draw()
        window.orderFrontRegardless()
        boostView.draw()
        gamma?.apply(gain: boostLevel)

        return Overlay(window: window, view: boostView, maxEDR: maxEDR, screenFrame: screen.frame, gamma: gamma)
    }

    func activate() {
        resumeOnPower = false
        syncOverlays(context: "XDR ON")
        startWatchdog()
        updateStatusUI()
        requestScreenshotPermissionIfNeeded()
        if overlays.isEmpty {
            fputs(xdrScreens().isEmpty
                ? "XDR ON — no XDR display connected, boost applies when one appears\n"
                : "XDR ON — no display boosted yet, retrying every 3 seconds\n", stderr)
        } else {
            let amount = usesGamma ? "gain \(boostLevel)" : "\(boostLevel)x"
            fputs("XDR ON — \(amount) on \(overlays.count) display(s)\n", stderr)
        }
    }

    func deactivate() {
        stopWatchdog()
        stopOverlayRefresh()
        for overlay in overlays.values {
            overlay.gamma?.restore()
            overlay.window.orderOut(nil)
        }
        overlays.removeAll()
        updateStatusUI()
        fputs("XDR OFF\n", stderr)
    }

    @objc func quit() {
        deactivate()
        NSApp.terminate(nil)
    }
}

// One instance per user: a second copy (the app plus a CLI run, or the
// launch agent) would stack another multiply overlay and compound the boost.
// The kernel releases the lock when the process exits, including after a crash.
let instanceLockPath = FileManager.default
    .urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("xdr-boost.lock").path
let instanceLock = open(instanceLockPath, O_CREAT | O_RDWR, 0o600)
if instanceLock >= 0, flock(instanceLock, LOCK_EX | LOCK_NB) != 0 {
    fputs("xdr-boost is already running\n", stderr)
    exit(0)  // a successful exit, so the launch agent doesn't relaunch it
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let del = XDRApp()
app.delegate = del
signal(SIGINT) { _ in exit(0) }
signal(SIGTERM) { _ in exit(0) }
app.run()
