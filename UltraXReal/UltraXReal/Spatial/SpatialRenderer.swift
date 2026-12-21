import AppKit
import Metal
import QuartzCore
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import Combine
import simd

/// Data passed to the Metal fragment shader (layout must match SpatialShaders.metal).
struct SpatialUniforms {
    var headRotation: simd_float3x3     // head frame → reference frame
    var displayHalfExtent: SIMD2<Float> // half extent of the display at distance 1
    var viewOrigin: SIMD2<Float>        // view direction (tangents) at the top left pixel
    var viewSpan: SIMD2<Float>          // change of it to the bottom right pixel
    var scanRotation: SIMD3<Float>      // head rotation from the middle to the bottom row
    var offsetScale: Float              // scale of the lens offsets (texture 1)
    var planeCenter: SIMD3<Float>       // middle of the screen, distance 1 = in front
    var planeRight: SIMD3<Float>        // unit vector along the screen to the right
    var planeNormal: SIMD3<Float>       // unit vector away from the user
    var screenRadius: Float             // radius of a curved screen; 0 = flat
}

/// Where the screens stand in space, seen from above (x forward, y right; z down is the
/// same for all). Several screens form a row that is symmetric around the view direction.
enum ScreenLayout {
    struct Plane {
        var center: SIMD3<Float>
        var right: SIMD3<Float>
        var normal: SIMD3<Float>
        /// A curved screen is part of an upright cylinder with this radius; 0 = flat.
        var radius: Float = 0
    }

    /// - Parameters:
    ///   - halfWidth: half the screen width at distance 1
    ///   - curvature: 0 = flat row, 1 = every screen is tangent to the circle around the user
    ///   - gap: space between the screens as a share of the screen width
    ///   - bend: how much each screen itself is curved: 0 = flat, 1 = a circle around the user
    static func planes(count: Int, halfWidth: Float, curvature: Float, gap: Float, bend: Float = 0) -> [Plane] {
        // A curved screen keeps its width along the arc; its edges come closer to the user
        let radius: Float = bend > 0.001 ? 1 / min(bend, 1) : 0
        let lateral = radius > 0 ? radius * sin(halfWidth / radius) : halfWidth
        let depth = radius > 0 ? radius * (1 - cos(halfWidth / radius)) : 0
        guard count > 1 else {
            return [Plane(center: SIMD3(1, 0, 0), right: SIMD3(0, 1, 0), normal: SIMD3(1, 0, 0), radius: radius)]
        }
        let spacing = 2 * halfWidth * max(gap, 0)
        // Angle between neighbours at which they face the user and still touch at the edges
        let step = min(max(curvature, 0), 1) * 2 * atan((lateral + spacing / 2) / (1 - depth))
        let middle = Float(count - 1) / 2

        // Build the row from the left edge of the first screen, then move it into place
        var planes: [Plane] = []
        var edge = SIMD3<Float>.zero
        for index in 0..<count {
            let turn = (Float(index) - middle) * step
            let right = SIMD3<Float>(-sin(turn), cos(turn), 0)
            let normal = SIMD3<Float>(cos(turn), sin(turn), 0)
            planes.append(Plane(center: edge + right * lateral + normal * depth, right: right, normal: normal,
                                radius: radius))
            if index < count - 1 {
                let next = (Float(index + 1) - middle) * step
                let between = simd_normalize(right + SIMD3(-sin(next), cos(next), 0))
                edge += right * (2 * lateral) + between * spacing
            }
        }
        // The middle of the row lies straight ahead; the screens next to the view direction
        // are as far away as a single screen
        let shift: SIMD3<Float>
        if count % 2 == 1 {
            shift = SIMD3<Float>(1, 0, 0) - planes[count / 2].center
        } else {
            let left = planes[count / 2 - 1], right = planes[count / 2]
            let leftEdge: SIMD3<Float> = left.center + left.right * lateral - left.normal * depth
            let rightEdge: SIMD3<Float> = right.center - right.right * lateral - right.normal * depth
            let joint: SIMD3<Float> = (leftEdge + rightEdge) / 2
            let offset = right.center - joint
            let distance = (1 - simd_dot(offset, right.normal)) / right.normal.x
            shift = SIMD3<Float>(distance, 0, 0) - joint
        }
        return planes.map { Plane(center: $0.center + shift, right: $0.right, normal: $0.normal, radius: $0.radius) }
    }
}

