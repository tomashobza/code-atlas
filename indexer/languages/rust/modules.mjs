import fs from "node:fs";
import path from "node:path";

export function moduleLocation(root, file) {
  const parts = file.split("/");
  for (let i = parts.length - 2; i >= 0; i--) {
    if (parts[i] !== "src" ||
        !fs.existsSync(path.join(root, ...parts.slice(0, i), "Cargo.toml"))) {continue;}
    const source = parts.slice(i + 1);
    const stem = source.pop().slice(0, -3);
    const packageRoot = parts.slice(0, i).join("/");
    if (source[0] === "bin") {
      const binary = source[1] ?? stem;
      const module = source.slice(2);
      if (source.length > 1 && !["main", "mod"].includes(stem)) {module.push(stem);}
      return { crate: `${packageRoot}:bin:${binary}`, module };
    }
    if (!source.length && ["main", "lib"].includes(stem)) {
      return { crate: `${packageRoot}:${stem}`, module: [] };
    }
    if (stem !== "mod") {source.push(stem);}
    return { crate: packageRoot, module: source };
  }
  return { crate: file, module: [] };
}

export function resolvePath(module, segments) {
  const prefix = [...module];
  let offset = 0;
  if (segments[0] === "crate") {
    prefix.length = 0;
    offset++;
  } else if (segments[0] === "self") {
    offset++;
  } else {
    while (segments[offset] === "super") {
      if (!prefix.length) {return null;}
      prefix.pop();
      offset++;
    }
  }
  return [...prefix, ...segments.slice(offset)].join("::");
}
