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

const functionWithLines = (name, body) => [`export function ${name}() {`, ...body, "}"];


const functionWithBody = (name, body) => [`export function ${name}() {`, `  ${body}`, "}"];


const filler = (name) => functionWithLines(name, Array.from({ length: 10 }, (_, i) => `  const ${name}${i} = ${i};`));

const makeReviewFixture = (v) => ({
  "src/a.ts": [`export const SETTING = ${v};`, "", "", "", "", "", ...functionWithBody("top", `return mid() + ${v};`), ...functionWithBody("mid", `return leaf() + ${v};`), ...functionWithBody("leaf", `return ${v};`)],
  "src/loop.ts": [...functionWithBody("ping", `return pong() + ${v};`), ...functionWithBody("pong", `return ping() + ${v};`)],
  "aaa/first.test.ts": ['import { top } from "../src/a";', ...functionWithBody("check", `return top() + ${v};`)],
});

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

  assert.deepEqual(Object.keys(data).sort(), ["calls", "files", "refs"]);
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
        "nameColumn",
        "nameEndColumn",
        "nameLine",
        "navigationPriority",
        "startLine",
      ]);
      assert.equal(typeof s.id, "string");
      assert.equal(typeof s.name, "string");
      assert.equal(typeof s.kind, "string");
      assert.equal(typeof s.startLine, "number");
      assert.equal(typeof s.endLine, "number");
      assert.equal(typeof s.nameLine, "number");
      assert.equal(typeof s.nameColumn, "number");
      assert.equal(typeof s.nameEndColumn, "number");
      assert.ok(s.startLine >= 1 && s.endLine >= s.startLine);
      assert.ok(s.nameLine >= s.startLine && s.nameLine <= s.endLine);
      assert.ok(s.nameEndColumn > s.nameColumn);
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

  // Refs include both the import specifier (top-level, from: null) and the call site
  assert.deepEqual(data.refs, [
    {
      from: null,
      to: "src/a.ts#helper",
      file: "src/b.ts",
      line: 1,
      column: 9,
      endColumn: 15,
    },
    {
      from: "src/b.ts#run",
      to: "src/a.ts#helper",
      file: "src/b.ts",
      line: 3,
      column: 9,
      endColumn: 10,
    },
  ]);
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
    navigationPriority: 1,
    startLine: 2,
    endLine: 4,
    nameLine: 2,
    nameColumn: 9,
    nameEndColumn: 15,
  });

  const callerSym = file.symbols.find((s) => s.name === "caller");
  assert.deepEqual(callerSym, {
    id: "utf16.ts#caller",
    name: "caller",
    kind: "function",
    navigationPriority: 1,
    startLine: 5,
    endLine: 5,
    nameLine: 5,
    nameColumn: 9,
    nameEndColumn: 15,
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
  assert.deepEqual(idx.refs, []);
});

