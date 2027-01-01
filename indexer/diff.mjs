import path from "node:path";
import { execFileSync } from "node:child_process";
import { attachReading } from "./reading.mjs";

function git(absRoot, args) {
  return execFileSync("git", ["-C", absRoot, ...args], {
    encoding: "utf8",
    maxBuffer: 1 << 30,
    stdio: ["ignore", "pipe", "pipe"],
  });
}

/** Hunks of the working tree against the merge base with `base`, by path relative to `absRoot`. */
export function readDiff(absRoot, base) {
  const mergeBase = git(absRoot, ["merge-base", base, "HEAD"]).trim();
  const out = git(absRoot, ["diff", "-U0", "-M", "--relative", "--no-color", mergeBase, "--", "."]);
  const byFile = new Map();
  let hunks = null;
  let hunk = null;
  for (const line of out.split("\n")) {
    if (line.startsWith("diff --git ")) {
      hunks = null;
      hunk = null;
    } else if (!hunk && line.startsWith("+++ ")) {
      const target = line.slice(4);
      hunks = null;
      if (target !== "/dev/null") {
        hunks = [];
        byFile.set(target.startsWith("b/") ? target.slice(2) : target, hunks);
      }
    } else if (line.startsWith("@@ ")) {
      const m = /^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/.exec(line);
      hunk = null;
      if (m && hunks) {
        hunk = { newStart: Number(m[1]), newCount: m[2] === undefined ? 1 : Number(m[2]), removed: [] };
        hunks.push(hunk);
      }
    } else if (hunk && line.startsWith("-")) {
      hunk.removed.push(line.slice(1));
    }
  }
  // note: git diff does not list untracked files, and a new file in an MR is exactly what a reviewer must see
  const untracked = git(absRoot, ["ls-files", "--others", "--exclude-standard", "--", "."]);
  for (const rel of untracked.split("\n")) {
    if (rel && !byFile.has(rel)) {byFile.set(rel, "new");}
  }
  return byFile;
}

/**
 * Turns each changed file into an inline diff: removed lines are interleaved above the lines that replaced
 * them, `diff` marks every display line (' ', '+', '-'), and `realLines` keeps the real line numbers.
 */
