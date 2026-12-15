import AppKit
import CoreGraphics
import SceneKit
import Testing
@testable import Atlas

@Suite("FileLayer Classification, Filtering & Visual Distinction")
struct FileLayerTests {
    @Test("FileLayer enum conforms to CaseIterable and Hashable with expected titles")
    func enumMetadata() {
        #expect(FileLayer.allCases == [.source, .tests, .fixtures, .stories])
        let set: Set<FileLayer> = [.source, .tests, .fixtures, .stories]
        #expect(set.count == 4)

        #expect(FileLayer.source.title == "Source")
        #expect(FileLayer.tests.title == "Tests")
        #expect(FileLayer.fixtures.title == "Fixtures")
        #expect(FileLayer.stories.title == "Stories")
    }

    @Test("FileLayer.classify matches folders, basenames, precedence, and avoids false positives")
    func classifyPaths() {
        // Source files & false-positive guards
        let sourcePaths = [
            "src/index.ts",
            "Sources/Atlas/Scene.swift",
            "README.md",
            "src/contest.ts",
            "src/latest.ts",
            "src/inspect.ts",
            "src/aspect.ts",
            "packages/core/backtest.py",
            "src/contests/index.ts",
        ]
        for path in sourcePaths {
            #expect(FileLayer.classify(path) == .source, "Expected .source for \(path)")
        }

        // Test files (basenames and folders)
        let testPaths = [
            "src/app.test.ts",
            "src/app.spec.tsx",
            "indexer/index.test.mjs",
            "pkg/router_test.go",
            "src/app.e2e-spec.ts",
            "python/test_auth.py",
            "python/conftest.py",
            "Tests/AtlasTests/FileLayerTests.swift",
            "Tests/AtlasTests/Helper.swift",
            "src/UserServiceTest.java",
            "src/ParserSpec.swift",
            "tests/helpers/setup.ts",
            "src/__tests__/login.tsx",
            "e2e/checkout.ts",
            "src\\__tests__\\win.ts",
            "./TESTS/Upper.ts",
        ]
        for path in testPaths {
            #expect(FileLayer.classify(path) == .tests, "Expected .tests for \(path)")
        }

        // Fixture / mock / snapshot files
        let fixturePaths = [
            "tests/fixtures/user.json",
            "Tests/AtlasTests/Fixtures/sample.json",
            "src/__fixtures__/payload.ts",
            "src/__mocks__/api.ts",
            "mocks/db.ts",
            "pkg/testdata/input.txt",
            "src/__snapshots__/App.test.tsx.snap",
            "src/user.fixture.ts",
            "src/client.mock.ts",
            "src/service.stub.ts",
            "src/App.test.tsx.snap",
        ]
        for path in fixturePaths {
            #expect(FileLayer.classify(path) == .fixtures, "Expected .fixtures for \(path)")
        }

        // Story files
        let storyPaths = [
            "src/components/Button.stories.tsx",
            "src/components/Button.story.ts",
            "src/components/Button.STORIES.mdx",
            "stories/Button.tsx",
            "src/__stories__/Card.tsx",
            ".storybook/main.ts",
            "tests/Button.stories.tsx",
        ]
        for path in storyPaths {
            #expect(FileLayer.classify(path) == .stories, "Expected .stories for \(path)")
        }
    }