test("exact name spans for variables, params, classes, types, interfaces, enums, methods, and properties; declarations excluded from refs", (t) => {
  const fix = makeFixture({
    "decls.ts": [
      "export type MyType = { a: number };",
      "export interface MyIface { b: string; }",
      "export enum Color { Red = 1, Blue }",
      "const count: number = 0;",
      "const { a, b: aliased = 1 } = { a: 1, b: 2 };",
      "export class Box {",
      "  #secret = 1;",
      "  static tag = 'box';",
      "  constructor(public size?: number) {}",
      "  getArea(scale: number = 1) { return (this.size ?? 0) * scale + this.#secret; }",
      "}",
      "export default () => 42;",
    ].join("\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  const file = idx.files[0];

  const byId = new Map(file.symbols.map((s) => [s.id, s]));
  const expectedKinds = {
    "decls.ts#MyType": ["type", "MyType"],
    "decls.ts#MyIface": ["interface", "MyIface"],
    "decls.ts#Color": ["enum", "Color"],
    "decls.ts#Color.Red": ["property", "Red"],
    "decls.ts#Color.Blue": ["property", "Blue"],
    "decls.ts#count": ["variable", "count"],
    "decls.ts#a": ["variable", "a"],
    "decls.ts#aliased": ["variable", "aliased"],
    "decls.ts#Box": ["class", "Box"],
    "decls.ts#Box.#secret": ["property", "#secret"],
    "decls.ts#Box.tag": ["property", "tag"],
    "decls.ts#Box.constructor": ["method", "constructor"],
    "decls.ts#Box.size": ["property", "size"],
    "decls.ts#Box.getArea": ["method", "getArea"],
    "decls.ts#Box.getArea.scale": ["param", "scale"],
  };

  for (const [id, [kind, token]] of Object.entries(expectedKinds)) {
    const sym = byId.get(id);
    assert.ok(sym, `missing symbol ${id}`);
    assert.equal(sym.kind, kind, `wrong kind for ${id}`);
    assert.equal(typeof sym.nameLine, "number");
    assert.equal(typeof sym.nameColumn, "number");
    assert.equal(typeof sym.nameEndColumn, "number");
    const slice = file.lines[sym.nameLine - 1].slice(
      sym.nameColumn,
      sym.nameEndColumn
    );
    assert.equal(slice, token, `name span mismatch for ${id}`);
  }

  // Anonymous default export has no name span
  const anon = byId.get("decls.ts#default");
  assert.ok(anon);
  assert.equal(anon.nameLine, undefined);
  assert.equal(anon.nameColumn, undefined);
  assert.equal(anon.nameEndColumn, undefined);

  // Declarations themselves must NEVER appear in refs
  for (const r of idx.refs) {
    const target = byId.get(r.to);
    assert.ok(target);
    const isDeclSpan =
      r.line === target.nameLine &&
      r.column === target.nameColumn &&
      r.endColumn === target.nameEndColumn;
    assert.equal(isDeclSpan, false, `declaration emitted as ref: ${JSON.stringify(r)}`);
  }

  // Verify this.size, scale, and this.#secret refs inside Box.getArea
  const getAreaRefs = idx.refs
    .filter((r) => r.from === "decls.ts#Box.getArea")
    .map((r) => `${r.to} @${r.line}:${file.lines[r.line - 1].slice(r.column, r.endColumn)}`);
  assert.deepEqual(getAreaRefs, [
    "decls.ts#Box.size @10:size",
    "decls.ts#Box.getArea.scale @10:scale",
    "decls.ts#Box.#secret @10:#secret",
  ]);
});

test("resolves reads, writes, destructuring writes, callbacks, shorthand objects, and top-level refs", (t) => {
  const fix = makeFixture({
    "ops.ts": [
      "let total = 0;",
      "let other = 1;",
      "function onItem(n: number) {",
      "  total += n;",
      "  total++;",
      "  ({ a: total, other } = { a: n, other: total });",
      "  [total, other] = [other, total];",
      "  const obj = { total, keep: other };",
      "  return obj;",
      "}",
      "const items = [1, 2, 3];",
      "items.map(onItem);",
      "const cb = onItem;",
      "for (total of items) {}",
    ].join("\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  const file = idx.files[0];

  const refList = idx.refs.map(
    (r) =>
      `${r.from ?? "<top>"} -> ${r.to} @L${r.line}:${file.lines[r.line - 1].slice(r.column, r.endColumn)}`
  );

  // Shorthand `{ total }` emits exactly ONE ref on line 8
  const line8TotalRefs = idx.refs.filter(
    (r) => r.line === 8 && r.to === "ops.ts#total"
  );
  assert.equal(line8TotalRefs.length, 1);

  assert.deepEqual(refList, [
    "ops.ts#onItem -> ops.ts#total @L4:total",
    "ops.ts#onItem -> ops.ts#onItem.n @L4:n",
    "ops.ts#onItem -> ops.ts#total @L5:total",
    "ops.ts#onItem -> ops.ts#total @L6:total",
    "ops.ts#onItem -> ops.ts#other @L6:other",
    "ops.ts#onItem -> ops.ts#onItem.n @L6:n",
    "ops.ts#onItem -> ops.ts#total @L6:total",
    "ops.ts#onItem -> ops.ts#total @L7:total",
    "ops.ts#onItem -> ops.ts#other @L7:other",
    "ops.ts#onItem -> ops.ts#other @L7:other",
    "ops.ts#onItem -> ops.ts#total @L7:total",
    "ops.ts#onItem -> ops.ts#total @L8:total",
    "ops.ts#onItem -> ops.ts#other @L8:other",
    "ops.ts#onItem -> ops.ts#onItem.obj @L9:obj",
    "<top> -> ops.ts#items @L12:items",
    "<top> -> ops.ts#onItem @L12:onItem",
    "<top> -> ops.ts#onItem @L13:onItem",
    "<top> -> ops.ts#total @L14:total",
    "<top> -> ops.ts#items @L14:items",
  ]);
});

test("resolves value/type imports, re-exports, dual namespaces, enums, and JSX components", (t) => {
  const fix = makeFixture({
    "types.ts": [
      "export interface Config { debug: boolean; }",
      "export type Item = { id: string };",
      "export const Item = { make: () => ({ id: '1' }) };",
      "export enum Mode { Fast, Slow }",
      "const defVal = 123;",
      "export default defVal;",
    ].join("\n"),
    "reexport.ts": [
      'export { Item, Mode } from "./types";',
      'export type { Config } from "./types";',
    ].join("\n"),
    "consumer.tsx": [
      'import def, { Item, Mode, type Config } from "./types";',
      'import * as T from "./types";',
      'import { Mode as M } from "./reexport";',
      "function Button(props: { label: string }) { return <div>{props.label}</div>; }",
      "export function render(cfg: Config, item: Item): T.Config {",
      "  const m = Mode.Fast;",
      "  const m2 = M.Slow;",
      "  const x = Item.make();",
      "  const y: typeof def = def;",
      "  const el = <Button label={item.id} />;",
      "  return cfg;",
      "}",
    ].join("\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  const byPath = new Map(idx.files.map((f) => [f.path, f]));

  const consumerRefs = new Set(idx.refs
    .filter((r) => r.file === "consumer.tsx")
    .map((r) => {
      const f = byPath.get(r.file);
      return `${r.from ?? "<top>"} -> ${r.to} @L${r.line}:${f.lines[r.line - 1].slice(r.column, r.endColumn)}`;
    }));

  // Value `Item` resolves to const Item; type `Item` resolves to type Item!
  assert.ok(consumerRefs.has("<top> -> types.ts#defVal @L1:def"));
  assert.ok(consumerRefs.has("<top> -> types.ts#Config @L1:Config"));
  assert.ok(consumerRefs.has("<top> -> types.ts#Mode @L3:Mode"));
  assert.ok(consumerRefs.has("consumer.tsx#render -> types.ts#Config @L5:Config"));
  assert.ok(consumerRefs.has("consumer.tsx#render -> types.ts#Item @L5:Item"));
  assert.ok(consumerRefs.has("consumer.tsx#render -> types.ts#Config @L5:Config"));
  assert.ok(consumerRefs.has("consumer.tsx#render -> types.ts#Mode @L6:Mode"));
  assert.ok(consumerRefs.has("consumer.tsx#render -> types.ts#Mode.Fast @L6:Fast"));
  assert.ok(consumerRefs.has("consumer.tsx#render -> types.ts#Mode @L7:M"));
  assert.ok(consumerRefs.has("consumer.tsx#render -> types.ts#Mode.Slow @L7:Slow"));
  // Item value on line 8 resolves to const Item (Item@3)
  const constItemSym = byPath
    .get("types.ts")
    .symbols.find((s) => s.name === "Item" && s.kind === "variable");
  assert.ok(constItemSym);
  assert.ok(consumerRefs.has(`consumer.tsx#render -> ${constItemSym.id} @L8:Item`));
  // typeof def and def on line 9 both resolve to types.ts#defVal
  assert.equal(
    idx.refs.filter((r) => r.file === "consumer.tsx" && r.line === 9 && r.to === "types.ts#defVal").length,
    2
  );
  // JSX <Button> resolves to Button, <div> does NOT emit any ref
  assert.ok(consumerRefs.has("consumer.tsx#render -> consumer.tsx#Button @L10:Button"));
  assert.equal(
    idx.refs.some((r) => r.file === "consumer.tsx" && r.line === 4 && byPath.get(r.file).lines[3].slice(r.column, r.endColumn) === "div"),
    false
  );
});

test("shadowing: no false edges to shadowed values, hoisted vars, catch params, loop vars, or generic type params", (t) => {
  const fix = makeFixture({
    "outer.ts": [
      "export const x = 1;",
      "export const err = 'outer';",
      "export type T = string;",
      "export type K = number;",
      "export type U = boolean;",
    ].join("\n"),
    "shadow.ts": [
      'import { x, err, type T, type K, type U } from "./outer";',
      "function paramShadow(x: number) { return x; }",
      "function hoistedVarShadow(cond: boolean) {",
      "  if (cond) { var x = 2; }",
      "  return x;",
      "}",
      "function catchShadow() {",
      "  try {} catch (err) { return err; }",
      "}",
      "function loopShadow(xs: number[]) {",
      "  for (const x of xs) { void x; }",
      "}",
      "function genericShadow<T>(v: T): T { return v; }",
      "type Mapped<Obj> = { [K in keyof Obj]: K };",
      "type Unwrap<V> = V extends Array<infer U> ? U : never;",
      "function nonRefPositions() {",
      "  const o = { x: 1 };",
      "  x: for (;;) { break x; }",
      "  return o.x;",
      "}",
      "function unshadowed(): [T, K, U] { void x; void err; return ['a', 1, true]; }",
    ].join("\n"),
  });
  t.after(() => fix.cleanup());

  const idx = indexDirectory(fix.dir);
  const refsToOuter = idx.refs.filter(
    (r) => r.file === "shadow.ts" && r.to.startsWith("outer.ts#")
  );

  // Only line 1 (imports) and line 21 (unshadowed) should reference outer.ts!
  const linesReferencingOuter = [...new Set(refsToOuter.map((r) => r.line))].sort(
    (a, b) => a - b
  );
  assert.deepEqual(linesReferencingOuter, [1, 21]);

  // Inside paramShadow, x resolves to param shadow.ts#paramShadow.x
  const paramShadowRefs = idx.refs.filter(
    (r) => r.file === "shadow.ts" && r.from === "shadow.ts#paramShadow"
  );
  assert.deepEqual(
    paramShadowRefs.map((r) => r.to),
    ["shadow.ts#paramShadow.x"]
  );

  // Inside catchShadow, err resolves to catch param shadow.ts#catchShadow.err
  const catchShadowRefs = idx.refs.filter(
    (r) => r.file === "shadow.ts" && r.from === "shadow.ts#catchShadow"
  );
  assert.deepEqual(
    catchShadowRefs.map((r) => r.to),
    ["shadow.ts#catchShadow.err"]
  );
});

test("unknown receivers match members by name, marked inferred; exact resolution is not", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "atlas-infer-"));
  fs.writeFileSync(
    path.join(root, "a.ts"),
    [
      "export class Engine {",
      "  createInstance() { return this.helper(); }",
      "  helper() { return 1; }",
      "  get() { return 2; }",
      "}",
      "export function use(stub: any) {",
      "  stub.createInstance();",
      "  stub.get();",
      "}",
    ].join("\n")
  );
  const { refs } = indexDirectory(root);
  const to = (id) => refs.filter((r) => r.to === id);
  assert.deepEqual(to("a.ts#Engine.createInstance").map((r) => [r.line, r.inferred]), [[7, true]]);
  assert.deepEqual(to("a.ts#Engine.helper").map((r) => [r.line, r.inferred]), [[2, undefined]]);
  assert.equal(to("a.ts#Engine.get").length, 0);
});

test("--diff interleaves removed lines, marks added lines, remaps line numbers, keeps only changed files", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "atlas-diff-"));
  const run = (...args) => execFileSync("git", ["-C", root, "-c", "user.email=a@b.c", "-c", "user.name=t", ...args]);
  const write = (name, lines) => fs.writeFileSync(path.join(root, name), lines.join("\n") + "\n");
  run("init", "-q", "-b", "main");
  write("a.ts", ["export function keep() {", "  return 1;", "}", "export function gone() {", "  return 2;", "}", "export function edit() {", "  return keep();", "}"]);
  write("same.ts", ["export const untouched = 1;"]);
  run("add", ".");
  run("commit", "-qm", "base");
  run("checkout", "-qb", "feature");
  write("a.ts", ["export function keep() {", "  return 1;", "}", "export function edit() {", "  const x = keep();", "  return x;", "}"]);
  write("fresh.ts", ["export const fresh = 1;"]);

  const { files, refs } = indexDirectory(root, { diffBase: "main" });
  assert.deepEqual(files.map((f) => f.path), ["a.ts", "fresh.ts"]);
  const a = files[0];
  assert.deepEqual(a.lines.slice(3, 6), ["export function gone() {", "  return 2;", "}"]);
  // the file ends with a newline, so there is a final empty line
  assert.equal(a.diff, "   --- -++  ");
  assert.deepEqual(a.realLines, [1, 2, 3, 0, 0, 0, 4, 0, 5, 6, 7, 8]);
  const edit = a.symbols.find((s) => s.name === "edit");
  assert.deepEqual([edit.startLine, edit.endLine, edit.nameLine], [7, 11, 7]);
  assert.deepEqual(refs.filter((r) => r.to === "a.ts#keep").map((r) => r.line), [9]);
  assert.equal(files[1].diff, "++");

  assert.equal(indexDirectory(root, { diffBase: "main", all: true }).files.length, 3);
});

test("--diff folds unchanged code away and keeps the changed function whole", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "atlas-fold-"));
  const run = (...args) => execFileSync("git", ["-C", root, "-c", "user.email=a@b.c", "-c", "user.name=t", ...args]);
  const write = (body) =>
    fs.writeFileSync(
      path.join(root, "a.ts"),
      [...filler("before"), ...functionWithLines("target", body), ...filler("after"), ...functionWithLines("caller", ["  return target();"])].join("\n")
    );
  run("init", "-q", "-b", "main");
  write(["  return 1;"]);
  run("add", ".");
  run("commit", "-qm", "base");
  write(["  const one = 1;", "  return one;"]);

  const { files, refs, review } = indexDirectory(root, { diffBase: "main" });
  const a = files[0];
  // the unchanged caller of the changed function is pulled in and marked 'c'
  assert.deepEqual(a.lines, [
    "// ... 12 unchanged lines",
    "export function target() {",
    "  return 1;",
    "  const one = 1;",
    "  return one;",
    "}",
    "// ... 12 unchanged lines",
    "export function caller() {",
    "  return target();",
    "}",
  ]);
  assert.equal(a.diff, "~ -++ ~ccc");
  assert.deepEqual(a.realLines, [0, 13, 0, 14, 15, 16, 0, 29, 30, 31]);
  assert.deepEqual(
    a.symbols.filter((s) => s.kind === "function").map((s) => [s.name, s.startLine, s.endLine]),
    [["target", 2, 6], ["caller", 8, 10]]
  );
  assert.deepEqual(refs.filter((r) => r.to === "a.ts#target").map((r) => r.line), [9]);
  assert.deepEqual(review.map(({ reading, ...step }) => step), [
    { id: "a.ts#target", file: "a.ts", startLine: 2, endLine: 6, title: "target", symbol: "a.ts#target", added: 2, removed: 1, callers: 1, calls: [] },
  ]);
});

