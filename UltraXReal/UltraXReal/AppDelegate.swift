import AppKit
import Carbon.HIToolbox
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let displayManager = VirtualDisplayManager()
    private let settings = Settings.shared

    // Spatial mode components
    private var imuService: XRealIMUService?
    private var spatialTracker: SpatialTracker?
    private var spatialRenderer: SpatialRenderer?
    private var isSpatialActive = false
    private var hotKeyHandler: EventHandlerRef?
    private var hotKeys: [EventHotKeyRef] = []
    private var displayObserver: NSObjectProtocol?
    private var displayCheck: DispatchWorkItem?
    private var rearrangeAttempts = 0
    private var panelBlackout: LaptopPanelBlackout?
    private var tuningPanel: TrackingTuningPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "UltraXReal")
            button.image?.isTemplate = true
        }

        installHotKeyHandler()
        leaveSpatialModeWhenLocked()
        buildMenu()

        // Restore previous state
        if settings.displayWasEnabled {
            if settings.spatialMode {
                enableSpatialMode()
            } else {
                toggleStaticDisplay()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if isSpatialActive {
            disableSpatialMode()
        }
    }

    private func buildMenu() {
        let menu = NSMenu()

        // --- Mode Section ---
        let imuAvailable = XRealIMUService.isDeviceAvailable()

        // Static mode toggle
        let staticTitle = (displayManager.isActive && !isSpatialActive) ? "Disable Ultrawide" : "Enable Ultrawide (Static)"
        let staticItem = NSMenuItem(title: staticTitle, action: #selector(toggleStaticDisplay), keyEquivalent: "e")
        staticItem.target = self
        if displayManager.isActive && !isSpatialActive {
            staticItem.state = .on
        }
        menu.addItem(staticItem)

        // Spatial mode toggle
        let spatialTitle = isSpatialActive ? "Disable Spatial (Cmd+Shift+X)" : "Enable Spatial (Floating)"
        let spatialItem = NSMenuItem(title: spatialTitle, action: #selector(toggleSpatialDisplay), keyEquivalent: "s")
        spatialItem.target = self
        if isSpatialActive {
            spatialItem.state = .on
        }
        if !imuAvailable && !isSpatialActive {
            spatialItem.isEnabled = false
            spatialItem.toolTip = "Connect XReal Air via USB-C to enable spatial mode (IMU not detected)"
        }
        menu.addItem(spatialItem)

        menu.addItem(NSMenuItem.separator())

        // --- Resolution submenu (for static mode) ---
        let resMenu = NSMenu()
        for resolution in DisplayResolution.allCases {
            let item = NSMenuItem(title: resolution.label, action: #selector(changeResolution(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = resolution
            if settings.selectedResolution == resolution {
                item.state = .on
            }
            resMenu.addItem(item)
        }
        let resItem = NSMenuItem(title: "Resolution", action: nil, keyEquivalent: "")
        resItem.submenu = resMenu
        resItem.isEnabled = !isSpatialActive  // Disabled during spatial mode
        menu.addItem(resItem)

        // Mirror (static mode only)
        let mirrorItem = NSMenuItem(title: "Mirror to XReal Air", action: #selector(mirrorToXReal), keyEquivalent: "")
        mirrorItem.target = self
        mirrorItem.isEnabled = displayManager.isActive && !isSpatialActive
        menu.addItem(mirrorItem)

        menu.addItem(NSMenuItem.separator())

        // --- Spatial Settings submenu ---
        let spatialMenu = NSMenu()

        // Recenter
        let recenterItem = NSMenuItem(title: "Recenter (Cmd+Shift+R)", action: #selector(recenterSpatial), keyEquivalent: "")
        recenterItem.target = self
        recenterItem.isEnabled = isSpatialActive
        spatialMenu.addItem(recenterItem)

        spatialMenu.addItem(NSMenuItem.separator())

        let mainItem = NSMenuItem(title: "Main Display in Glasses (Laptop Dark)", action: #selector(toggleSpatialAsMain), keyEquivalent: "")
        mainItem.target = self
        mainItem.state = settings.spatialAsMainDisplay ? .on : .off
        spatialMenu.addItem(mainItem)

        let calibrateItem = NSMenuItem(title: "Calibrate Tracking…", action: #selector(calibrateTracking), keyEquivalent: "")
        calibrateItem.target = self
        spatialMenu.addItem(calibrateItem)

        // Display size
        let sizeMenu = NSMenu()
        for percent in [75, 100, 125, 150, 200] {
            let title = percent == 100 ? "100% (fits view)" : "\(percent)%"
            let item = NSMenuItem(title: title, action: #selector(changeDisplaySize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = percent
            if Int((settings.spatialDisplaySize * 100).rounded()) == percent { item.state = .on }
            sizeMenu.addItem(item)
        }
        let sizeItem = NSMenuItem(title: "Display Size", action: nil, keyEquivalent: "")
        sizeItem.submenu = sizeMenu
        spatialMenu.addItem(sizeItem)

        // Resolution of the floating display
        let spatialResMenu = NSMenu()
        for resolution in SpatialResolution.allCases {
            let item = NSMenuItem(title: resolution.label, action: #selector(changeSpatialResolution(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = resolution.rawValue
            if settings.spatialResolution == resolution { item.state = .on }
            spatialResMenu.addItem(item)
        }
        let spatialResItem = NSMenuItem(title: "Display Resolution", action: nil, keyEquivalent: "")
        spatialResItem.submenu = spatialResMenu
        spatialMenu.addItem(spatialResItem)

        // Sensitivity
        let sensMenu = NSMenu()
        for sens in SpatialSensitivity.allCases {
            let item = NSMenuItem(title: sens.rawValue.capitalized, action: #selector(changeSensitivity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sens.rawValue
            if settings.spatialSensitivity == sens { item.state = .on }
            sensMenu.addItem(item)
        }
        let sensItem = NSMenuItem(title: "Sensitivity", action: nil, keyEquivalent: "")
        sensItem.submenu = sensMenu
        spatialMenu.addItem(sensItem)

        let tuneItem = NSMenuItem(title: "Fine-Tune Tracking…", action: #selector(showTuningPanel), keyEquivalent: "")
        tuneItem.target = self
        spatialMenu.addItem(tuneItem)

        // Lean-to-Zoom toggle
        let zoomItem = NSMenuItem(title: "Lean-to-Zoom", action: #selector(toggleLeanToZoom(_:)), keyEquivalent: "")
        zoomItem.target = self
        zoomItem.state = settings.leanToZoomEnabled ? .on : .off
        spatialMenu.addItem(zoomItem)

        let spatialSettingsItem = NSMenuItem(title: "Spatial Settings", action: nil, keyEquivalent: "")
        spatialSettingsItem.submenu = spatialMenu
        menu.addItem(spatialSettingsItem)

        menu.addItem(NSMenuItem.separator())

        // --- General Settings ---
        let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = settings.launchAtLogin ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(NSMenuItem.separator())

        // --- Status info ---
        if isSpatialActive, let renderer = spatialRenderer {
            let fpsItem = NSMenuItem(title: "Spatial: Active (\(renderer.fps) fps)", action: nil, keyEquivalent: "")
            fpsItem.isEnabled = false
            menu.addItem(fpsItem)

            if let id = displayManager.currentDisplayID {
                let canvasItem = NSMenuItem(title: "Canvas: \(settings.spatialResolution.rawValue) (ID: \(id))", action: nil, keyEquivalent: "")
                canvasItem.isEnabled = false
                menu.addItem(canvasItem)
            }

            let imuItem = NSMenuItem(title: "IMU: \(imuService?.isConnected == true ? "Connected" : "Disconnected")", action: nil, keyEquivalent: "")
            imuItem.isEnabled = false
            menu.addItem(imuItem)

            menu.addItem(NSMenuItem.separator())
        } else if displayManager.isActive, let id = displayManager.currentDisplayID {
            let infoItem = NSMenuItem(title: "Display ID: \(id) — \(settings.selectedResolution.label)", action: nil, keyEquivalent: "")
            infoItem.isEnabled = false
            menu.addItem(infoItem)
            menu.addItem(NSMenuItem.separator())
        }

        if let error = displayManager.lastError {
            let errorItem = NSMenuItem(title: error, action: nil, keyEquivalent: "")
            errorItem.isEnabled = false
            menu.addItem(errorItem)
            menu.addItem(NSMenuItem.separator())
        }

        if !displayManager.isActive {
            let imuStatus = imuAvailable ? "IMU detected" : "IMU not detected"
            let tipItem = NSMenuItem(title: "Tip: Connect XReal Air via USB-C (\(imuStatus))", action: nil, keyEquivalent: "")
            tipItem.isEnabled = false
            menu.addItem(tipItem)
            menu.addItem(NSMenuItem.separator())
        }

        // About
        let aboutItem = NSMenuItem(title: "About UltraXReal", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        // Quit
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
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
            self?.buildMenu()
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

    private func enableSpatialMode() {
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

        // 1. Create large canvas virtual display
        let resolution = settings.spatialResolution
        displayManager.enableSpatialCanvas(width: UInt32(resolution.width), height: UInt32(resolution.height),
                                           pixelScale: UInt32(resolution.pixelScale))

        // 2. Wait for display, then set up the spatial pipeline
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, let virtualID = self.displayManager.currentDisplayID else {
                print("[Spatial] Failed — virtual display not created")
                return
            }

            // Unmirror XReal Air — spatial mode renders directly
            if let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: virtualID) {
                DisplayMirrorHelper.unmirror(displayID: xrealID)
            }

            guard let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: virtualID) else {
                self.failSpatialMode("The XReal Air display was not found.")
                return
            }
            self.applySpatialLayout(canvasID: virtualID, glassesID: xrealID)

            // 3. Start IMU
            let imu = XRealIMUService()
            guard imu.start() else {
                self.failSpatialMode("The head tracking sensor could not be opened.")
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

            self.isSpatialActive = true
            self.registerHotKeys()
            self.watchDisplays(canvasID: virtualID, glassesID: xrealID)
            self.settings.displayWasEnabled = true
            self.settings.spatialMode = true

            self.updateIcon()
            self.buildMenu()

            // Auto-recenter after a short delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                tracker.recenter()
            }
        }
    }

    private func offerCalibration(serial: String) {
        let alert = NSAlert()
        alert.messageText = "Calibrate these glasses?"
        alert.informativeText = "This takes about 10 seconds and keeps the display from drifting sideways. It is only needed once per pair of glasses."
        alert.addButton(withTitle: "Calibrate")
        alert.addButton(withTitle: "Skip")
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

        let imu = XRealIMUService()
        guard imu.start(useStoredCorrection: false) else {
            showMessage("Calibration not possible", "The head tracking sensor could not be opened. Are the glasses connected?")
            return
        }

        let progress = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 230, height: 20))
        progress.isIndeterminate = false
        progress.maxValue = 3
        let alert = NSAlert()
        alert.messageText = "Lay the glasses on a table"
        alert.informativeText = "Keep them connected and do not touch them or the table. Calibration starts by itself and takes about 10 seconds."
        alert.accessoryView = progress
        alert.addButton(withTitle: "Cancel")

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
        finished.messageText = "Calibration finished"
        finished.informativeText = "Put the glasses on before you start spatial mode."
        finished.addButton(withTitle: "Start Spatial Mode")
        finished.addButton(withTitle: "Later")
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
        alert.messageText = "Spatial mode could not be started"
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showScreenRecordingAlert() {
        let alert = NSAlert()
        alert.messageText = "Screen recording permission required"
        alert.informativeText = "Spatial mode needs to capture the virtual display. Allow UltraXReal under Privacy & Security > Screen & System Audio Recording, then restart the app."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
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
        isSpatialActive = false
        settings.displayWasEnabled = false
        settings.spatialMode = false

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            // Back to the user's own display arrangement and mirroring
            if self?.isSpatialActive == false { CGRestorePermanentDisplayConfiguration() }
            self?.updateIcon()
            self?.buildMenu()
        }
    }

    @objc private func recenterSpatial() {
        spatialTracker?.recenter()
    }

    // MARK: - Spatial Settings Actions

    @objc private func changeDisplaySize(_ sender: NSMenuItem) {
        settings.spatialDisplaySize = Double(sender.tag) / 100
        applyTrackingOptions()
        buildMenu()
    }

    @objc private func changeSpatialResolution(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let resolution = SpatialResolution(rawValue: raw),
              resolution != settings.spatialResolution else { return }
        settings.spatialResolution = resolution
        buildMenu()
        restartSpatialMode()
    }

    @objc private func toggleSpatialAsMain() {
        settings.spatialAsMainDisplay.toggle()
        buildMenu()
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
        buildMenu()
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
        options.leanToZoomEnabled = settings.leanToZoomEnabled
        options.displayLatency = settings.spatialDisplayLatency / 1000
        options.fieldOfView = settings.spatialFieldOfView
        spatialTracker?.options = options
    }

    @objc private func toggleLeanToZoom(_ sender: NSMenuItem) {
        settings.leanToZoomEnabled.toggle()
        applyTrackingOptions()
        buildMenu()
    }

    // MARK: - Shared Actions

    @objc private func changeResolution(_ sender: NSMenuItem) {
        guard let resolution = sender.representedObject as? DisplayResolution else { return }
        settings.selectedResolution = resolution
        if displayManager.isActive && !isSpatialActive {
            displayManager.changeResolution(resolution)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.buildMenu()
        }
    }

    @objc private func mirrorToXReal() {
        autoMirrorToXReal()
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        settings.launchAtLogin.toggle()
        sender.state = settings.launchAtLogin ? .on : .off
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "UltraXReal",
            .applicationVersion: "2.0.0",
            .credits: NSAttributedString(
                string: "Open-source spatial display for XReal Air glasses.\nStatic ultrawide + head-tracked floating display.\nhttps://github.com/DannyDesert/XReal-Ultrawide",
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
    // NSEvent key monitor needs. They are only registered while spatial mode is active.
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
                if id == 1 {
                    app.recenterSpatial()
                } else if app.isSpatialActive {
                    app.disableSpatialMode()
                }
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
        let latencyHint = NSTextField(wrappingLabelWithString: "Shake your head slightly. Display moves with your head: increase. Display moves against it: decrease.")
        let fovHint = NSTextField(wrappingLabelWithString: "Turn your head slowly. Display moves with your head: decrease. Display moves against it: increase.")
        for hint in [latencyHint, fovHint] {
            hint.textColor = .secondaryLabelColor
            hint.preferredMaxLayoutWidth = 400
        }
        let reset = NSButton(title: "Reset", target: self, action: #selector(resetValues))

        let stack = NSStackView(views: [latencyLabel, latencySlider, latencyHint, fovLabel, fovSlider, fovHint, reset])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(20, after: latencyHint)
        stack.setCustomSpacing(16, after: fovHint)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        panel.title = "Fine-Tune Tracking"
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
        latencyLabel.stringValue = String(format: "Latency compensation: %.1f ms", settings.spatialDisplayLatency)
        fovLabel.stringValue = String(format: "Field of view: %.1f°", settings.spatialFieldOfView)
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
