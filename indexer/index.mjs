import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { parseSync, visitorKeys } from "oxc-parser";

const SUPPORTED_EXTS = new Set([
  ".js",
  ".mjs",
  ".cjs",
  ".jsx",
  ".ts",
  ".mts",
  ".cts",
  ".tsx",
]);

const SKIP_DIRS = new Set([
  "node_modules",
  "dist",
  "build",
  "out",
  "coverage",
  "vendor",
  "generated",
  "__generated__",
  "target",
]);

const RESOLVE_EXTS = [".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"];

const JS_TO_TS_EXTS = {
  ".js": [".ts", ".tsx", ".js", ".jsx"],
  ".jsx": [".tsx", ".jsx"],
  ".mjs": [".mts", ".mjs"],
  ".cjs": [".cts", ".cjs"],
};

const SKIP_FILE_RE =
  /(?:\.d\.[cm]?ts|\.min\.[cm]?js|\.bundle\.[cm]?js|\.chunk\.[cm]?js|\.generated\.[^.]+|\.gen\.[^.]+)$/i;

const TYPE_ONLY_KEYS = new Set([
  "typeAnnotation",
  "typeParameters",
  "typeArguments",
  "returnType",
  "implements",
  "superTypeArguments",
]);

function isSkippedFile(name) {
  if (SKIP_FILE_RE.test(name)) return true;
  return !SUPPORTED_EXTS.has(path.extname(name).toLowerCase());
}

function discoverFiles(rootDir) {
  const results = [];

  function walk(dir, relPrefix) {
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const name = entry.name;
      if (entry.isDirectory()) {
        if (name.startsWith(".") || SKIP_DIRS.has(name)) continue;
        walk(path.join(dir, name), relPrefix ? `${relPrefix}/${name}` : name);
      } else if (entry.isFile()) {
        if (isSkippedFile(name)) continue;
        results.push(relPrefix ? `${relPrefix}/${name}` : name);
      }
    }
  }

  walk(rootDir, "");
  results.sort();
  return results;
}

function buildLineIndex(source) {
  const lineStarts = [0];
  for (let i = 0; i < source.length; i++) {
    if (source.charCodeAt(i) === 10) lineStarts.push(i + 1);
  }
  const lines = source.split(/\r?\n/);

  function posAt(offset) {
    let lo = 0;
    let hi = lineStarts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (lineStarts[mid] <= offset) lo = mid;
      else hi = mid - 1;
    }
    return { line: lo + 1, column: offset - lineStarts[lo] };
  }

  function lineRange(start, end) {
    const startLine = posAt(start).line;
    const endLine = end > start ? posAt(end - 1).line : startLine;
    return { startLine, endLine };
  }

  function tokenSpan(start, end) {
    const s = posAt(start);
    const e = posAt(end);
    const endColumn =
      e.line === s.line ? e.column : lines[s.line - 1]?.length ?? s.column;
    return { line: s.line, column: s.column, endColumn };
  }

  return { lines, lineRange, tokenSpan };
}

function parseSource(relPath, source) {
  let res = parseSync(relPath, source);
  if (res.errors.length > 0) {
    const ext = path.extname(relPath).toLowerCase();
    if (ext === ".js" || ext === ".mjs" || ext === ".cjs") {
      const jsxRes = parseSync(relPath, source, { lang: "jsx" });
      if (jsxRes.errors.length < res.errors.length) res = jsxRes;
    }
  }
  return res;
}

function unwrapExpr(node) {
  let cur = node;
  while (
    cur &&
    (cur.type === "ParenthesizedExpression" ||
      cur.type === "TSAsExpression" ||
      cur.type === "TSSatisfiesExpression" ||
      cur.type === "TSNonNullExpression" ||
      cur.type === "TSTypeAssertion")
  ) {
    cur = cur.expression;
  }
  return cur;
}

function isFunctionExpr(node) {
  const u = unwrapExpr(node);
  return (
    u != null &&
    (u.type === "FunctionExpression" || u.type === "ArrowFunctionExpression")
  );
}

function getPropertyKeyName(node) {
  if (!node || node.computed) return null;
  if (node.key?.type === "Identifier") return node.key.name;
  if (node.key?.type === "PrivateIdentifier") return `#${node.key.name}`;
  return null;
}

