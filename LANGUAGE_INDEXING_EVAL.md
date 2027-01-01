# Language indexing evaluation

Build a repeatable way to decide whether an Atlas language adapter is ready to ship and whether Tree-sitter or a semantic backend serves that language better. Start by measuring declarations, call links, and references independently. A language can be ready for symbol navigation while call resolution is still experimental.

## Fixtures with expected answers

Start with short, hand-labeled source files, including a few small projects with multiple files. For each case, record the source span and its expected declaration, call target, or reference target. Mark sites where Atlas should emit no link because the target is external, dynamic, or ambiguous. Use repository-relative paths and source spans to match across adapters. Atlas symbol IDs can differ between implementations.

Cover the cases that matter in each language.

- Declarations, nested scopes, shadowing, and repeated names across files.
- Same-file calls, cross-file calls, aliased imports, and missing dependencies.
- Methods, overloads, and interface or trait dispatch where applicable.
- Build tags, conditional compilation, workspace or module boundaries, and macros where applicable.
- Incomplete source and Unicode before a symbol or call site.

Run these fixtures through the normal indexer entry point. Report correct links, missing links, wrong targets, and links emitted for sites that should remain unresolved. Compute precision and recall separately for declarations, calls, and general references. A wrong target counts against both precision and recall. Report any intentionally unsupported cases explicitly.

## Checks on real projects

Pin the revision and record the directory indexed, adapter version, toolchain version, and relevant build settings. Good starting inputs include `pstr` for Go, Atlas’s Linux viewer plus a second Rust crate or workspace, `clipping/openshorts` for Python, and OpenJDK’s `java.util` sources for Java.

Where available, compare Atlas with a compiler-backed index, a language server, or a SCIP index at the same revision and build settings. Spot-check agreements and review a sample of disagreements by feature. Treat the other index as comparison evidence. Use the source and build context to decide which destination is correct. Keep any discovered regression as a small fixture.

The earlier `pstr` comparison is a useful starting case. The prototype matched 87 of 118 existing call links, and all 31 missing links targeted methods. The Rust prototype matched all 153 existing call links in Atlas’s Linux viewer. Those comparisons measured agreement on one project per language.

## Performance and release decisions

Measure first-run and warm indexing time on the same machine and inputs. Count setup or dependency downloads separately, report median time over repeated runs, and record peak memory and toolchain requirements. Include a small and a larger project so a fast result on a fixture does not hide scaling problems.

For a new language, use the fixtures to define the initial support level. Ship declaration navigation once spans are reliable. Enable call or reference links for cases the adapter resolves reliably, and leave unsupported cases unresolved. Keep a semantic backend where it delivers important coverage, such as Go’s typed method calls. Before replacing a backend, review regressions in Atlas’s navigation and weigh them against any improvement in setup cost or indexing time.

## References

- [Tree-sitter code navigation and tag tests](https://tree-sitter.github.io/tree-sitter/4-code-navigation.html)
- [SCIP index test file format](https://github.com/scip-code/scip/blob/main/docs/test_file_format.md)
- [Sourcegraph precise code navigation](https://sourcegraph.com/docs/code-navigation/precise-code-navigation)
