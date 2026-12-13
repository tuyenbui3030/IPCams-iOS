import Foundation
import IPCamsCore

/// Represents a 16x9 boolean motion detection zone grid compatible with `MotionSettings.gridMaskHex`
/// (144 bits encoded as 36 uppercase hexadecimal characters, defaulting to all-enabled).
public struct MotionGridMask: Codable, Sendable, Equatable, Hashable {
    public static let columns = MotionSettings.gridColumns
    public static let rows = MotionSettings.gridRows
    public static let totalCells = MotionSettings.totalGridCells
    public static let hexLength = MotionSettings.gridMaskHexLength

    /// Mask with all 144 cells enabled (`FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF`).
    public static let allEnabled = MotionGridMask(hex: MotionSettings.allEnabledGridMaskHex)

    /// Mask with all 144 cells disabled (`000000000000000000000000000000000000`).
    public static let allDisabled = MotionGridMask(hex: MotionSettings.allDisabledGridMaskHex)

    /// 9-row by 16-column matrix (`cells[row][column]`).
    public private(set) var cells: [[Bool]]

    /// Initializes a 16x9 mask with all cells enabled by default.
    public init() {
        self.cells = Array(
            repeating: Array(repeating: true, count: Self.columns),
            count: Self.rows
        )
    }

    /// Decodes a 16x9 hex bitmask string (compatible with `MotionSettings.gridMaskHex`).
    public init(hex: String) {
        self.cells = MotionSettings.decodeGridMask(hex)
    }

    /// Initializes a mask from a `MotionSettings` configuration.
    public init(settings: MotionSettings) {
        self.init(hex: settings.gridMaskHex)
    }

    /// Initializes from a `[row][column]` boolean matrix, normalizing dimensions to 9x16.
    public init(cells: [[Bool]]) {
        var normalized = Array(
            repeating: Array(repeating: false, count: Self.columns),
            count: Self.rows
        )
        for row in 0..<min(cells.count, Self.rows) {
            for col in 0..<min(cells[row].count, Self.columns) {
                normalized[row][col] = cells[row][col]
            }
        }
        self.cells = normalized
    }

    /// Encodes the 16x9 boolean matrix into a 36-character uppercase hex bitmask.
    public var hexString: String {
        MotionSettings.encodeGridMask(cells)
    }

    /// Number of active (`true`) cells in the 16x9 grid.
    public var activeCellCount: Int {
        var count = 0
        for row in cells {
            for value in row where value {
                count += 1
            }
        }
        return count
    }

    /// Returns `true` when no cells are active.
    public var isEmpty: Bool {
        activeCellCount == 0
    }

    /// Subscript access by `(row, column)` with bounds safety.
    public subscript(row: Int, column: Int) -> Bool {
        get {
            isEnabled(column: column, row: row)
        }
        set {
            setEnabled(newValue, column: column, row: row)
        }
    }

    /// Returns whether the specified cell is enabled.
    public func isEnabled(column: Int, row: Int) -> Bool {
        guard (0..<Self.columns).contains(column),
              (0..<Self.rows).contains(row) else {
            return false
        }
        return cells[row][column]
    }

    /// Mutates a single cell in the 16x9 grid.
    public mutating func setEnabled(_ enabled: Bool, column: Int, row: Int) {
        guard (0..<Self.columns).contains(column),
              (0..<Self.rows).contains(row) else {
            return
        }
        cells[row][column] = enabled
    }

    /// Returns a copy with the given cell updated.
    public func settingEnabled(_ enabled: Bool, column: Int, row: Int) -> MotionGridMask {
        var copy = self
        copy.setEnabled(enabled, column: column, row: row)
        return copy
    }

    /// Returns the element-wise logical AND of this mask and `other`.
    public func masked(by other: MotionGridMask) -> MotionGridMask {
        var result = Array(
            repeating: Array(repeating: false, count: Self.columns),
            count: Self.rows
        )
        for row in 0..<Self.rows {
            for col in 0..<Self.columns {
                result[row][col] = cells[row][col] && other.cells[row][col]
            }
        }
        return MotionGridMask(cells: result)
    }

    /// Computes the tight normalized bounding rectangle covering all active cells in `[0.0, 1.0]`
    /// top-left origin coordinates, or `nil` when no cells are active.
    public func activeNormalizedBoundingBox() -> NormalizedRect? {
        var minCol = Self.columns
        var maxCol = -1
        var minRow = Self.rows
        var maxRow = -1

        for row in 0..<Self.rows {
            for col in 0..<Self.columns {
                if cells[row][col] {
                    if col < minCol { minCol = col }
                    if col > maxCol { maxCol = col }
                    if row < minRow { minRow = row }
                    if row > maxRow { maxRow = row }
                }
            }
        }

        guard maxCol >= minCol, maxRow >= minRow else {
            return nil
        }

        let x = Double(minCol) / Double(Self.columns)
        let y = Double(minRow) / Double(Self.rows)
        let width = Double(maxCol - minCol + 1) / Double(Self.columns)
        let height = Double(maxRow - minRow + 1) / Double(Self.rows)
        return NormalizedRect(x: x, y: y, width: width, height: height).clamped
    }

    /// Applies this mask back onto a `MotionSettings` value.
    public func applying(to settings: MotionSettings) -> MotionSettings {
        var updated = settings
        updated.gridMaskHex = hexString
        return updated
    }
}
