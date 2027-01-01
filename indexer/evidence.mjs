import path from "node:path";
import { parseSync, visitorKeys } from "oxc-parser";

const RESOLVE_EXTS = [".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"];
const JS_TO_TS_EXTS = {
  ".js": [".ts", ".tsx", ".js", ".jsx"],
  ".jsx": [".tsx", ".jsx"],
  ".mjs": [".mts", ".mjs"],
  ".cjs": [".cts", ".cjs"],
};

const isRemoved = (file, line) => file.diff?.[line - 1] === "-";
const parsedCache = new WeakMap();

function unwrapExpr(node) {
  let cur = node;
  while (
    cur &&
    (cur.type === "ParenthesizedExpression" ||
      cur.type === "TSAsExpression" ||
      cur.type === "TSSatisfiesExpression" ||
      cur.type === "TSNonNullExpression" ||
      cur.type === "TSTypeAssertion" ||
      cur.type === "TSInstantiationExpression" ||
      cur.type === "ChainExpression")
  ) {
    cur = cur.expression;
  }
  return cur;
}

function isFunctionExpr(node) {
  const u = unwrapExpr(node);
  return u !== null && u !== undefined && (u.type === "FunctionExpression" || u.type === "ArrowFunctionExpression");
}

function getPropertyKeyName(node) {
  if (!node || node.computed) {return null;}
  const key = node.key;
  if (!key) {return null;}
  if (key.type === "Identifier") {return key.name;}
  if (key.type === "PrivateIdentifier") {return `#${key.name}`;}
  if (key.type === "Literal" && typeof key.value === "string") {return key.value;}
  return null;
}

function getMemberPropName(node) {
  if (!node || node.type !== "MemberExpression" || node.computed) {return null;}
  const prop = node.property;
  if (!prop) {return null;}
  if (prop.type === "Identifier") {return prop.name;}
  if (prop.type === "PrivateIdentifier") {return `#${prop.name}`;}
  return null;
}

function walkAst(node, enter) {
  if (!node || typeof node.type !== "string") {return;}
  if (enter(node) === false) {return;}
  const keys = visitorKeys[node.type];
  if (!keys) {return;}
  for (const key of keys) {
    const child = node[key];
    if (!child) {continue;}
    if (Array.isArray(child)) {
      for (const item of child) {
        if (item && typeof item.type === "string") {walkAst(item, enter);}
      }
    } else if (typeof child.type === "string") {
      walkAst(child, enter);
    }
  }
}

function walkThisScope(root, skipNode, enter) {
  if (!root || root === skipNode) {return;}
  walkAst(root, (node) => {
    if (node === skipNode) {return false;}
    if (
      node !== root &&
      (node.type === "ClassDeclaration" ||
        node.type === "ClassExpression" ||
        node.type === "FunctionDeclaration" ||
        node.type === "FunctionExpression")
    ) {
      return false;
    }
    return enter(node);
  });
}

function walkClassThis(clsNode, skipNode, enter) {
  for (const item of clsNode.body?.body ?? []) {
    if (item === skipNode || item.static) {continue;}
    if (item.type === "MethodDefinition" && item.value?.body) {
      walkThisScope(item.value.body, skipNode, enter);
    } else if (item.type === "PropertyDefinition" && item.value) {
      walkThisScope(item.value, skipNode, enter);
    }
  }
}

