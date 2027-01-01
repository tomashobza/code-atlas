import grammar from "tree-sitter-rust";
import { callSite, register } from "../tree-sitter.mjs";
import { moduleLocation, resolvePath } from "./modules.mjs";

function addUse(node, prefix, bindings) {
  switch (node.type) {
    case "use_list":
      for (const child of node.namedChildren) {addUse(child, prefix, bindings);}
      break;
    case "scoped_use_list": {
      const path = node.childForFieldName("path");
      addUse(node.childForFieldName("list"), path ? [...prefix, ...path.text.split("::")] : prefix, bindings);
      break;
    }
    case "use_as_clause": {
      const path = node.childForFieldName("path").text;
      register(bindings, node.childForFieldName("alias").text, path === "self" ? prefix : [...prefix, ...path.split("::")]);
      break;
    }
    case "identifier":
    case "scoped_identifier":
    case "self": {
      const parts = node.type === "self" ? prefix : [...prefix, ...node.text.split("::")];
      if (parts.length) {register(bindings, parts.at(-1), parts);}
      break;
    }
    default:
      break;
  }
}

function scopesInModule(module, names, targets) {
  for (const [name, declaration] of names) {
    const qualified = [...module, name];
    if (declaration?.symbol.kind === "module") {
      scopesInModule(qualified, declaration.declarations, targets);
    } else {
      register(targets, qualified.join("::"), declaration?.symbol.kind === "function" ? declaration : null);
    }
  }
}

const sharedCrate = (crate) => /:(main|lib)$/.test(crate) ? crate.slice(0, crate.lastIndexOf(":")) : null;
const key = (crate, name) => JSON.stringify([crate, name]);

export const rust = {
  grammar,
  query: new URL("./tags.scm", import.meta.url),
  describe(node) {
    const implementation = node.parent.parent?.parent;
    if (implementation?.type !== "impl_item") {return {};}
    let receiver = implementation.childForFieldName("type");
    if (receiver?.type === "generic_type") {receiver = receiver.childForFieldName("type");}
    const label = receiver?.text.split("::").at(-1);
    return { kind: "method", label: label ? `${label}::${node.text}` : node.text };
  },
  imports(node, scope) {
    addUse(node, [], scope.bindings);
  },
  call(node) {
    const callee = node.type === "generic_function" ? node.childForFieldName("function") : node;
    if (callee?.type === "identifier") {return callSite(callee);}
    if (callee?.type !== "scoped_identifier") {return null;}
    const receiver = callee.childForFieldName("path");
    const name = callee.childForFieldName("name");
    return receiver && name ? callSite(name, receiver.text) : null;
  },
  resolver(states, root) {
    const locations = new Map();
    const targets = new Map();
    for (const state of states.values()) {
      const location = moduleLocation(root, state.file);
      locations.set(state.file, location);
      const local = new Map();
      scopesInModule(location.module, state.root.declarations, local);
      for (const [name, target] of local) {
        register(targets, key(location.crate, name), target);
        const shared = sharedCrate(location.crate);
        if (shared !== null) {register(targets, key(shared, name), target);}
      }
    }
    return (state, { scope, name, receiver }) => {
      const { crate, module } = locations.get(state.file);
      let segments = receiver ? [...receiver.split("::"), name] : [name];
      const nested = [];
      let current = scope;
      while (current?.symbol && current.symbol.kind !== "module") {
        if (current.bindings.has(segments[0]) || current.declarations.has(segments[0])) {return null;}
        current = current.parent;
      }
      const alias = current?.bindings.get(segments[0]);
      if (alias) {segments = [...alias, ...segments.slice(1)];}
      else if (current?.bindings.has(segments[0])) {return null;}
      while (current?.symbol?.kind === "module") {
        nested.unshift(current.symbol.name);
        current = current.parent;
      }
      const qualified = resolvePath([...module, ...nested], segments);
      if (!qualified) {return null;}
      const local = key(crate, qualified);
      return targets.has(local) ? targets.get(local) : targets.get(key(sharedCrate(crate), qualified));
    };
  },
};
