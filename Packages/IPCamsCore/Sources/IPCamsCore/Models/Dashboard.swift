import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Symmetric and asymmetric multi-camera live view grid layouts (up to 25 cells).
public enum GridLayout: String, Codable, Sendable, CaseIterable, Hashable {
    // Symmetric layouts
    case single
    case twoVertical
    case twoHorizontal
    case three
    case grid2x2
    case grid2x3
    case grid3x2
    case grid3x3
    case grid2x4
    case grid2x5
    case grid3x4
    case grid3x5
    case grid3x6
    case grid4x4
    case grid5x5

    // Asymmetric layouts (primary hero panes + smaller surrounding tiles)
    case oneBigFourSmall
    case oneBigFiveSmall
    case oneBigTwelveSmall
    case twoBigEightSmall
    case threeBigFourSmall

    /// Total number of camera cells in this layout.
    public var cellCount: Int {
        switch self {
        case .single: return 1
        case .twoVertical, .twoHorizontal: return 2
        case .three: return 3
        case .grid2x2: return 4
        case .grid2x3, .grid3x2: return 6
        case .grid3x3: return 9
        case .grid2x4: return 8
        case .grid2x5: return 10
        case .grid3x4: return 12
        case .grid3x5: return 15
        case .grid3x6: return 18
        case .grid4x4: return 16
        case .grid5x5: return 25
        case .oneBigFourSmall: return 5
        case .oneBigFiveSmall: return 6
        case .oneBigTwelveSmall: return 13
        case .twoBigEightSmall: return 10
        case .threeBigFourSmall: return 7
        }
    }

    /// Logical row count of the underlying grid.
    public var rows: Int {
        switch self {
        case .single: return 1
        case .twoVertical: return 2
        case .twoHorizontal: return 1
        case .three: return 2
        case .grid2x2: return 2
        case .grid2x3: return 2
        case .grid3x2: return 3
        case .grid3x3: return 3
        case .grid2x4: return 2
        case .grid2x5: return 2
        case .grid3x4: return 3
        case .grid3x5: return 3
        case .grid3x6: return 3
        case .grid4x4: return 4
        case .grid5x5: return 5
        case .oneBigFourSmall: return 2
        case .oneBigFiveSmall: return 3
        case .oneBigTwelveSmall: return 4
        case .twoBigEightSmall: return 4
        case .threeBigFourSmall: return 4
        }
    }

    /// Logical column count of the underlying grid.
    public var columns: Int {
        switch self {
        case .single: return 1
        case .twoVertical: return 1
        case .twoHorizontal: return 2
        case .three: return 2
        case .grid2x2: return 2
        case .grid2x3: return 3
        case .grid3x2: return 2
        case .grid3x3: return 3
        case .grid2x4: return 4
        case .grid2x5: return 5
        case .grid3x4: return 4
        case .grid3x5: return 5
        case .grid3x6: return 6
        case .grid4x4: return 4
        case .grid5x5: return 5
        case .oneBigFourSmall: return 4
        case .oneBigFiveSmall: return 3
        case .oneBigTwelveSmall: return 4
        case .twoBigEightSmall: return 4
        case .threeBigFourSmall: return 4
        }
    }

    /// Whether the layout mixes different cell sizes.
    public var isAsymmetric: Bool {
        switch self {
        case .three,
             .oneBigFourSmall,
             .oneBigFiveSmall,
             .oneBigTwelveSmall,
             .twoBigEightSmall,
             .threeBigFourSmall:
            return true
        default:
            return false
        }
    }

    /// Unit-normalized `(0...1)` cell rectangles ordered from top-left to bottom-right.
    public var normalizedCellRects: [NormalizedRect] {
        switch self {
        case .three:
            return [
                NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 0.5),
                NormalizedRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5),
                NormalizedRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
            ]

        case .oneBigFourSmall:
            // 4x2 logical grid: 2x2 big cell on the left + 4 1x1 small cells on the right.
            return [
                gridCell(col: 0, row: 0, colSpan: 2, rowSpan: 2, cols: 4, rows: 2),
                gridCell(col: 2, row: 0, colSpan: 1, rowSpan: 1, cols: 4, rows: 2),
                gridCell(col: 3, row: 0, colSpan: 1, rowSpan: 1, cols: 4, rows: 2),
                gridCell(col: 2, row: 1, colSpan: 1, rowSpan: 1, cols: 4, rows: 2),
                gridCell(col: 3, row: 1, colSpan: 1, rowSpan: 1, cols: 4, rows: 2)
            ]

