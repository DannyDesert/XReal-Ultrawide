import Foundation
import os
import Combine
import QuartzCore
import simd

/// Head pose at one moment.
/// Writes to the system log in readable form: NSLog hides its text there as <private>.
/// Read with: /usr/bin/log show --last 1h --predicate 'subsystem == "com.ultraxreal.app"'
func logPublic(_ format: String, _ arguments: CVarArg...) {
    let message = String(format: format, arguments: arguments)
    appLogger.notice("\(message, privacy: .public)")
}

private let appLogger = Logger(subsystem: "com.ultraxreal.app", category: "app")

struct HeadPose {
    var orientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    var rate = SIMD3<Float>.zero          // rotation rate, degrees per second
    var acceleration = SIMD3<Float>.zero  // change of the rate, degrees per second²
    var time: CFTimeInterval = 0  // host time of arrival
}

/// Wraps the xrealair-sdk-macos C driver and provides the latest head pose.
///
/// Reads gyroscope + accelerometer from XReal Air glasses over USB HID at 1000 Hz on its
/// own thread. The renderer picks up the pose directly, without a detour via the main thread.
final class XRealIMUService: ObservableObject {

    @Published private(set) var isConnected = false

    /// Lens data of the connected glasses, read from their factory calibration.
    private(set) var optics = GlassesOptics.standard

    private var device: UnsafeMutablePointer<device_imu_type>?
    private var readQueue: DispatchQueue?
    private(set) var isRunning = false

    private let poseLock = NSLock()
    private var latestPose = HeadPose()
    private var reference = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    // Store a reference to self for the C callback context
    private var callbackContext: UnsafeMutableRawPointer?

    deinit {
        stop()
    }

    // MARK: - Public

    /// Check if any XReal glasses are connected (without opening the device).
    static func isDeviceAvailable() -> Bool {
        if !device_init() { return false }
        defer { device_exit() }

        let info = hid_enumerate(xreal_vendor_id, 0)
        let found = info != nil
        hid_free_enumeration(info)
        return found
    }

    /// Serial number of the connected glasses, used to store the calibration per device.
    static func connectedSerial() -> String? {
        guard device_init() else { return nil }
        defer { device_exit() }
        let list = hid_enumerate(xreal_vendor_id, 0)
        defer { hid_free_enumeration(list) }
        var item = list
        while let info = item?.pointee {
            if info.interface_number == xreal_imu_interface_id(info.product_id) {
                guard let serial = info.serial_number else { return "unknown" }
                let scalars = UnsafeBufferPointer(start: serial, count: wcslen(serial))
                    .compactMap { Unicode.Scalar(UInt32(bitPattern: $0)) }
                let text = String(String.UnicodeScalarView(scalars))
                return text.isEmpty ? "unknown" : text
            }
            item = info.next
        }
        return nil
    }

    static func storedGyroCorrection(serial: String) -> [Float]? {
        guard let values = UserDefaults.standard.array(forKey: "gyroCorrection.\(serial)") as? [Double],
              values.count == 3, values.allSatisfy({ abs($0) < 1 }) else { return nil }
        return values.map(Float.init)
    }

    /// How often the gyroscope correction was refined since start(); grows only while the
    /// glasses lie still.
    var correctionUpdates: Int {
        correctionLock.lock()
        defer { correctionLock.unlock() }
        return learnedUpdates
    }

    private let correctionLock = NSLock()
    private var learnedUpdates = 0
    private var serial = "unknown"

