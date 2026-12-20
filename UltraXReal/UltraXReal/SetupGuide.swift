import AppKit
import SwiftUI

/// Everything the guide needs from the system, replaceable in tests.
struct SetupServices {
    var connectedSerial: () -> String? = XRealIMUService.connectedSerial
    var mayRecordScreen: () -> Bool = { CGPreflightScreenCaptureAccess() }
    var isCalibrated: (_ serial: String) -> Bool = { XRealIMUService.storedGyroCorrection(serial: $0) != nil }
    var startCalibration: () -> SetupCalibration? = {
        let imu = XRealIMUService()
        guard imu.start(useStoredCorrection: false) else { return nil }
        return SetupCalibration(updates: { imu.correctionUpdates }, stop: { imu.stop() })
    }
}

struct SetupCalibration {
    static let requiredUpdates = 3
    var updates: () -> Int
    var stop: () -> Void
}

/// Finds the first step that is not done yet. Finished steps are skipped, and unplugging
/// the glasses leads back to the first step.
final class SetupModel: ObservableObject {
    enum Step: Int, CaseIterable {
        case connect, permission, calibrate, shortcuts, ready
    }

    enum Shortcut: UInt32 {
        case center = 1, stop = 2
    }

    @Published private(set) var step = Step.connect
    @Published private(set) var calibrationUpdates = 0
    @Published private(set) var calibrationProblem: String?
    @Published private(set) var practiced: Set<Shortcut> = []
    @Published var permissionRequested = false

    /// Called when the shortcuts have to work for practicing, and when no longer.
    var onPracticing: ((Bool) -> Void)?

    private let services: SetupServices
    private var serial: String?
    private var calibration: SetupCalibration?
    private var calibrationWaitStart = Date()
    private var calibrationDoneFor: String?
    private var shortcutsDone = false

    init(services: SetupServices = SetupServices()) {
        self.services = services
    }

    /// Called regularly: the glasses and the permission can change at any time.
    func update() {
        serial = services.connectedSerial()
        if step == .calibrate { updateCalibration() }
        let next = nextStep()
        if next != step { move(to: next) }
    }

    func skipCalibration() {
        calibrationDoneFor = serial
        if let serial { UserDefaults.standard.set(true, forKey: "calibrationOffered.\(serial)") }
        update()
    }

    func press(_ shortcut: Shortcut) {
        if step == .shortcuts { practiced.insert(shortcut) }
    }

    func finishShortcuts() {
        shortcutsDone = true
        update()
    }

    /// Release the sensor and the shortcuts.
    func close() {
        stopCalibration()
        if step == .shortcuts { onPracticing?(false) }
        step = .connect
    }

    private func nextStep() -> Step {
        guard let serial else { return .connect }
        if !services.mayRecordScreen() { return .permission }
        // The first result is stored early, so a running calibration is not finished yet
        if calibrationDoneFor != serial, calibration != nil || !services.isCalibrated(serial) { return .calibrate }
        return shortcutsDone ? .ready : .shortcuts
    }

    private func move(to next: Step) {
        if step == .calibrate { stopCalibration() }
        if step == .shortcuts { onPracticing?(false) }
        step = next
        if next == .shortcuts { onPracticing?(true) }
        if next == .calibrate {
            calibrationWaitStart = Date()
            updateCalibration()
        }
    }

    private func updateCalibration() {
        guard serial != nil else { return }
        if calibration == nil {
            calibration = services.startCalibration()
            calibrationWaitStart = Date()
        }
        guard let calibration else {
            calibrationProblem = L("The head tracking sensor could not be opened. Unplug the glasses and plug them in again.")
            return
        }
        let updates = calibration.updates()
        if updates != calibrationUpdates {
            calibrationUpdates = updates
            calibrationWaitStart = Date()
        }
        calibrationProblem = Date().timeIntervalSince(calibrationWaitStart) > 15
            ? L("The glasses are still moving. Lay them down and do not touch them.") : nil
        if updates >= SetupCalibration.requiredUpdates {
            stopCalibration()
            calibrationDoneFor = serial
        }
    }

    private func stopCalibration() {
        calibration?.stop()
        calibration = nil
        calibrationUpdates = 0
        calibrationProblem = nil
    }
}

/// Window that leads through the first start.
final class SetupGuide: NSObject, NSWindowDelegate {
    let model: SetupModel
    private let window: NSWindow
    private let onClose: () -> Void
    private var timer: Timer?

