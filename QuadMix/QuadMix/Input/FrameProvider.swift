import CoreVideo
import Metal

protocol FrameProvider: AnyObject {
    var latestPixelBuffer: CVPixelBuffer? { get }
    var latestFrame: SourceFrame? { get }
    var isActive: Bool { get }
    func start()
    func stop()
}

extension FrameProvider {
    var latestFrame: SourceFrame? {
        guard let pb = latestPixelBuffer else { return nil }
        return MetalContext.shared.textureConverter.frame(from: pb)
    }
}
