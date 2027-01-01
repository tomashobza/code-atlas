# Code Atlas

A read-only spatial viewer for TypeScript, JavaScript, Python, Go, Rust, Java, Swift, Kotlin, Bash, SQL, and C/C++ on Linux and macOS. Oxc parses JavaScript and TypeScript locally. Tree-sitter parses Python, Java, Rust, Swift, Kotlin, Bash, SQL, and C/C++ in Node.js without requiring their language toolchains. Go indexing uses the installed Go toolchain and its standard-library parser and type checker. Atlas reads Go source and uses local module information to resolve calls. It checks files for the default build context and skips Go indexing if the Go toolchain is unavailable. The Linux viewer uses Rust and wgpu, and the macOS viewer uses Swift and Metal. Nothing from the indexed repository is executed.

Rust indexing maps declarations and direct calls from source. See the [language indexing evaluation plan](LANGUAGE_INDEXING_EVAL.md) for how to compare adapters and qualify support for new languages.

Kotlin indexes declarations and direct local calls. Bash links functions within a script and through recognizable local `source` paths. SQL links declarations of tables and views to statements that use them. C/C++ indexes declarations and links quoted includes to local headers. These adapters read source without running shell scripts, SQL statements, or project builds.

## Linux

Use Node.js 20.19.x or 22.12+, a Wayland or X11 desktop, and a Vulkan or OpenGL driver. Diff review also requires Git. The viewer prints the selected GPU and backend at startup. To try OpenGL explicitly, run `WGPU_BACKEND=gl ./atlas /path/to/repo`.

### Run a packaged build

Extract the archive for your architecture and keep its directory together. The archive includes the compiled viewer, indexer and native parser. It uses the system Node.js runtime and graphics libraries. For example, on x86-64, from the directory containing the archive and checksum, run

```sh
sha256sum -c code-atlas-linux-x86_64.tar.gz.sha256
tar -xzf code-atlas-linux-x86_64.tar.gz
cd code-atlas-linux-x86_64
./atlas /path/to/repo
```

### Run from source

Install Rust 1.87+ with Cargo, npm and the build tools for your distribution. Run `./atlas /path/to/repo` from the checkout. The first launch installs the parser dependencies and builds the viewer.

To build an archive and SHA-256 checksum in `dist/`, run `./tools/package-linux` from the checkout. The binary and native parser target the build host's architecture and libc. Build locally if your distribution has an older libc.

### Controls

The Linux viewer displays the map and inline diff colors. Drag to pan and use the mouse wheel to zoom around the pointer. Hold Shift while scrolling to move vertically at the current zoom. On Wayland, continuous touchpad scrolling pans, Ctrl+scroll zooms, and pinch zoom works when the compositor provides pointer gestures. X11 can report touchpad scrolling as wheel input.

Click a file to zoom in. Click a declaration or resolved reference to open its symbol graph. Hover over a code block and press E to expand or collapse it, or use Shift+E for all blocks. Click a block to visit its source. Escape returns from the graph to the map.

