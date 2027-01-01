import path from "node:path";
import cGrammar from "tree-sitter-c";
import cppGrammar from "tree-sitter-cpp";
import { callSite, indexWithGrammars } from "../tree-sitter.mjs";

const cExtensions = new Set([".c", ".h"]);
const headers = new Set([".h", ".hh", ".hpp", ".hxx", ".h++", ".ipp", ".tpp"]);

const common = {
  recover: true,
  fileSymbol(file) {
    if (!headers.has(path.extname(file.path).toLowerCase())) {return null;}
    return {
      id: `${file.path}#<header>`, name: path.posix.basename(file.path), kind: "file",
      startLine: 1, endLine: file.lines.length,
    };
  },
  describe(node) {
    const declarator = node.parent.type === "qualified_identifier" ? node.parent.parent : node.parent;
    if (declarator.type !== "function_declarator") {return {};}
    let declaration = declarator.parent;
    while (["pointer_declarator", "reference_declarator", "parenthesized_declarator"].includes(declaration?.type)) {
      declaration = declaration.parent;
    }
    if (declaration?.type === "function_definition") {
      const qualifier = node.parent.type === "qualified_identifier" ? node.parent.childForFieldName("scope")?.text : null;
      return { declaration, kind: node.type === "field_identifier" ? "method" : undefined,
        label: qualifier ? `${qualifier}::${node.text}` : node.text };
    }
    if (["declaration", "field_declaration"].includes(declaration?.type)) {
      return { declaration, kind: "prototype", scoped: false };
    }
    return { skip: true };
  },
  reference(node) {
    const content = node.firstNamedChild;
    if (content?.type !== "string_content") {return null;}
    return callSite(content);
  },
  resolver(states) {
    return (state, { name }) => {
      if (path.posix.isAbsolute(name)) {return null;}
      const relative = path.posix.join(path.posix.dirname(state.file), name);
      return (states.get(relative) ?? states.get(name))?.fileSymbol;
    };
  },
};

export const cAdapter = {
  extensions: [".c", ".h", ".cc", ".cpp", ".cxx", ".c++", ".hh", ".hpp", ".hxx", ".h++", ".ipp", ".tpp"],
  index(root, paths) {
    const cFiles = paths.filter((file) => cExtensions.has(path.extname(file).toLowerCase()) && !file.endsWith(".C"));
    const cSet = new Set(cFiles);
    const cppFiles = paths.filter((file) => !cSet.has(file));
    return indexWithGrammars(root, [
      { ...common, grammar: cGrammar, query: new URL("./c.scm", import.meta.url), paths: cFiles },
      { ...common, grammar: cppGrammar, query: new URL("./cpp.scm", import.meta.url), paths: cppFiles },
    ], (states) => common.resolver(states));
  },
};
