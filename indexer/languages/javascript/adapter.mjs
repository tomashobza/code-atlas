import { indexJavaScript } from "./index-project.mjs";

const extensions = [
  ".js",
  ".mjs",
  ".cjs",
  ".jsx",
  ".ts",
  ".mts",
  ".cts",
  ".tsx",
];

export const javascriptAdapter = {
  extensions,
  index: indexJavaScript,
};
