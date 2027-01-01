import AppKit
import RecorderCapture
import RecorderStore

/// Every credential here is made up.
/// Spec: privacy.md 产品选择
/// Spec: privacy.md 承诺和目标
@MainActor
func redactionChecks() throws {
    let letters = "abcdefghijklmnopqrstuvwx"
    let bearer = "Bearer " + letters.prefix(16) + "1234"
    let cases: [(String, String)] = [
        ("export OPENAI=sk-\(letters) done", "export OPENAI=[REDACTED_API_KEY] done"),
        ("id AKIA\(letters.prefix(16).uppercased()).", "id [REDACTED_AWS_ACCESS_KEY]."),
        ("Authorization: " + bearer, "Authorization: Bearer [REDACTED_BEARER_TOKEN]"),
        ("GITHUB_TOKEN=abcd1234 next", "GITHUB_TOKEN=[REDACTED_SECRET] next"),
        (#"{"password": "hunter22", "a": 1}"#, #"{"password": "[REDACTED_SECRET]", "a": 1}"#),
        ("https://x.invalid/?token=abcdef&page=2", "https://x.invalid/?token=[REDACTED_SECRET]&page=2"),
        ("密码：abc12345 好", "密码：[REDACTED_SECRET] 好"),
        // Written in Chinese, with quotation marks, or in the middle of a sentence.
        ("密码：老王家的猫，别告诉别人", "密码：[REDACTED_SECRET]，别告诉别人"),
        ("12 text 登录密码: 春眠不觉晓, Identifier: a", "12 text 登录密码: [REDACTED_SECRET], Identifier: a"),
        ("密码：hunter22老王。", "密码：[REDACTED_SECRET]。"),
        ("口令：“芝麻 开门 吧”。", "口令：“[REDACTED_SECRET]”。"),
        ("新的密码是hunter22，明天换", "新的密码是[REDACTED_SECRET]，明天换"),
        ("密碼為「天王蓋地虎」", "密碼為「[REDACTED_SECRET]」"),
        ("パスワード：さくらさくら", "パスワード：[REDACTED_SECRET]"),
        ("비밀번호: 무궁화꽃이", "비밀번호: [REDACTED_SECRET]"),
        ("密钥：abcd1234efgh", "密钥：[REDACTED_SECRET]"),
        (#"{"密码":"春眠不觉晓"}"#, #"{"密码":"[REDACTED_SECRET]"}"#),
        (#"{\"password\":\"hunter22\"}"#, #"{\"password\":\"[REDACTED_SECRET]\"}"#),
        (#"password: "correct horse battery", next"#, #"password: "[REDACTED_SECRET]", next"#),
        (#""password": "hun\"ter22", "a""#, #""password": "[REDACTED_SECRET]", "a""#),
        ("password: 123456", "password: [REDACTED_SECRET]"),
        (#"token="482913004711""#, #"token="[REDACTED_SECRET]""#), ("token=abc.4096", "token=[REDACTED_SECRET]"),
        ("token=482913004711", "token=[REDACTED_SECRET]"),
        ("12 text 4111 1111 1111 1111 ok", "12 text [REDACTED_CREDIT_CARD] ok"),
        ("12 4111111111111111", "12 [REDACTED_CREDIT_CARD]"),
        ("postgres://me:p4ss@db.invalid/x", "postgres://me:[REDACTED_SECRET]@db.invalid/x"),
        ("a -----BEGIN RSA PRIVATE\u{20}KEY-----\nMIIabc+/=\n-----END RSA PRIVATE KEY----- b", "a [REDACTED_PRIVATE_KEY] b"),
        ("3 text -----BEGIN PRIVATE\u{20}KEY-----\n4 text next", "3 text [REDACTED_PRIVATE_KEY]\n4 text next")
    ]
    for (text, want) in cases {
        try check("redacts \(want)", Redaction.clean(text) == want && Redaction.clean(want) == want)
    }
    let value = "value12345", suffix = "🚲末尾"
    for field in ["Password", "PASSWD", "sEcReT", "ToKen", "Api_Key", "API-Key", "Api Key", "ApiKey",
                  "密码", "密碼", "口令", "パスワード", "비밀번호", "密钥", "令牌"] {
        let head = "👣" + field + "：", text = head + value + " " + suffix
        let expected = head + Redaction.secret + " "
        let selection = NSRange(location: head.utf16.count + 2, length: 3)
        let after = NSRange(location: text.utf16.count - suffix.utf16.count, length: suffix.utf16.count)
        let result = Redaction.clean(text, range: after)
        try check("mask \(field) and preserve the following UTF-16 position",
                  Redaction.clean(text) == expected + suffix &&
                  Redaction.clean(text, range: selection)?.text == Redaction.secret &&
                  result?.text == suffix && result?.location == expected.utf16.count)
    }
    for prefix in ["sk-", "ghp_", "gho_", "ghu_", "ghs_", "github_pat_", "xoxb-", "xoxp-"] {
        let example = prefix + String(repeating: "t", count: 25)
        try check("credential boundary for \(prefix)",
                  Redaction.clean("中" + example + suffix) == "中[REDACTED_API_KEY]" + suffix &&
                  Redaction.clean("_" + example) == "_" + example &&
                  Redaction.clean(example.uppercased()) == example.uppercased())
    }
    let authorization = "📝BeArEr " + String(repeating: "a", count: 17)
    try check("case-insensitive bearer after another script",
              Redaction.clean(authorization) == "📝BeArEr [REDACTED_BEARER_TOKEN]")
    for text in ["password: 最短8位", "password: 最长32位", "password=请输入8个字符", "password=请输入密码", "passwd: 不能为空", "password=none，留空",
                 "let token: String", "token count 4096", "password\nnot a value", "密码：请输入新的密码",
                 // A setting or a sentence about it.
                 "token=4096", #"max_token="4096""#, #"{"token":"4096"}"#, "max_token=4096.", "令牌：“4096”。", "token: 128000, next", "密码：不能为空", "密码：8-16位字符", "密码为8-16位", "密码是否正确", "密码是什么时候改的", "密码是 admin 给的", "密码：至少 8 位", "密码：和上次一样",
                 "密码\n老王家的猫", "密钥：在设置里生成", "令牌：4096", #""password": "", "user": "someone""#, "口令：无", "忘记密码？", "密码：同上",
"at 1765870000123 ms",
                 "task-force-alpha-bravo-charlie", "commit 4111111111111112", "risk-assessment-and-planning-notes", "普通的一句话。",
                 // Codes to sign in and to recover an account are left alone.
                 "短信验证码：482913", "Your verification code is 482913", "recovery code: 8F2K-99QX-1LM0", "恢复码：8F2K-99QX", "https://x.invalid:8080/a?q=token&id=0508c5c6f7b24a70b0b459bbf388aa93#top", "-----BEGIN CERTIFICATE-----"] {
        try check("keeps \(text.prefix(24))", Redaction.clean(text) == text)
    }
    try check("a credential selected alone is masked, other selections are kept",
              Redaction.clean("hunter22", in: "password: hunter22 end") == "[REDACTED_SECRET]" &&
              Redaction.clean("end", in: "password: hunter22 end") == "end" && Redaction.clean("gone", in: "other") == "gone")
    for (field, sample) in [("password=", "abcd猫猫"), ("Passwd: ", "ab🪴3x"), ("PASSWORD：", "écho燕9"),
                            ("password=", "none猫7"), ("passwd=", "测牌Ag57"), ("password=", "cafe\u{0301}猫")] {
        let head = "📌" + field, tail = "，保留这句话"
        let whole = head + sample + tail
        let masked = head + Redaction.secret
        let selection = NSRange(location: head.utf16.count, length: sample.utf16.count)
        let rest = NSRange(location: selection.upperBound, length: tail.utf16.count)
        try check("a password can change scripts before its boundary",
                  Redaction.clean(whole) == masked + tail &&
                  Redaction.clean(whole, range: selection)?.text == Redaction.secret &&
                  Redaction.clean(whole, range: rest)?.location == masked.utf16.count)
    }
    for separator in ["\u{00a0}", "\u{202f}", "\u{2002}", "\u{2028}", "\u{3000}"] {
        let values = String(repeating: "passwd=ab🪴34" + separator, count: 100)
        try check("Unicode whitespace separates adjacent assignments",
                  Redaction.clean(values) == String(repeating: "passwd=" + Redaction.secret + separator, count: 100))
    }
    let mixed = "passwd=ab🪴34\u{00a0}metadata; password=éxam猫"
    let pair = Redaction.secret + "\u{00a0}metadata; password=" + Redaction.secret
    let span = NSRange(location: "passwd=ab".utf16.count, length: mixed.utf16.count - "passwd=ab".utf16.count - 1)
    try check("selection across two passwords preserves the intervening text",
              Redaction.clean(mixed) == "passwd=" + pair && Redaction.clean(mixed, range: span)?.text == pair)
    // All three have a valid check digit, but the last is too long.
    for length in [13, 19, 20] {
        let number = "4" + String(repeating: "0", count: length - 2) + (length == 20 ? "2" : "6")
        try check("numeric boundary at \(length) digits",
                  Redaction.clean(number) == (length == 20 ? number : "[REDACTED_CREDIT_CARD]"))
    }
    let longNumber = String(repeating: "2", count: 10_000)
    try check("a long numeric identifier never extends a card immediately before it",
              Redaction.clean("4111111111111111 " + longNumber) == "[REDACTED_CREDIT_CARD] " + longNumber)
    // Rows are cleaned one by one, so a diff still rebuilds the full tree.
    let rows = ["1 window A", "2 text password: hunter22", "3 text 4111111111111111"]
    try check("line by line", Redaction.clean(rows.joined(separator: "\n")) == rows.map(Redaction.clean).joined(separator: "\n"))

    let fixture = Fixture(), sink = Sink()
    let session = local(sink)
    try session.start(at: epoch)
    fixture.text.string = "api_key=abcd-9876-zz"
    try session.capture(window: fixture.window, target: fixture.text, action: .textInput(bearer), at: epoch)
    try session.capture(window: fixture.window, target: fixture.text, at: epoch)
    let stored = sink.events.map { String(describing: $0.body) }.joined()
    try check("captured rows never reach the store with a credential",
              !stored.contains("9876") && !stored.contains("mnop1234") && stored.contains("[REDACTED_SECRET]") &&
              stored.contains("[REDACTED_BEARER_TOKEN]"))
    let long = String(repeating: "12 static text 普通内容 ordinary words token\n", count: 12_000)
    let began = Date()
    try check("large text stays unchanged", Redaction.clean(long) == long)
    print("scanned \(long.utf8.count / 1024) KB in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
}
