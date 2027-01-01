import CryptoKit
import Foundation

/// A focused window and an individual control can report the same selection.
/// Match their evidence for a short time, without retaining the selected text.
struct RecentSelections {
    struct Sample {
        let control: AnyHashable
        let range: NSRange?
        let digest: SHA256.Digest

        init?(control: AnyHashable?, text: String?, range: NSRange?) {
            guard let control, let text, !text.isEmpty else { return nil }
            self.control = control
            self.range = range
            // String equality would fold canonically equivalent characters.
            digest = SHA256.hash(data: Data(text.utf8))
        }
    }

    private var written = [(pid: pid_t, sample: Sample?, time: Date)]()

    func includes(_ sample: Sample?, in pid: pid_t, at time: Date = Date()) -> Bool {
        guard let sample else { return false }
        let since = time.addingTimeInterval(-3)
        for (app, previous, writtenAt) in written.reversed() where writtenAt > since && app == pid {
            // Some controls supply the text but not its position.
            if let prior = previous, prior.control == sample.control, prior.digest == sample.digest,
               prior.range == nil || sample.range == nil || prior.range == sample.range { return true }
            // A change, including a recorded clear, ends the previous
            // selection. A late reading can still match the earlier one.
            if writtenAt <= time { return false }
        }
        return false
    }

    mutating func remember(_ sample: Sample?, in pid: pid_t) {
        written.append((pid, sample, Date()))
        if written.count > 8 { written.removeFirst() }
    }
}
