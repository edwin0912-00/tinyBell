#if canImport(AppKit)
import AppKit
import AVFoundation
import CoreImage
import TinyBellCore

// The child's camera for the video call (docs/intercom-protocol.md, "Video").
//
// The consent boundary is the microphone's, one step stricter:
//   - The camera is touched in exactly one place, IntercomCamera.run, reached
//     only from IntercomCamera.start, which IntercomOverlay calls only while
//     its session says cameraIsOpen: a live call AND the child's own tap on
//     "Камера" or "Прийняти з камерою". No message from the relay gets here.
//   - start() refuses unless the system permission is "allowed" and `permit`
//     agrees, a second check that does not trust the caller.
//   - The frame gate closes BEFORE the session is torn down, and every picture
//     is re-checked against the gate right before it leaves this file.
//   - Capture is low-res, ~6 pictures a second, one picture at a time in
//     memory. No file, no recording, no capture outside a live call.

// MARK: - Capture

/// Cuts the built-in camera into small JPEGs. It runs only between `start()`
/// and `stop()`; `stop()` stops the session and releases the device.
final class IntercomCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Access { case allowed, denied }
    enum Failure { case denied, noCamera, failed }

    /// Wire size: 320 px wide, JPEG quality 0.5.
    static let width: CGFloat = 320
    static let quality = 0.5

    /// One picture (base64 JPEG) and the ticket of the start that made it.
    /// Called on the frame queue. Re-check `isOpen(ticket)` before using it.
    var onFrame: ((String, Int) -> Void)?
    /// The camera could not run, or stopped by itself. Called on the main
    /// thread, and not after `stop()`.
    var onFailure: ((Failure) -> Void)?
    /// A second, independent check read on the main thread right before the
    /// camera starts. Wired to "the session says the camera is open". With no
    /// answer or a "no", `start()` refuses.
    var permit: (() -> Bool)?

    private let sessionQueue = DispatchQueue(label: "tinybell.intercom.camera.session")
    private let frameQueue = DispatchQueue(label: "tinybell.intercom.camera.frames")
    private let lock = NSLock()
    private var gateOpen = false
    private var ticket = 0
    // Touched only on `sessionQueue`.
    private var running: AVCaptureSession?
    private var errorObserver: NSObjectProtocol?
    // Touched only on `frameQueue`.
    private var pacer = FramePacer()
    private var pacerTicket = -1
    private var encoder: FrameEncoder?

    private var quitObserver: NSObjectProtocol?

    override init() {
        super.init()
        // The device is released on a quit as well, not only on a hang up.
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.shutdown() }
    }

    deinit {
        if let o = quitObserver { NotificationCenter.default.removeObserver(o) }
    }

    /// True while the start that was issued `ticket` is still wanted.
    func isOpen(_ ticket: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gateOpen && self.ticket == ticket
    }

    // MARK: permission

    /// Ask the system for camera access if the child was never asked. This
    /// only asks: nothing is captured. `willAsk` runs just before the system
    /// prompt (the caller makes room for it); `done` runs on the main thread.
    func ensureAccess(willAsk: () -> Void, done: @escaping (Access) -> Void) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            done(.allowed)
        case .notDetermined:
            willAsk()
            AVCaptureDevice.requestAccess(for: .video) { ok in
                log("intercom: camera permission answer: \(ok)")
                DispatchQueue.main.async { done(ok ? .allowed : .denied) }
            }
        default:
            log("intercom: camera permission is \(status.rawValue) (2 denied, 1 restricted)")
            done(.denied)
        }
    }

    // MARK: start and stop

    /// Start the camera. Call only when the session reports the camera open.
    /// Returns the capture session, for the self-preview, or nil when refused.
    func start() -> AVCaptureSession? {
        guard permit?() == true else {
            log("intercom: camera refused, the session does not have the camera open")
            return nil
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .authorized else {
            log("intercom: camera refused, permission is \(status.rawValue) (3 = allowed)")
            return nil
        }
        let session = AVCaptureSession()
        lock.lock()
        gateOpen = true
        ticket += 1
        let mine = ticket
        lock.unlock()
        sessionQueue.async { [self] in
            guard isOpen(mine) else { return }   // stopped before the session started
            run(session, mine)
        }
        return session
    }

    /// Close the gate at once, so nothing more is sent, then stop the session
    /// and release the device.
    func stop() {
        lock.lock()
        gateOpen = false
        ticket += 1
        lock.unlock()
        sessionQueue.async { [self] in dispose() }
        frameQueue.async { [self] in encoder = nil }
    }

    // The app is quitting: wait until the device is released.
    private func shutdown() {
        lock.lock()
        gateOpen = false
        ticket += 1
        lock.unlock()
        sessionQueue.sync { dispose() }
    }

    // Everything below runs on `sessionQueue`.

    private func run(_ session: AVCaptureSession, _ mine: Int) {
        dispose()   // never two sessions
        guard let device = IntercomCamera.builtInCamera() else { fail(.noCamera, mine); return }
        guard let input = try? AVCaptureDeviceInput(device: device) else { fail(.failed, mine); return }
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: frameQueue)
        session.beginConfiguration()
        session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .low
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            fail(.failed, mine)
            return
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        running = session
        errorObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: session, queue: nil
        ) { [weak self] _ in
            self?.sessionQueue.async { self?.fail(.failed, mine) }
        }
        guard isOpen(mine) else { dispose(); return }   // stopped while configuring: never start the device
        session.startRunning()
        if !isOpen(mine) { dispose() }                  // stopped while starting
    }

    // The built-in camera and nothing else. A phone nearby (Continuity Camera)
    // or a webcam must not be picked silently; with no built-in camera there is
    // no camera.
    private static func builtInCamera() -> AVCaptureDevice? {
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera],
                                                     mediaType: .video, position: .unspecified).devices
        if let camera = found.first { return camera }
        // Some Intel Macs list the FaceTime camera under another device type.
        if let camera = AVCaptureDevice.default(for: .video), camera.localizedName.hasPrefix("FaceTime") {
            return camera
        }
        return nil
    }

    private func fail(_ why: Failure, _ mine: Int) {
        log("intercom: camera could not run (\(why))")
        dispose()
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isOpen(mine) else { return }
            self.onFailure?(why)
        }
    }

    private func dispose() {
        if let o = errorObserver {
            NotificationCenter.default.removeObserver(o)
            errorObserver = nil
        }
        guard let session = running else { return }
        running = nil
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        for output in session.outputs {
            (output as? AVCaptureVideoDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
            session.removeOutput(output)
        }
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
    }

    // MARK: AVCaptureVideoDataOutputSampleBufferDelegate (frame queue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        lock.lock()
        let open = gateOpen
        let mine = ticket
        lock.unlock()
        guard open else { return }
        if pacerTicket != mine {
            pacer.reset()
            pacerTicket = mine
        }
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let stamp = pts.isFinite ? pts : ProcessInfo.processInfo.systemUptime   // no usable stamp: use the clock
        guard pacer.admit(at: stamp), let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if encoder == nil { encoder = FrameEncoder(width: IntercomCamera.width, quality: IntercomCamera.quality) }
        guard let jpeg = encoder?.jpeg(from: pixels), isOpen(mine) else { return }
        onFrame?(jpeg.base64EncodedString(), mine)
    }
}