    private func makeMultiLayerIndex(refs: [AtlasReference]?) -> AtlasIndex {
        AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/app.ts",
                    lines: [
                        "export function run() {",
                        "  return helper() + makeFixture() + extFn();",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/app.ts#run", name: "run", kind: "function", startLine: 1, endLine: 3),
                    ]
                ),
                AtlasFile(
                    path: "src/util.ts",
                    lines: ["export function helper() { return 1; }"],
                    symbols: [
                        AtlasSymbol(id: "src/util.ts#helper", name: "helper", kind: "function", startLine: 1, endLine: 1),
                    ]
                ),
                AtlasFile(
                    path: "src/app.test.ts",
                    lines: [
                        "export function testRun() {",
                        "  return run();",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/app.test.ts#testRun", name: "testRun", kind: "function", startLine: 1, endLine: 3),
                    ]
                ),
                AtlasFile(
                    path: "tests/fixtures/data.ts",
                    lines: ["export function makeFixture() { return 2; }"],
                    symbols: [
                        AtlasSymbol(id: "tests/fixtures/data.ts#makeFixture", name: "makeFixture", kind: "function", startLine: 1, endLine: 1),
                    ]
                ),
                AtlasFile(
                    path: "src/Button.stories.tsx",
                    lines: ["export function Primary() { return run(); }"],
                    symbols: [
                        AtlasSymbol(id: "src/Button.stories.tsx#Primary", name: "Primary", kind: "function", startLine: 1, endLine: 1),
                    ]
                ),
            ],
            calls: [
                // Visible -> visible
                AtlasCall(from: "src/app.ts#run", to: "src/util.ts#helper", file: "src/app.ts", line: 2, column: 9, endColumn: 15),
                // Visible -> fixture (drops when fixtures hidden)
                AtlasCall(from: "src/app.ts#run", to: "tests/fixtures/data.ts#makeFixture", file: "src/app.ts", line: 2, column: 20, endColumn: 31),
                // Visible -> external (survives hiding non-source layers)
                AtlasCall(from: "src/app.ts#run", to: "ext::extFn", file: "src/app.ts", line: 2, column: 36, endColumn: 41),
                // Test -> visible (drops when tests hidden)
                AtlasCall(from: "src/app.test.ts#testRun", to: "src/app.ts#run", file: "src/app.test.ts", line: 2, column: 9, endColumn: 12),
                // Story -> visible (drops when stories hidden)
                AtlasCall(from: "src/Button.stories.tsx#Primary", to: "src/app.ts#run", file: "src/Button.stories.tsx", line: 1, column: 35, endColumn: 38),
                // Cross-endpoint: visible file referencing hidden test symbol
                AtlasCall(from: "src/app.ts#run", to: "src/app.test.ts#testRun", file: "src/app.ts", line: 2, column: 9, endColumn: 15),
            ],
            refs: refs
        )
    }

    @Test("AtlasIndex.filtered preserves only visible files and keeps calls/refs consistent on both endpoints")
    func filteredEndpointConsistency() {
        let allRefs = [
            // Visible -> visible
            AtlasReference(from: "src/app.ts#run", to: "src/util.ts#helper", file: "src/app.ts", line: 2, column: 9, endColumn: 15),
            // Visible top-level -> visible
            AtlasReference(from: nil, to: "src/util.ts#helper", file: "src/app.ts", line: 1, column: 0, endColumn: 6),
            // Visible top-level -> hidden test symbol (must drop)
            AtlasReference(from: nil, to: "src/app.test.ts#testRun", file: "src/app.ts", line: 1, column: 0, endColumn: 6),
            // Visible -> hidden fixture symbol (must drop when fixtures hidden)
            AtlasReference(from: "src/app.ts#run", to: "tests/fixtures/data.ts#makeFixture", file: "src/app.ts", line: 2, column: 20, endColumn: 31),
            // Hidden test file -> visible (must drop)
            AtlasReference(from: "src/app.test.ts#testRun", to: "src/app.ts#run", file: "src/app.test.ts", line: 2, column: 9, endColumn: 12),
            // Hidden `from` even if `file` is visible (must drop)
            AtlasReference(from: "src/app.test.ts#testRun", to: "src/util.ts#helper", file: "src/app.ts", line: 2, column: 9, endColumn: 15),
        ]
        let index = makeMultiLayerIndex(refs: allRefs)

        // Hiding empty set is a no-op
        let unchanged = index.filtered(hiding: [])
        #expect(unchanged.files.count == index.files.count)
        #expect(unchanged.calls.count == index.calls.count)
        #expect(unchanged.refs?.count == allRefs.count)

        // Hiding tests + fixtures + stories leaves only .source files and consistent edges
        let sourceOnly = index.filtered(hiding: [.tests, .fixtures, .stories])
        #expect(sourceOnly.files.map(\.path) == ["src/app.ts", "src/util.ts"])

        #expect(sourceOnly.calls.count == 2)
        #expect(sourceOnly.calls.map(\.to) == ["src/util.ts#helper", "ext::extFn"])

        #expect(sourceOnly.refs != nil)
        #expect(sourceOnly.refs?.count == 2)
        #expect(sourceOnly.refs?.allSatisfy { $0.file == "src/app.ts" && $0.to == "src/util.ts#helper" } == true)

        // SymbolGraphIndex built on filtered index must not expose hidden symbols
        let graph = SymbolGraphIndex(index: sourceOnly)
        #expect(graph.contains("src/app.ts#run"))
        #expect(!graph.contains("src/app.test.ts#testRun"))
        #expect(!graph.contains("tests/fixtures/data.ts#makeFixture"))
        #expect(!graph.contains("src/Button.stories.tsx#Primary"))
    }

    @Test("AtlasIndex.filtered preserves nil refs for legacy indexes and non-nil empty array for current indexes")
    func filteredPreservesLegacyNilVsEmptyRefs() {
        let legacy = makeMultiLayerIndex(refs: nil)
        let filteredLegacy = legacy.filtered(hiding: [.tests, .fixtures, .stories])
        #expect(filteredLegacy.refs == nil)

        let filteredAllLegacy = legacy.filtered(hiding: Set(FileLayer.allCases))
        #expect(filteredAllLegacy.files.isEmpty)
        #expect(filteredAllLegacy.calls.isEmpty)
        #expect(filteredAllLegacy.refs == nil)

        let currentEmpty = makeMultiLayerIndex(refs: [])
        let filteredCurrentEmpty = currentEmpty.filtered(hiding: [.tests])
        #expect(filteredCurrentEmpty.refs != nil)
        #expect(filteredCurrentEmpty.refs?.isEmpty == true)

        let currentOnlyTestRef = makeMultiLayerIndex(refs: [
            AtlasReference(from: "src/app.test.ts#testRun", to: "src/app.ts#run", file: "src/app.test.ts", line: 2, column: 9, endColumn: 12),
        ])
        let filteredToEmpty = currentOnlyTestRef.filtered(hiding: [.tests])
        #expect(filteredToEmpty.refs != nil)
        #expect(filteredToEmpty.refs?.isEmpty == true)
    }

    @Test("Test file labels visibly say TEST with violet accent in Scene hover and MapLabels")
    @MainActor
    func testFileVisualDistinctionInSceneAndLabels() {
        let index = AtlasIndex(
            files: [
                AtlasFile(path: "src/engine.ts", lines: ["export const a = 1;"], symbols: []),
                AtlasFile(path: "src/engine.test.ts", lines: ["export const t = 1;"], symbols: []),
                AtlasFile(path: "tests/fixtures/data.ts", lines: ["export const f = 1;"], symbols: []),
                AtlasFile(path: "src/Card.stories.tsx", lines: ["export const s = 1;"], symbols: []),
            ],
            calls: []
        )

        let scene = AtlasScene(index: index)
        let viewport = CGSize(width: 1180, height: 780)
        let testPos = scene.position(of: "src/engine.test.ts")!
        scene.update(center: testPos, scale: 0.35, viewport: viewport)

        let sourceHover = scene.hoverInfo(at: scene.position(of: "src/engine.ts")!)
        let testHover = scene.hoverInfo(at: testPos)
        let fixtureHover = scene.hoverInfo(at: scene.position(of: "tests/fixtures/data.ts")!)
        let storyHover = scene.hoverInfo(at: scene.position(of: "src/Card.stories.tsx")!)

        #expect(sourceHover?.kind == "file")
        #expect(testHover?.kind.contains("TEST") == true)
        #expect(fixtureHover?.kind.contains("FIXTURE") == true)
        #expect(storyHover?.kind.contains("STORY") == true)

        // Violet accent on test file: blue > red > green, distinct from source .ts blue
        let testColor = testHover?.accentColor.usingColorSpace(.sRGB)
        let sourceColor = sourceHover?.accentColor.usingColorSpace(.sRGB)
        #expect(testColor != nil && sourceColor != nil)
        if let tc = testColor, let sc = sourceColor {
            #expect(tc.blueComponent > tc.redComponent && tc.redComponent > tc.greenComponent)
            #expect(abs(tc.redComponent - sc.redComponent) > 0.25)
        }

        // MapLabelsOverlay carries TEST / FIXTURE / STORY badges and widens test file header for the badge
        let root = SCNNode()
        let frameA = CGRect(x: 0, y: -300, width: 400, height: 300)
        let frameB = CGRect(x: 500, y: -300, width: 400, height: 300)
        let overlay = MapLabelsOverlay(
            parentNode: root,
            dirs: [],
            files: [
                MapLabelsOverlay.FileInput(
                    index: 0,
                    path: "src/alpha.ts",
                    fileName: "alpha.ts",
                    directory: "src",
                    lineCount: 10,
                    callCount: 0,
                    frame: frameA,
                    accentColor: sourceHover?.accentColor ?? .systemBlue,
                    symbols: []
                ),
                MapLabelsOverlay.FileInput(
                    index: 1,
                    path: "tests/alpha.ts",
                    fileName: "alpha.ts",
                    directory: "tests",
                    lineCount: 10,
                    callCount: 0,
                    frame: frameB,
                    accentColor: testHover?.accentColor ?? .systemPurple,
                    symbols: []
                ),
            ]
        )

        #expect(overlay.fileHeaderBadge(forPath: "src/alpha.ts") == nil)
        #expect(overlay.fileHeaderBadge(forPath: "tests/alpha.ts") == "TEST")

        let sourceHeaderSize = overlay.fileHeaderSize(forPath: "src/alpha.ts")!
        let testHeaderSize = overlay.fileHeaderSize(forPath: "tests/alpha.ts")!
        #expect(testHeaderSize.width > sourceHeaderSize.width + 20)

        // Render file headers at mid-overview scale (below sticky threshold) and sticky breadcrumb at reading scale
        let frameC = CGRect(x: 900, y: -300, width: 400, height: 300)
        let spacedOverlay = MapLabelsOverlay(
            parentNode: root,
            dirs: [],
            files: [
                MapLabelsOverlay.FileInput(
                    index: 0,
                    path: "src/alpha.ts",
                    fileName: "alpha.ts",
                    directory: "src",
                    lineCount: 10,
                    callCount: 0,
                    frame: frameA,
                    accentColor: sourceHover?.accentColor ?? .systemBlue,
                    symbols: []
                ),
                MapLabelsOverlay.FileInput(
                    index: 1,
                    path: "tests/alpha.ts",
                    fileName: "alpha.ts",
                    directory: "tests",
                    lineCount: 10,
                    callCount: 0,
                    frame: frameC,
                    accentColor: testHover?.accentColor ?? .systemPurple,
                    symbols: []
                ),
            ]
        )
        let midRect = CGRect(x: -1000, y: -1000, width: 3500, height: 2000)
        spacedOverlay.update(visibleDirIndices: [], visibleFileIndices: [0, 1], visibleRect: midRect, center: CGPoint(x: 650, y: -150), scale: 0.14, viewport: viewport, graph: false)
        #expect(spacedOverlay.lastActiveFileCount == 2)

        spacedOverlay.update(visibleDirIndices: [], visibleFileIndices: [0, 1], visibleRect: midRect, center: CGPoint(x: 1100, y: -150), scale: 0.30, viewport: viewport, graph: false)
        #expect(spacedOverlay.lastActiveStickyCount == 1)
    }
}
