import CoreGraphics
import Foundation

/// Helpers for display mirroring using CoreGraphics configuration APIs.
///
/// Attempts to mirror the virtual display onto the XReal Air's physical panel.
/// Falls back gracefully if mirroring cannot be automated.
enum DisplayMirrorHelper {

    // Known XReal/Nreal vendor IDs (USB vendor ID space)
    private static let xrealVendorIDs: Set<UInt32> = [
        13895, // 0x3647 — XReal Air (observed)
        10462, // 0x28DE — alternate
        7531,  // 0x1D6B — alternate
    ]

    /// Attempts to find the XReal Air display among online displays.
    /// Uses vendor ID matching first, falls back to 1920×1080 non-builtin heuristic.
    static func findXRealDisplay(excludingDisplayID: CGDirectDisplayID? = nil) -> CGDirectDisplayID? {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0

        let err = CGGetOnlineDisplayList(16, &displayIDs, &displayCount)
        guard err == .success else { return nil }

        // First pass: match by vendor ID
        for i in 0..<Int(displayCount) {
            let id = displayIDs[i]
            if id == excludingDisplayID { continue }
            if CGDisplayIsBuiltin(id) != 0 { continue }

            let vendor = CGDisplayVendorNumber(id)
            if xrealVendorIDs.contains(vendor) {
                return id
            }
        }

        // Second pass: fall back to first external 1920×1080 display
        // that isn't one of our virtual displays or the built-in
        for i in 0..<Int(displayCount) {
            let id = displayIDs[i]
            if id == excludingDisplayID { continue }
            if CGDisplayIsBuiltin(id) != 0 || CGDisplayVendorNumber(id) == 0x1234 { continue }

            let width = CGDisplayPixelsWide(id)
            let height = CGDisplayPixelsHigh(id)
            if width == 1920 && height == 1080 {
                return id
            }
        }

        return nil
    }

    /// Mirror the virtual display onto the target physical display.
    @discardableResult
    static func mirror(virtualDisplayID: CGDirectDisplayID, onto targetDisplayID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?

        guard CGBeginDisplayConfiguration(&config) == .success,
              let config else {
            return false
        }

        let mirrorErr = CGConfigureDisplayMirrorOfDisplay(config, targetDisplayID, virtualDisplayID)
        guard mirrorErr == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }

        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        return completeErr == .success
    }

    /// Place the virtual screens in a row right of the main display and move the glasses
    /// out of the way (touching only the corner of the last screen). The glasses are covered
    /// by the output window, so the mouse must not have to cross them. Reverts when the app
    /// quits.
    @discardableResult
    static func arrangeForSpatial(canvasIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) -> Bool {
        let mainID = CGMainDisplayID()
        guard !canvasIDs.contains(mainID), mainID != glassesID else { return false }
        let main = CGDisplayBounds(mainID)
        return arrange(row: canvasIDs, from: CGPoint(x: main.maxX, y: main.minY), glassesID: glassesID)
    }

    /// Whether the virtual screens form a row right of the main display.
    static func isArrangedForSpatial(canvasIDs: [CGDirectDisplayID]) -> Bool {
        let main = CGDisplayBounds(CGMainDisplayID())
        return isRow(canvasIDs, from: CGPoint(x: main.maxX, y: main.minY))
    }

    /// Screens side by side from the given top left corner, glasses at the bottom right corner.
    private static func arrange(row: [CGDirectDisplayID], from start: CGPoint, glassesID: CGDirectDisplayID,
                                mirroring mirrored: [CGDirectDisplayID] = [], of main: CGDirectDisplayID? = nil) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        var x = start.x, bottom = start.y
        var ok = true
        for id in row {
            let bounds = CGDisplayBounds(id)
            ok = ok && CGConfigureDisplayOrigin(config, id, Int32(x), Int32(start.y)) == .success
            x += bounds.width
            bottom = max(bottom, start.y + bounds.height)
        }
        if let main {
            for other in mirrored {
                ok = ok && CGConfigureDisplayMirrorOfDisplay(config, other, main) == .success
            }
        }
        ok = ok && CGConfigureDisplayOrigin(config, glassesID, Int32(x), Int32(bottom)) == .success
        guard ok else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }

    private static func isRow(_ ids: [CGDirectDisplayID], from start: CGPoint) -> Bool {
        var x = start.x
        for id in ids {
            let bounds = CGDisplayBounds(id)
            guard bounds.minX == x, bounds.minY == start.y else { return false }
            x = bounds.maxX
        }
        return true
    }

    /// The screen with the menu bar when several virtual screens are shown: the middle one.
    static func mainCanvas(of canvasIDs: [CGDirectDisplayID]) -> CGDirectDisplayID? {
        canvasIDs.isEmpty ? nil : canvasIDs[(canvasIDs.count - 1) / 2]
    }

    static func builtinDisplay() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// All displays except the given ones.
    static func otherDisplays(excluding excluded: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { !excluded.contains($0) }
    }

    /// Make the middle virtual screen the main display, put the others beside it and let the
    /// laptop panel and every other monitor mirror it, so that the whole desktop is shown in
    /// the glasses. macOS reverts this when the app exits or crashes.
    @discardableResult
    static func arrangeAsMain(canvasIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) -> Bool {
        guard let main = mainCanvas(of: canvasIDs) else { return false }
        let mainIndex = (canvasIDs.count - 1) / 2
        let left = canvasIDs.prefix(mainIndex).reduce(0) { $0 + CGDisplayBounds($1).width }
        return arrange(row: canvasIDs, from: CGPoint(x: -left, y: 0), glassesID: glassesID,
                       mirroring: otherDisplays(excluding: canvasIDs + [glassesID]), of: main)
    }

    static func isArrangedAsMain(canvasIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) -> Bool {
        guard let main = mainCanvas(of: canvasIDs), CGMainDisplayID() == main,
              let first = canvasIDs.first else { return false }
        return isRow(canvasIDs, from: CGDisplayBounds(first).origin)
            && otherDisplays(excluding: canvasIDs + [glassesID]).allSatisfy { CGDisplayMirrorsDisplay($0) == main }
    }

    /// The display whose picture the glasses show in the mirror mode.
    static func mirrorSource(glassesID: CGDirectDisplayID) -> CGDirectDisplayID? {
        let main = CGMainDisplayID()
        if main != glassesID { return main }
        return builtinDisplay() ?? otherDisplays(excluding: [glassesID]).first
    }

    /// Move the glasses out of the way of the mouse: they only touch a corner of the source.
    @discardableResult
    static func arrangeForMirror(sourceID: CGDirectDisplayID, glassesID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        let source = CGDisplayBounds(sourceID)
        guard CGConfigureDisplayOrigin(config, glassesID, Int32(source.maxX), Int32(source.maxY)) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }

    static func isArrangedForMirror(sourceID: CGDirectDisplayID, glassesID: CGDirectDisplayID) -> Bool {
        let source = CGDisplayBounds(sourceID)
        return CGDisplayBounds(glassesID).origin == CGPoint(x: source.maxX, y: source.maxY)
    }

    /// Let the glasses show a copy of the laptop, so that no window and no mouse can get lost
    /// in them. Reverts when the app exits.
    @discardableResult
    static func mirrorGlasses(_ glassesID: CGDirectDisplayID, of sourceID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayMirrorOfDisplay(config, glassesID, sourceID) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }

    /// Remove mirroring from a display.
    @discardableResult
    static func unmirror(displayID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?

        guard CGBeginDisplayConfiguration(&config) == .success,
              let config else {
            return false
        }

        let err = CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay)
        guard err == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }

        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }
}

