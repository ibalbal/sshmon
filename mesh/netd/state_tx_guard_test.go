package netd

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"strings"
	"testing"
)

func TestDaemonStatusMutationBoundaries(t *testing.T) {
	// Restrict both direct calls and method values (callback wiring).
	allowedPublishers := map[string]int{
		"state_tx.go:updateState":                  1, // stateMu transaction
		"daemon_status.go:setSignalConnected":      1, // signaling atomic
		"hibernation.go:setHibernated":             1, // hibernation atomic
		"daemon.go:installActiveConn":              1, // connMu connection installation
		"daemon.go:evictConnEntry":                 1, // connMu connection eviction
		"daemon_restart.go:ptySessionCountChanged": 1, // ptyhost session count
		"daemon_restart.go:checkExecutable":        1, // binary-replacement restart atomic
		"daemon_startup.go:startMeshTransport":     2, // MagicSock and PortMapper callbacks
		"local_forwards.go:newMeshForwardManager":  1, // local forward callback
	}
	files, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	fset := token.NewFileSet()
	for _, entry := range files {
		name := entry.Name()
		if entry.IsDir() || !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fset, name, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		if file.Name.Name != "netd" {
			continue
		}
		for _, declaration := range file.Decls {
			function, isFunc := declaration.(*ast.FuncDecl)
			scope := name + ":<package>"
			if isFunc {
				scope = name + ":" + function.Name.Name
			}
			ast.Inspect(declaration, func(node ast.Node) bool {
				sel, ok := node.(*ast.SelectorExpr)
				if ok && sel.Sel.Name == "publishDaemonStatusChange" {
					if allowedPublishers[scope] <= 0 {
						t.Errorf("%s: publisher outside a status source (%s)", fset.Position(sel.Pos()), scope)
					}
					allowedPublishers[scope]--
				}
				return true
			})
			if name != "state_tx.go" {
				mutations := statusMutations(declaration)
				for _, pos := range mutations {
					t.Errorf("%s: status write outside state_tx.go", fset.Position(pos))
				}
			}
		}
	}
	for scope, count := range allowedPublishers {
		if count > 0 {
			t.Errorf("%s: missing %d expected status publisher reference(s)", scope, count)
		}
	}
}

var daemonStatusFields = map[string]bool{
	"identity": true, "session": true, "selfNAT": true, "homeRelayID": true, "relayRegions": true,
	"netPrefs": true, "peers": true, "peerMeta": true, "peerKeyConflict": true,
	"myShares": true, "receivedGrants": true,
}

// Track aliases of protected references within a declaration. Value copies,
// such as a NodeInfo read from peers, are editable before passing to a setter.
func statusMutations(declaration ast.Decl) []token.Pos {
	aliases := make(map[*ast.Object]bool)
	var magicReceiver *ast.Object
	if function, ok := declaration.(*ast.FuncDecl); ok && function.Recv != nil {
		field := function.Recv.List[0]
		if recv, ok := field.Type.(*ast.StarExpr); ok && isIdent(recv.X, "MagicSock") && len(field.Names) != 0 {
			magicReceiver = field.Names[0].Obj
		}
	}
	var root func(ast.Expr) string
	root = func(expr ast.Expr) string {
		switch expr := ast.Unparen(expr).(type) {
		case *ast.SelectorExpr:
			if daemonStatusFields[expr.Sel.Name] {
				if id, ok := expr.X.(*ast.Ident); !ok || magicReceiver == nil || id.Obj != magicReceiver {
					return expr.Sel.Name
				}
			}
			return root(expr.X)
		case *ast.IndexExpr:
			return root(expr.X)
		case *ast.StarExpr:
			return root(expr.X)
		case *ast.Ident:
			if aliases[expr.Obj] {
				return "alias"
			}
		}
		return ""
	}
	carriesReference := func(expr ast.Expr) bool {
		switch expr := ast.Unparen(expr).(type) {
		case *ast.Ident:
			return aliases[expr.Obj]
		case *ast.UnaryExpr:
			return expr.Op == token.AND && root(expr.X) != ""
		case *ast.IndexExpr:
			return root(expr.X) == "peerMeta"
		case *ast.SelectorExpr:
			switch root(expr) {
			case "identity":
				return expr.Sel.Name == "identity"
			case "session":
				return expr.Sel.Name == "session" || expr.Sel.Name == "User"
			case "peers", "peerMeta", "peerKeyConflict", "relayRegions", "myShares", "receivedGrants", "alias":
				return true
			}
		}
		return false
	}

	var writes []token.Pos
	check := func(expr ast.Expr) {
		if root(expr) != "" {
			// Changing a local pointer variable is not a mutation of its referent.
			if _, local := expr.(*ast.Ident); !local {
				writes = append(writes, expr.Pos())
			}
		}
	}
	for changed := true; changed; {
		changed = false
		bind := func(dest, source ast.Expr) {
			if id, ok := dest.(*ast.Ident); ok && id.Obj != nil && !aliases[id.Obj] && carriesReference(source) {
				aliases[id.Obj] = true
				changed = true
			}
		}
		ast.Inspect(declaration, func(node ast.Node) bool {
			switch node := node.(type) {
			case *ast.AssignStmt:
				for i, value := range node.Rhs {
					if i < len(node.Lhs) {
						bind(node.Lhs[i], value)
					}
				}
			case *ast.ValueSpec:
				for i, value := range node.Values {
					bind(node.Names[i], value)
				}
			case *ast.RangeStmt:
				if id, ok := node.Value.(*ast.Ident); ok && id.Obj != nil &&
					!aliases[id.Obj] && root(node.X) == "peerMeta" {
					aliases[id.Obj] = true
					changed = true
				}
			}
			return true
		})
	}
	ast.Inspect(declaration, func(node ast.Node) bool {
		switch node := node.(type) {
		case *ast.AssignStmt:
			for _, expr := range node.Lhs {
				check(expr)
			}
		case *ast.IncDecStmt:
			check(node.X)
		case *ast.CallExpr:
			if len(node.Args) > 0 && (isIdent(node.Fun, "delete") || isIdent(node.Fun, "clear") || isIdent(node.Fun, "copy") || isIdent(node.Fun, "append")) {
				if root(node.Args[0]) != "" {
					writes = append(writes, node.Pos())
				}
			}
		case *ast.CompositeLit:
			if isIdent(node.Type, "Daemon") {
				for _, expr := range node.Elts {
					if kv, ok := expr.(*ast.KeyValueExpr); ok {
						if key, ok := kv.Key.(*ast.Ident); ok && daemonStatusFields[key.Name] {
							writes = append(writes, key.Pos())
						}
					}
				}
			}
		}
		return true
	})
	return writes
}

func isIdent(expr ast.Expr, name string) bool {
	id, ok := expr.(*ast.Ident)
	return ok && id.Name == name
}
