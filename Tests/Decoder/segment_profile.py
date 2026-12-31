"""Read a quiescent segments directory. Emit counts and known field names only."""
import argparse
from collections import Counter
from datetime import datetime as DT, timezone
import json
import os
from pathlib import Path
import re
import stat
import sys

DIR = "%Y-%m-%dT%H-%M-%SZ"
STAMP = "%Y-%m-%dT%H:%M:%SZ"
KINDS = frozenset(("session.started session.ended window.changed selection.changed "
                   "mouse.drag mouse.click mouse.context_menu keyboard.text_input "
                   "keyboard.shortcut keyboard.submit").split())
APP_EDGES = frozenset(("app.activated", "app.deactivated"))
EDITOR_VALUE = "local.editor_value_changed"
EDITOR_EDIT = "local.editor_edit"
EDITOR_SNAPSHOT = "local.editor_snapshot"
EDITOR_KINDS = (EDITOR_VALUE, EDITOR_EDIT, EDITOR_SNAPSHOT)
SELECTION_STATE = "local.selection_changed"
INTERFACE_SNAPSHOT = "local.interface_snapshot"
FRONT_ENDED = "local.front_ended"
RETURNED = "local.interface_returned"
EXTENSIONS = APP_EDGES.union(EDITOR_KINDS, (SELECTION_STATE, INTERFACE_SNAPSHOT, FRONT_ENDED, RETURNED))
SCOPE = {"name": str, "processIdentifier": int, "bundleIdentifier": str, "secureInput": bool}
WINDOW = {"windowID": int, "title": str, "url": str}
ELEMENT = dict.fromkeys("role description identifier subrole title placeholder value".split(), str)
ENDPOINT = {"app": SCOPE, "window": WINDOW, "element": ELEMENT}
INPUT = dict.fromkeys(("sourceProcess", "sourceState", "targetProcess"), int)
FACTS = {
    "observed": {"at": str, "tick": int, "until": int, "route": str, "screen": [int]},
    "occurred": {"at": str, "tick": int, "until": int}, "input": INPUT, "inputEnd": INPUT,
    "inferred": [str], "shown": {"rows": [list]}, "missing": [{"part": str, "reason": str, "count": int, "length": int}],
    "clues": {"urlFrom": str, "document": str, "windowIdentifier": str, "unknown": [str]},
}
EVENT = {
    **FACTS,
    "timestamp": str, "id": int, "kind": str, "app": SCOPE, "window": WINDOW,
    "ax": {"mode": str, "text": str}, "localAXOmission": str,
    "localAXNodes": {"enabled": [int], "disabled": [int], "AXVideo": [int]},
    "localAXNodesUnchanged": bool,
    "editor": dict.fromkeys("role subrole identifier value".split(), str),
    "edit": {"source": str, "location": int, "length": int, "text": str, "keyActivity": bool},
    "localContext": str, "returned": {"tick": int, "count": int},
    "localSelection": {"selectedRange": {"length": int, "location": int}, "selectedText": str},
    "selection": {"target": ELEMENT, "selectedText": str, "selectedItems": [ELEMENT],
                  "selectedRange": {"length": int, "location": int}},
    "keyboard": {"target": ELEMENT, "text": str, "keyEquivalent": str, "modifiers": [str]},
    "mouse": {"button": str, "clickCount": int, "target": ELEMENT,
              "origin": ENDPOINT, "destination": ENDPOINT, "modifiers": [str]},
}
BASE = {"id", "startedAt", "eventsPath"}
CLOSED = BASE | {"endedAt", "eventCount", "suppressedEventCount"}


class Invalid(Exception):
    """Use constant diagnostic codes. Never include content or paths."""


def check(ok, code):
    if not ok:
        raise Invalid(code)


def unique(items):
    data = dict(items)
    check(len(items) == len(data), "duplicate_key")
    return data


def bad_number(_):
    raise Invalid("nonfinite")


def parse(raw):
    try:
        event = json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=bad_number)
    except (ValueError, RecursionError):
        raise Invalid("bad_json") from None
    check(isinstance(event, dict), "not_object")
    return event


def utc(value, fmt=STAMP):
    try:
        instant = DT.strptime(value, fmt).replace(tzinfo=timezone.utc)
    except (ValueError, TypeError):
        raise Invalid("bad_timestamp") from None
    check(instant.strftime(fmt) == value, "bad_timestamp")
    return int(instant.timestamp())


