// Build and run this helper independently of the project being indexed.
package main

import (
	"encoding/json"
	"fmt"
	"go/ast"
	"go/build"
	"go/parser"
	"go/token"
	"go/types"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"unicode/utf16"
)

type symbol struct {
	ID             string `json:"id"`
	Name           string `json:"name"`
	Kind           string `json:"kind"`
	StartLine      int    `json:"startLine"`
	EndLine        int    `json:"endLine"`
	NameLine       int    `json:"nameLine"`
	NameColumn     int    `json:"nameColumn"`
	NameEndColumn  int    `json:"nameEndColumn"`
	NavigationKind string `json:"navigationKind,omitempty"`
}

type file struct {
	Path    string   `json:"path"`
	Lines   []string `json:"lines"`
	Symbols []symbol `json:"symbols"`
	tree    *ast.File
	pkg     *sourcePackage
	owners  map[*ast.FuncDecl]string
}

type edge struct {
	From      *string `json:"from"`
	To        string  `json:"to"`
	File      string  `json:"file"`
	Line      int     `json:"line"`
	Column    int     `json:"column"`
	EndColumn int     `json:"endColumn"`
}

type graph struct {
	Files []*file `json:"files"`
	Calls []edge  `json:"calls"`
	Refs  []edge  `json:"refs"`
}

type sourcePackage struct {
	path     string
	files    []*ast.File
	info     types.Info
	checked  *types.Package
	checking bool
}

type sourceImporter struct {
	positions *token.FileSet
	packages  map[string]*sourcePackage
}

func (i sourceImporter) Import(path string) (*types.Package, error) {
	pkg := i.packages[path]
	if pkg == nil || pkg.checking {
		return nil, fmt.Errorf("package %q is unavailable", path)
	}
	return i.check(pkg), nil
}

func (i sourceImporter) check(pkg *sourcePackage) *types.Package {
	if pkg.checked != nil {
		return pkg.checked
	}
	pkg.checking = true
	defer func() { pkg.checking = false }()
	conf := types.Config{
		Importer: i,
		Error:    func(error) {}, // Keep useful bindings in packages with missing dependencies.
	}
	pkg.checked, _ = conf.Check(pkg.path, i.positions, pkg.files, &pkg.info)
	return pkg.checked
}

func modulePath(root, dir string, modules map[string]string) string {
	for current := dir; ; current = filepath.Dir(current) {
		name, cached := modules[current]
		if !cached {
			data, _ := os.ReadFile(filepath.Join(root, current, "go.mod"))
			for _, line := range strings.Split(string(data), "\n") {
				fields := strings.Fields(line)
				if len(fields) >= 2 && fields[0] == "module" {
					name = fields[1]
					if decoded, err := strconv.Unquote(name); err == nil {
						name = decoded
					}
					break
				}
			}
			modules[current] = name
		}
		if name != "" {
			suffix, _ := filepath.Rel(current, dir)
			if suffix == "." {
				return name
			}
			return name + "/" + filepath.ToSlash(suffix)
		}
		if current == "." {
			return "./" + filepath.ToSlash(dir)
		}
	}
}

func callee(expr ast.Expr) *ast.Ident {
	switch expr := expr.(type) {
	case *ast.Ident:
		return expr
	case *ast.SelectorExpr:
		return expr.Sel
	case *ast.ParenExpr:
		return callee(expr.X)
	case *ast.IndexExpr:
		return callee(expr.X)
	case *ast.IndexListExpr:
		return callee(expr.X)
	}
	return nil
}

func utf16Columns(s string) int {
	return len(utf16.Encode([]rune(s)))
}

func (f *file) span(positions *token.FileSet, name *ast.Ident) (int, int, int) {
	pos := positions.PositionFor(name.Pos(), false)
	end := positions.PositionFor(name.End(), false)
	line := f.Lines[pos.Line-1]
	return pos.Line, utf16Columns(line[:pos.Column-1]), utf16Columns(line[:end.Column-1])
}