private let kCGNullDirectDisplay: CGDirectDisplayID = 0

/// Blacks out the laptop panel and other monitors while the desktop is shown in the glasses.
///
/// Uses the gamma table because macOS restores it when the process ends for any reason.
/// A watchdog ends the process if the main thread hangs, so the panel always comes back.
final class PanelBlackout {
    private let canvasIDs: [CGDirectDisplayID]
    private let glassesID: CGDirectDisplayID
    private var refreshTimer: Timer?
    private var watchdog: DispatchSourceTimer?
    private let lock = NSLock()
    private var lastHeartbeat = DispatchTime.now()
    private static let hangTimeout = 8.0

    init(canvasIDs: [CGDirectDisplayID], glassesID: CGDirectDisplayID) {
        self.canvasIDs = canvasIDs
        self.glassesID = glassesID
    }

    deinit {
        stop()
    }

    func start() {
        guard refreshTimer == nil else { return }
        startWatchdog()
        refresh()
        // macOS can reset the gamma table, e.g. for Night Shift
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        CGDisplayRestoreColorSyncSettings()
    }

    /// Only ever black while the panels show nothing but a copy of the canvas.
    private func refresh() {
        if DisplayMirrorHelper.isArrangedAsMain(canvasIDs: canvasIDs, glassesID: glassesID) {
            for panel in DisplayMirrorHelper.otherDisplays(excluding: canvasIDs + [glassesID]) {
                CGSetDisplayTransferByFormula(panel, 0, 0, 1, 0, 0, 1, 0, 0, 1)
            }
        } else {
            CGDisplayRestoreColorSyncSettings()
        }
    }

    private func startWatchdog() {
        lastHeartbeat = .now()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.ultraxreal.watchdog"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.lastHeartbeat = .now()
                self.lock.unlock()
            }
            self.lock.lock()
            let last = self.lastHeartbeat
            self.lock.unlock()
            let silence = Double(DispatchTime.now().uptimeNanoseconds - last.uptimeNanoseconds) / 1e9
            if silence > Self.hangTimeout {
                logPublic("[Spatial] App hangs, exiting to restore the displays")
                _exit(1)
            }
        }
        timer.resume()
        watchdog = timer
    }
}

/// Keeps the glasses black in the "laptop only" mode. They mirror the laptop, so nothing can
/// get lost in them. macOS undoes both when the app ends.
final class GlassesBlank {
    let glassesID: CGDirectDisplayID
    private var timer: Timer?

    init?(glassesID: CGDirectDisplayID) {
        guard let source = DisplayMirrorHelper.mirrorSource(glassesID: glassesID),
              DisplayMirrorHelper.mirrorGlasses(glassesID, of: source) else { return nil }
        self.glassesID = glassesID
        refresh()
        // macOS can reset the gamma table, e.g. for Night Shift
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        CGDisplayRestoreColorSyncSettings()
        CGRestorePermanentDisplayConfiguration()
    }

    private func refresh() {
        CGSetDisplayTransferByFormula(glassesID, 0, 0, 1, 0, 0, 1, 0, 0, 1)
    }
}