        case .oneBigFiveSmall:
            // 3x3 logical grid: 2x2 big cell top-left + 5 1x1 small cells along right & bottom.
            return [
                gridCell(col: 0, row: 0, colSpan: 2, rowSpan: 2, cols: 3, rows: 3),
                gridCell(col: 2, row: 0, colSpan: 1, rowSpan: 1, cols: 3, rows: 3),
                gridCell(col: 2, row: 1, colSpan: 1, rowSpan: 1, cols: 3, rows: 3),
                gridCell(col: 0, row: 2, colSpan: 1, rowSpan: 1, cols: 3, rows: 3),
                gridCell(col: 1, row: 2, colSpan: 1, rowSpan: 1, cols: 3, rows: 3),
                gridCell(col: 2, row: 2, colSpan: 1, rowSpan: 1, cols: 3, rows: 3)
            ]

        case .oneBigTwelveSmall:
            // 4x4 logical grid: 2x2 big cell top-left + 12 1x1 small cells.
            var rects: [NormalizedRect] = [
                gridCell(col: 0, row: 0, colSpan: 2, rowSpan: 2, cols: 4, rows: 4)
            ]
            for row in 0..<4 {
                for col in 0..<4 {
                    if row < 2 && col < 2 { continue }
                    rects.append(gridCell(col: col, row: row, colSpan: 1, rowSpan: 1, cols: 4, rows: 4))
                }
            }
            return rects

        case .twoBigEightSmall:
            // 4x4 logical grid: two 2x2 big cells on top + 8 1x1 small cells below.
            var rects: [NormalizedRect] = [
                gridCell(col: 0, row: 0, colSpan: 2, rowSpan: 2, cols: 4, rows: 4),
                gridCell(col: 2, row: 0, colSpan: 2, rowSpan: 2, cols: 4, rows: 4)
            ]
            for row in 2..<4 {
                for col in 0..<4 {
                    rects.append(gridCell(col: col, row: row, colSpan: 1, rowSpan: 1, cols: 4, rows: 4))
                }
            }
            return rects

        case .threeBigFourSmall:
            // 4x4 logical grid: three 2x2 big cells + 4 1x1 small cells in bottom-right 2x2 quadrant.
            return [
                gridCell(col: 0, row: 0, colSpan: 2, rowSpan: 2, cols: 4, rows: 4),
                gridCell(col: 2, row: 0, colSpan: 2, rowSpan: 2, cols: 4, rows: 4),
                gridCell(col: 0, row: 2, colSpan: 2, rowSpan: 2, cols: 4, rows: 4),
                gridCell(col: 2, row: 2, colSpan: 1, rowSpan: 1, cols: 4, rows: 4),
                gridCell(col: 3, row: 2, colSpan: 1, rowSpan: 1, cols: 4, rows: 4),
                gridCell(col: 2, row: 3, colSpan: 1, rowSpan: 1, cols: 4, rows: 4),
                gridCell(col: 3, row: 3, colSpan: 1, rowSpan: 1, cols: 4, rows: 4)
            ]