function getParsed(file) {
  if (parsedCache.has(file)) {return parsedCache.get(file);}

  // Blank removed diff lines so 1-based AST lines stay aligned with file.lines.
  const activeLines = (file.lines ?? []).map((l, i) => (file.diff?.[i] === "-" ? "" : l));
  const source = activeLines.join("\n");

  let res;
  try {
    res = parseSync(file.path, source);
    if (res.errors.length > 0) {
      const ext = path.posix.extname(file.path).toLowerCase();
      if (ext === ".js" || ext === ".mjs" || ext === ".cjs") {
        const jsxRes = parseSync(file.path, source, { lang: "jsx" });
        if (jsxRes.errors.length < res.errors.length) {res = jsxRes;}
      }
    }
  } catch {
    parsedCache.set(file, null);
    return null;
  }

  if (!res || res.errors.length > 0 || !res.program) {
    parsedCache.set(file, null);
    return null;
  }

  const lineStarts = [0];
  for (let i = 0; i < source.length; i++) {
    if (source.charCodeAt(i) === 10) {lineStarts.push(i + 1);}
  }
  const lineOf = (offset) => {
    let lo = 0;
    let hi = lineStarts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (lineStarts[mid] <= offset) {lo = mid;}
      else {hi = mid - 1;}
    }
    return lo + 1;
  };
  const endLineOf = (start, end) => (end > start ? lineOf(end - 1) : lineOf(start));

  const classes = [];
  walkAst(res.program, (node) => {
    if (node.type === "ClassDeclaration" || node.type === "ClassExpression") {
      classes.push({ node, startLine: lineOf(node.start), endLine: endLineOf(node.start, node.end) });
    }
  });

  const imports = new Map();
  for (const stmt of res.program.body ?? []) {
    if (stmt.type !== "ImportDeclaration" || stmt.importKind === "type") {continue;}
    const spec = stmt.source?.value;
    if (typeof spec !== "string" || (!spec.startsWith("./") && !spec.startsWith("../"))) {continue;}
    for (const sp of stmt.specifiers ?? []) {
      if (sp.importKind === "type") {continue;}
      if (sp.type === "ImportDefaultSpecifier" && sp.local?.name) {
        imports.set(sp.local.name, { spec, imported: sp.local.name, isDefault: true });
      } else if (sp.type === "ImportSpecifier" && sp.local?.name) {
        const imported = sp.imported?.type === "Identifier" ? sp.imported.name : sp.imported?.value;
        if (typeof imported === "string") {
          imports.set(sp.local.name, { spec, imported, isDefault: false });
        }
      }
    }
  }

  const parsed = { program: res.program, lineOf, endLineOf, classes, imports, classInfoCache: new Map() };
  parsedCache.set(file, parsed);
  return parsed;
}

function innermost(symbols, line, pred) {
  let best = null;
  for (const s of symbols) {
    if (!pred(s)) {continue;}
    if (s.startLine <= line && line <= s.endLine) {
      if (!best || s.endLine - s.startLine < best.endLine - best.startLine) {best = s;}
    }
  }
  return best;
}

function enclosingClass(file, sym) {
  let best = null;
  for (const s of file.symbols) {
    if (s.kind !== "class") {continue;}
    if (s.startLine <= sym.startLine && sym.endLine <= s.endLine) {
      if (!best || s.endLine - s.startLine < best.endLine - best.startLine) {best = s;}
    }
  }
  return best;
}

function enclosingMember(file, cls, line) {
  const sym = innermost(
    file.symbols,
    line,
    (s) =>
      (s.kind === "method" || s.kind === "property" || s.kind === "function") &&
      s.startLine >= cls.startLine &&
      s.endLine <= cls.endLine
  );
  if (sym) {return sym;}
  return { name: cls.name, startLine: line, endLine: line };
}

function findClassNode(parsed, cls) {
  let best = null;
  for (const c of parsed.classes) {
    if (c.startLine === cls.startLine && c.endLine === cls.endLine) {return c.node;}
    if (c.startLine <= cls.startLine && cls.endLine <= c.endLine) {
      if (!best || c.endLine - c.startLine < best.endLine - best.startLine) {best = c;}
    }
  }
  return best?.node ?? null;
}

function matchMemberSymbol(file, cls, keyName, startLine, endLine, kind) {
  const fullName = `${cls.name}.${keyName}`;
  let fallback = null;
  for (const s of file.symbols) {
    if (s.kind !== kind || s.name !== fullName) {continue;}
    if (s.startLine < cls.startLine || s.endLine > cls.endLine) {continue;}
    if (s.startLine === startLine && s.endLine === endLine) {return s;}
    if (!fallback) {fallback = s;}
  }
  return fallback;
}

