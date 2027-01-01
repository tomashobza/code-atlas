import { indexWithGrammar } from "../tree-sitter.mjs";
import { python } from "./tree-sitter.mjs";

export const pythonAdapter = {
  extensions: [".py"],
  index(root, paths) {
    return indexWithGrammar(root, paths, python);
  },
};