    /// Open the HID connection and start reading IMU data on a background thread.
    /// Returns false if the device could not be opened.
    func start(useStoredCorrection: Bool = true) -> Bool {
        guard !isRunning else { return true }

        serial = Self.connectedSerial() ?? "unknown"
        learnedUpdates = 0
        device = UnsafeMutablePointer<device_imu_type>.allocate(capacity: 1)
        device!.initialize(to: device_imu_type())

        // Store unretained pointer to self for the C callback
        callbackContext = Unmanaged.passUnretained(self).toOpaque()

        let err = device_imu_open(device!, { timestamp, event, ahrs in
            // This C callback is invoked from the HID read thread.
            // We don't use it directly — we poll orientation after each read.
        })

        if err != DEVICE_IMU_ERROR_NO_ERROR {
            print("[IMU] Failed to open device: error \(err.rawValue)")
            device?.deallocate()
            device = nil
            callbackContext = nil
            DispatchQueue.main.async { [weak self] in
                self?.isConnected = false
            }
            return false
        }

        optics = device!.pointee.calibration_json.flatMap { GlassesOptics(json: String(cString: $0)) }
            ?? GlassesOptics.standard
        print(String(format: "[IMU] Field of view %.1f°%@", optics.diagonal,
                     optics.isFromGlasses ? " (from the glasses)" : " (standard)"))

        if useStoredCorrection, let stored = Self.storedGyroCorrection(serial: serial) {
            device!.pointee.gyro_correction = (stored[0], stored[1], stored[2])
            device!.pointee.gyro_correction_updates = 1
        }

        isRunning = true
        DispatchQueue.main.async { [weak self] in
            self?.isConnected = true
        }

        readQueue = DispatchQueue(label: "com.ultraxreal.imu", qos: .userInteractive)
        readQueue?.async { [weak self] in
            self?.readLoop()
        }
        return true
    }

    /// Stop reading and close the HID connection.
    func stop() {
        isRunning = false

        // Let the read loop finish (at most one read timeout, or one reconnect attempt)
        // before freeing the device; while reconnecting it may replace the device.
        readQueue?.sync {}
        if let dev = device {
            device_imu_close(dev)
            dev.deallocate()
            device = nil
        }

        callbackContext = nil

        DispatchQueue.main.async { [weak self] in
            self?.isConnected = false
        }
    }

    /// Capture current orientation as the "zero" reference point.
    /// All subsequent orientations will be relative to this.
    func recenter() {
        poseLock.lock()
        reference = latestPose.orientation
        poseLock.unlock()
    }

    /// Latest head pose relative to the reference. Can be called from any thread.
    /// Head orientation in the sensor's own frame, independent of centering.
    var orientation: simd_quatf {
        poseLock.lock()
        defer { poseLock.unlock() }
        return latestPose.orientation
    }

    var relativePose: HeadPose {
        poseLock.lock()
        defer { poseLock.unlock() }
        var pose = latestPose
        pose.orientation = reference.inverse * pose.orientation
        return pose
    }

    // MARK: - Private

    /// Rate and acceleration come from a straight line fitted to the last 10 samples. A
    /// low-pass filter would lag behind fast movements; this has no delay and, on recorded
    /// head movements, predicted three times more precisely.
    private static let fitLength = 10