function getClassInfo(file, parsed, cls) {
  if (parsed.classInfoCache.has(cls)) {return parsed.classInfoCache.get(cls);}

  const clsNode = findClassNode(parsed, cls);
  if (!clsNode) {
    parsed.classInfoCache.set(cls, null);
    return null;
  }

  const methods = new Map();
  const getters = new Map();
  const setters = new Set();
  const fieldBindings = new Map();
  const fieldInitializers = new Map();
  const memberBySym = new Map();

  for (const item of clsNode.body?.body ?? []) {
    if (item.static) {continue;}
    const keyName = getPropertyKeyName(item);
    if (!keyName) {continue;}
    const startLine = parsed.lineOf(item.start);
    const endLine = parsed.endLineOf(item.start, item.end);

    if (item.type === "MethodDefinition") {
      const sym = matchMemberSymbol(file, cls, keyName, startLine, endLine, "method");
      const entry = { sym, node: item, kind: item.kind, name: keyName };
      if (sym) {memberBySym.set(sym, entry);}
      if (item.kind === "method" && !methods.has(keyName)) {methods.set(keyName, entry);}
      else if (item.kind === "get" && !getters.has(keyName)) {getters.set(keyName, entry);}
      else if (item.kind === "set") {setters.add(keyName);}
    } else if (item.type === "PropertyDefinition") {
      if (isFunctionExpr(item.value)) {
        const sym = matchMemberSymbol(file, cls, keyName, startLine, endLine, "method");
        const entry = { sym, node: item, kind: "method", name: keyName };
        if (sym) {memberBySym.set(sym, entry);}
        if (!methods.has(keyName)) {methods.set(keyName, entry);}
      } else {
        const sym = matchMemberSymbol(file, cls, keyName, startLine, endLine, "property");
        const entry = { sym, node: item, kind: "field", name: keyName };
        if (sym) {memberBySym.set(sym, entry);}

        const init = unwrapExpr(item.value);
        if (init?.type === "NewExpression") {
          if (!fieldInitializers.has(keyName)) {
            fieldInitializers.set(keyName, parsed.lineOf(item.key.start));
          }
          const callee = unwrapExpr(init.callee);
          if (callee?.type === "Identifier" && !fieldBindings.has(keyName)) {
            fieldBindings.set(keyName, callee.name);
          }
        }
      }
    }
  }

  walkClassThis(clsNode, null, (node) => {
    if (node.type !== "AssignmentExpression" || node.operator !== "=") {return;}
    const lhs = unwrapExpr(node.left);
    if (lhs?.type !== "MemberExpression" || unwrapExpr(lhs.object)?.type !== "ThisExpression") {return;}
    const fieldName = getMemberPropName(lhs);
    if (!fieldName || fieldBindings.has(fieldName)) {return;}
    const rhs = unwrapExpr(node.right);
    if (rhs?.type !== "NewExpression") {return;}
    const callee = unwrapExpr(rhs.callee);
    if (callee?.type === "Identifier") {fieldBindings.set(fieldName, callee.name);}
  });

  const info = { clsNode, methods, getters, setters, fieldBindings, fieldInitializers, memberBySym };
  parsed.classInfoCache.set(cls, info);
  return info;
}

function findFocusNode(parsed, clsInfo, focusSymbol) {
  const direct = clsInfo.memberBySym.get(focusSymbol);
  if (direct) {return direct.node;}

  let best = null;
  let bestSpan = -1;
  walkAst(clsInfo.clsNode, (node) => {
    if (
      node.type !== "ArrowFunctionExpression" &&
      node.type !== "FunctionExpression" &&
      node.type !== "FunctionDeclaration" &&
      node.type !== "MethodDefinition"
    ) {
      return;
    }
    const startLine = parsed.lineOf(node.start);
    const endLine = parsed.endLineOf(node.start, node.end);
    if (startLine >= focusSymbol.startLine && endLine <= focusSymbol.endLine) {
      const span = endLine - startLine;
      if (span > bestSpan) {
        best = node;
        bestSpan = span;
      }
    }
  });
  return best;
}