/// Captures the canvas or the laptop display via ScreenCaptureKit, applies head-tracking
/// viewport transform in Metal, and renders to a fullscreen window on the XReal Air.
final class SpatialRenderer: NSObject, ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var fps: Int = 0

    /// Called on the main queue when rendering could not be started.
    var onFailure: ((String) -> Void)?

    /// Called once on the main queue when the desktop is visible in the glasses.
    var onFirstFrame: (() -> Void)?
    private var firstFrameReported = false

    private var screenObserver: NSObjectProtocol?

    /// Displays shown side by side, from left to right.
    private let sourceDisplayIDs: [CGDirectDisplayID]
    private var lastCursorDisplay: CGDirectDisplayID?
    private let spatialTracker: SpatialTracker

    // Metal
    private var metalDevice: MTLDevice!
    private var commandQueue: MTLCommandQueue!
    private var pipelineState: MTLRenderPipelineState!
    private var textureCache: CVMetalTextureCache!

    // Display output
    private var outputWindow: NSWindow?
    private var outputDisplayID: CGDirectDisplayID?
    private var vsyncLink: VsyncLink?
    private var cursorTimer: Timer?

    /// How much later than announced frames really appear (measured).
    private let timingLock = NSLock()
    private var presentationDelay = 0.0
    private var latencies: [Double] = []
    private var droppedFrames = 0
    private var maxGPUTime = 0.0
    private var lastTimingLog = CACurrentMediaTime()
    private let debugLog = UserDefaults.standard.bool(forKey: "spatialDebugLog")

    // Screen capture, one stream per display
    private var streams: [SCStream?] = []
    private var captureQueue = DispatchQueue(label: "com.ultraxreal.capture", qos: .userInteractive)

    // Latest frame of every display (guarded by frameLock)
    private var pixelBuffers: [CVPixelBuffer?] = []
    private let frameLock = NSLock()

    // FPS counter
    private var frameCount = 0
    private var fpsTimer: Timer?

    // Canvas dimensions
    let canvasWidth: Int
    let canvasHeight: Int

    // Lens data of the glasses and the texture made from its offsets
    private var optics = GlassesOptics.standard
    private var offsetTexture: MTLTexture?

    init(sourceDisplayIDs: [CGDirectDisplayID],
         spatialTracker: SpatialTracker,
         canvasWidth: Int = 3840,
         canvasHeight: Int = 2160) {
        self.sourceDisplayIDs = sourceDisplayIDs
        self.pixelBuffers = Array(repeating: nil, count: sourceDisplayIDs.count)
        self.streams = Array(repeating: nil, count: sourceDisplayIDs.count)
        self.spatialTracker = spatialTracker
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        super.init()
    }

    deinit {
        stop()
    }

    // MARK: - Public

    func start() {
        guard !isRunning else { return }

        guard setupMetal() else {
            print("[Renderer] Failed to set up Metal")
            reportFailure(NSLocalizedString("The graphics system could not be started.", comment: ""))
            return
        }

        guard setupOutputWindow() else {
            print("[Renderer] Failed to find XReal Air display for output")
            reportFailure(NSLocalizedString("The glasses show no picture. Unplug them, plug them in again and try once more.", comment: ""))
            return
        }

        Task {
            do {
                try await startCapture()
                DispatchQueue.main.async { [weak self] in
                    self?.isRunning = true
                    self?.startFPSCounter()
                }
            } catch {
                print("[Renderer] Failed to start capture: \(error)")
                reportFailure(String(format: NSLocalizedString("The screen recording could not be started: %@", comment: ""), error.localizedDescription))
            }
        }
    }

    private func reportFailure(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onFailure?(message)
        }
    }

    func stop() {
        isRunning = false
        fpsTimer?.invalidate()
        fpsTimer = nil

        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }

        frameLock.lock()
        let running = streams
        streams = Array(repeating: nil, count: sourceDisplayIDs.count)
        frameLock.unlock()
        for stream in running { stream?.stopCapture { _ in } }

        cursorTimer?.invalidate()
        cursorTimer = nil
        vsyncLink?.stop()
        vsyncLink = nil
        outputWindow?.orderOut(nil)
        outputWindow = nil

        frameLock.lock()
        pixelBuffers = Array(repeating: nil, count: sourceDisplayIDs.count)
        frameLock.unlock()
    }

    // MARK: - Metal Setup

    private func setupMetal() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        metalDevice = device

        guard let queue = device.makeCommandQueue() else { return false }
        commandQueue = queue

        // Texture cache for zero-copy IOSurface → MTLTexture
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let textureCache = cache else { return false }
        self.textureCache = textureCache

        // Build render pipeline
        guard let library = device.makeDefaultLibrary(),
              let vertexFn = library.makeFunction(name: "spatialVertex"),
              let fragmentFn = library.makeFunction(name: "spatialFragment") else {
            print("[Renderer] Failed to load Metal shaders")
            return false
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        // sRGB formats make the shader filter in linear light, which keeps the brightness of
        // thin lines constant while they move
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        // Several screens are drawn one after the other and add up
        descriptor.colorAttachments[0].isBlendingEnabled = true
        descriptor.colorAttachments[0].rgbBlendOperation = .add
        descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
        descriptor.colorAttachments[0].destinationRGBBlendFactor = .one
        descriptor.colorAttachments[0].alphaBlendOperation = .max
        descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        descriptor.colorAttachments[0].destinationAlphaBlendFactor = .one

        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            print("[Renderer] Failed to create pipeline state: \(error)")
            return false
        }

        // Lens offsets as a small texture
        optics = spatialTracker.optics
        let grid = optics.gridSize
        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg32Float, width: grid.columns, height: grid.rows, mipmapped: false)
        textureDescriptor.usage = .shaderRead
        guard let offsets = device.makeTexture(descriptor: textureDescriptor) else { return false }
        optics.offsets.withUnsafeBytes {
            offsets.replace(region: MTLRegionMake2D(0, 0, grid.columns, grid.rows), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: grid.columns * MemoryLayout<SIMD2<Float>>.stride)
        }
        offsetTexture = offsets

        return true
    }

    // MARK: - Output Window

    private func setupOutputWindow() -> Bool {
        guard let xrealScreen = findXRealScreen() else {
            print("[Renderer] No XReal Air screen found")
            return false
        }

        outputDisplayID = xrealScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID

        outputWindow = NSWindow(
            contentRect: xrealScreen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // Don't pass `screen:` above: it makes contentRect relative to that screen,
        // which would apply the screen's origin twice and miss the glasses.
        outputWindow?.setFrame(xrealScreen.frame, display: false)
        outputWindow?.level = .screenSaver
        outputWindow?.isOpaque = true
        outputWindow?.backgroundColor = .black
        guard let view = makeRenderView(for: xrealScreen) else {
            print("[Renderer] No display link for the glasses")
            outputWindow = nil
            return false
        }
        outputWindow?.contentView = view
        outputWindow?.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        outputWindow?.makeKeyAndOrderFront(nil)

        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.keepCursorOffGlasses() }
        RunLoop.main.add(timer, forMode: .common)
        cursorTimer = timer

        // Follow the glasses when the display arrangement changes
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Only ever follow the glasses themselves, never another monitor
            guard let self, let screen = NSScreen.screens.first(where: {
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == self.outputDisplayID
            }) else { return }
            self.outputWindow?.setFrame(screen.frame, display: true)
        }

        return true
    }

    private func makeRenderView(for screen: NSScreen) -> NSView? {
        guard let displayID = outputDisplayID else { return nil }
        let scale = screen.backingScaleFactor
        let layer = CAMetalLayer()
        layer.device = metalDevice
        layer.pixelFormat = .bgra8Unorm_srgb
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.contentsScale = scale
        layer.drawableSize = CGSize(width: screen.frame.width * scale, height: screen.frame.height * scale)
        // Two buffers keep the queue short. Frames stay synchronized with the display:
        // without that, moving the head tears the picture into shifted bands.
        layer.maximumDrawableCount = 2

        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.layer = layer
        view.wantsLayer = true

        let link = VsyncLink(layer: layer, display: displayID) { [weak self] drawable, vsync in
            self?.render(to: drawable, presentedAt: vsync)
        }
        guard link.start() else { return nil }
        vsyncLink = link
        return view
    }

    private func findXRealScreen() -> NSScreen? {
        // Match NSScreen to XReal Air display by CGDirectDisplayID
        if let xrealDisplayID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: sourceDisplayIDs.first) {
            for screen in NSScreen.screens {
                if let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                   screenNumber == xrealDisplayID {
                    return screen
                }
            }
        }

        // Fallback: first external non-builtin screen that isn't our virtual display
        for screen in NSScreen.screens {
            if let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                if CGDisplayIsBuiltin(screenNumber) == 0 && !sourceDisplayIDs.contains(screenNumber)
                    && screenNumber != CGMainDisplayID() {
                    return screen
                }
            }
        }

        return nil
    }

    // MARK: - Screen Capture

    private func startCapture() async throws {
        // The screens can be missing for a moment while displays are being rearranged
        var found: [SCDisplay] = []
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 300_000_000) }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            found = sourceDisplayIDs.compactMap { id in content.displays.first { $0.displayID == id } }
            if found.count == sourceDisplayIDs.count { break }
        }
        guard found.count == sourceDisplayIDs.count else { throw SpatialRendererError.displayNotFound }
        for (index, display) in found.enumerated() {
            try await startCapture(of: display, index: index)
        }
    }

    private func startCapture(of display: SCDisplay, index: Int) async throws {
        let filter = SCContentFilter(display: display, excludingWindows: [])

        let config = SCStreamConfiguration()
        config.width = canvasWidth
        config.height = canvasHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 5
        config.showsCursor = true

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        frameLock.withLock { streams[index] = stream }
        try await stream.startCapture()
    }

    // MARK: - FPS Counter

    private func startFPSCounter() {
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.fps = self.frameCount
            self.frameCount = 0
        }
    }
}

