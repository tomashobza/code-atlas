# Code Atlas

A read-only spatial viewer for TypeScript and JavaScript on macOS. Oxc parses source locally; the native AppKit viewer draws an orthographic plane with SceneKit's Metal backend. Nothing from the indexed repository is executed.

## Try it

Requires a Metal-capable Mac, Swift 6 tools, npm and Node 22.12+ (or 20.19.x). From this directory:

```sh
./atlas ../workflows/packages/cache
```

Pass any repository or subdirectory. The launcher installs the pinned parser dependencies on first use, takes a snapshot, then opens the viewer. Start with one package: fitting a monorepo puts a lot of files on one screen. Relaunch to pick up edits.

- **Explore:** two-finger scroll to pan, pinch to zoom around the pointer. Code stays on the plane: colored strokes crossfade into glyphs. Directory, file and declaration labels stay screen-sized, and a breadcrumb identifies the current function. Click a highlighted call site to follow it.
- **Return:** `Ctrl-O` / `Ctrl-I` navigate backward / forward, restoring the previous view and zoom. The HUD buttons work too.
- **Follow structure:** click a symbol for its direct callers and callees. Click a graph node to read its source, or press `Esc` to leave the neighborhood. `0` fits the current map; `1` sets reading scale.

Edges are *statically resolved call sites*, not runtime traces. Local calls and many relative imports resolve; dynamic dispatch, TS path aliases, most instance receivers and top-level calls do not. Unparseable files, dependencies, generated directories and declarations are skipped. The current glyph atlas targets printable ASCII; lines past the map's 96-column budget and non-ASCII glyphs are not faithfully displayed. Use the source file for exact text.

## Check it

```sh
npm ci --prefix indexer
npm test --prefix indexer
swift build -c release
swift test   # Xcode toolchain
# Command Line Tools only:
swift test -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
```
