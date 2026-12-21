import AppKit
import CoreGraphics
import Combine
import UserNotifications

/// Manages the lifecycle of a CGVirtualDisplay instance.
///
/// Creates, configures, and tears down virtual displays using Apple's
/// private CGVirtualDisplay API (exposed via bridging header).
/// Handles sleep/wake and app termination.
final class VirtualDisplayManager: ObservableObject {

    @Published private(set) var isActive = false
    @Published private(set) var currentDisplayID: CGDirectDisplayID?
    /// Virtual screens of the glasses modes, from left to right.
    @Published private(set) var canvasIDs: [CGDirectDisplayID] = []
    @Published private(set) var lastError: String?

    private var virtualDisplay: CGVirtualDisplay?
    private var canvases: [CGVirtualDisplay] = []
    /// Changes whenever the displays are released, so a creation still under way is dropped.
    private var generation = 0
    private let displayQueue = DispatchQueue(label: "com.ultraxreal.display", qos: .userInitiated)
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var wasActiveBeforeSleep = false
    private var isSpatialCanvas = false

    init() {
        setupSleepWakeObservers()
        requestNotificationPermission()
    }

    deinit {
        if let obs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    // MARK: - Public

    func enable(resolution: DisplayResolution) {
        guard !isActive else { return }
        lastError = nil

        isSpatialCanvas = false
        displayQueue.async { [weak self] in
            self?.createDisplay(resolution: resolution)
        }
    }

    /// Releases the displays. The state changes right away, so a new display can be
    /// requested immediately after.
    func disable() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.disable() }
            return
        }
        generation += 1
        let released = (virtualDisplay, canvases)
        virtualDisplay = nil
        canvases = []
        isActive = false
        currentDisplayID = nil
        canvasIDs = []
        // Releasing a CGVirtualDisplay tears it down from the system
        displayQueue.async { withExtendedLifetime(released) {} }
    }

    func changeResolution(_ resolution: DisplayResolution) {
        if isActive {
            disable()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.enable(resolution: resolution)
            }
        }
    }

    /// Create one to three virtual screens for the glasses modes.
    /// Physical size capped at 597×336mm for ScreenCaptureKit compatibility.
    func enableSpatialCanvas(count: Int, width: UInt32, height: UInt32, pixelScale: UInt32) {
        guard !isActive else { return }
        lastError = nil

        isSpatialCanvas = true
        let token = generation
        displayQueue.async { [weak self] in
            let displays = (0..<max(1, min(count, 3))).compactMap {
                Self.createSpatialDisplay(index: $0, width: width, height: height, pixelScale: pixelScale, queue: self?.displayQueue)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                guard displays.count == max(1, min(count, 3)) else {
                    self.lastError = NSLocalizedString("Failed to create spatial virtual display.", comment: "")
                    self.postErrorNotification(self.lastError ?? "Unknown error")
                    return
                }
                self.canvases = displays
                self.canvasIDs = displays.map(\.displayID)
                self.currentDisplayID = displays.first?.displayID
                self.isActive = true
            }
        }
    }

    /// macOS may bring the canvas up in a smaller default mode; switch to full resolution.
    @discardableResult
    func activateSpatialCanvasMode(width: Int, height: Int, pixelScale: Int) -> Bool {
        canvasIDs.allSatisfy { activateMode(of: $0, width: width, height: height, pixelScale: pixelScale) }
    }

    private func activateMode(of id: CGDirectDisplayID, width: Int, height: Int, pixelScale: Int) -> Bool {
        if let current = CGDisplayCopyDisplayMode(id), current.width == width, current.pixelWidth == width * pixelScale {
            return true
        }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        guard let mode = modes.first(where: {
            $0.width == width && $0.height == height && $0.pixelWidth == width * pixelScale
        }) else {
            print("[Spatial] Canvas mode \(width)x\(height) not available")
            return false
        }
        let err = CGDisplaySetDisplayMode(id, mode, nil)
        if err != .success {
            print("[Spatial] Failed to set canvas mode: \(err.rawValue)")
        }
        return err == .success
    }

    /// One virtual screen. The first keeps the identity of the earlier single canvas, so
    /// macOS keeps the windows that were on it.
    private static func createSpatialDisplay(index: Int, width: UInt32, height: UInt32, pixelScale: UInt32,
                                             queue: DispatchQueue?) -> CGVirtualDisplay? {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.vendorID = 0x1234
        descriptor.productID = 0x5679  // Different product ID to distinguish from static mode
        descriptor.serialNum = UInt32(2 + index)
        descriptor.name = index == 0 ? "UltraXReal Spatial" : "UltraXReal Spatial \(index + 1)"
        descriptor.sizeInMillimeters = CGSize(width: 597, height: 336)  // 27" equivalent, SCK-safe
        descriptor.maxPixelsWide = width * pixelScale
        descriptor.maxPixelsHigh = height * pixelScale
        if let queue { descriptor.queue = queue }

        guard let nativeMode = CGVirtualDisplayMode(width: width, height: height, refreshRate: 60.0),
              let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.modes = [nativeMode]
        settings.hiDPI = pixelScale > 1 ? 1 : 0
        if !display.apply(settings) {
            print("Warning: spatial display apply(settings) returned false")
        }
        return display
    }

    // MARK: - Private: Display creation via bridging header

    private func createDisplay(resolution: DisplayResolution) {
        // Create descriptor
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.vendorID = 0x1234
        descriptor.productID = 0x5678
        descriptor.serialNum = 1
        descriptor.name = "UltraXReal"
        descriptor.sizeInMillimeters = resolution.sizeInMillimeters
        descriptor.maxPixelsWide = resolution.width
        descriptor.maxPixelsHigh = resolution.height
        descriptor.queue = displayQueue

        // Create display modes
        guard let nativeMode = CGVirtualDisplayMode(
            width: resolution.width,
            height: resolution.height,
            refreshRate: resolution.refreshRate
        ) else {
            DispatchQueue.main.async { [weak self] in
                self?.lastError = NSLocalizedString("Failed to create display mode.", comment: "")
                self?.postErrorNotification(self?.lastError ?? "Unknown error")
            }
            return
        }

        // Create settings with available modes
        let settings = CGVirtualDisplaySettings()
        settings.modes = [nativeMode]

        // Create virtual display
        guard let display = CGVirtualDisplay(descriptor: descriptor) else {
            DispatchQueue.main.async { [weak self] in
                self?.lastError = NSLocalizedString("Failed to create virtual display. Ensure macOS 13.0+ is installed.", comment: "")
                self?.postErrorNotification(self?.lastError ?? "Unknown error")
            }
            return
        }

        // Apply settings (modes)
        let applied = display.apply(settings)
        if !applied {
            print("Warning: apply(settings) returned false — display may not have all modes available.")
        }

        let displayID = display.displayID

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isActive else { return }
            self.virtualDisplay = display
            self.isActive = true
            self.currentDisplayID = displayID
        }
    }

    // MARK: - Sleep/Wake

    private func setupSleepWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter

        sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Spatial mode is ended by AppDelegate and not resumed
            self.wasActiveBeforeSleep = self.isActive && !self.isSpatialCanvas
            if self.wasActiveBeforeSleep {
                self.disable()
            }
        }

        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.wasActiveBeforeSleep {
                let res = Settings.shared.selectedResolution
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.enable(resolution: res)
                }
            }
        }
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    private func postErrorNotification(_ message: String) {
        let content = UNMutableNotificationContent()
        content.title = "UltraXReal"
        content.body = message

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
