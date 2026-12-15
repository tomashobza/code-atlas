import AppKit
import Testing
@testable import Atlas

@Suite("Controls Panel & Layer Filter Tests")
struct ControlsPanelTests {
    private func makeLayeredIndex() -> AtlasIndex {
        AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/app.ts",
                    lines: [
                        "export function runApp() {",
                        "  return helper();",
                        "}",
                        "export function helper() {",
                        "  return 1;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/app.ts::runApp", name: "runApp", kind: "function", startLine: 1, endLine: 3),
                        AtlasSymbol(id: "src/app.ts::helper", name: "helper", kind: "function", startLine: 4, endLine: 6),
                    ]
                ),
                AtlasFile(
                    path: "src/app.test.ts",
                    lines: [
                        "export function testRunApp() {",
                        "  return runApp();",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/app.test.ts::testRunApp", name: "testRunApp", kind: "function", startLine: 1, endLine: 3),
                    ]
                ),
                AtlasFile(
                    path: "src/__fixtures__/sample.ts",
                    lines: [
                        "export const sampleData = { ok: true };",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/__fixtures__/sample.ts::sampleData", name: "sampleData", kind: "const", startLine: 1, endLine: 1),
                    ]
                ),
                AtlasFile(
                    path: "src/Button.stories.tsx",
                    lines: [
                        "export function PrimaryStory() {",
                        "  return runApp();",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/Button.stories.tsx::PrimaryStory", name: "PrimaryStory", kind: "function", startLine: 1, endLine: 3),
                    ]
                ),
            ],
            calls: [
                AtlasCall(from: "src/app.ts::runApp", to: "src/app.ts::helper", file: "src/app.ts", line: 2, column: 9, endColumn: 15),
                AtlasCall(from: "src/app.test.ts::testRunApp", to: "src/app.ts::runApp", file: "src/app.test.ts", line: 2, column: 9, endColumn: 15),
                AtlasCall(from: "src/Button.stories.tsx::PrimaryStory", to: "src/app.ts::runApp", file: "src/Button.stories.tsx", line: 2, column: 9, endColumn: 15),
            ]
        )
    }

    private func makeLaidOutViewer(index: AtlasIndex) -> Viewer {
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()
        return viewer
    }

    @Test("Controls panel starts collapsed, shows accurate layer counts, and expands/collapses cleanly")
    @MainActor
    func controlsPanelExpandCollapseAndCounts() {
        let viewer = makeLaidOutViewer(index: makeLayeredIndex())
        let panel = viewer.controlsPanelView

        // Defaults: all layers visible, panel collapsed, empty state hidden
        #expect(viewer.currentHiddenLayers.isEmpty)
        #expect(viewer.visibleFileCount == 4)
        #expect(!viewer.isControlsPanelExpanded)
        #expect(!panel.isDrawerVisible)
        #expect(!viewer.isShowingEmptyFilterState)

        for layer in ControlsPanelView.orderedLayers {
            let checkbox = panel.toggleButton(for: layer)
            #expect(checkbox != nil)
            #expect(checkbox?.state == .on)
            #expect(panel.countText(for: layer) == "1")
            let label = checkbox?.accessibilityLabel() ?? ""
            #expect(!label.isEmpty)
        }

        let collapsedHeight = panel.fittingSize.height
        panel.disclosureButton.performClick(nil)
        viewer.layoutSubtreeIfNeeded()

        #expect(viewer.isControlsPanelExpanded)
        #expect(panel.isDrawerVisible)
        #expect(panel.fittingSize.height > collapsedHeight)

        panel.disclosureButton.performClick(nil)
        viewer.layoutSubtreeIfNeeded()

        #expect(!viewer.isControlsPanelExpanded)
        #expect(!panel.isDrawerVisible)
        #expect(panel.fittingSize.height == collapsedHeight)
    }

    @Test("Toggling layer checkboxes filters files, fits after repack, and restores cleanly")
    @MainActor
    func toggleLayerFiltersRepacksAndRestores() {
        let index = makeLayeredIndex()
        let viewer = makeLaidOutViewer(index: index)
        let panel = viewer.controlsPanelView
        panel.setExpanded(true)

        let testsCheckbox = panel.toggleButton(for: .tests)!
        testsCheckbox.performClick(nil)
        viewer.flushPendingFilterRebuild()

        #expect(viewer.currentHiddenLayers == [.tests])
        #expect(viewer.visibleFileCount == 3)
        #expect(testsCheckbox.state == .off)

        // Verify camera was explicitly fitted to the repacked filtered scene
        let expectedFilteredScene = AtlasScene(index: index.filtered(hiding: [.tests]))
        let (expectedCenter, expectedScale) = expectedFilteredScene.initialCamera(graphSymbol: nil, viewport: viewer.bounds.size)
        #expect(abs(viewer.currentCenter.x - expectedCenter.x) < 0.5)
        #expect(abs(viewer.currentCenter.y - expectedCenter.y) < 0.5)
        #expect(abs(viewer.currentScale - expectedScale) < 1e-4)

        // Restore via checkbox click
        testsCheckbox.performClick(nil)
        viewer.flushPendingFilterRebuild()

        #expect(viewer.currentHiddenLayers.isEmpty)
        #expect(viewer.visibleFileCount == 4)
        #expect(testsCheckbox.state == .on)
    }

    @Test("Filter rebuild clears jump history, hover, and exits invalid symbol focus")
    @MainActor
    func filterRebuildClearsHistoryHoverAndInvalidFocus() {
        let viewer = makeLaidOutViewer(index: makeLayeredIndex())

        // Focus a symbol defined in a test file so jump history is populated
        viewer.openSymbolGraph(for: "src/app.test.ts::testRunApp")
        #expect(viewer.focusedGraphSymbol == "src/app.test.ts::testRunApp")
        #expect(viewer.canJumpBack)

        // Hide tests layer -> focused test symbol becomes invalid
        viewer.setLayer(.tests, visible: false)
        viewer.flushPendingFilterRebuild()

        #expect(viewer.focusedGraphSymbol == nil)
        #expect(!viewer.canJumpBack)
        #expect(!viewer.canJumpForward)
        #expect(viewer.currentHoverInfo == nil)
        #expect(viewer.visibleFileCount == 3)
    }

    @Test("Hiding all layers shows meaningful empty state and Show All Layers restores the map")
    @MainActor
    func allHiddenShowsEmptyStateAndShowAllRestores() {
        let viewer = makeLaidOutViewer(index: makeLayeredIndex())
        let panel = viewer.controlsPanelView
        panel.setExpanded(true)

        for layer in ControlsPanelView.orderedLayers {
            panel.toggleButton(for: layer)?.performClick(nil)
        }
        viewer.flushPendingFilterRebuild()

        #expect(viewer.visibleFileCount == 0)
        #expect(viewer.isShowingEmptyFilterState)
        #expect(!viewer.emptyFilterStateView.isHidden)

        // Restore using the empty state CTA button
        viewer.emptyFilterStateView.showAllButton.performClick(nil)
        viewer.flushPendingFilterRebuild()

        #expect(viewer.currentHiddenLayers.isEmpty)
        #expect(viewer.visibleFileCount == 4)
        #expect(!viewer.isShowingEmptyFilterState)
        for layer in ControlsPanelView.orderedLayers {
            #expect(panel.toggleButton(for: layer)?.state == .on)
        }
    }

    @Test("Rapid layer toggles coalesce cleanly to the final filter selection")
    @MainActor
    func rapidLayerTogglesCoalesceToFinalSelection() {
        let viewer = makeLaidOutViewer(index: makeLayeredIndex())

        viewer.setLayer(.tests, visible: false)
        viewer.setLayer(.fixtures, visible: false)
        viewer.setLayer(.stories, visible: false)
        viewer.setLayer(.fixtures, visible: true)
        viewer.flushPendingFilterRebuild()

        #expect(viewer.currentHiddenLayers == [.tests, .stories])
        #expect(viewer.visibleFileCount == 2)
        #expect(!viewer.isBusyRebuildingFilter)
    }
}
