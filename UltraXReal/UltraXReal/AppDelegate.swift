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
    /// The displays sleep: macOS then ends the screen recording, which is no error.
    private var screensAsleep = false
    private var recordingLostWhileAsleep = false
    private var lastScreenWake: CFTimeInterval = 0
    private var restartedAfterWake = false
    private var headActivity: HeadActivityMonitor?
    private var panelBlackout: PanelBlackout?
    private var glassesBlank: GlassesBlank?
    /// Set while the displays are being restored or another mode is about to start.
    private var blankHeld = false
    /// Identifies the running mode change; older ones stop when it changes.
    private var currentTransition: UUID?
    private var tuningPanel: TrackingTuningPanel?
    private var setupGuide: SetupGuide?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        updateIcon()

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

        // Glasses plugged in or out
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateGlassesBlank()
            self?.keepSensorRunning()
        }
        updateGlassesBlank()
        keepSensorRunning()
    }

    // MARK: - Sensor

    /// Calibrations open the sensor themselves; it can only be opened once.
    private var sensorReleased = false
    private var sensorRetry: DispatchWorkItem?

    /// The sensor runs whenever the glasses are connected, also while they only lie on the
    /// table: that is when it learns its error at the current temperature. Without this it
    /// would hardly ever learn, since the glasses are always moving while worn.
    private func keepSensorRunning(attempt: Int = 0) {
        sensorRetry?.cancel()
        sensorRetry = nil
        guard settings.setupCompleted, !sensorReleased, imuService?.isRunning != true else { return }
        imuService?.stop()
        imuService = nil
        guard spatialTracker == nil, XRealIMUService.isDeviceAvailable() else { return }
        let imu = XRealIMUService()
        if imu.start() {
            imuService = imu
        } else if attempt < 5 {
            // Right after plugging in or waking up the sensor may not answer yet
            let retry = DispatchWorkItem { [weak self] in self?.keepSensorRunning(attempt: attempt + 1) }
            sensorRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: retry)
        }
    }

    private func releaseSensor() {
        sensorReleased = true
        sensorRetry?.cancel()
        if spatialTracker == nil {
            imuService?.stop()
            imuService = nil
        }
    }

    private func resumeSensor() {
        sensorReleased = false
        keepSensorRunning()
    }

    /// What the laptop and the glasses show right now; nil in the static ultrawide mode.
    private var currentMode: ViewMode? {
        if isSpatialActive || isStarting { return settings.glassesMode }
        return displayManager.isActive ? nil : .laptopOnly
    }

    /// In the "laptop only" mode the glasses are black while they are connected.
    private func updateGlassesBlank() {
        let glasses = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: displayManager.currentDisplayID)
        let wanted = settings.setupCompleted && currentMode == .laptopOnly && !settings.displayWasEnabled
            && !blankHeld && glasses != nil
        if wanted, glassesBlank?.glassesID == glasses { return }
        glassesBlank?.stop()
        glassesBlank = nil
        if wanted, let glasses { glassesBlank = GlassesBlank(glassesID: glasses) }
        updateIcon()
    }

    private func stopGlassesBlank() {
        glassesBlank?.stop()
        glassesBlank = nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        if isSpatialActive {
            disableSpatialMode()
        }
        imuService?.stop()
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

        // --- What the laptop and the glasses show ---
        let mode = currentMode
        for (value, title, hint) in [
            (ViewMode.laptopOnly, L("Laptop Only"), L("The glasses stay dark")),
            (.glassesOnly, L("Glasses Only"), L("Your desktop is only visible in the glasses")),
            (.mirror, L("Same Picture on Both"), L("The glasses show your laptop screen")),
            (.extended, L("Glasses as Second Screen"), L("The glasses are an additional screen")),
        ] {
            let usable = value == .laptopOnly ? !isStarting : glassesConnected && !isStarting
            let item = add(title, #selector(selectMode(_:)), to: menu, enabled: usable, checked: mode == value,
                           shortcut: value == .laptopOnly && isSpatialActive ? "x" : "", hint: hint)
            item.representedObject = value.rawValue
            item.image = NSImage(systemSymbolName: value.symbol, accessibilityDescription: nil)
        }
        menu.addItem(.separator())
        add(L("Center Picture"), #selector(recenterSpatial), to: menu, enabled: isSpatialActive, shortcut: "r",
            hint: L("Moves the picture to where you are looking"))
        add(L("Travel Mode"), #selector(toggleTravelMode), to: menu, checked: settings.travelMode,
            hint: L("Brings the picture back in front of you in curves"))
        menu.addItem(.separator())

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

        let screens = addSubmenu(L("Screens"), to: menu)
        for (count, title, hint) in [(1, L("One Screen"), L("One screen in front of you")),
                                     (2, L("Two Screens"), L("Side by side, turn your head to switch")),
                                     (3, L("Three Screens"), L("Left, middle and right of you"))] {
            add(title, #selector(changeMonitorCount(_:)), to: screens, enabled: !isStarting,
                checked: settings.monitorCount == count, hint: hint).tag = count
        }
        screens.addItem(.separator())
        add(L("Curved Around You"), #selector(toggleCurvedMonitors), to: screens,
            enabled: settings.monitorCount > 1, checked: settings.monitorCurvature > 0,
            hint: L("Every screen faces you when you turn to it"))
        add(L("Curved Screens"), #selector(toggleCurvedScreens), to: screens, checked: settings.screenBend > 0,
            hint: L("Like a curved monitor: every part is equally far away"))
        if settings.glassesMode == .mirror {
            add(L("Same Picture on Both always shows one screen"), to: screens, enabled: false)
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
            stopGlassesBlank()
            displayManager.enable(resolution: settings.selectedResolution)
            settings.displayWasEnabled = true
            settings.spatialMode = false

            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.autoMirrorToXReal()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.updateGlassesBlank()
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
            releaseSensor()
            let guide = SetupGuide(onStart: { [weak self] in
                self?.settings.setupCompleted = true
                self?.setupGuide?.close()
                self?.toggleSpatialDisplay()
            }, onClose: { [weak self] in
                // Not right away: the window is still closing
                DispatchQueue.main.async {
                    self?.setupGuide = nil
                    self?.resumeSensor()
                }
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
        blankHeld = false

        // Without this permission the output window would just cover the glasses in black
        guard CGPreflightScreenCaptureAccess() else {
            updateGlassesBlank()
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

        show(settings.glassesMode)
    }

    /// Show a glasses mode, starting from "laptop only" or switching from another glasses
    /// mode. Only what differs is rebuilt: head tracking keeps running, and the canvas and the
    /// renderer stay when both modes use the canvas.
    private func show(_ mode: ViewMode) {
        let wasActive = isSpatialActive
        let transition = UUID()
        currentTransition = transition
        isStarting = true
        settings.glassesMode = mode
        updateIcon()

        displayCheck?.cancel()
        displayCheck = nil
        if let observer = displayObserver {
            NotificationCenter.default.removeObserver(observer)
            displayObserver = nil
        }
        panelBlackout?.stop()
        panelBlackout = nil

        // The virtual screens and the renderer only stay if the same screens are shown;
        // a missing renderer is created again further down
        let screens = mode.usesCanvas ? settings.monitorCount : 0
        let keepCanvas = mode.usesCanvas && displayManager.isActive && displayManager.canvasIDs.count == screens
        if !keepCanvas {
            spatialRenderer?.stop()
            spatialRenderer = nil
            if displayManager.isActive { displayManager.disable() }
        }

        // Start from the user's own arrangement
        if glassesBlank != nil {
            stopGlassesBlank()
        } else if wasActive {
            CGRestorePermanentDisplayConfiguration()
        }

        // 1. In the canvas modes the desktop gets a virtual screen of its own
        let resolution = settings.spatialResolution
        if mode.usesCanvas, !keepCanvas {
            displayManager.enableSpatialCanvas(count: screens, width: UInt32(resolution.width),
                                               height: UInt32(resolution.height), pixelScale: UInt32(resolution.pixelScale))
        }

        // 2. Wait until the displays have settled, then set up what is missing
        let start = CACurrentMediaTime()
        func ready() -> Bool {
            let canvasIDs = displayManager.canvasIDs
            if mode.usesCanvas, canvasIDs.count != screens || canvasIDs.contains(where: { CGDisplayIsOnline($0) == 0 }) {
                return false
            }
            return DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: canvasIDs.first) != nil
        }
        func poll() {
            guard currentTransition == transition else { return }
            let waited = CACurrentMediaTime() - start
            if waited >= Self.settleTime, ready() {
                complete(mode, transition: transition, startedAt: start)
            } else if waited > 6 {
                failSpatialMode(mode.usesCanvas && displayManager.canvasIDs.count != screens
                    ? L("The virtual screen could not be created.")
                    : L("The glasses show no picture. Unplug them, plug them in again and try once more."))
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll() }
            }
        }
        poll()
    }

    /// Time for macOS to apply a restored display arrangement.
    private static let settleTime = 0.3

    private func complete(_ mode: ViewMode, transition: UUID, startedAt start: CFTimeInterval) {
        let canvasIDs = mode.usesCanvas ? displayManager.canvasIDs : []

        // The glasses are an extended display of their own; the picture is drawn into them
        if let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: canvasIDs.first) {
            DisplayMirrorHelper.unmirror(displayID: xrealID)
        }
        guard let xrealID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: canvasIDs.first) else {
            failSpatialMode(L("The glasses show no picture. Unplug them, plug them in again and try once more."))
            return
        }
        let sourceIDs = mode.usesCanvas ? canvasIDs : DisplayMirrorHelper.mirrorSource(glassesID: xrealID).map { [$0] } ?? []
        guard !sourceIDs.isEmpty else {
            failSpatialMode(L("The glasses show no picture. Unplug them, plug them in again and try once more."))
            return
        }
        applySpatialLayout(mode: mode, sourceIDs: sourceIDs, glassesID: xrealID)

        // 3. Head tracking keeps running across mode changes
        var newTracker: SpatialTracker?
        if spatialTracker == nil {
            let imu = imuService?.isRunning == true ? imuService! : XRealIMUService()
            imuService = nil
            guard imu.isRunning || imu.start() else {
                failSpatialMode(L("The head tracking sensor could not be opened. Unplug the glasses, plug them in again and try once more."))
                return
            }
            imuService = imu
            newTracker = SpatialTracker(imuService: imu)
            spatialTracker = newTracker
            applyTrackingOptions()
        }

        // 4. Renderer
        if spatialRenderer == nil, let tracker = spatialTracker {
            let resolution = settings.spatialResolution
            let size = mode.usesCanvas
                ? (resolution.width * resolution.pixelScale, resolution.height * resolution.pixelScale)
                : Self.captureSize(of: sourceIDs[0])
            let renderer = SpatialRenderer(
                sourceDisplayIDs: sourceIDs,
                spatialTracker: tracker,
                canvasWidth: size.0,
                canvasHeight: size.1
            )
            renderer.onFailure = { [weak self] message in
                self?.rendererFailed(message)
            }
            // Only go dark once the desktop is really visible in the glasses
            renderer.onFirstFrame = { [weak self] in
                guard let self, self.currentTransition == transition else { return }
                self.logTiming("first frame", since: start)
                if mode == .glassesOnly { self.blackOutPanels(canvasIDs: sourceIDs, glassesID: xrealID) }
            }
            renderer.start()
            spatialRenderer = renderer
        } else if mode == .glassesOnly {
            blackOutPanels(canvasIDs: sourceIDs, glassesID: xrealID)
        }

        isStarting = false
        isSpatialActive = true
        if headActivity == nil, let imu = imuService {
            let monitor = HeadActivityMonitor(imuService: imu)
            monitor.start()
            headActivity = monitor
        }
        registerHotKeys()
        watchDisplays(mode: mode, sourceIDs: sourceIDs, glassesID: xrealID)
        settings.displayWasEnabled = true
        settings.spatialMode = true
        updateIcon()
        logTiming("arranged", since: start)

        // Center the picture where the user looks, but only when tracking starts
        if let newTracker {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                newTracker.recenter()
            }
        }
    }

    private func blackOutPanels(canvasIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) {
        guard isSpatialActive, panelBlackout == nil else { return }
        let blackout = PanelBlackout(canvasIDs: canvasIDs, glassesID: glassesID)
        blackout.start()
        panelBlackout = blackout
        #if DEBUG
        // Test hook for the watchdog: hang the main thread after N seconds
        let hang = UserDefaults.standard.double(forKey: "spatialDebugHangAfter")
        if hang > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + hang) { Thread.sleep(forTimeInterval: 60) } }
        #endif
    }

    private func logTiming(_ step: String, since start: CFTimeInterval) {
        guard UserDefaults.standard.bool(forKey: "spatialDebugLog") else { return }
        logPublic("[Mode] %@ %@ after %.2f s", settings.glassesMode.rawValue, step, CACurrentMediaTime() - start)
    }

    /// Pixels captured from a real display: its full resolution, at most 4K wide.
    private static func captureSize(of display: CGDirectDisplayID) -> (Int, Int) {
        guard let mode = CGDisplayCopyDisplayMode(display), mode.pixelWidth > 0 else {
            return (CGDisplayPixelsWide(display), CGDisplayPixelsHigh(display))
        }
        let scale = min(1, 3840 / Double(mode.pixelWidth))
        return (Int(Double(mode.pixelWidth) * scale) & ~1, Int(Double(mode.pixelHeight) * scale) & ~1)
    }

    private func offerCalibration(serial: String) {
        let alert = NSAlert()
        alert.messageText = L("Calibrate these glasses?")
        alert.informativeText = L("This takes about 15 seconds and keeps the picture from drifting sideways. It is only needed once per pair of glasses.")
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
        releaseSensor()
        defer {
            updateGlassesBlank()
            resumeSensor()
        }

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
        alert.informativeText = L("Keep them connected and do not touch them or the table. Calibration starts by itself and takes about 15 seconds.")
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

    /// The screen recording stopped. While the displays sleep, or right after they woke up,
    /// that is expected: show the glasses mode again instead of giving up.
    private func rendererFailed(_ message: String) {
        guard isSpatialActive || isStarting else { return }
        logPublic("[Mode] Recording stopped: %@ (displays asleep: %d)", message, screensAsleep ? 1 : 0)
        if screensAsleep {
            recordingLostWhileAsleep = true
            return
        }
        if CACurrentMediaTime() - lastScreenWake < 5, !restartedAfterWake {
            restartedAfterWake = true
            restartRenderer()
            return
        }
        // The notification that the displays sleep may come a moment after the error
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.isSpatialActive || self.isStarting else { return }
            if self.screensAsleep {
                self.recordingLostWhileAsleep = true
            } else {
                self.failSpatialMode(message)
            }
        }
    }

    /// Start the picture in the glasses again, keeping the virtual screens and the mode.
    private func restartRenderer() {
        guard isSpatialActive, !isStarting else { return }
        spatialRenderer?.stop()
        spatialRenderer = nil
        show(settings.glassesMode)
    }

    private func failSpatialMode(_ message: String) {
        logPublic("[Mode] Leaving the glasses mode: %@", message)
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

    private func applySpatialLayout(mode: ViewMode, sourceIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) {
        let arranged: Bool
        switch mode {
        case .glassesOnly, .extended:
            let resolution = settings.spatialResolution
            displayManager.activateSpatialCanvasMode(width: resolution.width, height: resolution.height,
                                                     pixelScale: resolution.pixelScale)
            arranged = mode == .glassesOnly
                ? DisplayMirrorHelper.arrangeAsMain(canvasIDs: sourceIDs, glassesID: glassesID)
                : DisplayMirrorHelper.arrangeForSpatial(canvasIDs: sourceIDs, glassesID: glassesID)
        case .mirror:
            arranged = DisplayMirrorHelper.arrangeForMirror(sourceID: sourceIDs[0], glassesID: glassesID)
        case .laptopOnly:
            arranged = true
        }
        if !arranged {
            print("[Spatial] Could not arrange displays")
        }
    }

    private func isArranged(mode: ViewMode, sourceIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) -> Bool {
        let width = settings.spatialResolution.width
        switch mode {
        case .glassesOnly:
            return sourceIDs.allSatisfy { CGDisplayPixelsWide($0) == width }
                && DisplayMirrorHelper.isArrangedAsMain(canvasIDs: sourceIDs, glassesID: glassesID)
        case .extended:
            return sourceIDs.allSatisfy { CGDisplayPixelsWide($0) == width }
                && DisplayMirrorHelper.isArrangedForSpatial(canvasIDs: sourceIDs)
        case .mirror:
            return DisplayMirrorHelper.isArrangedForMirror(sourceID: sourceIDs[0], glassesID: glassesID)
        case .laptopOnly:
            return true
        }
    }

    /// Leave when the glasses are unplugged, and restore the layout when macOS resets it.
    private func watchDisplays(mode: ViewMode, sourceIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) {
        rearrangeAttempts = 0
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.scheduleDisplayCheck(mode: mode, sourceIDs: sourceIDs, glassesID: glassesID)
        }
        scheduleDisplayCheck(mode: mode, sourceIDs: sourceIDs, glassesID: glassesID)
    }

    private func scheduleDisplayCheck(mode: ViewMode, sourceIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) {
        displayCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            // While the displays sleep nothing is checked; waking up rebuilds what is needed
            guard let self, self.isSpatialActive, !self.screensAsleep else { return }
            guard CGDisplayIsOnline(glassesID) != 0, sourceIDs.allSatisfy({ CGDisplayIsOnline($0) != 0 }) else {
                logPublic("[Mode] Leaving the glasses mode: a display is gone")
                self.disableSpatialMode()
                return
            }
            if self.isArranged(mode: mode, sourceIDs: sourceIDs, glassesID: glassesID) {
                self.rearrangeAttempts = 0
            } else if self.rearrangeAttempts < 3 {
                self.rearrangeAttempts += 1
                self.applySpatialLayout(mode: mode, sourceIDs: sourceIDs, glassesID: glassesID)
                self.scheduleDisplayCheck(mode: mode, sourceIDs: sourceIDs, glassesID: glassesID)
            }
        }
        displayCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: check)
    }

    /// The lock screen is not shown in the glasses, so the laptop panel has to be visible.
    private func leaveSpatialModeWhenLocked() {
        let leave: (Notification) -> Void = { [weak self] note in
            if self?.isSpatialActive == true || self?.isStarting == true {
                logPublic("[Mode] Leaving the glasses mode: %@", note.name.rawValue)
                self?.disableSpatialMode()
            }
        }
        // macOS also reports a lock when the displays only go to sleep, even if no password
        // is needed when they wake up. Then wait and decide on waking up (see below).
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.isSpatialActive || self.isStarting else { return }
            if self.screensAsleep { return }
            // The notice that the displays sleep may come a moment later
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !self.screensAsleep, Self.isScreenLocked else { return }
                leave(note)
            }
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: leave)
        }
        let center = NSWorkspace.shared.notificationCenter
        // When the displays sleep, macOS ends the screen recording. Wait, and continue in
        // the same mode when they wake up. Locking still leaves the glasses mode (above).
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            logPublic("[Mode] Displays sleep")
            self?.screensAsleep = true
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            logPublic("[Mode] Displays woke up, recording lost: %d", self.recordingLostWhileAsleep ? 1 : 0)
            self.screensAsleep = false
            self.lastScreenWake = CACurrentMediaTime()
            self.restartedAfterWake = false
            // Give macOS a moment to show the lock screen, if a password is needed
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.screensAsleep, self.isSpatialActive || self.isStarting else { return }
                if Self.isScreenLocked {
                    // The password has to be typed on the laptop
                    logPublic("[Mode] Leaving the glasses mode: locked after the displays slept")
                    self.disableSpatialMode()
                } else if self.recordingLostWhileAsleep {
                    self.recordingLostWhileAsleep = false
                    self.restartRenderer()
                } else {
                    self.displayCheck?.perform()
                }
            }
        }
        // The USB connection pauses during sleep: close the sensor and open it again after
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.spatialTracker == nil else { return }
            self.sensorRetry?.cancel()
            self.imuService?.stop()
            self.imuService = nil
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.keepSensorRunning() }
        }
    }

    /// Whether the lock screen is shown right now.
    private static var isScreenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    private func disableSpatialMode(restarting: Bool = false) {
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
        blankHeld = true
        currentTransition = nil

        spatialRenderer?.stop()
        spatialRenderer = nil
        spatialTracker = nil
        headActivity?.stop()
        headActivity = nil
        recordingLostWhileAsleep = false
        // The sensor keeps running and learning while the glasses are connected
        if sensorReleased {
            imuService?.stop()
            imuService = nil
        }

        displayManager.disable()
        isStarting = false
        isSpatialActive = false
        settings.displayWasEnabled = false
        settings.spatialMode = false

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            // Back to the user's own display arrangement and mirroring
            guard let self, !self.isSpatialActive, !self.isStarting else { return }
            CGRestorePermanentDisplayConfiguration()
            if !restarting {
                self.blankHeld = false
                self.updateGlassesBlank()
            }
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

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = ViewMode(rawValue: raw),
              mode != currentMode, !isStarting else { return }
        if mode == .laptopOnly {
            if isSpatialActive {
                disableSpatialMode()
            } else if displayManager.isActive {
                toggleStaticDisplay()
            }
            return
        }
        if isSpatialActive {
            show(mode)
        } else {
            settings.glassesMode = mode
            toggleSpatialDisplay()
        }
    }

    private func restartSpatialMode() {
        if isSpatialActive {
            disableSpatialMode(restarting: true)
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
            tuningPanel = TrackingTuningPanel(settings: settings,
                                              glassesFieldOfView: { [weak self] in self?.imuService?.optics.diagonal }) { [weak self] in
                self?.applyTrackingOptions()
            }
        }
        tuningPanel?.show()
    }

    private func applyTrackingOptions() {
        var options = SpatialTracker.Options()
        options.sensitivity = settings.spatialSensitivity
        options.displaySize = CGFloat(settings.spatialDisplaySize)
        options.displayLatency = settings.spatialDisplayLatency / 1000
        options.fieldOfView = settings.spatialFieldOfView
        options.scanOutTime = settings.spatialScanOutTime / 1000
        options.travelMode = settings.travelMode
        options.monitorCurvature = settings.monitorCurvature
        options.monitorGap = settings.monitorGap
        options.screenBend = settings.screenBend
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

    @objc private func changeMonitorCount(_ sender: NSMenuItem) {
        guard sender.tag != settings.monitorCount, !isStarting else { return }
        settings.monitorCount = sender.tag
        // Rebuild the screens when they are shown right now
        if isSpatialActive, settings.glassesMode.usesCanvas { show(settings.glassesMode) }
    }

    @objc private func toggleCurvedMonitors() {
        settings.monitorCurvature = settings.monitorCurvature > 0 ? 0 : Settings.defaultMonitorCurvature
        applyTrackingOptions()
    }

    @objc private func toggleCurvedScreens() {
        settings.screenBend = settings.screenBend > 0 ? 0 : 1
        applyTrackingOptions()
    }

    @objc private func toggleTravelMode() {
        settings.travelMode.toggle()
        applyTrackingOptions()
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
        guard let button = statusItem.button else { return }
        if let mode = currentMode {
            button.image = NSImage(systemSymbolName: mode.symbol, accessibilityDescription: "UltraXReal")
            button.image?.isTemplate = true
        } else {
            let image = NSImage(systemSymbolName: "display", accessibilityDescription: "UltraXReal")
            button.image = image?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemGreen]))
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
    private let scanSlider = NSSlider(value: 0, minValue: -10, maxValue: 20, target: nil, action: nil)
    private let curveSlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let curveLabel = NSTextField(labelWithString: "")
    private let gapSlider = NSSlider(value: 0, minValue: 0, maxValue: 20, target: nil, action: nil)
    private let gapLabel = NSTextField(labelWithString: "")
    private let bendSlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let bendLabel = NSTextField(labelWithString: "")
    private let scanLabel = NSTextField(labelWithString: "")
    private let latencyLabel = NSTextField(labelWithString: "")
    private let fovLabel = NSTextField(labelWithString: "")

    /// Field of view the connected glasses report, nil while none are running.
    private let glassesFieldOfView: () -> Double?

    init(settings: Settings, glassesFieldOfView: @escaping () -> Double?, onChange: @escaping () -> Void) {
        self.settings = settings
        self.glassesFieldOfView = glassesFieldOfView
        self.onChange = onChange
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 600),
                        styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        super.init()

        for slider in [latencySlider, fovSlider, scanSlider, curveSlider, gapSlider, bendSlider] {
            slider.target = self
            slider.action = #selector(sliderChanged)
            slider.isContinuous = true
            slider.widthAnchor.constraint(equalToConstant: 400).isActive = true
        }
        let latencyHint = NSTextField(wrappingLabelWithString: L("Shake your head slightly. Picture moves with your head: increase. Picture moves against it: decrease."))
        let fovHint = NSTextField(wrappingLabelWithString: L("Turn your head slowly. Picture moves with your head: decrease. Picture moves against it: increase."))
        let scanHint = NSTextField(wrappingLabelWithString: L("Turn your head quickly from side to side. Vertical edges lean while turning: change the value until they stay upright."))
        let screensHint = NSTextField(wrappingLabelWithString: L("Only with two or three screens. 0 % puts them in a flat row, 100 % turns each one towards you."))
        let bendHint = NSTextField(wrappingLabelWithString: L("0 % is a flat screen, 100 % bends it around you like a curved monitor."))
        for hint in [latencyHint, fovHint, scanHint, screensHint, bendHint] {
            hint.textColor = .secondaryLabelColor
            hint.preferredMaxLayoutWidth = 400
        }
        let reset = NSButton(title: L("Reset"), target: self, action: #selector(resetValues))

        let stack = NSStackView(views: [latencyLabel, latencySlider, latencyHint, fovLabel, fovSlider, fovHint,
                                        scanLabel, scanSlider, scanHint,
                                        curveLabel, curveSlider, gapLabel, gapSlider, screensHint,
                                        bendLabel, bendSlider, bendHint, reset])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(20, after: latencyHint)
        stack.setCustomSpacing(20, after: fovHint)
        stack.setCustomSpacing(20, after: scanHint)
        stack.setCustomSpacing(20, after: screensHint)
        stack.setCustomSpacing(16, after: bendHint)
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
        let automatic = glassesFieldOfView() ?? GlassesOptics.standard.diagonal
        fovSlider.doubleValue = settings.spatialFieldOfView ?? automatic
        scanSlider.doubleValue = settings.spatialScanOutTime
        curveSlider.doubleValue = settings.monitorCurvature * 100
        gapSlider.doubleValue = settings.monitorGap * 100
        bendSlider.doubleValue = settings.screenBend * 100
        bendLabel.stringValue = String(format: L("Curved screens: %d %%"), Int((settings.screenBend * 100).rounded()))
        curveLabel.stringValue = String(format: L("Screens turned towards you: %d %%"), Int((settings.monitorCurvature * 100).rounded()))
        gapLabel.stringValue = String(format: L("Gap between screens: %d %%"), Int((settings.monitorGap * 100).rounded()))
        scanLabel.stringValue = String(format: L("Scan-out compensation: %.1f ms"), settings.spatialScanOutTime)
        latencyLabel.stringValue = String(format: L("Latency compensation: %.1f ms"), settings.spatialDisplayLatency)
        fovLabel.stringValue = settings.spatialFieldOfView.map { String(format: L("Field of view: %.1f°"), $0) }
            ?? String(format: L("Field of view: %.1f° (as the glasses report)"), automatic)
    }

    @objc private func sliderChanged() {
        settings.spatialDisplayLatency = (latencySlider.doubleValue * 2).rounded() / 2
        if (fovSlider.doubleValue - (settings.spatialFieldOfView ?? glassesFieldOfView() ?? GlassesOptics.standard.diagonal)).magnitude >= 0.05 {
            settings.spatialFieldOfView = (fovSlider.doubleValue * 10).rounded() / 10
        }
        settings.spatialScanOutTime = (scanSlider.doubleValue * 2).rounded() / 2
        settings.monitorCurvature = curveSlider.doubleValue.rounded() / 100
        settings.monitorGap = gapSlider.doubleValue.rounded() / 100
        settings.screenBend = bendSlider.doubleValue.rounded() / 100
        refresh()
        onChange()
    }

    @objc private func resetValues() {
        settings.spatialDisplayLatency = Settings.defaultDisplayLatency
        settings.spatialFieldOfView = nil
        settings.spatialScanOutTime = Settings.defaultScanOutTime
        settings.monitorCurvature = Settings.defaultMonitorCurvature
        settings.monitorGap = Settings.defaultMonitorGap
        settings.screenBend = 0
        refresh()
        onChange()
    }
}
