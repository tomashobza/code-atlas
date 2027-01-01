import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const typeKinds = {
  class: "class", struct: "struct", enum: "enum",
  actor: "class", extension: "type",
};
const functionNodes = new Set(["function_declaration", "protocol_function_declaration"]);

function* descendants(node, stopAtFunctions = false) {
  yield node;
  if (stopAtFunctions && functionNodes.has(node.type)) {return;}
  for (const child of node.namedChildren) {yield* descendants(child, stopAtFunctions);}
}

function moduleName(file) {
  const match = /^(.*?)(?:^|\/)(Sources|Tests)\/([^/]+)\//.exec(file);
  return match ? match.slice(1).join("/") : "";
}

function propertyNames(node) {
  return node.childrenForFieldName("name").flatMap((pattern) =>
    [...descendants(pattern)].flatMap((part) => {
      const bound = part.childForFieldName("bound_identifier");
      return bound ? [bound] : [];
    })
  );
}

function collectFile(file, source, parser) {
  const lines = source.split(/\r?\n/);
  const symbols = [];
  const targets = [];
  const sites = [];
  const ids = new Set();
  const tree = parser.parse(source);

  function add(node, name, kind, parent, target = null) {
    const qualified = [parent, name.text].filter(Boolean).join(".");
    const base = `${file}#${qualified}`;
    let id = base;
    for (let suffix = 2; ids.has(id); suffix++) {id = `${base}@${suffix}`;}
    ids.add(id);
    symbols.push({
      id, name: name.text, kind,
      startLine: node.startPosition.row + 1,
      endLine: Math.max(node.startPosition.row + 1, node.endPosition.row + (node.endPosition.column > 0 ? 1 : 0)),
      nameLine: name.startPosition.row + 1,
      nameColumn: name.startPosition.column,
      nameEndColumn: name.endPosition.column,
    });
    if (target !== null) {targets.push([target, id]);}
    return id;
  }

  function collectBody(body, owner, type, bindings, isStatic) {
    if (!body) {return;}
    for (const node of descendants(body, true)) {
      if (node.type !== "call_expression") {continue;}
      const callee = node.firstNamedChild;
      let member = callee;
      let keys;
      if (callee?.type === "simple_identifier") {
        if (bindings.has(callee.text)) {continue;}
        keys = type ? [`${type}.${callee.text}`, callee.text] : [callee.text];
      } else if (callee?.type === "navigation_expression") {
        const receiver = callee.childForFieldName("target");
        member = callee.childForFieldName("suffix")?.childForFieldName("suffix");
        if (!member || member.type !== "simple_identifier") {continue;}
        if (receiver?.type === "self_expression" && type) {
          keys = [`${type}.${member.text}`];
        } else if (receiver?.type === "simple_identifier" && !bindings.has(receiver.text)) {
          keys = [`${receiver.text === "Self" ? type : receiver.text}.${member.text}:static`];
        }
      }
      if (!keys?.length) {continue;}
      if (isStatic) {keys = keys.map((key) => key.includes(".") && !key.endsWith(":static") ? `${key}:static` : key);}
      sites.push({
        keys, from: owner, file, line: member.startPosition.row + 1,
        column: member.startPosition.column, endColumn: member.endPosition.column,
      });
    }
  }

  function visit(container, type = null) {
    const fields = new Set(container.namedChildren.flatMap((node) =>
      node.type === "property_declaration" ? propertyNames(node).map((name) => name.text) : []
    ));
    for (const node of container.namedChildren) {
      const name = node.childForFieldName("name");
      if (node.type === "class_declaration" || node.type === "protocol_declaration") {
        if (!name || name.startPosition.row !== name.endPosition.row) {continue;}
        const keyword = node.childForFieldName("declaration_kind")?.text;
        const body = node.childForFieldName("body");
        const kind = node.type === "protocol_declaration" ? "interface" : typeKinds[keyword];
        if (!kind) {continue;}
        add(node, name, kind, type);
        if (body) {visit(body, [type, name.text].filter(Boolean).join("."));}
      } else if (functionNodes.has(node.type) || node.type === "init_declaration") {
        const token = name ?? node.children.find((child) => child.type === "init");
        if (!token || token.isMissing) {continue;}
        const body = node.childForFieldName("body");
        const modifiers = node.namedChildren.find((child) => child.type === "modifiers");
        const isStatic = modifiers && /\b(static|class)\b/.test(modifiers.text);
        const qualified = [type, token.text].filter(Boolean).join(".");
        const kind = type ? "method" : "function";
        const key = node.type === "init_declaration" ? null : qualified + (isStatic ? ":static" : "");
        const owner = add(node, token, kind, type, key);
        const bindings = new Set(fields);
        for (const child of descendants(node)) {
          if (child.type === "simple_identifier" && ["parameter", "lambda_parameter"].includes(child.parent?.type)) {
            bindings.add(child.text);
          }
          if (child.type === "pattern" || (child.type === "function_declaration" && child.id !== node.id)) {
            const binding = child.childForFieldName("bound_identifier") ?? child.childForFieldName("name");
            if (binding) {bindings.add(binding.text);}
          }
        }
        collectBody(body, owner, type, bindings, isStatic);
      } else if (node.type === "property_declaration") {
        for (const property of propertyNames(node)) {add(node, property, type ? "property" : "variable", type);}
      } else if (node.type === "typealias_declaration" && name) {
        add(node, name, "type", type);
      }
    }
  }

  visit(tree.rootNode);
  return { file: { path: file, lines, symbols }, targets, sites };
}

const key = (module, name) => JSON.stringify([module, name]);


export function indexSwift(root, paths) {
  const Parser = require("tree-sitter");
  const parser = new Parser();
  parser.setLanguage(require("tree-sitter-swift"));
  const files = [];
  const sites = [];
  const targets = new Map();
  for (const file of paths) {
    let source;
    try {
      source = fs.readFileSync(path.join(root, file), "utf8");
    } catch {
      continue;
    }
    const result = collectFile(file, source, parser);
    files.push(result.file);
    const module = moduleName(file);
    for (const [name, id] of result.targets) {
      const qualified = key(module, name);
      targets.set(qualified, targets.has(qualified) ? null : id);
    }
    for (const site of result.sites) {sites.push(site);}
  }

  const calls = [];
  for (const { keys, ...site } of sites) {
    const module = moduleName(site.file);
    const qualified = keys.map((name) => key(module, name)).find((candidate) => targets.has(candidate));
    const to = targets.get(qualified);
    if (to) {calls.push({ ...site, to });}
  }
  return { files, calls, refs: [...calls] };
}
