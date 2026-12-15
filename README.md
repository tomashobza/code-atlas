# Code Atlas

A read-only spatial viewer for TypeScript and JavaScript on macOS. Oxc parses source locally; the native AppKit viewer draws an orthographic plane with SceneKit's Metal backend. Nothing from the indexed repository is executed.

## Try it

Requires a Metal-capable Mac, Swift 6 tools, npm and Node 22.12+ (or 20.19.x). From this directory:

```sh
./atlas /path/to/typescript-repo
```

Pass any repository or subdirectory. The launcher installs the pinned parser dependencies on first use, takes a snapshot, then opens the viewer. Start with one package: fitting a monorepo puts a lot of files on one screen. Relaunch to pick up edits.

- **Explore:** two-finger scroll to pan, pinch to zoom around the pointer. Code stays on the plane: colored strokes crossfade into glyphs. Directory, file and declaration labels stay screen-sized, and a breadcrumb identifies the current function. Folder tabs carry a folder icon and file count; individual files are sheets. Hover to see what the pointer is over and what clicking it will do.
- **Return:** `Ctrl-O` / `Ctrl-I` navigate backward / forward, restoring the previous view and zoom. The HUD buttons work too.
- **Layers and controls:** press `?` or click the sliders to expand the panel. Toggle source, tests, fixtures, or stories. Tests have a violet accent and a `TEST` badge. Hiding a layer repacks the map and removes those files' references from focus.
- **Follow structure:** click a declaration or a resolved use to focus that symbol. Its whole declaration and up to 12 whole referring functions move into place (several uses inside one function share a block, each use highlighted), using the same syntax colors and semantic zoom as the map. The exact declaration and use lines are highlighted. The blocks fly from their place in the file while the rest of the map fades; `Esc` or `Ctrl-O` plays it backwards. Click a block to visit its source. macOS Reduce Motion replaces the movement with a dissolve. `0` fits the current map; `1` sets reading scale.

Edges are static references, not runtime traces. Reads, writes, calls, callbacks, top-level uses and many relative imports resolve. There is no type checker, so `receiver.member` on a receiver of unknown type is matched by member name when at most 8 classes declare that name; those sites are labelled `name match` and listed after exact references. Very common member names (`get`, `map`, `then`, ...), dynamic dispatch and TS path aliases are not resolved. Unparseable files, dependencies, generated directories and declarations are skipped. The current glyph atlas targets printable ASCII; lines past the map's 96-column budget and non-ASCII glyphs are not faithfully displayed. Use the source file for exact text.

## Check it

```sh
npm ci --prefix indexer
npm test --prefix indexer
swift build -c release
swift test   # Xcode toolchain
# Command Line Tools only:
swift test -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
```