function diffRepo(base, head) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "atlas-review-"));
  const run = (...args) => execFileSync("git", ["-C", root, "-c", "user.email=a@b.c", "-c", "user.name=t", ...args]);
  const write = (files) => {
    for (const [name, lines] of Object.entries(files)) {
      fs.mkdirSync(path.dirname(path.join(root, name)), { recursive: true });
      fs.writeFileSync(path.join(root, name), lines.join("\n"));
    }
  };
  run("init", "-q", "-b", "main");
  write(base);
  run("add", ".");
  run("commit", "-qm", "base");
  write(head);
  return root;
}

test("--diff pulls in callers from unchanged files, capped at 8, exact before name matches", () => {
  const users = {};
  for (let i = 0; i < 10; i++) {
    users[`u${i}.ts`] = ['import { core } from "./core";', `export function use${i}() {`, "  return core();", "}"];
  }
  const base = {
    "core.ts": ["export function core() {", "  return 1;", "}"],
    "far.ts": ["export function far() {", "  return 0;", "}"],
    ...users,
  };
  const root = diffRepo(base, { "core.ts": ["export function core() {", "  return 2;", "}"] });
  const first = indexDirectory(root, { diffBase: "main" });
  assert.equal(JSON.stringify(first), JSON.stringify(indexDirectory(root, { diffBase: "main" })));

  assert.deepEqual(first.files.map((f) => f.path), ["core.ts", "u0.ts", "u1.ts", "u2.ts", "u3.ts", "u4.ts", "u5.ts", "u6.ts", "u7.ts"]);
  const u0 = first.files[1];
  assert.equal(u0.context, true);
  assert.equal(u0.diff, " ccc");
  assert.equal(first.files[0].context, undefined);
  // every use is counted even though only 8 are shown
  assert.equal(first.review[0].callers, 10);
  assert.ok(first.refs.some((r) => r.file === "u0.ts" && r.to === "core.ts#core" && r.line === 3));
});

