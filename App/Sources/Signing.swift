import CryptoKit
import Foundation

/// The code signing identity of this Mac. macOS ties the permissions to it, so
/// it is made once and never replaced. No trust is changed and nothing is ever
/// signed without it.
struct Signing {
    static let label = "Mac History Local Release"
    static let bundle = "local.machistory.app"

    let place: InstallPlace
    /// The public certificate that every build is held against.
    var pin: URL { place.base.appendingPathComponent("Signing/release.cer") }

    private func certificates() throws -> [Data] {
        let found = Tool.run("/usr/bin/security", ["find-certificate", "-a", "-c", Self.label, "-p", place.keychain.path], place.environment)
        // There is none yet, which is told by a status of its own.
        guard found.status == 0 || found.status == 44 else { throw InstallProblem("读不了登录钥匙串。") }
        return found.text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap {
            $0.components(separatedBy: "-----END CERTIFICATE-----").first.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
        }
    }

    /// Public, so everybody may read it. Nobody else may have written it.
    private func pinned() throws -> Data {
        var info = stat()
        guard lstat(pin.path, &info) == 0 else { throw InstallProblem("找不到本机签名的公钥证书 \(pin.path)。") }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o022 == 0, let data = try? Data(contentsOf: pin) else {
            throw InstallProblem("公钥证书 \(pin.path) 应该是你自己的普通文件，并且别人不能改。请检查它的归属和权限，不用重建签名。")
        }
        return data
    }

