import AppKit
import Combine
import UserNotifications
import TapQPOSIXSupport

@MainActor final class Desk: ObservableObject {
    @Published var jobs = [Job]()
    @Published var tickets = [Ticket]()
    enum Page { case voice, compose, tasks }
    @Published private(set) var page = Page.voice
    @Published var manageAgents = false
    @Published var managePermissions = false
    func openPermissions() {
        managePermissions = true
        settings = true
    }
    @Published var selected: Int?
    // A new assignment and a reply have different recipients. Never let a
    // navigation change turn one draft into the other. No persistence to disk.
    private var savedDrafts: [Int: String] = [:]
    @Published var draft = ""
    @Published var agent = Engine.codex
    @Published var settings = false
    @Published var notice: String?
    @Published var voiceLog = [Entry]()
    @Published var live = false
    @Published var connecting = false
    @Published var compatibleNextSession = false
    @Published var state = "未开启监听"
    @Published var keyAvailable = false
    @Published var startedAt: Date?
    @Published var workspace = "" { didSet { defaults.set(workspace, forKey: "workspace") } }
    @Published var reporting = Reporting.normal { didSet { defaults.set(reporting.rawValue, forKey: "reporting") } }
    @Published var notifications = false { didSet { defaults.set(notifications, forKey:"notifications") } }
    @Published private(set) var signedIn = [Engine:Bool]()
    @Published private var overrides = [Engine:String]()
    let configuration: LookoutConfiguration
    @Published var caption = ""
    @Published var showTranscript = false
    let meter = Meter()
    let voice: MossVoice
    let voiceStyle: VoiceStyle
    var share: ShareController { voice.share }
    let pet: PetWindow
    private let defaults: UserDefaults
    private var sessions = [Int: AgentSession]()
    // Never expose task history restored from disk to the voice session.
    private var currentLaunch = Set<Int>()
    private var lastSpoken = [Int:Date]()
    private var nextRequest = 0
    private var recent = [String:Date]()
    private var userBegan: Date?
    private var userWords = ""
    private var transcriptID: UUID?
    // The model owns intent and reference resolution. This snapshot is about
    // successful operations only. Background notifications do not move focus.
    private var sources = VoiceSources()
    private var lastVoiceJob: Int?
    private var turnJobs = Set<Int>()
    private var desktopOrders = [Engine:DesktopVoiceOrder]()
    private var turnDrafts = Set<Int>()
    private var dispatch = DispatchConversation()
    private var retry = VoiceRetry()
    @Published private(set) var dispatchHint: String?
    private var hintTimeout: Task<Void,Never>?
    private func showDispatchHint(_ hint: String?, seconds: Int = 30) {
        hintTimeout?.cancel()
        hintTimeout = nil
        dispatchHint = hint
        guard hint != nil else { return }
        hintTimeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
            self?.dispatchHint = nil
            self?.hintTimeout = nil
        }
    }
    private var consumed = Set<String>()
    private var pendingSave: Task<Void,Never>?
    private var shuttingDown = false
    private let history: URL?
    var sessionFactory: ((Engine, String, @escaping (AgentEvent) -> Void) -> AgentSession)?
    var active: Int { jobs.filter { $0.phase.live }.count }
    var current: Job? { jobs.first { $0.id == selected } }
    var workspaceName: String { workspace.isEmpty ? "每项任务独立文件夹" : URL(fileURLWithPath: workspace).lastPathComponent }
    var sessionOn: Bool { connecting || live }
    func overridePath(_ engine: Engine) -> String { overrides[engine] ?? "" }
    func hasPathPreference(_ engine: Engine) -> Bool { overrides[engine] != nil }
    func setPath(_ path: String?, for engine: Engine) {
        signedIn[engine] = nil
        overrides[engine] = path
        defaults.set(path, forKey:engine.executable)
    }
    func binary(_ e: Engine) -> String? {
        if e.desktop {
            guard overridePath(e).isEmpty else { return nil }
            return DesktopChat.location(e)?.path
        }
        return configuration.binary(e, preference: overrides[e])
    }
    func probeLogin(_ engine: Engine, path: String) async -> Bool? {
        let state = await CLIAccount.signedIn(engine, executable:path)
        if !Task.isCancelled && binary(engine) == path { signedIn[engine] = state }
        return state
    }
    func checkAccounts() async {
        for e in Engine.allCases where CLIAccount.arguments(e) != nil {
            guard !Task.isCancelled else { return }
            if let path = binary(e) { _ = await probeLogin(e, path:path) }
            else { signedIn[e] = nil }
        }
    }
    func cliLabel(_ engine: Engine) -> String {
        if engine.desktop { return binary(engine) == nil ? "未找到应用" : DesktopChat.trusted ? "已检测到应用" : "需辅助功能权限" }
        guard binary(engine) != nil else { return "未找到 CLI" }
        if let ok = signedIn[engine] { return ok ? "已登录" : "需登录" }
        if jobs.contains(where:{ currentLaunch.contains($0.id) && $0.engine == engine && $0.phase == .done }) {
            return "已连接"
        }
        return "已检测到 CLI"
    }
    func canSend(_ job: Job) -> Bool { sessions[job.id] != nil && ![.stopping,.failed,.offline].contains(job.phase) }
    func pending(_ id: Int) -> [Ticket] { tickets.filter { $0.job == id && !$0.submitted } }
    func phase(_ j: Job) -> String { pending(j.id).first?.label ?? (j.engine.desktop ? j.progressLabel : j.phase.rawValue) }

    init(defaults: UserDefaults = .standard, history: URL? = Paths.appData.appendingPathComponent("tasks.json"), voice: MossVoice? = nil, configuration: LookoutConfiguration? = nil) {
        self.defaults = defaults
        self.configuration = configuration ?? (defaults === UserDefaults.standard ? .load() : .init())
        self.history = history
        self.voice = voice ?? MossVoice()
        self.voiceStyle = VoiceStyle(defaults:defaults)
        self.pet = PetWindow(defaults: defaults)
        workspace = defaults.string(forKey:"workspace") ?? ""
        reporting = Reporting(rawValue: defaults.string(forKey:"reporting") ?? "") ?? .normal
        notifications = defaults.bool(forKey:"notifications")
        for engine in Engine.allCases {
            overrides[engine] = defaults.string(forKey:engine.executable)
        }
        if let history {
            if let data = try? Data(contentsOf:history), var stored = try? JSONDecoder().decode([Job].self,from:data) {
                for i in stored.indices where stored[i].phase.live {
                    stored[i].phase = .offline
                    stored[i].note(stored[i].engine.desktop ? "上次跟进已结束，原应用中的任务可能还在执行。" : "上次连接已中断，工作目录保留。没有重跑任务或恢复审批。")
                }
                jobs = stored
            }
            keyAvailable = Vault.hasEntry
        }
        wireVoice()
        self.voice.style = voiceStyle
        voiceStyle.allowPreview = { [weak self] in
            guard let self else { return false }
            return !self.connecting && self.voice.canAudition
        }
        voiceStyle.beginPreview = { [weak self] in self?.pet.stopAudition() }
        voiceStyle.stoppedPreview = { [weak self] in self?.voice.endAudition() }
        voiceStyle.warning = { [weak self] in self?.notice = $0 }

    }

    private func saveSoon() {
        guard history != nil else { return }
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.saveNow()
        }
    }
    func saveNow() {
        guard let history else { return }
        do {
            try Paths.makeFolder(history.deletingLastPathComponent())
            let keep = jobs.filter { $0.phase.live } + jobs.filter { !$0.phase.live }.prefix(60)
            let snapshot = keep.sorted { $0.id > $1.id }.map { job -> Job in
                var copy = job
                // A secret can straddle two streaming deltas. Scrub the joined text.
                if job.phase.live || job.phase == .failed || job.phase == .stopped { copy.result = scrub(job.result) }
                return copy
            }
            try JSONEncoder().encode(snapshot).write(to: history, options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:history.path)
        } catch { notice = "无法保存任务记录，请检查文件权限。" }
    }
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true; panel.prompt = "用作工作目录"
        panel.message = "新任务可以读写此目录。只选择你信任的项目。已经运行的任务不会移动。"
        if panel.runModal() == .OK, let url = panel.url {
            let path = Paths.normalize(url.path)
            guard path != "/", path != Paths.home, !Paths.overlaps(path, Paths.appData.path) else {
                notice = "请选择一个独立项目目录，请勿选择主目录、系统根目录或监工数据目录。"; return
            }
            guard Paths.canUseWorkspace(path) else {
                notice = "无法读取所选目录。请在「设置 → 权限」检查文件与文件夹，或重新选择。"
                return
            }
            workspace = path
        }
    }
    var orderedJobs: [Job] {
        let pendingIDs = Set(tickets.filter { !$0.submitted }.map(\.job))
        func rank(_ job:Job) -> Int { pendingIDs.contains(job.id) ? 0 : job.phase.live ? 1 : 2 }
        return jobs.sorted { lhs, rhs in
            if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
            if lhs.update != rhs.update { return lhs.update > rhs.update }
            return lhs.id > rhs.id
        }
    }
    private func select(_ id:Int?) {
        guard selected != id else { return }
        savedDrafts[selected ?? 0] = draft.isEmpty ? nil : draft
        selected = id
        draft = savedDrafts.removeValue(forKey:id ?? 0) ?? ""
    }
    func showVoice() { page = .voice }
    func showTasks() { select(nil); page = .tasks }
    func newTask(_ engine: Engine? = nil) {
        select(nil)
        if let engine { agent = engine }
        page = .compose
        notice = nil
    }
    func focus(_ id: Int) {
        guard jobs.contains(where:{ $0.id == id }) else { return }
        select(id)
        page = .tasks
        notice = nil
    }
    func remove(_ job: Job) {
        guard !job.phase.live else { return }
        sessions.removeValue(forKey:job.id)?.close()
        currentLaunch.remove(job.id)
        if desktopOrders[job.engine]?.job == job.id { desktopOrders[job.engine] = nil }
        if lastVoiceJob == job.id { lastVoiceJob = nil }
        if live { voice.context("任务状态更新：\(job.name) 已移除，无法再使用该编号。") }
        jobs.removeAll { $0.id == job.id }
        withdrawUpdates(job.id)
        if selected == job.id { select(nil) }
        savedDrafts.removeValue(forKey:job.id)
        saveNow()
    }
    func openFolder(_ path: String) { NSWorkspace.shared.open(URL(fileURLWithPath:path)) }
    func saveSecret(_ text: String) -> String? {
        let k = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !k.isEmpty, !k.contains(where: { $0.isWhitespace }) else { return "密钥不能为空或包含空格。" }
        if let error = Vault.store(k) { return error }
        voiceStyle.clearAccount()
        keyAvailable = true
        return nil
    }
    func forgetSecret() {
        stopVoice()
        if let error = Vault.store("") { notice = error; return }
        voiceStyle.clearAccount()
        keyAvailable = false
    }

    // Record acceptance before the driver runs. A synchronous draft failure
    // must be able to release just this submission's duplicate guard.
    private func recordSubmission(_ job: Job, body: String, voiceKey: String?) {
        if let voiceKey {
            recent = recent.filter { Date().timeIntervalSince($0.value) < 20 }
            recent[voiceKey] = Date()
        }
        if job.engine.desktop {
            desktopOrders[job.engine] = voiceKey.map { DesktopVoiceOrder(job:job.id,body:body,key:$0) }
        }
    }

    @discardableResult func start(_ e: Engine, text: String, fromVoice: Bool = false, voiceKey: String? = nil) -> String {
        let prompt = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !prompt.isEmpty else { return "请补充具体任务。" }
        guard active < configuration.maxParallelJobs else { return configuration.limitMessage }
        let binary = binary(e)
        if e.desktop, sessionFactory == nil {
            guard binary != nil else { return "未找到 \(e.name) 桌面应用，请先安装并登录。" }
            guard DesktopChat.trusted else { return "请在「设置 → 权限」为语音监工开启辅助功能权限，之后再派给 \(e.name)。" }
            guard !jobs.contains(where: { $0.engine == e && $0.phase.live }) else { return "\(e.name) 正在处理上一条请求，请等它回复。" }
            if let issue = DesktopRequest.problem(prompt,for:e) { return issue }
        }
        guard binary != nil || sessionFactory != nil else {
            if !hasPathPreference(e), configuration.issue != nil || configuration.cliPaths[e] != nil {
                return "\(e.name) 的配置不可用，请在「设置 → 助手」检查 config.json 或选择路径。"
            }
            return "未找到 \(e.name) 命令行工具，请去设置检查路径。"
        }
        if sessionFactory == nil, signedIn[e] == false {
            Task { [weak self] in await self?.checkAccounts() }
            return "\(e.name) 还没登录。可以在设置里复制登录命令，到终端运行后再试。"
        }
        let id = max(defaults.integer(forKey:"lastJob"), jobs.map(\.id).max() ?? 0) + 1
        let directory: String
        if e.desktop && sessionFactory == nil {
            // Desktop apps own their workspace. Do not imply they run in a chosen CLI folder.
            directory = ""
        } else if workspace.isEmpty {
            let folder = Paths.projects.appendingPathComponent("\(id)-\(e.rawValue)-\(UUID().uuidString.prefix(6))")
            do { try Paths.makeFolder(folder); directory = folder.path } catch { return "创建任务目录失败。" }
        } else {
            directory = Paths.normalize(workspace)
            guard directory == workspace, directory != "/", directory != Paths.home,
                  !Paths.overlaps(directory,Paths.appData.path), Paths.canUseWorkspace(directory) else {
                return "工作目录不可用，请在「设置 → 权限」检查文件与文件夹或重新选择目录。"
            }
        }
        if let conflict = conflict(directory, excluding:id) { return conflict }
        let emit: (AgentEvent) -> Void = { [weak self] event in self?.observe(id, event) }
        let session: AgentSession
        if let sessionFactory { session = sessionFactory(e, directory, emit) }
        else if e.desktop {
            session = DesktopChat(engine:e, emit:emit)
        } else {
            guard let binary else { return "Agent 不可用。" }
            let link = AgentPipe(binary: binary, cwd:directory)
            let driver: AgentSession
            switch e {
            case .muse,.grokbot: return "桌面应用连接不可用。"
            case .codex: driver = CodexSession(link:link,directory:directory,emit:emit)
            case .claude: driver = ClaudeSession(link:link,directory:directory,emit:emit)
            case .antigravity,.opencode,.cursor:
                driver = AntigravitySession(link:link,directory:directory,engine:e,emit:emit)
            }
            if CLIAccount.arguments(e) != nil {
                session = CheckedSession(driver, engine:e, check:{ [weak self] in
                    await self?.probeLogin(e, path:binary)
                }, emit:emit)
            } else { session = driver }
        }
        defaults.set(id, forKey:"lastJob")
        var j = Job(id:id,engine:e,directory:directory,prompt:scrub(prompt))
        j.note(prompt,user:true); j.note("正在连接 \(e.name)")
        jobs.insert(j, at:0)
        sessions[id] = session
        currentLaunch.insert(id)
        if fromVoice { lastVoiceJob = id }
        if !fromVoice {
            if selected == nil && prompt == draft.trimmingCharacters(in:.whitespacesAndNewlines) { draft = "" }
            focus(id)
        }
        recordSubmission(j,body:prompt,voiceKey:voiceKey)
        saveSoon()
        publishTask(id)
        session.start(prompt)
        watchStartup(id)
        trimIdle()
        if sessionFactory == nil && CLIAccount.arguments(e) != nil {
            return "已登记\(j.name)，等待登录检查和启动回执。"
        }
        if e.desktop {return "已登记\(j.name)，正在连接，等待确认送达。"}
        return "已登记\(j.name)，等待启动回执。"
    }

    private func watchStartup(_ id: Int) {
        Task { [weak self] in
            try? await Task.sleep(for:.seconds(55))
            if let self, self.jobs.first(where: { $0.id == id })?.phase == .connecting {
                self.observe(id,.failed(self.jobs.first(where:{$0.id==id})?.engine.desktop == true ? "未收到桌面对话回执，请核对原应用。未重试。" : "启动超时，请检查 CLI 登录状态和网络。未自动重试。"))
            }
        }
    }
    private func trimIdle() {
        let idle = jobs.filter { !$0.phase.live && sessions[$0.id] != nil }.sorted { $0.update > $1.update }
        for job in idle.dropFirst(Engine.allCases.count) { sessions.removeValue(forKey:job.id)?.close() }
    }
    private func conflict(_ path: String, excluding id: Int) -> String? {
        if path.isEmpty { return nil }
        if let other = jobs.first(where: { $0.id != id && $0.phase.live && !$0.directory.isEmpty && Paths.overlaps(path,$0.directory) }) {
            return "\(other.name) 正在使用该目录。请选独立目录，或直接给原任务补充要求。"
        }
        return nil
    }
    @discardableResult func send(_ id: Int, _ message: String, fromVoice: Bool = false, voiceKey: String? = nil) -> String {
        guard let i = jobs.firstIndex(where: { $0.id == id }), let s = sessions[id], canSend(jobs[i]) else { return "该会话已断开，请新建任务。" }
        guard jobs[i].phase.live || active < configuration.maxParallelJobs else { return configuration.limitMessage }
        guard pending(id).isEmpty else { return "有待处理的问题，请先回答或拒绝。" }
        if jobs[i].engine.desktop && sessionFactory == nil {
            guard !jobs[i].phase.live, !jobs.contains(where: { $0.engine == jobs[i].engine && $0.phase.live }) else { return "请等这个桌面助手回复后再补充。" }
            if let issue = DesktopRequest.problem(message,for:jobs[i].engine) { return issue }
        }
        if let error = conflict(jobs[i].directory, excluding:id) { return error }
        guard !message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return "消息为空。" }
        jobs[i].note(message,user:true)
        if !jobs[i].phase.live { jobs[i].phase = .connecting; watchStartup(id) }
        saveSoon()
        if fromVoice { lastVoiceJob = id }
        let name = jobs[i].name
        recordSubmission(jobs[i],body:message,voiceKey:voiceKey)
        publishTask(id)
        s.send(message)
        if jobs[i].engine.desktop { return "已登记给\(name)的补充要求，等待窗口确认送达。" }
        return "已把补充要求发给\(name)，等待回复。"
    }
    func submit() {
        let text = draft.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let result: String
        if let selected { result = send(selected,text) } else { result = start(agent,text:text) }
        if result.contains("等待") { draft = ""; notice = nil } else { notice = result }
    }
    @discardableResult func stop(_ id: Int) -> String {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].phase.live, let s = sessions[id] else { return "任务没有在运行。" }
        guard jobs[i].phase != .stopping else { return "停止请求已发出。" }
        jobs[i].phase = .stopping
        jobs[i].note("已请求停止，等待回执")
        s.interrupt()
        if jobs[i].engine.desktop { return "已停止跟进，原应用中的工作可能仍在继续。" }
        Task { [weak self] in
            try? await Task.sleep(for:.seconds(10))
            if let self, self.jobs.first(where: { $0.id == id })?.phase == .stopping {
                self.observe(id, .failed("停止未回执，已断开本机进程。请核对文件和外部操作。"))
            }
        }
        return "已请求停止\(id)号，正在等待回执。"
    }
    @discardableResult func answer(_ t: Ticket, _ value: String) -> String {
        guard let i = tickets.firstIndex(where: { $0.id == t.id && $0.job == t.job && !$0.submitted }),
              let job = jobs.first(where: { $0.id == t.job }), job.phase == .running,
              let s = sessions[t.job], !value.isEmpty else { return "请求已关闭或不可用。" }
        if t.request.kind == .permission && value != "allow" && value != "deny" { return "无效决定。" }
        tickets[i].submitted = true
        voice.withdraw(.ticket(t.number))
        let answer = t.request.kind == .permission ? (value == "allow" ? "仅允许本次" : "拒绝") : value
        if let j = jobs.firstIndex(where: { $0.id == t.job }) { jobs[j].note("回复请求 \(t.number) · \(answer)",user:true) }
        s.answer(id:t.id,value:value)
        saveSoon()
        return "已向\(t.job)号回复请求 \(t.number)。"
    }

    private func withdrawUpdates(_ job: Int) {
        for t in tickets where t.job == job { voice.withdraw(.ticket(t.number)) }
        tickets.removeAll { $0.job == job }
        voice.withdraw(.progress(job))
    }

    func observe(_ id:Int,_ event:AgentEvent) {
        guard !shuttingDown, let i = jobs.firstIndex(where: { $0.id == id }), sessions[id] != nil else { return }
        let name = jobs[i].name
        var line: String?
        var topic: MossVoice.Topic? = .progress(id)
        var alert = false
        var urgent = false
        var drop = false
        var reportMood: PetMood?
        var summarize = false
        let engine = jobs[i].engine
        if let order = desktopOrders[engine], order.job == id {
            // A ready event already means a send was attempted. Never make
            // an unconfirmed or delivered message eligible for replay.
            if case .draftBlocked = event, jobs[i].phase == .connecting, live {
                recent[order.key] = nil
                desktopOrders[engine]?.blocked = true
            } else {
                desktopOrders[engine] = nil
            }
        }
        switch event {
        case .ready: jobs[i].note(jobs[i].engine.desktop ? "已提交到桌面窗口，等待送达回执" : "已建立独立会话")
        case .started:
            if jobs[i].phase == .stopping { return }
            reportMood = .working
            pet.report(.working, job:id)
            jobs[i].phase = .running; jobs[i].result = ""; jobs[i].note(jobs[i].engine.desktop ? "已在对话中确认消息送达，等待回复" : "已开始工作")
            if reporting == .detailed { line = jobs[i].engine.desktop ? "\(name) 已收到消息。" : "\(name) 开始工作了。" }
        case .progress(let text):
            reportMood = .working
            jobs[i].note(text)
            let seconds = reporting == .detailed ? 12.0 : 60.0
            if Date().timeIntervalSince(lastSpoken[id] ?? jobs[i].events.first?.time ?? Date()) > seconds && pending(id).isEmpty {
                summarize = true
                line = "\(name) 进展，" + snippet(text,180)
            }
        case .delta(let text):
            if jobs[i].result.count < 90_000 { jobs[i].result.append(text) }
            return
        case .pending(let request):
            reportMood = .question
            guard !tickets.contains(where: { $0.id == request.id && $0.job == id }) else { return }
            nextRequest += 1
            var prompt = "\(name)，请求\(nextRequest)。" + snippet(request.title, 110)
            if request.kind == .question {
                if !request.detail.isEmpty && request.detail != request.title { prompt += "。" + snippet(request.detail, 125) }
                if !request.options.isEmpty { prompt += "。可选 " + snippet(request.options.joined(separator:"、"),90) }
            } else if request.voiceSafe {
                prompt += "。" + snippet(request.detail.components(separatedBy:"\n").first ?? "",45) + "。只允许一次请说允许\(id)号。"
            } else { prompt += "。请到 Mac 查看并确认。" }
            let ticket = Ticket(job:id,request:request,number:nextRequest,spoken:prompt)
            topic = .ticket(ticket.number)
            tickets.append(ticket); jobs[i].note(request.title)
            line = prompt; alert = true; urgent = true
        case .resolved(let requestID):
            for t in tickets where t.id == requestID && t.job == id { voice.withdraw(.ticket(t.number)) }
            tickets.removeAll { $0.id == requestID && $0.job == id }
            jobs[i].note("请求已关闭")
        case .file(let path):
            if !jobs[i].files.contains(path) { jobs[i].files.append(path) }
        case .done(let result):
            // A late completion while cancelling is not a reason to celebrate.
            if jobs[i].phase == .running || jobs[i].phase == .connecting { reportMood = .success; pet.report(.success, job: id) }
            jobs[i].phase = .done
            let report = result.isEmpty ? jobs[i].result : result
            jobs[i].result = String(scrub(report).prefix(100000))
            jobs[i].note("本轮结束 · \(jobs[i].files.count) 个文件记录")
            summarize = !jobs[i].result.isEmpty
            let summary = reportExcerpt(jobs[i].result)
            line = "\(name) 本轮结束。" + (summary.isEmpty ? "没有返回摘要，请核对成果。" : "它报告，" + summary)
            alert = true
        case .failed(let reason), .draftBlocked(let reason):
            reportMood = .failure
            pet.report(.failure, job: id)
            jobs[i].phase = .failed; jobs[i].note(reason)
            line = "\(name) 遇到问题。" + snippet(reason,110)
            alert = true; urgent = true; drop = true
        case .stopped:
            jobs[i].phase = .stopped; jobs[i].note("已停止。已做的文件变更会保留。")
            line = jobs[i].engine.desktop ? "已停止跟进\(name)，请在原应用核对是否还在执行。" : "\(name) 已停止。"
            if jobs[i].engine.desktop { jobs[i].note(line ?? "") }
            drop = true
        }
        if live && jobs[i].engine.desktop {
            let update:String?
            switch event {
            case .started: update = name+" 已确认送达，正在等回复。"
            case .failed(let reason), .draftBlocked(let reason): update = name+"："+reason
            default: update = nil
            }
            if let update {
                appendVoiceEntry(Entry(text:scrub(update),dispatchReceipt:true))
                showDispatchHint(scrub(update),seconds:urgent ? 30 : 6)
            }
        }
        if !jobs[i].phase.live { withdrawUpdates(id); topic = nil }
        switch event {
        case .started, .pending, .resolved, .done, .failed, .draftBlocked, .stopped: publishTask(id)
        default: break
        }
        if drop { sessions.removeValue(forKey:id)?.close() }
        if let line {
            if live && (urgent || reporting != .attention) {
                voice.speak(line, priority:urgent || alert, topic:topic, summarize:summarize, petMood:reportMood)
                lastSpoken[id] = Date()
            }
            if alert && notifications { notify(name, title:phase(jobs[i]),id:id) }
        }
        if !jobs[i].phase.live { trimIdle() }
        saveSoon()
    }

    // Give the model enough of the report to choose its own summary.
    // Preserve closing qualifications when the report exceeds the budget.
    func reportExcerpt(_ text: String) -> String {
        let clean = snippet(text,100_000,result:true)
        guard clean.count > 1450 else { return clean }
        return String(clean.prefix(1100)) + "（中段省略）" + String(clean.suffix(330))
    }
    func snippet(_ text:String, _ maxLength:Int, result: Bool = false) -> String {
        let safe = scrub(text).replacingOccurrences(of: #"(?s)\x60\x60\x60.*?(?:\x60\x60\x60|$)"#, with:"（代码略）",options:.regularExpression)
        // Redact before truncation. Only progress and results may be paraphrased.
        let x = (result ? SpokenReport.text(safe) : safe)
            .replacingOccurrences(of:#"https?://\S+"#,with:"链接",options:.regularExpression)
            .replacingOccurrences(of:#"\s+"#,with:" ",options:.regularExpression)
        return String(x.prefix(maxLength)) + (x.count > maxLength ? "…":"")
    }
    func notify(_ name:String,title:String,id:Int) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = name; content.body = title + " · 打开语音监工查看详情"; content.userInfo = ["job":id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString,content:content,trigger:nil))
    }
    @Published private(set) var notificationAccess = AccessState.checking
    private var notificationRequest: Task<Void,Never>?
    func refreshNotificationAccess() async {
        let result = await MacPermission.notifications.status()
        if !Task.isCancelled && notificationRequest == nil { updateNotificationAccess(result) }
    }
    func updateNotificationAccess(_ result: AccessState) {
        notificationAccess = result
        if result == .allowed && notice == MacPermission.notifications.guidance { notice = nil }
    }
    func setNotifications(_ enabled: Bool) {
        notificationRequest?.cancel()
        notificationRequest = nil
        if !enabled { notifications = false; return }
        notificationRequest = Task {
            let state = await MacPermission.notifications.ensureAccess()
            guard !Task.isCancelled else { return }
            notificationRequest = nil
            updateNotificationAccess(state)
            notifications = state == .allowed
            if !notifications { notice = MacPermission.notifications.guidance }
        }
    }
    func shutdown() {
        voiceStyle.stopPreview()
        pet.detach()
        shuttingDown = true; stopVoice(); saveNow()
        sessions.values.forEach { $0.close() }
        sessions.removeAll()
    }
}
@MainActor final class Meter: ObservableObject { @Published var value = 0.0 }

