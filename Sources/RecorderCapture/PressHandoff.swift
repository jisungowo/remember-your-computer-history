import Foundation

/// A press is read on a serial queue. Sometimes that queue needs AppKit
/// on the main thread to identify the owner of a point. The main thread
/// may already be waiting for this very press, or draining the queue.
final class PressHandoff: @unchecked Sendable {
    final class Completion: @unchecked Sendable {
        fileprivate var finished = false
        fileprivate let wake = DispatchSemaphore(value: 0)
    }

    private final class Question: @unchecked Sendable {
        let read: @MainActor @Sendable () -> pid_t?
        let deadline = DispatchTime.now() + 1
        let answered = DispatchSemaphore(value: 0)
        // Written by the main thread before signaling, read only on success.
        var result: pid_t?
        init(_ read: @escaping @MainActor @Sendable () -> pid_t?) { self.read = read }
    }

    // Only one worker can be asking and only the main thread can wait.
    // The lock also guards Completion.finished. Never call AppKit under it.
    private let lock = NSLock()
    private var waiting: Completion?
    private var pending: Question?
    private var stopped = false
    @MainActor private var answering = false

    func finish(_ work: Completion) {
        lock.withLock {
            work.finished = true
            if waiting === work { work.wake.signal() }
        }
    }

    /// Handle only this reader's questions. Do not pump the run loop.
    @MainActor
    func wait(for work: Completion, until deadline: DispatchTime) -> Bool {
        let immediate: Bool? = lock.withLock {
            guard !stopped else { return false }
            if work.finished { return true }
            guard waiting == nil, !answering else { return false }
            waiting = work
            return nil
        }
        if let immediate { return immediate }
        defer { lock.withLock { waiting = nil } }
        while true {
            let (done, closed, next) = lock.withLock { (work.finished, stopped, pending) }
            if closed { return false }
            if done { return true }
            if DispatchTime.now() >= deadline { return false }
            if let next { answer(next) }
            else { _ = work.wake.wait(timeout: deadline) }
        }
    }

    /// Called only from the serial reading queue.
    func owner(_ read: @escaping @MainActor @Sendable () -> pid_t?) -> pid_t? {
        let question = Question(read)
        let accepted = lock.withLock {
            guard !stopped else { return false }
            pending = question
            waiting?.wake.signal()
            return true
        }
        guard accepted else { return nil }
        DispatchQueue.main.async { [weak self, weak question] in
            if let question { self?.answer(question) }
        }
        if question.answered.wait(timeout: question.deadline) == .success { return question.result }
        lock.withLock { if pending === question { pending = nil } }
        return nil
    }

    @MainActor
    private func answer(_ question: Question) {
        // The scheduled callback and a waiting observer share one request.
        let claimed = lock.withLock {
            guard pending === question else { return false }
            pending = nil
            return true
        }
        guard claimed else { return }
        answering = true
        if DispatchTime.now() < question.deadline {
            let result = question.read()
            if lock.withLock({ !stopped }) { question.result = result }
        }
        answering = false
        question.answered.signal()
    }

    @MainActor
    func stop() {
        lock.withLock {
            stopped = true
            pending?.answered.signal()
            pending = nil
            waiting?.wake.signal()
        }
    }
}
