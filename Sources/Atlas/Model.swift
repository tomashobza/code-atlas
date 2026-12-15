import Foundation

struct AtlasIndex: Codable {
    let files: [AtlasFile]
    let calls: [AtlasCall]
    var refs: [AtlasReference]? = nil
}
struct AtlasFile: Codable { let path: String; let lines: [String]; let symbols: [AtlasSymbol] }
struct AtlasSymbol: Codable {
    let id, name, kind: String
    let startLine, endLine: Int
    var nameLine: Int? = nil
    var nameColumn: Int? = nil
    var nameEndColumn: Int? = nil
}
struct AtlasCall: Codable { let from, to, file: String; let line, column, endColumn: Int }
struct AtlasReference: Codable { let from: String?; let to, file: String; let line, column, endColumn: Int; var inferred: Bool? = nil }