        default:
            var rects: [NormalizedRect] = []
            rects.reserveCapacity(rows * columns)
            for row in 0..<rows {
                for col in 0..<columns {
                    rects.append(gridCell(col: col, row: row, colSpan: 1, rowSpan: 1, cols: columns, rows: rows))
                }
            }
            return rects
        }
    }

    /// Unit-normalized `(0...1)` cell rectangles ordered from top-left to bottom-right.
    /// When `isPortrait` is `true`, wide or side-by-side layouts transpose/reflow for vertical screens.
    public func normalizedCellRects(isPortrait: Bool) -> [NormalizedRect] {
        guard isPortrait else { return normalizedCellRects }

        switch self {
        case .twoHorizontal, .grid2x3, .grid2x4, .grid2x5, .grid3x4, .grid3x5, .grid3x6:
            let portraitCols = rows
            let portraitRows = columns
            var rects: [NormalizedRect] = []
            rects.reserveCapacity(portraitCols * portraitRows)
            for row in 0..<portraitRows {
                for col in 0..<portraitCols {
                    rects.append(
                        gridCell(col: col, row: row, colSpan: 1, rowSpan: 1, cols: portraitCols, rows: portraitRows)
                    )
                }
            }
            return rects

        case .oneBigFourSmall:
            return [
                NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 0.5),
                NormalizedRect(x: 0.0, y: 0.5, width: 0.5, height: 0.25),
                NormalizedRect(x: 0.5, y: 0.5, width: 0.5, height: 0.25),
                NormalizedRect(x: 0.0, y: 0.75, width: 0.5, height: 0.25),
                NormalizedRect(x: 0.5, y: 0.75, width: 0.5, height: 0.25)
            ]

        case .oneBigFiveSmall:
            var rects: [NormalizedRect] = [
                NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 0.45),
                NormalizedRect(x: 0.0, y: 0.45, width: 0.5, height: 0.275),
                NormalizedRect(x: 0.5, y: 0.45, width: 0.5, height: 0.275)
            ]
            for col in 0..<3 {
                let x = Double(col) / 3.0
                let w = col == 2 ? (1.0 - x) : (1.0 / 3.0)
                rects.append(NormalizedRect(x: x, y: 0.725, width: w, height: 0.275))
            }
            return rects

        case .twoBigEightSmall:
            var rects: [NormalizedRect] = [
                NormalizedRect(x: 0.0, y: 0.0, width: 0.5, height: 0.34),
                NormalizedRect(x: 0.5, y: 0.0, width: 0.5, height: 0.34)
            ]
            for row in 0..<4 {
                let y = 0.34 + Double(row) * 0.165
                let h = row == 3 ? (1.0 - y) : 0.165
                for col in 0..<2 {
                    rects.append(NormalizedRect(x: Double(col) * 0.5, y: y, width: 0.5, height: h))
                }
            }
            return rects

        case .threeBigFourSmall:
            return [
                NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 0.32),
                NormalizedRect(x: 0.0, y: 0.32, width: 0.5, height: 0.32),
                NormalizedRect(x: 0.5, y: 0.32, width: 0.5, height: 0.32),
                NormalizedRect(x: 0.0, y: 0.64, width: 0.5, height: 0.18),
                NormalizedRect(x: 0.5, y: 0.64, width: 0.5, height: 0.18),
                NormalizedRect(x: 0.0, y: 0.82, width: 0.5, height: 0.18),
                NormalizedRect(x: 0.5, y: 0.82, width: 0.5, height: 0.18)
            ]

        case .oneBigTwelveSmall:
            var rects: [NormalizedRect] = [
                NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 0.32)
            ]
            for row in 0..<4 {
                let y = 0.32 + Double(row) * 0.17
                let h = row == 3 ? (1.0 - y) : 0.17
                for col in 0..<3 {
                    let x = Double(col) / 3.0
                    let w = col == 2 ? (1.0 - x) : (1.0 / 3.0)
                    rects.append(NormalizedRect(x: x, y: y, width: w, height: h))
                }
            }
            return rects

        default:
            return normalizedCellRects
        }
    }

    /// Preferred column count when packing 16:9 tiles in Portrait compact mode.
    public func portraitColumnCount() -> Int {
        switch self {
        case .single, .twoVertical:
            return 1
        case .twoHorizontal, .three, .grid2x2, .grid2x3, .grid3x2, .grid2x4, .grid2x5, .oneBigFourSmall, .twoBigEightSmall:
            return 2
        case .grid3x3, .grid3x4, .grid3x5, .grid3x6, .oneBigFiveSmall, .threeBigFourSmall, .oneBigTwelveSmall:
            return 3
        case .grid4x4, .grid5x5:
            return 4
        }
    }

    /// Computes cell rectangles inside a `NormalizedRect` container.
    public func cellRects(in bounds: NormalizedRect) -> [NormalizedRect] {
        normalizedCellRects.map { cell in
            NormalizedRect(
                x: bounds.x + cell.x * bounds.width,
                y: bounds.y + cell.y * bounds.height,
                width: cell.width * bounds.width,
                height: cell.height * bounds.height
            )
        }
    }

    #if canImport(CoreGraphics)
    /// Computes cell rectangles inside a `CGRect` container with optional inter-cell spacing.
    public func cellRects(in bounds: CGRect, spacing: CGFloat = 0) -> [CGRect] {
        Self.computeCGRects(from: normalizedCellRects, in: bounds, spacing: spacing)
    }

    /// Computes cell rectangles inside a `CGRect` container, optionally adapting to Portrait and 4:3 iPad Landscape.
    public func cellRects(in bounds: CGRect, spacing: CGFloat = 0, adaptToOrientation: Bool) -> [CGRect] {
        let isPortrait = adaptToOrientation && bounds.height > bounds.width
        let aspect = bounds.height > 0 ? (bounds.width / bounds.height) : 1.0
        if adaptToOrientation && !isPortrait && aspect < 1.55 && self == .oneBigFourSmall {
            // On 4:3 iPad Landscape, 2x2-left + 2x2-right yields vertical 2:3 cells.
            // Use a widescreen top hero (65% height, ~2:1) + 4-across bottom strip (35% height).
            let iPad1b4s: [NormalizedRect] = [
                NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 0.65),
                NormalizedRect(x: 0.0, y: 0.65, width: 0.25, height: 0.35),
                NormalizedRect(x: 0.25, y: 0.65, width: 0.25, height: 0.35),
                NormalizedRect(x: 0.50, y: 0.65, width: 0.25, height: 0.35),
                NormalizedRect(x: 0.75, y: 0.65, width: 0.25, height: 0.35)
            ]
            return Self.computeCGRects(from: iPad1b4s, in: bounds, spacing: spacing)
        }
        return Self.computeCGRects(from: normalizedCellRects(isPortrait: isPortrait), in: bounds, spacing: spacing)
    }

    private static func computeCGRects(from cells: [NormalizedRect], in bounds: CGRect, spacing: CGFloat) -> [CGRect] {
        let clampedSpacing = max(0, spacing)
        return cells.map { cell in
            let rawX = bounds.minX + CGFloat(cell.x) * bounds.width
            let rawY = bounds.minY + CGFloat(cell.y) * bounds.height
            let rawW = CGFloat(cell.width) * bounds.width
            let rawH = CGFloat(cell.height) * bounds.height

            let insetLeft: CGFloat = cell.minX > 0 ? clampedSpacing * 0.5 : 0
            let insetRight: CGFloat = cell.maxX < 1 ? clampedSpacing * 0.5 : 0
            let insetTop: CGFloat = cell.minY > 0 ? clampedSpacing * 0.5 : 0
            let insetBottom: CGFloat = cell.maxY < 1 ? clampedSpacing * 0.5 : 0

            return CGRect(
                x: rawX + insetLeft,
                y: rawY + insetTop,
                width: max(0, rawW - insetLeft - insetRight),
                height: max(0, rawH - insetTop - insetBottom)
            )
        }
    }
    #endif

    private func gridCell(col: Int, row: Int, colSpan: Int, rowSpan: Int, cols: Int, rows: Int) -> NormalizedRect {
        let unitW = 1.0 / Double(cols)
        let unitH = 1.0 / Double(rows)
        return NormalizedRect(
            x: Double(col) * unitW,
            y: Double(row) * unitH,
            width: Double(colSpan) * unitW,
            height: Double(rowSpan) * unitH
        )
    }
}

/// Named dashboard grouping cameras under a layout and optional tag filter.
public struct Dashboard: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var tagFilter: String?
    public var layout: GridLayout
    public var cameraIDs: [UUID]
    public var sequenceModeEnabled: Bool
    public var sequenceIntervalSeconds: Int

    public init(
        id: UUID = UUID(),
        name: String,
        tagFilter: String? = nil,
        layout: GridLayout = .grid2x2,
        cameraIDs: [UUID] = [],
        sequenceModeEnabled: Bool = false,
        sequenceIntervalSeconds: Int = 10
    ) {
        self.id = id
        self.name = name
        self.tagFilter = tagFilter
        self.layout = layout
        self.cameraIDs = cameraIDs
        self.sequenceModeEnabled = sequenceModeEnabled
        self.sequenceIntervalSeconds = max(1, sequenceIntervalSeconds)
    }
}