/// One camera picture to one small JPEG. Software Core Image: at this size and
/// rate it costs next to nothing and starts no GPU context for a video call.
private final class FrameEncoder {
    private let context = CIContext(options: [.useSoftwareRenderer: true])
    private let width: CGFloat
    private let quality: Double

    init(width: CGFloat, quality: Double) {
        self.width = width
        self.quality = quality
    }

    func jpeg(from pixels: CVPixelBuffer) -> Data? {
        let image = CIImage(cvPixelBuffer: pixels)
        let full = image.extent.width
        guard full > 0 else { return nil }
        let scale = min(1, width / full)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let picture = context.createCGImage(small, from: small.extent.integral) else { return nil }
        return NSBitmapImageRep(cgImage: picture).representation(using: .jpeg,
                                                                 properties: [.compressionFactor: quality])
    }
}

// MARK: - Views

/// The child's own small picture. It shows the live capture session, so what
/// the child sees here is what the camera is looking at right now.
final class CameraPreviewView: NSView {
    private var previewLayer: AVCaptureVideoPreviewLayer?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ session: AVCaptureSession) {
        clear()
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 2
        layer?.borderColor = NSColor(white: 1, alpha: 0.85).cgColor
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = bounds
        layer?.addSublayer(preview)
        previewLayer = preview
    }

    /// A mirror, as a child expects of a picture of themselves. It needs the
    /// session to be running, so it is set once the first picture is out.
    func mirror() {
        guard let connection = previewLayer?.connection, connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = true
    }

    func clear() {
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
    }

    override func layout() {
        super.layout()
        previewLayer?.frame = bounds
    }
}

/// The parent's picture, or a short line while there is none.
final class RemoteVideoView: NSView {
    private let picture = NSImageView()
    private let waiting: NSTextField

    init(frame: NSRect, waiting text: String) {
        waiting = Look.label(text, size: 16, color: Look.muted)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.isHidden = true
        addSubview(picture)
        waiting.alignment = .center
        addSubview(waiting)
    }

    required init?(coder: NSCoder) { fatalError("RemoteVideoView is built in code") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ image: NSImage) {
        picture.image = image
        picture.isHidden = false
        waiting.isHidden = true
    }

    /// Back to the waiting line. The last picture is dropped, not kept.
    func clear() {
        picture.image = nil
        picture.isHidden = true
        waiting.isHidden = false
    }

    override func layout() {
        super.layout()
        picture.frame = bounds
        waiting.frame = NSRect(x: 12, y: ((bounds.height - 22) / 2).rounded(), width: max(0, bounds.width - 24), height: 22)
    }
}

/// The red "Камера увімкнена" badge. It is shown for exactly as long as the
/// camera is capturing; it is the on-screen disclosure, like the mic banner.
final class CameraBadge: NSView {
    static let text = "Камера увімкнена"

    init() {
        let label = Look.label(CameraBadge.text, size: 15, weight: .semibold, color: .white)
        label.sizeToFit()
        let textWidth = ceil(label.frame.width)
        let textHeight = ceil(label.frame.height)
        super.init(frame: NSRect(x: 0, y: 0, width: textWidth + 38, height: 28))
        wantsLayer = true
        layer?.backgroundColor = Look.alert.cgColor
        layer?.cornerRadius = 14
        let dot = NSView(frame: NSRect(x: 12, y: 10, width: 8, height: 8))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.white.cgColor
        dot.layer?.cornerRadius = 4
        addSubview(dot)
        label.frame = NSRect(x: 26, y: ((28 - textHeight) / 2).rounded(), width: textWidth, height: textHeight)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("CameraBadge is built in code") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif
