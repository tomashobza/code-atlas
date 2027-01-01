import fs from "node:fs";
import path from "node:path";
import { applyDiff } from "./diff.mjs";
import { bashAdapter } from "./languages/bash/adapter.mjs";
import { cAdapter } from "./languages/c/adapter.mjs";
import { goAdapter } from "./languages/go/adapter.mjs";
import { javaAdapter } from "./languages/java/adapter.mjs";
import { javascriptAdapter } from "./languages/javascript/adapter.mjs";
import { kotlinAdapter } from "./languages/kotlin/adapter.mjs";
import { pythonAdapter } from "./languages/python/adapter.mjs";
import { rustAdapter } from "./languages/rust/adapter.mjs";
import { sqlAdapter } from "./languages/sql/adapter.mjs";
import { swiftAdapter } from "./languages/swift/adapter.mjs";

export { readDiff } from "./diff.mjs";

const byPath = (a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0);

/** Each adapter indexes a batch of relative paths and returns { files, calls, refs }. */
const adapters = [
  javascriptAdapter,
  pythonAdapter,
  goAdapter,
  rustAdapter,
  javaAdapter,
  swiftAdapter,
  sqlAdapter,
  kotlinAdapter,
  cAdapter,
  bashAdapter,
];
const adapterByExtension = new Map(
  adapters.flatMap((adapter) => adapter.extensions.map((ext) => [ext, adapter]))
);

// Lower tiers sort first. Adapters can supply a more precise navigationKind
// when their display kind covers several kinds of declarations.
const navigationTiers = new Map([
  ["function", 1], ["method", 1], ["class", 1], ["struct", 1], ["table", 1], ["view", 1],
  ["interface", 2], ["type", 2], ["enum", 2], ["module", 2],
  ["prototype", 3], ["property", 3], ["constant", 3], ["variable", 3],
  ["param", 4], ["file", 4],
]);

const SKIP_DIRS = new Set([
  "node_modules",
  "dist",
  "build",
  "out",
  "coverage",
  "vendor",
  "generated",
  "__generated__",
  "target",
  "__pycache__",
]);

const SKIP_FILE_RE =
  /(?:\.d\.[cm]?ts|\.min\.[cm]?js|\.bundle\.[cm]?js|\.chunk\.[cm]?js|\.generated\.[^.]+|\.gen\.[^.]+)$/i;

function isSkippedFile(name) {
  if (SKIP_FILE_RE.test(name)) {return true;}
  return !adapterByExtension.has(path.extname(name).toLowerCase());
}

function discoverFiles(rootDir) {
  const results = [];

  function walk(dir, relPrefix) {
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const name = entry.name;
      if (entry.isDirectory()) {
        if (name.startsWith(".") || SKIP_DIRS.has(name)) {continue;}
        walk(path.join(dir, name), relPrefix ? `${relPrefix}/${name}` : name);
      } else if (entry.isFile()) {
        if (isSkippedFile(name)) {continue;}
        results.push(relPrefix ? `${relPrefix}/${name}` : name);
      }
    }
  }

  walk(rootDir, "");
  results.sort((a, b) => a < b ? -1 : a > b ? 1 : 0);
  return results;
}

export function indexDirectory(rootDir, options = {}) {
  const absRoot = path.resolve(rootDir);
  const pathsByAdapter = new Map(adapters.map((adapter) => [adapter, []]));
  for (const relPath of discoverFiles(absRoot)) {
    pathsByAdapter.get(adapterByExtension.get(path.extname(relPath).toLowerCase())).push(relPath);
  }

  const index = { files: [], calls: [], refs: [] };
  for (const [adapter, relPaths] of pathsByAdapter) {
    if (!relPaths.length) {continue;}
    const result = adapter.index(absRoot, relPaths);
    for (const key of Object.keys(index)) {
      for (const item of result[key]) {index[key].push(item);}
    }
  }
  index.files.sort(byPath);
  for (const edges of [index.calls, index.refs]) {
    edges.sort((a, b) => byPath({ path: a.file }, { path: b.file }) ||
      a.line - b.line || a.column - b.column || a.endColumn - b.endColumn);
  }
  if (options.diffBase) {applyDiff(absRoot, index, options.diffBase, options.all === true);}
  for (const file of index.files) {
    for (const symbol of file.symbols) {
      symbol.navigationPriority ??= navigationTiers.get(symbol.navigationKind ?? symbol.kind) ?? 2;
      if (symbol.navigationKind !== undefined) {delete symbol.navigationKind;}
    }
  }
  return index;
}

function isMainModule() {
  if (!process.argv[1]) {return false;}
  try {
    return (
      fs.realpathSync(import.meta.filename) ===
      fs.realpathSync(path.resolve(process.argv[1]))
    );
  } catch {
    return false;
  }
}

if (isMainModule()) {
  const argv = process.argv.slice(2);
  const options = {};
  const diffAt = argv.indexOf("--diff");
  if (diffAt >= 0) {options.diffBase = argv.splice(diffAt, 2)[1];}
  const allAt = argv.indexOf("--all");
  if (allAt >= 0) {options.all = argv.splice(allAt, 1).length === 1;}
  const rootArg = argv[0];
  if (!rootArg || argv.length !== 1 || (diffAt >= 0 && !options.diffBase)) {
    process.stderr.write("Usage: node indexer/index.mjs <root> [--diff <base-ref> [--all]]\n");
    process.exit(1);
  }
  const absRoot = path.resolve(rootArg);
  let stat;
  try {
    stat = fs.statSync(absRoot);
  } catch {
    process.stderr.write(`Error: path does not exist: ${rootArg}\n`);
    process.exit(1);
  }
  if (!stat.isDirectory()) {
    process.stderr.write(`Error: path is not a directory: ${rootArg}\n`);
    process.exit(1);
  }

  let index;
  try {
    index = indexDirectory(absRoot, options);
  } catch (error) {
    if (!options.diffBase) {throw error;}
    process.stderr.write(`Error: cannot diff against ${options.diffBase}: ${String(error.stderr || error.message).trim()}\n`);
    process.exit(1);
  }
  process.stdout.write(JSON.stringify(index) + "\n");
}