    private func readLoop() {
        var history = [SIMD3<Float>](repeating: .zero, count: Self.fitLength)
        var next = 0
        var filled = 0
        var knownUpdates = device?.pointee.gyro_correction_updates ?? 0
        var temperatureModel = GyroTemperatureModel(serial: serial)
        if let dev = device { temperatureModel.apply(to: dev) }
        // After reconnecting: the orientation before, and samples to wait for the filter
        var resume: (lastOrientation: simd_quatf, samplesLeft: Int)?
        var debugDrop = UserDefaults.standard.double(forKey: "spatialDebugDropSensorAfter")
        let started = CACurrentMediaTime()
        var lastSample = (timestamp: UInt64(0), time: started)
        var invalidReadings = 0
        while isRunning, let dev = device {
            var err = device_imu_read(dev, 16) // 16ms timeout ≈ 60Hz
            if debugDrop > 0, CACurrentMediaTime() - started > debugDrop {
                debugDrop = 0
                err = DEVICE_IMU_ERROR_UNPLUGGED  // test hook: behave as if the connection dropped
            }

            // The picture would stand still on the head without the sensor noticing: the
            // sensor stopped sending, or the filter holds no valid orientation any more.
            let now = CACurrentMediaTime()
            if dev.pointee.last_timestamp != lastSample.timestamp {
                lastSample = (dev.pointee.last_timestamp, now)
            }
            invalidReadings = err == DEVICE_IMU_ERROR_INVALID_VALUE ? invalidReadings + 1 : 0
            let silent = now - lastSample.time > 1
            let invalid = invalidReadings > 100

            if err == DEVICE_IMU_ERROR_UNPLUGGED || silent || invalid {
                // A jolt on the cable can drop the sensor while the picture keeps running.
                // Open it again and carry on where the head was.
                logPublic("[IMU] Sensor connection lost (%@)",
                      silent ? "no data for 1 s" : invalid ? "invalid orientation" : "read error")
                DispatchQueue.main.async { [weak self] in self?.isConnected = false }
                let lost = CACurrentMediaTime()
                poseLock.lock()
                let lastOrientation = latestPose.orientation
                latestPose.rate = .zero  // the picture holds still instead of turning on
                latestPose.acceleration = .zero
                poseLock.unlock()
                guard let fresh = reopen(replacing: dev) else { break }
                logPublic("[IMU] Sensor connected again after %.1f s", CACurrentMediaTime() - lost)
                DispatchQueue.main.async { [weak self] in self?.isConnected = true }
                knownUpdates = fresh.pointee.gyro_correction_updates
                temperatureModel.apply(to: fresh)
                filled = 0
                resume = (lastOrientation, 500)
                lastSample = (0, CACurrentMediaTime())
                invalidReadings = 0
                continue
            }

            if dev.pointee.gyro_correction_updates != knownUpdates {
                knownUpdates = dev.pointee.gyro_correction_updates
                let c = dev.pointee.gyro_correction
                UserDefaults.standard.set([Double(c.0), Double(c.1), Double(c.2)],
                                          forKey: "gyroCorrection.\(serial)")
                correctionLock.lock()
                learnedUpdates += 1
                correctionLock.unlock()
                temperatureModel.learn(from: dev)
            }

            if err == DEVICE_IMU_ERROR_NO_ERROR, let ahrs = dev.pointee.ahrs {
                let q = device_imu_get_orientation(ahrs)
                let r = dev.pointee.rotation_rate
                history[next] = SIMD3(r.0, r.1, r.2)
                next = (next + 1) % Self.fitLength
                filled = min(filled + 1, Self.fitLength)
                let (rate, acceleration) = filled == Self.fitLength
                    ? Self.fitLine(history, newest: (next + Self.fitLength - 1) % Self.fitLength)
                    : (history[(next + Self.fitLength - 1) % Self.fitLength], .zero)
                let orientation = simd_quatf(ix: q.x, iy: q.y, iz: q.z, r: q.w)
                if let pending = resume {
                    // Let the new filter find gravity first. Its heading starts anywhere:
                    // turn the center by the same amount, so the picture stays where it was.
                    guard pending.samplesLeft <= 0 else {
                        resume = (pending.lastOrientation, pending.samplesLeft - 1)
                        continue
                    }
                    resume = nil
                    if let now = Self.heading(orientation), let before = Self.heading(pending.lastOrientation) {
                        turnCenter(by: (now - before) * 180 / .pi)
                    }
                }
                poseLock.lock()
                latestPose = HeadPose(orientation: simd_quatf(ix: q.x, iy: q.y, iz: q.z, r: q.w),
                                      rate: rate, acceleration: acceleration, time: CACurrentMediaTime())
                poseLock.unlock()
            }
        }
    }

