import Metal
import MetalKit
import QuartzCore
import AVFoundation
import Photos
import UIKit

/// Weak proxy so CADisplayLink doesn't retain RenderEngine (CADisplayLink
/// retains its target — without this we'd leak the engine forever).
private final class DisplayLinkProxy {
    weak var engine: RenderEngine?
    @objc func tick() { engine?.tickRender() }
}

final class RenderEngine: NSObject {
    let mixerState: MixerState
    let outputConfig = OutputConfig()
    let transitionEngine = TransitionEngine()
    let audioEngine = AudioEngine()
    let outputRenderer = OutputRenderer()
    let displayManager = DisplayManager()
    let clipLibrary = ClipLibrary()
    lazy var recorder: ProgramRecorder = ProgramRecorder(clipLibrary: clipLibrary)

    private let ctx = MetalContext.shared
    private let compositorPipeline = CompositorPipeline()
    private(set) var channelRenderers: [ChannelRenderer] = []

    /// Stable composited output. The render loop writes here every tick.
    /// Any MTKView that wants to show the program just blits this — no view
    /// owns the loop, so a backgrounded scene can't freeze output for the
    /// other windows (Advanced Output, external display, NDI).
    let programTexture: MTLTexture

    private let inflightSemaphore = DispatchSemaphore(value: 2)
    private(set) var channelPreviewTextures: [MTLTexture?] = Array(repeating: nil, count: 4)

    private var displayLink: CADisplayLink?
    private let displayLinkProxy = DisplayLinkProxy()
    private var lastTimestamp: CFTimeInterval = 0
    /// LFO phase is measured from launch, not from boot, so it stays precise
    /// on machines that have been up for weeks.
    private let timeOrigin: CFTimeInterval = CACurrentMediaTime()

