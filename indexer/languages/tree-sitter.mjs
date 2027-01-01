import fs from "node:fs";
import path from "node:path";
import Parser from "tree-sitter";

function scope(parent, symbol) {
  return { parent, symbol, bindings: new Map(), declarations: new Map() };
}

export function register(map, name, value) {
  map.set(name, map.has(name) ? null : value);
}

function collect(parser, query, file, source, language) {
  const tree = parser.parse(source, null, { bufferSize: Math.max(32_768, source.length * 2 + 2) });
  const result = { path: file, lines: source.split(/\r?\n/), symbols: [] };
  const root = scope(null, null);
  const state = { file, root, result, sites: [], packageName: "" };
  if (!tree) {return state;}
  if (tree.rootNode.hasError && !language.recover) {
    tree.delete?.();
    return state;
  }
  const fileSymbol = language.fileSymbol?.(result);
  if (fileSymbol) {
    result.symbols.push(fileSymbol);
    state.fileSymbol = { symbol: fileSymbol };
  }
  const stack = [];
  const ids = new Set();
  for (const { name, node } of query.captures(tree.rootNode)) {
    if (name.startsWith("_")) {continue;}
    while (stack.length && node.startIndex >= stack.at(-1).end) {stack.pop();}
    const current = stack.at(-1)?.scope ?? root;
    if (name === "call" || name === "reference") {
      const site = name === "call" ? language.call(node) : language.reference(node);
      if (site) {state.sites.push({ ...site, scope: current, referenceOnly: name === "reference" });}
    } else if (name === "binding") {
      current.bindings.set(node.text, null);
    } else if (name === "package") {
      state.packageName = node.text;
    } else if (name === "import") {
      language.imports(node, current);
    } else {
      const description = language.describe?.(node) ?? {};
      if (description.skip) {continue;}
      const declaration = description.declaration ?? node.parent;
      const range = declaration.parent?.type === "decorated_definition" ? declaration.parent : declaration;
      const parent = current.symbol;
      const defaultKind = name === "function" && parent?.kind === "class" ? "method" : name;
      const { kind = defaultKind, label = node.text } = description;
      const base = parent ? `${parent.id}.${label}` : `${file}#${label}`;
      const line = node.startPosition.row + 1;
      let id = base;
      for (let n = 2; ids.has(id); n++) {id = `${base}@${line}_${n}`;}
      ids.add(id);
      const symbol = {
        id, name: label, kind, startLine: range.startPosition.row + 1,
        endLine: range.endPosition.row + 1, nameLine: line,
        nameColumn: node.startPosition.column, nameEndColumn: node.endPosition.column,
      };
      result.symbols.push(symbol);
      const child = scope(current, symbol);
      child.isStatic = declaration.firstNamedChild?.type === "modifiers" &&
        /\bstatic\b/.test(declaration.firstNamedChild.text);
      register(current.declarations, symbol.name, child);
      if (description.scoped ?? !["variable", "constant"].includes(kind)) {
        stack.push({ end: declaration.endIndex, scope: child });
      }
    }
  }
  tree.delete?.();
  return state;
}

export function indexWithGrammar(root, paths, language) {
  return indexWithGrammars(root, [{ ...language, paths }], language.resolver);
}

export function indexWithGrammars(root, inputs, resolver) {
  const states = new Map();
  for (const language of inputs) {
    if (!language.paths.length) {continue;}
    const parser = language.runtime ? new language.runtime.Parser() : new Parser();
    parser.setLanguage(language.grammar);
    const Query = language.runtime?.Query ?? Parser.Query;
    const query = new Query(language.grammar, fs.readFileSync(language.query, "utf8"));
    for (const file of language.paths) {
      let source;
      try {
        source = fs.readFileSync(path.join(root, file), "utf8");
      } catch {continue;}
      states.set(file, collect(parser, query, file, source, language));
    }
    query.delete?.();
    parser.delete?.();
  }
  const resolve = resolver(states, root);
  const files = [];
  const calls = [];
  const refs = [];
  for (const state of states.values()) {
    files.push(state.result);
    for (const site of state.sites) {
      const target = resolve(state, site);
      if (!target?.symbol) {continue;}
      const edge = {
        from: site.scope.symbol?.id ?? null, to: target.symbol.id, file: state.file,
        line: site.line, column: site.column, endColumn: site.endColumn,
      };
      refs.push(edge);
      if (edge.from && !site.referenceOnly) {calls.push(edge);}
    }
  }
  return { files, calls, refs };
}

export function callSite(token, receiver) {
  return {
    receiver, name: token.text, line: token.startPosition.row + 1,
    column: token.startPosition.column, endColumn: token.endPosition.column,
  };
}
