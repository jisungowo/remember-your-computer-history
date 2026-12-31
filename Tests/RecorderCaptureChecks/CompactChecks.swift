import AppKit
import Foundation
@testable import RecorderCapture
import RecorderStore

/// The daily layout. Every stored screen must be rebuilt exactly, by the
/// published rules, and no labelled row may go missing.
/// Spec: architecture.md 承诺
/// Mechanism: the layout of row edits and its size.
@MainActor
func compactChecks(_ app: FixtureApplication) throws {
    // Edits alone, on random insertions, removals, moves and repeated rows.
    var seed: UInt64 = 7
    func next(_ limit: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int((seed >> 33) % UInt64(limit))
    }
    var exact = true, small = true
    for round in 0..<400 {
        let old = (0..<next(60)).map { "\t\(round % 3 == 0 ? next(5) : $0) row" }
        var new = old
        for _ in 0..<next(8) {
            switch next(3) {
            case 0: new.insert("new \(next(9))", at: next(new.count + 1))
            case 1 where !new.isEmpty: new.remove(at: next(new.count))
            default: if new.count > 1 { new.swapAt(next(new.count), next(new.count)) }
            }
        }
        let edits = CompactTree.difference(old, new)
        if CompactTree.apply(edits, to: old) != new { exact = false }
    }
    let long = (0..<4000).map { "row \($0)" }
    var grown = long
    grown.insert("one more", at: 10)
    small = CompactTree.difference(long, grown) == [.init(at: 10, remove: 0, rows: ["one more"])]
    try check("row edits rebuild every random change and one insertion stays one row", exact && small)
    let composed = CompactTree.difference(["é"], ["e\u{301}"])
    try check("equal looking text with other bytes is a change", composed.count == 1)
    let began = ContinuousClock.now
    _ = CompactTree.difference(long, long.reversed())
    _ = CompactTree.difference((0..<4000).map { "a\($0)" }, (0..<4000).map { "b\($0)" })
    let spent = ContinuousClock.now - began
    try check("a wholly different large tree stays quick", spent < .seconds(1))

    try withHiddenWindow(app) { fixture in
        let window = fixture.window, content = window.contentView!
        window.title = "Compact"
        // Anonymous groups around one labelled button.
        let outer = NSView(frame: content.bounds), inner = NSView(frame: content.bounds)
        for group in [outer, inner] { group.setAccessibilityElement(true); group.setAccessibilityRole(.group) }
        let deep = NSButton(title: "Deep button", target: nil, action: nil)
        deep.isEnabled = false
        content.addSubview(outer); outer.addSubview(inner); inner.addSubview(deep)
        defer { outer.removeFromSuperview() }
        @MainActor func record(_ compact: Bool) throws -> [[String: Any]] {
            fixture.text.string = "first words\n1 one\n9 nine"
            deep.title = "Deep button"
            return try storedEvents { sink in
                let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                                                  compactTrees: compact),
                                             sink: sink, source: .inProcess(bundleIdentifier: bundle))
                try session.start(at: Date(timeIntervalSince1970: 1_767_225_600), pollingInterval: nil)
                for step in 0..<5 {
                    if step == 1 { fixture.text.string = "first words, then more\n2 two\n\t3 three" }
                    if step == 2 { deep.title = "Renamed" }
                    if step == 4 { fixture.text.string = "first words\n9 nine" }
                    try session.capture(window: window, target: fixture.button, action: .click(),
                                        at: Date(timeIntervalSince1970: 1_767_225_601 + Double(step)))
                }
                let end = Date(timeIntervalSince1970: 1_767_225_660)
                try session.stop(at: end)
                return end
            }.flatMap(\.events)
        }
        let plain = try record(false), compact = try record(true)
        func bytes(_ events: [[String: Any]]) throws -> Int { try JSONSerialization.data(withJSONObject: events).count }
        let sizes = (try bytes(compact), try bytes(plain))
        try check("the daily layout is smaller", sizes.0 < sizes.1)
        try checkReplay("the format as documented rebuilds every compact screen with all labelled rows",
                        data: ["plain": plain, "compact": compact], script: #"""
        import json, sys, re
        sys.path.insert(0, sys.argv[1])
        from ax_decode import Replay
        data = json.load(sys.stdin)
        def split(text):
            # A line that does not begin with a number goes on with the row before.
            rows = []
            for line in text.split('\n'):
                found = re.match(r'(\t*)(\d+) (.*)', line)
                if found: rows.append(found[1] + found[3])
                else: rows[-1] += '\n' + line
            return rows
        def number(rows):
            return '\n'.join(re.sub(r'^(\t*)', lambda m: f'{m[1]}{i} ', row, count=1) for i, row in enumerate(rows))
        def screens(rows):
            kept, plain, out = {}, Replay(), []
            for row in rows:
                if 'ax' not in row: continue
                ax, key = row['ax'], row['window']['windowID']
                if ax['mode'] == 'rowEdits':
                    old, new, at = kept[key], [], 0
                    for edit in ax['edits']:
                        new += old[at:edit['at']] + edit['rows']
                        at = edit['at'] + edit['remove']
                    kept[key] = new + old[at:]
                elif ax['mode'] == 'fullTree': kept[key] = split(ax['text'])
                else: kept[key] = [n.body for n in plain.feed((key,), ax).values()]
                if ax['mode'] == 'fullTree': plain.feed((key,), ax)
                out.append(number(kept[key]))
            return out
        def body(screen):
            return [re.sub(r'^\t*\d+ ', '', line) for line in screen.split('\n')]
        # A list inside a text cannot pass for rows of the tree.
        for screen in screens(data['compact']):
            assert 'first words' in screen and ('9 nine' in screen or '3 three' in screen)
        data = json.loads(re.sub(r'\\n ?(\\t)?[1239] (one|two|three|nine)', '', json.dumps(data)))
        data = json.loads(re.sub(r'\[fields [^\]]*\] ', '', json.dumps(data)))
        plain, compact = screens(data['plain']), screens(data['compact'])
        assert len(plain) == len(compact) >= 5 and None not in plain and None not in compact
        empty = {'组', 'container', 'group'}
        for a, b in zip(plain, compact):
            assert body(a)[0] == body(b)[0]
            assert [x for x in body(a) if x not in empty] == [x for x in body(b) if x not in empty]
            assert [int(re.match(r'\t*(\d+) ', l)[1]) for l in b.split('\n')] == list(range(len(b.split('\n'))))
            assert len(b) < len(a)
        rows = [r for r in data['compact'] if 'ax' in r]
        modes = [r['ax']['mode'] for r in rows]
        assert modes[0] == 'fullTree' and 'rowEdits' in modes[1:]
        assert 'enabled' not in rows[0].get('localAXNodes', {})
        off = rows[0]['localAXNodes']['disabled']
        assert any('Deep button' in body(compact[0])[i] for i in off)
        """#)
    }
}
