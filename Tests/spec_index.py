"""Which part of the spec each check verifies.

    python3 -B Tests/spec_index.py          every function says what it is for
    python3 -B Tests/spec_index.py --list   the checks of every section, and those of mechanisms alone

In the files of the checks every function outside a type, every static one, and
every group of checks between them has one or more of these lines above it:

    Spec: capture.md 记录项, 排除          what it verifies
    Mechanism: what goes away, and the check with it
    Helper                                 verifies nothing by itself

How a function fails is up to it, so nothing is concluded from what it says.
"""
from collections import defaultdict
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
FILES = [*sorted(ROOT.glob("Tests/Recorder*/**/*.swift")), *sorted(ROOT.glob("App/Sources/*Check.swift")), ROOT/"App/Sources/MVPDaily.swift",
         *sorted(ROOT.glob("App/Acceptance/*check*.py")), *sorted(ROOT.glob("App/*checks.py"))]
MARK = re.compile(r"\s*(?:///?|#) (?:(Spec|Mechanism): (.+)|(Helper))")
WORDS = r"(?:@\w+(?:\([^)]*\))? |private |fileprivate |package |public |nonisolated |final |override )*"
START = re.compile(rf"{WORDS}func (\w+)|\s+{WORDS}static {WORDS}func (\w+)|def (\w+)")
# In the app itself only the functions that check something are asked.
ASKED = {"MVPDaily.swift": re.compile(r"\w*[cC]heck")}


def sections():
    found = {}
    for path in sorted((ROOT/"spec").glob("*.md")):
        if path.name != "README.md":
            found[path.name] = {line.lstrip("# ").strip() for line in path.read_text().splitlines() if line.startswith("##")}
    return found


def functions(text, name=""):
    """(name, marks) of every function, and of the checks between them."""
    marks, group = [], []
    for line in text.splitlines():
        if mark := MARK.fullmatch(line):
            marks.append((mark[1] or mark[3], mark[2] or ""))
        elif start := START.match(line):
            found = start[1] or start[2] or start[3]
            if name not in ASKED or ASKED[name].fullmatch(found):
                yield found, marks
            marks = []
        elif line.startswith("check("):
            group, marks = marks or group, []
            yield line.split('"')[1], group
        elif line.strip() and not re.match(r"\s*(///?|#|@\w+\s*$)", line):
            marks = []


def problems(files, known, index=None):
    index = defaultdict(list) if index is None else index
    for path, text in files:
        for name, marks in functions(text, Path(path).name):
            place = f"{path}: {name}"
            if not marks:
                yield f"{place} says neither Spec, nor Mechanism, nor Helper"
            for kind, text_ in marks:
                if kind == "Mechanism":
                    index["机制"].append(f"{place}: {text_}")
                elif kind == "Spec":
                    file, _, names = text_.partition(" ")
                    for section in names.split(", "):
                        if section in known.get(file, ()):
                            index[f"{file} {section}"].append(place)
                        else:
                            yield f"{place} names {file} {section}, which is not in spec/"


def self_check(known):
    """The ways in which one was missed before."""
    def wrong(text):
        return len(list(problems([("x.swift", text)], known)))
    assert wrong("private func a() {\n    guard ok else { throw Failed() }\n}\n") == 1
    assert wrong("enum A {\n    private static func b() {}\n    /// Spec: storage.md 未定义\n    @MainActor private static func c() {}\n}\n") == 2
    assert wrong("/// Spec: storage.md 删除\nlet x = 1\nfunc a() {}\n/// Helper\n@MainActor\nfunc b() {}\n") == 1
    assert wrong("// Mechanism: this\ncheck(\"a\") {\n}\ncheck(\"b\") {\n}\n") == 0


def main():
    known, index = sections(), defaultdict(list)
    self_check(known)
    wrong = list(problems([(path.relative_to(ROOT), path.read_text()) for path in FILES], known, index))
    if "--list" in sys.argv:
        for file, names in known.items():
            for section in sorted(names):
                found = index.pop(f"{file} {section}", [])
                print(f"\n{file} {section}: {len(found) or 'no check'}")
                print("".join(f"  {item}\n" for item in found), end="")
        print("\n机制:\n" + "\n".join("  " + item for item in index["机制"]))
    if wrong:
        sys.exit("\n".join(wrong))
    print("PASS every check names what it verifies")


if __name__ == "__main__":
    main()
