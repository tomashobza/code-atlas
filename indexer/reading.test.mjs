import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { indexDirectory } from "./index.mjs";

function diffRepo(t, base, head) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "atlas-reading-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const run = (...args) =>
    execFileSync("git", ["-C", root, "-c", "user.email=a@b.c", "-c", "user.name=t", ...args]);
  const write = (files) => {
    for (const [name, lines] of Object.entries(files)) {
      const full = path.join(root, name);
      fs.mkdirSync(path.dirname(full), { recursive: true });
      fs.writeFileSync(full, lines.join("\n") + "\n", "utf8");
    }
  };
  run("init", "-q", "-b", "main");
  write(base);
  run("add", ".");
  run("commit", "-qm", "base");
  write(head);
  return root;
}

function assertReadingBlockSchema(block) {
  assert.deepEqual(Object.keys(block).sort(), [
    "anchorLine",
    "diff",
    "file",
    "firstLine",
    "highlightLine",
    "lines",
    "realLine",
    "role",
    ...(block.role === "state" ? ["stateLabel"] : []),
    "title",
  ]);
  assert.ok(["focus", "caller", "state", "use"].includes(block.role), `unexpected role: ${block.role}`);
  assert.equal(typeof block.title, "string");
  assert.equal(typeof block.file, "string");
  assert.equal(typeof block.diff, "string");
  assert.ok(Array.isArray(block.lines) && block.lines.length > 0);
  assert.equal(block.diff.length, block.lines.length);
  assert.ok(Number.isInteger(block.firstLine) && block.firstLine >= 1);
  assert.ok(
    Number.isInteger(block.highlightLine) &&
      block.highlightLine >= block.firstLine &&
      block.highlightLine <= block.firstLine + block.lines.length - 1
  );
  assert.ok(Number.isInteger(block.anchorLine) && block.anchorLine >= 1);
}

const workerFile = (body) => [
  'import { Queue } from "./queue";',
  "",
  "export class Worker {",
  "  private flag = false;",
  "  private queue = new Queue();",
  "",
  "  setFlag(next: boolean) {",
  "    this.flag = next;",
  "  }",
  "",
  "  process(item: string) {",
  ...body,
  "  }",
  "",
  "  dispatch(item: string) {",
  "    this.process(item);",
  "  }",
  "}",
];


const makeEntry = (extra) => [
  'import { u1, u2, u3, u4, u5, u6, addedUse } from "./helpers";',
  "export function run() {",
  "  let n = 0;",
  "  n += u1();",
  "  n += u2();",
  "  n += u3();",
  "  n += u4();",
  "  n += u5();",
  "  n += u6();",
  ...extra,
  "  return n;",
  "}",
];


test("step.reading emits focus, caller, state, and use blocks deterministically", (t) => {
  const queueLines = [
    "export class Queue {",
    "  private items: string[] = [];",
    "  push(item: string) {",
    "    this.items.push(item);",
    "  }",
    "}",
  ];

  const root = diffRepo(
    t,
    {
      "queue.ts": queueLines,
      "worker.ts": workerFile(["    if (!this.flag) return;", "    this.queue.push(item);"]),
    },
    {
      "worker.ts": workerFile([
        "    if (!this.flag) return;",
        "    const trimmed = item.trim();",
        "    this.queue.push(trimmed);",
      ]),
    }
  );

  const first = indexDirectory(root, { diffBase: "main" });
  const second = indexDirectory(root, { diffBase: "main" });
  assert.equal(JSON.stringify(second), JSON.stringify(first));

  const step = first.review.find((s) => s.symbol === "worker.ts#Worker.process");
  assert.ok(step, "expected review step for Worker.process");
  assert.ok(Array.isArray(step.reading) && step.reading.length >= 4, "expected step.reading blocks");

  for (const block of step.reading) {assertReadingBlockSchema(block);}

  const byRole = (role) => step.reading.filter((b) => b.role === role);
  assert.equal(byRole("focus").length, 1);

  const focus = byRole("focus")[0];
  assert.equal(focus.file, "worker.ts");
  assert.equal(focus.title, "Worker.process");
  assert.ok(focus.diff.includes("+") && focus.diff.includes("-"));
  assert.ok(focus.lines.some((l) => l.includes("process(item: string)")));
  assert.ok(focus.lines.some((l) => l.includes("this.queue.push(trimmed)")));

  const caller = byRole("caller").find((b) => b.title === "Worker.dispatch");
  assert.ok(caller, "expected caller block for Worker.dispatch");
  assert.equal(caller.file, "worker.ts");
  assert.ok(caller.lines[caller.highlightLine - caller.firstLine].includes("this.process("));

  const state = byRole("state").find((b) => b.title === "Worker.setFlag");
  assert.ok(state, "expected state block for Worker.setFlag");
  assert.equal(state.file, "worker.ts");
  assert.ok(state.lines[state.highlightLine - state.firstLine].includes("this.flag ="));

  const use = byRole("use").find((b) => b.title === "Queue.push");
  assert.ok(use, "expected use block for Queue.push from unchanged relative import");
  assert.equal(use.file, "queue.ts");
  assert.ok(use.lines.some((l) => l.includes("push(item: string)")));
});