    init(mixerState: MixerState) {
        self.mixerState = mixerState

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Constants.defaultWidth,
            height: Constants.defaultHeight,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let tex = ctx.device.makeTexture(descriptor: desc) else {
            fatalError("Failed to allocate program texture")
        }
        self.programTexture = tex

        super.init()
        self.channelRenderers = mixerState.channels.map { ChannelRenderer(channel: $0) }

        displayLinkProxy.engine = self
        let link = CADisplayLink(target: displayLinkProxy, selector: #selector(DisplayLinkProxy.tick))
        link.preferredFramesPerSecond = 60
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    deinit {
        displayLink?.invalidate()
    }

    // MARK: - Lifecycle

    /// Pause GPU work, NDI sends, and camera capture when the app
    /// backgrounds. iOS will deny camera access in the background anyway,
    /// and continuing to drive the display link wastes battery + leaves
    /// the mic/cam status indicators lit. Reviewers will flag that.
    func pauseForBackground() {
        displayLink?.isPaused = true
        // iOS suspends us shortly after this, which would leave the movie file
        // without its index and unplayable. Close it properly instead.
        recorder.finishForBackground()
        outputRenderer.shutdown()
        // Snapshot user-facing settings so they survive across launches.
        mixerState.savePersistedSettings()
        // Stop camera off the main thread — Apple recommends a session queue
        // and keeping the call on main can produce a 200–500ms hitch.
        CameraHub.shared.pauseSession()
    }

    func resumeForForeground() {
        displayLink?.isPaused = false
        // Re-attach any inputs the non-multi-cam path may have detached, then
        // restart. The hub does this on its own queue.
        CameraHub.shared.reattachAllConsumers()
        // iOS pauses players and can stop the mic while we're away.
        for renderer in channelRenderers {
            (renderer.frameProvider as? MediaPlayerSource)?.resumeIfNeeded()
        }
        audioEngine.recoverIfNeeded()
    }

    // MARK: - Fade to black

    /// Fade every live channel out, remembering the levels RECALL should
    /// bring back.
    func fadeToBlack() {
        // Already fading: what's gone dark so far keeps its earlier snapshot.
        let previous = mixerState.isBlackedOut ? mixerState.preFadeLevels : nil
        mixerState.preFadeLevels = mixerState.channels.enumerated().map { i, ch in
            // Mid-transition the fader is only part-way, so go by where it's
            // heading.
            let level = transitionEngine.activeTransition(for: ch)?.targetLevel ?? ch.faderLevel
            if level <= 0.001, let previous, i < previous.count { return previous[i] }
            return level
        }
        mixerState.isBlackedOut = true
        for ch in mixerState.channels where ch.faderLevel > 0.001 || ch.isTransitioning {
            transitionEngine.triggerTransition(channel: ch, targetLevel: 0)
        }
    }

    /// Bring back the levels captured by `fadeToBlack()`.
    func recallFromBlack() {
        guard let snapshot = mixerState.preFadeLevels else { return }
        for (i, level) in snapshot.enumerated() where i < mixerState.channels.count && level > 0.001 {
            transitionEngine.triggerTransition(channel: mixerState.channels[i], targetLevel: level)
        }
        mixerState.preFadeLevels = nil
        mixerState.isBlackedOut = false
    }

    /// While blacked out, LFOs and audio react leave the faders alone, or they
    /// would undo the fade a frame later. Raising any fader by hand ends it.
    private func updateBlackout() {
        guard mixerState.isBlackedOut else { return }
        if !mixerState.channels.contains(where: { $0.isTransitioning }),
           mixerState.channels.contains(where: { $0.faderLevel > 0.001 }) {
            mixerState.isBlackedOut = false
        }
    }

    func setSource(_ source: FrameProvider?, for channelIndex: Int) {
        NSLog("[RenderEngine] setSource called: channel=%d source=%@", channelIndex, String(describing: source))
        guard channelIndex < channelRenderers.count else {
            NSLog("[RenderEngine] ERROR: channelIndex %d >= count %d", channelIndex, channelRenderers.count)
            return
        }
        channelRenderers[channelIndex].frameProvider?.stop()
        channelRenderers[channelIndex].frameProvider = source
        source?.start()
        NSLog("[RenderEngine] source.start() called")
    }

    // MARK: - Render Tick (driven by CADisplayLink)

    fileprivate func tickRender() {
        let now = CACurrentMediaTime()
        lastTimestamp = now

        guard inflightSemaphore.wait(timeout: .now() + .milliseconds(20)) == .success else { return }

        transitionEngine.update(channels: mixerState.channels, timestamp: now)
        updateBlackout()
        updateLFOs(time: now - timeOrigin)
        updateAudioReactivity()

        guard let commandBuffer = ctx.commandQueue.makeCommandBuffer() else {
            inflightSemaphore.signal()
            return
        }

        commandBuffer.addCompletedHandler { [weak self] _ in
            self?.inflightSemaphore.signal()
        }

        var activeChannels: [ChannelCompositeInfo] = []

        for (i, renderer) in channelRenderers.enumerated() {
            let channel = mixerState.channels[i]

            let texMaybe = renderer.currentTexture(commandBuffer: commandBuffer)
            // Clear the preview slot when the source goes away — otherwise
            // the PVW MTKView keeps presenting the last frame from the
            // previously-attached source after the user hits "Clear Source".
            if texMaybe == nil {
                channelPreviewTextures[i] = nil
            }
            if let tex = texMaybe {
                channelPreviewTextures[i] = tex

                if channel.faderLevel > 0.001 {
                    // Determine wipe state:
                    // the fader position IS the wipe progress — like a T-bar —
                    // whether it is moved by hand or by a running transition.
                    let wipeProgress: Float?
                    let wipeDirection: Int?

                    if let transition = transitionEngine.activeTransition(for: channel),
                       transition.type.isWipe {
                        wipeProgress = channel.faderLevel
                        wipeDirection = transition.type.wipeDirection
                    } else if channel.transitionConfig.type.isWipe {
                        wipeProgress = channel.faderLevel
                        wipeDirection = channel.transitionConfig.type.wipeDirection
                    } else {
                        wipeProgress = nil
                        wipeDirection = nil
                    }

                    activeChannels.append(ChannelCompositeInfo(
                        texture: tex,
                        blendMode: channel.blendMode,
                        opacity: (wipeProgress == nil ? channel.faderLevel : 1.0) * mixerState.masterLevel,
                        wipeProgress: wipeProgress,
                        wipeDirection: wipeDirection
                    ))
                }
            }
        }

        compositorPipeline.composite(
            channels: activeChannels,
            globalColorCorrection: mixerState.globalColorCorrection,
            into: programTexture,
            commandBuffer: commandBuffer
        )

        outputRenderer.render(
            programTexture: programTexture,
            channelTextures: channelPreviewTextures,
            config: outputConfig,
            commandBuffer: commandBuffer
        )

        // Capture this frame for the program recorder if active. Sits AFTER
        // the compositor's writes have been encoded so the captured pixel
        // buffer reflects the same image PVW/PGM/HDMI/NDI just rendered.
        recorder.captureFrame(programTexture, commandBuffer: commandBuffer)

        commandBuffer.commit()

        // Flush texture cache to release stale CVMetalTexture mappings
        ctx.textureConverter.flush()
    }

    // MARK: - LFO

    private func updateLFOs(time: Double) {
        // Master LFO — routed to the master target.
        if mixerState.masterLFO.isActive {
            let v = mixerState.masterLFO.compute(time: time, bpm: mixerState.bpm)
            mixerState.masterLFOCurrent = v
            switch mixerState.masterLFOTarget {
            case .masterLevel:
                mixerState.masterLevel = v
            case .crossfader:
                mixerState.masterLevel = 1.0  // not dimming when sweeping crossfader
                if !mixerState.isBlackedOut {
                    mixerState.crossfaderPos = v
                    mixerState.applyCrossfader()
                }
            }
        } else if mixerState.masterLevel != 1.0 {
            // No master LFO running — clear any residual dim, but only if
            // the value would actually change so we don't invalidate every
            // observer of masterLevel each frame.
            mixerState.masterLevel = 1.0
        }

        for channel in mixerState.channels {
            guard channel.lfo.isActive else { continue }

            let value = channel.lfo.compute(time: time, bpm: mixerState.bpm)
            channel.lfoCurrent = value

            switch channel.lfo.target {
            case .opacity:
                if !channel.isTransitioning && !channel.audioReact.isActive && !mixerState.isBlackedOut {
                    channel.faderLevel = value
                }
            case .fxIntensity:
                channel.effectIntensity = value
            case .fxParam2:
                channel.effectParam2 = value
            case .pipScale:
                channel.pipSettings.scale = 0.1 + value * 4.9 // map 0-1 to 0.1-5.0
            case .pipX:
                channel.pipSettings.offsetX = value * 2.0 - 1.0 // map 0-1 to -1..1
            case .pipY:
                channel.pipSettings.offsetY = value * 2.0 - 1.0
            case .none:
                break
            }
        }
    }

    // MARK: - Audio Reactivity

    private func updateAudioReactivity() {
        for channel in mixerState.channels {
            let react = channel.audioReact
            guard react.isActive else { continue }
            // A preset can switch this on without the panel that normally
            // starts the mic. Only from idle, so a refusal isn't retried.
            if audioEngine.inputState == .idle { audioEngine.start() }

            var rawValue: Float = 0
            var totalWeight: Float = 0
            for band in 0..<min(7, react.bandGains.count) {
                let gain = react.bandGains[band]
                if gain > 0.001 {
                    rawValue += audioEngine.bandLevel(at: band) * gain
                    totalWeight += gain
                }
            }
            if totalWeight > 0 { rawValue /= totalWeight }

            let mapped = react.floor + rawValue * (react.ceiling - react.floor)
            let prev = channel.audioReactCurrent
            let smoothed = prev + (mapped - prev) * (1.0 - react.smoothing)
            // Write only the runtime scalar — the user-config (bandGains,
            // smoothing, floor, ceiling, target, enabled) doesn't change
            // and shouldn't invalidate observers each frame.
            channel.audioReactCurrent = smoothed

            switch react.target {
            case .opacity:
                if !channel.isTransitioning && !mixerState.isBlackedOut { channel.faderLevel = smoothed }
            case .effectIntensity:
                channel.effectIntensity = smoothed
            case .none:
                break
            }
        }
    }
}

// MARK: - Program Recorder

/// Records `RenderEngine.programTexture` to an .mp4 in the Photos library.
/// Encoded via AVAssetWriter; each display tick we blit the live program
/// texture into the writer's pixel buffer pool, then append. GPU work runs
/// async (no `waitUntilCompleted`) so the display link doesn't stall.
@Observable
final class ProgramRecorder {
    private(set) var isRecording = false
    private(set) var elapsedSeconds: Double = 0
    private(set) var lastSavedURL: URL?
    private(set) var lastError: String?

    /// Set when a recording is lost or cut short, for the UI to show.
    /// Separate from `lastError`, which also covers the harmless case of the
    /// clip being kept in the Media Center but not copied to Photos.
    var failureMessage: String?

    /// Everything belonging to one recording. Kept together so finishing one
    /// file can never touch the state of the next.
    private final class Session {
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        let url: URL
        let startedAt: CFTimeInterval
        var hasFrames = false

        init(writer: AVAssetWriter, input: AVAssetWriterInput,
             adaptor: AVAssetWriterInputPixelBufferAdaptor, url: URL, startedAt: CFTimeInterval) {
            self.writer = writer
            self.input = input
            self.adaptor = adaptor
            self.url = url
            self.startedAt = startedAt
        }
    }
    private var session: Session?
    private var textureCache: CVMetalTextureCache?
    /// Frame pacing: cap at 60 fps. The threshold sits well under 1/60 so
    /// ordinary display-link jitter doesn't drop every other frame.
    private var lastFrameTime: CFTimeInterval = 0
    private let minFrameInterval: CFTimeInterval = 1.0 / 90.0

    /// Library that owns the on-disk clip collection. The recorder
    /// writes directly into its directory and registers each finished
    /// clip so it auto-populates the Media Center.
    private weak var clipLibrary: ClipLibrary?

    init(clipLibrary: ClipLibrary? = nil) {
        self.clipLibrary = clipLibrary
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil,
                                  MetalContext.shared.device, nil, &cache)
        self.textureCache = cache
    }

    // MARK: Public

    func toggle() {
        if isRecording { stop() } else { start() }
    }

    func captureFrame(_ texture: MTLTexture, commandBuffer: MTLCommandBuffer) {
        guard isRecording, let session = session else { return }
        if session.writer.status == .failed {
            // Disk full, encoder lost, etc. Say so now rather than letting
            // the REC timer keep counting over a dead file.
            stop()
            return
        }
        guard let pool = session.adaptor.pixelBufferPool,
              session.input.isReadyForMoreMediaData,
              let textureCache = textureCache else { return }

        let now = CACurrentMediaTime()
        if now - lastFrameTime < minFrameInterval { return }
        lastFrameTime = now

        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess,
              let pixelBuffer = pb else { return }

        var cvTex: CVMetalTexture?
        let r = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .bgra8Unorm,
            CVPixelBufferGetWidth(pixelBuffer),
            CVPixelBufferGetHeight(pixelBuffer),
            0, &cvTex
        )
        guard r == kCVReturnSuccess, let cv = cvTex,
              let dst = CVMetalTextureGetTexture(cv),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return }

        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: dst, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin())
        blit.endEncoding()

        let pts = CMTime(seconds: now - session.startedAt, preferredTimescale: 600)
        // Capture pixelBuffer + cvTex via the command buffer's completion so
        // the GPU has finished writing before the encoder reads it. Holding
        // `cv` keeps the CVMetalTexture alive until the GPU is done.
        let snapshot = (pixelBuffer, cv)
        commandBuffer.addCompletedHandler { [weak self] _ in
            _ = snapshot.1   // keep alive until GPU completes
            DispatchQueue.main.async {
                // A frame from an earlier recording must not land in this one.
                guard let self = self, self.isRecording, self.session === session else { return }
                if session.input.isReadyForMoreMediaData,
                   session.adaptor.append(snapshot.0, withPresentationTime: pts) {
                    session.hasFrames = true
                }
                self.elapsedSeconds = CACurrentMediaTime() - session.startedAt
            }
        }
    }

    // MARK: Private

    private func start() {
        // Write straight into the ClipLibrary directory so finished
        // recordings auto-populate the Media Center. Fall back to the
        // temp directory if no library is wired up (shouldn't happen
        // in normal use, but keeps the recorder standalone-testable).
        let url: URL
        if let lib = clipLibrary {
            url = lib.newRecordingURL()
        } else {
            let fileName = "WasteMix_\(Int(Date().timeIntervalSince1970)).mp4"
            url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        }
        try? FileManager.default.removeItem(at: url)

        let w = Constants.defaultWidth
        let h = Constants.defaultHeight

        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: w,
                AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 12_000_000,
                    AVVideoExpectedSourceFrameRateKey: 60,
                    AVVideoMaxKeyFrameIntervalKey: 60
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: w,
                    kCVPixelBufferHeightKey as String: h,
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ]
            )
            guard writer.canAdd(input) else {
                fail("The video encoder isn't available.")
                return
            }
            writer.add(input)
            guard writer.startWriting() else {
                fail(writer.error?.localizedDescription ?? "The file couldn't be opened.")
                return
            }
            writer.startSession(atSourceTime: .zero)

            self.session = Session(writer: writer, input: input, adaptor: adaptor,
                                   url: url, startedAt: CACurrentMediaTime())
            self.lastFrameTime = 0
            self.elapsedSeconds = 0
            self.lastError = nil
            self.isRecording = true
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func fail(_ reason: String) {
        lastError = reason
        failureMessage = reason
    }

    /// Close the current file before iOS suspends the app.
    func finishForBackground() {
        guard isRecording else { return }
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "Finish recording", expirationHandler: end)
        stop(completion: end)
    }

    private func stop(completion: (() -> Void)? = nil) {
        isRecording = false
        guard let finished = session else { completion?(); return }
        session = nil

        guard finished.writer.status == .writing else {
            fail(finished.writer.error?.localizedDescription ?? "The recording stopped unexpectedly.")
            completion?()
            return
        }
        guard finished.hasFrames else {
            // Stopped before a single frame arrived: nothing to keep.
            finished.writer.cancelWriting()
            try? FileManager.default.removeItem(at: finished.url)
            completion?()
            return
        }

        finished.input.markAsFinished()
        finished.writer.finishWriting { [weak self] in
            DispatchQueue.main.async {
                defer { completion?() }
                guard let self = self else { return }
                guard finished.writer.status == .completed else {
                    self.fail(finished.writer.error?.localizedDescription ?? "The file couldn't be finished.")
                    return
                }
                self.lastSavedURL = finished.url
                self.clipLibrary?.registerRecording(at: finished.url)
                self.saveToPhotos(url: finished.url)
            }
        }
    }

    private func saveToPhotos(url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.lastError = "Photos permission denied — file saved to \(url.path)"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, err in
                DispatchQueue.main.async {
                    if !ok {
                        self.lastError = err?.localizedDescription ?? "save failed"
                    } else {
                        self.lastError = nil
                    }
                    // Don't delete — the file is the canonical clip in
                    // the Media Center library now. Photos has its own copy.
                }
            }
        }
    }
}
