import Foundation
import Combine
import simd

/// View state derived from head tracking.
struct SpatialState {
    /// Head orientation relative to the recentered pose (x forward, y right, z down).
    var orientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    /// Width of the display relative to the field of view, including lean-to-zoom.
    var displaySize: CGFloat = 1.0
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

/// Smoothing presets for head tracking.
enum SpatialSmoothing: String, CaseIterable, Codable {
    case responsive, balanced, smooth

    /// Filter cutoff in Hz while the head is still (lower = calmer image).
    var restCutoff: Float {
        switch self {
        case .responsive: return 1.5
        case .balanced: return 0.6
        case .smooth: return 0.25
        }
    }
}

/// Speed-adaptive low-pass for orientations (after the 1€ filter): strong smoothing while
/// the head is still, almost none while it turns.
struct OrientationFilter {
    var restCutoff: Float = 0.6

    /// Added cutoff (Hz) per degree/second. Limits the lag while turning to ~0.16°.
    private let speedGain: Float = 1.0
    private let velocityCutoff: Float = 2.0
    private let dt: Float = 0.001  // the IMU delivers 1000 samples per second

    private(set) var value = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var previous: simd_quatf?
    private var velocity = SIMD3<Float>.zero  // degrees per second, smoothed

    mutating func reset() {
        value = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        previous = nil
        velocity = .zero
    }

    mutating func update(_ q: simd_quatf) -> simd_quatf {
        if let previous {
            // Smoothing the velocity as a vector lets tremor cancel itself out
            var delta = previous.inverse * q
            if delta.real < 0 { delta = simd_quatf(vector: -delta.vector) }
            let raw = delta.imag * (2 * 180 / .pi / dt)
            velocity += (raw - velocity) * alpha(velocityCutoff)
        }
        previous = q
        let cutoff = restCutoff + speedGain * simd_length(velocity)
        value = simd_slerp(value, q, alpha(cutoff)).normalized
        return value
    }

    private func alpha(_ cutoff: Float) -> Float {
        let x = 2 * .pi * cutoff * dt
        return x / (1 + x)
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

    var label: String {
        switch self {
        case .fullHD: return "1920x1080 (large text)"
        case .wqhd: return "2560x1440 (medium text)"
        case .uhd: return "3840x2160 (small text)"
        }
    }
}

/// Turns IMU quaternions into a smoothed head orientation and zoom level.
///
/// The full rotation (yaw, pitch and roll) is kept, so the renderer can show the
/// display as a plane that is fixed in space.
final class SpatialTracker: ObservableObject {

    @Published private(set) var state = SpatialState()

    var sensitivity: SpatialSensitivity = .medium
    var smoothing: SpatialSmoothing = .balanced
    /// Width of the floating display relative to the field of view (1.0 fits exactly).
    var displaySize: CGFloat = 1.0
    var leanToZoomEnabled: Bool = true
    var zoomSensitivity: CGFloat = 2.0
    var zoomThreshold: CGFloat = 0.15  // radians of pitch before zoom kicks in

    private let debugLog = UserDefaults.standard.bool(forKey: "spatialDebugLog")
    private var lastDebugLog = Date.distantPast
    private var filter = OrientationFilter()
    private var neutralPitch: CGFloat = 0

    private weak var imuService: XRealIMUService?
    private var cancellable: AnyCancellable?

    init(imuService: XRealIMUService) {
        self.imuService = imuService

        cancellable = imuService.orientationSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rawQuat in
                guard let self else { return }
                let relQuat = imuService.relativeOrientation
                self.update(orientation: relQuat)
            }
    }

    /// Reset tracker to center and recenter the IMU reference.
    func recenter() {
        imuService?.recenter()
        neutralPitch = 0
        filter.reset()
        state.orientation = filter.value
    }

    // MARK: - Private

    private func update(orientation: simd_quatf) {
        filter.restCutoff = smoothing.restCutoff
        let smoothed = filter.update(orientation)
        let (yaw, pitch) = eulerAngles(from: smoothed)

        // Lean-to-zoom: pitch delta from neutral as depth proxy
        var zoom: CGFloat = 1.0
        if leanToZoomEnabled {
            let pitchDelta = pitch - neutralPitch
            if pitchDelta > zoomThreshold {
                zoom = 1.0 + (pitchDelta - zoomThreshold) * zoomSensitivity
                zoom = min(zoom, 2.5)
            }
        }

        state = SpatialState(
            orientation: scaled(smoothed, by: Float(sensitivity.gain)),
            displaySize: displaySize * zoom
        )

        if debugLog, Date().timeIntervalSince(lastDebugLog) > 0.5 {
            lastDebugLog = Date()
            let q = smoothed
            let roll = atan2(2 * (q.real * q.imag.x + q.imag.y * q.imag.z),
                             1 - 2 * (q.imag.x * q.imag.x + q.imag.y * q.imag.y))
            NSLog("[Tracker] yaw %.1f° pitch %.1f° roll %.1f° size %.2f",
                  Double(yaw * 180 / .pi), Double(pitch * 180 / .pi),
                  Double(roll * 180 / .pi), Double(displaySize * zoom))
        }
    }

    /// Scale the rotation angle; 1.0 leaves the rotation unchanged.
    private func scaled(_ q: simd_quatf, by gain: Float) -> simd_quatf {
        let shortest = q.real < 0 ? simd_quatf(vector: -q.vector) : q
        guard gain != 1, simd_length(shortest.imag) > 1e-6 else { return shortest }
        return simd_quatf(angle: shortest.angle * gain, axis: shortest.axis)
    }

    /// Extract yaw and pitch from a quaternion (ZYX Euler convention).
    private func eulerAngles(from q: simd_quatf) -> (yaw: CGFloat, pitch: CGFloat) {
        let ix = q.imag.x
        let iy = q.imag.y
        let iz = q.imag.z
        let r = q.real

        // Yaw (Z-axis rotation)
        let siny = 2.0 * (r * iz + ix * iy)
        let cosy = 1.0 - 2.0 * (iy * iy + iz * iz)
        let yaw = CGFloat(atan2(siny, cosy))

        // Pitch (Y-axis rotation)
        let sinp = 2.0 * (r * iy - iz * ix)
        let pitch: CGFloat
        if abs(sinp) >= 1 {
            pitch = CGFloat(copysign(Float.pi / 2, sinp))
        } else {
            pitch = CGFloat(asin(sinp))
        }

        return (yaw, pitch)
    }
}
