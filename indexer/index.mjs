import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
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

const CALLABLE_KINDS = new Set(["function", "method", "class"]);
const MAX_NAME_MATCH_CANDIDATES = 8;
const COMMON_MEMBER_NAMES = new Set(
  ("constructor length name id type value key data then catch finally get set has add delete clear " +
    "map filter forEach reduce find some every includes push pop shift slice join keys values entries " +
    "toString toJSON valueOf call apply bind json text status message error log warn info debug " +
    "fetch run start stop init close open read write send next size get put list").split(" ")
);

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

function nameTokenSpan(node, source, tokenSpan) {
  if (!node) return null;
  if (node.type === "Identifier") {
    // note: oxc-parser extends binding Identifier.end across optional `?` and `: Type`
    const start = node.start;
    const end = source.startsWith(node.name, start)
      ? start + node.name.length
      : node.end;
    return tokenSpan(start, end);
  }
  if (node.type === "PrivateIdentifier" || node.type === "JSXIdentifier") {
    return tokenSpan(node.start, node.end);
  }
  return null;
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
      cur.type === "TSTypeAssertion" ||
      cur.type === "TSInstantiationExpression")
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

function collectPatternIdentifiers(pattern, out) {
  if (!pattern) return;
  switch (pattern.type) {
    case "TSParameterProperty":
      collectPatternIdentifiers(pattern.parameter, out);
      break;
    case "Identifier":
      out.push(pattern);
      break;
    case "AssignmentPattern":
      collectPatternIdentifiers(pattern.left, out);
      break;
    case "RestElement":
      collectPatternIdentifiers(pattern.argument, out);
      break;
    case "ArrayPattern":
      for (const el of pattern.elements) collectPatternIdentifiers(el, out);
      break;
    case "ObjectPattern":
      for (const prop of pattern.properties) {
        if (prop.type === "RestElement") {
          collectPatternIdentifiers(prop.argument, out);
        } else {
          collectPatternIdentifiers(prop.value, out);
        }
      }
      break;
  }
}

function walkAstChildren(node, visit, skipTypeKeys = true) {
  const keys = visitorKeys[node.type];
  if (!keys) return;
  for (const key of keys) {
    if (skipTypeKeys && TYPE_ONLY_KEYS.has(key)) continue;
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

function collectFileSymbols(relPath, source, program, lineRange, tokenSpan) {
  const symbols = [];
  const usedIds = new Set();
  const nodeToSymbol = new WeakMap();
  const topLevelValues = new Map();
  const topLevelTypes = new Map();
  const classMembers = new Map();
  let defaultExportSymbolId = null;

  function allocSymbol(baseId, name, kind, start, end, nameNode) {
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
    const span = nameTokenSpan(nameNode, source, tokenSpan);
    if (span) {
      sym.nameLine = span.line;
      sym.nameColumn = span.column;
      sym.nameEndColumn = span.endColumn;
    }
    symbols.push(sym);
    return sym;
  }

  function collectParams(fnNode, parentId, ctorClassInfo) {
    for (const param of fnNode.params ?? []) {
      if (param.type === "TSParameterProperty" && ctorClassInfo) {
        const ids = [];
        collectPatternIdentifiers(param.parameter, ids);
        for (const idNode of ids) {
          const sym = allocSymbol(
            `${ctorClassInfo.classSym.id}.${idNode.name}`,
            `${ctorClassInfo.classSym.name}.${idNode.name}`,
            "property",
            param.start,
            param.end,
            idNode
          );
          nodeToSymbol.set(idNode, sym);
          if (!ctorClassInfo.members.instance.has(idNode.name)) {
            ctorClassInfo.members.instance.set(idNode.name, sym.id);
          }
        }
      } else {
        const ids = [];
        collectPatternIdentifiers(param, ids);
        for (const idNode of ids) {
          const baseId = parentId
            ? `${parentId}.${idNode.name}`
            : `${relPath}#${idNode.name}`;
          const sym = allocSymbol(
            baseId,
            idNode.name,
            "param",
            idNode.start,
            idNode.end,
            idNode
          );
          nodeToSymbol.set(idNode, sym);
        }
      }
      // Walk default value initializers / computed keys for nested declarations
      walkPatternDefaults(param, parentId);
    }
  }

  function walkPatternDefaults(pattern, parentId) {
    if (!pattern) return;
    switch (pattern.type) {
      case "TSParameterProperty":
        walkPatternDefaults(pattern.parameter, parentId);
        break;
      case "AssignmentPattern":
        walkPatternDefaults(pattern.left, parentId);
        visit(pattern.right, parentId, false);
        break;
      case "RestElement":
        walkPatternDefaults(pattern.argument, parentId);
        break;
      case "ArrayPattern":
        for (const el of pattern.elements) walkPatternDefaults(el, parentId);
        break;
      case "ObjectPattern":
        for (const prop of pattern.properties) {
          if (prop.type === "RestElement") {
            walkPatternDefaults(prop.argument, parentId);
          } else {
            if (prop.computed) visit(prop.key, parentId, false);
            walkPatternDefaults(prop.value, parentId);
          }
        }
        break;
    }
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
        const sym = allocSymbol(
          baseId,
          name,
          "function",
          decl.start,
          decl.end,
          decl.id ?? null
        );
        nodeToSymbol.set(decl, sym);
        if (decl.id?.name) {
          nodeToSymbol.set(decl.id, sym);
          topLevelValues.set(decl.id.name, sym.id);
        }
        defaultExportSymbolId = sym.id;
        collectParams(decl, sym.id, null);
        if (decl.body) visit(decl.body, sym.id, false);
        return;
      }
      if (decl.type === "ClassDeclaration") {
        const name = decl.id?.name ?? "default";
        const baseId = `${relPath}#${name}`;
        const sym = allocSymbol(
          baseId,
          name,
          "class",
          decl.start,
          decl.end,
          decl.id ?? null
        );
        nodeToSymbol.set(decl, sym);
        if (decl.id?.name) {
          nodeToSymbol.set(decl.id, sym);
          topLevelValues.set(decl.id.name, sym.id);
          topLevelTypes.set(decl.id.name, sym.id);
        }
        defaultExportSymbolId = sym.id;
        collectClassBody(decl, sym);
        return;
      }
      if (isFunctionExpr(decl)) {
        const fn = unwrapExpr(decl);
        const name = fn.id?.name ?? "default";
        const baseId = `${relPath}#${name}`;
        const sym = allocSymbol(
          baseId,
          name,
          "function",
          decl.start,
          decl.end,
          fn.id ?? null
        );
        nodeToSymbol.set(fn, sym);
        if (fn.id) nodeToSymbol.set(fn.id, sym);
        defaultExportSymbolId = sym.id;
        collectParams(fn, sym.id, null);
        if (fn.body) visit(fn.body, sym.id, false);
        return;
      }
      if (unwrapExpr(decl)?.type === "ClassExpression") {
        const cls = unwrapExpr(decl);
        const name = cls.id?.name ?? "default";
        const baseId = `${relPath}#${name}`;
        const sym = allocSymbol(
          baseId,
          name,
          "class",
          decl.start,
          decl.end,
          cls.id ?? null
        );
        nodeToSymbol.set(cls, sym);
        if (cls.id) nodeToSymbol.set(cls.id, sym);
        defaultExportSymbolId = sym.id;
        collectClassBody(cls, sym);
        return;
      }
      walkAstChildren(node, (c) => visit(c, parentId, false));
      return;
    }

    if (node.type === "FunctionDeclaration") {
      if (!node.body) return;
      const name = node.id?.name;
      if (!name) {
        collectParams(node, parentId, null);
        visit(node.body, parentId, false);
        return;
      }
      const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
      const sym = allocSymbol(
        baseId,
        name,
        "function",
        node.start,
        node.end,
        node.id
      );
      nodeToSymbol.set(node, sym);
      nodeToSymbol.set(node.id, sym);
      if (isTopLevel) topLevelValues.set(name, sym.id);
      collectParams(node, sym.id, null);
      visit(node.body, sym.id, false);
      return;
    }

    if (
      node.type === "FunctionExpression" ||
      node.type === "ArrowFunctionExpression"
    ) {
      collectParams(node, parentId, null);
      if (node.body) visit(node.body, parentId, false);
      return;
    }

    if (node.type === "ClassDeclaration") {
      const name = node.id?.name;
      if (!name) {
        walkAstChildren(node, (c) => visit(c, parentId, false));
        return;
      }
      const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
      const sym = allocSymbol(
        baseId,
        name,
        "class",
        node.start,
        node.end,
        node.id
      );
      nodeToSymbol.set(node, sym);
      nodeToSymbol.set(node.id, sym);
      if (isTopLevel) {
        topLevelValues.set(name, sym.id);
        topLevelTypes.set(name, sym.id);
      }
      collectClassBody(node, sym);
      return;
    }

    if (node.type === "TSTypeAliasDeclaration") {
      const name = node.id?.name;
      if (name) {
        const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
        const sym = allocSymbol(
          baseId,
          name,
          "type",
          node.start,
          node.end,
          node.id
        );
        nodeToSymbol.set(node, sym);
        nodeToSymbol.set(node.id, sym);
        if (isTopLevel) topLevelTypes.set(name, sym.id);
      }
      return;
    }

    if (node.type === "TSInterfaceDeclaration") {
      const name = node.id?.name;
      if (name) {
        const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
        const sym = allocSymbol(
          baseId,
          name,
          "interface",
          node.start,
          node.end,
          node.id
        );
        nodeToSymbol.set(node, sym);
        nodeToSymbol.set(node.id, sym);
        if (isTopLevel) topLevelTypes.set(name, sym.id);
      }
      return;
    }

    if (node.type === "TSEnumDeclaration") {
      const name = node.id?.name;
      if (name) {
        const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
        const sym = allocSymbol(
          baseId,
          name,
          "enum",
          node.start,
          node.end,
          node.id
        );
        nodeToSymbol.set(node, sym);
        nodeToSymbol.set(node.id, sym);
        if (isTopLevel) {
          topLevelValues.set(name, sym.id);
          topLevelTypes.set(name, sym.id);
        }
        const members = { instance: new Map(), static: new Map() };
        classMembers.set(sym.id, members);
        for (const member of node.body?.members ?? []) {
          if (member.id?.type === "Identifier") {
            const mName = member.id.name;
            const mSym = allocSymbol(
              `${sym.id}.${mName}`,
              `${sym.name}.${mName}`,
              "property",
              member.start,
              member.end,
              member.id
            );
            nodeToSymbol.set(member, mSym);
            nodeToSymbol.set(member.id, mSym);
            members.static.set(mName, mSym.id);
          }
        }
      }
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
            spanNode.end,
            decl.id
          );
          nodeToSymbol.set(decl, sym);
          nodeToSymbol.set(fn, sym);
          nodeToSymbol.set(decl.id, sym);
          if (isTopLevel) topLevelValues.set(name, sym.id);
          collectParams(fn, sym.id, null);
          if (fn.body) visit(fn.body, sym.id, false);
        } else if (
          decl.id?.type === "Identifier" &&
          unwrapExpr(decl.init)?.type === "ClassExpression"
        ) {
          const cls = unwrapExpr(decl.init);
          const name = decl.id.name;
          const baseId = parentId ? `${parentId}.${name}` : `${relPath}#${name}`;
          const spanNode = node.declarations.length === 1 ? node : decl;
          const sym = allocSymbol(
            baseId,
            name,
            "class",
            spanNode.start,
            spanNode.end,
            decl.id
          );
          nodeToSymbol.set(decl, sym);
          nodeToSymbol.set(cls, sym);
          nodeToSymbol.set(decl.id, sym);
          if (isTopLevel) {
            topLevelValues.set(name, sym.id);
            topLevelTypes.set(name, sym.id);
          }
          collectClassBody(cls, sym);
        } else {
          const ids = [];
          collectPatternIdentifiers(decl.id, ids);
          const singleDirectId = decl.id?.type === "Identifier";
          for (const idNode of ids) {
            const name = idNode.name;
            const baseId = parentId
              ? `${parentId}.${name}`
              : `${relPath}#${name}`;
            const spanNode = singleDirectId
              ? node.declarations.length === 1
                ? node
                : decl
              : idNode;
            const sym = allocSymbol(
              baseId,
              name,
              "variable",
              spanNode.start,
              spanNode.end,
              idNode
            );
            nodeToSymbol.set(idNode, sym);
            if (singleDirectId) nodeToSymbol.set(decl, sym);
            if (isTopLevel) topLevelValues.set(name, sym.id);
          }
          walkPatternDefaults(decl.id, parentId);
          if (decl.init) visit(decl.init, parentId, false);
        }
      }
      return;
    }

    if (node.type === "CatchClause") {
      if (node.param) {
        const ids = [];
        collectPatternIdentifiers(node.param, ids);
        for (const idNode of ids) {
          const baseId = parentId
            ? `${parentId}.${idNode.name}`
            : `${relPath}#${idNode.name}`;
          const sym = allocSymbol(
            baseId,
            idNode.name,
            "param",
            idNode.start,
            idNode.end,
            idNode
          );
          nodeToSymbol.set(idNode, sym);
        }
        walkPatternDefaults(node.param, parentId);
      }
      if (node.body) visit(node.body, parentId, false);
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
            item.end,
            item.key
          );
          nodeToSymbol.set(item, sym);
          nodeToSymbol.set(item.value, sym);
          const targetMap = item.static ? members.static : members.instance;
          if (!targetMap.has(keyName)) targetMap.set(keyName, sym.id);
          collectParams(
            item.value,
            sym.id,
            item.kind === "constructor" ? { classSym, members } : null
          );
          if (item.value.body) visit(item.value.body, sym.id, false);
          continue;
        }
      } else if (
        item.type === "PropertyDefinition" ||
        item.type === "AccessorProperty"
      ) {
        const keyName = getPropertyKeyName(item);
        if (keyName) {
          if (item.type === "PropertyDefinition" && isFunctionExpr(item.value)) {
            const fn = unwrapExpr(item.value);
            const sym = allocSymbol(
              `${classSym.id}.${keyName}`,
              `${classSym.name}.${keyName}`,
              "method",
              item.start,
              item.end,
              item.key
            );
            nodeToSymbol.set(item, sym);
            nodeToSymbol.set(fn, sym);
            const targetMap = item.static ? members.static : members.instance;
            if (!targetMap.has(keyName)) targetMap.set(keyName, sym.id);
            collectParams(fn, sym.id, null);
            if (fn.body) visit(fn.body, sym.id, false);
            continue;
          }
          const sym = allocSymbol(
            `${classSym.id}.${keyName}`,
            `${classSym.name}.${keyName}`,
            "property",
            item.start,
            item.end,
            item.key
          );
          nodeToSymbol.set(item, sym);
          const targetMap = item.static ? members.static : members.instance;
          if (!targetMap.has(keyName)) targetMap.set(keyName, sym.id);
          if (item.value) visit(item.value, sym.id, false);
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
      (a.nameLine ?? 0) - (b.nameLine ?? 0) ||
      (a.nameColumn ?? 0) - (b.nameColumn ?? 0) ||
      (a.id < b.id ? -1 : a.id > b.id ? 1 : 0)
  );

  return {
    symbols,
    nodeToSymbol,
    topLevelValues,
    topLevelTypes,
    classMembers,
    defaultExportSymbolId,
  };
}

