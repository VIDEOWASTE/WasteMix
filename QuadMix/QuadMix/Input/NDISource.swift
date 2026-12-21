import CoreVideo
import Foundation

struct NDIDiscoveredSource: Equatable {
    let name: String
    let address: String
}

/// NDI receiver using the NDI SDK via the C wrapper.
final class NDISource: FrameProvider {
    private var _latestPixelBuffer: CVPixelBuffer?
    private let lock = NSLock()
    private(set) var isActive = false

    let sourceName: String
    let ipAddress: String

    /// One connection. The receive loop is the only thing that touches the
    /// receiver and it frees everything when it exits, so `stop()` just raises
    /// a flag instead of making the UI wait up to 200 ms for the network.
    private final class Connection {
        let receiver: NDIReceiverRef
        private let name: UnsafeMutablePointer<CChar>
        private let address: UnsafeMutablePointer<CChar>?
        private let lock = NSLock()
        private var cancelled = false

        init?(sourceName: String, ipAddress: String) {
            // NDI keeps pointers to these strings for the whole connection.
            guard let name = strdup(sourceName) else { return nil }
            let address = ipAddress.isEmpty ? nil : strdup(ipAddress)
            guard let receiver = NDIWrapper_CreateReceiver(name, address) else {
                free(name)
                free(address)
                return nil
            }
            self.name = name
            self.address = address
            self.receiver = receiver
        }

        deinit {
            NDIWrapper_DestroyReceiver(receiver)
            free(name)
            free(address)
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
        }
    }
    private var connection: Connection?

    // Pixel buffer pool for zero-alloc frame receive
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0

    init(sourceName: String, ipAddress: String) {
        self.sourceName = sourceName
        self.ipAddress = ipAddress
    }

    var latestPixelBuffer: CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return _latestPixelBuffer
    }

    func start() {
        guard !sourceName.isEmpty else { return }
        guard !isActive else { return }
        guard let connection = Connection(sourceName: sourceName, ipAddress: ipAddress) else { return }
        self.connection = connection
        isActive = true
        DispatchQueue(label: "com.wastemix.ndi.receive").async { [weak self] in
            while !connection.isCancelled {
                var frame = NDIVideoFrame()
                guard NDIWrapper_CaptureVideo(connection.receiver, &frame, 100) else {
                    if self == nil { return }
                    continue
                }
                defer { NDIWrapper_FreeVideoFrame(connection.receiver, &frame) }
                guard let self else { return }
                if let pb = self.createPixelBuffer(from: frame) {
                    self.lock.lock()
                    self._latestPixelBuffer = pb
                    self.lock.unlock()
                }
            }
        }
    }

    func stop() {
        connection?.cancel()
        connection = nil
        isActive = false
    }

    private func ensurePool(width: Int, height: Int) {
        if pixelBufferPool != nil && poolWidth == width && poolHeight == height { return }

        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 3
        ]
        let pixelAttrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &pool)
        pixelBufferPool = pool
        poolWidth = width
        poolHeight = height
    }

    private func createPixelBuffer(from frame: NDIVideoFrame) -> CVPixelBuffer? {
        guard let data = frame.data else { return nil }
        let width = Int(frame.width)
        let height = Int(frame.height)
        let stride = Int(frame.stride)
        guard width > 0, height > 0, stride > 0 else { return nil }

        // Use pooled buffer (avoids malloc/free per frame)
        ensurePool(width: width, height: height)

        var pb: CVPixelBuffer?
        if let pool = pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        }
        if pb == nil {
            // Fallback if pool fails
            let attrs: [String: Any] = [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        }

        guard let pixelBuffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let destBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let destStride = CVPixelBufferGetBytesPerRow(pixelBuffer)

        // Fast copy — if strides match, single memcpy; otherwise row-by-row
        let copyLen = min(stride, destStride)
        if stride == destStride {
            memcpy(destBase, data, height * stride)
        } else {
            for y in 0..<height {
                memcpy(destBase.advanced(by: y * destStride), data.advanced(by: y * stride), copyLen)
            }
        }

        return pixelBuffer
    }
}

/// NDI Discovery via Apple's native Bonjour (`NetServiceBrowser`) instead
/// of NDI's built-in mDNS implementation. Why: NDI Advanced 6's built-in
/// discovery silently fails on Macs with many network interfaces (utun,
/// awdl, anpi, bridge, etc.) — the discovery thread either binds to a
/// wrong interface or never opens its UDP socket at all, and finders
/// return zero sources forever. `dns-sd -B _ndi._tcp` from the command
/// line finds the same sources on the same Mac instantly, so going
/// through `mDNSResponder` (what `dns-sd` uses) is reliable. Same code
/// path works on iOS / iPadOS / Catalyst because Bonjour is uniform
/// across Apple platforms.
///
/// We still call `NDIWrapper_Initialize()` at startup so the rest of the
/// NDI lib (send + receive) is ready to go — only the discovery side is
/// replaced.
@Observable
final class NDIDiscovery: NSObject {
    private(set) var sources: [NDIDiscoveredSource] = []
    private var initialized = false

    private var browser = NetServiceBrowser()
    /// Every service currently on the network. Held so a failed lookup can be
    /// retried for as long as the service is still announced.
    private var services: Set<NetService> = []
    /// Resolved sources keyed by service name, so additions/removals
    /// don't produce duplicates if the same service shows up on multiple
    /// interfaces.
    private var byName: [String: NDIDiscoveredSource] = [:]

    override init() {
        super.init()
        initialized = NDIWrapper_Initialize()
    }

    deinit {
        stopDiscovery()
        if initialized { NDIWrapper_Destroy() }
    }

    func startDiscovery() {
        browser = NetServiceBrowser()
        browser.delegate = self
        browser.searchForServices(ofType: "_ndi._tcp", inDomain: "local.")
    }

    func stopDiscovery() {
        browser.stop()
        browser.delegate = nil
        for s in services { s.delegate = nil; s.stop() }
        services.removeAll()
        byName.removeAll()
        sources = []
    }

    /// iOS drops Bonjour browsing while the app is suspended.
    func restartDiscovery() {
        stopDiscovery()
        startDiscovery()
    }

    fileprivate func publish() {
        sources = byName.values.sorted { $0.name < $1.name }
    }
}

extension NDIDiscovery: NetServiceBrowserDelegate {
    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didFind service: NetService,
                           moreComing: Bool) {
        service.delegate = self
        services.insert(service)
        service.resolve(withTimeout: 5.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didRemove service: NetService,
                           moreComing: Bool) {
        byName.removeValue(forKey: service.name)
        services.remove(service)
        if !moreComing { publish() }
    }
}

extension NDIDiscovery: NetServiceDelegate {
    func netServiceDidResolveAddress(_ sender: NetService) {
        // NDI URL format is "host:port" — NDI's recv API accepts either
        // hostnames or IPs. Hostname is more robust if the device's IP
        // changes mid-session.
        guard let host = sender.hostName else { return }
        let url = "\(host):\(sender.port)"
        byName[sender.name] = NDIDiscoveredSource(name: sender.name, address: url)
        publish()
    }

    func netService(_ sender: NetService,
                    didNotResolve errorDict: [String: NSNumber]) {
        // Usually a slow or busy network. Without a retry the source never
        // appeared until it was restarted or the app relaunched.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.services.contains(sender) else { return }
            sender.resolve(withTimeout: 5.0)
        }
    }
}
