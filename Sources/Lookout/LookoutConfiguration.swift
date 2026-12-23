import Foundation
import CoreFoundation
import Darwin

/// Read once at launch. Never look in the working directory of a task.
struct LookoutConfiguration {
    static let location = Paths.appData.appendingPathComponent("config.json")
    static let defaultLimit = 6
    private static let maxBytes = 64 * 1024

    private(set) var maxParallelJobs = defaultLimit
    private(set) var cliPaths: [Engine: String] = [:]
    private(set) var issue: String?
    var limitMessage: String { "已达并行上限（\(maxParallelJobs) 项），请先结束其中一个任务。" }

    init() {}

    private static func rejected(_ reason: String) -> Self {
        var result = Self()
        result.issue = "config.json \(reason)。并行上限恢复为 \(defaultLimit) 项，未在设置中指定路径或选择「自动」的命令行助手已暂停。请修复文件后重启。"
        return result
    }

    static func load(from url: URL = location) -> Self {
        // The file can select a program for a startup login probe. Reject links,
        // shared writable files and special files (including blocking pipes).
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            return errno == ENOENT ? Self() : rejected("无法打开，请检查文件权限和符号链接")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            return rejected("必须是本人所有的普通文件，并禁止群组和其他用户写入")
        }
        guard info.st_size <= maxBytes, let data = try? handle.read(upToCount: maxBytes + 1),
              data.count <= maxBytes else { return rejected("为空、无法读取或超过 64 KB") }
        return parse(data)
    }

    static func parse(_ data: Data) -> Self {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? Object else {
            return rejected("格式错误，请检查 JSON 对象")
        }
        guard Set(json.keys).isSubset(of: ["maxParallelJobs", "cliPaths"]) else {
            return rejected("只支持 maxParallelJobs 和 cliPaths")
        }
        var result = Self()
        if let value = json["maxParallelJobs"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let limit = number as? Int, (1...defaultLimit).contains(limit) else {
                return rejected("中的 maxParallelJobs 须为 1 到 \(defaultLimit) 的整数")
            }
            result.maxParallelJobs = limit
        }
        if let value = json["cliPaths"] {
            guard let paths = value as? [String: String] else {
                return rejected("中的 cliPaths 须为助手标识与路径字符串组成的对象")
            }
            for (name, path) in paths {
                guard let engine = Engine(rawValue: name), !engine.desktop else {
                    return rejected("中的 cliPaths 只支持 codex、antigravity、claude、opencode、cursor")
                }
                result.cliPaths[engine] = path
            }
        }
        return result
    }

    /// An empty, explicitly saved UI preference means the user chose automatic
    /// lookup. An invalid file path must never fall through to another binary.
    func binary(_ engine: Engine, preference: String?) -> String? {
        guard !engine.desktop else { return nil }
        if let preference { return Paths.binary(engine, override: preference) }
        guard issue == nil else { return nil }
        guard let path = cliPaths[engine] else { return Paths.binary(engine) }
        guard (path.hasPrefix("/") || path.hasPrefix("~/")),
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              path.hasSuffix("/" + engine.executable),
              let executable = Paths.binary(engine, override: path) else { return nil }
        var info = stat()
        guard stat(executable, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, info.st_uid == geteuid() || info.st_uid == 0 else { return nil }
        return executable
    }
}
