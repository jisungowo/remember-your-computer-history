"""Independent, offline AX format decoder. No capture and no filesystem access.

Nodes are candidate rows, not a verified accessibility tree. No order or parent
is inferred from a reused number. Never log the source payload or recovered text.
"""
from dataclasses import dataclass, field
import re

FULL = "fullTree"
DIFF = "diffFromPrevious"
HEADER = "Removed element IDs: "
NUMBER = r"(?:0|[1-9][0-9]{0,8})"
RANGES = re.compile(rf"{NUMBER}(?:-{NUMBER})?(?:, {NUMBER}(?:-{NUMBER})?)*")
BASE_ROW = re.compile(rf"^(\t*)({NUMBER}) (.*)$")
EDIT_ROW = re.compile(rf"^([+~])(\t*)({NUMBER}) (.*)$")
LIMIT = 100_000


class FormatError(ValueError):
    """A fixed error code only. Raw lines may contain private or misleading text."""


@dataclass(frozen=True)
class Node:
    depth: int
    body: str = field(repr=False)


@dataclass
class Frame:
    mode: str
    nodes: dict = field(default_factory=dict, repr=False)
    removed: set = field(default_factory=set, repr=False)
    added: set = field(default_factory=set, repr=False)
    changed: set = field(default_factory=set, repr=False)
    continuation_lines: int = 0
    number_like_continuations: int = 0
    no_change: bool = False


def parse_ranges(text):
    if not RANGES.fullmatch(text):
        raise FormatError("bad_removal_header")
    result = set()
    for item in text.split(", "):
        numbers = item.split("-")
        lo, hi = int(numbers[0]), int(numbers[-1])
        if hi < lo or hi - lo + 1 > LIMIT - len(result):
            raise FormatError("bad_removal_span")
        span = range(lo, hi + 1)
        if not result.isdisjoint(span):
            raise FormatError("overlapping_removals")
        result.update(span)
    return result


def decode(ax):
    mode, text = ax.get("mode"), ax.get("text")
    if mode not in (FULL, DIFF) or not isinstance(text, str) or not text:
        raise FormatError("unsupported_frame")
    frame = Frame(mode)
    if mode == DIFF and text == "no_change":
        frame.no_change = True
        return frame
    lines = text.split("\n")
    if mode == DIFF and lines[0].startswith(HEADER):
        frame.removed = parse_ranges(lines.pop(0)[len(HEADER):])
    current = None
    parts = []
    depth = 0
    expected = 0
    for line in lines:
        match = (BASE_ROW if mode == FULL else EDIT_ROW).match(line)
        if mode == FULL and match and int(match[2]) != expected:
            # Numbered prose can resemble a row. Keep it losslessly as a candidate
            # continuation and signal ambiguity. Do not allocate a new arbitrary ID.
            frame.number_like_continuations += 1
            match = None
        if not match:
            if current is None:
                raise FormatError("unsupported_leading_line")
            frame.continuation_lines += 1
            parts.append(line)
            continue
        if current is not None:
            frame.nodes[current] = Node(depth, "\n".join(parts))
        if mode == FULL:
            tabs, number, payload = match.groups()
            expected += 1
        else:
            op, tabs, number, payload = match.groups()
            (frame.added if op == "+" else frame.changed).add(int(number))
        current = int(number)
        depth = len(tabs)
        parts = [payload]
        if current in frame.nodes:
            raise FormatError("duplicate_operation")
        if len(frame.nodes) >= LIMIT:
            raise FormatError("oversize_frame")
    if current is not None:
        frame.nodes[current] = Node(depth, "\n".join(parts))
    if not frame.nodes and not frame.removed:
        raise FormatError("empty_frame")
    return frame


def conflicts(prior, frame):
    """Test a transition without mutating the prior state."""
    if frame.mode == FULL:
        return set()
    if prior is None:
        return {"missing_base"}
    old = prior.keys()
    failures = set()
    if not frame.removed <= old:
        failures.add("unknown_removal")
    if not frame.changed <= old - frame.removed:
        failures.add("unknown_change")
    if not frame.added.isdisjoint(old - frame.removed):
        failures.add("add_collision")
    return failures


def apply(prior, frame):
    """Strict structural check. On conflict the caller must invalidate the chain."""
    if frame.number_like_continuations:
        raise FormatError("ambiguous_line")
    errors = conflicts(prior, frame)
    if errors:
        raise FormatError(sorted(errors)[0])
    if frame.mode == FULL:
        return dict(frame.nodes)
    return advance(prior, frame)


def advance(prior, frame):
    """Permissive diagnostic used to *count* contradictions, never for confident output."""
    result = prior.copy()
    for number in frame.removed:
        result.pop(number, None)
    result.update(frame.nodes)
    return result


class Replay:
    """Per-scope candidate state. Call reset at gaps, session and permission boundaries."""
    def __init__(self):
        self._states = {}

    def reset(self):
        self._states.clear()

    def feed(self, key, ax):
        if key is None or None in key:
            self.reset()
            raise FormatError("missing_scope")
        try:
            following = apply(self._states.get(key), decode(ax))
        except FormatError:
            self._states.pop(key, None)
            raise
        self._states[key] = following
        return following.copy()