function finalReturnedThisCall(methodNode, parsed) {
  const fn =
    methodNode?.type === "MethodDefinition"
      ? methodNode.value
      : methodNode?.type === "PropertyDefinition"
        ? unwrapExpr(methodNode.value)
        : null;
  if (!fn) {return null;}

  let retExpr;
  if (fn.body?.type === "BlockStatement") {
    const stmts = fn.body.body;
    if (!Array.isArray(stmts) || stmts.length === 0) {return null;}
    const last = stmts.at(-1);
    if (last.type !== "ReturnStatement" || !last.argument) {return null;}
    retExpr = last.argument;
  } else if (fn.type === "ArrowFunctionExpression" && fn.body) {
    retExpr = fn.body;
  } else {
    return null;
  }

  let expr = unwrapExpr(retExpr);
  if (expr?.type === "AwaitExpression") {expr = unwrapExpr(expr.argument);}
  if (expr?.type !== "CallExpression") {return null;}

  const callee = unwrapExpr(expr.callee);
  if (callee?.type !== "MemberExpression") {return null;}
  if (unwrapExpr(callee.object)?.type !== "ThisExpression") {return null;}

  const name = getMemberPropName(callee);
  if (!name) {return null;}
  return { name, line: parsed.lineOf(callee.property.start) };
}

function simpleGetterPrivateField(getterNode) {
  const stmts = getterNode?.value?.body?.body;
  if (!Array.isArray(stmts) || stmts.length !== 1) {return null;}
  const stmt = stmts[0];
  if (stmt.type !== "ReturnStatement" || !stmt.argument) {return null;}
  const arg = unwrapExpr(stmt.argument);
  if (
    arg?.type === "MemberExpression" &&
    !arg.computed &&
    unwrapExpr(arg.object)?.type === "ThisExpression" &&
    arg.property?.type === "PrivateIdentifier"
  ) {
    return `#${arg.property.name}`;
  }
  return null;
}

function formatStateLabel(fieldName, node) {
  if (node.type === "AssignmentExpression" && node.operator === "=") {
    const rhs = unwrapExpr(node.right);
    if (rhs?.type === "Literal" && typeof rhs.value === "boolean") {
      return `${fieldName} = ${rhs.value}`;
    }
  }
  return fieldName;
}

function findThisFieldWrites(parsed, clsNode, fieldName, skipNode) {
  const writes = [];
  walkClassThis(clsNode, skipNode, (node) => {
    let target = null;
    if (node.type === "AssignmentExpression") {target = unwrapExpr(node.left);}
    else if (node.type === "UpdateExpression") {target = unwrapExpr(node.argument);}
    if (!target || target.type !== "MemberExpression") {return;}
    if (unwrapExpr(target.object)?.type !== "ThisExpression") {return;}
    if (getMemberPropName(target) !== fieldName) {return;}
    writes.push({
      line: parsed.lineOf(target.property.start),
      stateLabel: formatStateLabel(fieldName, node),
    });
  });
  return writes;
}

function resolveRelativeFile(fromPath, spec, filesByPath) {
  if (!spec.startsWith("./") && !spec.startsWith("../")) {return null;}
  const dir = path.posix.dirname(fromPath);
  const raw = path.posix.normalize(dir === "." ? spec : `${dir}/${spec}`);
  if (filesByPath.has(raw)) {return filesByPath.get(raw);}

  const ext = path.posix.extname(raw).toLowerCase();
  const stem = ext ? raw.slice(0, -ext.length) : raw;
  const mapped = JS_TO_TS_EXTS[ext];
  if (mapped) {
    for (const cand of mapped) {
      const hit = filesByPath.get(stem + cand);
      if (hit) {return hit;}
    }
  }
  for (const cand of RESOLVE_EXTS) {
    const hit = filesByPath.get(raw + cand);
    if (hit) {return hit;}
  }
  for (const cand of RESOLVE_EXTS) {
    const hit = filesByPath.get(`${raw}/index${cand}`);
    if (hit) {return hit;}
  }
  return null;
}

