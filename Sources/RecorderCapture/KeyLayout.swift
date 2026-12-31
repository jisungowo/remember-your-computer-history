import AppKit
import Carbon.HIToolbox

/// The characters of the active keyboard layout. Key events carry the
/// character of the plain layout, while a Chinese input method types ；，。
/// for the same keys, and those are what is recorded. The layout is
/// read on the main thread whenever the input source changes and translated
/// on any thread.
package final class KeyLayout: @unchecked Sendable {
    static let shared = KeyLayout()

    init(data: Data? = nil) { self.data = data }

    /// For the synthetic checks: an installed layout by its identifier.
    package static func installed(_ id: String) -> KeyLayout? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource], let source = list.first,
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return KeyLayout(data: Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data)
    }
    private let lock = NSLock()
    private var data: Data?
    private var observer: NSObjectProtocol?

    @MainActor
    func start() {
        guard observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    @MainActor
    func refresh() {
        let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        let raw = source.flatMap { TISGetInputSourceProperty($0, kTISPropertyUnicodeKeyLayoutData) }
        let layout = raw.map { Unmanaged<CFData>.fromOpaque($0).takeUnretainedValue() as Data }
        lock.withLock { data = layout }
    }

    /// Only punctuation is replaced. Letters and digits keep the event's own
    /// character, which no input method changes before composing.
    package func text(code: Int, flags: CGEventFlags, typed: String) -> String {
        guard typed.unicodeScalars.count == 1, let scalar = typed.unicodeScalars.first, scalar.isASCII,
              !CharacterSet.alphanumerics.contains(scalar), !CharacterSet.whitespacesAndNewlines.contains(scalar),
              flags.intersection([.maskCommand, .maskControl]).isEmpty,
              let layout = lock.withLock({ data }) else { return typed }
        var state: UInt32 = 0
        var modifiers: UInt32 = 0
        if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey >> 8) }
        if flags.contains(.maskAlphaShift) { modifiers |= UInt32(alphaLock >> 8) }
        if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey >> 8) }
        var length = 0
        var units = [UniChar](repeating: 0, count: 4)
        let status = layout.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(base, UInt16(code), UInt16(kUCKeyActionDown), modifiers & 0xFF, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &state, units.count, &length, &units)
        }
        guard status == noErr, length > 0 else { return typed }
        let text = String(utf16CodeUnits: units, count: length)
        return text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) ? typed : text
    }
}
