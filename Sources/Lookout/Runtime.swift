import Foundation
import Darwin
import Security
import TapQPOSIXSupport

enum Paths {
    static let appData = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Lookout", isDirectory: true)
    static let projects = appData.appendingPathComponent("Projects", isDirectory: true)
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static var search: [String] {
        let candidates = [appData.appendingPathComponent("Tools").path, home + "/.local/bin", home + "/.npm-global/bin", home + "/.bun/bin", home + "/.opencode/bin", home + "/.volta/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin", "/Applications/Codex.app/Contents/Resources"]
        return candidates + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") && !candidates.contains($0) }
    }
    static func binary(_ engine: Engine, override: String = "") -> String? {
        binary(engine, override:override, directories:search)
    }
    static func binary(_ engine: Engine, override: String, directories: [String]) -> String? {
        guard !engine.desktop else { return nil }
        let custom = (override.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        var candidates = directories.map { $0 + "/" + engine.executable }
        if engine == .cursor {
            // "cursor" normally opens the editor. "agent" may be a different
            // program. Only infer the alias when it resolves to Cursor's CLI.
            candidates += directories.map { $0 + "/agent" }.filter {
                URL(fileURLWithPath:normalize($0)).lastPathComponent == "cursor-agent"
            }
        }
        return (custom.isEmpty ? candidates : [custom]).first { p in
            var isDir: ObjCBool = false
            guard p.hasPrefix("/"), FileManager.default.fileExists(atPath:p, isDirectory:&isDir),
                  !isDir.boolValue, FileManager.default.isExecutableFile(atPath:p) else { return false }
            if engine == .cursor && URL(fileURLWithPath:p).lastPathComponent == "cursor" { return false }
            return true
        }
    }

    static func loginCommand(_ engine: Engine, path: String) -> String {
        let quoted = "'" + path.replacingOccurrences(of:"'",with:"'\\''") + "'"
        return ([quoted] + engine.loginArguments).joined(separator:" ")
    }

    static func cleanEnvironment(for binary: String) -> [String: String] {
        let source = ProcessInfo.processInfo.environment
        let keep = ["USER","LOGNAME","HOME","TMPDIR","SHELL","SSH_AUTH_SOCK","LANG","LC_ALL","HTTPS_PROXY","HTTP_PROXY","ALL_PROXY","NO_PROXY","http_proxy","https_proxy","all_proxy","no_proxy","SSL_CERT_FILE"]
        var env = source.filter { keep.contains($0.key) }
        env["HOME"] = home
        env["LANG"] = "en_US.UTF-8"
        env["NO_COLOR"] = "1"
        env["PATH"] = ([URL(fileURLWithPath: binary).deletingLastPathComponent().path] + search).joined(separator: ":")
        return env
    }
    static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    /// Check a selected project without listing its contents or writing a probe file.
    static func canUseWorkspace(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0), access(path, R_OK | X_OK) == 0 else { return false }
        // A directory can pass the POSIX mode check but still be denied by macOS privacy settings.
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }
    static func normalize(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
    static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = normalize(a), y = normalize(b)
        return x == y || x.hasPrefix(y + "/") || y.hasPrefix(x + "/")
    }
}

enum Vault {
    enum ReadFailure: LocalizedError, Equatable {
        case missing
        case unavailable(OSStatus)

        var errorDescription: String? {
            switch self {
            case .missing:
                return Vault.temporary ? "未收到有效的临时密钥，请重新启动应用。" : "未找到 MOSS API Key，请在「设置 → 语音」中保存。"
            case .unavailable(errSecUserCanceled):
                return "已取消读取钥匙串。请重试，在系统弹窗中核对「语音监工」后允许读取。"
            case .unavailable(errSecAuthFailed):
                return "钥匙串未授权读取 MOSS 密钥。请重试，在系统弹窗中核对应用并完成验证。"
            case .unavailable(errSecInteractionNotAllowed), .unavailable(errSecInteractionRequired):
                return "钥匙串需要验证。请解锁 Mac 和登录钥匙串，回到「语音监工」后重试。"
            case .unavailable(errSecNotAvailable), .unavailable(errSecNoSuchKeychain):
                return "钥匙串暂时不可用，请在「钥匙串访问」中检查登录钥匙串后重试。"
            case .unavailable(errSecDecode):
                return "无法解析钥匙串里的 MOSS 密钥，请在「设置 → 语音」中检查密钥。"
            case .unavailable(let status):
                return "无法读取钥匙串（\(status)），请检查登录钥匙串和应用访问权限后重试。"
            }
        }
    }

