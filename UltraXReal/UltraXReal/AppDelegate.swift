import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Text in the system language. The English text is the key.
func L(_ text: String) -> String {
    NSLocalizedString(text, comment: "")
}

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let displayManager = VirtualDisplayManager()
    private let settings = Settings.shared

    // Spatial mode components
    private var imuService: XRealIMUService?
    private var spatialTracker: SpatialTracker?
    private var spatialRenderer: SpatialRenderer?
    private var isSpatialActive = false
    private var isStarting = false
    private var hotKeyHandler: EventHandlerRef?
    private var hotKeys: [EventHotKeyRef] = []
    private var displayObserver: NSObjectProtocol?
    private var displayCheck: DispatchWorkItem?
    private var rearrangeAttempts = 0
    private var panelBlackout: LaptopPanelBlackout?
    private var tuningPanel: TrackingTuningPanel?
    private var setupGuide: SetupGuide?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "UltraXReal")
            button.image?.isTemplate = true
        }

        installHotKeyHandler()
        leaveSpatialModeWhenLocked()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        // Restore previous state
        if settings.displayWasEnabled {
            if settings.spatialMode {
                enableSpatialMode()
            } else {
                toggleStaticDisplay()
            }
        } else if !settings.setupCompleted {
            showSetupGuide()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if isSpatialActive {
            disableSpatialMode()
        }
    }

    // MARK: - Menu

    /// Rebuilt on every opening, so it always shows whether the glasses are connected.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let expert = settings.expertMode
        let staticActive = displayManager.isActive && !isSpatialActive && !isStarting
        let glassesConnected = isSpatialActive || XRealIMUService.isDeviceAvailable()

        add(statusText(glassesConnected: glassesConnected, staticActive: staticActive), to: menu, enabled: false)
        if let error = displayManager.lastError {
            add(error, to: menu, enabled: false)
        }
        menu.addItem(.separator())

        // --- What you need on the go ---
        if isSpatialActive {
            add(L("Stop Showing in Glasses"), #selector(toggleSpatialDisplay), to: menu, shortcut: "x")
        } else {
            add(L("Show Screen in Glasses"), #selector(toggleSpatialDisplay), to: menu,
                enabled: glassesConnected && !isStarting)
        }
        add(L("Center Picture"), #selector(recenterSpatial), to: menu, enabled: isSpatialActive, shortcut: "r",
            hint: L("Moves the picture to where you are looking"))
        menu.addItem(.separator())

        let laptop = addSubmenu(L("Laptop Screen"), to: menu)
        for (title, hint, asMain) in [
            (L("Dark"), L("Your desktop is only visible in the glasses"), true),
            (L("Stays On"), L("The glasses are an additional screen"), false),
        ] {
            let item = add(title, #selector(changeLaptopScreen(_:)), to: laptop,
                           checked: settings.spatialAsMainDisplay == asMain, hint: hint)
            item.representedObject = asMain
        }

        let size = addSubmenu(L("Picture Size"), to: menu)
        let percent = Int((settings.spatialDisplaySize * 100).rounded())
        var sizes = [(75, L("Small"), L("Space around the picture")),
                     (100, L("Medium"), L("Fills the view exactly")),
                     (125, L("Large"), L("Turn your head to see the edges"))]
        if expert {
            sizes = [75, 100, 125, 150, 200].map { value in
                (value, "\(value) %", sizes.first { $0.0 == value }?.2 ?? L("Turn your head to see the edges"))
            }
        } else if !sizes.contains(where: { $0.0 == percent }) {
            sizes.append((percent, "\(percent) %", L("Set in expert mode")))
        }
        for (value, title, hint) in sizes {
            add(title, #selector(changeDisplaySize(_:)), to: size, checked: value == percent, hint: hint).tag = value
        }

        let text = addSubmenu(L("Text Size"), to: menu)
        for (resolution, title, hint) in [
            (SpatialResolution.fullHD, L("Large"), L("Easiest to read")),
            (.wqhd, L("Medium"), L("More room for windows")),
            (.uhd, L("Small"), L("Most room, very small text")),
        ] {
            let item = add(expert ? "\(title) (\(resolution.pixels))" : title, #selector(changeSpatialResolution(_:)),
                           to: text, enabled: !isStarting, checked: settings.spatialResolution == resolution, hint: hint)
            item.representedObject = resolution.rawValue
        }
        menu.addItem(.separator())

        // --- Expert mode ---
        if expert {
            addExpertItems(to: menu, staticActive: staticActive)
        } else if staticActive {
            // Without expert mode there still has to be a way to turn it off
            add(L("Turn Off Ultrawide Screen"), #selector(toggleStaticDisplay), to: menu)
        }
        add(L("Expert Mode"), #selector(toggleExpertMode), to: menu, checked: expert,
            hint: L("Shows technical settings"))
        add(L("Open at Login"), #selector(toggleLaunchAtLogin), to: menu, checked: settings.launchAtLogin)
        menu.addItem(.separator())

        add(L("Setup Guide…"), #selector(showSetupGuide), to: menu, enabled: !isSpatialActive && !isStarting)
        add(L("About UltraXReal"), #selector(showAbout), to: menu)
        add(L("Quit UltraXReal"), #selector(quit), to: menu)
    }

    private func statusText(glassesConnected: Bool, staticActive: Bool) -> String {
        if isSpatialActive { return L("Your screen is in the glasses") }
        if isStarting { return L("Starting…") }
        if staticActive { return L("Ultrawide screen is on") }
        return glassesConnected ? L("Glasses connected, ready") : L("Please connect your glasses")
    }

    private func addExpertItems(to menu: NSMenu, staticActive: Bool) {
        let tracking = addSubmenu(L("Head Tracking"), to: menu)
        add(L("Fine-Tune…"), #selector(showTuningPanel), to: tracking)
        add(L("Calibrate Again…"), #selector(calibrateTracking), to: tracking, enabled: !isStarting)
        let sensitivity = addSubmenu(L("Sensitivity"), to: tracking)
        for (value, title, hint) in [
            (SpatialSensitivity.low, L("Low"), L("The picture partly follows your head")),
            (.medium, L("Normal"), L("The picture stays fixed in space")),
            (.high, L("High"), L("The picture moves against your head")),
        ] {
            let item = add(title, #selector(changeSensitivity(_:)), to: sensitivity,
                           checked: settings.spatialSensitivity == value, hint: hint)
            item.representedObject = value.rawValue
        }

        let ultrawide = addSubmenu(L("Ultrawide Without Head Tracking"), to: menu)
        add(L("Turned On"), #selector(toggleStaticDisplay), to: ultrawide, enabled: !isStarting, checked: staticActive)
        add(L("Mirror to Glasses Again"), #selector(mirrorToXReal), to: ultrawide, enabled: staticActive)
        ultrawide.addItem(.separator())
        for resolution in DisplayResolution.allCases {
            let item = add(resolution.label, #selector(changeResolution(_:)), to: ultrawide,
                           checked: settings.selectedResolution == resolution)
            item.representedObject = resolution
        }

        if displayManager.isActive, let id = displayManager.currentDisplayID {
            let readings = addSubmenu(L("Readings"), to: menu)
            if let renderer = spatialRenderer {
                add(String(format: L("Frame rate: %d fps"), renderer.fps), to: readings, enabled: false)
                add(String(format: L("Sensor: %@"), imuService?.isConnected == true ? L("connected") : L("not connected")),
                    to: readings, enabled: false)
            }
            add(String(format: L("Display ID: %d"), Int(id)), to: readings, enabled: false)
        }
        menu.addItem(.separator())
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector? = nil, to menu: NSMenu, enabled: Bool = true,
                     checked: Bool = false, shortcut: String = "", hint: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut)
        if !shortcut.isEmpty { item.keyEquivalentModifierMask = [.command, .shift] }
        item.target = self
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        if let hint {
            if #available(macOS 14.4, *) { item.subtitle = hint } else { item.toolTip = hint }
        }
        menu.addItem(item)
        return item
    }

    private func addSubmenu(_ title: String, to menu: NSMenu) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        add(title, to: menu).submenu = submenu
        return submenu
    }

    // MARK: - Static Mode Actions

    @objc private func toggleStaticDisplay() {
        // If spatial is active, disable it first
        if isSpatialActive {
            disableSpatialMode()
        }

        if displayManager.isActive {
            if let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: displayManager.currentDisplayID) {
                DisplayMirrorHelper.unmirror(displayID: xrealID)
            }
            displayManager.disable()
            settings.displayWasEnabled = false
            settings.spatialMode = false
        } else {
            displayManager.enable(resolution: settings.selectedResolution)
            settings.displayWasEnabled = true
            settings.spatialMode = false

            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.autoMirrorToXReal()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.updateIcon()
        }
    }

    private func autoMirrorToXReal() {
        guard let virtualID = displayManager.currentDisplayID else { return }
        if let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: virtualID) {
            let success = DisplayMirrorHelper.mirror(virtualDisplayID: virtualID, onto: xrealID)
            if success {
                print("Auto-mirrored virtual display \(virtualID) to XReal Air \(xrealID)")
            } else {
                print("Failed to auto-mirror to XReal Air")
            }
        } else {
            print("XReal Air display not found — use Mirror to XReal Air manually")
        }
    }

    // MARK: - Spatial Mode Actions

    @objc private func toggleSpatialDisplay() {
        if isSpatialActive {
            disableSpatialMode()
        } else if !settings.setupCompleted {
            // Nobody should sit in front of a dark laptop without knowing the way back
            showSetupGuide()
        } else {
            // If static mode is active, disable it first
            if displayManager.isActive {
                if let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: displayManager.currentDisplayID) {
                    DisplayMirrorHelper.unmirror(displayID: xrealID)
                }
                displayManager.disable()

                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.enableSpatialMode()
                }
            } else {
                enableSpatialMode()
            }
        }
    }

    @objc private func showSetupGuide() {
        guard !isSpatialActive, !isStarting else { return }
        if setupGuide == nil {
            let guide = SetupGuide(onStart: { [weak self] in
                self?.settings.setupCompleted = true
                self?.setupGuide?.close()
                self?.toggleSpatialDisplay()
            }, onClose: { [weak self] in
                // Not right away: the window is still closing
                DispatchQueue.main.async { self?.setupGuide = nil }
            })
            guide.model.onPracticing = { [weak self] practicing in
                if practicing { self?.registerHotKeys() } else { self?.unregisterHotKeys() }
            }
            setupGuide = guide
        }
        setupGuide?.show()
    }

    private func enableSpatialMode() {
        guard !isSpatialActive, !isStarting else { return }
        setupGuide?.close()

        // Without this permission the output window would just cover the glasses in black
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            DispatchQueue.main.async { [weak self] in
                self?.showScreenRecordingAlert()
            }
            return
        }

        // Every pair of glasses has its own sensor error: offer the calibration once
        if let serial = XRealIMUService.connectedSerial(),
           XRealIMUService.storedGyroCorrection(serial: serial) == nil,
           !UserDefaults.standard.bool(forKey: "calibrationOffered.\(serial)") {
            DispatchQueue.main.async { [weak self] in
                self?.offerCalibration(serial: serial)
            }
            return
        }

        isStarting = true

        // 1. Create large canvas virtual display
        let resolution = settings.spatialResolution
        displayManager.enableSpatialCanvas(width: UInt32(resolution.width), height: UInt32(resolution.height),
                                           pixelScale: UInt32(resolution.pixelScale))

        // 2. Wait for display, then set up the spatial pipeline
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.isStarting else { return }
            guard let virtualID = self.displayManager.currentDisplayID else {
                self.failSpatialMode(L("The virtual screen could not be created."))
                return
            }

            // Unmirror XReal Air — spatial mode renders directly
            if let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: virtualID) {
                DisplayMirrorHelper.unmirror(displayID: xrealID)
            }

            guard let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: virtualID) else {
                self.failSpatialMode(L("The glasses show no picture. Unplug them, plug them in again and try once more."))
                return
            }
            self.applySpatialLayout(canvasID: virtualID, glassesID: xrealID)

            // 3. Start IMU
            let imu = XRealIMUService()
            guard imu.start() else {
                self.failSpatialMode(L("The head tracking sensor could not be opened. Unplug the glasses, plug them in again and try once more."))
                return
            }
            self.imuService = imu

            // 4. Start spatial tracker
            let tracker = SpatialTracker(imuService: imu)
            self.spatialTracker = tracker
            self.applyTrackingOptions()

            // 5. Start renderer
            let renderer = SpatialRenderer(
                virtualDisplayID: virtualID,
                spatialTracker: tracker,
                canvasWidth: resolution.width * resolution.pixelScale,
                canvasHeight: resolution.height * resolution.pixelScale
            )
            renderer.onFailure = { [weak self] message in
                self?.failSpatialMode(message)
            }
            // Only go dark once the desktop is really visible in the glasses
            renderer.onFirstFrame = { [weak self] in
                guard let self, self.isSpatialActive, self.settings.spatialAsMainDisplay else { return }
                let blackout = LaptopPanelBlackout(canvasID: virtualID)
                blackout.start()
                self.panelBlackout = blackout
                #if DEBUG
                // Test hook for the watchdog: hang the main thread after N seconds
                let hang = UserDefaults.standard.double(forKey: "spatialDebugHangAfter")
                if hang > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + hang) { Thread.sleep(forTimeInterval: 60) } }
                #endif
            }
            renderer.start()
            self.spatialRenderer = renderer

            self.isStarting = false
            self.isSpatialActive = true
            self.registerHotKeys()
            self.watchDisplays(canvasID: virtualID, glassesID: xrealID)
            self.settings.displayWasEnabled = true
            self.settings.spatialMode = true

            self.updateIcon()

            // Auto-recenter after a short delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                tracker.recenter()
            }
        }
    }

    private func offerCalibration(serial: String) {
        let alert = NSAlert()
        alert.messageText = L("Calibrate these glasses?")
        alert.informativeText = L("This takes about 10 seconds and keeps the picture from drifting sideways. It is only needed once per pair of glasses.")
        alert.addButton(withTitle: L("Calibrate"))
        alert.addButton(withTitle: L("Skip"))
        NSApp.activate(ignoringOtherApps: true)
        let calibrate = alert.runModal() == .alertFirstButtonReturn
        UserDefaults.standard.set(true, forKey: "calibrationOffered.\(serial)")
        if calibrate {
            calibrateTracking()
        } else {
            enableSpatialMode()
        }
    }

    /// Learn the gyroscope error while the glasses lie on a table.
    @objc private func calibrateTracking() {
        // The sensor can only be opened once, and the laptop panel has to be visible
        if isSpatialActive { disableSpatialMode() }
        setupGuide?.close()

        let imu = XRealIMUService()
        guard imu.start(useStoredCorrection: false) else {
            showMessage(L("Calibration not possible"), L("The head tracking sensor could not be opened. Are the glasses connected?"))
            return
        }

        let progress = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 230, height: 20))
        progress.isIndeterminate = false
        progress.maxValue = 3
        let alert = NSAlert()
        alert.messageText = L("Lay the glasses on a table")
        alert.informativeText = L("Keep them connected and do not touch them or the table. Calibration starts by itself and takes about 10 seconds.")
        alert.accessoryView = progress
        alert.addButton(withTitle: L("Cancel"))

        // A run loop timer, because the main queue may be blocked by the modal alert
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            progress.doubleValue = Double(imu.correctionUpdates)
            if imu.correctionUpdates >= 3 { NSApp.stopModal(withCode: .OK) }
        }
        RunLoop.main.add(timer, forMode: .common)
        NSApp.activate(ignoringOtherApps: true)
        let done = alert.runModal() == .OK
        timer.invalidate()
        alert.window.orderOut(nil)
        imu.stop()
        guard done else { return }

        let finished = NSAlert()
        finished.messageText = L("Calibration finished")
        finished.informativeText = L("Put the glasses on, then show your screen in them.")
        finished.addButton(withTitle: L("Show Screen in Glasses"))
        finished.addButton(withTitle: L("Later"))
        if finished.runModal() == .alertFirstButtonReturn, !displayManager.isActive {
            enableSpatialMode()
        }
    }

    private func showMessage(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func failSpatialMode(_ message: String) {
        disableSpatialMode()
        let alert = NSAlert()
        alert.messageText = L("Your screen could not be shown in the glasses")
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showScreenRecordingAlert() {
        let alert = NSAlert()
        alert.messageText = L("Please allow screen recording")
        alert.informativeText = L("UltraXReal needs it to show your screen in the glasses. Nothing is saved or sent. Allow UltraXReal under Privacy & Security > Screen & System Audio Recording, then restart the app.")
        alert.addButton(withTitle: L("Open System Settings"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { openScreenRecordingSettings() }
    }

    private func applySpatialLayout(canvasID: CGDirectDisplayID, glassesID: CGDirectDisplayID) {
        let resolution = settings.spatialResolution
        displayManager.activateSpatialCanvasMode(width: resolution.width, height: resolution.height,
                                                 pixelScale: resolution.pixelScale)
        let arranged = settings.spatialAsMainDisplay
            ? DisplayMirrorHelper.arrangeAsMain(canvasID: canvasID, glassesID: glassesID)
            : DisplayMirrorHelper.arrangeForSpatial(canvasID: canvasID, glassesID: glassesID)
        if !arranged {
            print("[Spatial] Could not arrange displays")
        }
    }

    /// Leave spatial mode when the glasses are unplugged, and restore the layout when
    /// macOS resets it.
    private func watchDisplays(canvasID: CGDirectDisplayID, glassesID: CGDirectDisplayID) {
        rearrangeAttempts = 0
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.scheduleDisplayCheck(canvasID: canvasID, glassesID: glassesID)
        }
        scheduleDisplayCheck(canvasID: canvasID, glassesID: glassesID)
    }

    private func scheduleDisplayCheck(canvasID: CGDirectDisplayID, glassesID: CGDirectDisplayID) {
        displayCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.isSpatialActive else { return }
            guard CGDisplayIsOnline(glassesID) != 0, CGDisplayIsOnline(canvasID) != 0 else {
                self.disableSpatialMode()
                return
            }
            if CGDisplayPixelsWide(canvasID) == self.settings.spatialResolution.width,
               self.settings.spatialAsMainDisplay
                   ? DisplayMirrorHelper.isArrangedAsMain(canvasID: canvasID)
                   : DisplayMirrorHelper.isArrangedForSpatial(canvasID: canvasID) {
                self.rearrangeAttempts = 0
            } else if self.rearrangeAttempts < 3 {
                self.rearrangeAttempts += 1
                self.applySpatialLayout(canvasID: canvasID, glassesID: glassesID)
                self.scheduleDisplayCheck(canvasID: canvasID, glassesID: glassesID)
            }
        }
        displayCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: check)
    }

    /// The lock screen is not shown in the glasses, so the laptop panel has to be visible.
    private func leaveSpatialModeWhenLocked() {
        let leave: (Notification) -> Void = { [weak self] _ in
            if self?.isSpatialActive == true { self?.disableSpatialMode() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main, using: leave)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: leave)
        }
    }

    private func disableSpatialMode() {
        // First of all, make the laptop panel visible again
        panelBlackout?.stop()
        panelBlackout = nil

        displayCheck?.cancel()
        displayCheck = nil
        if let observer = displayObserver {
            NotificationCenter.default.removeObserver(observer)
            displayObserver = nil
        }
        unregisterHotKeys()

        spatialRenderer?.stop()
        spatialRenderer = nil
        spatialTracker = nil
        imuService?.stop()
        imuService = nil

        displayManager.disable()
        isStarting = false
        isSpatialActive = false
        settings.displayWasEnabled = false
        settings.spatialMode = false

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            // Back to the user's own display arrangement and mirroring
            if self?.isSpatialActive == false, self?.isStarting == false { CGRestorePermanentDisplayConfiguration() }
            self?.updateIcon()
        }
    }

    @objc private func recenterSpatial() {
        spatialTracker?.recenter()
    }

    // MARK: - Spatial Settings Actions

    @objc private func changeDisplaySize(_ sender: NSMenuItem) {
        settings.spatialDisplaySize = Double(sender.tag) / 100
        applyTrackingOptions()
    }

    @objc private func changeSpatialResolution(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let resolution = SpatialResolution(rawValue: raw),
              resolution != settings.spatialResolution else { return }
        settings.spatialResolution = resolution
        restartSpatialMode()
    }

    @objc private func changeLaptopScreen(_ sender: NSMenuItem) {
        guard let asMain = sender.representedObject as? Bool, asMain != settings.spatialAsMainDisplay else { return }
        settings.spatialAsMainDisplay = asMain
        restartSpatialMode()
    }

    private func restartSpatialMode() {
        if isSpatialActive {
            disableSpatialMode()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.isSpatialActive, !self.displayManager.isActive else { return }
                self.enableSpatialMode()
            }
        }
    }

    @objc private func changeSensitivity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let sens = SpatialSensitivity(rawValue: raw) else { return }
        settings.spatialSensitivity = sens
        applyTrackingOptions()
    }

    @objc private func showTuningPanel() {
        if tuningPanel == nil {
            tuningPanel = TrackingTuningPanel(settings: settings) { [weak self] in self?.applyTrackingOptions() }
        }
        tuningPanel?.show()
    }

    private func applyTrackingOptions() {
        var options = SpatialTracker.Options()
        options.sensitivity = settings.spatialSensitivity
        options.displaySize = CGFloat(settings.spatialDisplaySize)
        options.displayLatency = settings.spatialDisplayLatency / 1000
        options.fieldOfView = settings.spatialFieldOfView
        spatialTracker?.options = options
    }

    // MARK: - Shared Actions

    @objc private func changeResolution(_ sender: NSMenuItem) {
        guard let resolution = sender.representedObject as? DisplayResolution else { return }
        settings.selectedResolution = resolution
        if displayManager.isActive && !isSpatialActive {
            displayManager.changeResolution(resolution)
        }
    }

    @objc private func mirrorToXReal() {
        autoMirrorToXReal()
    }

    @objc private func toggleLaunchAtLogin() {
        settings.launchAtLogin.toggle()
    }

    @objc private func toggleExpertMode() {
        settings.expertMode.toggle()
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "UltraXReal",
            .applicationVersion: "2.0.0",
            .credits: NSAttributedString(
                string: L("Open-source spatial display for XReal Air glasses.\nStatic ultrawide + head-tracked floating display.\nhttps://github.com/DannyDesert/XReal-Ultrawide"),
                attributes: [.font: NSFont.systemFont(ofSize: 11)]
            )
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quit() {
        if isSpatialActive {
            disableSpatialMode()
        } else {
            displayManager.disable()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Global Hotkeys

    // Carbon hotkeys work without the Accessibility permission that a global
    // NSEvent key monitor needs. They are only registered while spatial mode is active
    // and while the setup guide lets the user try them.
    private func installHotKeyHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var hotKey = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            let app = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            let id = hotKey.id
            DispatchQueue.main.async {
                guard app.isSpatialActive else {
                    if let shortcut = SetupModel.Shortcut(rawValue: id) { app.setupGuide?.model.press(shortcut) }
                    return
                }
                if id == 1 { app.recenterSpatial() } else { app.disableSpatialMode() }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
    }

    private func registerHotKeys() {
        unregisterHotKeys()
        let keys: [(UInt32, Int, Int)] = [
            (1, kVK_ANSI_R, cmdKey | shiftKey),                 // recenter
            (2, kVK_ANSI_X, cmdKey | shiftKey),                 // leave spatial mode
        ]
        for (id, key, modifiers) in keys {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(key), UInt32(modifiers),
                                             EventHotKeyID(signature: 0x55585245, id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                hotKeys.append(ref)
            } else {
                print("[Spatial] Hotkey \(id) could not be registered: \(status)")
            }
        }
    }

    private func unregisterHotKeys() {
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys = []
    }

    // MARK: - Icon

    private func updateIcon() {
        if let button = statusItem.button {
            if isSpatialActive {
                let image = NSImage(systemSymbolName: "view.3d", accessibilityDescription: "UltraXReal Spatial")
                let config = NSImage.SymbolConfiguration(paletteColors: [.systemCyan])
                button.image = image?.withSymbolConfiguration(config)
            } else if displayManager.isActive {
                let image = NSImage(systemSymbolName: "display", accessibilityDescription: "UltraXReal Active")
                let config = NSImage.SymbolConfiguration(paletteColors: [.systemGreen])
                button.image = image?.withSymbolConfiguration(config)
            } else {
                button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "UltraXReal")
                button.image?.isTemplate = true
            }
        }
    }
}

/// Small window to adjust the tracking to the glasses while looking through them.
final class TrackingTuningPanel: NSObject {
    private let settings: Settings
    private let onChange: () -> Void
    private let panel: NSPanel
    private let latencySlider = NSSlider(value: 0, minValue: -10, maxValue: 30, target: nil, action: nil)
    private let fovSlider = NSSlider(value: 0, minValue: 40, maxValue: 54, target: nil, action: nil)
    private let latencyLabel = NSTextField(labelWithString: "")
    private let fovLabel = NSTextField(labelWithString: "")

    init(settings: Settings, onChange: @escaping () -> Void) {
        self.settings = settings
        self.onChange = onChange
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 270),
                        styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        super.init()

        for slider in [latencySlider, fovSlider] {
            slider.target = self
            slider.action = #selector(sliderChanged)
            slider.isContinuous = true
            slider.widthAnchor.constraint(equalToConstant: 400).isActive = true
        }
        let latencyHint = NSTextField(wrappingLabelWithString: L("Shake your head slightly. Picture moves with your head: increase. Picture moves against it: decrease."))
        let fovHint = NSTextField(wrappingLabelWithString: L("Turn your head slowly. Picture moves with your head: decrease. Picture moves against it: increase."))
        for hint in [latencyHint, fovHint] {
            hint.textColor = .secondaryLabelColor
            hint.preferredMaxLayoutWidth = 400
        }
        let reset = NSButton(title: L("Reset"), target: self, action: #selector(resetValues))

        let stack = NSStackView(views: [latencyLabel, latencySlider, latencyHint, fovLabel, fovSlider, fovHint, reset])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(20, after: latencyHint)
        stack.setCustomSpacing(16, after: fovHint)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        panel.title = L("Fine-Tune Head Tracking")
        panel.contentView = stack
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        refresh()
    }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        latencySlider.doubleValue = settings.spatialDisplayLatency
        fovSlider.doubleValue = settings.spatialFieldOfView
        latencyLabel.stringValue = String(format: L("Latency compensation: %.1f ms"), settings.spatialDisplayLatency)
        fovLabel.stringValue = String(format: L("Field of view: %.1f°"), settings.spatialFieldOfView)
    }

    @objc private func sliderChanged() {
        settings.spatialDisplayLatency = (latencySlider.doubleValue * 2).rounded() / 2
        settings.spatialFieldOfView = (fovSlider.doubleValue * 10).rounded() / 10
        refresh()
        onChange()
    }

    @objc private func resetValues() {
        settings.spatialDisplayLatency = Settings.defaultDisplayLatency
        settings.spatialFieldOfView = Settings.defaultFieldOfView
        refresh()
        onChange()
    }
}
