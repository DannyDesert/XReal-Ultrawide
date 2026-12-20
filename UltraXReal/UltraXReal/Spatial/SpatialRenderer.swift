import AppKit
import Metal
import MetalKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import Combine
import simd

/// Data passed to the Metal fragment shader (layout must match SpatialShaders.metal).
struct SpatialUniforms {
    var headRotation: simd_float3x3     // head frame → reference frame
    var tanHalfFOV: SIMD2<Float>        // half extent of the view at distance 1
    var displayHalfExtent: SIMD2<Float> // half extent of the display at distance 1
}

/// Captures the virtual display via ScreenCaptureKit, applies head-tracking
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

    private let virtualDisplayID: CGDirectDisplayID
    private let spatialTracker: SpatialTracker

    // Metal
    private var metalDevice: MTLDevice!
    private var commandQueue: MTLCommandQueue!
    private var pipelineState: MTLRenderPipelineState!
    private var textureCache: CVMetalTextureCache!

    // Display output
    private var outputWindow: NSWindow?
    private var outputDisplayID: CGDirectDisplayID?
    private var cursorWasOnCanvas = false
    private var metalView: MTKView!

    // Screen capture
    private var stream: SCStream?
    private var captureQueue = DispatchQueue(label: "com.ultraxreal.capture", qos: .userInteractive)

    // Frame management
    private var currentPixelBuffer: CVPixelBuffer?
    private let frameLock = NSLock()

    // FPS counter
    private var frameCount = 0
    private var fpsTimer: Timer?

    // Canvas dimensions
    let canvasWidth: Int
    let canvasHeight: Int

    /// Field of view of the glasses: 46° diagonal at 16:9, i.e. 40.6° horizontally.
    private let tanHalfFOV: SIMD2<Float> = {
        let x = tan(Float(40.6 / 2) * .pi / 180)
        return SIMD2(x, x * 9 / 16)
    }()

    init(virtualDisplayID: CGDirectDisplayID,
         spatialTracker: SpatialTracker,
         canvasWidth: Int = 3840,
         canvasHeight: Int = 2160) {
        self.virtualDisplayID = virtualDisplayID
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
            reportFailure("Metal could not be initialized.")
            return
        }

        guard setupOutputWindow() else {
            print("[Renderer] Failed to find XReal Air display for output")
            reportFailure("The XReal Air display was not found.")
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
                reportFailure("Screen capture could not be started: \(error.localizedDescription)")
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

        stream?.stopCapture { _ in }
        stream = nil

        metalView?.isPaused = true
        outputWindow?.orderOut(nil)
        outputWindow = nil
        metalView = nil

        frameLock.lock()
        currentPixelBuffer = nil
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

        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            print("[Renderer] Failed to create pipeline state: \(error)")
            return false
        }

        return true
    }

    // MARK: - Output Window

    private func setupOutputWindow() -> Bool {
        guard let xrealScreen = findXRealScreen() else {
            print("[Renderer] No XReal Air screen found")
            return false
        }

        outputDisplayID = xrealScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID

        metalView = MTKView(frame: CGRect(origin: .zero, size: xrealScreen.frame.size),
                            device: metalDevice)
        metalView.delegate = self
        metalView.framebufferOnly = true
        metalView.preferredFramesPerSecond = max(60, xrealScreen.maximumFramesPerSecond)
        metalView.colorPixelFormat = .bgra8Unorm_srgb
        metalView.isPaused = false
        metalView.enableSetNeedsDisplay = false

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
        outputWindow?.contentView = metalView
        outputWindow?.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        outputWindow?.makeKeyAndOrderFront(nil)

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

    private func findXRealScreen() -> NSScreen? {
        // Match NSScreen to XReal Air display by CGDirectDisplayID
        if let xrealDisplayID = DisplayMirrorHelper.findXRealDisplay(excludingDisplayID: virtualDisplayID) {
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
                if CGDisplayIsBuiltin(screenNumber) == 0 && screenNumber != virtualDisplayID {
                    return screen
                }
            }
        }

        return nil
    }

    // MARK: - Screen Capture

    private func startCapture() async throws {
        // The canvas can be missing for a moment while displays are being rearranged
        var found: SCDisplay?
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 300_000_000) }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            found = content.displays.first { $0.displayID == virtualDisplayID }
            if found != nil { break }
        }
        guard let display = found else { throw SpatialRendererError.displayNotFound }

        let filter = SCContentFilter(display: display, excludingWindows: [])

        let config = SCStreamConfiguration()
        config.width = canvasWidth
        config.height = canvasHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 5
        config.showsCursor = true

        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream?.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream?.startCapture()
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
        currentPixelBuffer = pixelBuffer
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
        reportFailure("Screen capture was stopped: \(error.localizedDescription)")
    }
}

// MARK: - MTKViewDelegate

extension SpatialRenderer: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// The output window covers the glasses' own desktop, so a cursor there could not click
    /// anything. Carry it across to the display on the other side. It must never be sent
    /// back where it came from: if the glasses sit between two displays, that traps it.
    private func keepCursorOffGlasses() {
        guard let glasses = outputDisplayID,
              let cursor = CGEvent(source: nil)?.location else { return }
        let canvas = CGDisplayBounds(virtualDisplayID)
        guard CGDisplayBounds(glasses).contains(cursor) else {
            cursorWasOnCanvas = canvas.contains(cursor)
            return
        }
        let mainID = CGMainDisplayID()
        let target = cursorWasOnCanvas && mainID != glasses ? CGDisplayBounds(mainID) : canvas
        guard target.width > 1 else { return }
        CGWarpMouseCursorPosition(CGPoint(
            x: min(max(cursor.x, target.minX + 1), target.maxX - 2),
            y: min(max(cursor.y, target.minY + 1), target.maxY - 2)
        ))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func draw(in view: MTKView) {
        keepCursorOffGlasses()

        guard let drawable = view.currentDrawable,
              let descriptor = view.currentRenderPassDescriptor else { return }

        // Get latest captured frame
        frameLock.lock()
        let pixelBuffer = currentPixelBuffer
        frameLock.unlock()

        guard let pixelBuffer else { return }

        // Zero-copy: create MTLTexture from pixel buffer via CVMetalTextureCache
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, pixelBuffer, nil,
            .bgra8Unorm_srgb, width, height, 0, &cvTexture
        )

        guard status == kCVReturnSuccess,
              let cvTex = cvTexture,
              let texture = CVMetalTextureGetTexture(cvTex) else { return }

        let state = spatialTracker.state
        var uniforms = SpatialUniforms(
            headRotation: simd_float3x3(state.orientation),
            tanHalfFOV: tanHalfFOV,
            displayHalfExtent: tanHalfFOV * Float(state.displaySize)
        )

        // Render
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SpatialUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        // Keep the captured frame alive until the GPU is done, otherwise ScreenCaptureKit
        // may reuse its memory while it is being drawn.
        let isFirstFrame = !firstFrameReported
        firstFrameReported = true
        commandBuffer.addCompletedHandler { [weak self] _ in
            withExtendedLifetime((cvTex, pixelBuffer)) {}
            if isFirstFrame {
                DispatchQueue.main.async { self?.onFirstFrame?() }
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()

        frameCount += 1
    }
}

// MARK: - Errors

enum SpatialRendererError: Error {
    case displayNotFound
    case metalSetupFailed
    case capturePermissionDenied
}
