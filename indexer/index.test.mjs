import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { indexDirectory } from "./index.mjs";

const INDEXER_PATH = fileURLToPath(new URL("./index.mjs", import.meta.url));

function makeFixture(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "code-atlas-test-"));
  for (const [relPath, content] of Object.entries(files)) {
    const full = path.join(dir, relPath);
    fs.mkdirSync(path.dirname(full), { recursive: true });
    fs.writeFileSync(full, content, "utf8");
  }
  return {
    dir,
    cleanup() {
      fs.rmSync(dir, { recursive: true, force: true });
    },
  };
}

test("CLI outputs valid AtlasIndex JSON matching Model.swift schema", (t) => {
  const fix = makeFixture({
    "src/a.ts": "export function helper() {\n  return 1;\n}\n",
    "src/b.ts":
      'import { helper as h } from "./a.js";\nexport function run() {\n  return h();\n}\n',
  });
  t.after(() => fix.cleanup());

  const stdout = execFileSync(process.execPath, [INDEXER_PATH, fix.dir], {
    encoding: "utf8",
  });
  const data = JSON.parse(stdout);

  assert.deepEqual(Object.keys(data).sort(), ["calls", "files"]);
  assert.equal(data.files.length, 2);

  for (const f of data.files) {
    assert.deepEqual(Object.keys(f).sort(), ["lines", "path", "symbols"]);
    assert.equal(typeof f.path, "string");
    assert.ok(Array.isArray(f.lines));
    for (const s of f.symbols) {
      assert.deepEqual(Object.keys(s).sort(), [
        "endLine",
        "id",
        "kind",
        "name",
        "startLine",
      ]);
      assert.equal(typeof s.id, "string");
      assert.equal(typeof s.name, "string");
      assert.equal(typeof s.kind, "string");
      assert.equal(typeof s.startLine, "number");
      assert.equal(typeof s.endLine, "number");
      assert.ok(s.startLine >= 1 && s.endLine >= s.startLine);
    }
  }

  assert.equal(data.calls.length, 1);
  assert.deepEqual(data.calls[0], {
    from: "src/b.ts#run",
    to: "src/a.ts#helper",
    file: "src/b.ts",
    line: 3,
    column: 9,
    endColumn: 10,
  });
});