test("--diff orders review steps callee before caller, cycles by position, tests last", () => {
  const root = diffRepo(makeReviewFixture(1), makeReviewFixture(2));
  const { review } = indexDirectory(root, { diffBase: "main" });
  assert.deepEqual(review.map((s) => s.title), ["a.ts (top level)", "leaf", "mid", "top", "ping", "pong", "check"]);
  assert.deepEqual(review[0], { id: "src/a.ts:1", file: "src/a.ts", startLine: 1, endLine: 2, title: "a.ts (top level)", added: 1, removed: 1, callers: 0, calls: [] });
  assert.deepEqual(review.map((s) => s.calls.length), [0, 0, 1, 1, 1, 1, 1]);
  assert.deepEqual(review[3].calls, ["src/a.ts#mid"]);
  assert.deepEqual(review[4].calls, ["src/loop.ts#pong"]);
  // --all keeps whole files but reads in the same order
  assert.deepEqual(indexDirectory(root, { diffBase: "main", all: true }).review.map((s) => s.title), review.map((s) => s.title));
});


test("combines Python and TypeScript graphs and resolves explicit Python imports", (t) => {
  const fixture = makeFixture({
    "app.ts": "export function jsEntry() {}\n",
    "pkg/targets.py": "def target():\n    pass\n",
    "pkg/work.py": [
      "from .targets import target as aliased",
      "from . import targets",
      "class Worker:",
      "    async def work(self):",
      '        value = "é🐍"; aliased()',
      "        targets.target()",
      "    def shadowed(self, aliased):",
      "        aliased()",
      "",
    ].join("\n"),
    "pkg/incomplete.py": "def incomplete(\n",
  });
  t.after(() => fixture.cleanup());
  const index = JSON.parse(execFileSync(process.execPath, [INDEXER_PATH, fixture.dir], {
    encoding: "utf8", env: { ...process.env, PATH: "" },
  }));
  assert.deepEqual(index.files.map((file) => file.path), [
    "app.ts", "pkg/incomplete.py", "pkg/targets.py", "pkg/work.py",
  ]);
  assert.deepEqual(index.calls.map(({ from, to, line }) => ({ from, to, line })), [
    { from: "pkg/work.py#Worker.work", to: "pkg/targets.py#target", line: 5 },
    { from: "pkg/work.py#Worker.work", to: "pkg/targets.py#target", line: 6 },
  ]);
  assert.equal(index.calls[0].column, '        value = "é🐍"; '.length);
  assert.equal(index.refs.length, 2);

  const git = (...args) => execFileSync("git", [
    "-C", fixture.dir, "-c", "user.email=atlas@example.com", "-c", "user.name=Atlas", ...args,
  ]);
  git("init", "-q");
  git("add", ".");
  git("commit", "-qm", "Initial fixture");
  fs.writeFileSync(path.join(fixture.dir, "pkg/targets.py"), "def target():\n    return 42\n");
  const diff = indexDirectory(fixture.dir, { diffBase: "HEAD" });
  assert.equal(diff.files.find((file) => file.path === "pkg/work.py")?.context, true);
  assert.ok(diff.review.length);
});

