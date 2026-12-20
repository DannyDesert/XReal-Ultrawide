import Foundation
import Combine
import QuartzCore
import simd

/// Head pose at one moment.
struct HeadPose {
    var orientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    var rate = SIMD3<Float>.zero  // smoothed rotation rate, degrees per second
    var time: CFTimeInterval = 0  // host time of arrival
}

/// Wraps the xrealair-sdk-macos C driver and provides the latest head pose.
///
/// Reads gyroscope + accelerometer from XReal Air glasses over USB HID at 1000 Hz on its
/// own thread. The renderer picks up the pose directly, without a detour via the main thread.
final class XRealIMUService: ObservableObject {

    @Published private(set) var isConnected = false

    private var device: UnsafeMutablePointer<device_imu_type>?
    private var readQueue: DispatchQueue?
    private var isRunning = false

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

        if let dev = device {
            // Let the read loop finish (at most one read timeout) before freeing the device
            readQueue?.sync {}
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
    var relativePose: HeadPose {
        poseLock.lock()
        defer { poseLock.unlock() }
        var pose = latestPose
        pose.orientation = reference.inverse * pose.orientation
        return pose
    }

    // MARK: - Private

    /// Low-pass for the rotation rate (25 Hz at 1000 samples/s) and the delay it causes.
    private static let rateSmoothing: Float = 0.136
    static let rateDelay = 0.0064

    private func readLoop() {
        var rate = SIMD3<Float>.zero
        var knownUpdates = device?.pointee.gyro_correction_updates ?? 0
        while isRunning, let dev = device {
            let err = device_imu_read(dev, 16) // 16ms timeout ≈ 60Hz

            if err == DEVICE_IMU_ERROR_UNPLUGGED {
                print("[IMU] Device unplugged")
                DispatchQueue.main.async { [weak self] in
                    self?.isConnected = false
                    self?.isRunning = false
                }
                return
            }

            if dev.pointee.gyro_correction_updates != knownUpdates {
                knownUpdates = dev.pointee.gyro_correction_updates
                let c = dev.pointee.gyro_correction
                UserDefaults.standard.set([Double(c.0), Double(c.1), Double(c.2)],
                                          forKey: "gyroCorrection.\(serial)")
                correctionLock.lock()
                learnedUpdates += 1
                correctionLock.unlock()
            }

            if err == DEVICE_IMU_ERROR_NO_ERROR, let ahrs = dev.pointee.ahrs {
                let q = device_imu_get_orientation(ahrs)
                let r = dev.pointee.rotation_rate
                rate += (SIMD3(r.0, r.1, r.2) - rate) * Self.rateSmoothing
                poseLock.lock()
                latestPose = HeadPose(orientation: simd_quatf(ix: q.x, iy: q.y, iz: q.z, r: q.w),
                                      rate: rate, time: CACurrentMediaTime())
                poseLock.unlock()
            }
        }
    }
}