export function evidence(index, focusSymbol, file) {
  if (!index || !focusSymbol || !file) {return [];}

  const results = [];
  const seen = new Set();
  const filesByPath = new Map((index.files ?? []).map((f) => [f.path, f]));
  const focusAnchor = focusSymbol.nameLine ?? focusSymbol.startLine;
  const inFocus = (n) => n >= focusSymbol.startLine && n <= focusSymbol.endLine;

  const push = (item) => {
    if (item.file === file && item.start === focusSymbol.startLine && item.end === focusSymbol.endLine) {return false;}
    const key = `${item.role}|${item.file.path}|${item.start}|${item.end}`;
    if (seen.has(key)) {return false;}
    seen.add(key);
    results.push(item);
    return true;
  };

  const cls = enclosingClass(file, focusSymbol);
  const parsed = cls ? getParsed(file) : null;
  const clsInfo = cls && parsed ? getClassInfo(file, parsed, cls) : null;

  if (cls && parsed && clsInfo) {
    const focusEntry = clsInfo.memberBySym.get(focusSymbol) ?? null;
    const focusNode = findFocusNode(parsed, clsInfo, focusSymbol);

    if (focusEntry && (focusEntry.kind === "method" || focusEntry.kind === "get")) {
      const focusName = focusEntry.name;
      const pureWriteTargets = new Set();
      walkClassThis(clsInfo.clsNode, focusNode, (node) => {
        if (node.type === "AssignmentExpression" && node.operator === "=") {
          const lhs = unwrapExpr(node.left);
          if (lhs?.type === "MemberExpression") {pureWriteTargets.add(lhs);}
          return;
        }
        if (focusEntry.kind === "method") {
          if (node.type !== "CallExpression") {return;}
          const callee = unwrapExpr(node.callee);
          if (callee?.type !== "MemberExpression") {return;}
          if (unwrapExpr(callee.object)?.type !== "ThisExpression") {return;}
          if (getMemberPropName(callee) !== focusName) {return;}
          const line = parsed.lineOf(callee.property.start);
          if (inFocus(line) || isRemoved(file, line)) {return;}
          const enc = enclosingMember(file, cls, line);
          push({
            role: "caller",
            title: enc.name,
            file,
            start: enc.startLine,
            end: enc.endLine,
            line,
            anchor: focusAnchor,
          });
        } else if (node.type === "MemberExpression") {
          if (pureWriteTargets.has(node)) {return;}
          if (unwrapExpr(node.object)?.type !== "ThisExpression") {return;}
          if (getMemberPropName(node) !== focusName) {return;}
          const line = parsed.lineOf(node.property.start);
          if (inFocus(line) || isRemoved(file, line)) {return;}
          const enc = enclosingMember(file, cls, line);
          push({
            role: "caller",
            title: enc.name,
            file,
            start: enc.startLine,
            end: enc.endLine,
            line,
            anchor: focusAnchor,
          });
        }
      });
    }

    const fieldsRead = new Map();
    const resolvedGetterUses = [];
    const resolvedClassCache = new Map();

    const resolveClass = (className) => {
      if (resolvedClassCache.has(className)) {return resolvedClassCache.get(className);}
      let hit = null;
      const localCls = file.symbols.find((s) => s.kind === "class" && s.name === className);
      if (localCls) {
        const targetClsInfo = getClassInfo(file, parsed, localCls);
        if (targetClsInfo) {hit = { targetFile: file, targetParsed: parsed, targetCls: localCls, targetClsInfo };}
      } else {
        const imp = parsed.imports.get(className);
        const targetFile = imp ? resolveRelativeFile(file.path, imp.spec, filesByPath) : null;
        if (targetFile) {
          const targetCls =
            targetFile.symbols.find((s) => s.kind === "class" && s.name === imp.imported) ??
            (imp.isDefault ? targetFile.symbols.find((s) => s.kind === "class") : null);
          const targetParsed = targetCls ? getParsed(targetFile) : null;
          const targetClsInfo = targetCls && targetParsed ? getClassInfo(targetFile, targetParsed, targetCls) : null;
          if (targetClsInfo) {hit = { targetFile, targetParsed, targetCls, targetClsInfo };}
        }
      }
      resolvedClassCache.set(className, hit);
      return hit;
    };

    const recordFieldRead = (name, line) => {
      if (clsInfo.methods.has(name) || clsInfo.getters.has(name) || clsInfo.setters.has(name)) {return;}
      if (!fieldsRead.has(name)) {fieldsRead.set(name, line);}
    };

    const emitMethodUse = (targetFile, targetParsed, targetClsInfo, target, anchor) => {
      if (!target?.sym || target.sym === focusSymbol) {return;}
      const added = push({
        role: "use",
        methodCall: true,
        title: target.sym.name,
        file: targetFile,
        start: target.sym.startLine,
        end: target.sym.endLine,
        line: target.sym.nameLine ?? target.sym.startLine,
        anchor,
      });
      if (!added) {return;}
      const ret = finalReturnedThisCall(target.node, targetParsed);
      if (!ret || isRemoved(targetFile, ret.line)) {return;}
      const retTarget = targetClsInfo.methods.get(ret.name);
      if (!retTarget?.sym || retTarget.sym === target.sym || retTarget.sym === focusSymbol) {return;}
      push({
        role: "returns",
        title: retTarget.sym.name,
        file: targetFile,
        start: retTarget.sym.startLine,
        end: retTarget.sym.endLine,
        line: retTarget.sym.nameLine ?? retTarget.sym.startLine,
        anchor: ret.line,
      });
    };

    const focusBody =
      focusNode?.type === "MethodDefinition"
        ? focusNode.value?.body
        : focusNode?.type === "PropertyDefinition"
          ? focusNode.value
          : focusNode?.body ?? focusNode;

    if (focusBody) {
      const callCallees = new Set();
      const pureWriteTargets = new Set();

      walkThisScope(focusBody, null, (node) => {
        if (node.type === "AssignmentExpression" && node.operator === "=") {
          const lhs = unwrapExpr(node.left);
          if (lhs?.type === "MemberExpression") {pureWriteTargets.add(lhs);}
          return;
        }

        if (node.type === "CallExpression") {
          const callee = unwrapExpr(node.callee);
          if (callee?.type !== "MemberExpression") {return;}
          callCallees.add(callee);

          const propName = getMemberPropName(callee);
          if (!propName) {return;}
          const obj = unwrapExpr(callee.object);
          const anchor = parsed.lineOf(callee.property.start);
          if (isRemoved(file, anchor)) {return;}

          if (obj?.type === "ThisExpression") {
            const target = clsInfo.methods.get(propName);
            if (target?.sym && target.sym !== focusSymbol) {
              emitMethodUse(file, parsed, clsInfo, target, anchor);
            } else if (!target) {
              recordFieldRead(propName, anchor);
            }
          } else if (obj?.type === "MemberExpression" && unwrapExpr(obj.object)?.type === "ThisExpression") {
            const fieldName = getMemberPropName(obj);
            if (!fieldName) {return;}
            recordFieldRead(fieldName, parsed.lineOf(obj.property.start));
            const className = clsInfo.fieldBindings.get(fieldName);
            const resolved = className ? resolveClass(className) : null;
            const target = resolved?.targetClsInfo.methods.get(propName);
            if (target?.sym) {
              emitMethodUse(resolved.targetFile, resolved.targetParsed, resolved.targetClsInfo, target, anchor);
            }
          }
          return;
        }

        if (node.type === "MemberExpression") {
          if (callCallees.has(node) || pureWriteTargets.has(node)) {return;}
          const propName = getMemberPropName(node);
          if (!propName) {return;}
          const obj = unwrapExpr(node.object);
          const anchor = parsed.lineOf(node.property.start);
          if (isRemoved(file, anchor)) {return;}

          if (obj?.type === "ThisExpression") {
            const getter = clsInfo.getters.get(propName);
            if (getter?.sym && getter.sym !== focusSymbol) {
              push({
                role: "use",
                title: getter.sym.name,
                file,
                start: getter.sym.startLine,
                end: getter.sym.endLine,
                line: getter.sym.nameLine ?? getter.sym.startLine,
                anchor,
              });
              resolvedGetterUses.push({
                targetFile: file,
                targetParsed: parsed,
                targetCls: cls,
                targetClsInfo: clsInfo,
                getterNode: getter.node,
                anchor,
              });
            } else {
              recordFieldRead(propName, anchor);
            }
          } else if (obj?.type === "MemberExpression" && unwrapExpr(obj.object)?.type === "ThisExpression") {
            const fieldName = getMemberPropName(obj);
            if (!fieldName) {return;}
            recordFieldRead(fieldName, parsed.lineOf(obj.property.start));
            const className = clsInfo.fieldBindings.get(fieldName);
            const resolved = className ? resolveClass(className) : null;
            const getter = resolved?.targetClsInfo.getters.get(propName);
            if (getter?.sym) {
              push({
                role: "use",
                title: getter.sym.name,
                file: resolved.targetFile,
                start: getter.sym.startLine,
                end: getter.sym.endLine,
                line: getter.sym.nameLine ?? getter.sym.startLine,
                anchor,
              });
              resolvedGetterUses.push({
                targetFile: resolved.targetFile,
                targetParsed: resolved.targetParsed,
                targetCls: resolved.targetCls,
                targetClsInfo: resolved.targetClsInfo,
                getterNode: getter.node,
                anchor,
              });
            }
          }
        }
      });
    }

    for (const [field, anchor] of fieldsRead) {
      for (const { line, stateLabel } of findThisFieldWrites(parsed, clsInfo.clsNode, field, focusNode)) {
        if (inFocus(line) || isRemoved(file, line)) {continue;}
        const enc = enclosingMember(file, cls, line);
        push({
          role: "state",
          title: enc.name,
          stateLabel,
          file,
          start: enc.startLine,
          end: enc.endLine,
          line,
          anchor,
        });
      }
    }

    const seenGetterFields = new Set();
    for (const use of resolvedGetterUses) {
      const privateField = simpleGetterPrivateField(use.getterNode);
      if (!privateField) {continue;}
      const gKey = `${use.targetFile.path}|${use.targetCls.startLine}|${privateField}`;
      if (seenGetterFields.has(gKey)) {continue;}
      seenGetterFields.add(gKey);
      const skip = use.targetFile === file ? focusNode : use.getterNode;
      for (const { line, stateLabel } of findThisFieldWrites(use.targetParsed, use.targetClsInfo.clsNode, privateField, skip)) {
        if (isRemoved(use.targetFile, line)) {continue;}
        if (use.targetFile === file && inFocus(line)) {continue;}
        const enc = enclosingMember(use.targetFile, use.targetCls, line);
        push({
          role: "state",
          title: enc.name,
          stateLabel,
          file: use.targetFile,
          start: enc.startLine,
          end: enc.endLine,
          line,
          anchor: use.anchor,
        });
      }
    }

    for (const [field, anchor] of fieldsRead) {
      const line = clsInfo.fieldInitializers.get(field);
      if (line === null || line === undefined || inFocus(line) || isRemoved(file, line)) {continue;}
      const enc = enclosingMember(file, cls, line);
      push({
        role: "state",
        title: enc.name,
        stateLabel: field,
        file,
        start: enc.startLine,
        end: enc.endLine,
        line,
        anchor,
      });
    }
  }

  const matchingCalls = (index.calls ?? [])
    .filter((call) => !call.inferred && call.to === focusSymbol.id)
    .sort((a, b) =>
      a.file < b.file ? -1 : a.file > b.file ? 1 : a.line - b.line || (a.column ?? 0) - (b.column ?? 0)
    );
  for (const call of matchingCalls) {
    const callerFile = filesByPath.get(call.file);
    if (!callerFile || isRemoved(callerFile, call.line)) {continue;}
    if (callerFile === file && inFocus(call.line)) {continue;}
    const enc =
      (call.from && callerFile.symbols.find((s) => s.id === call.from)) ||
      innermost(
        callerFile.symbols,
        call.line,
        (s) => s.kind === "function" || s.kind === "method" || s.kind === "property"
      );
    push({
      role: "caller",
      title: enc ? enc.name : callerFile.path,
      file: callerFile,
      start: enc ? enc.startLine : call.line,
      end: enc ? enc.endLine : call.line,
      line: call.line,
      anchor: focusAnchor,
    });
  }

  return results;
}
