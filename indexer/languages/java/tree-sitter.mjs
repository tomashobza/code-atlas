import grammar from "tree-sitter-java";
import { callSite, register } from "../tree-sitter.mjs";

export const java = {
  grammar,
  query: new URL("./tags.scm", import.meta.url),
  imports(node, scope) {
    if (!node.parent.children.some((part) => ["static", "asterisk"].includes(part.type))) {
      scope.bindings.set(node.text.split(".").at(-1), node.text);
    }
  },
  call(node) {
    const receiver = node.parent.childForFieldName("object");
    if (receiver && !["this", "identifier", "field_access"].includes(receiver.type)) {return null;}
    return callSite(node, receiver?.text);
  },
  resolver(states) {
    const types = new Map();
    for (const state of states.values()) {
      for (const [name, type] of state.root.declarations) {
        register(types, [state.packageName, name].filter(Boolean).join("."), type);
      }
    }
    return (state, { scope, name, receiver }) => {
      if (scope.symbol?.kind !== "method") {return null;}
      if (!receiver || receiver === "this") {return scope.parent.declarations.get(name);}
      if (scope.bindings.has(receiver) || scope.parent.bindings.has(receiver)) {return null;}
      const local = [state.packageName, receiver].filter(Boolean).join(".");
      const qualified = state.root.bindings.get(receiver) ?? (types.has(local) ? local : receiver);
      const method = types.get(qualified)?.declarations.get(name);
      return method?.isStatic ? method : null;
    };
  },
};
