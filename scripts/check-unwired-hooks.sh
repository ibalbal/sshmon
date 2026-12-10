#!/usr/bin/env bash
# Zero-fake-button gate for AirTTY (PLAN.md §1.4 / card P0-02):
# Scans App/**/*.swift (excluding App/Tests/) for optional closure hook properties:
#   - var onXxx: (...)?
#   - var xxxHandler: (...)?
# (including @ObservationIgnored, @MainActor, @Sendable, Optional<...>, and multi-line types).
#
# A hook is considered wired if non-test code under App/ contains at least one non-trivial:
#   - .<name> = <expr>
#   - <name>: { ... }
#   - <name>: someFunction
#   - <name>: cond ? { ... } : nil
# where trivial nil / pass-through-only self-forwarding (`.x = nil`, `.x = x`, `x: nil`, `x: x`
# with no local binding) does not count as wiring.
#
# Any unwired hook absent from scripts/unwired-allowlist.txt is printed as:
#   <file>:<line> <name>
# and exits 1.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ALLOWLIST="${UNWIRED_ALLOWLIST:-$ROOT/scripts/unwired-allowlist.txt}"

exec python3 -B - "$ROOT" "$ALLOWLIST" <<'PYEOF'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
allowlist_path = pathlib.Path(sys.argv[2])
app_root = root / "App"

if not app_root.is_dir():
    print(f"error: App directory not found at {app_root}", file=sys.stderr)
    sys.exit(2)

# Load allowlist entries. Each non-comment line supports either:
#   relative/path/to/File.swift:hookName   # optional comment
# or:
#   hookName                               # optional comment
allow_exact: set[tuple[str, str]] = set()
allow_names: set[str] = set()
allow_order: list[str] = []

if allowlist_path.is_file():
    for raw in allowlist_path.read_text(encoding="utf-8").splitlines():
        entry = raw.split("#", 1)[0].strip()
        if not entry:
            continue
        allow_order.append(entry)
        if ":" in entry:
            rel_part, name_part = entry.rsplit(":", 1)
            allow_exact.add((rel_part.strip(), name_part.strip()))
        else:
            allow_names.add(entry)

FAST_STRIP_RE = re.compile(r'//[^\n]*|"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"')