test("Go resolves module-local calls, methods, and shadowing", (t) => {
  try {
    execFileSync("go", ["version"], { stdio: "ignore" });
  } catch (error) {
    if (error.code !== "ENOENT") {throw error;}
    return t.skip("go is unavailable");
  }
  const fixture = makeFixture({
    "go.mod": "module example.com/atlas-fixture\n",
    "main.go": `package main
import alias "example.com/atlas-fixture/internal/worker"
func run() {
    w := alias.Worker{}
    w.Run()
    alias.Start()
    shadow := func() {}
    shadow()
}
`,
    "internal/worker/worker.go": `package worker
type Worker struct{}
type Alias = Worker
func (Worker) Run() { Start() }
func Start() {}
`,
    "internal/worker/excluded.go": `//go:build atlas_test_never

package worker
func Start() {}
`,
    "extra.ts": "export function extra() {}\n",
  });
  t.after(() => fixture.cleanup());

  const index = indexDirectory(fixture.dir);
  const symbols = index.files.flatMap((file) => file.symbols);
  const worker = symbols.find((symbol) => symbol.name === "Worker");
  assert.equal(worker.kind, "type");
  assert.equal(worker.navigationPriority, 1);
  assert.equal(symbols.find((symbol) => symbol.name === "Alias").navigationPriority, 2);
  assert.equal(symbols.find((symbol) => symbol.name === "extra").navigationPriority, 1);
  assert.ok(symbols.every((symbol) => !("navigationKind" in symbol)));
  assert.equal(index.files.length, 4);
  assert.deepEqual(index.calls.map(({ from, to }) => [from, to]), [
    ["internal/worker/worker.go#Worker.Run", "internal/worker/worker.go#Start"],
    ["main.go#run", "internal/worker/worker.go#Worker.Run"],
    ["main.go#run", "internal/worker/worker.go#Start"],
  ]);
  assert.ok(index.refs.some(({ to }) => to === "internal/worker/worker.go#Worker"));
});

