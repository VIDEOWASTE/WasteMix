import Foundation
import CoreGraphics

struct NormalizedPoint: Codable, Equatable {
    var x: Float
    var y: Float

    static let topLeft = NormalizedPoint(x: 0, y: 0)
    static let topRight = NormalizedPoint(x: 1, y: 0)
    static let bottomLeft = NormalizedPoint(x: 0, y: 1)
    static let bottomRight = NormalizedPoint(x: 1, y: 1)
}

/// Output destination type
enum OutputDestination: String, CaseIterable, Codable, Identifiable {
    case none
    case display
    case ndi
    case syphon
    case fullscreen

    var id: String { rawValue }

    /// Destinations offered in the Advanced Output picker. `.syphon` stays in
    /// the enum so saved configs still decode, but it has no implementation
    /// and Syphon doesn't exist on iPad, so it isn't shown.
    static var selectable: [OutputDestination] { allCases.filter { $0 != .syphon } }

    var displayName: String {
        switch self {
        case .none: return "None"
        case .display: return "Display"
        case .ndi: return "NDI"
        case .syphon: return "Syphon"
        case .fullscreen: return "Fullscreen"
        }
    }
    var icon: String {
        switch self {
        case .none: return "xmark.circle"
        case .display: return "display"
        case .ndi: return "network"
        case .syphon: return "arrow.triangle.branch"
        case .fullscreen: return "arrow.up.left.and.arrow.down.right"
        }
    }
}

/// A mesh warp node — part of a grid of draggable control points
struct WarpNode: Identifiable, Codable {
    var id = UUID()
    var x: Float  // 0-1 position on the output
    var y: Float
}

/// Mesh warp grid for a slice — NxM grid of draggable nodes
struct MeshWarp: Codable {
    var cols: Int = 1
    var rows: Int = 1
    var nodes: [WarpNode] = []

    var isDefault: Bool { nodes.isEmpty }

    /// Generate default grid — starts as 1x1 (4 corner nodes)
    mutating func generateGrid() {
        nodes.removeAll()
        for r in 0...rows {
            for c in 0...cols {
                nodes.append(WarpNode(
                    x: Float(c) / Float(cols),
                    y: Float(r) / Float(rows)
                ))
            }
        }
    }

    /// Add one subdivision level (adds one row + one col each time)
    mutating func subdivide() {
        resample(cols: min(cols + 1, 16), rows: min(rows + 1, 16))
    }

    /// Change the grid size while keeping the current warp. New nodes land on
    /// the existing surface (bilinear between the four surrounding old nodes)
    /// instead of snapping back to the unwarped position.
    private mutating func resample(cols newCols: Int, rows newRows: Int) {
        let old = self
        cols = newCols
        rows = newRows
        guard old.nodes.count == (old.cols + 1) * (old.rows + 1) else {
            generateGrid()
            return
        }
        nodes = (0...newRows).flatMap { r in
            (0...newCols).map { c in
                let u = Float(c * old.cols) / Float(newCols)
                let v = Float(r * old.rows) / Float(newRows)
                let c0 = min(Int(u), old.cols - 1), r0 = min(Int(v), old.rows - 1)
                let fu = u - Float(c0), fv = v - Float(r0)
                func mix(_ key: KeyPath<WarpNode, Float>) -> Float {
                    func at(_ col: Int, _ row: Int) -> Float { old.nodes[old.nodeIndex(col: col, row: row)][keyPath: key] }
                    let top = at(c0, r0) * (1 - fu) + at(c0 + 1, r0) * fu
                    let bottom = at(c0, r0 + 1) * (1 - fu) + at(c0 + 1, r0 + 1) * fu
                    return top * (1 - fv) + bottom * fv
                }
                return WarpNode(x: mix(\.x), y: mix(\.y))
            }
        }
    }

    /// Get node index at grid position
    func nodeIndex(col: Int, row: Int) -> Int {
        return row * (cols + 1) + col
    }

    /// Reset to 1x1 grid (4 corner nodes at default positions)
    mutating func reset() {
        cols = 1
        rows = 1
        generateGrid()
    }

    /// Inverse of subdivide — drops one row and one col.
    mutating func unsubdivide() {
        guard cols > 1 || rows > 1 else { return }
        resample(cols: max(1, cols - 1), rows: max(1, rows - 1))
    }
}

struct MaskRect: Identifiable, Codable {
    var id = UUID()
    var x: Float = 0.25; var y: Float = 0.25
    var w: Float = 0.5; var h: Float = 0.5
}

/// Where a slice pulls its pixels from. Lets you put one slice on the program
/// mix, another on a single camera channel, etc. — Resolume-ish per-slice
/// routing without (yet) decoupling slice destinations.
enum SliceSource: String, CaseIterable, Codable, Identifiable {
    case program
    case channel0
    case channel1
    case channel2
    case channel3

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .program: return "Program"
        case .channel0: return "CH 1"
        case .channel1: return "CH 2"
        case .channel2: return "CH 3"
        case .channel3: return "CH 4"
        }
    }
    var channelIndex: Int? {
        switch self {
        case .program: return nil
        case .channel0: return 0
        case .channel1: return 1
        case .channel2: return 2
        case .channel3: return 3
        }
    }
}

struct OutputSlice: Identifiable, Codable {
    var id = UUID()
    var name: String = "Slice"
    var enabled: Bool = true

    /// Per-slice input source. Defaults to the full mix; can be set to any
    /// channel for a multi-source canvas layout.
    var sourceType: SliceSource = .program

