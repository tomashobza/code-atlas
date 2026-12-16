# Code Atlas

A read-only spatial viewer for TypeScript and JavaScript on macOS. Oxc parses source locally; the native AppKit viewer draws an orthographic plane with SceneKit's Metal backend. Nothing from the indexed repository is executed.

## Try it

Requires a Metal-capable Mac, Swift 6 tools, npm and Node 22.12+ (or 20.19.x). From this directory:

```sh
./atlas /path/to/typescript-repo
```

To review a branch, add the ref it will merge into:

```sh
./atlas /path/to/typescript-repo --diff origin/main
```

That shows only what changed since the merge base, as an inline diff: added lines green, removed lines red above the lines that replaced them, and a `// ... N unchanged lines` fold where code was left out. A short changed function is shown whole; a long one keeps 12 lines around each change. Uncommitted and untracked files count as changes. Add `--all` to keep the whole repository, unfolded, with the diff marked in it. Deleted files and non-TS/JS files are not shown.

In a diff, press `N` / `P` to walk the change one block at a time. The order is fixed: product code before tests, and a function before the functions that call it. The panel shows where you are (`3 / 41`), the block's added and removed lines, and how many uses it has outside the change. Up to 8 of those unchanged users per changed block are shown too, tinted blue, so clicking a changed function shows who depends on it. The same input always gives the same order and the same index, byte for byte.

Press `M` for the review map: every step as a block of its changed code, laid out so a block sits to the right of what it calls, with an arrow from each block to the blocks that call it. Reading order runs left to right. Changes with no calls to or from other changes sit underneath, grouped by file. Click a block to go to that step; the step you are on is outlined and visited steps are tagged `seen`. Under the step counter the panel says why the step is where it is, for example `calls leaf (1); used by top (3)`. Edits outside any function count as one step per file. Only exactly resolved calls order the review; name matches never do.

Pass any repository or subdirectory. The launcher installs the pinned parser dependencies on first use, takes a snapshot, then opens the viewer. Start with one package: fitting a monorepo puts a lot of files on one screen. Relaunch to pick up edits.

- **Explore:** two-finger scroll to pan, pinch to zoom around the pointer. Code stays on the plane: colored strokes crossfade into glyphs. Directory, file and declaration labels stay screen-sized, and a breadcrumb identifies the current function. Folder tabs carry a folder icon and file count; individual files are sheets. Hover to see what the pointer is over and what clicking it will do.
- **Return:** `Ctrl-O` / `Ctrl-I` navigate backward / forward, restoring the previous view and zoom. The HUD buttons work too.
- **Layers and controls:** press `?` or click the sliders to expand the panel. Toggle source, tests, fixtures, or stories. Tests have a violet accent and a `TEST` badge. Hiding a layer repacks the map and removes those files' references from focus.
- **Follow structure:** click a declaration or a resolved use to focus that symbol. Its declaration and up to 12 referring functions move into place (several uses inside one function share a block, each use highlighted), using the same syntax colors and semantic zoom as the map. The exact declaration and use lines are highlighted. The blocks fly from their place in the file while the rest of the map fades; `Esc` or `Ctrl-O` plays it backwards. Long blocks open as a context window around the use; press `E` over a block (or click the `▸ +N lines` tag in its header) to show it whole, `Shift-E` for all. Click a block to visit its source. macOS Reduce Motion replaces the movement with a dissolve. `0` fits the current map; `1` sets reading scale.

Edges are static references, not runtime traces. Reads, writes, calls, callbacks, top-level uses and many relative imports resolve. There is no type checker, so `receiver.member` on a receiver of unknown type is matched by member name when at most 8 classes declare that name; those sites are labelled `name match` and listed after exact references. Very common member names (`get`, `map`, `then`, ...), dynamic dispatch and TS path aliases are not resolved. Unparseable files, dependencies, generated directories and declarations are skipped. The current glyph atlas targets printable ASCII; lines past the map's 96-column budget and non-ASCII glyphs are not faithfully displayed. Use the source file for exact text.

## Request layout experiment

`ATLAS_FLOW=/absolute/path/to/route.json ./atlas <repo>` opens a hand-picked path through a full index. `1` lays it out in a row, `2` zigzags, `3` groups by worker (default). Click code to zoom, `E` to unfold, `F` to toggle. Cyan arrows cross RPC boundaries; violet marks scheduled work.

The route is an ordered JSON array, not an automatically discovered trace. Each entry selects a source span and highlights the outgoing operation (or the destination on the last hop):

```json
[{"file":"src/api.ts","worker":"api","name":"Api.create","via":"Entry","start":10,"end":30,"line":18}]
```

Use repository-relative paths and inclusive 1-based lines. `via` describes the incoming edge, e.g. `RPC` or `Scheduled`. Keep the route tied to the indexed revision: invalid spans are rejected but shifted lines can still be in bounds.

## Check it

```sh
npm ci --prefix indexer
npm test --prefix indexer
swift build -c release
swift test   # Xcode toolchain
# Command Line Tools only:
swift test -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
```