    /// Close the lost connection and open the sensor again, keeping what was learned. Tries
    /// once a second until it works or the service is stopped. Runs on the reading thread.
    private func reopen(replacing old: UnsafeMutablePointer<device_imu_type>) -> UnsafeMutablePointer<device_imu_type>? {
        let correction = old.pointee.gyro_correction
        let updates = old.pointee.gyro_correction_updates
        device_imu_close(old)
        old.deallocate()
        device = nil
        while isRunning {
            for _ in 0..<10 where isRunning { Thread.sleep(forTimeInterval: 0.1) }
            // Other glasses: let the app start a new service for them
            guard isRunning, let current = Self.connectedSerial() else { continue }
            guard current == serial else { break }
            let fresh = UnsafeMutablePointer<device_imu_type>.allocate(capacity: 1)
            fresh.initialize(to: device_imu_type())
            if device_imu_open(fresh, { _, _, _ in }) == DEVICE_IMU_ERROR_NO_ERROR {
                fresh.pointee.gyro_correction = correction
                fresh.pointee.gyro_correction_updates = updates
                device = fresh
                return fresh
            }
            fresh.deallocate()
        }
        DispatchQueue.main.async { [weak self] in
            self?.isConnected = false
            self?.isRunning = false
        }
        return nil
    }

    /// Least-squares line through the samples, one per millisecond: value and slope at the
    /// newest sample.
    private static func fitLine(_ samples: [SIMD3<Float>], newest: Int) -> (SIMD3<Float>, SIMD3<Float>) {
        let n = samples.count
        var sumK: Float = 0, sumKK: Float = 0
        var sumY = SIMD3<Float>.zero, sumKY = SIMD3<Float>.zero
        for age in 0..<n {
            let k = -Float(age) / 1000  // seconds before the newest sample
            let y = samples[(newest - age + n) % n]
            sumK += k
            sumKK += k * k
            sumY += y
            sumKY += k * y
        }
        let slope = (Float(n) * sumKY - sumK * sumY) / (Float(n) * sumKK - sumK * sumK)
        return ((sumY - slope * sumK) / Float(n), slope)
    }

    // MARK: - Following the head (travel mode)

    /// How far the head is turned away from the center, in degrees around the vertical axis.
    var headingOffset: Float? {
        poseLock.lock()
        defer { poseLock.unlock() }
        guard let head = Self.heading(latestPose.orientation), let center = Self.heading(reference) else { return nil }
        let offset = head - center
        return atan2(sin(offset), cos(offset)) * 180 / .pi
    }

    /// Turn the center around the vertical axis.
    func turnCenter(by degrees: Float) {
        poseLock.lock()
        reference = (simd_quatf(angle: degrees * .pi / 180, axis: SIMD3(0, 0, 1)) * reference).normalized
        poseLock.unlock()
    }

    /// Compass direction of the view in radians; nil when looking straight up or down.
    private static func heading(_ q: simd_quatf) -> Float? {
        let forward = q.act(SIMD3<Float>(1, 0, 0))
        guard forward.x * forward.x + forward.y * forward.y > 0.01 else { return nil }
        return atan2(forward.y, forward.x)
    }
}

/// How the gyroscope bias of one pair of glasses changes with temperature, learned over
/// several sessions from the moments the glasses lay still. Runs on the reading thread.
struct GyroTemperatureModel {
    private let key: String
    /// Mean bias per half degree: temperature bucket → (x, y, z, count)
    private var buckets: [Int: SIMD4<Double>] = [:]
    private var slope = SIMD3<Float>.zero

    /// Only with this much spread the slope can be told apart from noise.
    private static let minimumSpan: Float = 3
    private static let maximumSlope: Float = 0.03  // deg/s per °C

    init(serial: String) {
        key = "gyroTemperature.\(serial)"
        for entry in UserDefaults.standard.array(forKey: key) as? [[Double]] ?? [] where entry.count == 5 {
            buckets[Int(entry[0])] = SIMD4(entry[1], entry[2], entry[3], entry[4])
        }
        slope = fit()
    }

    func apply(to device: UnsafeMutablePointer<device_imu_type>) {
        device.pointee.gyro_temperature_slope = (slope.x, slope.y, slope.z)
    }