    /// The name by which `codesign` finds it. Makes it on the first installation.
    func identity(create: Bool) throws -> String {
        // Two installations at once would make two, and neither could be told from the other.
        var turn: Int32 = -1
        if create {
            try place.folder(pin.deletingLastPathComponent())
            turn = open(pin.deletingLastPathComponent().appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard turn >= 0, flock(turn, LOCK_EX) == 0 else { throw InstallProblem("\(pin.deletingLastPathComponent().path) 写不进去。") }
        }
        defer { if turn >= 0 { close(turn) } }
        guard FileManager.default.fileExists(atPath: pin.path) || (try? FileManager.default.destinationOfSymbolicLink(atPath: pin.path)) != nil else {
            guard create else { throw InstallProblem("找不到本机签名的公钥证书 \(pin.path)。") }
            guard try certificates().isEmpty else {
                throw InstallProblem("钥匙串里已经有名为 \(Self.label) 的证书，但 \(pin.path) 不在了。没有另建一份，因为换了签名，已有的权限会失效。请先恢复那个文件。")
            }
            try make()
            return try identity(create: false)
        }
        let kept = try pinned()
        guard try certificates().contains(kept) else {
            throw InstallProblem("钥匙串里没有和 \(pin.path) 对应的签名证书。请先恢复原来的签名身份，不要删掉这个文件。")
        }
        return Insecure.SHA1.hash(data: kept).map { String(format: "%02X", $0) }.joined()
    }

    private func make() throws {
        if !place.synthetic {
            FileHandle.standardError.write(Data("将在你的登录钥匙串里建立一份只用于本机签名的证书。\n".utf8))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ch-sign-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = folder.appendingPathComponent("request.cnf"), public_ = folder.appendingPathComponent("release.pem")
        // For signing code alone.
        try Data("""
        [req]
        distinguished_name = dn
        prompt = no
        x509_extensions = extensions
        [dn]
        CN = \(Self.label)
        [extensions]
        basicConstraints = critical,CA:FALSE
        keyUsage = critical,digitalSignature
        extendedKeyUsage = critical,codeSigning
        subjectKeyIdentifier = hash

        """.utf8).write(to: request)
        // The private key only ever is in a file without a name, and goes with it.
        let secret = folder.appendingPathComponent("material").path, fd = open(secret, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0, unlink(secret) == 0 else { throw InstallProblem("建不了临时文件。") }
        let material = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let made = Tool.run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:3072", "-nodes", "-config", request.path, "-sha256", "-days", "3650",
                                                 "-keyout", "/dev/stdout", "-out", public_.path], place.environment, output: material)
        guard made.status == 0, let text = try? String(contentsOf: public_, encoding: .utf8), let body = text.components(separatedBy: "-----").dropFirst(2).first,
              let certificate = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else { throw InstallProblem("没能生成签名证书。") }
        try material.seekToEnd()
        try material.write(contentsOf: Data(text.utf8))
        try material.seek(toOffset: 0)
        let added = Tool.run("/usr/bin/security", ["import", "/dev/stdin", "-k", place.keychain.path, "-f", "pemseq", "-x", "-T", "/usr/bin/codesign"], place.environment, input: material)
        guard added.status == 0, try certificates() == [certificate] else { throw InstallProblem("签名证书没能放进登录钥匙串。") }
        try PrivateFile.create(certificate, at: pin)
    }

    func sign(_ app: URL) throws {
        let name = try identity(create: true)
        let signed = Tool.run("/usr/bin/codesign", ["--force", "--sign", name] + place.signingOptions + ["--timestamp=none", app.path], place.environment)
        guard signed.status == 0 else { throw InstallProblem("签名没有成功。" + signed.errors) }
        try verify(app)
    }

    /// As it is given out: whole, and with no identity of anybody.
    static func isPublished(_ app: URL) -> Bool {
        let shown = Tool.run("/usr/bin/codesign", ["-d", "--verbose=2", app.path])
        return shown.status == 0 && (shown.text + shown.errors).split(separator: "\n").contains("Signature=adhoc")
    }

    /// A copy of a published app, signed by this Mac. It leaves behind what
    /// marks a download, which the signature of this Mac answers for now.
    func adopt(_ app: URL, in folder: URL) throws -> URL {
        let copy = folder.appendingPathComponent("Mac History.app")
        guard Tool.run("/usr/bin/ditto", ["--norsrc", "--noextattr", "--noqtn", "--noacl", app.path, copy.path]).status == 0 else { throw InstallProblem("下载的应用没能完整复制。") }
        guard Self.isPublished(copy), Tool.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", copy.path]).status == 0 else { throw InstallProblem("下载的应用不完整，或者被改过。请重新下载。") }
        try sign(copy)
        return copy
    }

    /// Nothing in it was changed, and it was signed on this Mac.
    func verify(_ app: URL) throws {
        guard Tool.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], place.environment).status == 0 else { throw InstallProblem("\(app.path) 的签名校验没有通过。") }
        let kept = try pinned()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ch-public-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefix = folder.appendingPathComponent("cert")
        guard Tool.run("/usr/bin/codesign", ["-d", "--extract-certificates=" + prefix.path, app.path], place.environment).status == 0,
              let own = try? Data(contentsOf: URL(fileURLWithPath: prefix.path + "0")), own == kept else {
            throw InstallProblem("\(app.path) 不是用这台 Mac 的签名身份签的。")
        }
    }

    /// What macOS remembers when it grants a permission.
    func requirement(_ app: URL) throws -> String {
        let shown = Tool.run("/usr/bin/codesign", ["-d", "-r-", app.path], place.environment)
        let rule = (shown.text + "\n" + shown.errors).split(separator: "\n").first { $0.hasPrefix("designated => ") }.map { String($0.dropFirst(14)) } ?? ""
        guard !rule.contains("cdhash"), rule.contains(Self.bundle), rule.contains("certificate leaf") else { throw InstallProblem("\(app.path) 的签名不能让权限跨版本保留。") }
        return rule
    }

    /// Each satisfies what macOS remembers of the other, so permissions stay.
    func compatible(_ old: URL, _ new: URL) throws {
        let (before, after) = (try requirement(old), try requirement(new))
        guard before == after, [(new, before), (old, after)].allSatisfy({ app, rule in
            Tool.run("/usr/bin/codesign", ["--verify", "--strict", "-R=" + rule, app.path], place.environment).status == 0
        }) else { throw InstallProblem("新版的签名身份变了，装上会丢掉权限。保留了原来的版本。") }
    }
}
