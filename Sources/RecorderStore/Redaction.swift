import Foundation

/// Removes credentials and card numbers from text before it is stored, in
/// each event and each written summary. Only the
/// value is replaced, in place. A word such as token, a link or an identifier
/// stays. A key block aside, the scan never crosses a line, so a full tree and
/// its row diffs stay consistent.
public enum Redaction {
    static let key = "[REDACTED_API_KEY]", aws = "[REDACTED_AWS_ACCESS_KEY]", bearer = "[REDACTED_BEARER_TOKEN]"
    public static let secret = "[REDACTED_SECRET]"
    static let card = "[REDACTED_CREDIT_CARD]"
    static let block = "[REDACTED_PRIVATE_KEY]"

    private static let names = ["password", "passwd", "secret", "token", "api_key", "api-key", "api key", "apikey",
                                "密码", "密碼", "口令", "パスワード", "비밀번호", "密钥", "令牌"].map { Array($0.utf8) }
    private static let passwords = ["password", "passwd"].map { Array($0.utf8) }
    /// Names whose value can be written in any script.
    private static let spoken: Set<[UInt8]> = Set(["密码", "密碼", "口令", "パスワード", "비밀번호"].map { Array($0.utf8) })
    private static let prefixes = [("sk-", 20), ("ghp_", 20), ("gho_", 20), ("ghu_", 20), ("ghs_", 20),
                                   ("github_pat_", 20), ("xoxb-", 16), ("xoxp-", 16)].map { (Array($0.0.utf8), $0.1) }