function resolveRelativeSpecifier(fromFile, specifier, fileSet) {
  if (!specifier.startsWith("./") && !specifier.startsWith("../")) return null;
  const baseDir = path.posix.dirname(fromFile);
  const raw = path.posix.normalize(
    baseDir === "." ? specifier : `${baseDir}/${specifier}`
  );
  if (raw.startsWith("../") || raw === "..") return null;

  if (fileSet.has(raw)) return raw;

  const ext = path.posix.extname(raw).toLowerCase();
  if (ext && JS_TO_TS_EXTS[ext]) {
    const stem = raw.slice(0, -ext.length);
    for (const candidateExt of JS_TO_TS_EXTS[ext]) {
      const candidate = stem + candidateExt;
      if (fileSet.has(candidate)) return candidate;
    }
  }

  for (const candidateExt of RESOLVE_EXTS) {
    const candidate = raw + candidateExt;
    if (fileSet.has(candidate)) return candidate;
  }

  for (const candidateExt of RESOLVE_EXTS) {
    const candidate = `${raw}/index${candidateExt}`;
    if (fileSet.has(candidate)) return candidate;
  }

  return null;
}

function collectPatternNames(pattern, out) {
  if (!pattern) return;
  switch (pattern.type) {
    case "Identifier":
      out.push(pattern.name);
      break;
    case "AssignmentPattern":
      collectPatternNames(pattern.left, out);
      break;
    case "RestElement":
      collectPatternNames(pattern.argument, out);
      break;
    case "ArrayPattern":
      for (const el of pattern.elements) collectPatternNames(el, out);
      break;
    case "ObjectPattern":
      for (const prop of pattern.properties) {
        if (prop.type === "RestElement") collectPatternNames(prop.argument, out);
        else collectPatternNames(prop.value, out);
      }
      break;
  }
}

function walkAstChildren(node, visit) {
  const keys = visitorKeys[node.type];
  if (!keys) return;
  for (const key of keys) {
    if (TYPE_ONLY_KEYS.has(key)) continue;
    const child = node[key];
    if (!child) continue;
    if (Array.isArray(child)) {
      for (const item of child) {
        if (item && typeof item.type === "string") visit(item);
      }
    } else if (typeof child.type === "string") {
      visit(child);
    }
  }
}

