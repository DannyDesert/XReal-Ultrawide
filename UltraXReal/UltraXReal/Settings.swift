import Foundation
import ServiceManagement

/// Persists user preferences via UserDefaults.
/// What the laptop and the glasses show.
enum ViewMode: String, CaseIterable {
    case laptopOnly, glassesOnly, mirror, extended

    /// Whether the desktop is shown on a virtual screen of its own.
    var usesCanvas: Bool { self == .glassesOnly || self == .extended }

    var symbol: String {
        switch self {
        case .laptopOnly: return "laptopcomputer"
        case .glassesOnly: return "eyeglasses"
        case .mirror: return "rectangle.on.rectangle"
        case .extended: return "plus.rectangle.on.rectangle"
        }
    }
}

final class Settings: ObservableObject {

    static let shared = Settings()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let resolution = "selectedResolution"
        static let wasEnabled = "displayWasEnabled"
        static let launchAtLogin = "launchAtLogin"
        static let spatialMode = "spatialModeEnabled"
        static let sensitivity = "spatialSensitivity"
        static let displayLatency = "spatialDisplayLatency"
        static let fieldOfView = "spatialFieldOfViewOverride"
        static let oldFieldOfView = "spatialFieldOfView"
        static let scanOutTime = "spatialScanOutTime"
        static let travelMode = "travelMode"
        static let monitorCount = "monitorCount"
        static let monitorCurvature = "monitorCurvature"
        static let monitorGap = "monitorGap"
        static let screenBend = "screenBend"
        static let spatialAsMain = "spatialAsMainDisplay"  // before view modes
        static let glassesMode = "glassesMode"
        static let displaySize = "spatialDisplaySize"
        static let spatialResolution = "spatialResolution"
        static let expertMode = "expertMode"
        static let setupCompleted = "setupCompleted"
    }

    @Published var selectedResolution: DisplayResolution {
        didSet {
            defaults.set(selectedResolution.rawValue, forKey: Keys.resolution)
        }
    }

    @Published var displayWasEnabled: Bool {
        didSet {
            defaults.set(displayWasEnabled, forKey: Keys.wasEnabled)
        }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
            updateLoginItem()
        }
    }

    @Published var spatialMode: Bool {
        didSet { defaults.set(spatialMode, forKey: Keys.spatialMode) }
    }

    @Published var spatialSensitivity: SpatialSensitivity {
        didSet { defaults.set(spatialSensitivity.rawValue, forKey: Keys.sensitivity) }
    }

    static let defaultDisplayLatency = 6.0
    static let defaultScanOutTime = 8.0

    /// Milliseconds between presenting a frame and seeing it in the glasses.
    @Published var spatialDisplayLatency: Double {
        didSet { defaults.set(spatialDisplayLatency, forKey: Keys.displayLatency) }
    }

    /// Diagonal field of view in degrees chosen by the user; nil = as the glasses report.
    @Published var spatialFieldOfView: Double? {
        didSet {
            if let value = spatialFieldOfView { defaults.set(value, forKey: Keys.fieldOfView) }
            else { defaults.removeObject(forKey: Keys.fieldOfView) }
        }
    }

    /// Milliseconds from the top to the bottom row of the glasses' display.
    @Published var spatialScanOutTime: Double {
        didSet { defaults.set(spatialScanOutTime, forKey: Keys.scanOutTime) }
    }

    /// Bring the picture back in front when a train or car turns.
    @Published var travelMode: Bool {
        didSet { defaults.set(travelMode, forKey: Keys.travelMode) }
    }

    /// Number of virtual screens side by side in the glasses (1–3).
    @Published var monitorCount: Int {
        didSet { defaults.set(monitorCount, forKey: Keys.monitorCount) }
    }

    /// How far the screens are turned towards the user: 0 = flat row, 1 = each faces the user.
    @Published var monitorCurvature: Double {
        didSet { defaults.set(monitorCurvature, forKey: Keys.monitorCurvature) }
    }

    /// Gap between the screens as a share of the screen width.
    @Published var monitorGap: Double {
        didSet { defaults.set(monitorGap, forKey: Keys.monitorGap) }
    }
    /// How much each screen itself is curved: 0 = flat, 1 = every column equally far away.
    @Published var screenBend: Double {
        didSet { defaults.set(screenBend, forKey: Keys.screenBend) }
    }
    static let defaultMonitorCurvature = 1.0
    static let defaultMonitorGap = 0.03

    /// The mode used when the glasses are turned on; never `.laptopOnly`.
    @Published var glassesMode: ViewMode {
        didSet { defaults.set(glassesMode.rawValue, forKey: Keys.glassesMode) }
    }

    /// Width of the floating display relative to the field of view.
    @Published var spatialDisplaySize: Double {
        didSet { defaults.set(spatialDisplaySize, forKey: Keys.displaySize) }
    }

    @Published var spatialResolution: SpatialResolution {
        didSet { defaults.set(spatialResolution.rawValue, forKey: Keys.spatialResolution) }
    }

    /// Show technical settings in the menu.
    @Published var expertMode: Bool {
        didSet { defaults.set(expertMode, forKey: Keys.expertMode) }
    }

    /// The setup guide was finished once.
    @Published var setupCompleted: Bool {
        didSet { defaults.set(setupCompleted, forKey: Keys.setupCompleted) }
    }

    private init() {
        let resRaw = defaults.string(forKey: Keys.resolution) ?? DisplayResolution.ultrawide2560x1080.rawValue
        self.selectedResolution = DisplayResolution(rawValue: resRaw) ?? .ultrawide2560x1080
        self.displayWasEnabled = defaults.bool(forKey: Keys.wasEnabled)
        self.launchAtLogin = defaults.bool(forKey: Keys.launchAtLogin)

        self.spatialMode = defaults.bool(forKey: Keys.spatialMode)

        let sensRaw = defaults.string(forKey: Keys.sensitivity) ?? SpatialSensitivity.medium.rawValue
        self.spatialSensitivity = SpatialSensitivity(rawValue: sensRaw) ?? .medium

        self.spatialDisplayLatency = defaults.object(forKey: Keys.displayLatency) as? Double ?? Self.defaultDisplayLatency
        // Earlier versions guessed the field of view; the glasses now report it themselves
        defaults.removeObject(forKey: Keys.oldFieldOfView)
        self.spatialFieldOfView = defaults.object(forKey: Keys.fieldOfView) as? Double
        self.spatialScanOutTime = defaults.object(forKey: Keys.scanOutTime) as? Double ?? Self.defaultScanOutTime
        self.travelMode = defaults.bool(forKey: Keys.travelMode)
        self.monitorCount = min(max(defaults.object(forKey: Keys.monitorCount) as? Int ?? 1, 1), 3)
        self.monitorCurvature = defaults.object(forKey: Keys.monitorCurvature) as? Double ?? Self.defaultMonitorCurvature
        self.monitorGap = defaults.object(forKey: Keys.monitorGap) as? Double ?? Self.defaultMonitorGap
        self.screenBend = min(max(defaults.double(forKey: Keys.screenBend), 0), 1)

        let oldDefault: ViewMode = defaults.object(forKey: Keys.spatialAsMain) == nil
            || defaults.bool(forKey: Keys.spatialAsMain) ? .glassesOnly : .extended
        let mode = ViewMode(rawValue: defaults.string(forKey: Keys.glassesMode) ?? "") ?? oldDefault
        self.glassesMode = mode == .laptopOnly ? .glassesOnly : mode

        let size = defaults.double(forKey: Keys.displaySize)
        self.spatialDisplaySize = size > 0 ? size : 1.0
        self.spatialResolution = SpatialResolution(rawValue: defaults.string(forKey: Keys.spatialResolution) ?? "") ?? .fullHD
        self.expertMode = defaults.bool(forKey: Keys.expertMode)
        self.setupCompleted = defaults.bool(forKey: Keys.setupCompleted)
    }

    private func updateLoginItem() {
        if #available(macOS 13.0, *) {
            let service = SMAppService.mainApp
            do {
                if launchAtLogin {
                    try service.register()
                } else {
                    try service.unregister()
                }
            } catch {
                print("Failed to update login item: \(error)")
            }
        }
    }
}