test("Rust links direct calls without Cargo and skips shadowed names", (t) => {
  const fixture = makeFixture({
    "Cargo.toml": '[package]\nname = "fixture"\nversion = "0.1.0"\n',
    "src/main.rs": [
      "mod worker;",
      "use crate::worker::{start as launch};",
      'fn main() { let _ = "🐍"; launch(); worker::start(); }',
      "fn shadowed() { let launch = || {}; launch(); }",
    ].join("\n"),
    "src/worker.rs": "pub fn start() { helper(); }\nfn helper() {}\n",
  });
  t.after(() => fixture.cleanup());
  const index = JSON.parse(execFileSync(process.execPath, [INDEXER_PATH, fixture.dir], {
    encoding: "utf8", env: { ...process.env, PATH: "" },
  }));
  assert.deepEqual(index.calls.map(({ from, to }) => [from, to]), [
    ["src/main.rs#main", "src/worker.rs#start"],
    ["src/main.rs#main", "src/worker.rs#start"],
    ["src/worker.rs#start", "src/worker.rs#helper"],
  ]);
  assert.equal(index.calls[0].column, 'fn main() { let _ = "🐍"; '.length);
});

test("Java indexes declarations and unambiguous calls using only Node", (t) => {
  const fixture = makeFixture({
    "src/App.java": [
      "package app;",
      "import lib.Util;",
      "public class App {",
      "  App() {}",
      '  int run() { String emoji = "🐍"; return Util.start() + this.helper() + ambiguous(1); }',
      "  int helper() { return 1; }",
      "  int ambiguous(int value) { return value; }",
      "  int ambiguous(long value) { return 0; }",
      "  record Nested(int value) {}",
      "}",
    ].join("\n"),
    "src/Util.java": "package lib; public class Util { public static int start() { return 2; } }",
    "src/Incomplete.java": "public class Incomplete {",
  });
  t.after(() => fixture.cleanup());
  const graph = JSON.parse(execFileSync(process.execPath, [INDEXER_PATH, fixture.dir], {
    encoding: "utf8",
    env: { ...process.env, PATH: "", JAVA_HOME: "" },
  }));
  const app = graph.files.find((file) => file.path === "src/App.java");
  assert.equal(app.symbols.filter((symbol) => symbol.id === "src/App.java#App.App").length, 1);
  assert.deepEqual(graph.calls.map(({ from, to }) => [from, to]), [
    ["src/App.java#App.run", "src/Util.java#Util.start"],
    ["src/App.java#App.run", "src/App.java#App.helper"],
  ]);
  assert.equal(graph.calls[0].column, app.lines[4].indexOf("start"));
  assert.deepEqual(graph.files.find((file) => file.path === "src/Incomplete.java").symbols, []);
});