extension Desk {
    private func appendVoiceEntry(_ entry: Entry) {
        voiceLog.append(entry)
        if voiceLog.count > 60 { voiceLog.removeFirst(voiceLog.count - 60) }
    }
    // Facts sent silently to the current live session. Never send previous
    // launches, file contents, tool output or background text as instructions.
    private func taskFact(_ job: Job) -> String {
        if let order = desktopOrders[job.engine], order.job == job.id, order.blocked {
            let body = snippet(VoiceSources.summary(order.body),80)
            return "job=\(job.id) agent=\(job.engine.rawValue) 草稿占用，尚未发送「\(body)」。仅在用户明确要求原样重派时使用 start_job，retry_job=\(job.id)。"
        }
        let state = !pending(job.id).isEmpty ? "需先处理提问" : canSend(job) ? "可继续" : "会话已关闭"
        let subject = snippet(VoiceSources.summary(job.prompt),80)
        return "job=\(job.id) agent=\(job.engine.rawValue) \(phase(job)) \(state) 用户原任务「\(subject)」"
    }
    private func publishTask(_ id: Int) {
        guard live, currentLaunch.contains(id), let j = jobs.first(where: { $0.id == id }) else { return }
        let recent = lastVoiceJob.map { "最近一次语音操作的任务编号=\($0)。" } ?? ""
        voice.context("任务状态更新，仅供参考。\(recent)\(taskFact(j))")
    }

