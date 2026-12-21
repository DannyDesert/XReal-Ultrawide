import Foundation
import simd
import IOKit.pwr_mgt

/// View state derived from head tracking.
struct SpatialState {
    /// Head orientation relative to the recentered pose (x forward, y right, z down).
    var orientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    /// Width of the display relative to the field of view.
    var displaySize: CGFloat = 1.0
    /// Diagonal field of view in degrees chosen by the user; nil = as the glasses report.
    var fieldOfView: Double?
    /// Rotation during the scan-out from the middle to the bottom row, in radians in the head
    /// frame. The glasses show the rows one after the other, so each row is drawn for the
    /// head pose at its own moment.
    var scanRotation = SIMD3<Float>.zero
    /// Arrangement of several screens: how far they face the user (0–1) and their gap.
    var monitorCurvature: Float = 1
    var monitorGap: Float = 0.03
    /// How much each screen itself is curved: 0 = flat, 1 = every column equally far away.
    var screenBend: Float = 0
}

/// Sensitivity presets for head tracking.
enum SpatialSensitivity: String, CaseIterable, Codable {
    case low, medium, high

    /// Fraction of head rotation that is compensated. 1.0 keeps the display fixed in space.
    var gain: CGFloat {
        switch self {
        case .low: return 0.5
        case .medium: return 1.0
        case .high: return 1.5
        }
    }
}

/// Resolution of the floating display. Fewer pixels make text and cursor larger.
enum SpatialResolution: String, CaseIterable {
    case fullHD = "1920x1080"
    case wqhd = "2560x1440"
    case uhd = "3840x2160"

    var width: Int {
        switch self {
        case .fullHD: return 1920
        case .wqhd: return 2560
        case .uhd: return 3840
        }
    }

    var height: Int { width * 9 / 16 }

    /// Canvas pixels per point. Full HD matches the panel of the glasses, so it is drawn
    /// with twice the density: otherwise thin text flickers with every tiny head movement.
    var pixelScale: Int { self == .fullHD ? 2 : 1 }

    var pixels: String { "\(width) × \(height)" }
}

/// Computes where the head will point when a frame becomes visible.
///
/// The full rotation (yaw, pitch and roll) is kept, so the renderer can show the display as
/// a plane that is fixed in space. The orientation is deliberately not smoothed: the sensor
/// is quiet, and anything filtered out here would not be compensated on the display.
final class SpatialTracker {

    /// Settings, changed on the main thread and read by the render thread.
    struct Options {
        var sensitivity: SpatialSensitivity = .medium
        /// Width of the floating display relative to the field of view (1.0 fits exactly).
        var displaySize: CGFloat = 1.0
        /// Time between presenting a frame and seeing it in the glasses.
        var displayLatency: Double = 0.006
        /// Diagonal field of view of the glasses in degrees; nil = as the glasses report.
        var fieldOfView: Double?
        /// Time from the top to the bottom row of the glasses' display.
        var scanOutTime: Double = 0.008
        /// Bring the display back in front of the user when it stays far off to the side,
        /// e.g. when a train turns.
        var travelMode = false
        /// Arrangement of several screens: how far they face the user (0–1) and their gap.
        var monitorCurvature: Double = 1
        var monitorGap: Double = 0.03
        var screenBend: Double = 0
    }

    var options: Options {
        get { lock.lock(); defer { lock.unlock() }; return storedOptions }
        set { lock.lock(); storedOptions = newValue; lock.unlock() }
    }

    private let lock = NSLock()
    private var storedOptions = Options()
    private let imuService: XRealIMUService
    /// Lens data of the connected glasses.
    var optics: GlassesOptics { imuService.optics }

    private let maxPrediction = 0.06

    // Travel mode, render thread only
    private var lastFrame: CFTimeInterval = 0
    private var offCenterTime = 0.0
    private var following = false

    init(imuService: XRealIMUService) {
        self.imuService = imuService
    }

    /// Make the current view direction the center of the display.
    func recenter() {
        imuService.recenter()
    }

