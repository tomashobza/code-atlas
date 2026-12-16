import AppKit
import Metal

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("Usage: Atlas <index.json> (or use ./atlas <repository>)") }
let index: AtlasIndex
do {
    index = try JSONDecoder().decode(AtlasIndex.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
} catch { fail("Cannot read index: \(error.localizedDescription)") }
guard !index.files.isEmpty else { fail("No parseable source files found.") }
guard MTLCreateSystemDefaultDevice() != nil else { fail("A Metal device is required.") }
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
let menu = NSMenu()
let item = menu.addItem(withTitle: "Code Atlas", action: nil, keyEquivalent: "")
item.submenu = NSMenu()
item.submenu?.addItem(withTitle: "Quit Code Atlas", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
app.mainMenu = menu
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
let isDiff = index.files.contains { $0.diff != nil }
window.title = isDiff
    ? "Code Atlas · diff · \(index.files.count) changed files"
    : "Code Atlas · \(index.files.count) files · \(index.calls.count) call sites"
window.contentMinSize = NSSize(width: 580, height: 360)
let viewer = Viewer(index: index)
window.contentView = viewer
window.isReleasedWhenClosed = false
window.center()
window.makeKeyAndOrderFront(nil)
if Viewer.isFlowEnabled && !isDiff {
    viewer.layoutSubtreeIfNeeded()
    viewer.toggleFlow()
}
app.activate(ignoringOtherApps: true)
app.run()