export function applyDiff(absRoot, index, base, keepUnchanged) {
  const diff = readDiff(absRoot, base);
  const lineMaps = new Map();
  for (const file of index.files) {
    const hunks = diff.get(file.path);
    if (!hunks) {continue;}
    const count = file.lines.length;
    const removedBefore = new Map();
    const added = new Uint8Array(count + 2);
    if (hunks === "new") {
      added.fill(1);
    } else {
      for (const h of hunks) {
        for (let i = 0; i < h.newCount; i++) {added[h.newStart + i] = 1;}
        if (h.removed.length === 0) {continue;}
        // a pure deletion reports the line before it, so its text goes above the next line
        const at = h.newCount > 0 ? h.newStart : h.newStart + 1;
        removedBefore.set(at, (removedBefore.get(at) ?? []).concat(h.removed));
      }
    }
    const lines = [];
    const real = [];
    let marks = "";
    const map = new Int32Array(count + 2);
    for (let n = 1; n <= count + 1; n++) {
      for (const text of removedBefore.get(n) ?? []) {
        lines.push(text);
        real.push(0);
        marks += "-";
      }
      if (n > count) {break;}
      map[n] = lines.length + 1;
      lines.push(file.lines[n - 1]);
      real.push(n);
      marks += added[n] ? "+" : " ";
    }
    map[count + 1] = lines.length + 1;
    file.lines = lines;
    file.diff = marks;
    file.realLines = real;
    for (const sym of file.symbols) {
      sym.startLine = map[sym.startLine];
      sym.endLine = map[sym.endLine];
      if (sym.nameLine) {sym.nameLine = map[sym.nameLine];}
    }
    lineMaps.set(file.path, map);
  }
  for (const list of [index.calls, index.refs]) {
    for (const item of list) {
      const map = lineMaps.get(item.file);
      if (map) {item.line = map[item.line];}
    }
  }
  const changedFiles = index.files.filter((f) => lineMaps.has(f.path)).sort(byPath);
  const plan = planReview(index, changedFiles);
  attachReading(index, plan.steps);
  if (keepUnchanged) {
    index.review = plan.steps.map(({ key, sites, ...step }) => step);
    return;
  }

  // Blast radius: unchanged code that uses a changed block is shown next to the change.
  const byFile = new Map(index.files.map((f) => [f.path, f]));
  const pulls = new Map();
  for (const step of plan.steps) {
    for (const site of step.sites.slice(0, MAX_PULLED_SITES)) {
      const file = byFile.get(site.file);
      if (!pulls.has(site.file)) {pulls.set(site.file, []);}
      pulls.get(site.file).push(contextRange(file, site.line));
    }
  }
  const shown = [...changedFiles];
  for (const filePath of [...pulls.keys()].sort((a, b) => a < b ? -1 : a > b ? 1 : 0)) {
    if (lineMaps.has(filePath)) {continue;}
    const file = byFile.get(filePath);
    file.diff = " ".repeat(file.lines.length);
    file.realLines = file.lines.map((_, i) => i + 1);
    file.context = true;
    shown.push(file);
  }
  index.files = shown.sort(byPath);

  const foldMaps = new Map();
  const alive = new Set();
  for (const file of index.files) {
    foldMaps.set(file.path, foldUnchanged(file, plan.keep.get(file.path), pulls.get(file.path) ?? []));
    for (const sym of file.symbols) {alive.add(sym.id);}
  }
  const keep = (item) => {
    const maps = foldMaps.get(item.file);
    if (!maps || !maps.refMap[item.line]) {return false;}
    if (!alive.has(item.to) || (item.from !== null && item.from !== undefined && !alive.has(item.from))) {return false;}
    item.line = maps.refMap[item.line];
    return true;
  };
  index.calls = index.calls.filter(keep);
  index.refs = index.refs.filter(keep);
  index.review = plan.steps.map(({ key, sites, ...step }) => {
    const { anyMap } = foldMaps.get(step.file);
    return { ...step, startLine: anyMap[step.startLine], endLine: anyMap[step.endLine] };
  });
}

const WHOLE_BLOCK_MAX_LINES = 120;
const LONG_BLOCK_CONTEXT = 12;
const LOOSE_CONTEXT = 6;
const MIN_FOLD = 4;
const MAX_PULLED_SITES = 8;
const IMPORT_LINE_RE = /^\s*import\b/;
const TEST_PATH_RE = /(^|\/)(tests?|__tests__|e2e)\/|\.(test|spec)\.[cm]?[jt]sx?$/;

const byPath = (a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0);
const isBlock = (sym) => sym.kind === "function" || sym.kind === "method";

function innermostBlock(blocks, line) {
  let best = null;
  for (const b of blocks) {
    if (b.startLine <= line && line <= b.endLine && (!best || b.endLine - b.startLine < best.endLine - best.startLine)) {
      best = b;
    }
  }
  return best;
}

/** The lines worth showing around `line`: its whole function when short, otherwise nearby context. */
function contextRange(file, line, blocks = file.symbols.filter(isBlock)) {
  const block = innermostBlock(blocks, line);
  if (!block) {return [line - LOOSE_CONTEXT, line + LOOSE_CONTEXT];}
  if (block.endLine - block.startLine < WHOLE_BLOCK_MAX_LINES) {return [block.startLine, block.endLine];}
  return [line - LONG_BLOCK_CONTEXT, line + LONG_BLOCK_CONTEXT];
}

/**
 * Splits the change into review steps (a changed function, or a run of changed lines outside any function),
 * finds who uses each step from code the change did not touch, and orders the steps callee before caller.
 * Lines are display lines before folding.
 */
const stepOrder = (a, b) => byPath({ path: a.file }, { path: b.file }) || a.startLine - b.startLine || (a.key < b.key ? -1 : a.key > b.key ? 1 : 0);