    /// View state for a frame that is presented at `time` (host time).
    func state(presentedAt time: CFTimeInterval) -> SpatialState {
        let options = self.options
        followHead(enabled: options.travelMode, at: time)
        let pose = imuService.relativePose
        let horizon = time + options.displayLatency - pose.time
        let predicted = Self.predict(pose, seconds: min(max(horizon, 0), maxPrediction))
        let gain = Float(options.sensitivity.gain)

        return SpatialState(
            orientation: scaled(predicted, by: gain),
            displaySize: options.displaySize,
            fieldOfView: options.fieldOfView,
            scanRotation: pose.rate * (.pi / 180) * gain * Float(options.scanOutTime / 2),
            monitorCurvature: Float(options.monitorCurvature),
            monitorGap: Float(options.monitorGap),
            screenBend: Float(options.screenBend)
        )
    }

    /// Continue the current rotation for a short time. The acceleration only counts in fast
    /// movements: near rest it would mostly add noise.
    static func predict(_ pose: HeadPose, seconds: Double) -> simd_quatf {
        let h = Float(seconds)
        let speed = simd_length(pose.rate)
        let weight = min(max((speed - 20) / 40, 0), 1)
        let rotation = (pose.rate * h + pose.acceleration * (0.5 * h * h * weight)) * (.pi / 180)
        let angle = simd_length(rotation)
        guard angle > 1e-7 else { return pose.orientation }
        return (pose.orientation * simd_quatf(angle: angle, axis: rotation / angle)).normalized
    }

    /// Travel mode: when the head stays turned far away, for example because a train takes a
    /// curve, the center slowly follows until the display is in front again.
    private func followHead(enabled: Bool, at time: CFTimeInterval) {
        let step = lastFrame > 0 ? min(max(time - lastFrame, 0), 0.1) : 0
        lastFrame = time
        guard enabled, let offset = imuService.headingOffset else {
            offCenterTime = 0
            following = false
            return
        }
        let distance = abs(offset)
        offCenterTime = distance > 20 ? offCenterTime + step : 0
        if distance > 40 || offCenterTime > 2 { following = true }
        if following {
            if distance < 3 {
                following = false
            } else {
                // Exponential: 99 % of the way in about 1.5 seconds
                imuService.turnCenter(by: offset * Float(1 - exp(-step / 0.33)))
            }
        }
    }

    /// Scale the rotation angle; 1.0 leaves the rotation unchanged.
    private func scaled(_ q: simd_quatf, by gain: Float) -> simd_quatf {
        let shortest = q.real < 0 ? simd_quatf(vector: -q.vector) : q
        guard gain != 1, simd_length(shortest.imag) > 1e-6 else { return shortest }
        return simd_quatf(angle: shortest.angle * gain, axis: shortest.axis)
    }
}

/// macOS only counts the keyboard and the mouse as activity, so the displays would go dark
/// while someone reads in the glasses. This tells macOS that the user is active while the
/// head moves back and forth. A steady turn, as in a train curve, and small jolts do not
/// count, so glasses lying around still let the Mac go to sleep and lock.
final class HeadActivityMonitor {
    private let imuService: XRealIMUService
    private var samples: [simd_quatf] = []
    private var timer: Timer?
    private var ticks = 0
    private var assertion: IOPMAssertionID = 0

    /// Over the last 30 seconds the head must have turned at least this much in total …
    /// (worn: 36–440°, lying on a shaking table: below 10°)
    private static let minimumPath: Float = 20
    /// … and more than twice as far as it ended up from where it started.
    private static let backAndForth: Float = 2

    init(imuService: XRealIMUService) {
        self.imuService = imuService
    }

    deinit {
        stop()
    }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.sample() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        samples = []
    }

    private func sample() {
        samples.append(imuService.orientation)
        if samples.count > 30 { samples.removeFirst() }
        ticks += 1
        guard ticks % 10 == 0, samples.count >= 10, Self.isMoving(samples) else { return }
        IOPMAssertionDeclareUserActivity("UltraXReal: head movement in the glasses" as CFString,
                                         kIOPMUserActiveLocal, &assertion)
    }

    /// Whether the orientations, one per second, show a head looking around.
    static func isMoving(_ samples: [simd_quatf]) -> Bool {
        guard let first = samples.first, let last = samples.last else { return false }
        let path = zip(samples, samples.dropFirst()).reduce(Float(0)) { $0 + angle($1.0, $1.1) }
        return path >= minimumPath && path > backAndForth * angle(first, last)
    }

    /// Angle between two orientations in degrees.
    private static func angle(_ a: simd_quatf, _ b: simd_quatf) -> Float {
        2 * acos(min(abs(simd_dot(a.vector, b.vector)), 1)) * 180 / .pi
    }
}
