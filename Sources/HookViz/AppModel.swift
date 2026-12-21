import SwiftUI
import ServiceManagement
import UserNotifications
import HookCore

@MainActor final class AppModel: ObservableObject {
    @Published var snapshot = Snapshot(state: AppState(), events: [], backups: [])
    @Published var page = "总览"
    @Published var query = ""
    @Published var showClaudeCompatibility = false
    @Published var busy = false
    @Published var connected = false
    @Published var error: String?
    @Published var connectionError: String?
    @Published var notificationStatus = "未查询"
    @Published var serviceStatus = "未注册"
    @Published var focusHookID: String?
    let demo = CommandLine.arguments.contains("--demo")
    let service = SMAppService.agent(plistName: "dev.hookviz.agent.plist")
    private var timer: Timer?
    private var refreshing = false
    private var starting = false
    private var autoReregistered = false
    init() {
        if demo { loadDemo(); connected = true; serviceStatus = "界面预览"; notificationStatus = "预览" }
        else {
            refreshService()
            // requestAuthorization only presents a prompt while permission is undetermined.
            // Calling this on every launch also covers permissions reset in System Settings.
            notifications(request: true)
            start(automatic: true)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }
    func refreshService() {
        switch service.status {
        case .enabled: serviceStatus = "已注册"
        case .requiresApproval: serviceStatus = "等待系统批准"
        case .notFound: serviceStatus = "后台组件未找到"
        case .notRegistered: serviceStatus = "未注册"
        @unknown default: serviceStatus = "未知"
        }
    }
    // An older, already running agent can answer snapshots but lack new actions.
    private func acceptAgent(_ value: Snapshot) -> Bool {
        guard !starting else { return false }
        if value.needsAgentUpdate {
            connected = false
            if !autoReregistered && service.status == .enabled {
                autoReregistered = true
                reregisterAndConnect(automatic: true)
            } else {
                connectionError = "后台仍为 \(value.agentVersion)，需要 \(Snapshot.currentAgentVersion) 或更高版本。请点击“启用后台服务”重新注册。"
            }
            return false
        }
        snapshot = value
        connected = true
        connectionError = nil
        return true
    }
    func refresh() {
        guard !demo && !busy && !refreshing else { return }
        refreshService()
        guard service.status == .enabled else { connected = false; return }
        refreshing = true
        AgentClient().send(Request("snapshot")) { result in Task { @MainActor in
            self.refreshing = false
            switch result {
            case .success(let value):
                if self.acceptAgent(value) { self.connectionError = value.error }
            case .failure(let error): self.connected = false; self.connectionError = error.localizedDescription
            }
        } }
    }
    func send(_ request: Request, completion: (() -> Void)? = nil) {
        guard !demo else { error = "这是只读界面预览。请正常打开 App 以管理真实配置。"; return }
        guard !busy else { return }
        busy = true
        AgentClient().send(request) { result in Task { @MainActor in
            self.busy = false
            switch result {
            case .success(let value):
                guard self.acceptAgent(value) else { return }
                self.error = value.error
                if value.error == nil { completion?() }
            case .failure(let failure): self.connected = false; self.error = failure.localizedDescription
            }
        } }
    }
    func start(automatic: Bool = false) {
        guard !demo && !starting else { return }
        if !automatic && service.status == .enabled && !connected {
            reregisterAndConnect(automatic: false)
            return
        }
        do {
            if service.status != .enabled { try service.register() }
            refreshService()
            if service.status == .requiresApproval && !automatic { SMAppService.openSystemSettingsLoginItems() }
            requestAgentNotificationPermission(attempt: 0, automatic: automatic)
        } catch { self.error = error.localizedDescription }
    }
    private func reregisterAndConnect(automatic: Bool) {
        guard !starting else { return }
        starting = true
        connected = false
        busy = true
        connectionError = nil
        Task { @MainActor in
            defer { self.starting = false; self.busy = false }
            do {
                try await self.service.unregister()
                // Give launchd / backgroundtaskmanagementd time to tear down an invalidated ad-hoc entry.
                try? await Task.sleep(for: .seconds(1.5))
                try self.service.register()
                self.refreshService()
                if self.service.status == .requiresApproval && !automatic { SMAppService.openSystemSettingsLoginItems() }
                self.requestAgentNotificationPermission(attempt: 0, automatic: automatic)
            } catch {
                self.refreshService()
                self.error = error.localizedDescription
            }
        }
    }
    private func requestAgentNotificationPermission(attempt: Int, automatic: Bool = false) {
        guard service.status == .enabled else { refreshService(); return }
        AgentClient().send(Request("requestNotificationPermission")) { result in Task { @MainActor in
            switch result {
            case .success(let value):
                guard self.acceptAgent(value) else { return }
                self.notifications()
            case .failure(let failure):
                if automatic && attempt == 3 && !self.autoReregistered && self.service.status == .enabled {
                    self.autoReregistered = true
                    self.reregisterAndConnect(automatic: true)
                    return
                }
                guard attempt < 10 else {
                    self.connected = false
                    self.connectionError = failure.localizedDescription
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.requestAgentNotificationPermission(attempt: attempt + 1, automatic: automatic)
                }
            }
        } }
    }
    func stop() {
        send(Request("stopProtection")) {
            do { try self.service.unregister(); self.connected = false; self.refreshService() }
            catch { self.error = error.localizedDescription }
        }
    }
    func notifications(request: Bool = false) {
        guard !demo else { return }
        let center = UNUserNotificationCenter.current()
        if request {
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, error in Task { @MainActor in
                if let error { self.error = error.localizedDescription }
                if self.connected { self.requestAgentNotificationPermission(attempt: 0) }
                self.notifications()
            } }
        }
        center.getNotificationSettings { settings in Task { @MainActor in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                self.notificationStatus = self.snapshot.state.notificationError == nil ? "已允许" : "前台已允许，后台待授权"
            case .denied: self.notificationStatus = "已拒绝"
            case .notDetermined: self.notificationStatus = "尚未授权"
            @unknown default: self.notificationStatus = "未知"
            }
        } }
    }
    func chooseProject() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.prompt = "添加项目"
        if panel.runModal() == .OK, let url = panel.url { send(Request("addProject", text: url.path)) }
    }
    var pending: [Hook] { snapshot.state.hooks.filter { $0.status == .pending } }
    var visible: [Hook] {
        snapshot.state.hooks.filter { hook in
            guard hook.status != .removed else { return false }
            if page == "待审核" && hook.status != .pending { return false }
            if let product = Product(rawValue: page), !sources(for: product, includeCompatible: showClaudeCompatibility).contains(where: { $0.id == hook.sourceID }) { return false }
            return query.isEmpty || [hook.event, hook.command, hook.matcher, source(hook.sourceID)?.path ?? ""].joined(separator: " ").localizedCaseInsensitiveContains(query)
        }
    }
    func source(_ id: String) -> Source? { snapshot.state.sources.first { $0.id == id } }
    func sources(for product: Product, includeCompatible: Bool = false) -> [Source] {
        snapshot.state.sources.filter { source in
            source.products.contains(product) && (product != .trae || includeCompatible || !source.products.contains(.claude))
        }
    }
    func loadDemo() {
        let a = Source(path: "/Users/demo/.codex/hooks.json", products: [.codex], scope: "全局")
        let b = Source(path: "/Users/demo/.trae-cn/hooks.json", products: [.trae], scope: "国内版 · 全局")
        let c = Source(path: "/Users/demo/Projects/studio/.claude/settings.json", products: [.claude, .trae], scope: "项目 · studio")
        snapshot.state.sources = [a,b,c]
        for i in snapshot.state.sources.indices { snapshot.state.sources[i].exists = true; snapshot.state.sources[i].reviewLocked = true }
        snapshot.state.sources[0].configLocked = true; snapshot.state.sources[0].actualLocked = true
        for (source,event,command,status) in [(a,"SessionStart","python3 ~/Scripts/load_context.py",HookStatus.enabled),(a,"PreToolUse","bash ~/Scripts/check_workspace.sh",.enabled),(b,"Stop","node ~/Scripts/check_quality.mjs",.pending),(c,"PostToolUse","python3 ./scripts/format_changed.py",.enabled),(c,"Notification","osascript ./scripts/notify.applescript",.disabled)] {
            var hook = Hook(sourceID: source.id, event: event, group: ["matcher": .string(event == "PreToolUse" ? "Bash" : "*")], handler: .object(["type": .string("command"), "command": .string(command)]))
            hook.status = status; hook.reason = status == .pending ? "关联脚本内容变化" : nil; snapshot.state.hooks.append(hook)
        }
        snapshot.executions = [1, 2, 2, 6, 9, 14, 21, 30, 52, 86, 120, 240, 480].enumerated().map { index, hours in
            HookExecution(
                date: Date().addingTimeInterval(-Double(hours) * 3600),
                app: index.isMultiple(of: 2) ? "Codex" : "Claude",
                event: index.isMultiple(of: 3) ? "SessionStart" : "PostToolUse",
                command: index.isMultiple(of: 2) ? "bash ~/Scripts/check_workspace.sh" : "python3 ./scripts/format_changed.py"
            )
        }
        snapshot.events = [
            AuditEvent(operationID: UUID().uuidString, date: Date().addingTimeInterval(-13 * 86400), action: "自动恢复文件级锁", sourceID: a.id, detail: "已重置为内置默认配置并重新锁定"),
            AuditEvent(operationID: UUID().uuidString, date: Date().addingTimeInterval(-7 * 86400), action: "resetRequirements", sourceID: a.id, detail: "操作完成"),
            AuditEvent(operationID: UUID().uuidString, date: Date().addingTimeInterval(-3 * 86400), action: "自动恢复文件级锁", sourceID: a.id, detail: "已重置为内置默认配置并重新锁定"),
            AuditEvent(operationID: UUID().uuidString, date: Date().addingTimeInterval(-86400), action: "自动恢复文件级锁", sourceID: a.id, detail: "已重置为内置默认配置并重新锁定"),
            AuditEvent(operationID: UUID().uuidString, action: "resetRequirements", sourceID: a.id, detail: "操作完成")
        ]
        snapshot.state.lastScan = Date()
    }
}