function collectFileSymbols(relPath, program, lineRange) {
  const symbols = [];
  const usedIds = new Set();
  const nodeToSymbol = new WeakMap();
  const topLevelSymbols = new Map();
  const classMembers = new Map();
  let defaultExportSymbolId = null;

  function allocSymbol(baseId, name, kind, start, end) {
    const { startLine, endLine } = lineRange(start, end);
    let id = baseId;
    if (usedIds.has(id)) {
      id = `${baseId}@${startLine}`;
      let n = 2;
      while (usedIds.has(id)) {
        id = `${baseId}@${startLine}_${n++}`;
      }
    }
    usedIds.add(id);
    const sym = { id, name, kind, startLine, endLine };
    symbols.push(sym);
    return sym;
  }

  function visit(node, parentId, isTopLevel) {
    if (!node || typeof node.type !== "string") return;

    if (node.type === "ExportNamedDeclaration") {
      if (node.declaration) visit(node.declaration, parentId, isTopLevel);
      return;
    }

    if (node.type === "ExportDefaultDeclaration") {
      const decl = node.declaration;
      if (!decl) return;
      if (decl.type === "FunctionDeclaration") {
        const name = decl.id?.name ?? "default";
        const baseId = `${relPath}#${name}`;
        const sym = allocSymbol(baseId, name, "function", decl.start, decl.end);
        nodeToSymbol.set(decl, sym);
        if (decl.id?.name) topLevelSymbols.set(decl.id.name, sym.id);
        defaultExportSymbolId = sym.id;
        walkAstChildren(decl, (c) => visit(c, sym.id, false));
        return;
      }
      if (decl.type === "ClassDeclaration") {
        const name = decl.id?.name ?? "default";
        const baseId = `${relPath}#${name}`;
        const sym = allocSymbol(baseId, name, "class", decl.start, decl.end);
        nodeToSymbol.set(decl, sym);
        if (decl.id?.name) topLevelSymbols.set(decl.id.name, sym.id);
        defaultExportSymbolId = sym.id;
        collectClassBody(decl, sym);
        return;
      }
      if (isFunctionExpr(decl)) {
        const fn = unwrapExpr(decl);
        const name = fn.id?.name ?? "default";
        const baseId = `${relPath}#${name}`;
        const sym = allocSymbol(baseId, name, "function", decl.start, decl.end);
        nodeToSymbol.set(fn, sym);
        defaultExportSymbolId = sym.id;
        walkAstChildren(fn, (c) => visit(c, sym.id, false));
        return;
      }
      walkAstChildren(node, (c) => visit(c, parentId, false));
      return;
    }

    if (node.type === "FunctionDeclaration") {
      if (!node.body) return;
      const name = node.id?.name;
      if (!name) {
        walkAstChildren(node, (c) => visit(c, parentId, false));
        return;
      }
      const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
      const sym = allocSymbol(baseId, name, "function", node.start, node.end);
      nodeToSymbol.set(node, sym);
      if (isTopLevel) topLevelSymbols.set(name, sym.id);
      walkAstChildren(node, (c) => visit(c, sym.id, false));
      return;
    }

    if (node.type === "ClassDeclaration") {
      const name = node.id?.name;
      if (!name) {
        walkAstChildren(node, (c) => visit(c, parentId, false));
        return;
      }
      const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
      const sym = allocSymbol(baseId, name, "class", node.start, node.end);
      nodeToSymbol.set(node, sym);
      if (isTopLevel) topLevelSymbols.set(name, sym.id);
      collectClassBody(node, sym);
      return;
    }

    if (node.type === "VariableDeclaration") {
      for (const decl of node.declarations) {
        if (decl.id?.type === "Identifier" && isFunctionExpr(decl.init)) {
          const fn = unwrapExpr(decl.init);
          const name = decl.id.name;
          const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
          const spanNode = node.declarations.length === 1 ? node : decl;
          const sym = allocSymbol(
            baseId,
            name,
            "function",
            spanNode.start,
            spanNode.end
          );
          nodeToSymbol.set(decl, sym);
          nodeToSymbol.set(fn, sym);
          if (isTopLevel) topLevelSymbols.set(name, sym.id);
          walkAstChildren(fn, (c) => visit(c, sym.id, false));
        } else {
          walkAstChildren(decl, (c) => visit(c, parentId, false));
        }
      }
      return;
    }

    walkAstChildren(node, (c) => visit(c, parentId, false));
  }

  function collectClassBody(classNode, classSym) {
    const members = { instance: new Map(), static: new Map() };
    classMembers.set(classSym.id, members);

    for (const item of classNode.body?.body ?? []) {
      if (item.type === "MethodDefinition") {
        const keyName = getPropertyKeyName(item);
        if (keyName && item.value) {
          const sym = allocSymbol(
            `${classSym.id}.${keyName}`,
            `${classSym.name}.${keyName}`,
            "method",
            item.start,
            item.end
          );
          nodeToSymbol.set(item, sym);
          nodeToSymbol.set(item.value, sym);
          (item.static ? members.static : members.instance).set(keyName, sym.id);
          walkAstChildren(item.value, (c) => visit(c, sym.id, false));
          continue;
        }
      } else if (item.type === "PropertyDefinition" && isFunctionExpr(item.value)) {
        const keyName = getPropertyKeyName(item);
        if (keyName) {
          const fn = unwrapExpr(item.value);
          const sym = allocSymbol(
            `${classSym.id}.${keyName}`,
            `${classSym.name}.${keyName}`,
            "method",
            item.start,
            item.end
          );
          nodeToSymbol.set(item, sym);
          nodeToSymbol.set(fn, sym);
          (item.static ? members.static : members.instance).set(keyName, sym.id);
          walkAstChildren(fn, (c) => visit(c, sym.id, false));
          continue;
        }
      }
      walkAstChildren(item, (c) => visit(c, classSym.id, false));
    }
  }

  for (const stmt of program.body) {
    visit(stmt, null, true);
  }

  symbols.sort(
    (a, b) =>
      a.startLine - b.startLine ||
      a.endLine - b.endLine ||
      (a.id < b.id ? -1 : a.id > b.id ? 1 : 0)
  );

  return {
    symbols,
    nodeToSymbol,
    topLevelSymbols,
    classMembers,
    defaultExportSymbolId,
  };
}

