import Foundation
import TapQPOSIXSupport

/// Only vendor-reported login booleans are exposed to the app. No user info,
/// raw diagnostics, session tokens or login links are retained.
enum CLIAccount {
    static func arguments(_ engine: Engine) -> [String]? {
        switch engine {
        case .claude: return ["auth", "status", "--json"]
        case .cursor: return ["status", "--format", "json"]
        default: return nil
        }
    }

    static func parse(_ data: Data, engine: Engine) -> Bool? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? Object else { return nil }
        switch engine {
        case .claude: return obj["loggedIn"] as? Bool
        case .cursor: return obj["isAuthenticated"] as? Bool
        default: return nil
        }
    }

    static func signedIn(_ engine: Engine, executable: String) async -> Bool? {
        guard let args = arguments(engine), !Task.isCancelled else { return nil }
        guard let child = try? ChildProcess(executable: executable, arguments: args,
              environment: Paths.cleanEnvironment(for:executable),
              workingDirectory: URL(fileURLWithPath:NSTemporaryDirectory())) else { return nil }
        child.closeInput()
        let watchdog = Task {
            do { try await Task.sleep(for:.seconds(7)) } catch { return }
            await child.terminate(grace:.milliseconds(150),killAfter:.milliseconds(500))
        }
        defer { watchdog.cancel() }
        return await withTaskCancellationHandler {
            var output = Data()
            for await signal in child.signals {
                if case let .stdout(line) = signal, output.count + line.utf8.count <= 65_536 {
                    output.append(contentsOf:line.utf8)
                }
            }
            return parse(output,engine:engine)
        } onCancel: {
            Task { await child.terminate(grace:.milliseconds(150),killAfter:.milliseconds(500)) }
        }
    }
}

/// Cursor's ACP authentication may otherwise open a browser and stall when
/// logged out. Check just before dispatch, keeping the job cancellable.
@MainActor final class CheckedSession: AgentSession {
    private let underlying: AgentSession
    private let engine: Engine
    private let check: () async -> Bool?
    private let emit: (AgentEvent)->Void
    private var probe: Task<Void,Never>?
    private var followups: [String] = []
    private var closed = false
    private var launched = false

    init(_ underlying: AgentSession, engine: Engine, check: @escaping () async -> Bool?,
         emit: @escaping (AgentEvent)->Void) {
        self.underlying = underlying
        self.engine = engine
        self.check = check
        self.emit = emit
    }

    func start(_ prompt: String) {
        guard !closed, probe == nil, !launched else { return }
        probe = Task { [weak self,check] in
            let login = await check()
            guard let self, !Task.isCancelled, !closed else { return }
            probe = nil
            if login == false {
                closed = true
                followups.removeAll()
                emit(.failed("\(engine.name) 需登录。请在设置里复制登录命令，到终端运行后再派单。"))
                return
            }
            // A CLI predating the status command can still support the protocol.
            launched = true
            underlying.start(prompt)
            for line in followups where !closed { underlying.send(line) }
            followups.removeAll()
        }
    }
    func send(_ text: String) {
        guard !closed else { return }
        if launched { underlying.send(text) } else { followups.append(text) }
    }
    func answer(id:String,value:String) {
        if launched && !closed { underlying.answer(id:id,value:value) }
    }
    func interrupt() {
        guard !closed else { return }
        if launched { underlying.interrupt() }
        else { close(); emit(.stopped) }
    }
    func close() {
        closed = true
        probe?.cancel()
        probe = nil
        followups.removeAll()
        if launched { underlying.close() }
    }
}