function extractModuleInfo(relPath, mod, fileSet, defaultExportSymbolId) {
  const importBindings = new Map();
  const rawExports = new Map();
  const starReexports = [];

  function setImportSlot(localName, binding, isType) {
    let slot = importBindings.get(localName);
    if (!slot) {
      slot = { value: null, type: null };
      importBindings.set(localName, slot);
    }
    if (isType) {
      slot.type = binding;
    } else {
      slot.value = binding;
      if (!slot.type) slot.type = binding;
    }
  }

  function setExportSlot(exportName, entry, isType) {
    let slot = rawExports.get(exportName);
    if (!slot) {
      slot = { value: null, type: null };
      rawExports.set(exportName, slot);
    }
    if (isType) {
      slot.type = entry;
    } else {
      slot.value = entry;
      if (!slot.type) slot.type = entry;
    }
  }

  for (const imp of mod?.staticImports ?? []) {
    const targetFile = resolveRelativeSpecifier(
      relPath,
      imp.moduleRequest.value,
      fileSet
    );
    if (!targetFile) continue;
    for (const entry of imp.entries) {
      const localName = entry.localName?.value;
      if (!localName) continue;
      if (entry.importName.kind === "Name" && entry.importName.name) {
        setImportSlot(
          localName,
          {
            kind: "import",
            targetFile,
            exportName: entry.importName.name,
          },
          !!entry.isType
        );
      } else if (entry.importName.kind === "Default") {
        setImportSlot(
          localName,
          {
            kind: "import",
            targetFile,
            exportName: "default",
          },
          !!entry.isType
        );
      } else if (entry.importName.kind === "NamespaceObject") {
        setImportSlot(
          localName,
          {
            kind: "namespace",
            targetFile,
          },
          !!entry.isType
        );
      }
    }
  }

  for (const exp of mod?.staticExports ?? []) {
    for (const entry of exp.entries) {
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
          starReexports.push({ targetFile, isType: !!entry.isType });
        } else if (entry.exportName.kind === "Name" && entry.exportName.name) {
          if (entry.importName.kind === "Name" && entry.importName.name) {
            setExportSlot(
              entry.exportName.name,
              {
                kind: "reexport",
                targetFile,
                importName: entry.importName.name,
              },
              !!entry.isType
            );
          } else if (entry.importName.kind === "Default") {
            setExportSlot(
              entry.exportName.name,
              {
                kind: "reexport",
                targetFile,
                importName: "default",
              },
              !!entry.isType
            );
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
        if (
          (entry.localName.kind === "Name" ||
            entry.localName.kind === "Default") &&
          entry.localName.name
        ) {
          setExportSlot(
            exportName,
            {
              kind: "local",
              localName: entry.localName.name,
            },
            !!entry.isType
          );
        } else if (exportName === "default" && defaultExportSymbolId) {
          setExportSlot(
            "default",
            {
              kind: "symbol",
              symbolId: defaultExportSymbolId,
            },
            !!entry.isType
          );
        }
      }
    }
  }

  return { importBindings, rawExports, starReexports };
}

