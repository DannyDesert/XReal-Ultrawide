import Foundation
import simd

/// View state derived from head tracking.
struct SpatialState {
    /// Head orientation relative to the recentered pose (x forward, y right, z down).
    var orientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    /// Width of the display relative to the field of view.
    var displaySize: CGFloat = 1.0
    /// Diagonal field of view in degrees.
    var fieldOfView: Double = 46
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
        /// Diagonal field of view of the glasses in degrees.
        var fieldOfView: Double = 46
    }

    var options: Options {
        get { lock.lock(); defer { lock.unlock() }; return storedOptions }
        set { lock.lock(); storedOptions = newValue; lock.unlock() }
    }

    private let lock = NSLock()
    private var storedOptions = Options()
    private let imuService: XRealIMUService
    private let maxPrediction = 0.06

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
        let pose = imuService.relativePose
        let horizon = time + options.displayLatency - pose.time + XRealIMUService.rateDelay
        let predicted = Self.predict(pose, seconds: min(max(horizon, 0), maxPrediction))

        return SpatialState(
            orientation: scaled(predicted, by: Float(options.sensitivity.gain)),
            displaySize: options.displaySize,
            fieldOfView: options.fieldOfView
        )
    }

    /// Continue the current rotation for a short time.
    static func predict(_ pose: HeadPose, seconds: Double) -> simd_quatf {
        let rotation = pose.rate * Float(seconds * .pi / 180)
        let angle = simd_length(rotation)
        guard angle > 1e-7 else { return pose.orientation }
        return (pose.orientation * simd_quatf(angle: angle, axis: rotation / angle)).normalized
    }

    /// Scale the rotation angle; 1.0 leaves the rotation unchanged.
    private func scaled(_ q: simd_quatf, by gain: Float) -> simd_quatf {
        let shortest = q.real < 0 ? simd_quatf(vector: -q.vector) : q
        guard gain != 1, simd_length(shortest.imag) > 1e-6 else { return shortest }
        return simd_quatf(angle: shortest.angle * gain, axis: shortest.axis)
    }
}