def fields(record, schema=EVENT, prefix=""):
    """Known paths are counted at most once per event. Reject mismatches without echoing keys."""
    if schema is EVENT and "editor" in record:
        check(record.get("kind") in EDITOR_KINDS, "editor_scope")
    if schema is EVENT and "edit" in record:
        check(record.get("kind") == EDITOR_EDIT, "edit_scope")
    if schema is EVENT and "localContext" in record:
        check(record.get("kind") == SELECTION_STATE, "selection_scope")
    paths = set()
    for k, value in record.items():
        check(k in schema, "unknown_field")
        spec = schema[k]
        check(type(value) is (spec if isinstance(spec, type) else type(spec)), "wrong_type")
        path = prefix + k
        paths.add(path)
        if isinstance(spec, dict):
            paths.update(fields(value, spec, path + "."))
        if isinstance(spec, list):
            item = spec[0]
            for v in value:
                check(type(v) is (dict if isinstance(item, dict) else item), "wrong_item_type")
                if isinstance(item, dict):
                    paths.update(fields(v, item, path + "[]."))
    return paths


def event_paths(row, historical=False):
    """Validate extension scope before separating an extension row from core statistics."""
    got = {path for path in fields(row) if path.split(".", 1)[0] not in FACTS}
    row = {key: value for key, value in row.items() if key not in FACTS}
    identity = {"kind", "timestamp", "id"}
    check(identity <= got, "missing_identity")
    kind = row["kind"]
    ax_kinds = ("window.changed", "keyboard.shortcut", "keyboard.submit",
                "mouse.click", "mouse.context_menu", "mouse.drag")
    if "localSelection" in got:
        local = row["localSelection"]
        target = row.get("mouse", {}).get("target", {})
        span = local.get("selectedRange", {})
        mouse = row.get("mouse", {})
        control_click = kind == "mouse.context_menu" and mouse.get("button") == "left" and "control" in mouse.get("modifiers", [])
        check(not historical and (kind == "mouse.click" or control_click) and "app.secureInput" not in got and
              target.get("role") in ("AXTextArea", "AXTextField", "AXComboBox", "AXStaticText") and
              target.get("subrole") != "AXSecureTextField" and
              0 <= span.get("location", -1) and 0 <= span.get("length", -1), "click_range_scope")
        start = 2 * span["location"]
        end = start + 2 * span["length"]
        value = target.get("value")
        raw = value.encode("utf-16-le") if value is not None else None
        check((raw is None or end <= len(raw)) and ("selectedText" not in local or
              (raw is not None and local["selectedText"] and
               local["selectedText"].encode("utf-16-le") == raw[start:end])), "click_range_value")
        got = {p for p in got if p.split(".", 1)[0] != "localSelection"}
    if "localAXOmission" in got:
        check(not historical and row["localAXOmission"] == "treeLimit" and "ax" not in got and
              kind in (*ax_kinds, INTERFACE_SNAPSHOT), "invalid_ax_omission")
        if kind in KINDS:
            got.remove("localAXOmission")  # Local omission markers do not count toward core field coverage.
    if "localAXNodes" in got:
        nodes = row["localAXNodes"]
        check(not historical and kind in (*ax_kinds, INTERFACE_SNAPSHOT) and
              {"ax.mode", "ax.text", "app.processIdentifier", "window.windowID"} <= got and
              "app.secureInput" not in got and nodes and
              all(ids and ids == sorted(set(ids)) and 0 <= ids[0] and ids[-1] < 8192 for ids in nodes.values()) and
              set(nodes.get("enabled", ())).isdisjoint(nodes.get("disabled", ())), "invalid_ax_nodes")
        got = {p for p in got if p.split(".", 1)[0] != "localAXNodes"}
    if "localAXNodesUnchanged" in got and kind != INTERFACE_SNAPSHOT:
        raise Invalid("invalid_ax_nodes")
    if kind in KINDS:
        return got
    check(not historical and kind in EXTENSIONS, "unknown_kind")
    if kind in APP_EDGES:
        check(set(row) == identity | {"app"} and
              set(row["app"]) == {"bundleIdentifier", "name", "processIdentifier"}, "app_edge_scope")
    elif kind == FRONT_ENDED:
        check(set(row) == identity | {"app", "window"} and set(row["window"]) == {"windowID"}, "front_scope")
    elif kind == INTERFACE_SNAPSHOT:
        base = identity | {"app", "window"}
        check({"app.bundleIdentifier", "app.processIdentifier", "window.windowID"} <= got
              and "app.secureInput" not in got, "interface_scope")
        if "localAXOmission" in got:
            check(set(row) == base | {"localAXOmission"}, "interface_scope")
        else:
            # A later snapshot of the same window holds only what differs from
            # the preceding tree, local ones included.
            whole = row.get("ax", {}).get("mode") == "fullTree"
            same = row.get("localAXNodesUnchanged")
            check(set(row) - {"localAXNodes", "localAXNodesUnchanged", "returned"} == base | {"ax"} and {"ax.mode", "ax.text"} <= got
                  and (row["ax"]["text"].startswith("0 ") if whole else row["ax"]["mode"] == "diffFromPrevious")
                  and (same is None or (same is True and not whole and "localAXNodes" not in row)), "interface_scope")
    elif kind in EDITOR_KINDS:
        check(set(row) == identity | {"app", "window", "editor"} | ({"edit"} if kind == EDITOR_EDIT else set())
              and {"app.bundleIdentifier", "app.processIdentifier", "window.windowID",
                   "editor.role", "editor.value"} <= got
              and row["editor"]["role"] in ("AXTextField", "AXTextArea")
              and row["editor"].get("subrole") != "AXSecureTextField"
              and "app.secureInput" not in got and "window.url" not in got, "editor_scope")
        if kind == EDITOR_EDIT:
            edit = row["edit"]
            check(set(edit) == set(EVENT["edit"]) and edit["source"] in ("axMarkedText", "axValueDelta") and
                  (edit["keyActivity"] or edit["source"] == "axMarkedText"), "edit_scope")
            start, size = edit["location"] * 2, edit["length"] * 2
            value = row["editor"]["value"].encode("utf-16-le")
            check(0 <= start <= start + size <= len(value) and
                  value[start:start + size] == edit["text"].encode("utf-16-le"), "edit_scope")
    elif kind == SELECTION_STATE:
        check(set(row) == identity | {"app", "window", "selection", "localContext"} and
              {"app.bundleIdentifier", "app.processIdentifier", "window.windowID", "selection.target.role"} <= got
              and row["localContext"] in ("keyboardNavigation", "rowClick", "valueChange", "itemContent") and
              (row["localContext"] != "itemContent" or (row["selection"]["target"].get("role") == "AXList"
                                                        and row["selection"].get("selectedItems"))) and
              row["selection"]["target"].get("subrole") != "AXSecureTextField" and "app.secureInput" not in got,
              "selection_scope")
    return got


