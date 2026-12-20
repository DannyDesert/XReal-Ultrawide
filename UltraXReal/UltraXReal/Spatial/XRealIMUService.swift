import Foundation
import Combine
import simd

/// Wraps the xrealair-sdk-macos C driver to publish IMU orientation data.
///
/// Reads gyroscope + accelerometer from XReal Air glasses over USB HID,
/// runs Madgwick sensor fusion, and publishes quaternion orientation at ~60Hz.
final class XRealIMUService: ObservableObject {

    @Published private(set) var isConnected = false
    @Published private(set) var orientation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    let orientationSubject = PassthroughSubject<simd_quatf, Never>()

    private var device: UnsafeMutablePointer<device_imu_type>?
    private var readQueue: DispatchQueue?
    private var isRunning = false
    private var referenceQuat: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var hasReference = false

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
        referenceQuat = orientation
        hasReference = true
    }

    /// Orientation relative to the reference (identity if not recentered).
    var relativeOrientation: simd_quatf {
        if hasReference {
            return referenceQuat.inverse * orientation
        }
        return orientation
    }

    // MARK: - Private

    private func readLoop() {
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
                let quat = simd_quatf(ix: q.x, iy: q.y, iz: q.z, r: q.w)

                DispatchQueue.main.async { [weak self] in
                    self?.orientation = quat
                }
                orientationSubject.send(quat)
            }
        }
    }
}