test("lines are 1-based inclusive and columns are UTF-16 0-based end-exclusive", (t) => {
  // Line 1: const prefix = "😀é";
  // Line 2: function target() { return 1; }
  // Line 3: function caller() { const x = "😀é"; target(); }
  // On line 3:
  // 'function caller() { const x = "' -> 31 UTF-16 units
  // '😀' -> 2 UTF-16 units (surrogate pair)
  // 'é' -> 1 UTF-16 unit
  // '"; ' -> 3 UTF-16 units
  // total before 'target' = 37; 'target' length = 6 -> [37, 43)
  const line3 = 'function caller() { const x = "😀é"; target(); }';
  const expectedCol = line3.indexOf("target");
  const expectedEndCol = expectedCol + "target".length;

  const fix = makeFixture({
    "utf16.ts": [
      'const prefix = "😀é";',
      "function target() {\r\n  return 1;\r\n}",
      line3,
    ].join("\r\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  assert.equal(idx.files.length, 1);
  const file = idx.files[0];

  // Lines have \r stripped
  assert.ok(file.lines.every((l) => !l.includes("\r")));

  const targetSym = file.symbols.find((s) => s.name === "target");
  assert.deepEqual(targetSym, {
    id: "utf16.ts#target",
    name: "target",
    kind: "function",
    startLine: 2,
    endLine: 4,
  });

  const callerSym = file.symbols.find((s) => s.name === "caller");
  assert.deepEqual(callerSym, {
    id: "utf16.ts#caller",
    name: "caller",
    kind: "function",
    startLine: 5,
    endLine: 5,
  });

  assert.deepEqual(idx.calls, [
    {
      from: "utf16.ts#caller",
      to: "utf16.ts#target",
      file: "utf16.ts",
      line: 5,
      column: expectedCol,
      endColumn: expectedEndCol,
    },
  ]);

  assert.equal(
    file.lines[idx.calls[0].line - 1].slice(
      idx.calls[0].column,
      idx.calls[0].endColumn
    ),
    "target"
  );
});

test("resolves named imports, aliases, defaults, namespaces, barrel re-exports, and directory index", (t) => {
  const fix = makeFixture({
    "lib/math.ts": [
      "export function add(a: number, b: number) { return a + b; }",
      "export const mul = (a: number, b: number) => a * b;",
      "export default function sub(a: number, b: number) { return a - b; }",
    ].join("\n"),
    "lib/anon.ts": "export default () => 42;\n",
    "lib/index.ts": [
      'export { add as sum, default as minus } from "./math";',
      'export * from "./math";',
    ].join("\n"),
    "app.ts": [
      'import subFn, { sum as total, mul } from "./lib";',
      'import anon from "./lib/anon.js";',
      'import * as ns from "./lib/math";',
      "function main() {",
      "  total(1, 2);",
      "  mul(2, 3);",
      "  anon();",
      "  ns.add(4, 5);",
      "  subFn(5, 1);", // ./lib has no default export (export * excludes default)
      "}",
    ].join("\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  const edges = idx.calls.map((c) => `${c.from} -> ${c.to} @${c.line}:${c.column}-${c.endColumn}`);

  assert.deepEqual(edges, [
    "app.ts#main -> lib/math.ts#add @5:2-7",
    "app.ts#main -> lib/math.ts#mul @6:2-5",
    "app.ts#main -> lib/anon.ts#default @7:2-6",
    "app.ts#main -> lib/math.ts#add @8:5-8",
  ]);
});

test("resolves class methods, this calls, static calls, and new expressions conservatively", (t) => {
  const fix = makeFixture({
    "svc.ts": [
      "export class Svc {",
      "  static create() { return new Svc(); }",
      "  static boot() { return this.create(); }",
      "  run() {",
      "    this.helper();",
      "    const arrow = () => this.helper();",
      "    const rebound = function() { this.helper(); };",
      "    arrow();",
      "    rebound();",
      "  }",
      "  helper = () => {",
      "    Svc.create();",
      "  };",
      "}",
    ].join("\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  const edges = idx.calls.map((c) => `${c.from} -> ${c.to} @L${c.line}`);

  assert.deepEqual(edges, [
    "svc.ts#Svc.create -> svc.ts#Svc @L2",
    "svc.ts#Svc.boot -> svc.ts#Svc.create @L3",
    "svc.ts#Svc.run -> svc.ts#Svc.helper @L5",
    "svc.ts#Svc.run.arrow -> svc.ts#Svc.helper @L6",
    // Note: rebound's this.helper() is NOT linked because regular function rebinds `this`
    "svc.ts#Svc.run -> svc.ts#Svc.run.arrow @L8",
    "svc.ts#Svc.run -> svc.ts#Svc.run.rebound @L9",
    "svc.ts#Svc.helper -> svc.ts#Svc.create @L12",
  ]);
});

test("conservative: respects shadowing, ignores unknown receivers, external packages, and ambiguous star re-exports", (t) => {
  const fix = makeFixture({
    "a.ts": "export function dup() {}\nexport function target() {}\n",
    "b.ts": "export function dup() {}\n",
    "barrel.ts": 'export * from "./a";\nexport * from "./b";\n',
    "cycle1.ts": 'export { x } from "./cycle2";\n',
    "cycle2.ts": 'export { x } from "./cycle1";\n',
    "main.ts": [
      'import { target } from "./a";',
      'import { dup } from "./barrel";',
      'import { x } from "./cycle1";',
      'import { ext } from "some-external-pkg";',
      "function testShadow(target: () => void, obj: any) {",
      "  target();",
      "  obj.target();",
      "  dup();",
      "  x();",
      "  ext();",
      "}",
      "function testLocalShadow() {",
      "  const target = () => 1;",
      "  target();",
      "}",
      "function testUnshadowed() {",
      "  target();",
      "}",
    ].join("\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  const edges = idx.calls.map((c) => `${c.from} -> ${c.to}`);

  assert.deepEqual(edges, [
    "main.ts#testLocalShadow -> main.ts#testLocalShadow.target",
    "main.ts#testUnshadowed -> a.ts#target",
  ]);
});

test("skips deps, generated/minified/declaration files, hidden dirs, and syntax-error files", (t) => {
  const fix = makeFixture({
    "src/ok.ts": "export function ok() {}\n",
    "src/types.d.ts": "export declare function ok(): void;\n",
    "src/app.min.js": "function minFn(){}\n",
    "src/app.bundle.js": "function bundleFn(){}\n",
    "src/api.generated.ts": "export function genFn() {}\n",
    "src/broken.ts": "export function broken( { {\n",
    "node_modules/pkg/index.js": "export function depFn() {}\n",
    "dist/ok.js": "export function ok() {}\n",
    "build/ok.js": "export function ok() {}\n",
    "generated/ok.ts": "export function ok() {}\n",
    "__generated__/ok.ts": "export function ok() {}\n",
    ".git/hooks/pre.js": "function hook() {}\n",
    ".next/server.js": "function nextFn() {}\n",
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  assert.deepEqual(
    idx.files.map((f) => f.path),
    ["src/ok.ts"]
  );
  assert.deepEqual(idx.calls, []);
});