test("step.reading retains the whole focus method even when the diff view folds it", (t) => {
  const filler = Array.from({ length: 135 }, (_, i) => `    total += ${i};`);
  const makeLong = (tailLine) => [
    "export class Processor {",
    "  run(input: number) {",
    "    let total = input;",
    ...filler,
    tailLine,
    "    return total;",
    "  }",
    "}",
  ];

  const root = diffRepo(
    t,
    { "long.ts": makeLong("    total += 1;") },
    { "long.ts": makeLong("    total += 2;") }
  );

  const idx = indexDirectory(root, { diffBase: "main" });
  const file = idx.files.find((f) => f.path === "long.ts");
  assert.ok(file?.diff?.includes("~"), "expected long unchanged span to be folded in diff view");

  const step = idx.review.find((s) => s.symbol === "long.ts#Processor.run");
  assert.ok(step, "expected review step for Processor.run");
  assert.ok(Array.isArray(step.reading), "expected step.reading");

  const focus = step.reading.find((b) => b.role === "focus");
  assert.ok(focus, "expected focus block");
  assertReadingBlockSchema(focus);
  assert.equal(focus.diff.includes("~"), false, "focus block must not be folded");
  assert.ok(focus.lines[0].includes("run(input: number)"));
  assert.ok(focus.lines.some((l) => l.includes("let total = input;")));
  assert.ok(focus.lines.some((l) => l.includes("total += 2;")));
  assert.equal(focus.lines.at(-1).trim(), "}");
  assert.ok(focus.lines.length >= 140);
});

test("step.reading does not infer callers or uses from deleted call lines", (t) => {
  const queueLines = [
    "export class Queue {",
    "  private items: string[] = [];",
    "  push(item: string) {",
    "    this.items.push(item);",
    "  }",
    "  drain() {",
    "    this.items.length = 0;",
    "  }",
    "}",
  ];

  const baseWorker = [
    'import { Queue } from "./queue";',
    "",
    "export class Worker {",
    "  private queue = new Queue();",
    "",
    "  legacyHelper() {",
    "    return 0;",
    "  }",
    "",
    "  oldCaller(item: string) {",
    "    this.process(item);",
    "  }",
    "",
    "  liveCaller(item: string) {",
    "    this.process(item);",
    "  }",
    "",
    "  process(item: string) {",
    "    this.legacyHelper();",
    "    this.queue.drain();",
    "    this.queue.push(item);",
    "  }",
    "}",
  ];

  const headWorker = [
    'import { Queue } from "./queue";',
    "",
    "export class Worker {",
    "  private queue = new Queue();",
    "",
    "  legacyHelper() {",
    "    return 0;",
    "  }",
    "",
    "  oldCaller(item: string) {",
    "    return item;",
    "  }",
    "",
    "  liveCaller(item: string) {",
    "    this.process(item);",
    "  }",
    "",
    "  process(item: string) {",
    "    this.queue.push(item);",
    "  }",
    "}",
  ];

  const root = diffRepo(
    t,
    { "queue.ts": queueLines, "worker.ts": baseWorker },
    { "worker.ts": headWorker }
  );

  const idx = indexDirectory(root, { diffBase: "main" });
  const step = idx.review.find((s) => s.symbol === "worker.ts#Worker.process");
  assert.ok(step, "expected review step for Worker.process");
  assert.ok(Array.isArray(step.reading), "expected step.reading");

  const titlesByRole = (role) => step.reading.filter((b) => b.role === role).map((b) => b.title);
  assert.ok(titlesByRole("caller").includes("Worker.liveCaller"));
  assert.equal(titlesByRole("caller").includes("Worker.oldCaller"), false);
  assert.ok(titlesByRole("use").includes("Queue.push"));
  assert.equal(titlesByRole("use").includes("Worker.legacyHelper"), false);
  assert.equal(titlesByRole("use").includes("Queue.drain"), false);
});

