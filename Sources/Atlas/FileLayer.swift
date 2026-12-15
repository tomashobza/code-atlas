import Foundation

enum FileLayer: CaseIterable, Hashable {
    case source
    case tests
    case fixtures
    case stories

    var title: String {
        switch self {
        case .source: return "Source"
        case .tests: return "Tests"
        case .fixtures: return "Fixtures"
        case .stories: return "Stories"
        }
    }

    var badgeText: String? {
        switch self {
        case .source: return nil
        case .tests: return "TEST"
        case .fixtures: return "FIXTURE"
        case .stories: return "STORY"
        }
    }

    static func classify(_ path: String) -> FileLayer {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let rawParts = normalized.split(separator: "/").filter { !$0.isEmpty && $0 != "." }
        guard let rawBasename = rawParts.last else { return .source }

        let basename = String(rawBasename)
        if let basenameLayer = classifyBasename(basename) {
            return basenameLayer
        }

        // Walk directories innermost-first so e.g. tests/fixtures/data.json classifies as .fixtures.
        for rawDir in rawParts.dropLast().reversed() {
            if let dirLayer = classifyDirectoryComponent(String(rawDir)) {
                return dirLayer
            }
        }

        return .source
    }

    private static func classifyBasename(_ basename: String) -> FileLayer? {
        let lower = basename.lowercased()

        if lower.contains(".stories.") || lower.contains(".story.") {
            return .stories
        }

        if lower.hasSuffix(".snap")
            || lower.contains(".fixture.") || lower.contains(".fixtures.")
            || lower.contains(".mock.") || lower.contains(".mocks.")
            || lower.contains(".stub.") || lower.contains(".stubs.")
            || lower.contains(".fake.") || lower.contains(".fakes.") {
            return .fixtures
        }

        if lower.contains(".test.") || lower.contains(".tests.")
            || lower.contains(".spec.") || lower.contains(".specs.")
            || lower.contains("_test.") || lower.contains("_tests.")
            || lower.contains("_spec.") || lower.contains("_specs.")
            || lower.contains("-test.") || lower.contains("-tests.")
            || lower.contains("-spec.") || lower.contains("-specs.")
            || lower.hasPrefix("test_") || lower.hasPrefix("spec_")
            || lower == "conftest.py" {
            return .tests
        }

        let stem: String
        if let dotIdx = basename.lastIndex(of: ".") {
            stem = String(basename[..<dotIdx])
        } else {
            stem = basename
        }
        let lowerStem = stem.lowercased()
        if lowerStem == "test" || lowerStem == "tests" || lowerStem == "spec" || lowerStem == "specs" {
            return .tests
        }
        if stem.hasSuffix("Tests") || stem.hasSuffix("Test") || stem.hasSuffix("Specs") || stem.hasSuffix("Spec") {
            return .tests
        }

        return nil
    }

    private static func classifyDirectoryComponent(_ dir: String) -> FileLayer? {
        switch dir.lowercased() {
        case "stories", "__stories__", "storybook", ".storybook":
            return .stories
        case "fixtures", "fixture", "__fixtures__", "mocks", "mock", "__mocks__",
             "testdata", "test-data", "test_data", "snapshots", "__snapshots__",
             "stubs", "__stubs__", "fakes":
            return .fixtures
        case "tests", "test", "__tests__", "spec", "specs", "__specs__",
             "e2e", "unit-tests", "integration-tests":
            return .tests
        default:
            break
        }
        if dir.hasSuffix("Tests") || dir.hasSuffix("Specs") {
            return .tests
        }
        return nil
    }
}

extension AtlasIndex {
    func filtered(hiding: Set<FileLayer>) -> AtlasIndex {
        guard !hiding.isEmpty else { return self }

        var visibleFiles: [AtlasFile] = []
        visibleFiles.reserveCapacity(files.count)
        var visibleFilePaths = Set<String>()
        var hiddenFilePaths = Set<String>()
        var visibleSymbolIDs = Set<String>()
        var hiddenSymbolIDs = Set<String>()

        for file in files {
            if hiding.contains(FileLayer.classify(file.path)) {
                hiddenFilePaths.insert(file.path)
                for sym in file.symbols {
                    hiddenSymbolIDs.insert(sym.id)
                }
            } else {
                visibleFiles.append(file)
                visibleFilePaths.insert(file.path)
                for sym in file.symbols {
                    visibleSymbolIDs.insert(sym.id)
                }
            }
        }

        func isHiddenSymbol(_ id: String) -> Bool {
            if visibleSymbolIDs.contains(id) { return false }
            if hiddenSymbolIDs.contains(id) || hiddenFilePaths.contains(id) { return true }
            if let hashIdx = id.firstIndex(of: "#") {
                return hiddenFilePaths.contains(String(id[..<hashIdx]))
            }
            if let range = id.range(of: "::") {
                return hiddenFilePaths.contains(String(id[..<range.lowerBound]))
            }
            return false
        }

        let filteredCalls = calls.filter { call in
            visibleFilePaths.contains(call.file)
                && !isHiddenSymbol(call.from)
                && !isHiddenSymbol(call.to)
        }

        let filteredRefs = refs.map { allRefs in
            allRefs.filter { ref in
                guard visibleFilePaths.contains(ref.file), !isHiddenSymbol(ref.to) else {
                    return false
                }
                if let from = ref.from, isHiddenSymbol(from) {
                    return false
                }
                return true
            }
        }

        let visibleSteps = review?.filter { visibleFilePaths.contains($0.file) }
        return AtlasIndex(files: visibleFiles, calls: filteredCalls, refs: filteredRefs, review: visibleSteps)
    }
}
