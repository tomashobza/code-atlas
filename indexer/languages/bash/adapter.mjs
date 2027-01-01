import path from "node:path";
import grammar from "tree-sitter-bash";
import { callSite, indexWithGrammar } from "../tree-sitter.mjs";

function sourcePath(command) {
  const argument = command.childrenForFieldName("argument")[0];
  if (!argument) {return null;}
  const anchored = /^"\$\(dirname "\$0"\)\/([\w./-]+)"$/.exec(argument.text)?.[1];
  if (anchored) {return anchored;}
  if (argument.type === "word" && /^[\w./-]+$/.test(argument.text)) {return argument.text;}
  if (["string", "raw_string"].includes(argument.type)) {
    return /^["']([\w./-]+)["']$/.exec(argument.text)?.[1] ?? null;
  }
  return null;
}

function resolver(states) {
  return (state, { name, scope, line }) => {
    const local = state.root.declarations.get(name);
    if (state.root.declarations.has(name)) {return local;}
    const targets = new Set();
    for (let current = scope; current; current = current.parent) {
      for (const [source, sourceLine] of current.bindings) {
        if (sourceLine > line || path.posix.isAbsolute(source)) {continue;}
        const target = states.get(path.posix.join(path.posix.dirname(state.file), source))
          ?.root.declarations.get(name);
        if (target) {targets.add(target);}
      }
    }
    return targets.size === 1 ? targets.values().next().value : null;
  };
}

const bash = {
  grammar,
  query: new URL("./tags.scm", import.meta.url),
  imports(node, scope) {
    const source = sourcePath(node);
    if (source) {scope.bindings.set(source, node.startPosition.row + 1);}
  },
  call(node) {
    if (["source", "."].includes(node.text)) {return null;}
    return callSite(node);
  },
  resolver,
};

export const bashAdapter = {
  extensions: [".sh", ".bash"],
  index(root, paths) {
    return indexWithGrammar(root, paths, bash);
  },
};