function extractModuleInfo(relPath, mod, fileSet, defaultExportSymbolId) {
  const importBindings = new Map();
  const rawExports = new Map();
  const starReexports = [];

  for (const imp of mod?.staticImports ?? []) {
    const targetFile = resolveRelativeSpecifier(
      relPath,
      imp.moduleRequest.value,
      fileSet
    );
    if (!targetFile) continue;
    for (const entry of imp.entries) {
      if (entry.isType) continue;
      const localName = entry.localName?.value;
      if (!localName) continue;
      if (entry.importName.kind === "Name" && entry.importName.name) {
        importBindings.set(localName, {
          kind: "import",
          targetFile,
          exportName: entry.importName.name,
        });
      } else if (entry.importName.kind === "Default") {
        importBindings.set(localName, {
          kind: "import",
          targetFile,
          exportName: "default",
        });
      } else if (entry.importName.kind === "NamespaceObject") {
        importBindings.set(localName, {
          kind: "namespace",
          targetFile,
        });
      }
    }
  }

  for (const exp of mod?.staticExports ?? []) {
    for (const entry of exp.entries) {
      if (entry.isType) continue;
      if (entry.moduleRequest) {
        const targetFile = resolveRelativeSpecifier(
          relPath,
          entry.moduleRequest.value,
          fileSet
        );
        if (!targetFile) continue;
        if (
          entry.importName.kind === "AllButDefault" &&
          entry.exportName.kind === "None"
        ) {
          starReexports.push(targetFile);
        } else if (entry.exportName.kind === "Name" && entry.exportName.name) {
          if (entry.importName.kind === "Name" && entry.importName.name) {
            rawExports.set(entry.exportName.name, {
              kind: "reexport",
              targetFile,
              importName: entry.importName.name,
            });
          } else if (entry.importName.kind === "Default") {
            rawExports.set(entry.exportName.name, {
              kind: "reexport",
              targetFile,
              importName: "default",
            });
          }
        }
      } else {
        const exportName =
          entry.exportName.kind === "Default"
            ? "default"
            : entry.exportName.kind === "Name"
              ? entry.exportName.name
              : null;
        if (!exportName) continue;
        if (entry.localName.kind === "Name" && entry.localName.name) {
          rawExports.set(exportName, {
            kind: "local",
            localName: entry.localName.name,
          });
        } else if (exportName === "default" && defaultExportSymbolId) {
          rawExports.set("default", {
            kind: "symbol",
            symbolId: defaultExportSymbolId,
          });
        }
      }
    }
  }

  return { importBindings, rawExports, starReexports };
}