def extension_counts():
    return dict(kinds=Counter(), field_occurrences=Counter(), field_occurrences_by_kind={},
                event_outside_segment=Counter())


def count_extension(counts, kind, paths, misplaced=False):
    counts["kinds"][kind] += 1
    counts["field_occurrences"].update(paths)
    counts["field_occurrences_by_kind"].setdefault(kind, Counter()).update(paths)
    if misplaced:
        counts["event_outside_segment"][kind] += 1


def validate_entry(path, directory, private):
    st = path.lstat()
    check((stat.S_ISDIR if directory else stat.S_ISREG)(st.st_mode), "bad_entry")
    if private:
        check(st.st_uid == os.getuid() and st.st_mode & 0o077 == 0, "permissions")
        check(directory or st.st_nlink == 1, "links")


NUMBERED = re.compile(r"^\t*[0-9]+ (.*)$")


def count_encoding(row, result):
    """Only compare against constants or values in this row. Never emit a new label."""
    app = row.get("app", {})
    if "secureInput" in app:
        result["secure_true" if app["secureInput"] else "secure_false"] += 1
    for field, key in (("keyboard", "modifiers"), ("mouse", "modifiers"), ("selection", "selectedItems")):
        if row.get(field, {}).get(key) == []:
            result[field + "_empty_" + key] += 1
    if row["kind"] == "mouse.click":
        if "clickCount" not in row["mouse"]:
            result["click_count_absent"] += 1
        elif row["mouse"]["clickCount"] == 1:
            result["click_count_one"] += 1
    if row["kind"] == "mouse.drag":
        mouse = row["mouse"]
        if "target" in mouse:
            result["drag_with_target"] += 1
        if mouse.get("clickCount") == 0:
            result["drag_zero_count"] += 1
        start, end = (mouse.get(key, {}) for key in ("origin", "destination"))
        p, q = (side.get("app", {}).get("processIdentifier") for side in (start, end))
        a, b = (side.get("window", {}).get("windowID") for side in (start, end))
        if p is None or q is None:
            result["drag_unknown_process"] += 1
        elif p != q:
            result["drag_other_process"] += 1
        elif a is None or b is None:
            result["drag_unknown_window"] += 1
        else:
            result["drag_same_window" if a == b else "drag_other_window"] += 1
    if row["kind"] == "keyboard.shortcut":
        key = row["keyboard"].get("keyEquivalent")
        if key is None:
            result["shortcut_unknown"] += 1
        elif key in ("return", "tab", "escape"):
            result["shortcut_host_vocabulary"] += 1
        else:
            result["shortcut_other"] += 1
    if row["kind"] == "keyboard.text_input":
        text = row["keyboard"].get("text")
        if text is not None:
            if not text.strip():
                result["input_blank"] += 1
            elif len(text) == 1:
                result["input_one_codepoint"] += 1
            else:
                result["input_multiple_codepoints"] += 1
    if row["kind"] == "keyboard.submit" and row["keyboard"].get("keyEquivalent") == "return":
        result["submit_return"] += 1
    if row.get("ax", {}).get("mode") != "fullTree":
        return
    lines = row["ax"]["text"].split("\n")
    if lines[0].startswith("0 "):
        result["root_zero"] += 1
        title = row.get("window", {}).get("title")
        if title:
            for role in ("标准窗口", "standard window", "窗口", "对话框"):
                if lines[0].startswith("0 " + role + " " + title):
                    result["root_title_after_" + role] += 1
    for line in lines:
        m = NUMBERED.match(line)
        if m:
            result["numbered_lines"] += 1
            if m[1].startswith("AX"):
                result["ax_prefix"] += 1
            token = m[1].partition(" ")[0]
            if token in ("container", "按钮", "button"):
                result["prefix_" + token] += 1


