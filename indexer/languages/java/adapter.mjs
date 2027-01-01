import { indexWithGrammar } from "../tree-sitter.mjs";
import { java } from "./tree-sitter.mjs";

export const javaAdapter = {
  extensions: [".java"],
  index(root, paths) {
    return indexWithGrammar(root, paths, java);
  },
};