    // Explicit, process-scoped sign-in for users who supply their own secret
    // from a password manager. Never accept key contents on the command line,
    // in the environment, from a regular file, or from an echoing terminal.
    static let temporary = CommandLine.arguments.dropFirst().contains("--moss-key-stdin")
    private static let launchKey = temporary ? readPipe(STDIN_FILENO) : nil
    static func readPipe(_ fd: Int32) -> String? {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO else { return nil }
        var event = pollfd(fd:fd, events:Int16(POLLIN), revents:0)
        let until = ProcessInfo.processInfo.systemUptime + 3
        var bytes = [UInt8]()
        while bytes.count <= 512 {
            let time = Int32(1000 * (until - ProcessInfo.processInfo.systemUptime))
            guard time > 0, poll(&event,1,time) > 0 else { return nil }
            var part = [UInt8](repeating:0,count:513)
            let n = Darwin.read(fd,&part,513)
            if n < 0 { return nil }
            if n == 0 {
                if bytes.last == 10 { bytes.removeLast() }
                if bytes.last == 13 { bytes.removeLast() }
                guard !bytes.isEmpty, bytes.allSatisfy({ (33...126).contains($0) }) else { return nil }
                return String(decoding:bytes,as:UTF8.self)
            }
            bytes.append(contentsOf:part.prefix(n))
        }
        return nil
    }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "cn.lookout.agent.moss-live",
         kSecAttrAccount as String: "MOSS-Live-1.1"]
    }
    /// A version update may require the user to approve the new signature.
    /// Do not ask Keychain for the actual secret until they choose to listen.
    static var hasEntry: Bool {
        if temporary { return launchKey != nil }
        var q = query
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary,nil) == errSecSuccess
    }
    static func read() -> Result<String, ReadFailure> {
        if temporary { return launchKey.map { .success($0) } ?? .failure(.missing) }
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        return decode(status: status, data: out as? Data)
    }
    static func decode(status: OSStatus, data: Data?) -> Result<String, ReadFailure> {
        if status == errSecItemNotFound { return .failure(.missing) }
        guard status == errSecSuccess else { return .failure(.unavailable(status)) }
        guard let data, let key = String(data: data, encoding: .utf8),
              !key.isEmpty, !key.contains(where: { $0.isWhitespace || $0 == "\0" })
        else { return .failure(.unavailable(errSecDecode)) }
        return .success(key)
    }
    static func load() -> String? { try? read().get() }
    static func store(_ key: String) -> String? {
        guard !temporary else { return "临时密钥模式下不修改钥匙串。" }
        var status: OSStatus
        if key.isEmpty {
            status = SecItemDelete(query as CFDictionary)
            if status == errSecItemNotFound { return nil }
        } else {
            let update: [String: Any] = [kSecValueData as String: Data(key.utf8)]
            status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var attributes = query
                attributes[kSecValueData as String] = Data(key.utf8)
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                status = SecItemAdd(attributes as CFDictionary, nil)
            }
        }
        return status == errSecSuccess ? nil : "钥匙串保存失败（\(status)）"
    }
}

@MainActor final class AgentPipe: RPCLink {
    var onMessage: ((Object) -> Void)?
    var onExit: ((String) -> Void)?
    let binary: String
    let cwd: String
    private var child: ChildProcess?
    private var reader: Task<Void, Never>?
    private var errorLine = ""
    init(binary: String, cwd: String) { self.binary = binary; self.cwd = cwd }
    func launch(_ arguments: [String]) throws {
        close()
        errorLine = ""
        let process = try ChildProcess(executable: binary, arguments: arguments, environment: Paths.cleanEnvironment(for: binary), workingDirectory: URL(fileURLWithPath: cwd))
        child = process
        reader = Task { [weak self] in
            for await event in process.signals {
                guard let self, !Task.isCancelled, self.child === process else { return }
                switch event {
                case .stdout(let line):
                    if let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object { self.onMessage?(obj) }
                case .stderr(let msg):
                    if !msg.isEmpty { self.errorLine = scrub(String(msg.prefix(240))) }
                case .exited(let status):
                    self.child = nil
                    self.onExit?("进程退出（\(status)） " + self.errorLine)
                    return
                }
            }
        }
    }
    func send(_ message: Object) {
        guard let child else { return }
        do {
            let bytes = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
            try child.write(line: String(decoding: bytes, as: UTF8.self))
        } catch { close(); onExit?("Agent 通信中断，请检查登录和命令行版本。") }
    }
    func close() {
        reader?.cancel(); reader = nil
        if let child { Task.detached { await child.terminate(grace: .milliseconds(600), killAfter: .seconds(1)) } }
        child = nil
    }
    deinit {
        reader?.cancel()
        if let child { Task.detached { await child.terminate(grace: .milliseconds(600), killAfter: .seconds(1)) } }
    }
}

func scrub(_ text: String) -> String {
    var s = text.replacingOccurrences(of: Paths.home, with: "~")
    for pattern in [#"(?i)\b(?:bearer\s+|sk-|ghp_|gho_|AIza|xox[baprs]-)[\w./+=-]{6,}"#, #"(?i)(?:api[_-]?key|password|secret|access[_-]?token|authorization)[\"'\s:=]+[^\s,;]{3,}"#, #"(?s)-----BEGIN [^-]*PRIVATE KEY-----.*"#] {
        s = s.replacingOccurrences(of: pattern, with: "〈已隐藏〉", options: .regularExpression)
    }
    return s
}
