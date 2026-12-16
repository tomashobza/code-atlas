import CoreGraphics

/// Lays out ordered request hops in three comparison modes (world y is up).
enum FlowLayout {
    static let xGap: CGFloat = 140
    static let yGap: CGFloat = 60
    static let snakeColumns = 3

    static func frames(_ sizes: [CGSize], groups: [String], mode: String) -> [CGRect] {
        guard !sizes.isEmpty else { return [] }
        switch mode {
        case "snake":
            return snake(sizes)
        case "lanes":
            return lanes(sizes, groups: groups)
        default:
            return row(sizes)
        }
    }

    private static func row(_ sizes: [CGSize]) -> [CGRect] {
        var result: [CGRect] = []
        result.reserveCapacity(sizes.count)
        var x: CGFloat = 0
        for size in sizes {
            result.append(CGRect(x: x, y: -size.height, width: size.width, height: size.height))
            x += size.width + xGap
        }
        return result
    }

    private static func snake(_ sizes: [CGSize]) -> [CGRect] {
        let cols = snakeColumns
        var colWidths = Array(repeating: CGFloat(0), count: cols)
        for (i, size) in sizes.enumerated() {
            let r = i / cols
            let c = r.isMultiple(of: 2) ? (i % cols) : (cols - 1 - (i % cols))
            colWidths[c] = max(colWidths[c], size.width)
        }

        var colX = Array(repeating: CGFloat(0), count: cols)
        for c in 1..<cols {
            colX[c] = colX[c - 1] + colWidths[c - 1] + xGap
        }

        var result = Array(repeating: CGRect.zero, count: sizes.count)
        var rowTop: CGFloat = 0
        var start = 0
        var r = 0
        while start < sizes.count {
            let end = min(start + cols, sizes.count)
            var rowHeight: CGFloat = 0
            for i in start..<end {
                let size = sizes[i]
                let offset = i - start
                let c = r.isMultiple(of: 2) ? offset : (cols - 1 - offset)
                result[i] = CGRect(x: colX[c], y: rowTop - size.height, width: size.width, height: size.height)
                rowHeight = max(rowHeight, size.height)
            }
            rowTop -= rowHeight + yGap
            start = end
            r += 1
        }
        return result
    }

    private static func lanes(_ sizes: [CGSize], groups: [String]) -> [CGRect] {
        var groupIndex: [String: Int] = [:]
        var columns: [[Int]] = []
        for i in sizes.indices {
            let group = i < groups.count ? groups[i] : ""
            if let col = groupIndex[group] {
                columns[col].append(i)
            } else {
                groupIndex[group] = columns.count
                columns.append([i])
            }
        }

        var result = Array(repeating: CGRect.zero, count: sizes.count)
        var x: CGFloat = 0
        for column in columns {
            var top: CGFloat = 0
            var colWidth: CGFloat = 0
            for i in column {
                let size = sizes[i]
                result[i] = CGRect(x: x, y: top - size.height, width: size.width, height: size.height)
                top -= size.height + yGap
                colWidth = max(colWidth, size.width)
            }
            x += colWidth + xGap
        }
        return result
    }
}