    mutating func learn(from device: UnsafeMutablePointer<device_imu_type>) {
        let mean = device.pointee.still_last_mean
        let bucket = Int((device.pointee.still_last_temperature * 2).rounded())
        var entry = buckets[bucket] ?? .zero
        let count = min(entry.w + 1, 600)  // later sessions keep some weight
        let sample = SIMD3(Double(mean.0), Double(mean.1), Double(mean.2))
        let old = SIMD3(entry.x, entry.y, entry.z)
        let updated = old + (sample - old) / count
        entry = SIMD4(updated.x, updated.y, updated.z, count)
        buckets[bucket] = entry
        slope = fit()
        apply(to: device)
        UserDefaults.standard.set(buckets.map { [Double($0.key), $0.value.x, $0.value.y, $0.value.z, $0.value.w] },
                                  forKey: key)
    }

    /// Weighted least-squares slope over the buckets, zero while the spread is too small.
    private func fit() -> SIMD3<Float> {
        let used = buckets.filter { $0.value.w >= 5 }
        guard let low = used.keys.min(), let high = used.keys.max(),
              Float(high - low) / 2 >= Self.minimumSpan else { return .zero }
        var sw = 0.0, st = 0.0, stt = 0.0
        var sy = SIMD3<Double>.zero, sty = SIMD3<Double>.zero
        for (bucket, value) in used {
            let t = Double(bucket) / 2, w = min(value.w, 60)
            let y = SIMD3(value.x, value.y, value.z)
            sw += w; st += w * t; stt += w * t * t
            sy += w * y; sty += w * t * y
        }
        let slope = (sw * sty - st * sy) / (sw * stt - st * st)
        let limit = Double(Self.maximumSlope)
        return SIMD3<Float>(slope.clamped(lowerBound: SIMD3(repeating: -limit), upperBound: SIMD3(repeating: limit)))
    }
}

/// How the glasses' optics show the display: the direction in which each pixel is seen.
/// XREAL measures this for every pair in the factory, per eye, as a pinhole camera plus a
/// table of residual offsets. Both eyes show the same picture, so their mean is used.
struct GlassesOptics {
    /// Tangent of the viewing angle at the top left corner of the display (x right, y down).
    var origin: SIMD2<Float>
    /// Change of that tangent from the left to the right and from the top to the bottom edge.
    var span: SIMD2<Float>
    /// Residual offsets in the same units on a regular grid over the display, row by row.
    var offsets: [SIMD2<Float>]
    var gridSize: (columns: Int, rows: Int)
    var isFromGlasses: Bool

    /// Diagonal field of view in degrees.
    var diagonal: Double {
        let corner1 = origin, corner2 = origin + span
        let a = SIMD3<Double>(1, Double(corner1.x), Double(corner1.y))
        let b = SIMD3<Double>(1, Double(corner2.x), Double(corner2.y))
        return acos(simd_dot(a, b) / (simd_length(a) * simd_length(b))) * 180 / .pi
    }

    /// A 16:9 display with 46° diagonal, centered and without distortion.
    static let standard: GlassesOptics = {
        let half = Float(tan(23 * Double.pi / 180)) * SIMD2<Float>(16, 9) / Float(337).squareRoot()
        return GlassesOptics(origin: -half, span: 2 * half, offsets: Array(repeating: .zero, count: 4),
                             gridSize: (2, 2), isFromGlasses: false)
    }()

    private init(origin: SIMD2<Float>, span: SIMD2<Float>, offsets: [SIMD2<Float>],
                 gridSize: (columns: Int, rows: Int), isFromGlasses: Bool) {
        self.origin = origin
        self.span = span
        self.offsets = offsets
        self.gridSize = gridSize
        self.isFromGlasses = isFromGlasses
    }

