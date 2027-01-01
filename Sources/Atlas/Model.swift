import Foundation

struct AtlasIndex: Codable {
    let files: [AtlasFile]
    let calls: [AtlasCall]
    var refs: [AtlasReference]? = nil
    /// Diff mode: the changed blocks in the order they should be read.
    var review: [AtlasReviewStep]? = nil
}

/// One stop of a review: a changed function, or a run of changed lines outside any function.
struct AtlasReviewStep: Codable, Equatable {
    /// Symbol id for a changed function, otherwise "<file>:<startLine>".
    let id: String
    let file: String
    /// Display lines, 1-based inclusive.
    let startLine, endLine: Int
    let title: String
    var symbol: String? = nil
    let added, removed: Int
    /// References to this block from code the change did not touch (not capped).
    let callers: Int
    /// Ids of the other steps this block calls or uses, in review order. Empty when it stands alone.
    var calls: [String]? = nil
    var reading: [AtlasReadingBlock]? = nil
    var omittedEvidence: Int? = nil
}

struct AtlasReadingBlock: Codable, Equatable {
    let role, title, file, diff: String
    let lines: [String]
    /// Absolute 1-based line numbers in `file`.
    let firstLine, highlightLine, anchorLine: Int
    var realLine: Int? = nil
    var stateLabel: String? = nil
}
struct AtlasFile: Codable {
    let path: String
    let lines: [String]
    let symbols: [AtlasSymbol]
    /// Diff mode: one character per line. ' ' unchanged, '+' added, '-' removed (shown inline, not in the
    /// file), '~' a fold standing in for unchanged lines, 'c' an unchanged block shown because it uses changed code.
    var diff: String? = nil
    /// Diff mode: true when nothing in this file changed and it is only here for its 'c' blocks.
    var context: Bool? = nil
    /// Diff mode: the line number each display line has in the real file, 0 for removed lines.
    var realLines: [Int]? = nil
}

/// Diff mode interleaves removed lines, so display line numbers drift from the file's. Labels go through here.
enum RealLines {
    nonisolated(unsafe) static var byFile: [String: [Int]] = [:]

    static func of(_ file: String, _ line: Int) -> Int {
        guard let real = byFile[file], real.indices.contains(line - 1), real[line - 1] > 0 else { return line }
        return real[line - 1]
    }
}
struct AtlasSymbol: Codable {
    let id, name, kind: String
    let startLine, endLine: Int
    var nameLine: Int? = nil
    var nameColumn: Int? = nil
    var nameEndColumn: Int? = nil
    var navigationPriority: Int? = nil
}
struct AtlasCall: Codable { let from, to, file: String; let line, column, endColumn: Int }
struct AtlasReference: Codable { let from: String?; let to, file: String; let line, column, endColumn: Int; var inferred: Bool? = nil }
