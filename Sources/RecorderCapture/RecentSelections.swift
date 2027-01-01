import CryptoKit
import Foundation

/// A focused window and an individual control can report the same selection.
/// Match their evidence for a short time, without retaining the selected text.
struct RecentSelections {
    struct Sample {
        let pid: pid_t
        let tick: Int64
        let control: AnyHashable?
        var range: NSRange?
        let digest: SHA256.Digest?

        init(pid: pid_t, tick: Int64, control: AnyHashable?, text: String?, range: NSRange?) {
            self.pid = pid
            self.tick = tick
            self.control = control
            self.range = range
            // String equality would fold canonically equivalent characters.
            if let text, !text.isEmpty, control != nil {
                digest = SHA256.hash(data: Data(text.utf8))
            } else { digest = nil }
        }
    }

    private var written = [Sample]()

    mutating func matches(_ sample: Sample?) -> Bool {
        guard let sample, let control = sample.control, let digest = sample.digest else { return false }
        // Either reader can be late. Only adjacent observations of this
        // app can match, never across another selection or a clear.
        let before = written.lastIndex { $0.pid == sample.pid && $0.tick <= sample.tick }
        let after = written.firstIndex { $0.pid == sample.pid && $0.tick > sample.tick }
        for case let index? in [before, after] {
            let previous = written[index]
            guard abs(previous.tick - sample.tick) < 3_000_000,
                  previous.control == control, previous.digest == digest else { continue }
            if let a = previous.range, let b = sample.range, a != b { continue }
            // One control may only report the text. Once either reader
            // supplies the position, a later move can be distinguished.
            if previous.range == nil { written[index].range = sample.range }
            return true
        }
        return false
    }

    mutating func remember(_ sample: Sample?) {
        guard let sample else { return }
        let insertion = written.firstIndex { $0.tick > sample.tick } ?? written.endIndex
        written.insert(sample, at: insertion)
        if written.count > 8 { written.removeFirst() }
    }
}
