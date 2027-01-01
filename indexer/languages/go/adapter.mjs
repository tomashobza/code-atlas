import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("./index_project.go", import.meta.url));

export const goAdapter = {
  extensions: [".go"],
  index(root, paths) {
    const result = spawnSync("go", ["run", script, root], {
      cwd: fileURLToPath(new URL(".", import.meta.url)),
      env: {
        ...process.env,
        GO111MODULE: "off",
        GOENV: "off",
        GOFLAGS: "",
        GOTOOLCHAIN: "local",
        GOPROXY: "off",
        GOWORK: "off",
      },
      input: JSON.stringify(paths),
      encoding: "utf8",
      maxBuffer: 128 * 1024 * 1024,
    });
    if (result.error?.code === "ENOENT") {
      console.error("Go files were skipped because the go executable is unavailable.");
      return { files: [], calls: [], refs: [] };
    }
    if (result.error || result.status !== 0) {
      throw new Error("Go indexing failed", {
        cause: result.error ?? new Error(result.stderr || String(result.signal)),
      });
    }
    return JSON.parse(result.stdout);
  },
};