test("Swift links calls within a target without the Swift toolchain", (t) => {
  const fixture = makeFixture({
    "Sources/App/Screen.swift": [
      "struct Screen {",
      '    func show() { let emoji = "🐍"; self.draw(); render(); Paint.fill() }',
      "    func shadowed() { let render = {}; render() }",
      "}",
    ].join("\n"),
    "Sources/App/Paint.swift": [
      "struct Paint { static func fill() {} }",
      "extension Screen { func draw() {} }",
      "func render() {}",
    ].join("\n"),
    "Sources/Other/Shared.swift": "func render() {}",
  });
  t.after(() => fixture.cleanup());
  const index = JSON.parse(execFileSync(process.execPath, [INDEXER_PATH, fixture.dir], {
    encoding: "utf8", env: { ...process.env, PATH: "" },
  }));
  assert.deepEqual(index.calls.map(({ from, to }) => [from, to]), [
    ["Sources/App/Screen.swift#Screen.show", "Sources/App/Paint.swift#Screen.draw"],
    ["Sources/App/Screen.swift#Screen.show", "Sources/App/Paint.swift#render"],
    ["Sources/App/Screen.swift#Screen.show", "Sources/App/Paint.swift#Paint.fill"],
  ]);
  assert.equal(index.calls[0].column, '    func show() { let emoji = "🐍"; self.'.length);
});

