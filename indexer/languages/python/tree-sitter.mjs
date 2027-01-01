import path from "node:path";
import grammar from "tree-sitter-python";
import { callSite, register } from "../tree-sitter.mjs";

function findModule(states, file, module) {
  const dots = module.match(/^\.+/)?.[0].length ?? 0;
  let dir = path.posix.dirname(file);
  for (let i = 1; i < dots; i++) {dir = path.posix.dirname(dir);}
  const suffix = module.slice(dots).replaceAll(".", "/");
  while (true) {
    const stem = path.posix.join(dir, suffix);
    const target = states.get(path.posix.join(stem, "__init__.py")) ?? states.get(stem + ".py");
    if (target || dots || dir === ".") {return target?.root;}
    dir = path.posix.dirname(dir);
  }
}

export const python = {
  grammar,
  query: new URL("./tags.scm", import.meta.url),
  imports(node, scope) {
    const module = node.childForFieldName("module_name")?.text;
    for (const item of node.childrenForFieldName("name")) {
      const name = item.childForFieldName("name")?.text ?? item.text;
      const alias = item.childForFieldName("alias")?.text;
      const local = alias ?? name.split(".")[0];
      register(scope.bindings, local, { module, name, alias });
    }
  },
  call(node) {
    if (node.type === "identifier") {return callSite(node);}
    const receiver = node.childForFieldName("object");
    if (!["identifier", "attribute"].includes(receiver?.type)) {return null;}
    return callSite(node.childForFieldName("attribute"), receiver.text);
  },
  resolver(states) {
    return (state, site) => {
      const local = site.receiver?.split(".")[0] ?? site.name;
      for (let scope = site.scope; scope; scope = scope.parent) {
        if (scope !== site.scope && scope.symbol?.kind === "class") {continue;}
        if (scope.bindings.has(local)) {
          const binding = scope.bindings.get(local);
          if (!binding || scope.declarations.has(local)) {return null;}
          const { module, name, alias } = binding;
          if (!module) {
            if (site.receiver !== (alias ?? name)) {return null;}
            return findModule(states, state.file, name)?.declarations.get(site.name);
          }
          if (!site.receiver) {return findModule(states, state.file, module)?.declarations.get(name);}
          if (site.receiver !== local) {return null;}
          const submodule = module + (module.endsWith(".") ? "" : ".") + name;
          return findModule(states, state.file, submodule)?.declarations.get(site.name);
        }
        if (scope.declarations.has(local)) {
          return site.receiver ? null : scope.declarations.get(local);
        }
      }
      return null;
    };
  },
};
