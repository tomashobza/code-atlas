import { callSite, indexWithGrammar, register } from "../tree-sitter.mjs";
import { wasmGrammar } from "../wasm-grammar.mjs";

const runtime = await wasmGrammar(import.meta.resolve("@lumis-sh/wasm-kotlin/tree-sitter-kotlin.wasm"));

const kotlin = {
  ...runtime,
  query: new URL("./tags.scm", import.meta.url),
  imports(node, scope) {
    const qualified = node.namedChildren.find((child) => child.type === "identifier")?.text;
    if (!qualified || node.text.includes("*")) {return;}
    const alias = node.namedChildren.find((child) => child.type === "import_alias")?.firstNamedChild?.text;
    register(scope.bindings, alias ?? qualified.split(".").at(-1), qualified);
  },
  call(node) {
    const callee = node.firstNamedChild;
    if (callee?.type === "simple_identifier") {return callSite(callee);}
    if (callee?.type === "navigation_expression" && callee.firstNamedChild?.type === "this_expression") {
      const member = callee.lastNamedChild?.firstNamedChild;
      if (member) {return callSite(member, "this");}
    }
    return null;
  },
  resolver(states) {
    const packages = new Map();
    for (const state of states.values()) {
      for (const [name, declaration] of state.root.declarations) {
        register(packages, [state.packageName, name].filter(Boolean).join("."), declaration);
      }
    }
    return (state, { scope, name, receiver }) => {
      for (let current = scope; current !== state.root; current = current.parent) {
        if (!receiver && current.bindings.has(name)) {return null;}
        if (current.declarations.has(name)) {return current.declarations.get(name);}
      }
      if (receiver) {return null;}
      const target = state.root.bindings.has(name)
        ? packages.get(state.root.bindings.get(name))
        : packages.get([state.packageName, name].filter(Boolean).join("."));
      return ["function", "class"].includes(target?.symbol.kind) ? target : null;
    };
  },
};

export const kotlinAdapter = {
  extensions: [".kt", ".kts"],
  index(root, paths) {
    return indexWithGrammar(root, paths, kotlin);
  },
};