func (f *file) collectSymbols(positions *token.FileSet, targets map[types.Object]string) {
	used := make(map[string]bool)
	add := func(node ast.Node, name *ast.Ident, label, kind string) string {
		line, col, endCol := f.span(positions, name)
		base := f.Path + "#" + label
		id := base
		for suffix := 2; used[id]; suffix++ {
			id = fmt.Sprintf("%s@%d_%d", base, line, suffix)
		}
		used[id] = true
		navigationKind := ""
		if spec, ok := node.(*ast.TypeSpec); ok && !spec.Assign.IsValid() {
			if _, isStruct := spec.Type.(*ast.StructType); isStruct {
				navigationKind = "struct"
			}
		}
		f.Symbols = append(f.Symbols, symbol{
			id, label, kind, positions.PositionFor(node.Pos(), false).Line,
			positions.PositionFor(node.End()-1, false).Line, line, col, endCol, navigationKind,
		})
		if f.pkg != nil {
			if object := f.pkg.info.Defs[name]; object != nil {
				targets[object] = id
			}
		}
		return id
	}

	for _, declaration := range f.tree.Decls {
		switch decl := declaration.(type) {
		case *ast.FuncDecl:
			label, kind := decl.Name.Name, "function"
			if decl.Recv != nil && len(decl.Recv.List) > 0 {
				kind = "method"
				receiver := decl.Recv.List[0].Type
				if pointer, ok := receiver.(*ast.StarExpr); ok {
					receiver = pointer.X
				}
				if name := callee(receiver); name != nil {
					label = name.Name + "." + label
				}
			}
			f.owners[decl] = add(decl, decl.Name, label, kind)
		case *ast.GenDecl:
			for _, spec := range decl.Specs {
				switch spec := spec.(type) {
				case *ast.TypeSpec:
					add(spec, spec.Name, spec.Name.Name, "type")
				case *ast.ValueSpec:
					kind := "variable"
					if decl.Tok == token.CONST {
						kind = "constant"
					}
					for _, name := range spec.Names {
						add(spec, name, name.Name, kind)
					}
				}
			}
		}
	}
}

func (f *file) collectEdges(result *graph, positions *token.FileSet, targets map[types.Object]string) {
	uses := f.pkg.info.Uses
	for _, decl := range f.tree.Decls {
		var owner *string
		if fn, ok := decl.(*ast.FuncDecl); ok {
			id := f.owners[fn]
			owner = &id
		}
		site := func(name *ast.Ident, target string) edge {
			line, col, end := f.span(positions, name)
			return edge{owner, target, f.Path, line, col, end}
		}
		ast.Inspect(decl, func(node ast.Node) bool {
			switch node := node.(type) {
			case *ast.CallExpr:
				name := callee(node.Fun)
				if fn, ok := uses[name].(*types.Func); ok && owner != nil {
					if target := targets[fn.Origin()]; target != "" {
						result.Calls = append(result.Calls, site(name, target))
					}
				}
			case *ast.Ident:
				object := uses[node]
				if fn, ok := object.(*types.Func); ok {
					object = fn.Origin()
				}
				if target := targets[object]; target != "" {
					result.Refs = append(result.Refs, site(node, target))
				}
			}
			return true
		})
	}
}

func index(root string, paths []string) graph {
	result := graph{Files: []*file{}, Calls: []edge{}, Refs: []edge{}}
	positions := token.NewFileSet()
	importer := sourceImporter{positions, make(map[string]*sourcePackage)}
	packages := make(map[string]*sourcePackage)
	modules := make(map[string]string)
	for _, rel := range paths {
		full := filepath.Join(root, rel)
		data, err := os.ReadFile(full)
		if err != nil {
			continue
		}
		f := &file{Path: rel, Lines: strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n"),
			Symbols: []symbol{}, owners: make(map[*ast.FuncDecl]string)}
		result.Files = append(result.Files, f)
		f.tree, err = parser.ParseFile(positions, full, data, parser.SkipObjectResolution)
		if err != nil {
			f.tree = nil
			continue
		}
		matches, err := build.Default.MatchFile(filepath.Dir(full), filepath.Base(full))
		if err != nil || !matches {
			continue
		}
		path := modulePath(root, filepath.Dir(filepath.FromSlash(rel)), modules)
		packageName := f.tree.Name.Name
		key := path + "\x00" + packageName
		pkg := packages[key]
		if pkg == nil {
			pkg = &sourcePackage{path: path, info: types.Info{
				Defs: make(map[*ast.Ident]types.Object),
				Uses: make(map[*ast.Ident]types.Object),
			}}
			packages[key] = pkg
		}
		if !strings.HasSuffix(packageName, "_test") {
			importer.packages[path] = pkg
		}
		pkg.files = append(pkg.files, f.tree)
		f.pkg = pkg
	}

	targets := make(map[types.Object]string)
	for _, f := range result.Files {
		if f.tree == nil {
			continue
		}
		if f.pkg != nil {
			importer.check(f.pkg)
		}
		f.collectSymbols(positions, targets)
	}
	for _, f := range result.Files {
		if f.pkg != nil {
			f.collectEdges(&result, positions, targets)
		}
	}
	return result
}

func main() {
	var paths []string
	if err := json.NewDecoder(os.Stdin).Decode(&paths); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := json.NewEncoder(os.Stdout).Encode(index(os.Args[1], paths)); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
