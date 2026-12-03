#!/usr/bin/env python3
"""Checks for the iOS repo that work without Xcode (e.g. in a Linux cloud session).

    python3 -I .claude/skills/verify-change/static-checks.py [base-ref]

They catch broken project/plist files and leftovers, not Swift compile errors:
only Xcode can confirm the app builds. Writes .verification/static-checks.txt.
Exit code 1 if any check fails.
"""
import plistlib
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
BASE = sys.argv[1] if len(sys.argv) > 1 else "origin/main"
PBXPROJ = REPO / "SOSolutions.xcodeproj" / "project.pbxproj"
PLISTS = [
    REPO / "SOSolutions" / "Info.plist",
    REPO / "SOSolutions" / "SOSolutions.entitlements",
    REPO / "SOSolutions" / "SOSolutionsDebug.entitlements",
]

results = []


def check(ok, name, detail=""):
    results.append((bool(ok), name, detail))


def git(*args):
    return subprocess.run(["git", "-C", str(REPO), *args], capture_output=True, text=True)


# 1. Property lists parse.
for plist in PLISTS:
    try:
        with plist.open("rb") as f:
            plistlib.load(f)
        check(True, f"plist parses: {plist.relative_to(REPO)}")
    except Exception as e:  # noqa: BLE001
        check(False, f"plist parses: {plist.relative_to(REPO)}", str(e))

# 2. project.pbxproj is structurally sound.
text = PBXPROJ.read_text()
check(text.count("{") == text.count("}"), "pbxproj braces balance", f"{{={text.count('{')} }}={text.count('}')}")
check(text.count("(") == text.count(")"), "pbxproj parentheses balance")
defined = set(re.findall(r"^\s*([0-9A-F]{24}) (?:/\*.*?\*/ )?= \{", text, re.M))
referenced = set(re.findall(r"\b([0-9A-F]{24})\b", text))
missing = sorted(referenced - defined)
check(not missing, "pbxproj: every referenced object ID is defined", ", ".join(missing[:10]))

# 3. Swift sources: no merge-conflict markers; balanced braces outside strings/comments.
STRING_OPEN = re.compile(r'(#*)("""|")')


def swift_code(src):
    """Return only the code characters of Swift source: drops comments (nested
    /* */ too) and string contents, but keeps code inside \\( ) interpolation,
    including raw #"..."# and multi-line strings. Unterminated single-line strings
    end at the newline so one bad line can't swallow the file."""
    out, i, n = [], 0, len(src)
    stack = [["code", 0]]  # code frames count parens; string frames: [kind, hashes, multiline]
    while i < n:
        top = stack[-1]
        if top[0] == "code":
            if src.startswith("//", i):
                j = src.find("\n", i)
                i = n if j < 0 else j
                continue
            if src.startswith("/*", i):
                depth, i = 1, i + 2
                while i < n and depth:
                    if src.startswith("/*", i):
                        depth, i = depth + 1, i + 2
                    elif src.startswith("*/", i):
                        depth, i = depth - 1, i + 2
                    else:
                        i += 1
                continue
            m = STRING_OPEN.match(src, i)
            if m:
                stack.append(["str", len(m.group(1)), m.group(2) == '"""'])
                i = m.end()
                continue
            c = src[i]
            if len(stack) > 1 and c == ")" and top[1] == 0:  # end of an interpolation
                stack.pop()
                i += 1
                continue
            if len(stack) > 1 and c in "()":
                top[1] += 1 if c == "(" else -1
            out.append(c)
            i += 1
        else:
            _, hashes, multiline = top
            close = ('"""' if multiline else '"') + "#" * hashes
            if src.startswith(close, i):
                stack.pop()
                i += len(close)
                continue
            escape = "\\" + "#" * hashes
            if src.startswith(escape, i):
                k = i + len(escape)
                if k < n and src[k] == "(":
                    stack.append(["code", 0])
                    i = k + 1
                else:
                    i = k + 1  # escaped character
                continue
            if not multiline and src[i] == "\n":
                stack.pop()
            i += 1
    return "".join(out)


def balanced(code):
    return code.count("{") == code.count("}") and code.count("(") == code.count(")")


# The scanner's own test cases: valid Swift that naive stripping gets wrong, and
# one real imbalance it must still catch.
SCANNER_CASES = [
    (True, 'Text("Dial \\(number.replacingOccurrences(of: "(", with: ""))")'),
    (True, "/* outer /* nested ( */ still comment { */ let x = 1"),
    (True, 'let s = #"raw ( \\(x) " not closed"#; f(s)'),
    (True, 'let s = #"raw \\#(f(")")) end"#'),
    (True, 'let m = """\nmulti ( line \\(g({ 1 }())) "quote"\n"""'),
    (True, 'let e = "escaped \\" quote (" + "}"'),
    (False, 'func f() { if x { print("}") }'),
]
bad_cases = [src for want, src in SCANNER_CASES if balanced(swift_code(src)) != want]
check(not bad_cases, "swift scanner self-test", " | ".join(bad_cases))

for swift in sorted((REPO / "SOSolutions").rglob("*.swift")):
    src = swift.read_text()
    rel = swift.relative_to(REPO)
    if re.search(r"^(<{7}|={7}|>{7})( |$)", src, re.M):
        check(False, f"no conflict markers: {rel}")
    code = swift_code(src)
    if not balanced(code):
        check(False, f"brackets balance: {rel}", f"{{ {code.count('{')}/{code.count('}')}  ( {code.count('(')}/{code.count(')')}")
check(True, "swift files scanned for conflict markers and bracket balance")

# 4. Diff hygiene against the base.
base_ok = git("rev-parse", "--verify", "--quiet", f"{BASE}^{{commit}}")
if base_ok.returncode != 0:
    check(False, f"base ref {BASE} exists", "not found; fetch it or pass another base (e.g. origin/<branch>)")
else:
    diff_check = git("diff", "--check", f"{BASE}...HEAD")
    check(diff_check.returncode == 0, f"git diff --check {BASE}...HEAD (committed whitespace errors)",
          (diff_check.stdout + diff_check.stderr).strip()[:500])
for label, args in (("staged", ["--cached"]), ("unstaged", [])):
    wt = git("diff", "--check", *args)
    check(wt.returncode == 0, f"git diff --check ({label} whitespace errors)", (wt.stdout + wt.stderr).strip()[:500])
tracked_junk = [p for p in git("ls-files").stdout.splitlines() if p.endswith(".DS_Store") or "/xcuserdata/" in p]
check(not tracked_junk, "no .DS_Store or xcuserdata tracked", ", ".join(tracked_junk[:5]))
secrets = [p for p in git("ls-files").stdout.splitlines() if re.search(r"(^|/)Configs/.*\.xcconfig$", p)]
check(not secrets, "no real xcconfig (Configs/) committed", ", ".join(secrets))

# Report
lines = [f"{'PASS' if ok else 'FAIL'} {name}" + (f"\n     {detail}" if detail and not ok else "") for ok, name, detail in results]
failed = sum(1 for ok, _, _ in results if not ok)
lines.append(f"\n{len(results) - failed}/{len(results)} checks passed (base {BASE}). Swift compile not checked: needs Xcode.")
report = "\n".join(lines)
print(report)
out = REPO / ".verification"
out.mkdir(exist_ok=True)
(out / "static-checks.txt").write_text(report + "\n")
sys.exit(1 if failed else 0)