const isTest = (step) => TEST_PATH_RE.test(step.file);


function planReview(index, changedFiles) {
  const steps = [];
  const keep = new Map();
  const stepOfSymbol = new Map();
  const stepAtLine = new Map();
  for (const file of changedFiles) {
    const count = file.lines.length;
    const blocks = file.symbols.filter(isBlock);
    const mask = new Uint8Array(count + 2);
    const owner = new Array(count + 2).fill(null);
    const local = new Map();
    let run = null;
    for (let n = 1; n <= count; n++) {
      const mark = file.diff[n - 1];
      if (mark === " ") {continue;}
      const [from, to] = contextRange(file, n, blocks);
      for (let k = Math.max(1, from); k <= Math.min(count, to); k++) {mask[k] = 1;}
      const block = innermostBlock(blocks, n);
      let step;
      if (block) {
        step = local.get(block.id);
        if (!step) {
          step = { key: block.id, id: block.id, file: file.path, startLine: block.startLine, endLine: block.endLine, title: block.name, symbol: block.id, added: 0, removed: 0 };
          local.set(block.id, step);
          stepOfSymbol.set(block.id, step);
        }
      } else {
        // imports, constants and other edits outside functions are one stop per file, not one per line
        if (!run) {
          run = { key: `${file.path}:${n}`, id: `${file.path}:${n}`, file: file.path, startLine: n, endLine: n, title: `${path.posix.basename(file.path)} (top level)`, added: 0, removed: 0 };
          local.set(run.key, run);
        }
        run.endLine = n;
        step = run;
      }
      if (mark === "+") {step.added++;}
      else {step.removed++;}
      owner[n] = step;
    }
    // lines of a step that did not change still belong to it, innermost step first
    const fileSteps = [...local.values()].sort((a, b) => b.endLine - b.startLine - (a.endLine - a.startLine));
    for (const step of fileSteps) {
      for (let k = step.startLine; k <= step.endLine; k++) {
        if (mask[k]) {owner[k] = step;}
      }
    }
    for (const sym of file.symbols) {
      const declared = sym.nameLine ?? sym.startLine;
      if (!stepOfSymbol.has(sym.id) && file.diff[declared - 1] === "+" && owner[declared]) {
        stepOfSymbol.set(sym.id, owner[declared]);
      }
    }
    keep.set(file.path, mask);
    stepAtLine.set(file.path, owner);
    steps.push(...local.values());
  }

  const linesOf = new Map(index.files.map((f) => [f.path, f.lines]));
  for (const step of steps) {
    step.calls = new Set();
    step.siteMap = new Map();
  }
  for (const ref of index.refs) {
    const target = stepOfSymbol.get(ref.to);
    if (!target) {continue;}
    const mask = keep.get(ref.file);
    // an import names the block without using it; the use below it is the site worth showing
    if (IMPORT_LINE_RE.test(linesOf.get(ref.file)?.[ref.line - 1] ?? "")) {continue;}
    if (mask && mask[ref.line]) {
      const caller = stepAtLine.get(ref.file)[ref.line];
      // note: a name match is a guess, and a guessed edge would reorder the whole review
      if (caller && caller !== target && !ref.inferred) {caller.calls.add(target);}
      continue;
    }
    const siteKey = `${ref.file}\0${ref.line}`;
    const known = target.siteMap.get(siteKey);
    if (!known || (known.inferred && !ref.inferred)) {
      target.siteMap.set(siteKey, { file: ref.file, line: ref.line, inferred: ref.inferred === true });
    }
  }
  for (const step of steps) {
    step.sites = [...step.siteMap.values()].sort(
      (a, b) => Number(a.inferred) - Number(b.inferred) || byPath({ path: a.file }, { path: b.file }) || a.line - b.line
    );
    step.callers = step.sites.length;
    delete step.siteMap;
  }
  steps.sort(stepOrder);

  // Tarjan emits a component only after everything it calls, which is the reading order wanted.
  const ordered = [];
  const state = new Map();
  const stack = [];
  let counter = 0;
  const visit = (node) => {
    const info = { index: counter, low: counter, onStack: true };
    counter++;
    state.set(node, info);
    stack.push(node);
    for (const next of [...node.calls].sort(stepOrder)) {
      const seen = state.get(next);
      if (!seen) {
        visit(next);
        info.low = Math.min(info.low, state.get(next).low);
      } else if (seen.onStack) {
        info.low = Math.min(info.low, seen.index);
      }
    }
    if (info.low !== info.index) {return;}
    const component = [];
    let member;
    do {
      member = stack.pop();
      state.get(member).onStack = false;
      component.push(member);
    } while (member !== node);
    ordered.push(...component.sort(stepOrder));
  };
  // start from product code so a test that happens to sort first does not decide the order
  for (const step of [...steps.filter((s) => !isTest(s)), ...steps.filter(isTest)]) {
    if (!state.has(step)) {visit(step);}
  }
  const final = [...ordered.filter((s) => !isTest(s)), ...ordered.filter(isTest)];
  const position = new Map(final.map((step, i) => [step, i]));
  for (const step of final) {
    step.calls = [...step.calls].sort((a, b) => position.get(a) - position.get(b)).map((callee) => callee.id);
  }
  return { steps: final, keep };
}

