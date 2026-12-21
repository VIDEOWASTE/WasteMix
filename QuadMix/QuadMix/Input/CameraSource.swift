import AVFoundation
import CoreVideo

/// Thin consumer that pulls frames from CameraHub's shared multi-cam session.
/// Multiple CameraSource instances for different positions can stream
/// concurrently on iPad Pro.
final class CameraSource: NSObject, FrameProvider {
    let position: AVCaptureDevice.Position
    private(set) var isActive = false
    /// Set by start(), cleared by stop(). The permission prompt can outlive the
    /// source; without this a cleared channel could still switch the camera on.
    private var wantsToRun = false

    init(position: AVCaptureDevice.Position) {
        self.position = position
        super.init()
    }

    var latestPixelBuffer: CVPixelBuffer? {
        CameraHub.shared.latestBuffer(for: position)
    }

    func start() {
        wantsToRun = true
        Task { @MainActor in
            let granted = await Self.requestPermission()
            NSLog("[Camera] Permission granted: %d for position %d", granted ? 1 : 0, position.rawValue)
            guard granted, wantsToRun else { return }
            CameraHub.shared.register(self, position: self.position)
            self.isActive = true
        }
    }

    func stop() {
        wantsToRun = false
        CameraHub.shared.unregister(self, position: self.position)
        isActive = false
    }

    static func requestPermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .authorized { return true }
        if status == .notDetermined {
            return await AVCaptureDevice.requestAccess(for: .video)
        }
        return false
    }
}