// MARK: - SCStreamOutput

extension SpatialRenderer: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        frameLock.lock()
        if let index = streams.firstIndex(where: { $0 === stream }) {
            pixelBuffers[index] = pixelBuffer
        }
        frameLock.unlock()
    }
}

// MARK: - SCStreamDelegate

extension SpatialRenderer: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("[Renderer] Stream stopped: \(error)")
        DispatchQueue.main.async { [weak self] in
            self?.isRunning = false
        }
        reportFailure(String(format: NSLocalizedString("The screen recording was stopped: %@", comment: ""), error.localizedDescription))
    }
}

// MARK: - Rendering

extension SpatialRenderer {
    /// The output window covers the glasses' own desktop, so a cursor there could not click
    /// anything. The glasses only touch a corner of the desktop, so the cursor goes back to
    /// the display it came from.
    private func keepCursorOffGlasses() {
        guard let glasses = outputDisplayID,
              let cursor = CGEvent(source: nil)?.location else { return }
        guard CGDisplayBounds(glasses).contains(cursor) else {
            lastCursorDisplay = DisplayMirrorHelper.otherDisplays(excluding: [glasses])
                .first { CGDisplayBounds($0).contains(cursor) && CGDisplayMirrorsDisplay($0) == 0 }
            return
        }
        let fallback = sourceDisplayIDs.first ?? CGMainDisplayID()
        let target = CGDisplayBounds(lastCursorDisplay.flatMap { CGDisplayIsOnline($0) != 0 ? $0 : nil } ?? fallback)
        guard target.width > 1 else { return }
        CGWarpMouseCursorPosition(CGPoint(
            x: min(max(cursor.x, target.minX + 1), target.maxX - 2),
            y: min(max(cursor.y, target.minY + 1), target.maxY - 2)
        ))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Draw one frame. Runs on the render thread.
    private func render(to drawable: CAMetalDrawable, presentedAt announced: CFTimeInterval) {
        // Latest captured frames; zero-copy textures via CVMetalTextureCache
        frameLock.lock()
        let frames = pixelBuffers
        frameLock.unlock()

        var textures: [(index: Int, texture: MTLTexture, keep: CVMetalTexture, buffer: CVPixelBuffer)] = []
        for (index, frame) in frames.enumerated() {
            guard let pixelBuffer = frame else { continue }
            var cvTexture: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil, .bgra8Unorm_srgb,
                CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), 0, &cvTexture)
            if status == kCVReturnSuccess, let cvTex = cvTexture, let texture = CVMetalTextureGetTexture(cvTex) {
                textures.append((index, texture, cvTex, pixelBuffer))
            }
        }
        guard !textures.isEmpty else { return }

        timingLock.lock()
        let delay = presentationDelay
        timingLock.unlock()

        // Take the head pose as late as possible
        let state = spatialTracker.state(presentedAt: announced + delay)
        let poseTime = CACurrentMediaTime()
        // A field of view chosen by the user scales the whole view
        var scale: Float = 1
        if let chosen = state.fieldOfView {
            let degrees = Double.pi / 180
            scale = Float(tan(chosen / 2 * degrees) / tan(optics.diagonal / 2 * degrees))
        }
        // The display keeps the aspect ratio of what is captured
        let halfWidth: Float = optics.span.x / 2 * scale * Float(state.displaySize)
        let aspect: Float = Float(canvasHeight) / Float(canvasWidth)
        var uniforms = SpatialUniforms(
            headRotation: simd_float3x3(state.orientation),
            displayHalfExtent: SIMD2<Float>(halfWidth, halfWidth * aspect),
            viewOrigin: optics.origin * scale,
            viewSpan: optics.span * scale,
            scanRotation: state.scanRotation,
            offsetScale: scale,
            planeCenter: SIMD3(1, 0, 0),
            planeRight: SIMD3(0, 1, 0),
            planeNormal: SIMD3(1, 0, 0),
            screenRadius: 0
        )
        let planes = ScreenLayout.planes(count: sourceDisplayIDs.count, halfWidth: halfWidth,
                                         curvature: state.monitorCurvature, gap: state.monitorGap,
                                         bend: state.screenBend)

        // Render
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }

        // One pass per screen; the passes add up, since the screens do not overlap
        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(offsetTexture, index: 1)
        for frame in textures {
            let plane = planes[frame.index]
            uniforms.planeCenter = plane.center
            uniforms.planeRight = plane.right
            uniforms.planeNormal = plane.normal
            uniforms.screenRadius = plane.radius
            encoder.setFragmentTexture(frame.texture, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SpatialUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()

        // Keep the captured frame alive until the GPU is done, otherwise ScreenCaptureKit
        // may reuse its memory while it is being drawn.
        let isFirstFrame = !firstFrameReported
        firstFrameReported = true
        commandBuffer.addCompletedHandler { [weak self] buffer in
            self?.recordGPUTime(buffer.gpuEndTime - buffer.gpuStartTime)
            withExtendedLifetime(textures) {}
            if isFirstFrame {
                DispatchQueue.main.async { self?.onFirstFrame?() }
            }
        }
        drawable.addPresentedHandler { [weak self] shown in
            self?.recordPresentation(at: shown.presentedTime, announced: announced, poseTime: poseTime)
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()

        frameCount += 1
    }

    private func recordGPUTime(_ time: CFTimeInterval) {
        timingLock.lock()
        maxGPUTime = max(maxGPUTime, time)
        timingLock.unlock()
    }

    /// Learn when frames really appear, so that the prediction aims at the right moment.
    private func recordPresentation(at time: CFTimeInterval, announced: CFTimeInterval, poseTime: CFTimeInterval) {
        timingLock.lock()
        defer { timingLock.unlock() }
        if time > 0 {
            let error = min(max(time - announced, -0.03), 0.03)
            // Follow the median: single late frames must not shift the prediction
            presentationDelay += min(max(error - presentationDelay, -0.0001), 0.0001)
            latencies.append(time - poseTime)
        } else {
            droppedFrames += 1
        }
        let now = CACurrentMediaTime()
        guard now - lastTimingLog > 2 else { return }
        if debugLog, !latencies.isEmpty {
            let sorted = latencies.sorted()
            logPublic("[Timing] %.0f fps, pose to display median %.1f ms, 95%% %.1f ms, dropped %d, delay %.1f ms, GPU max %.1f ms",
                  Double(sorted.count) / (now - lastTimingLog), sorted[sorted.count / 2] * 1000,
                  sorted[sorted.count * 95 / 100] * 1000, droppedFrames, presentationDelay * 1000, maxGPUTime * 1000)
        }
        latencies.removeAll(keepingCapacity: true)
        droppedFrames = 0
        maxGPUTime = 0
        lastTimingLog = now
    }
}

// MARK: - Errors

enum SpatialRendererError: Error {
    case displayNotFound
    case metalSetupFailed
    case capturePermissionDenied
}

/// Renders on its own high-priority thread at a fixed time before each display refresh.
///
/// The display link only provides the timing. Drawing right before the refresh and asking
/// for the drawable at that moment keeps frames from queueing up in the window server.
private final class VsyncLink {
    private let layer: CAMetalLayer
    private let render: (CAMetalDrawable, CFTimeInterval) -> Void

    /// Time reserved for drawing a frame. With two buffers, 3.5 ms gave the most even timing.
    private let budget = 0.0035
    private var link: CVDisplayLink?
    private let lock = NSLock()
    private var vsync = 0.0
    private var period = 1.0 / 120
    private var stopped = false

    init(layer: CAMetalLayer, display: CGDirectDisplayID,
         render: @escaping (CAMetalDrawable, CFTimeInterval) -> Void) {
        self.layer = layer
        self.render = render
        CVDisplayLinkCreateWithCGDisplay(display, &link)
    }

    func start() -> Bool {
        guard let link else { return false }
        let ticks = CVGetHostClockFrequency()
        CVDisplayLinkSetOutputHandler(link) { [weak self] link, _, output, _, _ in
            guard let self else { return kCVReturnSuccess }
            let refresh = CVDisplayLinkGetActualOutputVideoRefreshPeriod(link)
            self.lock.lock()
            self.vsync = Double(output.pointee.hostTime) / ticks
            if refresh > 0.002, refresh < 0.05 { self.period = refresh }
            self.lock.unlock()
            return kCVReturnSuccess
        }
        guard CVDisplayLinkStart(link) == kCVReturnSuccess else { return false }
        let thread = Thread { [self] in run() }
        thread.name = "com.ultraxreal.render"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    func stop() {
        if let link { CVDisplayLinkStop(link) }
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private func run() {
        var last = 0.0
        while true {
            lock.lock()
            let (reference, period, stopped) = (self.vsync, self.period, self.stopped)
            lock.unlock()
            if stopped { return }
            guard reference > 0 else { Thread.sleep(forTimeInterval: 0.002); continue }

            // First refresh that can still be reached and was not served yet
            let earliest = max(CACurrentMediaTime() + budget, last + period / 2)
            let target = reference + ((earliest - reference) / period).rounded(.up) * period
            let wait = target - budget - CACurrentMediaTime()
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            last = target
            autoreleasepool {
                if let drawable = layer.nextDrawable() { render(drawable, target) }
            }
        }
    }
}