def scan(segments, historical=False, *, by_kind=False):
    """Historical mode describes a copy. Default mode verifies a stopped recorder."""
    validate_entry(segments, True, not historical)
    summary, kinds, ax, shapes = Counter(), Counter(), Counter(), Counter()
    frames, encoding = {}, Counter()
    grouped = {}
    extensions = extension_counts()
    all_ids = set()
    for d in sorted(segments.iterdir()):
        validate_entry(d, True, not historical)
        start = utc(d.name, DIR)
        check(start % 600 == 0, "segment_alignment")
        if not historical:
            check({p.name for p in d.iterdir()} == {"metadata.json", "events.jsonl"}, "unexpected_artifact")
        file = d / "events.jsonl"
        for p in (file, d / "metadata.json"):
            validate_entry(p, False, not historical)
        meta = parse((d / "metadata.json").read_bytes())
        check(meta.get("id") == d.name and utc(meta.get("startedAt")) == start, "metadata_identity")
        path = meta.get("eventsPath")
        check(type(path) is str and os.path.isabs(path), "events_path")
        if historical:
            check(path.endswith("/segments/" + d.name + "/events.jsonl"), "events_path")
        else:
            check(Path(path) == file.absolute() or Path(path) == file.resolve(), "stale_path")
        seen, n, prev, prev_id = set(), 0, None, None
        trees = set()
        latest = start
        with file.open("rb") as fp:
            for raw in fp:
                check(raw.endswith(b"\n") and raw.strip(), "invalid_framing")
                row = parse(raw)
                got = event_paths(row, historical)
                stamp = utc(row["timestamp"])
                latest = max(stamp, latest)
                if not historical:
                    check(row["id"] > 0, "invalid_id")
                if stamp < start or stamp >= start + 600:
                    summary["event_outside_segment"] += 1
                    check(historical, "outside_segment")
                if prev is not None and stamp < prev:
                    summary["time_inversions"] += 1
                if prev == stamp:
                    summary["same_second_pairs"] += 1
                if prev_id is not None and row["id"] < prev_id:
                    summary["id_inversions"] += 1
                    check(historical, "id_regression")
                prev, prev_id = stamp, row["id"]
                check(row["id"] not in seen, "duplicate_in_segment")
                seen.add(row["id"])
                if row["id"] in all_ids:
                    summary["reused_ids"] += 1
                    check(historical, "reused_id")
                all_ids.add(row["id"])
                # Metadata, ID uniqueness and ordering cover the entire file.
                # Only the ten core kinds contribute to core statistics.
                n += 1
                k = row["kind"]
                key = (row.get("app", {}).get("processIdentifier"), row.get("window", {}).get("windowID"))
                if k.startswith("session."):
                    trees.clear()
                elif "localAXOmission" in row:
                    trees.discard(key)
                elif "ax" in row:
                    check(k != INTERFACE_SNAPSHOT or row["ax"]["mode"] == "fullTree" or key in trees, "interface_scope")
                    trees.add(key)
                if "localAXNodes" in row:
                    summary["typed_ax_frames"] += 1
                if k in EXTENSIONS:
                    count_extension(extensions, k, got)
                    if k == INTERFACE_SNAPSHOT and "localAXOmission" in row:
                        summary["interface_tree_limit"] += 1
                    category = {EDITOR_VALUE: "editor_values", EDITOR_EDIT: "editor_edits",
                                EDITOR_SNAPSHOT: "editor_snapshots", INTERFACE_SNAPSHOT: "interface_snapshots",
                                SELECTION_STATE: "local_selections"}.get(k, "app_edges")
                    summary[category] += 1
                    continue
                kinds[k] += 1
                if "localAXOmission" in row:
                    summary["ax_tree_limit"] += 1
                payload = k.split(".")[0]
                if payload in ("keyboard", "mouse", "selection"):
                    check(payload in got, "missing_payload")
                by_mode = frames.setdefault(k, Counter())
                if "ax" in row:
                    mode = row["ax"].get("mode")
                    check(mode in ("fullTree", "diffFromPrevious") and "ax.text" in got, "invalid_ax")
                    ax[mode] += 1
                    by_mode[mode] += 1
                    if row["ax"]["text"] == "no_change":
                        check(mode == "diffFromPrevious", "invalid_ax")
                        ax["no_change"] += 1
                else:
                    by_mode["absent"] += 1
                count_encoding(row, encoding)
                shapes.update(got)
                if by_kind:
                    grouped.setdefault(k, Counter()).update(got)
        if historical and set(meta) == BASE:
            summary["unfinalized"] += 1
        else:
            check(set(meta) == CLOSED, "metadata_keys")
            check(type(meta["eventCount"]) is int and meta["eventCount"] == n, "event_count")
            suppressed = meta["suppressedEventCount"]
            check(type(suppressed) is int and suppressed >= 0, "suppressed_count")
            duration = utc(meta["endedAt"]) - start
            check(0 <= duration <= 600, "segment_end")
            if latest > start + duration:
                summary["ends_before_latest"] += 1
                check(historical, "ends_before_latest")
            summary["ended_on_boundary" if duration == 600 else "ended_early"] += 1
            summary["suppressed"] += suppressed
        summary["segments"] += 1
        summary["events"] += n
        if not n:
            summary["empty"] += 1
    check(summary["segments"] and summary["events"], "no_events")
    summary["core_events"] = sum(kinds.values())
    summary["extension_events"] = sum(extensions["kinds"].values())
    summary["field_paths"] = len(shapes)
    report = dict(summary=summary, kinds=kinds, ax=ax, frames=frames, encoding=encoding,
                  field_occurrences=shapes, extensions=extensions)
    if by_kind:
        report["field_occurrences_by_kind"] = grouped
    return report


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("segments", type=Path)
    ap.add_argument("--historical", action="store_true", help="inspect an archived copy with relaxed metadata checks")
    args = ap.parse_args()
    try:
        result = scan(args.segments, args.historical)
    except (Invalid, OSError, ValueError, OverflowError) as exc:
        print("invalid:", str(exc) if isinstance(exc, Invalid) else "unreadable", file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
