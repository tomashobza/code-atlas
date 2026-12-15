import Foundation

struct AtlasIndex: Codable { let files: [AtlasFile]; let calls: [AtlasCall] }
struct AtlasFile: Codable { let path: String; let lines: [String]; let symbols: [AtlasSymbol] }
struct AtlasSymbol: Codable { let id, name, kind: String; let startLine, endLine: Int }
struct AtlasCall: Codable { let from, to, file: String; let line, column, endColumn: Int }