/**
 * Keeps only the lines in `keepMask` plus the `pulled` ranges (marked 'c'). Each run of dropped lines becomes
 * one `// ... N unchanged lines` line marked '~'. Returns old display line -> new display line: `refMap` is 0
 * for dropped lines, `anyMap` points dropped lines at their fold.
 */
function foldUnchanged(file, keepMask, pulled) {
  const count = file.lines.length;
  const keep = new Uint8Array(count + 2);
  if (keepMask) {keep.set(keepMask.subarray(0, count + 2));}
  const pulledLine = new Uint8Array(count + 2);
  for (const [from, to] of pulled) {
    for (let n = Math.max(1, from); n <= Math.min(count, to); n++) {
      if (!keep[n]) {pulledLine[n] = 1;}
      keep[n] = 1;
    }
  }
  // a fold that hides fewer lines than it costs to read is not worth it
  for (let n = 1; n <= count; ) {
    if (keep[n]) {
      n++;
      continue;
    }
    let end = n;
    while (end <= count && !keep[end]) {end++;}
    if (end - n < MIN_FOLD) {
      for (let k = n; k < end; k++) {keep[k] = 1;}
    }
    n = end;
  }

  const lines = [];
  const real = [];
  let marks = "";
  const refMap = new Int32Array(count + 2);
  const anyMap = new Int32Array(count + 2);
  for (let n = 1; n <= count; ) {
    if (keep[n]) {
      lines.push(file.lines[n - 1]);
      real.push(file.realLines[n - 1]);
      marks += pulledLine[n] && file.diff[n - 1] === " " ? "c" : file.diff[n - 1];
      refMap[n] = anyMap[n] = lines.length;
      n++;
      continue;
    }
    let end = n;
    while (end <= count && !keep[end]) {end++;}
    const indent = /^\s*/.exec(file.lines[end - 1] ?? "")[0];
    lines.push(`${indent}// ... ${end - n} unchanged lines`);
    real.push(0);
    marks += "~";
    for (let k = n; k < end; k++) {anyMap[k] = lines.length;}
    n = end;
  }
  file.symbols = file.symbols.filter((sym) => {
    let visible = false;
    for (let n = sym.startLine; n <= sym.endLine && !visible; n++) {visible = keep[n] === 1;}
    if (!visible) {return false;}
    if (sym.nameLine && !keep[sym.nameLine]) {
      delete sym.nameLine;
      delete sym.nameColumn;
      delete sym.nameEndColumn;
    } else if (sym.nameLine) {
      sym.nameLine = refMap[sym.nameLine];
    }
    sym.startLine = anyMap[sym.startLine];
    sym.endLine = anyMap[sym.endLine];
    return true;
  });
  file.lines = lines;
  file.realLines = real;
  file.diff = marks;
  return { refMap, anyMap };
}
