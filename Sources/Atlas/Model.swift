import Foundation

struct AtlasIndex: Codable {
    let files: [AtlasFile]
    let calls: [AtlasCall]
    var refs: [AtlasReference]? = nil
}
struct AtlasFile: Codable {
    let path: String
    let lines: [String]
    let symbols: [AtlasSymbol]
    /// Diff mode: one character per line, ' ' unchanged, '+' added, '-' removed (shown inline, not in the file).
    var diff: String? = nil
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
}
struct AtlasCall: Codable { let from, to, file: String; let line, column, endColumn: Int }
struct AtlasReference: Codable { let from: String?; let to, file: String; let line, column, endColumn: Int; var inferred: Bool? = nil }
