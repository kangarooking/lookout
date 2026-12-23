import Foundation

/// ACP form-mode elicitation. The host sees one editable field at a time.
/// We never open an agent-supplied URL or send a partial form upstream.
struct AntigravityForm {
    enum Result { case next, invalid(String), finish(Object) }

    private struct Field {
        let key: String
        let schema: Object
        let choices: [(String, String)]
        let required: Bool
    }
    private let message: String
    private let fields: [Field]
    private var index = 0
    private var answers: Object = [:]

    init?(_ params: Object) {
        guard let message = params["message"] as? String,
              let schema = params["requestedSchema"] as? Object,
              schema["type"] as? String == "object", let props = schema["properties"] as? Object,
              !props.isEmpty, props.count <= 32 else { return nil }
        let required = Set(schema["required"] as? [String] ?? [])
        guard required.isSubset(of: Set(props.keys)) else { return nil }
        var fields: [Field] = []
        for key in props.keys.sorted() {
            guard let spec = props[key] as? Object, let type = spec["type"] as? String,
                  ["string", "integer", "number", "boolean"].contains(type),
                  spec["isSecret"] as? Bool != true, spec["writeOnly"] as? Bool != true,
                  spec["format"] as? String != "password" else { return nil }
            let descriptors = [message, key, spec["title"] as? String, spec["description"] as? String]
                .compactMap { $0 }.joined(separator: " ")
            if descriptors.range(of: #"(?i)password|passphrase|api[ _-]?key|private[ _-]?key|access[ _-]?token|密码|密钥|验证码|恢复码"#,
                                 options: .regularExpression) != nil { return nil }
            var choices: [(String, String)] = []
            if type == "boolean" {
                choices = [("是", "true"), ("否", "false")]
            } else if let options = spec["oneOf"] as? [Object] {
                for option in options {
                    guard let value = option["const"] as? String else { return nil }
                    choices.append((option["title"] as? String ?? value, value))
                }
            } else if let values = spec["enum"] as? [String] {
                let labels = spec["enumNames"] as? [String] ?? []
                choices = values.enumerated().map { i, v in (i < labels.count ? labels[i] : v, v) }
            } else if spec["enum"] != nil || spec["oneOf"] != nil { return nil }
            let names = Set(choices.map { $0.0 })
            guard names.count == choices.count, names.isDisjoint(with: ["拒绝回答", "取消回答", "跳过"]) else { return nil }
            fields.append(Field(key: key, schema: spec, choices: choices, required: required.contains(key)))
        }
        self.message = message
        self.fields = fields
    }

    func question(id: String) -> Pending {
        let field = fields[index]
        var choices = field.choices.map { $0.0 }
        if !field.required { choices.append("跳过") }
        choices += ["拒绝回答", "取消回答"]
        let label = field.schema["title"] as? String ?? field.key
        let detail = [label, field.schema["description"] as? String].compactMap { $0 }.joined(separator: "\n")
        return Pending(id: id, kind: .question, title: message, detail: detail, options: choices)
    }

    mutating func receive(_ answer: String) -> Result {
        let input = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if input == "拒绝回答" { return .finish(["action": "decline"]) }
        if input == "取消回答" || input.isEmpty { return .finish(["action": "cancel"]) }
        let field = fields[index]
        if input != "跳过" || field.required {
            var value = input
            if !field.choices.isEmpty {
                guard let choice = field.choices.first(where: { $0.0 == input }) else {
                    return .invalid("请选择列出的选项")
                }
                value = choice.1
            }
            switch field.schema["type"] as? String {
            case "boolean":
                answers[field.key] = value == "true"
            case "integer", "number":
                guard let number = Double(value), number.isFinite,
                      number >= (field.schema["minimum"] as? Double ?? -.infinity),
                      number <= (field.schema["maximum"] as? Double ?? .infinity) else {
                    return .invalid("请输入范围内的数字")
                }
                if field.schema["type"] as? String == "integer" {
                    guard let integer = Int(value) else { return .invalid("请输入整数") }
                    answers[field.key] = integer
                } else {
                    answers[field.key] = number
                }
            default:
                guard value.count >= (field.schema["minLength"] as? Int ?? 0),
                      value.count <= (field.schema["maxLength"] as? Int ?? .max) else {
                    return .invalid("请检查回答长度")
                }
                answers[field.key] = value
            }
        }
        index += 1
        return index < fields.count ? .next : .finish(["action": "accept", "content": answers])
    }
}