export function indexDirectory(rootDir, options = {}) {
  const absRoot = path.resolve(rootDir);
  const relPaths = discoverFiles(absRoot);
  const fileSet = new Set(relPaths);

  const fileDataMap = new Map();
  const allClassMembers = new Map();
  const allSymbolKinds = new Map();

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
    const symInfo = collectFileSymbols(
      relPath,
      source,
      parsed.program,
      lineRange,
      tokenSpan
    );
    const modInfo = extractModuleInfo(
      relPath,
      parsed.module,
      fileSet,
      symInfo.defaultExportSymbolId
    );

    for (const [classId, members] of symInfo.classMembers) {
      allClassMembers.set(classId, members);
    }
    for (const sym of symInfo.symbols) {
      allSymbolKinds.set(sym.id, sym.kind);
    }

    fileDataMap.set(relPath, {
      relPath,
      source,
      lines,
      tokenSpan,
      program: parsed.program,
      ...symInfo,
      ...modInfo,
    });
  }

  const resolvedExportCache = new Map();

  function resolveExport(filePath, exportName, ns = "value", visiting = new Set()) {
    if (ns === "any") {
      return (
        resolveExport(filePath, exportName, "value", visiting) ??
        resolveExport(filePath, exportName, "type", visiting)
      );
    }

    const cacheKey = `${filePath}\0${exportName}\0${ns}`;
    if (resolvedExportCache.has(cacheKey)) {
      return resolvedExportCache.get(cacheKey);
    }
    if (visiting.has(cacheKey)) return null;

    const fileData = fileDataMap.get(filePath);
    if (!fileData) return null;

    visiting.add(cacheKey);
    let result = null;

    const slot = fileData.rawExports.get(exportName);
    const raw = slot ? (ns === "type" ? slot.type : slot.value) : null;
    if (raw) {
      if (raw.kind === "symbol") {
        result = raw.symbolId;
      } else if (raw.kind === "local") {
        const localMap =
          ns === "type" ? fileData.topLevelTypes : fileData.topLevelValues;
        if (localMap.has(raw.localName)) {
          result = localMap.get(raw.localName);
        } else {
          const impSlot = fileData.importBindings.get(raw.localName);
          const imp = impSlot ? (ns === "type" ? impSlot.type : impSlot.value) : null;
          if (imp?.kind === "import") {
            result = resolveExport(imp.targetFile, imp.exportName, ns, visiting);
          }
        }
      } else if (raw.kind === "reexport") {
        result = resolveExport(raw.targetFile, raw.importName, ns, visiting);
      }
    } else if (exportName !== "default" && fileData.starReexports.length > 0) {
      const candidates = new Set();
      for (const star of fileData.starReexports) {
        if (ns === "value" && star.isType) continue;
        const target = resolveExport(star.targetFile, exportName, ns, visiting);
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
  const refs = [];

  const membersByName = new Map();
  for (const members of allClassMembers.values()) {
    for (const map of [members.instance, members.static]) {
      for (const [name, id] of map) {
        if (!membersByName.has(name)) membersByName.set(name, []);
        membersByName.get(name).push(id);
      }
    }
  }

  for (const fileData of fileDataMap.values()) {
    collectFileRefsAndCalls(
      fileData,
      fileSet,
      resolveExport,
      allClassMembers,
      allSymbolKinds,
      calls,
      refs,
      membersByName
    );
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

  refs.sort(
    (a, b) =>
      (a.file < b.file ? -1 : a.file > b.file ? 1 : 0) ||
      a.line - b.line ||
      a.column - b.column ||
      a.endColumn - b.endColumn ||
      ((a.from ?? "") < (b.from ?? "") ? -1 : (a.from ?? "") > (b.from ?? "") ? 1 : 0) ||
      (a.to < b.to ? -1 : a.to > b.to ? 1 : 0)
  );

  const files = [...fileDataMap.values()]
    .sort((a, b) => (a.relPath < b.relPath ? -1 : a.relPath > b.relPath ? 1 : 0))
    .map((f) => ({
      path: f.relPath,
      lines: f.lines,
      symbols: f.symbols,
    }));

  const index = { files, calls, refs };
  if (options.diffBase) applyDiff(absRoot, index, options.diffBase, options.all === true);
  return index;
}

function git(absRoot, args) {
  return execFileSync("git", ["-C", absRoot, ...args], {
    encoding: "utf8",
    maxBuffer: 1 << 30,
    stdio: ["ignore", "pipe", "pipe"],
  });
}

/** Hunks of the working tree against the merge base with `base`, by path relative to `absRoot`. */
export function readDiff(absRoot, base) {
  const mergeBase = git(absRoot, ["merge-base", base, "HEAD"]).trim();
  const out = git(absRoot, ["diff", "-U0", "-M", "--relative", "--no-color", mergeBase, "--", "."]);
  const byFile = new Map();
  let hunks = null;
  let hunk = null;
  for (const line of out.split("\n")) {
    if (line.startsWith("diff --git ")) {
      hunks = null;
      hunk = null;
    } else if (!hunk && line.startsWith("+++ ")) {
      const target = line.slice(4);
      hunks = null;
      if (target !== "/dev/null") {
        hunks = [];
        byFile.set(target.startsWith("b/") ? target.slice(2) : target, hunks);
      }
    } else if (line.startsWith("@@ ")) {
      const m = /^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/.exec(line);
      hunk = null;
      if (m && hunks) {
        hunk = { newStart: Number(m[1]), newCount: m[2] === undefined ? 1 : Number(m[2]), removed: [] };
        hunks.push(hunk);
      }
    } else if (hunk && line.startsWith("-")) {
      hunk.removed.push(line.slice(1));
    }
  }
  // note: git diff does not list untracked files, and a new file in an MR is exactly what a reviewer must see
  const untracked = git(absRoot, ["ls-files", "--others", "--exclude-standard", "--", "."]);
  for (const rel of untracked.split("\n")) {
    if (rel && !byFile.has(rel)) byFile.set(rel, "new");
  }
  return byFile;
}

/**
 * Turns each changed file into an inline diff: removed lines are interleaved above the lines that replaced
 * them, `diff` marks every display line (' ', '+', '-'), and `realLines` keeps the real line numbers.
 */
function applyDiff(absRoot, index, base, keepUnchanged) {
  const diff = readDiff(absRoot, base);
  const lineMaps = new Map();
  for (const file of index.files) {
    const hunks = diff.get(file.path);
    if (!hunks) continue;
    const count = file.lines.length;
    const removedBefore = new Map();
    const added = new Uint8Array(count + 2);
    if (hunks === "new") {
      added.fill(1);
    } else {
      for (const h of hunks) {
        for (let i = 0; i < h.newCount; i++) added[h.newStart + i] = 1;
        if (h.removed.length === 0) continue;
        // a pure deletion reports the line before it, so its text goes above the next line
        const at = h.newCount > 0 ? h.newStart : h.newStart + 1;
        removedBefore.set(at, (removedBefore.get(at) ?? []).concat(h.removed));
      }
    }
    const lines = [];
    const real = [];
    let marks = "";
    const map = new Int32Array(count + 2);
    for (let n = 1; n <= count + 1; n++) {
      for (const text of removedBefore.get(n) ?? []) {
        lines.push(text);
        real.push(0);
        marks += "-";
      }
      if (n > count) break;
      map[n] = lines.length + 1;
      lines.push(file.lines[n - 1]);
      real.push(n);
      marks += added[n] ? "+" : " ";
    }
    map[count + 1] = lines.length + 1;
    file.lines = lines;
    file.diff = marks;
    file.realLines = real;
    for (const sym of file.symbols) {
      sym.startLine = map[sym.startLine];
      sym.endLine = map[sym.endLine];
      if (sym.nameLine) sym.nameLine = map[sym.nameLine];
    }
    lineMaps.set(file.path, map);
  }
  for (const list of [index.calls, index.refs]) {
    for (const item of list) {
      const map = lineMaps.get(item.file);
      if (map) item.line = map[item.line];
    }
  }
  const changedFiles = index.files.filter((f) => lineMaps.has(f.path)).sort(byPath);
  const plan = planReview(index, changedFiles);
  if (keepUnchanged) {
    index.review = plan.steps.map(({ key, sites, ...step }) => step);
    return;
  }

  // Blast radius: unchanged code that uses a changed block is shown next to the change.
  const byFile = new Map(index.files.map((f) => [f.path, f]));
  const pulls = new Map();
  for (const step of plan.steps) {
    for (const site of step.sites.slice(0, MAX_PULLED_SITES)) {
      const file = byFile.get(site.file);
      if (!pulls.has(site.file)) pulls.set(site.file, []);
      pulls.get(site.file).push(contextRange(file, site.line));
    }
  }
  const shown = [...changedFiles];
  for (const filePath of [...pulls.keys()].sort()) {
    if (lineMaps.has(filePath)) continue;
    const file = byFile.get(filePath);
    file.diff = " ".repeat(file.lines.length);
    file.realLines = file.lines.map((_, i) => i + 1);
    file.context = true;
    shown.push(file);
  }
  index.files = shown.sort(byPath);

  const foldMaps = new Map();
  const alive = new Set();
  for (const file of index.files) {
    foldMaps.set(file.path, foldUnchanged(file, plan.keep.get(file.path), pulls.get(file.path) ?? []));
    for (const sym of file.symbols) alive.add(sym.id);
  }
  const keep = (item) => {
    const maps = foldMaps.get(item.file);
    if (!maps || !maps.refMap[item.line]) return false;
    if (!alive.has(item.to) || (item.from != null && !alive.has(item.from))) return false;
    item.line = maps.refMap[item.line];
    return true;
  };
  index.calls = index.calls.filter(keep);
  index.refs = index.refs.filter(keep);
  index.review = plan.steps.map(({ key, sites, ...step }) => {
    const { anyMap } = foldMaps.get(step.file);
    return { ...step, startLine: anyMap[step.startLine], endLine: anyMap[step.endLine] };
  });
}

const WHOLE_BLOCK_MAX_LINES = 120;
const LONG_BLOCK_CONTEXT = 12;
const LOOSE_CONTEXT = 6;
const MIN_FOLD = 4;
const MAX_PULLED_SITES = 8;
const IMPORT_LINE_RE = /^\s*import\b/;
const TEST_PATH_RE = /(^|\/)(tests?|__tests__|e2e)\/|\.(test|spec)\.[cm]?[jt]sx?$/;

const byPath = (a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0);
const isBlock = (sym) => sym.kind === "function" || sym.kind === "method";

function innermostBlock(blocks, line) {
  let best = null;
  for (const b of blocks) {
    if (b.startLine <= line && line <= b.endLine && (!best || b.endLine - b.startLine < best.endLine - best.startLine)) {
      best = b;
    }
  }
  return best;
}

/** The lines worth showing around `line`: its whole function when short, otherwise nearby context. */
function contextRange(file, line, blocks = file.symbols.filter(isBlock)) {
  const block = innermostBlock(blocks, line);
  if (!block) return [line - LOOSE_CONTEXT, line + LOOSE_CONTEXT];
  if (block.endLine - block.startLine < WHOLE_BLOCK_MAX_LINES) return [block.startLine, block.endLine];
  return [line - LONG_BLOCK_CONTEXT, line + LONG_BLOCK_CONTEXT];
}

/**
 * Splits the change into review steps (a changed function, or a run of changed lines outside any function),
 * finds who uses each step from code the change did not touch, and orders the steps callee before caller.
 * Lines are display lines before folding.
 */
function planReview(index, changedFiles) {
  const steps = [];
  const keep = new Map();
  const stepOfSymbol = new Map();
  const stepAtLine = new Map();
  for (const file of changedFiles) {
    const count = file.lines.length;
    const blocks = file.symbols.filter(isBlock);
    const mask = new Uint8Array(count + 2);
    const owner = new Array(count + 2).fill(null);
    const local = new Map();
    let run = null;
    for (let n = 1; n <= count; n++) {
      const mark = file.diff[n - 1];
      if (mark === " ") continue;
      const [from, to] = contextRange(file, n, blocks);
      for (let k = Math.max(1, from); k <= Math.min(count, to); k++) mask[k] = 1;
      const block = innermostBlock(blocks, n);
      let step;
      if (block) {
        step = local.get(block.id);
        if (!step) {
          step = { key: block.id, id: block.id, file: file.path, startLine: block.startLine, endLine: block.endLine, title: block.name, symbol: block.id, added: 0, removed: 0 };
          local.set(block.id, step);
          stepOfSymbol.set(block.id, step);
        }
      } else {
        // imports, constants and other edits outside functions are one stop per file, not one per line
        if (!run) {
          run = { key: `${file.path}:${n}`, id: `${file.path}:${n}`, file: file.path, startLine: n, endLine: n, title: `${path.posix.basename(file.path)} (top level)`, added: 0, removed: 0 };
          local.set(run.key, run);
        }
        run.endLine = n;
        step = run;
      }
      if (mark === "+") step.added++;
      else step.removed++;
      owner[n] = step;
    }
    // lines of a step that did not change still belong to it, innermost step first
    const fileSteps = [...local.values()].sort((a, b) => b.endLine - b.startLine - (a.endLine - a.startLine));
    for (const step of fileSteps) {
      for (let k = step.startLine; k <= step.endLine; k++) if (mask[k]) owner[k] = step;
    }
    for (const sym of file.symbols) {
      const declared = sym.nameLine ?? sym.startLine;
      if (!stepOfSymbol.has(sym.id) && file.diff[declared - 1] === "+" && owner[declared]) {
        stepOfSymbol.set(sym.id, owner[declared]);
      }
    }
    keep.set(file.path, mask);
    stepAtLine.set(file.path, owner);
    steps.push(...local.values());
  }

  const linesOf = new Map(index.files.map((f) => [f.path, f.lines]));
  for (const step of steps) {
    step.calls = new Set();
    step.siteMap = new Map();
  }
  for (const ref of index.refs) {
    const target = stepOfSymbol.get(ref.to);
    if (!target) continue;
    const mask = keep.get(ref.file);
    // an import names the block without using it; the use below it is the site worth showing
    if (IMPORT_LINE_RE.test(linesOf.get(ref.file)?.[ref.line - 1] ?? "")) continue;
    if (mask && mask[ref.line]) {
      const caller = stepAtLine.get(ref.file)[ref.line];
      // note: a name match is a guess, and a guessed edge would reorder the whole review
      if (caller && caller !== target && !ref.inferred) caller.calls.add(target);
      continue;
    }
    const siteKey = `${ref.file}\0${ref.line}`;
    const known = target.siteMap.get(siteKey);
    if (!known || (known.inferred && !ref.inferred)) {
      target.siteMap.set(siteKey, { file: ref.file, line: ref.line, inferred: ref.inferred === true });
    }
  }
  const stepOrder = (a, b) => byPath({ path: a.file }, { path: b.file }) || a.startLine - b.startLine || (a.key < b.key ? -1 : a.key > b.key ? 1 : 0);
  for (const step of steps) {
    step.sites = [...step.siteMap.values()].sort(
      (a, b) => Number(a.inferred) - Number(b.inferred) || byPath({ path: a.file }, { path: b.file }) || a.line - b.line
    );
    step.callers = step.sites.length;
    delete step.siteMap;
  }
  steps.sort(stepOrder);

  // Tarjan emits a component only after everything it calls, which is the reading order wanted.
  const ordered = [];
  const state = new Map();
  const stack = [];
  let counter = 0;
  const visit = (node) => {
    const info = { index: counter, low: counter, onStack: true };
    counter++;
    state.set(node, info);
    stack.push(node);
    for (const next of [...node.calls].sort(stepOrder)) {
      const seen = state.get(next);
      if (!seen) {
        visit(next);
        info.low = Math.min(info.low, state.get(next).low);
      } else if (seen.onStack) {
        info.low = Math.min(info.low, seen.index);
      }
    }
    if (info.low !== info.index) return;
    const component = [];
    let member;
    do {
      member = stack.pop();
      state.get(member).onStack = false;
      component.push(member);
    } while (member !== node);
    ordered.push(...component.sort(stepOrder));
  };
  const isTest = (step) => TEST_PATH_RE.test(step.file);
  // start from product code so a test that happens to sort first does not decide the order
  for (const step of [...steps.filter((s) => !isTest(s)), ...steps.filter(isTest)]) {
    if (!state.has(step)) visit(step);
  }
  const final = [...ordered.filter((s) => !isTest(s)), ...ordered.filter(isTest)];
  const position = new Map(final.map((step, i) => [step, i]));
  for (const step of final) {
    step.calls = [...step.calls].sort((a, b) => position.get(a) - position.get(b)).map((callee) => callee.id);
  }
  return { steps: final, keep };
}

/**
 * Keeps only the lines in `keepMask` plus the `pulled` ranges (marked 'c'). Each run of dropped lines becomes
 * one `// ... N unchanged lines` line marked '~'. Returns old display line -> new display line: `refMap` is 0
 * for dropped lines, `anyMap` points dropped lines at their fold.
 */
function foldUnchanged(file, keepMask, pulled) {
  const count = file.lines.length;
  const keep = new Uint8Array(count + 2);
  if (keepMask) keep.set(keepMask.subarray(0, count + 2));
  const pulledLine = new Uint8Array(count + 2);
  for (const [from, to] of pulled) {
    for (let n = Math.max(1, from); n <= Math.min(count, to); n++) {
      if (!keep[n]) pulledLine[n] = 1;
      keep[n] = 1;
    }
  }
  // a fold that hides fewer lines than it costs to read is not worth it
  for (let n = 1; n <= count; ) {
    if (keep[n]) {
      n++;
      continue;
    }
    let end = n;
    while (end <= count && !keep[end]) end++;
    if (end - n < MIN_FOLD) for (let k = n; k < end; k++) keep[k] = 1;
    n = end;
  }

  const lines = [];
  const real = [];
  let marks = "";
  const refMap = new Int32Array(count + 2);
  const anyMap = new Int32Array(count + 2);
  for (let n = 1; n <= count; ) {
    if (keep[n]) {
      lines.push(file.lines[n - 1]);
      real.push(file.realLines[n - 1]);
      marks += pulledLine[n] && file.diff[n - 1] === " " ? "c" : file.diff[n - 1];
      refMap[n] = anyMap[n] = lines.length;
      n++;
      continue;
    }
    let end = n;
    while (end <= count && !keep[end]) end++;
    const indent = /^\s*/.exec(file.lines[end - 1] ?? "")[0];
    lines.push(`${indent}// ... ${end - n} unchanged lines`);
    real.push(0);
    marks += "~";
    for (let k = n; k < end; k++) anyMap[k] = lines.length;
    n = end;
  }
  file.symbols = file.symbols.filter((sym) => {
    let visible = false;
    for (let n = sym.startLine; n <= sym.endLine && !visible; n++) visible = keep[n] === 1;
    if (!visible) return false;
    if (sym.nameLine && !keep[sym.nameLine]) {
      delete sym.nameLine;
      delete sym.nameColumn;
      delete sym.nameEndColumn;
    } else if (sym.nameLine) {
      sym.nameLine = refMap[sym.nameLine];
    }
    sym.startLine = anyMap[sym.startLine];
    sym.endLine = anyMap[sym.endLine];
    return true;
  });
  file.lines = lines;
  file.realLines = real;
  file.diff = marks;
  return { refMap, anyMap };
}

function collectFileRefsAndCalls(
  fileData,
  fileSet,
  resolveExport,
  allClassMembers,
  allSymbolKinds,
  calls,
  refs,
  membersByName
) {
  const { relPath, source, tokenSpan, program, nodeToSymbol, importBindings } =
    fileData;
  const scopes = [];
  const seenRefs = new Set();

  function makeScope() {
    return { values: new Map(), types: new Map() };
  }

  function lookupValue(name) {
    for (let i = scopes.length - 1; i >= 0; i--) {
      if (scopes[i].values.has(name)) return scopes[i].values.get(name);
    }
    return null;
  }

  function lookupType(name) {
    for (let i = scopes.length - 1; i >= 0; i--) {
      if (scopes[i].types.has(name)) return scopes[i].types.get(name);
    }
    return null;
  }

  function resolveBindingToSymbolId(binding, ns = "value") {
    if (!binding) return null;
    if (binding.kind === "symbol") return binding.symbolId;
    if (binding.kind === "import") {
      return resolveExport(binding.targetFile, binding.exportName, ns);
    }
    return null;
  }

  function bindPatternInScope(pattern, scope) {
    const ids = [];
    collectPatternIdentifiers(pattern, ids);
    for (const idNode of ids) {
      const sym = nodeToSymbol.get(idNode);
      scope.values.set(
        idNode.name,
        sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" }
      );
    }
  }

  function bindHoistedVars(node, scope) {
    if (!node || typeof node.type !== "string") return;
    if (
      node.type === "FunctionDeclaration" ||
      node.type === "FunctionExpression" ||
      node.type === "ArrowFunctionExpression" ||
      node.type === "ClassDeclaration" ||
      node.type === "ClassExpression" ||
      node.type === "StaticBlock"
    ) {
      return;
    }
    if (node.type === "VariableDeclaration" && node.kind === "var") {
      for (const decl of node.declarations) {
        bindPatternInScope(decl.id, scope);
      }
      return;
    }
    walkAstChildren(node, (c) => bindHoistedVars(c, scope));
  }

  function bindDeclarationsInBody(stmts, scope, hoistVars = false) {
    for (const stmt of stmts) {
      const target =
        stmt.type === "ExportNamedDeclaration" ||
        stmt.type === "ExportDefaultDeclaration"
          ? stmt.declaration
          : stmt;
      if (!target) continue;

      if (target.type === "FunctionDeclaration" && target.id?.name) {
        const sym = nodeToSymbol.get(target);
        scope.values.set(
          target.id.name,
          sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" }
        );
      } else if (target.type === "ClassDeclaration" && target.id?.name) {
        const sym = nodeToSymbol.get(target);
        const binding = sym
          ? { kind: "symbol", symbolId: sym.id }
          : { kind: "unknown" };
        scope.values.set(target.id.name, binding);
        scope.types.set(target.id.name, binding);
      } else if (target.type === "TSEnumDeclaration" && target.id?.name) {
        const sym = nodeToSymbol.get(target);
        const binding = sym
          ? { kind: "symbol", symbolId: sym.id }
          : { kind: "unknown" };
        scope.values.set(target.id.name, binding);
        scope.types.set(target.id.name, binding);
      } else if (
        (target.type === "TSTypeAliasDeclaration" ||
          target.type === "TSInterfaceDeclaration") &&
        target.id?.name
      ) {
        const sym = nodeToSymbol.get(target);
        scope.types.set(
          target.id.name,
          sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" }
        );
      } else if (target.type === "VariableDeclaration") {
        for (const decl of target.declarations) {
          bindPatternInScope(decl.id, scope);
        }
      } else if (hoistVars) {
        bindHoistedVars(target, scope);
      }
    }
  }

  function emitCall(from, to, spanNode) {
    if (!CALLABLE_KINDS.has(allSymbolKinds.get(to))) return;
    const span = nameTokenSpan(spanNode, source, tokenSpan) ??
      tokenSpan(spanNode.start, spanNode.end);
    calls.push({
      from,
      to,
      file: relPath,
      line: span.line,
      column: span.column,
      endColumn: span.endColumn,
    });
  }

  function emitRef(from, to, spanNode, inferred = false) {
    const span = nameTokenSpan(spanNode, source, tokenSpan) ??
      tokenSpan(spanNode.start, spanNode.end);
    const key = `${span.line}:${span.column}:${span.endColumn}:${to}`;
    if (seenRefs.has(key)) return;
    seenRefs.add(key);
    refs.push({
      from: from ?? null,
      to,
      file: relPath,
      line: span.line,
      column: span.column,
      endColumn: span.endColumn,
      ...(inferred ? { inferred: true } : {}),
    });
  }

  // note: without a type checker a receiver's class is unknown, so `x.name` is matched by member name.
  function emitMemberNameMatches(from, propName, spanNode) {
    if (COMMON_MEMBER_NAMES.has(propName)) return;
    const candidates = membersByName.get(propName);
    if (!candidates || candidates.length > MAX_NAME_MATCH_CANDIDATES) return;
    for (const id of candidates) emitRef(from, id, spanNode, true);
  }

  function resolveQualifiedName(qNode, ns, enclosingSymbolId) {
    if (!qNode) return;
    if (qNode.type === "Identifier") {
      const binding = ns === "type" ? lookupType(qNode.name) : lookupValue(qNode.name);
      const targetId = resolveBindingToSymbolId(binding, ns);
      if (targetId) emitRef(enclosingSymbolId, targetId, qNode);
      return;
    }
    if (qNode.type === "TSQualifiedName") {
      if (qNode.left?.type === "Identifier") {
        const binding =
          ns === "type"
            ? lookupType(qNode.left.name) ?? lookupValue(qNode.left.name)
            : lookupValue(qNode.left.name);
        if (binding?.kind === "namespace") {
          const propName = qNode.right?.name;
          if (propName) {
            const targetId = resolveExport(binding.targetFile, propName, ns);
            if (targetId) emitRef(enclosingSymbolId, targetId, qNode.right);
          }
          return;
        }
        const ownerId = resolveBindingToSymbolId(binding, ns);
        if (ownerId) {
          emitRef(enclosingSymbolId, ownerId, qNode.left);
          const members = allClassMembers.get(ownerId);
          const propName = qNode.right?.name;
          const memberId = propName ? members?.static.get(propName) : null;
          if (memberId) emitRef(enclosingSymbolId, memberId, qNode.right);
        }
        return;
      }
      resolveQualifiedName(qNode.left, ns, enclosingSymbolId);
    }
  }

  function bindTypeParameters(typeParamsNode, scope, enclosingSymbolId) {
    if (!typeParamsNode?.params?.length) return;
    for (const tp of typeParamsNode.params) {
      const name = tp.name?.name ?? (typeof tp.name === "string" ? tp.name : null);
      if (name) scope.types.set(name, { kind: "unknown" });
    }
    for (const tp of typeParamsNode.params) {
      if (tp.constraint) visitType(tp.constraint, enclosingSymbolId);
      if (tp.default) visitType(tp.default, enclosingSymbolId);
    }
  }

  function collectInferNames(node, out) {
    if (!node || typeof node.type !== "string") return;
    if (node.type === "TSInferType") {
      const name = node.typeParameter?.name?.name;
      if (name) out.push(name);
      if (node.typeParameter?.constraint) {
        collectInferNames(node.typeParameter.constraint, out);
      }
      return;
    }
    walkAstChildren(node, (c) => collectInferNames(c, out), false);
  }

  function visitType(node, enclosingSymbolId) {
    if (!node || typeof node.type !== "string") return;

    if (node.type === "TSTypeReference") {
      resolveQualifiedName(node.typeName, "type", enclosingSymbolId);
      if (node.typeArguments) visitType(node.typeArguments, enclosingSymbolId);
      return;
    }

    if (
      node.type === "TSClassImplements" ||
      node.type === "TSInterfaceHeritage"
    ) {
      resolveQualifiedName(node.expression, "type", enclosingSymbolId);
      if (node.typeArguments) visitType(node.typeArguments, enclosingSymbolId);
      return;
    }

    if (node.type === "TSTypeQuery") {
      resolveQualifiedName(node.exprName, "value", enclosingSymbolId);
      if (node.typeArguments) visitType(node.typeArguments, enclosingSymbolId);
      return;
    }

    if (node.type === "TSTypePredicate") {
      if (node.parameterName?.type === "Identifier") {
        const targetId = resolveBindingToSymbolId(
          lookupValue(node.parameterName.name),
          "value"
        );
        if (targetId) emitRef(enclosingSymbolId, targetId, node.parameterName);
      }
      if (node.typeAnnotation) visitType(node.typeAnnotation, enclosingSymbolId);
      return;
    }

    if (node.type === "TSMappedType") {
      if (node.constraint) visitType(node.constraint, enclosingSymbolId);
      const mappedScope = makeScope();
      if (node.key?.name) mappedScope.types.set(node.key.name, { kind: "unknown" });
      scopes.push(mappedScope);
      if (node.nameType) visitType(node.nameType, enclosingSymbolId);
      if (node.typeAnnotation) visitType(node.typeAnnotation, enclosingSymbolId);
      scopes.pop();
      return;
    }

    if (node.type === "TSConditionalType") {
      if (node.checkType) visitType(node.checkType, enclosingSymbolId);
      if (node.extendsType) visitType(node.extendsType, enclosingSymbolId);
      const inferNames = [];
      if (node.extendsType) collectInferNames(node.extendsType, inferNames);
      if (inferNames.length > 0) {
        const inferScope = makeScope();
        for (const n of inferNames) inferScope.types.set(n, { kind: "unknown" });
        scopes.push(inferScope);
        if (node.trueType) visitType(node.trueType, enclosingSymbolId);
        scopes.pop();
      } else if (node.trueType) {
        visitType(node.trueType, enclosingSymbolId);
      }
      if (node.falseType) visitType(node.falseType, enclosingSymbolId);
      return;
    }

    if (
      node.type === "TSFunctionType" ||
      node.type === "TSConstructorType" ||
      node.type === "TSCallSignatureDeclaration" ||
      node.type === "TSConstructSignatureDeclaration" ||
      node.type === "TSMethodSignature"
    ) {
      const sigScope = makeScope();
      scopes.push(sigScope);
      bindTypeParameters(node.typeParameters, sigScope, enclosingSymbolId);
      for (const param of node.params ?? []) {
        visitParamTypeAnnotations(param, enclosingSymbolId);
      }
      if (node.returnType) visitType(node.returnType, enclosingSymbolId);
      scopes.pop();
      return;
    }

    if (
      node.type === "TSPropertySignature" ||
      node.type === "TSNamedTupleMember"
    ) {
      if (node.typeAnnotation) visitType(node.typeAnnotation, enclosingSymbolId);
      if (node.elementType) visitType(node.elementType, enclosingSymbolId);
      return;
    }

    if (node.type === "TSIndexSignature") {
      for (const param of node.parameters ?? []) {
        visitParamTypeAnnotations(param, enclosingSymbolId);
      }
      if (node.typeAnnotation) visitType(node.typeAnnotation, enclosingSymbolId);
      return;
    }

    if (node.type === "Identifier") return;

    walkAstChildren(node, (c) => visitType(c, enclosingSymbolId), false);
  }

  function visitParamTypeAnnotations(pattern, enclosingSymbolId) {
    if (!pattern) return;
    if (pattern.typeAnnotation) visitType(pattern.typeAnnotation, enclosingSymbolId);
    switch (pattern.type) {
      case "TSParameterProperty":
        visitParamTypeAnnotations(pattern.parameter, enclosingSymbolId);
        break;
      case "AssignmentPattern":
        visitParamTypeAnnotations(pattern.left, enclosingSymbolId);
        break;
      case "RestElement":
        visitParamTypeAnnotations(pattern.argument, enclosingSymbolId);
        break;
      case "ArrayPattern":
        for (const el of pattern.elements) {
          visitParamTypeAnnotations(el, enclosingSymbolId);
        }
        break;
      case "ObjectPattern":
        for (const prop of pattern.properties) {
          if (prop.type === "RestElement") {
            visitParamTypeAnnotations(prop.argument, enclosingSymbolId);
          } else {
            visitParamTypeAnnotations(prop.value, enclosingSymbolId);
          }
        }
        break;
    }
  }

  function visitBindingPattern(pattern, enclosingSymbolId, thisCtx) {
    if (!pattern) return;
    if (pattern.typeAnnotation) visitType(pattern.typeAnnotation, enclosingSymbolId);
    switch (pattern.type) {
      case "TSParameterProperty":
        for (const dec of pattern.decorators ?? []) {
          visit(dec, enclosingSymbolId, thisCtx);
        }
        visitBindingPattern(pattern.parameter, enclosingSymbolId, thisCtx);
        break;
      case "Identifier":
        break;
      case "AssignmentPattern":
        visitBindingPattern(pattern.left, enclosingSymbolId, thisCtx);
        visit(pattern.right, enclosingSymbolId, thisCtx);
        break;
      case "RestElement":
        visitBindingPattern(pattern.argument, enclosingSymbolId, thisCtx);
        break;
      case "ArrayPattern":
        for (const el of pattern.elements) {
          visitBindingPattern(el, enclosingSymbolId, thisCtx);
        }
        break;
      case "ObjectPattern":
        for (const prop of pattern.properties) {
          if (prop.type === "RestElement") {
            visitBindingPattern(prop.argument, enclosingSymbolId, thisCtx);
          } else {
            if (prop.computed) visit(prop.key, enclosingSymbolId, thisCtx);
            visitBindingPattern(prop.value, enclosingSymbolId, thisCtx);
          }
        }
        break;
    }
  }

  function visitAssignmentTarget(target, enclosingSymbolId, thisCtx) {
    if (!target) return;
    switch (target.type) {
      case "Identifier":
      case "MemberExpression":
        visit(target, enclosingSymbolId, thisCtx);
        break;
      case "AssignmentPattern":
        visitAssignmentTarget(target.left, enclosingSymbolId, thisCtx);
        visit(target.right, enclosingSymbolId, thisCtx);
        break;
      case "RestElement":
        visitAssignmentTarget(target.argument, enclosingSymbolId, thisCtx);
        break;
      case "ArrayPattern":
        for (const el of target.elements) {
          visitAssignmentTarget(el, enclosingSymbolId, thisCtx);
        }
        break;
      case "ObjectPattern":
        for (const prop of target.properties) {
          if (prop.type === "RestElement") {
            visitAssignmentTarget(prop.argument, enclosingSymbolId, thisCtx);
          } else {
            if (prop.computed) visit(prop.key, enclosingSymbolId, thisCtx);
            visitAssignmentTarget(prop.value, enclosingSymbolId, thisCtx);
          }
        }
        break;
      default:
        visit(target, enclosingSymbolId, thisCtx);
        break;
    }
  }

  function visitJSXName(nameNode, enclosingSymbolId, thisCtx) {
    if (!nameNode) return;
    if (nameNode.type === "JSXIdentifier") {
      if (/^[A-Z_$]/.test(nameNode.name)) {
        const targetId = resolveBindingToSymbolId(lookupValue(nameNode.name), "value");
        if (targetId) emitRef(enclosingSymbolId, targetId, nameNode);
      }
      return;
    }
    if (nameNode.type === "JSXMemberExpression") {
      const obj = nameNode.object;
      const prop = nameNode.property;
      if (obj?.type === "JSXIdentifier") {
        const binding = lookupValue(obj.name);
        if (binding?.kind === "namespace") {
          const targetId = prop?.name
            ? resolveExport(binding.targetFile, prop.name, "value")
            : null;
          if (targetId) emitRef(enclosingSymbolId, targetId, prop);
          return;
        }
        const ownerId = resolveBindingToSymbolId(binding, "value");
        if (ownerId) {
          emitRef(enclosingSymbolId, ownerId, obj);
          const members = allClassMembers.get(ownerId);
          const memberId = prop?.name ? members?.static.get(prop.name) : null;
          if (memberId) emitRef(enclosingSymbolId, memberId, prop);
        }
        return;
      }
      visitJSXName(obj, enclosingSymbolId, thisCtx);
    }
  }

  function visit(node, enclosingSymbolId, thisCtx) {
    if (!node || typeof node.type !== "string") return;

    if (node.type === "Identifier") {
      const targetId = resolveBindingToSymbolId(lookupValue(node.name), "value");
      if (targetId) emitRef(enclosingSymbolId, targetId, node);
      return;
    }

    if (node.type === "ImportDeclaration") {
      const targetFile = node.source?.value
        ? resolveRelativeSpecifier(relPath, node.source.value, fileSet)
        : null;
      if (!targetFile) return;
      const declIsType = node.importKind === "type";
      for (const spec of node.specifiers ?? []) {
        const ns = declIsType || spec.importKind === "type" ? "type" : "any";
        if (spec.type === "ImportDefaultSpecifier" && spec.local) {
          const targetId = resolveExport(targetFile, "default", ns);
          if (targetId) emitRef(null, targetId, spec.local);
        } else if (spec.type === "ImportSpecifier" && spec.imported) {
          const importedName = spec.imported.name ?? spec.imported.value;
          if (importedName) {
            const targetId = resolveExport(targetFile, importedName, ns);
            if (targetId) emitRef(null, targetId, spec.imported);
          }
        }
      }
      return;
    }

    if (node.type === "ExportNamedDeclaration") {
      if (node.declaration) {
        visit(node.declaration, enclosingSymbolId, thisCtx);
        return;
      }
      const declIsType = node.exportKind === "type";
      if (node.source?.value) {
        const targetFile = resolveRelativeSpecifier(
          relPath,
          node.source.value,
          fileSet
        );
        if (!targetFile) return;
        for (const spec of node.specifiers ?? []) {
          if (spec.type !== "ExportSpecifier" || !spec.local) continue;
          const localName = spec.local.name ?? spec.local.value;
          if (!localName) continue;
          const ns = declIsType || spec.exportKind === "type" ? "type" : "any";
          const targetId = resolveExport(targetFile, localName, ns);
          if (targetId) emitRef(null, targetId, spec.local);
        }
      } else {
        for (const spec of node.specifiers ?? []) {
          if (spec.type !== "ExportSpecifier" || !spec.local?.name) continue;
          const isType = declIsType || spec.exportKind === "type";
          const targetId = isType
            ? resolveBindingToSymbolId(lookupType(spec.local.name), "type")
            : resolveBindingToSymbolId(lookupValue(spec.local.name), "value") ??
              resolveBindingToSymbolId(lookupType(spec.local.name), "type");
          if (targetId) emitRef(null, targetId, spec.local);
        }
      }
      return;
    }

    if (node.type === "ExportAllDeclaration") {
      return;
    }

    if (node.type === "ExportDefaultDeclaration") {
      if (node.declaration) {
        visit(node.declaration, enclosingSymbolId, thisCtx);
      }
      return;
    }

    if (node.type === "VariableDeclaration") {
      for (const decl of node.declarations) {
        visitBindingPattern(decl.id, enclosingSymbolId, thisCtx);
        if (decl.init) visit(decl.init, enclosingSymbolId, thisCtx);
      }
      return;
    }

    if (node.type === "MemberExpression") {
      visit(node.object, enclosingSymbolId, thisCtx);
      if (node.computed) {
        visit(node.property, enclosingSymbolId, thisCtx);
      } else {
        const propName =
          node.property?.type === "Identifier"
            ? node.property.name
            : node.property?.type === "PrivateIdentifier"
              ? `#${node.property.name}`
              : null;
        if (propName) {
          const obj = unwrapExpr(node.object);
          let targetId = null;
          let isNamespace = false;
          if (obj?.type === "ThisExpression" && thisCtx) {
            const members = allClassMembers.get(thisCtx.classId);
            const map = thisCtx.isStatic ? members?.static : members?.instance;
            targetId = map?.get(propName);
          } else if (obj?.type === "Identifier") {
            const binding = lookupValue(obj.name);
            if (binding?.kind === "namespace") {
              isNamespace = true;
              targetId = resolveExport(binding.targetFile, propName, "value");
            } else {
              const ownerId = resolveBindingToSymbolId(binding, "value");
              const members = ownerId ? allClassMembers.get(ownerId) : null;
              targetId = members?.static.get(propName);
            }
          }
          if (targetId) emitRef(enclosingSymbolId, targetId, node.property);
          else if (!isNamespace) emitMemberNameMatches(enclosingSymbolId, propName, node.property);
        }
      }
      return;
    }

    if (node.type === "CallExpression") {
      if (enclosingSymbolId) {
        const callee = unwrapExpr(node.callee);
        if (callee?.type === "Identifier") {
          const targetId = resolveBindingToSymbolId(
            lookupValue(callee.name),
            "value"
          );
          if (targetId) emitCall(enclosingSymbolId, targetId, callee);
        } else if (
          callee?.type === "MemberExpression" &&
          !callee.computed &&
          (callee.property?.type === "Identifier" ||
            callee.property?.type === "PrivateIdentifier")
        ) {
          const propName =
            callee.property.type === "PrivateIdentifier"
              ? `#${callee.property.name}`
              : callee.property.name;
          const obj = unwrapExpr(callee.object);
          if (obj?.type === "ThisExpression" && thisCtx) {
            const members = allClassMembers.get(thisCtx.classId);
            const map = thisCtx.isStatic ? members?.static : members?.instance;
            const targetId = map?.get(propName);
            if (targetId) emitCall(enclosingSymbolId, targetId, callee.property);
          } else if (obj?.type === "Identifier") {
            const binding = lookupValue(obj.name);
            if (binding?.kind === "namespace") {
              const targetId = resolveExport(
                binding.targetFile,
                propName,
                "value"
              );
              if (targetId) {
                emitCall(enclosingSymbolId, targetId, callee.property);
              }
            } else {
              const classId = resolveBindingToSymbolId(binding, "value");
              const members = classId ? allClassMembers.get(classId) : null;
              const targetId = members?.static.get(propName);
              if (targetId) {
                emitCall(enclosingSymbolId, targetId, callee.property);
              }
            }
          }
        }
      }
      visit(node.callee, enclosingSymbolId, thisCtx);
      if (node.typeArguments) visitType(node.typeArguments, enclosingSymbolId);
      for (const arg of node.arguments ?? []) {
        visit(arg, enclosingSymbolId, thisCtx);
      }
      return;
    }

    if (node.type === "NewExpression") {
      if (enclosingSymbolId) {
        const callee = unwrapExpr(node.callee);
        if (callee?.type === "Identifier") {
          const targetId = resolveBindingToSymbolId(
            lookupValue(callee.name),
            "value"
          );
          if (targetId) emitCall(enclosingSymbolId, targetId, callee);
        } else if (
          callee?.type === "MemberExpression" &&
          !callee.computed &&
          callee.property?.type === "Identifier"
        ) {
          const obj = unwrapExpr(callee.object);
          if (obj?.type === "Identifier") {
            const binding = lookupValue(obj.name);
            if (binding?.kind === "namespace") {
              const targetId = resolveExport(
                binding.targetFile,
                callee.property.name,
                "value"
              );
              if (targetId) {
                emitCall(enclosingSymbolId, targetId, callee.property);
              }
            }
          }
        }
      }
      visit(node.callee, enclosingSymbolId, thisCtx);
      if (node.typeArguments) visitType(node.typeArguments, enclosingSymbolId);
      for (const arg of node.arguments ?? []) {
        visit(arg, enclosingSymbolId, thisCtx);
      }
      return;
    }

    if (node.type === "ObjectExpression") {
      for (const prop of node.properties ?? []) {
        if (prop.type === "SpreadElement") {
          visit(prop.argument, enclosingSymbolId, thisCtx);
        } else if (prop.type === "Property") {
          if (prop.shorthand) {
            visit(prop.value, enclosingSymbolId, thisCtx);
          } else {
            if (prop.computed) visit(prop.key, enclosingSymbolId, thisCtx);
            visit(prop.value, enclosingSymbolId, thisCtx);
          }
        }
      }
      return;
    }

    if (node.type === "AssignmentExpression") {
      visitAssignmentTarget(node.left, enclosingSymbolId, thisCtx);
      visit(node.right, enclosingSymbolId, thisCtx);
      return;
    }

    if (node.type === "LabeledStatement") {
      if (node.body) visit(node.body, enclosingSymbolId, thisCtx);
      return;
    }

    if (
      node.type === "BreakStatement" ||
      node.type === "ContinueStatement" ||
      node.type === "MetaProperty" ||
      node.type === "TSDeclareFunction"
    ) {
      return;
    }

    if (
      node.type === "TSAsExpression" ||
      node.type === "TSSatisfiesExpression" ||
      node.type === "TSTypeAssertion"
    ) {
      visit(node.expression, enclosingSymbolId, thisCtx);
      if (node.typeAnnotation) visitType(node.typeAnnotation, enclosingSymbolId);
      return;
    }

    if (node.type === "TSInstantiationExpression") {
      visit(node.expression, enclosingSymbolId, thisCtx);
      if (node.typeArguments) visitType(node.typeArguments, enclosingSymbolId);
      return;
    }

    if (node.type === "TSTypeAliasDeclaration") {
      const sym = nodeToSymbol.get(node);
      const nextEnclosing = sym ? sym.id : enclosingSymbolId;
      const typeScope = makeScope();
      scopes.push(typeScope);
      bindTypeParameters(node.typeParameters, typeScope, nextEnclosing);
      if (node.typeAnnotation) visitType(node.typeAnnotation, nextEnclosing);
      scopes.pop();
      return;
    }

    if (node.type === "TSInterfaceDeclaration") {
      const sym = nodeToSymbol.get(node);
      const nextEnclosing = sym ? sym.id : enclosingSymbolId;
      const typeScope = makeScope();
      scopes.push(typeScope);
      bindTypeParameters(node.typeParameters, typeScope, nextEnclosing);
      for (const ext of node.extends ?? []) visitType(ext, nextEnclosing);
      if (node.body) visitType(node.body, nextEnclosing);
      scopes.pop();
      return;
    }

    if (node.type === "TSEnumDeclaration") {
      const sym = nodeToSymbol.get(node);
      const nextEnclosing = sym ? sym.id : enclosingSymbolId;
      for (const member of node.body?.members ?? []) {
        if (member.initializer) visit(member.initializer, nextEnclosing, null);
      }
      return;
    }

    if (node.type === "ClassDeclaration" || node.type === "ClassExpression") {
      const sym = nodeToSymbol.get(node);
      const nextEnclosing = sym ? sym.id : enclosingSymbolId;
      const classId = sym ? sym.id : null;
      const classScope = makeScope();
      if (node.type === "ClassExpression" && node.id?.name) {
        const b = sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" };
        classScope.values.set(node.id.name, b);
        classScope.types.set(node.id.name, b);
      }
      scopes.push(classScope);
      bindTypeParameters(node.typeParameters, classScope, nextEnclosing);
      for (const dec of node.decorators ?? []) {
        visit(dec, enclosingSymbolId, thisCtx);
      }
      if (node.superClass) visit(node.superClass, nextEnclosing, thisCtx);
      if (node.superTypeArguments) {
        visitType(node.superTypeArguments, nextEnclosing);
      }
      for (const impl of node.implements ?? []) {
        visitType(impl, nextEnclosing);
      }
      for (const item of node.body?.body ?? []) {
        for (const dec of item.decorators ?? []) {
          visit(dec, nextEnclosing, thisCtx);
        }
        if (item.computed && item.key) visit(item.key, nextEnclosing, thisCtx);
        if (item.type === "MethodDefinition" && item.value) {
          const mSym = nodeToSymbol.get(item);
          const mEnclosing = mSym ? mSym.id : nextEnclosing;
          const mThis = classId ? { classId, isStatic: !!item.static } : null;
          visitFunction(item.value, mEnclosing, mThis);
        } else if (
          item.type === "PropertyDefinition" ||
          item.type === "AccessorProperty"
        ) {
          const pSym = nodeToSymbol.get(item);
          const pEnclosing = pSym ? pSym.id : nextEnclosing;
          const pThis = classId ? { classId, isStatic: !!item.static } : null;
          if (item.typeAnnotation) visitType(item.typeAnnotation, pEnclosing);
          if (item.value) {
            if (item.type === "PropertyDefinition" && isFunctionExpr(item.value)) {
              visitWrapperTypes(item.value, pEnclosing);
              visitFunction(unwrapExpr(item.value), pEnclosing, pThis);
            } else {
              visit(item.value, pEnclosing, pThis);
            }
          }
        } else if (item.type === "StaticBlock") {
          const sThis = classId ? { classId, isStatic: true } : null;
          const blockScope = makeScope();
          bindDeclarationsInBody(item.body ?? [], blockScope, true);
          scopes.push(blockScope);
          for (const st of item.body ?? []) visit(st, nextEnclosing, sThis);
          scopes.pop();
        }
      }
      scopes.pop();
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
      const blockScope = makeScope();
      bindDeclarationsInBody(node.body ?? [], blockScope, false);
      scopes.push(blockScope);
      for (const st of node.body ?? []) visit(st, enclosingSymbolId, thisCtx);
      scopes.pop();
      return;
    }

    if (node.type === "SwitchStatement") {
      if (node.discriminant) visit(node.discriminant, enclosingSymbolId, thisCtx);
      const switchScope = makeScope();
      const allCaseStmts = [];
      for (const c of node.cases ?? []) {
        for (const st of c.consequent ?? []) allCaseStmts.push(st);
      }
      bindDeclarationsInBody(allCaseStmts, switchScope, false);
      scopes.push(switchScope);
      for (const c of node.cases ?? []) {
        if (c.test) visit(c.test, enclosingSymbolId, thisCtx);
        for (const st of c.consequent ?? []) {
          visit(st, enclosingSymbolId, thisCtx);
        }
      }
      scopes.pop();
      return;
    }

    if (node.type === "CatchClause") {
      const catchScope = makeScope();
      if (node.param) bindPatternInScope(node.param, catchScope);
      scopes.push(catchScope);
      if (node.param) visitBindingPattern(node.param, enclosingSymbolId, thisCtx);
      if (node.body) visit(node.body, enclosingSymbolId, thisCtx);
      scopes.pop();
      return;
    }

    if (node.type === "ForStatement") {
      const loopScope = makeScope();
      if (node.init?.type === "VariableDeclaration") {
        bindDeclarationsInBody([node.init], loopScope, false);
      }
      scopes.push(loopScope);
      if (node.init) visit(node.init, enclosingSymbolId, thisCtx);
      if (node.test) visit(node.test, enclosingSymbolId, thisCtx);
      if (node.update) visit(node.update, enclosingSymbolId, thisCtx);
      if (node.body) visit(node.body, enclosingSymbolId, thisCtx);
      scopes.pop();
      return;
    }

    if (node.type === "ForInStatement" || node.type === "ForOfStatement") {
      const loopScope = makeScope();
      if (node.left?.type === "VariableDeclaration") {
        bindDeclarationsInBody([node.left], loopScope, false);
        scopes.push(loopScope);
        visit(node.left, enclosingSymbolId, thisCtx);
      } else {
        scopes.push(loopScope);
        visitAssignmentTarget(node.left, enclosingSymbolId, thisCtx);
      }
      if (node.right) visit(node.right, enclosingSymbolId, thisCtx);
      if (node.body) visit(node.body, enclosingSymbolId, thisCtx);
      scopes.pop();
      return;
    }

    if (node.type === "JSXOpeningElement") {
      visitJSXName(node.name, enclosingSymbolId, thisCtx);
      if (node.typeArguments) visitType(node.typeArguments, enclosingSymbolId);
      for (const attr of node.attributes ?? []) {
        if (attr.type === "JSXSpreadAttribute") {
          visit(attr.argument, enclosingSymbolId, thisCtx);
        } else if (attr.type === "JSXAttribute" && attr.value) {
          visit(attr.value, enclosingSymbolId, thisCtx);
        }
      }
      return;
    }

    if (node.type === "JSXClosingElement") {
      visitJSXName(node.name, enclosingSymbolId, thisCtx);
      return;
    }

    walkAstChildren(node, (c) => visit(c, enclosingSymbolId, thisCtx));
  }

  function visitWrapperTypes(node, enclosingSymbolId) {
    let cur = node;
    while (
      cur &&
      (cur.type === "ParenthesizedExpression" ||
        cur.type === "TSAsExpression" ||
        cur.type === "TSSatisfiesExpression" ||
        cur.type === "TSNonNullExpression" ||
        cur.type === "TSTypeAssertion" ||
        cur.type === "TSInstantiationExpression")
    ) {
      if (cur.typeAnnotation) visitType(cur.typeAnnotation, enclosingSymbolId);
      if (cur.typeArguments) visitType(cur.typeArguments, enclosingSymbolId);
      cur = cur.expression;
    }
  }

  function visitFunction(fnNode, enclosingSymbolId, thisCtx) {
    const fnScope = makeScope();
    scopes.push(fnScope);
    bindTypeParameters(fnNode.typeParameters, fnScope, enclosingSymbolId);
    if (fnNode.type === "FunctionExpression" && fnNode.id?.name) {
      const sym = nodeToSymbol.get(fnNode);
      fnScope.values.set(
        fnNode.id.name,
        sym ? { kind: "symbol", symbolId: sym.id } : { kind: "unknown" }
      );
    }
    for (const param of fnNode.params ?? []) {
      bindPatternInScope(param, fnScope);
    }
    for (const param of fnNode.params ?? []) {
      visitBindingPattern(param, enclosingSymbolId, thisCtx);
    }
    if (fnNode.returnType) visitType(fnNode.returnType, enclosingSymbolId);
    if (fnNode.body) {
      if (fnNode.body.type === "BlockStatement") {
        bindDeclarationsInBody(fnNode.body.body ?? [], fnScope, true);
        for (const st of fnNode.body.body ?? []) {
          visit(st, enclosingSymbolId, thisCtx);
        }
      } else {
        visit(fnNode.body, enclosingSymbolId, thisCtx);
      }
    }
    scopes.pop();
  }

  const topScope = makeScope();
  for (const [name, slot] of importBindings) {
    if (slot.value) topScope.values.set(name, slot.value);
    if (slot.type) topScope.types.set(name, slot.type);
  }
  bindDeclarationsInBody(program.body ?? [], topScope, true);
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
  const argv = process.argv.slice(2);
  const options = {};
  const diffAt = argv.indexOf("--diff");
  if (diffAt >= 0) options.diffBase = argv.splice(diffAt, 2)[1];
  const allAt = argv.indexOf("--all");
  if (allAt >= 0) options.all = argv.splice(allAt, 1).length === 1;
  const rootArg = argv[0];
  if (!rootArg || argv.length !== 1 || (diffAt >= 0 && !options.diffBase)) {
    process.stderr.write("Usage: node indexer/index.mjs <root> [--diff <base-ref> [--all]]\n");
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

  let index;
  try {
    index = indexDirectory(absRoot, options);
  } catch (error) {
    if (!options.diffBase) throw error;
    process.stderr.write(`Error: cannot diff against ${options.diffBase}: ${String(error.stderr || error.message).trim()}\n`);
    process.exit(1);
  }
  process.stdout.write(JSON.stringify(index) + "\n");
}
