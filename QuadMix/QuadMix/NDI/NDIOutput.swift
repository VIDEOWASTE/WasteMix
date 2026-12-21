import Metal

/// Sends video frames as an NDI source on the network.
/// Uses shared-memory textures for zero-copy GPU→CPU readback.
final class NDIOutput {
    private var sender: NDISenderRef?
    /// Guards `sender` and `isActive` against the
    /// Metal-completion-thread → sendQueue → stop()-thread race. Also held
    /// across NDI calls so a stop() can't free the sender mid-send.
    private let senderLock = NSLock()
    private(set) var isActive = false
    let name: String

    /// One frame's bytes. Reference counted, so memory still being filled on
    /// a Metal thread or read by the NDI library can't be freed under them.
    private final class FrameBuffer {
        let bytes: UnsafeMutableRawPointer
        let count: Int
        init(count: Int) {
            self.count = count
            bytes = .allocate(byteCount: count, alignment: 16)
        }
        deinit { bytes.deallocate() }
    }

    /// Buffers ready for reuse, guarded by `senderLock` like the two below.
    private var idleBuffers: [FrameBuffer] = []
    /// NDI reads the last submitted buffer until the next send (or destroy).
    private var bufferInUseByNDI: FrameBuffer?
    /// Frames copied but not sent yet. When the network can't keep up, new
    /// frames are dropped instead of overwriting ones that are still waiting.
    private var pendingFrames = 0
    private static let maxPendingFrames = 2

    /// Dedicated serial queue for NDI sends — keeps the Metal completion
    /// thread from blocking on network/encode work, which was a major source
    /// of the laggy NDI broadcast.
    private let sendQueue = DispatchQueue(label: "com.wastemix.ndi.\(UUID().uuidString)", qos: .userInitiated)

    init(name: String) {
        self.name = name
    }

    func start() {
        senderLock.lock(); defer { senderLock.unlock() }
        guard !isActive else { return }
        sender = NDIWrapper_CreateSender(name)
        isActive = sender != nil
    }

    func stop() {
        // Order matters: flip isActive first so any in-flight Metal-completion
        // calls early-out instead of dispatching new sends. Then drain the
        // sendQueue so any already-dispatched block finishes (under the
        // sender lock, so it sees a still-valid sender). Only then destroy
        // the sender and free the buffer ring.
        senderLock.lock()
        isActive = false
        senderLock.unlock()

        // Drain the queue — any in-flight block runs to completion.
        sendQueue.sync { }

        senderLock.lock()
        if let s = sender { NDIWrapper_DestroySender(s) }
        sender = nil
        // Safe to let go only now that the sender is destroyed.
        bufferInUseByNDI = nil
        idleBuffers.removeAll()
        senderLock.unlock()
    }

    /// Send a shared-memory Metal texture as an NDI BGRA frame.
    /// The texture MUST have storageMode = .shared for this to work without stalls.
    /// Caller is on a Metal completion thread; we do the GPU→CPU read here so
    /// the readback texture is free for the next frame's blit, then dispatch
    /// the actual NDI send onto our private serial queue.
    func sendTexture(_ texture: MTLTexture) {
        // Snapshot active state — cheap fast-path check before locking.
        guard isActive else { return }

        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        let totalBytes = height * bytesPerRow

        senderLock.lock()
        // Re-check under the lock; stop() may have flipped this between
        // the fast-path read and now.
        guard isActive, sender != nil else {
            senderLock.unlock()
            return
        }
        guard pendingFrames < Self.maxPendingFrames else {
            senderLock.unlock()
            return
        }
        idleBuffers.removeAll { $0.count != totalBytes }
        let buffer = idleBuffers.popLast() ?? FrameBuffer(count: totalBytes)
        pendingFrames += 1
        senderLock.unlock()

        // Synchronous CPU read while we still hold the readback texture
        // (called from Metal completion handler so the blit is done).
        texture.getBytes(buffer.bytes, bytesPerRow: bytesPerRow,
                         from: MTLRegion(origin: MTLOrigin(), size: MTLSize(width: width, height: height, depth: 1)),
                         mipmapLevel: 0)

        sendQueue.async { [weak self] in
            guard let self = self else { return }
            // Re-check under the sender lock so stop() (which acquires the
            // same lock) can't race us into a destroyed sender.
            self.senderLock.lock()
            defer { self.senderLock.unlock() }
            self.pendingFrames -= 1
            guard self.isActive, let s = self.sender else { return }
            NDIWrapper_SendVideoAsync(s, buffer.bytes.assumingMemoryBound(to: UInt8.self),
                                      Int32(width), Int32(height), Int32(bytesPerRow))
            // That call released the previous buffer and now holds this one.
            if let released = self.bufferInUseByNDI { self.idleBuffers.append(released) }
            self.bufferInUseByNDI = buffer
        }
    }
}
