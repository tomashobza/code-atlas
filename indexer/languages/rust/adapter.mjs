import { indexWithGrammar } from "../tree-sitter.mjs";
import { rust } from "./tree-sitter.mjs";

export const rustAdapter = {
  extensions: [".rs"],
  index(root, paths) {
    return indexWithGrammar(root, paths, rust);
  },
};