def strip_comments_and_strings(src: str) -> str:
    """Replace Swift comments and string literals with spaces while preserving line numbers."""
    if "/*" not in src:
        return FAST_STRIP_RE.sub(lambda m: "\n" * m.group(0).count("\n") + " ", src)

    out: list[str] = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            if j == -1:
                break
            out.append(" ")
            i = j
        elif c == "/" and i + 1 < n and src[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if src[i] == "/" and i + 1 < n and src[i + 1] == "*":
                    depth += 1
                    i += 2
                elif src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                    depth -= 1
                    i += 2
                elif src[i] == "\n":
                    out.append("\n")
                    i += 1
                else:
                    i += 1
            out.append(" ")
        elif src[i : i + 3] == '"""':
            i += 3
            while i < n and src[i : i + 3] != '"""':
                if src[i] == "\\" and i + 1 < n:
                    if src[i + 1] == "\n":
                        out.append("\n")
                    i += 2
                else:
                    if src[i] == "\n":
                        out.append("\n")
                    i += 1
            i += 3
            out.append(" ")
        elif c == '"':
            i += 1
            while i < n and src[i] != '"':
                if src[i] == "\\" and i + 1 < n:
                    if src[i + 1] == "\n":
                        out.append("\n")
                    i += 2
                else:
                    if src[i] == "\n":
                        out.append("\n")
                    i += 1
            i += 1
            out.append(" ")
        else:
            out.append(c)
            i += 1
    return "".join(out)


def parse_type_annotation(text: str, pos: int) -> str:
    """Extract a balanced Swift type annotation starting right after ':'."""
    i = pos
    n = len(text)
    depth_paren = 0
    depth_bracket = 0
    depth_angle = 0
    while i < n:
        c = text[i]
        if c == "(":
            depth_paren += 1
        elif c == ")":
            if depth_paren == 0:
                break
            depth_paren -= 1
        elif c == "[":
            depth_bracket += 1
        elif c == "]":
            if depth_bracket == 0:
                break
            depth_bracket -= 1
        elif c == "<":
            depth_angle += 1
        elif c == ">":
            if not (i > 0 and text[i - 1] == "-") and depth_angle > 0:
                depth_angle -= 1
        elif depth_paren == 0 and depth_bracket == 0 and depth_angle == 0:
            if c in ("=", "{", "\n", ";", ","):
                # Allow a newline right after ':' before the type begins.
                if c == "\n" and not text[pos:i].strip():
                    i += 1
                    continue
                break
        i += 1
    return " ".join(text[pos:i].split())


def is_optional_closure(type_str: str) -> bool:
    is_opt = type_str.endswith("?") or (
        type_str.startswith("Optional<") and type_str.endswith(">")
    )
    return is_opt and "->" in type_str


HOOK_IDENT = r"(?:on[A-Z][A-Za-z0-9_]*|[a-z][A-Za-z0-9_]*Handler)"
DECL_RE = re.compile(rf"\bvar\s+({HOOK_IDENT})\s*:")
ASSIGN_RE = re.compile(rf"\.({HOOK_IDENT})\s*=(?!=)\s*([^\n]+)")
ARG_RE = re.compile(rf"(?<![A-Za-z0-9_.])({HOOK_IDENT})\s*:\s*([^\n,)]+)")
LOCAL_BIND_RE = re.compile(rf"\b(?:let|var)\s+({HOOK_IDENT})\b[^=\n]*=(?!=)\s*([^\n]+)")

swift_files = sorted(
    p
    for p in app_root.rglob("*.swift")
    if "App/Tests/" not in p.relative_to(root).as_posix()
)

decls: list[tuple[str, int, str]] = []
wired_names: set[str] = set()
# Track pass-through references (`name: name` or `.name = name`) only if paired with a non-nil local binding in same file.
local_non_nil_bindings: dict[tuple[str, str], bool] = {}

cleaned_files: list[tuple[str, str]] = []
for path in swift_files:
    rel = path.relative_to(root).as_posix()
    text = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    cleaned_files.append((rel, text))

    for m in LOCAL_BIND_RE.finditer(text):
        bname = m.group(1)
        brhs = m.group(2).strip()
        if not re.match(r"^nil(?:\s|[;},)]|$)", brhs):
            local_non_nil_bindings[(rel, bname)] = True

for rel, text in cleaned_files:
    for m in DECL_RE.finditer(text):
        name = m.group(1)
        type_str = parse_type_annotation(text, m.end())
        if is_optional_closure(type_str):
            line_no = text.count("\n", 0, m.start()) + 1
            decls.append((rel, line_no, name))

    for m in ASSIGN_RE.finditer(text):
        name = m.group(1)
        rhs = m.group(2).strip()
        if re.match(r"^nil(?:\s|[;},)]|$)", rhs):
            continue
        if re.match(rf"^(?:self\.)?{re.escape(name)}(?:\s*[}};]|$)", rhs):
            if not local_non_nil_bindings.get((rel, name), False):
                continue
        wired_names.add(name)

    for m in ARG_RE.finditer(text):
        name = m.group(1)
        rhs = m.group(2).strip()
        line_start = text.rfind("\n", 0, m.start()) + 1
        before = text[line_start : m.start()].strip()
        # Exclude `var <name>:` / `let <name>:` declarations.
        if re.search(r"\b(?:var|let)\s*$", before):
            continue
        # Exclude function/init parameter type annotations (e.g. `onFoo: (@MainActor () -> Void)?`).
        if re.match(r"^(?:@escaping|@MainActor|@Sendable|@autoclosure|Optional<)", rhs):
            continue
        if not rhs.startswith("{") and "->" in rhs and rhs.startswith("("):
            continue
        # Exclude explicit `name: nil`.
        if re.match(r"^nil(?:\s|[,})]|$)", rhs):
            continue
        # Exclude pure pass-through `name: name` / `name: self.name` unless bound to a real value in this file.
        if re.match(rf"^(?:self\.)?{re.escape(name)}(?:\s*[,)}}]|$)", rhs):
            if not local_non_nil_bindings.get((rel, name), False):
                continue
        wired_names.add(name)

violations: list[tuple[str, int, str]] = []
allowlisted: list[tuple[str, int, str]] = []
matched_allow: set[str] = set()

for rel, line_no, name in decls:
    if name in wired_names:
        continue
    exact_key = f"{rel}:{name}"
    if (rel, name) in allow_exact:
        allowlisted.append((rel, line_no, name))
        matched_allow.add(exact_key)
    elif name in allow_names:
        allowlisted.append((rel, line_no, name))
        matched_allow.add(name)
    else:
        violations.append((rel, line_no, name))

stale = [entry for entry in allow_order if entry not in matched_allow]
for entry in stale:
    print(f"WARN: stale unwired-allowlist entry (remove it): {entry}", file=sys.stderr)

if violations:
    for rel, line_no, name in violations:
        print(f"{rel}:{line_no} {name}")
    print(
        f"FAIL: {len(violations)} unwired optional hook(s) found "
        f"({len(allowlisted)} allowlisted, {len(decls)} scanned across {len(swift_files)} files).",
        file=sys.stderr,
    )
    sys.exit(1)

print(
    f"PASS: All non-allowlisted optional hooks are wired "
    f"({len(decls)} scanned, {len(decls) - len(allowlisted)} wired, "
    f"{len(allowlisted)} allowlisted across {len(swift_files)} files)."
)
PYEOF