    private var clarification: String? {
        guard let target = dispatch.clarify else { return nil }
        return "我听到你说 \(target.name) 了。具体要求有几个字没听清，可以补一下吗？"
    }

    private func wireVoice() {
        // A playout hint only. Only a validated MOSS call can create a job.
        voice.expectsDispatch = { [weak self] in
            guard let self, case .order = self.dispatch.intent else { return false }
            return !self.sources.revoked
        }
        voice.omittedRecipient = { [weak self] in
            guard let self, self.consumed.isEmpty, !self.sources.revoked,
                  !self.dispatch.targetChanged, !self.dispatch.lostRecipient,
                  case .order(let engine) = self.dispatch.intent,
                  self.dispatch.restoredRecipient == engine else { return nil }
            return engine
        }
        voice.onRecheck = { [weak self] in
            self?.showDispatchHint("还没有提交任务，正在核对刚才点名的助手。", seconds:10)
        }
        voice.onIncompleteDispatch = { [weak self] in self?.clarification }
        voice.onDispatchReceipt = { [weak self] result in
            let status = DispatchTrace.classify(result)
            status.record()
            self?.showDispatchHint(scrub(result), seconds:[.registered,.followedUp].contains(status) ? 6 : (status == .taskGap ? 45 : 30))
            self?.appendVoiceEntry(Entry(text:scrub(result), dispatchReceipt:true))
        }
        voice.onNoDispatch = { [weak self] in
            guard let self, self.consumed.isEmpty else { return }
            let reason: String
            if self.dispatch.targetChanged {
                DispatchTrace.conflictingNames.record()
                reason = "我听到了不同的助手名字。你想交给哪位？"
            } else if self.dispatch.lostRecipient {
                reason = "两次转写的任务内容不一致。请再说一次要交给谁做什么。"
            } else if let clarification = self.clarification {
                DispatchTrace.taskGap.record()
                reason = clarification
            } else if !self.sources.revoked, case .order(let engine) = self.dispatch.intent,
                      !MossTranscript.hasGap(self.userWords) {
                DispatchTrace.noTool.record()
                self.retry.offer(engine, prompt:self.userWords)
                reason = "这轮还没有提交任务。如需重试，可以说“确认派给 \(engine.name)”。"
            } else { return }
            self.showDispatchHint(reason, seconds:self.clarification == nil ? 30 : 45)
            self.appendVoiceEntry(Entry(text:reason, dispatchReceipt:true))
            // A UI receipt must never interrupt or script the model’s spoken reply.
        }
        voice.onUserBegan = { [weak self] in
            self?.showDispatchHint(nil)
            self?.retry.begin()
            self?.voice.withdraw(.dispatchHint)
            self?.dispatch.begin()
            self?.sources.begin()
            if let self {
                self.turnJobs = self.currentLaunch
                self.turnDrafts = Set(self.desktopOrders.values.filter(\.blocked).map(\.job))
            }
            self?.transcriptID = nil
            self?.userBegan = Date(); self?.userWords = ""; self?.consumed.removeAll()
        }
        voice.onTranscript = { [weak self] text, isUser in
            guard let self else { return }
            let clean = scrub(text)
            if isUser {
                self.userWords = clean
                if self.consumed.isEmpty {
                    self.showDispatchHint(nil)
                    let previousHint = self.dispatch.addressHint
                    let wasRestored = self.dispatch.restoredRecipient != nil
                    self.dispatch.hear(clean)
                    self.sources.update(clean,conflicting:self.dispatch.targetChanged || self.dispatch.lostRecipient)
                    // Send only the name, never user content as instructions.
                    // Keep the original model turn and wait for its tool call.
                    if self.sources.revoked || self.dispatch.addressHint == nil {
                        if previousHint != nil {
                            self.voice.context("本轮转写发生变化，请作废先前的称呼提示。没有明确要求就不要派单。")
                        }
                    } else if let target = self.dispatch.addressHint {
                        if !wasRestored && self.dispatch.restoredRecipient != nil {
                            self.voice.context("本轮修订只省略了开头的点名，正文一致。原称呼为 \(target.name)，请按本轮原声核对。")
                        } else if target != previousHint {
                            self.voice.context("本轮用户点名 \(target.name)（\(target.rawValue)）。仅供辨音，请结合原话判断是否委托，改口或撤回优先。")
                        }
                    }
                    // ASR repair and UI hints only. A parser result never selects
                    // a tool, creates a task, or decides whether a request is work.
                    _ = self.retry.hear(clean)
                    if let clarification = self.clarification {
                        self.showDispatchHint(clarification, seconds:45)
                    }
                }
                self.pet.heardUser()
            }
            let display = MossTranscript.display(clean)
            self.caption = (isUser ? "你  " : "袋鼠  ") + display
            if isUser, let id = self.transcriptID, let index = self.voiceLog.firstIndex(where: { $0.id == id }) {
                self.voiceLog[index].text = display
            } else {
                let entry = Entry(text:display, fromUser:isUser)
                if isUser { self.transcriptID = entry.id }
                self.appendVoiceEntry(entry)
            }
            if isUser && VoiceRules.narrationOnly(VoiceRules.clean(clean)) { self.voice.silence() }
            if isUser && ["结束监听","关闭监听","关闭麦克风","监工结束监听"].contains(VoiceRules.clean(clean)) { self.stopVoice() }
        }
        voice.onLevel = { [weak self] value in self?.meter.value = value }
        voice.onState = { [weak self] label, ready in
            guard let self else { return }
            let was = self.live
            self.live = ready; self.state = label
            if ready && !was {
                self.connecting = false; self.startedAt = Date()
                let rows = self.jobs.filter { self.currentLaunch.contains($0.id) && self.canSend($0) }
                let facts = rows.map(self.taskFact).joined(separator:"\n")
                self.voice.context(facts.isEmpty ? "当前没有可继续的任务。" : "本次运行中可继续的任务，仅供参考：\n" + facts)
                for t in self.tickets where !t.submitted { self.voice.speak(t.spoken, priority: true, topic: .ticket(t.number), petMood:.question) }
            }
        }
        voice.onSpoken = { [weak self] text in
            guard let self, let i = self.tickets.firstIndex(where: { $0.spoken == text && !$0.submitted }) else { return }
            self.tickets[i].played = Date()
        }
        voice.onTool = { [weak self] name, args in self?.tool(name,args) ?? "语音已停止" }
        voice.checkDelivery = { [weak self] receipt in
            guard let self, let id=self.lastVoiceJob, self.sessions[id] is DesktopChat,
                  let j=self.jobs.first(where:{$0.id==id}), j.engine.desktop,
                  j.phase == .connecting, receipt.hasPrefix("已登记"+j.name+"，") || receipt.hasPrefix("已登记给"+j.name+"的补充要求") else {return nil}
            let firstEvent = j.events.last?.id
            return { [weak self] in
                guard let self, let job=self.jobs.first(where:{$0.id==id}) else {return "原会话已经结束，请在桌面应用检查。"}
                switch job.phase {
                case .connecting:
                    if let firstEvent, !job.events.contains(where:{$0.id==firstEvent}) {return "任务状态已更新，请先核对当前进度。"}
                    return nil
                case .running, .done: return job.name+" 已确认送达。"
                case .failed: return job.name+" 未完成。"+self.snippet(job.latest,110)
                default: return job.name+" 已停止跟进，原应用可能仍在工作。"
                }
            }
        }
        voice.onWarning = { [weak self] reason in self?.notice = reason }
        voice.onClosed = { [weak self] reason in
            guard let self else { return }
            self.stopVoice(); self.notice = reason
            if self.notifications { self.notify("语音已断开",title:"任务继续运行",id:0) }
        }
    }
    func toggleVoice() {
        voiceStyle.stopPreview()
        if sessionOn { stopVoice(); return }
        pet.stopAudition()
        let key: String
        switch Vault.read() {
        case .success(let value): key = value
        case .failure(.missing):
            keyAvailable = false
            settings = true
            return
        case .failure(let error):
            notice = error.localizedDescription
            return
        }
        notice = nil; keyAvailable = true; connecting = true
        caption = ""; voiceLog.removeAll()
        let compatible = compatibleNextSession
        compatibleNextSession = false
        voice.start(key:key,instructions:VoiceRules.instructions,tools:VoiceRules.tools, compatible:compatible)
    }
    func stopVoice() {
        transcriptID = nil
        voice.stop()
        live = false; connecting = false; state = "未开启监听"; meter.value = 0
        dispatch = DispatchConversation()
        sources = VoiceSources(); lastVoiceJob = nil; turnJobs.removeAll()
        desktopOrders.removeAll(); turnDrafts.removeAll()
        retry = VoiceRetry(); showDispatchHint(nil)
        startedAt = nil; userBegan = nil; userWords = ""; consumed.removeAll()
        for i in tickets.indices { tickets[i].played = nil }
    }
    func repeatTicket(_ t:Ticket) {
        guard live, let i = tickets.firstIndex(where: { $0.id == t.id && $0.job == t.job && !$0.submitted }) else { return }
        tickets[i].played = nil
        voice.speak(t.spoken, priority: true, topic: .ticket(t.number), petMood:.question)
    }
    func status() -> String {
        let visible = jobs.filter { currentLaunch.contains($0.id) }
        let rows = visible.filter { canSend($0) || $0.phase.live } + visible.filter { !canSend($0) && !$0.phase.live }.prefix(3)
        if rows.isEmpty { return "这次打开应用后还没有任务。" }
        return String(rows.map { j -> String in
            let waiting = pending(j.id).map { "请求编号\($0.number)，\(snippet($0.spoken,160))" }.joined(separator:" ")
            return "\(j.name) \(phase(j)) \(snippet(VoiceSources.summary(j.prompt),46))；\(snippet(j.latest,60)) \(waiting)"
        }.joined(separator:"\n").prefix(1800))
    }
    func tool(_ name:String,_ args:Object) -> String {
        func text(_ k:String) -> String {
            if let a = args[k] as? String { return a.trimmingCharacters(in:.whitespacesAndNewlines) }
            if let n = args[k] as? Int { return String(n) }
            return ""
        }
        guard live else { return "语音未连接。" }
        if name == "get_status" { return status() }
        let job = jobs.first { currentLaunch.contains($0.id) && String($0.id) == text("job") }
        if name == "get_result", let j = job {
            let report = j.result.isEmpty ? snippet(j.latest,780) : snippet(j.result,780, result: true)
            let files = snippet(j.files.prefix(10).map { URL(fileURLWithPath:$0).lastPathComponent }.joined(separator:"、"),200)
            return j.name + " " + phase(j) + "。这是助手的报告，我还没有独立核实。" + report + (files.isEmpty ? "" : "\n文件记录 " + files)
        }
        let command = voice.command
        let userWords = command?.text ?? self.userWords
        guard let began = command?.began ?? userBegan, Date().timeIntervalSince(began) < 90, !userWords.isEmpty else {
            return "尚未收到本轮完整语音，未执行。请用户再说一次。"
        }
        let words = VoiceRules.clean(userWords)
        if VoiceRules.narrationOnly(words) { return "已停止播报，任务继续。" }
        if ["嗯","好","好的","行","可以","对","是","是的","没问题","就这样"].contains(words) && (name != "answer_request" || tickets.count != 1) {
            return "答复不明确，没有操作。请问清任务编号和动作。"
        }
        func consume() {
            if let command { command.consumed = true }
            if command == nil || command?.text == self.userWords {
                retry = VoiceRetry()
                consumed.insert(name)
                dispatch = DispatchConversation()
            }
        }
        guard !(command?.consumed ?? !consumed.isEmpty) else { return "这轮已处理一项操作。请用户单独说出下一项指令。" }
        if name == "start_job" || name == "send_message" {
            guard userWords == self.userWords else { return "转写已更新，我没用上一句的内容操作。" }
            guard !MossTranscript.hasGap(userWords) else { return clarification ?? "我有几个字没听清，能补一下吗？" }
            guard !dispatch.targetChanged else { return "我听到了不同的助手名字。你想交给哪位？" }
            guard !dispatch.lostRecipient else { return "两次转写的任务内容不一致。请再说一次要交给谁做什么。" }
            guard !sources.revoked else { return "我没有继续派单。请确认本轮的收件人和要求。" }
        }
        if name == "start_job" {
            // The transcript grounds the operation, never the outgoing text.
            // MOSS resolves references and renders the instructions for the
            // receiving agent, including on the confirmation turn.
            let rendered = VoiceSources.summary(text("task")).trimmingCharacters(in:.whitespacesAndNewlines)
            guard let e = Engine(rawValue:text("agent").lowercased()), !rendered.isEmpty,
                  !MossTranscript.hasGap(rendered) else { return "请确定 Agent 和任务。" }
            let original = retry.prompt(for:e)
            let task: String
            let ident: String
            if original == nil {
                if Engine.allCases.contains(where: { words == "确认派给" + VoiceRules.clean($0.name) }) {
                    return "没有对应的待重试任务。"
                }
                let body = DispatchIntent.deduplicationKey(userWords, for:e)
                guard !body.isEmpty else { return "你想让 \(e.name) 做什么？" }
                // A bare read-only query cannot authorize a draft retry either.
                if VoiceRules.statusOrControl(body,wholeUtterance:true),
                   args["retry_job"] != nil || !words.contains(VoiceRules.clean(rendered)) {
                    return "我可以先查询进度，这次没有启动新任务。"
                }
            }
            if args["retry_job"] != nil {
                // Only replay the unmodified message from a known failed
                // preflight. Never take a task ID or a target from history.
                guard original == nil, dispatch.restoredRecipient == nil,
                      let order = desktopOrders[e], order.blocked,
                      text("retry_job") == String(order.job), turnDrafts.contains(order.job),
                      let previous = jobs.first(where: { $0.id == order.job && $0.engine == e && $0.phase == .failed }),
                      turnJobs.contains(previous.id), currentLaunch.contains(previous.id),
                      !tickets.contains(where:{ $0.job == previous.id }) else {
                    return "没有对应的未发送草稿任务，未重发。请核对任务编号、助手和送达状态。"
                }
                let address = VoiceSources.destination(words)
                let spoken = VoiceRules.Address(words)
                guard address.matches(previous), spoken.matches(previous), spoken.requests.isEmpty,
                      sources.hasRecipient(e,quoted:text("address"),mentioned:true),
                      address.explicit || spoken.jobs == [previous.id] || lastVoiceJob == previous.id else {
                    return "你指的是哪一项任务？"
                }
                task = order.body
                ident = order.key
            } else {
                task = rendered
                ident = e.rawValue + "/" + DispatchIntent.deduplicationKey(original ?? userWords, for:e)
            }
            if original == nil && args["retry_job"] == nil {
                // Only a *new* external process needs a user-sourced recipient.
                // Existing jobs are addressed by the ID chosen by MOSS below.
                let names = VoiceSources.destination(words).agents
                let recentRecipient = jobs.contains { turnJobs.contains($0.id) && $0.engine == e && canSend($0) }
                guard names.isEmpty || names.contains(e),
                      sources.hasRecipient(e,quoted:text("address"),mentioned:recentRecipient,restored:dispatch.restoredRecipient)
                else { return "你想把这件事交给哪位助手？" }
            }
            if let objection = HandoffCheck.objection(source:original ?? userWords,body:task) { return objection }
            if let date = recent[ident], Date().timeIntervalSince(date) < 20 { return "刚派过这项任务，未重复提交。" }
            consume()
            return start(e,text:task,fromVoice:true,voiceKey:ident)
        }
        guard let j = job else { return "没有这个任务，请先查状态。" }
        if name == "answer_request" {
            guard let t = tickets.first(where:{ String($0.number) == text("request") && $0.job == j.id }) else { return "该请求与当前任务不匹配，未处理。" }
            let val = text("value")
            if let refusal = VoiceRules.authorize(t,job:j,value:val,utterance:userWords,began:began,
                many:tickets.filter({ !$0.submitted }).count > 1, siblings:pending(j.id).count > 1) {
                if t.played == nil || Date().timeIntervalSince(t.played ?? .distantPast)>120 { repeatTicket(t) }
                return refusal
            }
            if t.request.kind == .question {
                let body = VoiceRules.clean(val)
                guard !body.isEmpty, words.hasSuffix(body), !["嗯","好","好的","行","可以","对","是"].contains(words),
                      !["不要","别","不选","不是","禁止"].contains(where: { words.dropLast(body.count).contains($0) })
                else { return "回答与原话不一致。请直接说具体答案或选项原文。" }
            }
            consume()
            return answer(t,val)
        }
        if name == "send_message" {
            // MOSS resolves the reference to a concrete job, including finished
            // conversations. Never infer a recipient from the active process list.
            if j.engine.desktop, turnJobs.contains(j.id), j.phase == .failed {
                return j.name+" 上次失败。"+snippet(j.latest,110)+" 这次没有重发。用户明确要求重试时，先核对原窗口是否已经送达。"
            }
            guard turnJobs.contains(j.id), canSend(j) else { return "这项任务的会话已断开，无法继续。" }
            let update = VoiceSources.summary(text("message")).trimmingCharacters(in:.whitespacesAndNewlines)
            guard !update.isEmpty, !MossTranscript.hasGap(update) else { return "我没有收到补充内容。" }
            guard !tickets.contains(where:{ $0.job == j.id }) else { return "这项任务还有个问题需要先处理。" }
            let address = VoiceSources.destination(words)
            guard address.matches(j), address.requests.isEmpty,
                  dispatch.restoredRecipient == nil || dispatch.restoredRecipient == j.engine else { return "你指的是哪一项任务？" }
            // A manually launched task outside the conversation needs a
            // destination or a literal user message before a first write.
            guard lastVoiceJob != nil || address.explicit || words.contains(VoiceRules.clean(update)) else {
                return "你是想补充到\(j.name)吗？"
            }
            if let objection = HandoffCheck.objection(source:userWords,body:update) { return objection }
            let key = "reply/\(j.id)/" + VoiceRules.clean(update)
            if let date = recent[key], Date().timeIntervalSince(date) < 3 {
                return "刚派过这条补充，未重复提交。"
            }
            consume()
            return send(j.id,update,fromVoice:true,voiceKey:key)
        }
        if name == "cancel_job" {
            let address = VoiceRules.Address(words)
            let candidates = jobs.filter { $0.phase.live && address.matches($0) }
            guard address.matches(j), address.requests.isEmpty, candidates.count == 1 else {
                return "你要停止几号任务？"
            }
            guard address.explicit, VoiceRules.cancellation(words) else {
                return "不会停止任务。若要取消，请说停止几号任务。"
            }
            consume()
            return stop(j.id)
        }
        return "这个动作暂不支持。"
    }
}
