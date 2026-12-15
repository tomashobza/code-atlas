import CoreGraphics

/// Places review steps as a left-to-right call graph: a block sits one column right of the last block it
/// calls, so the reading order runs left to right. Steps with no calls to or from other steps go underneath,
/// grouped by file. World y is up.
enum ReviewMapLayout {
    struct Input {
        let id: String
        let file: String
        let calls: [String]
        let size: CGSize
    }

    struct Result {
        /// Same order as the inputs.
        let frames: [CGRect]
        let bounds: CGRect
        let connected: [Bool]
    }

    static let columnGap: CGFloat = 220
    static let rowGap: CGFloat = 36
    static let looseColumnGap: CGFloat = 80
    static let looseRowGap: CGFloat = 120
    static let sectionGap: CGFloat = 160

    /// Inputs must be in review order: a callee before its callers, except inside call cycles.
    static func layout(_ steps: [Input]) -> Result {
        guard !steps.isEmpty else { return Result(frames: [], bounds: .zero, connected: []) }
        var indexOf: [String: Int] = [:]
        for (i, step) in steps.enumerated() where indexOf[step.id] == nil { indexOf[step.id] = i }

        var connected = Array(repeating: false, count: steps.count)
        var layer = Array(repeating: 0, count: steps.count)
        for (i, step) in steps.enumerated() {
            for id in step.calls {
                guard let j = indexOf[id], j != i else { continue }
                connected[i] = true
                connected[j] = true
                // note: a call to a later step can only be a cycle's back edge, and following it would never end
                if j < i { layer[i] = max(layer[i], layer[j] + 1) }
            }
        }

        var frames = Array(repeating: CGRect.zero, count: steps.count)
        var columns: [Int: [Int]] = [:]
        for i in steps.indices where connected[i] { columns[layer[i], default: []].append(i) }
        var x: CGFloat = 0
        var lowest: CGFloat = 0
        for key in columns.keys.sorted() {
            let members = columns[key]!
            let height = members.reduce(0) { $0 + steps[$1].size.height } + CGFloat(members.count - 1) * rowGap
            var top = height / 2
            for i in members {
                let size = steps[i].size
                frames[i] = CGRect(x: x, y: top - size.height, width: size.width, height: size.height)
                top -= size.height + rowGap
            }
            lowest = min(lowest, -height / 2)
            x += (members.map { steps[$0].size.width }.max() ?? 0) + columnGap
        }
        let connectedWidth = max(0, x - columnGap)

        // Unconnected steps: one column per run of steps from the same file, wrapped into rows.
        var groups: [[Int]] = []
        for i in steps.indices where !connected[i] {
            if let last = groups.last?.last, steps[last].file == steps[i].file {
                groups[groups.count - 1].append(i)
            } else {
                groups.append([i])
            }
        }
        let rowWidth = max(2400, connectedWidth)
        var rowTop = columns.isEmpty ? 0 : lowest - sectionGap
        var cursor: CGFloat = 0
        var rowHeight: CGFloat = 0
        for group in groups {
            let width = group.map { steps[$0].size.width }.max() ?? 0
            let height = group.reduce(0) { $0 + steps[$1].size.height } + CGFloat(group.count - 1) * rowGap
            if cursor > 0, cursor + width > rowWidth {
                rowTop -= rowHeight + looseRowGap
                cursor = 0
                rowHeight = 0
            }
            var top = rowTop
            for i in group {
                let size = steps[i].size
                frames[i] = CGRect(x: cursor, y: top - size.height, width: size.width, height: size.height)
                top -= size.height + rowGap
            }
            cursor += width + looseColumnGap
            rowHeight = max(rowHeight, height)
        }

        let bounds = frames.reduce(CGRect.null) { $0.union($1) }
        return Result(frames: frames, bounds: bounds.isNull ? .zero : bounds, connected: connected)
    }
}

/// One line saying why a step sits where it does in the reading order.
enum ReviewReason {
    static func text(for index: Int, in steps: [AtlasReviewStep]) -> String {
        guard steps.indices.contains(index) else { return "" }
        var position: [String: Int] = [:]
        for (i, step) in steps.enumerated() where position[step.id] == nil { position[step.id] = i }
        let step = steps[index]
        let uses = (step.calls ?? []).compactMap { position[$0] }.filter { $0 != index }
        let usedBy = steps.indices.filter { $0 != index && (steps[$0].calls ?? []).contains(step.id) }

        func list(_ indices: [Int]) -> String {
            let shown = indices.prefix(3).map { "\(steps[$0].title) (\($0 + 1))" }.joined(separator: ", ")
            return indices.count > 3 ? "\(shown) +\(indices.count - 3) more" : shown
        }
        let text: String
        switch (uses.isEmpty, usedBy.isEmpty) {
        case (true, true): return "stands alone: no calls to or from other changes"
        case (true, false): text = "read first: used by \(list(usedBy))"
        case (false, true): text = "read after what it calls: \(list(uses))"
        case (false, false): text = "calls \(list(uses)); used by \(list(usedBy))"
        }
        return uses.contains { $0 > index } ? text + " · part of a call cycle" : text
    }
}