export function indexDirectory(rootDir) {
  const absRoot = path.resolve(rootDir);
  const relPaths = discoverFiles(absRoot);
  const fileSet = new Set(relPaths);

  const fileDataMap = new Map();
  const allClassMembers = new Map();

  for (const relPath of relPaths) {
    const absPath = path.join(absRoot, relPath);
    let source;
    try {
      source = fs.readFileSync(absPath, "utf8");
    } catch {
      continue;
    }

    const parsed = parseSource(relPath, source);
    if (parsed.errors.length > 0) continue;

    const { lines, lineRange, tokenSpan } = buildLineIndex(source);
    const symInfo = collectFileSymbols(relPath, parsed.program, lineRange);
    const modInfo = extractModuleInfo(
      relPath,
      parsed.module,
      fileSet,
      symInfo.defaultExportSymbolId
    );

    for (const [classId, members] of symInfo.classMembers) {
      allClassMembers.set(classId, members);
    }

    fileDataMap.set(relPath, {
      relPath,
      lines,
      tokenSpan,
      program: parsed.program,
      ...symInfo,
      ...modInfo,
    });
  }

  const resolvedExportCache = new Map();

  function resolveExport(filePath, exportName, visiting = new Set()) {
    const cacheKey = `${filePath}\0${exportName}`;
    if (resolvedExportCache.has(cacheKey)) {
      return resolvedExportCache.get(cacheKey);
    }
    if (visiting.has(cacheKey)) return null;

    const fileData = fileDataMap.get(filePath);
    if (!fileData) return null;

    visiting.add(cacheKey);
    let result = null;

    const raw = fileData.rawExports.get(exportName);
    if (raw) {
      if (raw.kind === "symbol") {
        result = raw.symbolId;
      } else if (raw.kind === "local") {
        if (fileData.topLevelSymbols.has(raw.localName)) {
          result = fileData.topLevelSymbols.get(raw.localName);
        } else {
          const imp = fileData.importBindings.get(raw.localName);
          if (imp?.kind === "import") {
            result = resolveExport(imp.targetFile, imp.exportName, visiting);
          }
        }
      } else if (raw.kind === "reexport") {
        result = resolveExport(raw.targetFile, raw.importName, visiting);
      }
    } else if (exportName !== "default" && fileData.starReexports.length > 0) {
      const candidates = new Set();
      for (const starFile of fileData.starReexports) {
        const target = resolveExport(starFile, exportName, visiting);
        if (target) candidates.add(target);
      }
      if (candidates.size === 1) {
        result = [...candidates][0];
      }
    }

    visiting.delete(cacheKey);
    resolvedExportCache.set(cacheKey, result);
    return result;
  }

  const calls = [];

  for (const fileData of fileDataMap.values()) {
    collectFileCalls(fileData, resolveExport, allClassMembers, calls);
  }

  calls.sort(
    (a, b) =>
      (a.file < b.file ? -1 : a.file > b.file ? 1 : 0) ||
      a.line - b.line ||
      a.column - b.column ||
      a.endColumn - b.endColumn ||
      (a.from < b.from ? -1 : a.from > b.from ? 1 : 0) ||
      (a.to < b.to ? -1 : a.to > b.to ? 1 : 0)
  );

  const files = [...fileDataMap.values()]
    .sort((a, b) => (a.relPath < b.relPath ? -1 : a.relPath > b.relPath ? 1 : 0))
    .map((f) => ({
      path: f.relPath,
      lines: f.lines,
      symbols: f.symbols,
    }));

  return { files, calls };
}