test("Bash, Kotlin, SQL, and C/C++ index together without language toolchains", (t) => {
  const fixture = makeFixture({
    "scripts/run.sh": 'source "$(dirname "$0")/shared.sh"\nrun() { helper; }\n',
    "scripts/shared.sh": "helper() { echo hi; }\n",
    "mobile/Screen.kt": "package mobile\nimport shared.paint as draw\nclass Screen {\nfun render() { draw() }\n}\n",
    "shared/Paint.kt": "package shared\nfun paint() {}\n",
    "db/schema.sql": 'CREATE TABLE "Items" (id INT);\nCREATE VIEW items_view AS SELECT * FROM "Items";\n',
    "db/migrate.sql": 'ALTER TABLE "Items" ADD COLUMN title TEXT;\nWITH items_view AS (SELECT * FROM "Items") SELECT * FROM items_view;\n',
    "native/main.cpp": '#include "values.h"\nnamespace ui { class View { public: int size() { return 1; } }; }\n',
    "native/values.h": "int value(void);\n",
    "native/values.c": '#include "values.h"\nint value(void) { return 1; }\n',
  });
  t.after(() => fixture.cleanup());
  const index = JSON.parse(execFileSync(process.execPath, [INDEXER_PATH, fixture.dir], {
    encoding: "utf8", env: { ...process.env, PATH: "" },
  }));
  assert.deepEqual(index.calls.map(({ from, to }) => [from, to]), [
    ["mobile/Screen.kt#Screen.render", "shared/Paint.kt#paint"],
    ["scripts/run.sh#run", "scripts/shared.sh#helper"],
  ]);
  assert.deepEqual(index.refs.filter(({ file }) => file.startsWith("db/") || file.startsWith("native/"))
    .map(({ file, to }) => [file, to]), [
    ["db/migrate.sql", "db/schema.sql#Items"],
    ["db/migrate.sql", "db/schema.sql#Items"],
    ["db/schema.sql", "db/schema.sql#Items"],
    ["native/main.cpp", "native/values.h#<header>"],
    ["native/values.c", "native/values.h#<header>"],
  ]);
  assert.ok(index.files.some(({ symbols }) => symbols.some(({ id }) => id === "native/main.cpp#ui.View.size")));
});
