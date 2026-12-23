// Inspired by TapQ's CodexMapper (Apache-2.0, Copyright 2026 spaceamoeba_t).
// Adapted for Lookout's single-use decisions and per-question interface.
import Foundation

/// A JSON-RPC request can contain several questions. Keep their answers grouped
/// until the whole form can be sent back using the server's original, typed id.
struct CodexRequest {
    enum Form {
        case decision(allowOnce: Bool)
        case permissions(Object)
        case questions([String: String])  // local pending id -> upstream question id
    }

    let id: Any
    let form: Form
    var pending: [Pending]
    var answers: Object = [:]

    static func key(_ id: Any) -> String? {
        if let id = id as? String { return "string/" + id }
        if let id = id as? Int { return "number/\(id)" }
        return nil
    }

    static func parse(id: Any, method: String, params: Object, paths: [String], directory: String) -> CodexRequest? {
        let reason = params["reason"] as? String
        let cwd = params["cwd"] as? String
        func permission(_ title: String, _ details: [String?], _ form: Form,
                        voiceSafe: Bool = false) -> CodexRequest {
            let detail = (details + [cwd.map { "目录  \($0)" }, reason])
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            let prompt = Pending(id: UUID().uuidString, kind: .permission, title: title,
                                 detail: detail, options: [], voiceSafe: voiceSafe)
            return CodexRequest(id: id, form: form, pending: [prompt])
        }

        switch method {
        case "item/commandExecution/requestApproval":
            let command = params["command"] as? String
            let network = params["networkApprovalContext"] as? Object
            let host = network?["host"] as? String
            let decisions = params["availableDecisions"] as? [Any]
            let once = decisions?.contains { ($0 as? String) == "accept" } ?? true
            let extra = params["additionalPermissions"] as? Object
            let details = extra.flatMap { profile in
                try? JSONSerialization.data(withJSONObject: profile, options: [.sortedKeys, .withoutEscapingSlashes])
            }.map { "附加权限  " + String(decoding: $0, as: UTF8.self) }
            // Only an exact pwd invocation qualifies. No expansion, options,
            // pipes, redirection, quoting tricks or blanket session approval.
            let pwd = ["pwd", "/bin/pwd", "/bin/zsh -lc pwd", "/bin/bash -lc pwd", "/bin/sh -c pwd"]
            let safe = once && cwd == directory && network == nil && extra == nil
                && (params["kind"] as? String) == "command" && pwd.contains(command ?? "")
            let title = safe ? "允许查看当前工作目录？" :
                (network != nil ? "允许一次网络访问？" : "允许执行这条命令？")
            let identified = network == nil ? command?.isEmpty == false : host?.isEmpty == false
            return permission(title, [host.map { "主机  \($0)" }, command, details],
                              .decision(allowOnce: once && identified), voiceSafe: safe)

        case "item/fileChange/requestApproval":
            let root = params["grantRoot"] as? String
            let names = paths.isEmpty ? ["未提供文件列表"] : paths
            return permission("允许本次文件修改？", [root.map { "写入范围  \($0)" }, names.joined(separator: "\n")],
                              .decision(allowOnce: true))

        case "item/permissions/requestApproval":
            guard let permissions = params["permissions"] as? Object else { return nil }
            let requested = permissions.filter { !($0.value is NSNull) }
            guard let json = try? JSONSerialization.data(withJSONObject: requested,
                                                         options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            else { return nil }
            return permission("允许本轮使用这些权限？", [String(decoding: json, as: UTF8.self)],
                              .permissions(requested))

        case "item/tool/requestUserInput", "tool/requestUserInput":
            guard let questions = params["questions"] as? [Object], !questions.isEmpty else { return nil }
            var ids: [String: String] = [:], prompts: [Pending] = [], empty: Object = [:]
            var seen = Set<String>()
            for question in questions {
                guard let key = question["id"] as? String, !key.isEmpty, seen.insert(key).inserted,
                      let title = question["question"] as? String else { return nil }
                // Never pass even the title, options or header of a secret to the UI or voice layer.
                if question["isSecret"] as? Bool == true {
                    empty[key] = ["answers": [String]()]
                    continue
                }
                let local = UUID().uuidString
                ids[local] = key
                let options = question["options"] as? [Object] ?? []
                let details = options.compactMap { option -> String? in
                    guard let label = option["label"] as? String,
                          let description = option["description"] as? String, !description.isEmpty else { return nil }
                    return label + "  " + description
                }
                prompts.append(Pending(id: local, kind: .question, title: title,
                                       detail: details.joined(separator: "\n"),
                                       options: options.compactMap { $0["label"] as? String }))
            }
            return CodexRequest(id: id, form: .questions(ids), pending: prompts, answers: empty)
        default:
            return nil
        }
    }

    mutating func accept(_ localID: String, value: String) -> Object? {
        guard let index = pending.firstIndex(where: { $0.id == localID }) else { return nil }
        pending.remove(at: index)
        switch form {
        case .decision(let once):
            return ["decision": value == "allow" && once ? "accept" : "decline"]
        case .permissions(let requested):
            return ["scope": "turn", "permissions": value == "allow" ? requested : Object()]
        case .questions(let ids):
            guard let key = ids[localID] else { return nil }
            answers[key] = ["answers": value.isEmpty ? [] : [value]]
            return pending.isEmpty ? ["answers": answers] : nil
        }
    }
}