    /// When true, dragging the bottom-right corner in transform mode keeps
    /// the current width/height ratio so the slice scales uniformly.
    /// Defaults to true — uniform scaling is the safer default for VJ work.
    var lockAspectRatio: Bool = true

    // Source region (0-1 in program)
    var sourceX: Float = 0; var sourceY: Float = 0
    var sourceW: Float = 1; var sourceH: Float = 1

    // Transform (0-1 normalized to screen)
    var outputX: Float = 0; var outputY: Float = 0
    var outputW: Float = 1; var outputH: Float = 1
    var rotation: Float = 0  // degrees

    // Corner pin warp
    var warpTL: NormalizedPoint = .topLeft
    var warpTR: NormalizedPoint = .topRight
    var warpBL: NormalizedPoint = .bottomLeft
    var warpBR: NormalizedPoint = .bottomRight

    var isWarped: Bool {
        warpTL != .topLeft || warpTR != .topRight || warpBL != .bottomLeft || warpBR != .bottomRight
    }

    // Mesh warp
    var meshWarpEnabled: Bool = false
    var meshWarp = MeshWarp()

    // Edge blending
    var blendLeft: Float = 0; var blendRight: Float = 0
    var blendTop: Float = 0; var blendBottom: Float = 0
    var blendGamma: Float = 2.2

    var hasBlending: Bool {
        blendLeft > 0 || blendRight > 0 || blendTop > 0 || blendBottom > 0
    }

    var brightness: Float = 0; var contrast: Float = 1
    var masks: [MaskRect] = []

    mutating func resetWarp() {
        warpTL = .topLeft; warpTR = .topRight; warpBL = .bottomLeft; warpBR = .bottomRight
        meshWarp = MeshWarp()
    }

    mutating func resetBlend() {
        blendLeft = 0; blendRight = 0; blendTop = 0; blendBottom = 0
    }

    mutating func initMeshWarp() {
        if meshWarp.nodes.isEmpty { meshWarp.generateGrid() }
    }
}

struct OutputScreen: Identifiable, Codable {
    var id = UUID()
    var name: String = "Output 1"
    var enabled: Bool = true

    // Destination
    var destination: OutputDestination = .display
    var displayID: UInt32? = nil
    var width: Int = 1920; var height: Int = 1080

    // Slices
    var slices: [OutputSlice] = [OutputSlice()]

    // NDI
    var ndiOutputEnabled: Bool = false
    var ndiOutputName: String = "WasteMix Output"

    // Test pattern
    var showTestPattern: Bool = false
    var testPatternType: TestPatternType = .grid
}

enum TestPatternType: String, CaseIterable, Codable, Identifiable {
    case grid; case colorBars; case white; case crosshatch; case gradient
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .grid: return "Grid"; case .colorBars: return "Color Bars"
        case .white: return "White"; case .crosshatch: return "Crosshatch"; case .gradient: return "Gradient"
        }
    }
}

enum CanvasEditMode: String, CaseIterable {
    case transform
    case mesh
}

@Observable
final class OutputConfig {
    var screens: [OutputScreen] = [OutputScreen()]
    var globalNDIOutput: Bool = true
    var globalNDIName: String = "WasteMix Program"
    var isAdvancedOutputOpen: Bool = false
    var selectedScreenIndex: Int = 0
    /// Which screen the live output window shows. Set when it's opened, so
    /// selecting another screen to edit doesn't switch what the audience sees.
    var liveOutputScreenIndex: Int = 0
    var selectedSliceIndex: Int = 0
    var selectedNodeIndex: Int? = nil
    var showMeshWarp: Bool = false
    var canvasEditMode: CanvasEditMode = .transform
    /// "Magnet" — when true, slice drag/resize edges latch to the output box
    /// (canvas) edges within a small threshold so slices snap flush to 0/1 in
    /// normalized canvas space.
    var snapToCanvas: Bool = false

    func addScreen() {
        screens.append(OutputScreen(name: "Output \(screens.count + 1)"))
    }

    func addSlice(to screenIndex: Int) {
        guard screenIndex < screens.count else { return }
        var slice = OutputSlice()
        let n = screens[screenIndex].slices.count
        slice.name = "Slice \(n + 1)"
        // Cascade new slices to a half-size box offset from the previous one
        // so overlapping defaults don't make every slice indistinguishable
        // and the newest doesn't always cover the others.
        let offset = Float(n % 6) * 0.06
        slice.outputX = 0.1 + offset
        slice.outputY = 0.1 + offset
        // Default to source-aspect (square in normalized coords for a 16:9 screen)
        // so a freshly added slice doesn't stretch the source content.
        let scr = screens[screenIndex]
        let srcA: Float = 1920.0 / 1080.0
        let scrA: Float = Float(scr.width) / Float(max(1, scr.height))
        slice.outputW = 0.5
        slice.outputH = max(0.05, 0.5 / (srcA / scrA))
        screens[screenIndex].slices.append(slice)
    }

    func removeSlice(screenIndex: Int, sliceIndex: Int) {
        guard screenIndex < screens.count,
              sliceIndex < screens[screenIndex].slices.count,
              screens[screenIndex].slices.count > 1 else { return }
        screens[screenIndex].slices.remove(at: sliceIndex)
        // Clamp selected slice index to valid range
        if selectedSliceIndex >= screens[screenIndex].slices.count {
            selectedSliceIndex = max(0, screens[screenIndex].slices.count - 1)
        }
    }
}