Use Ctrl+O and Ctrl+I for back and forward, 0 to fit the view, 1 for reading scale, and + or - to zoom. Hover over a folder, file, symbol, reference or graph block to inspect it. Press `?` or click the top-left toolbar’s `?` button to toggle the controls. Hide or show Source, Tests, Fixtures and Stories to update both the map and symbol graphs. For a Git diff, run `./atlas /path/to/repo --diff main`. Press `N` or `P` to step through changes, `M` for the review map, and `R` for [reading mode](#reading-a-change).

## Try it on macOS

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

- **Explore:** two-finger scroll to pan, hold Shift while scrolling to move vertically at the current zoom, and pinch to zoom around the pointer. Code stays on the plane: colored strokes crossfade into glyphs. Directory, file and declaration labels stay screen-sized, and a breadcrumb identifies the current function. Folder tabs carry a folder icon and file count; individual files are sheets. Hover to see what the pointer is over and what clicking it will do.
- **Return:** `Ctrl-O` / `Ctrl-I` navigate backward / forward, restoring the previous view and zoom. The HUD buttons work too.
- **Layers and controls:** press `?` or click the sliders to expand the panel. Toggle source, tests, fixtures, or stories. Tests have a violet accent and a `TEST` badge. Hiding a layer repacks the map and removes those files' references from focus.
- **Follow structure:** click a declaration or a resolved use to focus that symbol. Its declaration and up to 12 referring functions move into place (several uses inside one function share a block, each use highlighted), using the same syntax colors and semantic zoom as the map. The exact declaration and use lines are highlighted. The blocks fly from their place in the file while the rest of the map fades; `Esc` or `Ctrl-O` plays it backwards. Long blocks open as a context window around the use; press `E` over a block (or click the `▸ +N lines` tag in its header) to show it whole, `Shift-E` for all. Click a block to visit its source. macOS Reduce Motion replaces the movement with a dissolve. `0` fits the current map; `1` sets reading scale.

Edges are static references, not runtime traces. Reads, writes, calls, callbacks, top-level uses and many relative imports resolve. There is no type checker, so `receiver.member` on a receiver of unknown type is matched by member name when at most 8 classes declare that name; those sites are labelled `name match` and listed after exact references. Very common member names (`get`, `map`, `then`, ...), dynamic dispatch and TS path aliases are not resolved. Unparseable files, dependencies, generated directories and declarations are skipped. The current glyph atlas targets printable ASCII; lines past the map's 96-column budget and non-ASCII glyphs are not faithfully displayed. Use the source file for exact text.

## Quick Finder

Use `Ctrl+F` or the toolbar finder button for files and folders or `Ctrl+Shift+F` for symbols only. On macOS, `Cmd+F` and `Cmd+Shift+F` also work. For equally strong text matches, the finder uses the indexer’s navigation priority, then the number of resolved references. Functions and methods rank above parameters. Type a file name, path, or symbol name such as `Queue.enqueue`. The document icon marks files, and braces mark symbols. Use the arrow keys to select a result, Enter to jump, and Escape to close the picker. A folder result fits its visible files and subfolders in the viewport. A file result zooms to its sheet, and a symbol result opens its graph. `Ctrl+O` returns to the previous view.

The finder searches the loaded snapshot and respects Source, Tests, Fixtures, and Stories visibility. Launch with `--diff <ref> --all` to search the full indexed tree during a review.

## Reading a change

In a diff, press `R` on a changed function (or before stepping to start with the first function). The middle shows the enclosing code with the diff. Look left for callers and state assignments; right for implementations and direct `return this.method()` helpers. Click to zoom, `E` to unfold, `G` over another changed block or double-click to read it, `Ctrl-O` to return. `N`/`P` move between functions in this mode, skipping loose edits. Exit with `R` or `Esc` to review all steps. To start at a particular title:

```sh
ATLAS_READ=Queue.enqueue ./atlas ../project --diff main
```

This is selected static evidence, not a runtime trace. The indexer prioritizes changed uses, shows up to three callers, five state snippets and six uses, and follows simple private-field getters to assignments. It cannot reliably follow dynamic receivers, arbitrary object mutations or RPCs. A missing arrow doesn't imply no dependency. Surrounding snippets are bounded; their headers point back to the source.

## Request layout experiment

Try the included route through the indexer's file discovery code on Linux or macOS.

```sh
ATLAS_FLOW="$PWD/tools/indexer-flow.json" ./atlas ./indexer
```

`ATLAS_FLOW=/absolute/path/to/route.json ./atlas <repo>` opens a hand-picked path through a full index. `1` lays it out in a row, `2` zigzags, `3` groups by worker (default). Click code to zoom, `E` to unfold, `F` to toggle. Cyan arrows cross RPC boundaries; violet marks scheduled work.

The route is an ordered JSON array, not an automatically discovered trace. Each entry selects a source span and highlights the outgoing operation (or the destination on the last hop):

```json
[{"file":"src/api.ts","worker":"api","name":"Api.create","via":"Entry","start":10,"end":30,"line":18}]
```

Use repository-relative paths and inclusive 1-based lines. `via` describes the incoming edge, e.g. `RPC` or `Scheduled`. Keep the route tied to the indexed revision: invalid spans are rejected but shifted lines can still be in bounds.

## Linux checks

From the checkout, run the following with a working graphics driver. The package smoke test uses Xvfb, xauth, xdotool and ImageMagick to exercise the extracted app in an isolated X11 session.

```sh
npm ci --prefix indexer
npm test --prefix indexer
cargo fmt --manifest-path viewer/Cargo.toml -- --check
cargo clippy --locked --manifest-path viewer/Cargo.toml --all-targets -- -D warnings
cargo test --locked --release --manifest-path viewer/Cargo.toml -- --include-ignored
./tools/package-linux
./tools/test-linux-package
```

## macOS checks

```sh
npm ci --prefix indexer
npm test --prefix indexer
swift build -c release
swift test   # Xcode toolchain
# Command Line Tools only:
swift test -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
```