    init(model: SetupModel = SetupModel(), onStart: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        window = NSWindow(contentRect: NSRect(origin: .zero, size: SetupView.size),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = L("Set Up UltraXReal")
        window.contentView = NSHostingView(rootView: SetupView(model: model, onStart: onStart))
        window.isReleasedWhenClosed = false
        window.delegate = self
    }

    func show() {
        if timer == nil {
            model.update()
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.model.update() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        model.close()
        onClose()
    }
}

private struct SetupView: View {
    static let size = NSSize(width: 480, height: 400)

    @ObservedObject var model: SetupModel
    let onStart: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Text(String(format: L("Step %d of %d"), model.step.rawValue + 1, SetupModel.Step.allCases.count))
                .font(.callout)
                .foregroundColor(.secondary)
            Image(systemName: symbol)
                .font(.system(size: 44))
                .foregroundColor(.accentColor)
                .frame(height: 60)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.bold())
            Text(explanation)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            details
            Spacer(minLength: 0)
            buttons
        }
        .padding(28)
        .frame(width: Self.size.width, height: Self.size.height)
    }

    private var symbol: String {
        switch model.step {
        case .connect: return "cable.connector"
        case .permission: return "lock.shield"
        case .calibrate: return "gyroscope"
        case .shortcuts: return "keyboard"
        case .ready: return "eyeglasses"
        }
    }

    private var title: String {
        switch model.step {
        case .connect: return L("Connect your glasses")
        case .permission: return L("Allow screen recording")
        case .calibrate: return L("Lay the glasses on a table")
        case .shortcuts: return L("How to get back")
        case .ready: return L("Put on your glasses")
        }
    }

    private var explanation: String {
        switch model.step {
        case .connect:
            return L("Plug the cable of the glasses into your Mac. It continues by itself.")
        case .permission:
            return L("This is how your screen gets into the glasses. Nothing is saved or sent. Turn on UltraXReal in System Settings, then restart the app. The setup continues here.")
        case .calibrate:
            return L("Keep them connected and do not touch them or the table. Calibration takes about 10 seconds and keeps the picture from drifting sideways.")
        case .shortcuts:
            return L("Your laptop can be dark while the glasses show your screen. These keys always work. Press both once to try them.")
        case .ready:
            return L("Look straight ahead and start. Your screen appears after a few seconds where you are looking.")
        }
    }

    @ViewBuilder private var details: some View {
        switch model.step {
        case .connect:
            ProgressView().controlSize(.small)
        case .calibrate:
            ProgressView(value: Double(min(model.calibrationUpdates, SetupCalibration.requiredUpdates)),
                         total: Double(SetupCalibration.requiredUpdates))
                .frame(width: 240)
            if let problem = model.calibrationProblem {
                Text(problem)
                    .foregroundColor(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .shortcuts:
            VStack(alignment: .leading, spacing: 10) {
                shortcutRow("⇧⌘X", L("Back to the laptop"), .stop)
                shortcutRow("⇧⌘R", L("Center the picture"), .center)
            }
            Text(L("Unplugging the glasses also brings you back."))
                .foregroundColor(.secondary)
        case .permission, .ready:
            EmptyView()
        }
    }

    private func shortcutRow(_ keys: String, _ text: String, _ shortcut: SetupModel.Shortcut) -> some View {
        let done = model.practiced.contains(shortcut)
        return HStack(spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundColor(done ? .green : .secondary)
                .accessibilityLabel(done ? L("Tried") : L("Not tried yet"))
            Text(keys).font(.title3.bold()).tracking(3)
            Text(text)
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            switch model.step {
            case .connect:
                EmptyView()
            case .permission:
                if model.permissionRequested {
                    Button(L("Open System Settings")) { requestPermission() }
                    Spacer()
                    Button(L("Restart App")) { restartApp() }.keyboardShortcut(.defaultAction)
                } else {
                    Button(L("Allow…")) { requestPermission() }.keyboardShortcut(.defaultAction)
                }
            case .calibrate:
                Button(L("Skip")) { model.skipCalibration() }
            case .shortcuts:
                if model.practiced.count < 2 {
                    Button(L("Continue Without Trying")) { model.finishShortcuts() }
                } else {
                    Button(L("Continue")) { model.finishShortcuts() }.keyboardShortcut(.defaultAction)
                }
            case .ready:
                Button(L("Show Screen in Glasses")) { onStart() }.keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }

    private func requestPermission() {
        // macOS shows its own question only the first time
        let key = "screenRecordingRequested"
        let askedBefore = UserDefaults.standard.bool(forKey: key)
        CGRequestScreenCaptureAccess()
        UserDefaults.standard.set(true, forKey: key)
        if askedBefore || model.permissionRequested { openScreenRecordingSettings() }
        model.permissionRequested = true
    }

    /// macOS applies the permission only to a newly started app.
    private func restartApp() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if error == nil { DispatchQueue.main.async { NSApp.terminate(nil) } }
        }
    }
}

func openScreenRecordingSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(url)
    }
}
