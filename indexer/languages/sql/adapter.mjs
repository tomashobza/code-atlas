import { callSite, indexWithGrammar, register } from "../tree-sitter.mjs";
import { wasmGrammar } from "../wasm-grammar.mjs";

const runtime = await wasmGrammar(import.meta.resolve("@lumis-sh/wasm-sql/tree-sitter-sql.wasm"));

function objectName(node) {
  return ["database", "schema", "name"].flatMap((field) => {
    const text = node.parent.childForFieldName(field)?.text;
    if (!text) {return [];}
    return [text.startsWith('"') ? text.slice(1, -1).replaceAll('""', '"') : text.toLowerCase()];
  }).join(".");
}

const sql = {
  ...runtime,
  query: new URL("./tags.scm", import.meta.url),
  describe(node) {
    const declaration = node.parent.parent;
    return { declaration, label: objectName(node) };
  },
  reference(node) {
    const name = objectName(node);
    for (let parent = node.parent; parent; parent = parent.parent) {
      if (parent.type === "statement" && parent.namedChildren.some((child) => child.type === "cte" && child.firstNamedChild?.text.toLowerCase() === name)) {return null;}
    }
    return { ...callSite(node), name };
  },
  resolver(states) {
    const tables = new Map();
    for (const state of states.values()) {
      for (const [name, relation] of state.root.declarations) {
        register(tables, name, relation);
      }
    }
    return (_state, { name }) => tables.get(name);
  },
};

export const sqlAdapter = {
  extensions: [".sql"],
  index(root, paths) {
    return indexWithGrammar(root, paths, sql);
  },
};
