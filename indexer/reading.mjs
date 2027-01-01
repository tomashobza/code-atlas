import { evidence } from "./evidence.mjs";

const keyOf = (item) => `${item.role}|${item.file.path}|${item.start}|${item.end}`;

function innermostCallable(symbols, line) {
  let best = null;
  for (const s of symbols) {
    if (s.kind !== "function" && s.kind !== "method" && s.kind !== "property") {continue;}
    if (s.startLine <= line && line <= s.endLine) {
      if (!best || s.endLine - s.startLine < best.endLine - best.startLine) {best = s;}
    }
  }
  return best;
}

// Keep the returned implementation beside its caller when prioritizing changed lines.
function select(items, file) {
  const groups = [];
  for (const item of items) {
    if (item.role === "returns") {groups.at(-1).push(item);}
    else {groups.push([item]);}
  }
  const changed = ([item]) => file.diff?.[item.anchor - 1] === "+" ? 1 : 0;
  const budget = { caller: 3, state: 5, use: 6 };
  const selected = new Set(groups.slice().sort((a, b) => changed(b) - changed(a))
    .filter(([item]) => budget[item.role]-- > 0));
  return groups.filter(group => selected.has(group)).flat();
}

// Copy spans before unchanged files disappear and the diff folds lines away.
export function attachReading(index, steps) {
  const files = new Map(index.files.map(f => [f.path, f]));
  const symbols = new Map();
  for (const file of index.files) {
    for (const symbol of file.symbols) {symbols.set(symbol.id, { file, symbol });}
  }
  const callsByFrom = new Map();
  for (const call of index.calls ?? []) {
    if (call.inferred || !call.from) {continue;}
    let list = callsByFrom.get(call.from);
    if (!list) {callsByFrom.set(call.from, list = []);}
    list.push(call);
  }
  for (const list of callsByFrom.values()) {
    list.sort((a, b) => a.line - b.line || (a.column ?? 0) - (b.column ?? 0));
  }

  const entries = [];
  const entriesBySpan = new Map();
  for (const step of steps) {
    if (!step.symbol) {continue;}
    const file = files.get(step.file);
    const symbol = file?.symbols.find(s => s.id === step.symbol);
    if (!symbol) {continue;}
    const items = evidence(index, symbol, file);
    const seen = new Map(items.map(item => [keyOf(item), item]));
    const astUses = items.filter(item => item.methodCall);

    for (const call of callsByFrom.get(symbol.id) ?? []) {
      if (call.file !== file.path || file.diff?.[call.line - 1] === "-") {continue;}
      const target = symbols.get(call.to);
      if (!target || (target.symbol.kind !== "function" && target.symbol.kind !== "method")) {continue;}
      if (
        target.symbol.id === symbol.id ||
        (target.file === file && target.symbol.startLine === symbol.startLine && target.symbol.endLine === symbol.endLine)
      ) {continue;}
      const useItem = {
        role: "use",
        title: target.symbol.name,
        file: target.file,
        start: target.symbol.startLine,
        end: target.symbol.endLine,
        line: target.symbol.nameLine ?? target.symbol.startLine,
        anchor: call.line,
      };
      const k = keyOf(useItem);
      const existing = seen.get(k);
      if (existing) {
        if (file.diff?.[existing.anchor - 1] !== "+" && file.diff?.[call.line - 1] === "+") {
          existing.anchor = call.line;
        }
      } else {
        seen.set(k, useItem);
        items.push(useItem);
      }
    }

    const entry = { step, file, symbol, items, seen, astUses };
    entries.push(entry);
    const spanKey = `${file.path}|${symbol.startLine}|${symbol.endLine}`;
    let list = entriesBySpan.get(spanKey);
    if (!list) {entriesBySpan.set(spanKey, list = []);}
    list.push(entry);
  }

  // Reverse AST-resolved `this.field.method` uses to caller evidence before budgeting.
  for (const entry of entries) {
    for (const use of entry.astUses) {
      const callees = entriesBySpan.get(`${use.file.path}|${use.start}|${use.end}`);
      if (!callees) {continue;}
      const enc = innermostCallable(entry.file.symbols, use.anchor) ?? entry.symbol;
      for (const callee of callees) {
        if (entry.file === callee.file && enc.startLine === callee.symbol.startLine && enc.endLine === callee.symbol.endLine) {
          continue;
        }
        const callerItem = {
          role: "caller",
          title: enc.name,
          file: entry.file,
          start: enc.startLine,
          end: enc.endLine,
          line: use.anchor,
          anchor: callee.symbol.nameLine ?? callee.symbol.startLine,
        };
        const k = keyOf(callerItem);
        if (!callee.seen.has(k)) {
          callee.seen.set(k, callerItem);
          callee.items.push(callerItem);
        }
      }
    }
  }

  for (const { step, file, items } of entries) {
    const { startLine: start, endLine: end } = step;
    const marks = file.diff.slice(start - 1, end);
    const line = start + (marks.includes("+") ? marks.indexOf("+") : Math.max(0, marks.indexOf("-")));
    const focus = { role: "focus", title: step.title, file, start, end, line, anchor: line };
    const selected = select(items, file);
    if (selected.length < items.length) {step.omittedEvidence = items.length - selected.length;}
    step.reading = [focus, ...selected].map(item => {
      const { role, title, file: source, line } = item;
      const radius = role === "state" ? 3 : 200;
      const firstLine = role === "focus" ? start : Math.max(item.start, line - radius);
      const lastLine = role === "focus" ? end : Math.min(item.end, line + radius);
      const lines = source.lines.slice(firstLine - 1, lastLine);
      return {
        role, title, file: source.path, lines,
        ...(item.stateLabel && { stateLabel: item.stateLabel }),
        diff: source.diff?.slice(firstLine - 1, lastLine) ?? " ".repeat(lines.length),
        firstLine, highlightLine: line, anchorLine: item.anchor,
        realLine: source.realLines?.[line - 1] || line,
      };
    });
  }
}