test("step.reading fills direct free-function uses, reverses this.field.method callers without reversing getters, and preserves returns pairing", (t) => {
  const baseQueue = [
    "export function formatItem(item: string) {",
    "  return item;",
    "}",
    "export class Queue {",
    "  private items: string[] = [];",
    "  get enabled() {",
    "    return true;",
    "  }",
    "  push(item: string) {",
    "    this.items.push(formatItem(item));",
    "    return this.#trim();",
    "  }",
    "  #trim() {",
    "    return this.items.length;",
    "  }",
    "}",
  ];
  const headQueue = [
    "export function formatItem(item: string) {",
    "  return item.trim();",
    "}",
    "export class Queue {",
    "  private items: string[] = [];",
    "  get enabled() {",
    "    return this.items.length < 10;",
    "  }",
    "  push(item: string) {",
    "    const clean = formatItem(item);",
    "    this.items.push(clean);",
    "    return this.#trim();",
    "  }",
    "  #trim() {",
    "    return this.items.length;",
    "  }",
    "}",
  ];
  const baseEngine = [
    'import { Queue, formatItem } from "./queue";',
    "export function runHelper(item: string) {",
    "  return formatItem(item);",
    "}",
    "export class Engine {",
    "  private queue = new Queue();",
    "  notify(item: string) {",
    "    if (!this.queue.enabled) return 0;",
    "    return this.queue.push(item);",
    "  }",
    "}",
  ];
  const headEngine = [
    'import { Queue, formatItem } from "./queue";',
    "export function runHelper(item: string) {",
    "  const next = formatItem(item);",
    "  return next;",
    "}",
    "export class Engine {",
    "  private queue = new Queue();",
    "  notify(item: string) {",
    "    if (!this.queue.enabled) return 0;",
    "    return this.queue.push(runHelper(item));",
    "  }",
    "}",
  ];

  const root = diffRepo(
    t,
    { "queue.ts": baseQueue, "engine.ts": baseEngine },
    { "queue.ts": headQueue, "engine.ts": headEngine }
  );

  const idx = indexDirectory(root, { diffBase: "main" });

  // Free function calling another free function gets exact `use` from index.calls
  const helperStep = idx.review.find((s) => s.symbol === "engine.ts#runHelper");
  assert.ok(helperStep);
  assert.ok(helperStep.reading.some((b) => b.role === "use" && b.title === "formatItem"));

  // Method calling free function + this.field.method preserves returns pairing and doesn't emit class as use
  const notifyStep = idx.review.find((s) => s.symbol === "engine.ts#Engine.notify");
  assert.ok(notifyStep);
  assert.ok(notifyStep.reading.some((b) => b.role === "use" && b.title === "runHelper"));
  assert.equal(notifyStep.reading.some((b) => b.role === "use" && b.title === "Queue"), false);
  const pushIdx = notifyStep.reading.findIndex((b) => b.role === "use" && b.title === "Queue.push");
  assert.notEqual(pushIdx, -1);
  assert.equal(notifyStep.reading[pushIdx + 1]?.role, "returns");
  assert.equal(notifyStep.reading[pushIdx + 1]?.title, "Queue.#trim");

  // Changed callee Queue.push gets reversed caller Engine.notify even though index.calls lacks this.field.method
  const pushStep = idx.review.find((s) => s.symbol === "queue.ts#Queue.push");
  assert.ok(pushStep);
  assert.ok(pushStep.reading.some((b) => b.role === "caller" && b.title === "Engine.notify"));
  assert.ok(pushStep.reading.some((b) => b.role === "use" && b.title === "formatItem"));

  // Changed getter Queue.enabled is NOT reversed as a call
  const getterStep = idx.review.find((s) => s.symbol === "queue.ts#Queue.enabled");
  assert.ok(getterStep);
  assert.equal(getterStep.reading.some((b) => b.role === "caller" && b.title === "Engine.notify"), false);
});

test("step.reading ranks changed-line uses above unchanged uses under the use budget", (t) => {
  const helpers = [
    "export function u1() { return 1; }",
    "export function u2() { return 2; }",
    "export function u3() { return 3; }",
    "export function u4() { return 4; }",
    "export function u5() { return 5; }",
    "export function u6() { return 6; }",
    "export function addedUse() { return 7; }",
  ];

  const root = diffRepo(
    t,
    { "helpers.ts": helpers, "entry.ts": makeEntry([]) },
    { "helpers.ts": helpers, "entry.ts": makeEntry(["  n += addedUse();"]) }
  );

  const idx = indexDirectory(root, { diffBase: "main" });
  const step = idx.review.find((s) => s.symbol === "entry.ts#run");
  assert.ok(step);

  const uses = step.reading.filter((b) => b.role === "use").map((b) => b.title);
  assert.equal(uses.length, 6);
  assert.ok(uses.includes("addedUse"), "changed-line use must outrank unchanged uses under budget");
  assert.equal(uses.includes("u6"), false, "trailing unchanged use should be dropped by budget");
  assert.equal(step.omittedEvidence, 1);
});
