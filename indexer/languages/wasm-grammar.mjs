import { fileURLToPath } from "node:url";
import { Language, Parser, Query } from "web-tree-sitter";

await Parser.init();

export async function wasmGrammar(url) {
  return { grammar: await Language.load(fileURLToPath(url)), runtime: { Parser, Query } };
}