    /// Reads "display" and "display_distortion" of the factory calibration.
    init?(json: String) {
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let display = root["display"] as? [String: Any],
              let resolution = display["resolution"] as? [Double], resolution.count == 2,
              resolution[0] > 0, resolution[1] > 0 else { return nil }
        let size = SIMD2(resolution[0], resolution[1])

        // Pinhole model per eye: focal length and optical center in pixels
        var focal = SIMD2<Double>.zero, center = SIMD2<Double>.zero
        for eye in ["left", "right"] {
            guard let k = display["k_\(eye)_display"] as? [Double], k.count == 9,
                  k[0] > size.x / 2, k[4] > size.y / 2 else { return nil }  // at most 90° wide
            focal += SIMD2(k[0], k[4]) / 2
            center += SIMD2(k[2], k[5]) / 2
        }
        guard simd_length(center - size / 2) < 0.1 * size.x else { return nil }

        // Offset table per eye: points (u, v) on the display seen at (u', v') of the pinhole model
        let columns = 97, rows = 55
        var offsets = [SIMD2<Float>](repeating: .zero, count: columns * rows)
        if let distortion = root["display_distortion"] as? [String: Any] {
            var tables: [OffsetTable] = []
            for eye in ["left", "right"] {
                if let side = distortion["\(eye)_display"] as? [String: Any],
                   let table = OffsetTable(side, size: size) {
                    tables.append(table)
                }
            }
            if tables.count == 2 {
                for row in 0..<rows {
                    for column in 0..<columns {
                        let point = SIMD2(Double(column) / Double(columns - 1), Double(row) / Double(rows - 1)) * size
                        let offset = (tables[0].offset(at: point) + tables[1].offset(at: point)) / 2
                        offsets[row * columns + column] = SIMD2<Float>(offset / focal)
                    }
                }
            }
        }

        self.init(origin: SIMD2<Float>(-center / focal), span: SIMD2<Float>(size / focal),
                  offsets: offsets, gridSize: (columns, rows), isFromGlasses: true)
    }

    /// Offsets on a rectangular grid with uneven spacing, interpolated bilinearly.
    private struct OffsetTable {
        var xs: [Double], ys: [Double]
        var values: [SIMD2<Double>]  // row by row

        init?(_ side: [String: Any], size: SIMD2<Double>) {
            guard (side["type"] as? Double) != 0,
                  let data = side["data"] as? [Double],
                  let columns = side["num_col"] as? Double, let rows = side["num_row"] as? Double,
                  columns >= 2, rows >= 2, data.count == Int(columns * rows) * 4 else { return nil }
            let n = Int(columns)
            xs = (0..<n).map { data[$0 * 4] }
            ys = (0..<Int(rows)).map { data[$0 * n * 4 + 1] }
            values = stride(from: 0, to: data.count, by: 4).map { SIMD2(data[$0 + 2] - data[$0], data[$0 + 3] - data[$0 + 1]) }
            // The grid must be regular and cover the display; offsets stay small
            guard zip(xs, xs.dropFirst()).allSatisfy({ $0 < $1 }), zip(ys, ys.dropFirst()).allSatisfy({ $0 < $1 }),
                  xs.first == 0, ys.first == 0, xs.last == size.x, ys.last == size.y,
                  values.allSatisfy({ simd_length($0) < 0.05 * size.x }) else { return nil }
            for (index, value) in stride(from: 0, to: data.count, by: 4).enumerated() {
                guard data[value] == xs[index % n], data[value + 1] == ys[index / n] else { return nil }
            }
        }

        func offset(at point: SIMD2<Double>) -> SIMD2<Double> {
            func locate(_ grid: [Double], _ value: Double) -> (Int, Double) {
                var i = 0
                while i < grid.count - 2 && value > grid[i + 1] { i += 1 }
                return (i, min(max((value - grid[i]) / (grid[i + 1] - grid[i]), 0), 1))
            }
            let (i, fx) = locate(xs, point.x), (j, fy) = locate(ys, point.y)
            let n = xs.count
            let top = values[j * n + i] * (1 - fx) + values[j * n + i + 1] * fx
            let bottom = values[(j + 1) * n + i] * (1 - fx) + values[(j + 1) * n + i + 1] * fx
            return top * (1 - fy) + bottom * fy
        }
    }
}