    // Look up only patterns that can start at this byte. Preserve the order
    // of overlapping names. Field matching folds ASCII case, key prefixes do not.
    private struct Candidates {
        var fields = [[UInt8]]()
        var keys = [([UInt8], Int)]()
    }
    private static let starts: [Candidates] = {
        var entries = Array(repeating: Candidates(), count: 256)
        for name in names {
            let first = name[0]
            entries[Int(first)].fields.append(name)
            if (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(first) {
                entries[Int(first - 0x20)].fields.append(name)
            }
        }
        for prefix in prefixes { entries[Int(prefix.0[0])].keys.append(prefix) }
        return entries
    }()
    private static let bearerName = Array("bearer".utf8)
    private static let awsName = Array("AKIA".utf8)

    /// A declared type or an empty setting, not a stored value.
    private static let plain: Set<String> = ["string", "optional", "null", "none", "true", "false", "undefined", "required"]
    /// How a sentence goes on after the word, where no password follows.
    private static let sentence = ["请", "請", "输入", "填写", "必填", "选填", "可选", "可以", "可为", "可包", "错误", "正确", "忘记", "找回", "重置",
        "修改", "设置", "更改", "更新", "确认", "至少", "最少", "最多", "由", "用于", "需要", "需包", "需为", "需含", "应为", "应包", "必须", "长度", "强度",
        "提示", "隐藏", "显示", "默认", "留空", "为空", "同上", "同账", "同用", "见下", "见附", "见邮", "和账", "和用", "和上", "和原", "与账", "与用", "与上",
        "与原", "如下", "如果", "仅", "是否", "什么", "多少", "为什么", "如何", "怎么", "系统", "管理员", "自动", "随机", "包含", "支持", "保存", "记住",
        "登录", "验证", "过期", "失效", "太短", "太长", "太弱", "太简", "过于", "建议", "不能", "不可", "不要", "不得", "不同", "不符", "不正", "不一致", "不匹",
        "不少", "不会", "不支", "不区", "已经", "已过", "已设", "已保", "已更", "已修", "已重", "已失", "已锁", "已被", "已加", "已隐", "未设", "未填", "未输",
        "无需", "无效", "无法", "没有", "没设"]
    private static let about = ["密码", "密碼", "口令", "字符", "字母", "数字", "位以", "文字", "入力", "パスワード", "비밀번호", "입력"]

    public static func clean(_ body: [String: JSONValue]) -> [String: JSONValue] { body.mapValues(clean) }

    public static func clean(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text): return .string(clean(text))
        case .array(let items): return .array(items.map(clean))
        case .object(let fields): return .object(fields.mapValues(clean))
        default: return value
        }
    }

    /// A part of a text, such as a selection, can hold a credential without the
    /// name that tells it. `range` says where the part is, where that is known.
    public static func clean(_ part: String, in whole: String, at range: NSRange? = nil) -> String {
        if let range, let place = Range(range, in: whole), whole[place].utf8.elementsEqual(part.utf8),
           let found = clean(whole, range: range), found.text != part { return found.text }
        let own = clean(part)
        guard !part.isEmpty, let place = whole.range(of: part, options: .literal),
              let found = clean(whole, range: NSRange(place, in: whole)), found.text != part,
              own != part || !clean(whole).contains(part) else { return own }
        return found.text
    }

    /// What a range of a text turns into once the whole is masked, and where
    /// that begins, in UTF-16 units. A credential that it touches shows as its
    /// label alone.
    public static func clean(_ whole: String, range: NSRange) -> (text: String, location: Int)? {
        guard let place = Range(range, in: whole) else { return nil }
        let bytes = Array(whole.utf8), from = whole.utf8.distance(from: whole.startIndex, to: place.lowerBound)
        let to = whole.utf8.distance(from: whole.startIndex, to: place.upperBound)
        var before = [UInt8](), inside = [UInt8](), at = 0
        func keep(until end: Int) {
            before += bytes[min(at, from)..<min(max(at, end), from)]
            inside += bytes[min(max(at, from), to)..<min(max(at, end, from), to)]
            at = end
        }
        for (mark, label) in marks(in: whole) {
            keep(until: mark.lowerBound)
            if mark.upperBound <= from { before += label.utf8 } else if mark.lowerBound < to { inside += label.utf8 }
            at = mark.upperBound
        }
        keep(until: bytes.count)
        return (String(decoding: inside, as: UTF8.self), String(decoding: before, as: UTF8.self).utf16.count)
    }

    public static func clean(_ text: String) -> String {
        let found = marks(in: text)
        guard !found.isEmpty else { return text }
        let bytes = Array(text.utf8)
        var out = [UInt8](), copied = 0
        out.reserveCapacity(bytes.count)
        for (range, label) in found {
            out += bytes[copied..<range.lowerBound]
            out += label.utf8
            copied = range.upperBound
        }
        return String(decoding: out + bytes[copied...], as: UTF8.self)
    }

    /// Every credential in order, as UTF-8 offsets, with what stands for it.
    private static func marks(in text: String) -> [(range: Range<Int>, label: String)] {
        guard text.utf8.count >= 8 else { return [] }
        var copy = text
        return copy.withUTF8 { b in
            var out: [(range: Range<Int>, label: String)] = []
            var i = 0
            func replace(_ range: Range<Int>, _ label: String) {
                out.append((range, label))
                i = range.upperBound
            }
            let starts = self.starts
            while i < b.count {
                let byte = Int(b[i])
                // A UTF-8 continuation byte cannot start any pattern.
                if byte >= 0x80 && byte < 0xc0 { i += 1; continue }
                let fresh = i == 0 || !word(b[i - 1])
                switch b[i] {
                case UInt8(ascii: "0")...UInt8(ascii: "9"):
                    if fresh, i == 0 || b[i - 1] != UInt8(ascii: "."), let end = cardEnd(b, i) { replace(i..<end, card); continue }
                case UInt8(ascii: "A") where fresh && matches(b, i, awsName, fold: false):
                    let end = run(b, i) { upper($0) || digit($0) }
                    if end - i == 20, end == b.count || !word(b[end]) { replace(i..<end, aws); continue }
                case UInt8(ascii: ":"):
                    if let value = login(b, i) { replace(value, secret); continue }
                case UInt8(ascii: "-"):
                    if let end = keyBlock(b, i) { replace(i..<end, block); continue }
                default: break
                }
                if fresh, !starts[byte].keys.isEmpty,
                   let (_, least) = starts[byte].keys.first(where: { matches(b, i, $0.0, fold: false) }) {
                    let end = run(b, i) { word($0) || $0 == UInt8(ascii: "-") }
                    if end - i >= least { replace(i..<end, key); continue }
                }
                if fresh, b[i] | 0x20 == bearerName[0], matches(b, i, bearerName, fold: true) {
                    let start = run(b, i + bearerName.count) { blank($0) }
                    let end = run(b, start) { word($0) || [45, 46, 126, 43, 47, 61].contains($0) }
                    if start > i + bearerName.count, end - start >= 16 { replace(start..<end, bearer); continue }
                }
                if !starts[byte].fields.isEmpty, let value = assigned(b, i, starts[byte].fields) { replace(value, secret); continue }
                i += 1
            }
            return out
        }
    }

    /// `name: value`, `NAME=value` or `"name": "value"` on one line.
    private static func assigned(_ b: UnsafeBufferPointer<UInt8>, _ i: Int, _ names: [[UInt8]]) -> Range<Int>? {
        guard let name = names.first(where: { matches(b, i, $0, fold: true) }) else { return nil }
        var at = i + name.count, copula = false
        if spoken.contains(name), ["是", "为", "為"].contains(where: { matches(b, at, Array($0.utf8), fold: false) }) {
            at += 3
            copula = true
        }
        let sign = run(b, run(b, at, quote), blank)
        if sign < b.count, b[sign] == UInt8(ascii: ":") || b[sign] == UInt8(ascii: "=") { (at, copula) = (sign + 1, false) }
        else if matches(b, sign, Array("：".utf8), fold: false) { (at, copula) = (sign + 3, false) }
        // Prose as well, as in "密码为空". Only an evident value counts.
        else if !copula { return nil }
        at = run(b, at, blank)
        // A number that a setting or a sentence gives. Real ones are longer or have letters.
        func counts(_ range: Range<Int>) -> Bool {
            guard [Array("token".utf8), Array("密钥".utf8), Array("令牌".utf8)].contains(name) else { return false }
            let digits = b[range].filter(digit).count
            return digits > 0 && digits < 12 && b[range].allSatisfy { digit($0) || $0 == 44 || $0 == 46 }
        }
        if let value = quoted(b, at) { return counts(value) ? nil : value }
        at = run(b, at) { blank($0) || quote($0) }
        let end = run(b, at) { $0 > 0x20 && $0 < 0x7f && !quote($0) && ![38, 41, 44, 59].contains($0) }
        let value = String(decoding: b[at..<end], as: UTF8.self), digits = value.utf8.filter(digit).count
        if value.hasPrefix("[REDACTED_") { return nil }
        // A change of script in a password is not a delimiter. Preserve
        // text after punctuation or whitespace and the existing prose rules.
        if end < b.count, b[end] >= 0x80, passwords.contains(name) {
            let stop = token(b, at)
            if stop > end {
                let text = String(decoding: b[at..<stop], as: UTF8.self)
                // A few digits inside a length requirement are not enough.
                let letters = text.utf8.contains { upper($0) || (97...122).contains($0) }
                if (end - at >= 4 || letters), text.count >= 4,
                   !sentence.contains(where: text.hasPrefix), !about.contains(where: text.contains) {
                    return at..<stop
                }
            }
        }
        // A prefix such as "none" inside a longer password is not a placeholder.
        if plain.contains(value.lowercased().trimmingCharacters(in: .punctuationCharacters)) { return nil }
        if spoken.contains(name) {
            let whole = token(b, at)
            // A length such as 8-16位 is no value.
            if copula { return digits > 0 && value.utf8.count >= (whole == end ? 4 : 6) ? at..<end : nil }
            if whole > end {
                let text = String(decoding: b[at..<whole], as: UTF8.self)
                if sentence.contains(where: text.hasPrefix) || about.contains(where: text.contains) { return nil }
                if (4...16).contains(text.count) { return at..<whole }
            }
        }
        guard end - at >= 4 else { return nil }
        if counts(at..<end) { return nil }
        if name == Array("密钥".utf8) || name == Array("令牌".utf8), digits == 0 || end - at < 8 { return nil }
        return at..<end
    }

    /// Up to the closing quotation mark on the same line, spaces included.
    private static func quoted(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Range<Int>? {
        let escaped = i < b.count && b[i] == UInt8(ascii: "\\"), at = escaped ? i + 1 : i
        let pairs = [("\"", "\""), ("'", "'"), ("`", "`"), ("“", "”"), ("‘", "’"), ("「", "」"), ("『", "』")]
        guard let (open, close) = pairs.first(where: { matches(b, at, Array($0.0.utf8), fold: false) }) else { return nil }
        let start = at + open.utf8.count, mark = Array(close.utf8)
        var end = start
        while end < b.count, end - start <= 200, b[end] != 10, b[end] != 13 {
            if !escaped, b[end] == UInt8(ascii: "\\") { end += 2; continue }
            if matches(b, end, mark, fold: false) {
                if end > start, b[end - 1] == UInt8(ascii: "\\") { end -= 1 }
                let value = String(decoding: b[start..<end], as: UTF8.self)
                guard value.count >= 4, !value.hasPrefix("[REDACTED_"), !plain.contains(value.lowercased()),
                      !sentence.contains(where: value.hasPrefix), !about.contains(where: value.contains) else { return nil }
                return start..<end
            }
            end += 1
        }
        return nil
    }

    /// Where a word in any script ends: at a space, a quotation mark, a
    /// bracket or the punctuation of a sentence.
    private static func token(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int {
        // Stop on the first separator, including non-ASCII whitespace. Decoding
        // the rest of a long line for each password can take quadratic time.
        var bytes = b[i...].makeIterator(), decoder = UTF8(), at = i
        while case .scalarValue(let scalar) = decoder.decode(&bytes) {
            if scalar.isASCII {
                let c = UInt8(scalar.value)
                if c <= 0x20 || quote(c) || [38, 40, 41, 44, 59].contains(c) { break }
            } else if scalar.properties.isWhitespace || stops.contains(scalar) { break }
            at += scalar.utf8.count
        }
        return at
    }
    private static let stops = Set("，。；、！？：（）【】「」『』《》“”‘’…—".unicodeScalars)

    /// The password in `scheme://name:password@host`.
    private static func login(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Range<Int>? {
        guard matches(b, i, Array("://".utf8), fold: false) else { return nil }
        func part(_ c: UInt8) -> Bool { c > 0x20 && !quote(c) && ![47, 58, 64].contains(c) }
        let colon = run(b, i + 3, part)
        guard colon < b.count, b[colon] == UInt8(ascii: ":") else { return nil }
        let end = run(b, colon + 1, part)
        guard end > colon + 1, end < b.count, b[end] == UInt8(ascii: "@"),
              !matches(b, colon + 1, Array("[REDACTED_".utf8), fold: false) else { return nil }
        return colon + 1..<end
    }

    /// `-----BEGIN … PRIVATE KEY-----` and its body. Without a closing line
    /// directly after the body, only the rest of this line.
    private static func keyBlock(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int? {
        let name = Array("PRIVATE KEY-----".utf8)
        func header(_ at: Int, _ word: String) -> Int? {
            guard matches(b, at, Array(word.utf8), fold: false) else { return nil }
            var end = at + word.utf8.count
            while end < b.count, !matches(b, end, name, fold: false) {
                guard upper(b[end]) || b[end] == 0x20 else { return nil }
                end += 1
            }
            return end < b.count ? end + name.count : nil
        }
        guard let start = header(i, "-----BEGIN ") else { return nil }
        let body = run(b, start) { word($0) || [43, 47, 61, 92, 10, 13].contains($0) }
        return header(body, "-----END ") ?? run(b, start) { $0 != 10 && $0 != 13 }
    }

    /// 13 to 19 digits with single spaces or hyphens between groups and a
    /// valid check digit. Cards start with 2 to 6, unlike millisecond times.
    private static func cardEnd(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int? {
        guard (UInt8(ascii: "2")...UInt8(ascii: "6")).contains(b[i]) else { return nil }
        var digits = [UInt8](), at = i, found: Int?
        while digits.count <= 19 {
            let end = run(b, at, digit)
            guard end > at, end - at <= 19 - digits.count else { break }
            digits += b[at..<end].map { $0 - 48 }
            if (13...19).contains(digits.count), end == b.count || !word(b[end]), luhn(digits) { found = end }
            guard end + 1 < b.count, b[end] == 0x20 || b[end] == 0x2d, digit(b[end + 1]) else { break }
            at = end + 1
        }
        return found
    }

    private static func luhn(_ digits: [UInt8]) -> Bool {
        var sum = 0
        for (n, d) in digits.reversed().enumerated() {
            let v = n % 2 == 0 ? Int(d) : Int(d) * 2
            sum += v > 9 ? v - 9 : v
        }
        return sum % 10 == 0
    }

    private static func run(_ b: UnsafeBufferPointer<UInt8>, _ from: Int, _ keep: (UInt8) -> Bool) -> Int {
        var at = from
        while at < b.count, keep(b[at]) { at += 1 }
        return at
    }
    private static func matches(_ b: UnsafeBufferPointer<UInt8>, _ i: Int, _ s: [UInt8], fold: Bool) -> Bool {
        guard i + s.count <= b.count else { return false }
        for n in s.indices where b[i + n] != s[n] && !(fold && upper(b[i + n]) && b[i + n] | 0x20 == s[n]) { return false }
        return true
    }
    private static func digit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    private static func upper(_ c: UInt8) -> Bool { c >= 65 && c <= 90 }
    private static func word(_ c: UInt8) -> Bool { digit(c) || upper(c) || (c >= 97 && c <= 122) || c == 95 }
    private static func blank(_ c: UInt8) -> Bool { c == 0x20 || c == 9 }
    private static func quote(_ c: UInt8) -> Bool { c == 34 || c == 39 || c == 96 || c == 92 }
}