function collectFileCalls(fileData, resolveExport, allClassMembers, calls) {
  const { relPath, tokenSpan, program, nodeToSymbol, importBindings } = fileData;
  const scopes = [];

  function lookup(name) {
    for (let i = scopes.length - 1; i >= 0; i--) {
      if (scopes[i].has(name)) return scopes[i].get(name);
    }
    return null;
  }

  function resolveBindingToSymbolId(binding) {
    if (!binding) return null;
    if (binding.kind === "symbol") return binding.symbolId;
    if (binding.kind === "import") {
      return resolveExport(binding.targetFile, binding.exportName);
    }
    return null;
  }

  function bindDeclarationsInBody(stmts, scope) {
    for (const stmt of stmts) {
      const target =
        stmt.type === "ExportNamedDeclaration" ||
        stmt.type === "ExportDefaultDeclaration"
          ? stmt.declaration
          : stmt;
      if (!target) continue;

      if (target.type === "FunctionDeclaration" && target.id?.name) {
        const sym = nodeToSymbol.get(target);
        scope.set(
          target.id.name,
          sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" }
        );
      } else if (target.type === "ClassDeclaration" && target.id?.name) {
        const sym = nodeToSymbol.get(target);
        scope.set(
          target.id.name,
          sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" }
        );
      } else if (target.type === "VariableDeclaration") {
        for (const decl of target.declarations) {
          const sym = nodeToSymbol.get(decl);
          if (sym && decl.id?.type === "Identifier") {
            scope.set(decl.id.name, { kind: "symbol", symbolId: sym.id });
          } else {
            const names = [];
            collectPatternNames(decl.id, names);
            for (const n of names) scope.set(n, { kind: "unknown" });
          }
        }
      }
    }
  }

  function emitCall(from, to, spanNode) {
    const { line, column, endColumn } = tokenSpan(spanNode.start, spanNode.end);
    calls.push({ from, to, file: relPath, line, column, endColumn });
  }

  function visit(node, enclosingSymbolId, thisCtx) {
    if (!node || typeof node.type !== "string") return;

    if (node.type === "CallExpression") {
      if (enclosingSymbolId) {
        const callee = unwrapExpr(node.callee);
        if (callee?.type === "Identifier") {
          const targetId = resolveBindingToSymbolId(lookup(callee.name));
          if (targetId) emitCall(enclosingSymbolId, targetId, callee);
        } else if (
          callee?.type === "MemberExpression" &&
          !callee.computed &&
          callee.property?.type === "Identifier"
        ) {
          const obj = unwrapExpr(callee.object);
          if (obj?.type === "ThisExpression" && thisCtx) {
            const members = allClassMembers.get(thisCtx.classId);
            const map = thisCtx.isStatic ? members?.static : members?.instance;
            const targetId = map?.get(callee.property.name);
            if (targetId) emitCall(enclosingSymbolId, targetId, callee.property);
          } else if (obj?.type === "Identifier") {
            const binding = lookup(obj.name);
            if (binding?.kind === "namespace") {
              const targetId = resolveExport(
                binding.targetFile,
                callee.property.name
              );
              if (targetId) {
                emitCall(enclosingSymbolId, targetId, callee.property);
              }
            } else {
              const classId = resolveBindingToSymbolId(binding);
              const members = classId ? allClassMembers.get(classId) : null;
              const targetId = members?.static.get(callee.property.name);
              if (targetId) {
                emitCall(enclosingSymbolId, targetId, callee.property);
              }
            }
          }
        }
      }
      walkAstChildren(node, (c) => visit(c, enclosingSymbolId, thisCtx));
      return;
    }

    if (node.type === "NewExpression") {
      if (enclosingSymbolId) {
        const callee = unwrapExpr(node.callee);
        if (callee?.type === "Identifier") {
          const targetId = resolveBindingToSymbolId(lookup(callee.name));
          if (targetId) emitCall(enclosingSymbolId, targetId, callee);
        } else if (
          callee?.type === "MemberExpression" &&
          !callee.computed &&
          callee.property?.type === "Identifier"
        ) {
          const obj = unwrapExpr(callee.object);
          if (obj?.type === "Identifier") {
            const binding = lookup(obj.name);
            if (binding?.kind === "namespace") {
              const targetId = resolveExport(
                binding.targetFile,
                callee.property.name
              );
              if (targetId) {
                emitCall(enclosingSymbolId, targetId, callee.property);
              }
            }
          }
        }
      }
      walkAstChildren(node, (c) => visit(c, enclosingSymbolId, thisCtx));
      return;
    }

    if (node.type === "ClassDeclaration" || node.type === "ClassExpression") {
      const sym = nodeToSymbol.get(node);
      const nextEnclosing = sym ? sym.id : enclosingSymbolId;
      const classId = sym ? sym.id : null;
      if (node.superClass) visit(node.superClass, nextEnclosing, thisCtx);
      for (const item of node.body?.body ?? []) {
        if (item.type === "MethodDefinition" && item.value) {
          const mSym = nodeToSymbol.get(item);
          const mEnclosing = mSym ? mSym.id : nextEnclosing;
          const mThis = classId ? { classId, isStatic: !!item.static } : null;
          visitFunction(item.value, mEnclosing, mThis);
        } else if (item.type === "PropertyDefinition" && item.value) {
          const pSym = nodeToSymbol.get(item);
          const pEnclosing = pSym ? pSym.id : nextEnclosing;
          const pThis = classId ? { classId, isStatic: !!item.static } : null;
          if (isFunctionExpr(item.value)) {
            visitFunction(unwrapExpr(item.value), pEnclosing, pThis);
          } else {
            visit(item.value, pEnclosing, pThis);
          }
        } else if (item.type === "StaticBlock") {
          const sThis = classId ? { classId, isStatic: true } : null;
          const blockScope = new Map();
          bindDeclarationsInBody(item.body ?? [], blockScope);
          scopes.push(blockScope);
          for (const st of item.body ?? []) visit(st, nextEnclosing, sThis);
          scopes.pop();
        }
      }
      return;
    }

    if (
      node.type === "FunctionDeclaration" ||
      node.type === "FunctionExpression" ||
      node.type === "ArrowFunctionExpression"
    ) {
      const sym = nodeToSymbol.get(node);
      const nextEnclosing = sym ? sym.id : enclosingSymbolId;
      const nextThis =
        node.type === "ArrowFunctionExpression" ? thisCtx : null;
      visitFunction(node, nextEnclosing, nextThis);
      return;
    }

    if (node.type === "BlockStatement") {
      const blockScope = new Map();
      bindDeclarationsInBody(node.body ?? [], blockScope);
      scopes.push(blockScope);
      for (const st of node.body ?? []) visit(st, enclosingSymbolId, thisCtx);
      scopes.pop();
      return;
    }

    if (node.type === "CatchClause") {
      const catchScope = new Map();
      if (node.param) {
        const names = [];
        collectPatternNames(node.param, names);
        for (const n of names) catchScope.set(n, { kind: "unknown" });
      }
      scopes.push(catchScope);
      if (node.body) visit(node.body, enclosingSymbolId, thisCtx);
      scopes.pop();
      return;
    }

    if (
      node.type === "ForStatement" ||
      node.type === "ForInStatement" ||
      node.type === "ForOfStatement"
    ) {
      const loopScope = new Map();
      const init = node.type === "ForStatement" ? node.init : node.left;
      if (init?.type === "VariableDeclaration") {
        bindDeclarationsInBody([init], loopScope);
      }
      scopes.push(loopScope);
      walkAstChildren(node, (c) => visit(c, enclosingSymbolId, thisCtx));
      scopes.pop();
      return;
    }

    walkAstChildren(node, (c) => visit(c, enclosingSymbolId, thisCtx));
  }

  function visitFunction(fnNode, enclosingSymbolId, thisCtx) {
    const fnScope = new Map();
    if (fnNode.type === "FunctionExpression" && fnNode.id?.name) {
      const sym = nodeToSymbol.get(fnNode);
      fnScope.set(
        fnNode.id.name,
        sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" }
      );
    }
    for (const param of fnNode.params ?? []) {
      const names = [];
      collectPatternNames(param, names);
      for (const n of names) fnScope.set(n, { kind: "unknown" });
    }
    scopes.push(fnScope);
    // Walk default parameter initializers in fnScope so calls in default args resolve
    for (const param of fnNode.params ?? []) {
      walkAstChildren(param, (c) => visit(c, enclosingSymbolId, thisCtx));
    }
    if (fnNode.body) {
      if (fnNode.body.type === "BlockStatement") {
        bindDeclarationsInBody(fnNode.body.body ?? [], fnScope);
        for (const st of fnNode.body.body ?? []) {
          visit(st, enclosingSymbolId, thisCtx);
        }
      } else {
        visit(fnNode.body, enclosingSymbolId, thisCtx);
      }
    }
    scopes.pop();
  }

  const topScope = new Map();
  for (const [name, binding] of importBindings) {
    topScope.set(name, binding);
  }
  bindDeclarationsInBody(program.body ?? [], topScope);
  scopes.push(topScope);
  for (const stmt of program.body ?? []) {
    visit(stmt, null, null);
  }
  scopes.pop();
}

function isMainModule() {
  if (!process.argv[1]) return false;
  try {
    return (
      fs.realpathSync(fileURLToPath(import.meta.url)) ===
      fs.realpathSync(path.resolve(process.argv[1]))
    );
  } catch {
    return false;
  }
}

if (isMainModule()) {
  const rootArg = process.argv[2];
  if (!rootArg) {
    process.stderr.write("Usage: node indexer/index.mjs <root>\n");
    process.exit(1);
  }
  const absRoot = path.resolve(rootArg);
  let stat;
  try {
    stat = fs.statSync(absRoot);
  } catch {
    process.stderr.write(`Error: path does not exist: ${rootArg}\n`);
    process.exit(1);
  }
  if (!stat.isDirectory()) {
    process.stderr.write(`Error: path is not a directory: ${rootArg}\n`);
    process.exit(1);
  }

  const index = indexDirectory(absRoot);
  process.stdout.write(JSON.stringify(index) + "\n");
}
