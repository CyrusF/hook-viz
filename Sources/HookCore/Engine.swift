import Foundation
import Darwin
import OSLog

/// All methods are called on the agent's single serial queue.
public final class Engine {
    public private(set) var state: AppState
    public let store: Store
    public let home: URL
    private let discoverEnabled: Bool
    public var onPending: ((String, String) -> Void)?
    public var onFault: ((String, String) -> Void)?
    public var onNotice: ((String, String, String) -> Void)?
    private var lastFailedBackup = [String: String]()
    private var notifiedPending = Set<String>()
    private let log = Logger(subsystem: "dev.hookviz", category: "core")
    public init(root: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser, discover: Bool = true) throws {
        self.home = home; discoverEnabled = discover; store = try Store(root: root); state = try store.load()
        try recover()
        if discover {
            for source in Discovery.globals(home: home) + Discovery.systemSources() + Discovery.readOnlySources(home: home) { add(source) }
            state.clients = Discovery.clients()
            try store.save(state)
        }
        try store.prune()
    }
    public func add(_ source: Source) {
        if let i = state.sources.firstIndex(where: { $0.id == source.id }) {
            state.sources[i].products = Array(Set(state.sources[i].products + source.products)).sorted { $0.rawValue < $1.rawValue }
            if state.sources[i].readOnly && !source.readOnly {
                state.sources[i].readOnly = false
                state.sources[i].scope = source.scope
                state.sources[i].requiresAdmin = source.requiresAdmin
                for h in state.hooks.indices where state.hooks[h].sourceID == source.id && state.hooks[h].status == .observed {
                    state.hooks[h].status = .enabled
                }
            }
            state.sources[i].watching = true
        } else { state.sources.append(source) }
    }
    private func audit(_ action: String, _ detail: String, source: String? = nil, operation: String = UUID().uuidString) throws {
        try store.event(AuditEvent(operationID: operation, action: action, sourceID: source, detail: detail))
        log.info("operation_id=\(operation, privacy: .public) action=\(action, privacy: .public) source=\(source ?? "-", privacy: .public)")
    }
    private func index(_ id: String?) throws -> Int {
        guard let i = state.sources.firstIndex(where: { $0.id == id }) else { throw HookError("配置来源不存在") }; return i
    }
    private func hookIndex(_ id: String?) throws -> Int {
        guard let i = state.hooks.firstIndex(where: { $0.id == id }) else { throw HookError("Hook 不存在") }; return i
    }
    private func writable(_ source: Source) throws {
        guard !source.readOnly else { throw HookError("该来源仅支持查看") }
        guard source.watching else { throw HookError("该来源已停止监测，请重新添加项目或配置来源后再操作") }
        if source.exists, source.actualLocked, !source.ownsLock { throw HookError("文件在接管前已被锁定；本工具不会解除用户原有锁") }
    }
    private func document(_ source: Source) throws -> (Configuration, Data?) {
        let bytes = try FileAccess.read(source.path)
        return (try Configuration(data: bytes ?? Configuration.empty(format: source.format, trae: source.products == [.trae]), format: source.format, sourceID: source.id), bytes)
    }
    public func scan() throws {
        for id in state.sources.filter(\.watching).map(\.id) {
            let i = try index(id)
            do { try applyAutomaticFileLock(i); try scanSource(i) }
            catch {
                let message = error.localizedDescription
                if state.sources[i].error != message {
                    try audit("监测失败", message, source: id); onFault?(id, message)
                }
                state.sources[i].error = message
            }
        }
        state.lastScan = Date(); try store.save(state)
    }
    private func applyAutomaticFileLock(_ i: Int) throws {
        let source = state.sources[i]
        guard state.autoFileLockEnabled, !source.configLocked, source.autoLockHandled != true, !source.readOnly, source.watching else { return }
        if source.needsAdmin || source.isSystemRequirements || FileAccess.requiresAdmin(source.path) {
            state.sources[i].requiresAdmin = true
            state.sources[i].autoLockHandled = true
            try store.save(state)
            return
        }
        if FileManager.default.fileExists(atPath: source.path),
           try FileAccess.flags(source.path) & FileAccess.immutableMask != 0, !source.ownsLock {
            state.sources[i].autoLockHandled = true; try store.save(state); return
        }
        try configureLock(i, enabled: true)
        try audit("默认文件级锁", "已锁定配置，缺失文件使用初始配置创建", source: source.id)
        try store.save(state)
    }
    private func notifyPending(_ id: String) {
        guard notifiedPending.insert(id).inserted, let hook = state.hooks.first(where: { $0.id == id }) else { return }
        guard let source = state.sources.first(where: { $0.id == hook.sourceID }) else { return }
        let event = hook.event.lowercased().hasPrefix("pre") ? "Pre Hook" : hook.event.lowercased().hasPrefix("post") ? "Post Hook" : hook.event + " Hook"
        onPending?(id, "\(source.clientName) 正在尝试新增\(event)：\(hook.command)\n\(source.path)\n未批准，保持禁用。")
    }
    public func recordNotificationFailure(_ message: String?) throws {
        if state.notificationError != message {
            state.notificationError = message
            if let message { try audit("系统通知失败", message) }
            try store.save(state)
        }
    }
    private func scanSource(_ i: Int) throws {
        var source = state.sources[i]
        let bytes = try FileAccess.read(source.path)
        source.exists = bytes != nil
        let systemParent = source.isSystemRequirements
        source.requiresAdmin = systemParent || FileAccess.requiresAdmin(source.path)
        if source.exists {
            if source.ownsLock && systemParent {
                source.actualLocked = try FileAccess.isLocked(source.path, lockSystemAndParent: true)
            } else {
                let flags = try FileAccess.flags(source.path)
                source.actualLocked = (flags & (systemParent ? FileAccess.immutableMask : UInt32(UF_IMMUTABLE))) != 0
            }
        } else {
            source.actualLocked = false
        }
        state.sources[i] = source
        if source.configLocked && source.ownsLock && !source.readOnly {
            if systemParent {
                if source.daemonEnrolled != true {
                    let status = source.actualLocked ? "文件已锁定，自动恢复尚未授权。" : "文件级锁已失效或文件缺失。"
                    throw HookError(status + "请选择「文件级锁 && 自动恢复」完成管理员授权。")
                }
                if !source.actualLocked || bytes == nil || bytes.map(Codec.hash) != source.lastHash {
                    try repairLock(i, before: bytes)
                    return
                }
            } else if !source.actualLocked {
                throw HookError("文件级锁已失效或文件缺失，请检查文件后重新开启文件级锁")
            }
        }
        guard let bytes else {
            for h in state.hooks.indices where state.hooks[h].sourceID == source.id && state.hooks[h].status == .enabled {
                state.hooks[h].status = .removed
                try audit("外部删除", "配置文件已删除", source: source.id)
            }
            state.sources[i].lastHash = nil; state.sources[i].error = nil; return
        }
        if source.lastHash == Codec.hash(bytes), source.error == nil {
            let monitored = state.hooks.filter { $0.sourceID == source.id && $0.status == .enabled }
            let scriptsChanged = try source.reviewLocked && monitored.contains { hook in try ScriptMonitor.hashes(Array(hook.scripts.keys)) != hook.scripts }
            if !scriptsChanged { return }
        }
        let doc = try Configuration(data: bytes, format: source.format, sourceID: source.id)
        let disk = try doc.entries()
        var unmatched = state.hooks.indices.filter { state.hooks[$0].sourceID == source.id && state.hooks[$0].status != .removed }
        // Prefer active entries when duplicate definitions also have disabled copies.
        unmatched.sort { state.hooks[$0].status == .enabled && state.hooks[$1].status != .enabled }
        var remove = Set<Int>(), pending: [String] = []
        let operation = UUID().uuidString
        for (position, candidate) in disk.enumerated() {
            let existing = unmatched.first { state.hooks[$0].signature == candidate.signature }
            let h: Int
            if let existing { h = existing; unmatched.removeAll { $0 == existing } }
            else {
                var hook = candidate
                hook.scripts = try ScriptMonitor.hashes(ScriptMonitor.paths(command: hook.command, source: source, home: home))
                if source.readOnly { hook.status = .observed }
                else if source.reviewLocked {
                    hook.status = .pending; hook.reason = "外部新增或定义变更"
                    let prior = state.hooks.filter { old in old.sourceID == source.id && old.event == hook.event && old.matcher == hook.matcher && old.status == .enabled && !disk.contains(where: { $0.signature == old.signature }) }
                    if prior.count == 1 { hook.previous = prior[0].handler }
                    pending.append(hook.id)
                }
                state.hooks.append(hook); h = state.hooks.count - 1
                try audit(source.reviewLocked ? "发现待审核项" : "发现 Hook", hook.event + " · " + hook.matcher, source: source.id, operation: operation)
            }
            if !source.readOnly {
                let current = try ScriptMonitor.hashes(Array(state.hooks[h].scripts.keys))
                if source.reviewLocked && state.hooks[h].status == .enabled && current != state.hooks[h].scripts {
                    state.hooks[h].status = .pending; state.hooks[h].reason = "关联脚本内容变化"
                    state.hooks[h].scriptChanges = current; pending.append(state.hooks[h].id)
                }
                if state.hooks[h].status == .pending || (source.reviewLocked && state.hooks[h].status == .disabled) { remove.insert(position) }
                else if state.hooks[h].status == .disabled { state.hooks[h].status = .enabled }
                if !source.reviewLocked && state.hooks[h].status == .enabled { state.hooks[h].scripts = current }
            }
        }
        for h in unmatched where state.hooks[h].status == .enabled || state.hooks[h].status == .observed {
            state.hooks[h].status = .removed
            try audit("外部删除", state.hooks[h].event + " · " + state.hooks[h].matcher, source: source.id, operation: operation)
        }
        if !remove.isEmpty {
            try writable(source); try doc.remove(indices: remove)
            try write(sourceIndex: i, before: bytes, after: doc.serialized(), operation: operation)
        } else { state.sources[i].lastHash = Codec.hash(bytes) }
        state.sources[i].error = nil
        try store.save(state)
        for id in pending { notifyPending(id) }
    }
    private func disableRequirementsHooks(_ id: String) {
        for h in state.hooks.indices where state.hooks[h].sourceID == id && [.enabled, .pending].contains(state.hooks[h].status) {
            state.hooks[h].status = .disabled
            state.hooks[h].reason = nil
        }
    }

    private func repairLock(_ i: Int, before: Data?) throws {
        let source = state.sources[i]
        guard source.isSystemRequirements && source.daemonEnrolled == true else {
            throw HookError("该文件不支持自动恢复")
        }
        let after = Data(Discovery.codexRequirementsDefaultContent.utf8)
        let operation = UUID().uuidString
        let previous = state
        do {
            disableRequirementsHooks(source.id)
            state.sources[i].error = nil
            try write(sourceIndex: i, before: before, after: after, operation: operation, repairing: true)
        } catch {
            state = previous
            throw error
        }
        let detail = "已重置为内置默认配置并重新锁定"
        try audit("自动恢复文件级锁", detail, source: source.id, operation: operation)
        onNotice?("source:" + source.id, "Hook Viz · 文件级锁已恢复", source.path + "\n" + detail)
    }

    private func write(sourceIndex i: Int, before: Data?, after: Data, operation: String, allowPrivileged: Bool = false, repairing: Bool = false) throws {
        let source = state.sources[i]
        let systemParent = source.isSystemRequirements
        let lockMask = systemParent ? FileAccess.immutableMask : UInt32(UF_IMMUTABLE)
        try writable(source)
        guard try FileAccess.read(source.path) == before else { throw HookError("配置在操作期间发生变化，请刷新后重试") }
        if systemParent && source.configLocked && source.daemonEnrolled == true && !repairing && source.lastHash != before.map(Codec.hash) {
            throw HookError("文件已被外部修改，等待自动恢复后请重试")
        }
        let flags = before == nil ? UInt32(0) : try FileAccess.flags(source.path)
        if flags & lockMask != 0 && !source.ownsLock { throw HookError("文件新增了不属于本工具的锁，已中止写入") }
        var journal = WriteJournal(id: operation, sourceID: source.id, path: source.path, before: before, after: after, originalFlags: flags, relock: source.configLocked, stage: repairing ? "repair" : "prepared")
        if let before, !repairing || (before != after && lastFailedBackup[source.id] != Codec.hash(before)) {
            try store.backup(Backup(operationID: operation, sourceID: source.id, data: before))
            if repairing { lastFailedBackup[source.id] = Codec.hash(before) }
        }
        try store.journal(journal)
        do {
            if source.needsAdmin || FileAccess.requiresAdmin(source.path) || systemParent {
                if repairing {
                    try DaemonLauncher.repair(source, before: before, operation: operation)
                } else {
                    guard allowPrivileged else { throw HookError("系统级配置需要管理员权限才能写入") }
                    try FileAccess.writePrivileged(
                        source.path,
                        data: after,
                        unlockFirst: (flags & lockMask) != 0,
                        lockAfter: source.configLocked,
                        createOnly: before == nil,
                        lockSystemAndParent: systemParent,
                        enrollment: systemParent && source.configLocked && source.daemonEnrolled != true ? source : nil
                    )
                    journal.stage = "written"; try store.journal(journal)
                    if systemParent && source.configLocked { state.sources[i].daemonEnrolled = true }
                }
                guard try FileAccess.read(source.path) == after else { throw HookError("写后校验失败") }
                let actualLocked = try FileAccess.isLocked(source.path, lockSystemAndParent: systemParent)
                if source.configLocked && !actualLocked { throw HookError("写后文件锁校验失败") }
                state.sources[i].actualLocked = actualLocked
                state.sources[i].requiresAdmin = true
            } else {
                if flags & UInt32(UF_IMMUTABLE) != 0 { try FileAccess.setFlags(source.path, flags & ~UInt32(UF_IMMUTABLE)) }
                journal.stage = "unlocked"; try store.journal(journal)
                guard try FileAccess.read(source.path) == before else { throw HookError("解锁后检测到并发修改，已中止写入") }
                if before == nil && source.configLocked { try FileAccess.createLocked(source.path, data: after) }
                else { try FileAccess.replace(source.path, data: after) }
                journal.stage = "written"; try store.journal(journal)
                guard try FileAccess.read(source.path) == after else { throw HookError("写后校验失败") }
                let targetFlags = source.configLocked ? flags | UInt32(UF_IMMUTABLE) : flags
                try FileAccess.setFlags(source.path, targetFlags)
                state.sources[i].actualLocked = targetFlags & UInt32(UF_IMMUTABLE) != 0
            }
            state.sources[i].lastHash = Codec.hash(after); state.sources[i].exists = true
            try audit("配置写入", "已校验写入并恢复文件标志", source: source.id, operation: operation)
            try store.save(state, finishing: operation)
            lastFailedBackup[source.id] = nil
            if !repairing && source.configLocked && before != nil {
                let file = URL(fileURLWithPath: source.path).lastPathComponent
                onNotice?("source:" + source.id, "Hook Viz 正在修改 \(file) 文件", source.clientName + " · " + source.path + "\n已完成修改并重新锁定。")
            }
        } catch {
            let primary = error.localizedDescription
            do { try recoverOne(journal) }
            catch { throw HookError(primary + "；恢复失败：" + error.localizedDescription) }
            state = try store.load()
            throw HookError(primary)
        }
    }
    private func recoverOne(_ journal: WriteJournal) throws {
        // A repair must never roll the file back to the rejected external bytes.
        // Keep the persisted lock intent so the next scan can retry or finish it.
        if journal.stage == "repair" {
            try store.deleteJournal(journal.id)
            return
        }
        let current = try FileAccess.read(journal.path)
        // Never overwrite an unrelated external edit encountered during recovery.
        if current != journal.before && current != journal.after {
            if journal.relock, current != nil { try FileAccess.setFlags(journal.path, try FileAccess.flags(journal.path) | UInt32(UF_IMMUTABLE)) }
            throw HookError("中断写入与当前文件冲突，已保留事务与备份：" + journal.path)
        }
        if current != journal.before {
            if current != nil { try FileAccess.setFlags(journal.path, try FileAccess.flags(journal.path) & ~UInt32(UF_IMMUTABLE)) }
            if let before = journal.before { try FileAccess.replace(journal.path, data: before) }
            else if current != nil { try FileManager.default.removeItem(atPath: journal.path) }
        }
        if journal.before != nil, try FileAccess.flags(journal.path) != journal.originalFlags {
            try FileAccess.setFlags(journal.path, journal.originalFlags)
        }
        try audit("中断恢复", "已恢复操作前配置及文件标志", source: journal.sourceID, operation: journal.id)
        try store.deleteJournal(journal.id)
    }
    public func recover() throws {
        for journal in try store.journals() { try recoverOne(journal) }
    }
    public func snapshot(error: String? = nil) throws -> Snapshot { Snapshot(state: state, events: try store.events(), executions: try store.executions(), backups: try store.backups(), error: error) }

    public func perform(_ request: Request) throws -> Snapshot {
        let operation = UUID().uuidString
        let previousPending = Set(state.hooks.filter { $0.status == .pending }.map(\.id))
        do {
            switch request.action {
            case "snapshot": break
            case "autoFileLock":
                state.autoFileLock = request.enabled == true
                try store.save(state); try scan()
            case "reportBlockedWrite":
                guard let path = request.text else { throw HookError("缺少写入失败的文件路径") }
                let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
                guard let source = state.sources.first(where: { $0.path == canonical && $0.watching }),
                      try FileAccess.flags(source.path) & UInt32(UF_IMMUTABLE) != 0 else { throw HookError("该文件不在已锁定的监测范围内") }
                try audit("工具报告写入被拒绝", "外部工具主动报告失败，当前文件仍处于锁定状态", source: source.id, operation: operation)
                onNotice?("source:" + source.id, "文件级锁 · 工具报告写入被拒绝", source.path + "\n测试工具报告修改失败；文件级锁仍有效。")
            case "reportExecution":
                guard let text = request.text,
                      let data = text.data(using: .utf8),
                      let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let app = payload["app"] as? String,
                      let event = payload["event"] as? String,
                      let command = payload["command"] as? String else { throw HookError("执行记录格式无效") }
                let sourceID = payload["sourceID"] as? String
                try store.execution(HookExecution(app: app, event: event, command: command, sourceID: sourceID))
                try audit("Hook 执行", app + " · " + event + " · " + command, source: sourceID, operation: operation)
            case "testNotification": onNotice?("settings", "Hook Viz · 通知测试", "后台通知已送达。文件级锁事件与待审核提醒使用此通知渠道。")
            case "scan":
                if discoverEnabled {
                    for source in Discovery.globals(home: home) + Discovery.systemSources() + Discovery.readOnlySources(home: home) { add(source) }
                    state.clients = Discovery.clients()
                }
                try scan()
            case "addProject":
                guard let path = request.text else { throw HookError("请选择项目目录") }
                let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
                if !state.projects.contains(root) { state.projects.append(root) }
                for source in Discovery.project(root) { add(source) }; try store.save(state); try scan()
            case "addSource":
                guard let path = request.text, let product = request.product else { throw HookError("请选择产品和配置文件") }
                add(Source(path: path, products: [product], scope: "自定义")); try store.save(state); try scan()
            case "removeProject":
                guard let path = request.text else { throw HookError("项目路径为空") }
                let ids = Set(Discovery.project(path).map(\.id))
                for i in state.sources.indices where ids.contains(state.sources[i].id) { try unlock(i); state.sources[i].reviewLocked = false; state.sources[i].watching = false }
                for h in state.hooks.indices where ids.contains(state.hooks[h].sourceID) && state.hooks[h].status == .enabled { state.hooks[h].status = .removed }
                state.projects.removeAll { $0 == path }
            case "configLock": try configureLock(try index(request.id), enabled: request.enabled == true, allowPrivileged: true)
            case "protectionMode":
                let i = try index(request.id)
                switch request.mode {
                case "off":
                    try unlock(i); state.sources[i].reviewLocked = false
                case "review":
                    try writable(state.sources[i])
                    if FileAccess.requiresAdmin(state.sources[i].path) {
                        throw HookError("系统级配置需要管理员权限写入，不支持后台仅hook锁；请使用“文件级锁”")
                    }
                    try scan()
                    guard state.sources[i].error == nil else { throw HookError(state.sources[i].error!) }
                    if let expected = request.text, expected != (state.sources[i].lastHash ?? "missing") {
                        throw HookError("配置在基线确认期间发生变化，请刷新并重新检查当前 Hooks")
                    }
                    if state.sources[i].configLocked { try unlock(i) }
                    state.sources[i].reviewLocked = true
                    for h in state.hooks.indices where state.hooks[h].sourceID == request.id && state.hooks[h].status == .enabled {
                        state.hooks[h].scripts = try ScriptMonitor.hashes(Array(state.hooks[h].scripts.keys))
                    }
                case "file":
                    state.sources[i].reviewLocked = false
                    try configureLock(i, enabled: true, allowPrivileged: true)
                default: throw HookError("未知保护模式")
                }
            case "reviewLock":
                let i = try index(request.id); try writable(state.sources[i])
                if request.enabled == true && FileAccess.requiresAdmin(state.sources[i].path) {
                    throw HookError("系统级配置需要管理员权限写入，不支持后台仅hook锁；请使用“文件级锁”")
                }
                try scan()
                guard state.sources[i].error == nil else { throw HookError(state.sources[i].error!) }
                if request.enabled == true, let expected = request.text, expected != (state.sources[i].lastHash ?? "missing") {
                    throw HookError("配置在基线确认期间发生变化，请刷新并重新检查当前 Hooks")
                }
                state.sources[i].reviewLocked = request.enabled == true
                if request.enabled == true {
                    for h in state.hooks.indices where state.hooks[h].sourceID == request.id && state.hooks[h].status == .enabled {
                        state.hooks[h].scripts = try ScriptMonitor.hashes(Array(state.hooks[h].scripts.keys))
                    }
                }
            case "import":
                let i = try index(request.id); try writable(state.sources[i])
                guard let text = request.text else { throw HookError("导入内容为空") }
                let doc = try Configuration(data: Data(text.utf8), format: text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ? "json" : "toml", sourceID: state.sources[i].id)
                let hooks = try doc.entries(); guard !hooks.isEmpty else { throw HookError("导入内容没有 hooks") }
                for var hook in hooks {
                    hook.status = .pending; hook.reason = "App 内导入，尚未写入配置"
                    hook.scripts = try ScriptMonitor.hashes(ScriptMonitor.paths(command: hook.command, source: state.sources[i], home: home)); state.hooks.append(hook)
                }
            case "approve", "enable": try enable(try hookIndex(request.id), operation: operation)
            case "disable", "reject": try disable(try hookIndex(request.id), operation: operation)
            case "associateScript":
                let h = try hookIndex(request.id), s = try index(state.hooks[h].sourceID); try writable(state.sources[s])
                guard let path = request.text, path.hasPrefix("/") else { throw HookError("请选择脚本的绝对路径") }
                let hash = try ScriptMonitor.hashes([path])[path]!
                state.hooks[h].scripts[path] = hash
                if state.sources[s].reviewLocked && state.hooks[h].status == .enabled {
                    try disable(h, operation: operation); state.hooks[h].status = .pending; state.hooks[h].reason = "新增关联脚本，请审核"
                }
            case "restore":
                guard let backup = try store.backups().first(where: { $0.id == request.id }) else { throw HookError("备份不存在") }
                let i = try index(backup.sourceID); try writable(state.sources[i])
                let before = try FileAccess.read(state.sources[i].path)
                if let expected = request.text, expected != (before.map(Codec.hash) ?? "missing") { throw HookError("当前文件在备份比较期间发生变化，请重新打开差异预览") }
                // Explicit restore is approved in the UI. Restored hooks remain quarantined until individually approved.
                let restored = try Configuration(data: backup.data, format: state.sources[i].format, sourceID: backup.sourceID)
                var staged = try restored.entries(); try restored.remove(indices: Set(staged.indices))
                for h in state.hooks.indices where state.hooks[h].sourceID == backup.sourceID && state.hooks[h].status == .enabled { state.hooks[h].status = .disabled }
                for n in staged.indices { staged[n].status = .pending; staged[n].reason = "从备份恢复，等待审核"; staged[n].scripts = try ScriptMonitor.hashes(ScriptMonitor.paths(command: staged[n].command, source: state.sources[i], home: home)) }
                state.hooks.append(contentsOf: staged)
                try write(sourceIndex: i, before: before, after: restored.serialized(), operation: operation, allowPrivileged: true)
            case "authorizeRepair": // Compatibility with the previous UI.
                let i = try index(request.id)
                guard state.sources[i].isSystemRequirements && state.sources[i].ownsLock && state.sources[i].configLocked else {
                    throw HookError("仅系统级 requirements.toml 支持自动恢复")
                }
                try configureLock(i, enabled: true, allowPrivileged: true)
            case "resetRequirements":
                let i = try index(request.id); try writable(state.sources[i])
                guard state.sources[i].isRequirements else {
                    throw HookError("仅支持重置 Codex requirements.toml 配置")
                }
                let before = try FileAccess.read(state.sources[i].path)
                let after = Data(Discovery.codexRequirementsDefaultContent.utf8)
                disableRequirementsHooks(state.sources[i].id)
                try write(sourceIndex: i, before: before, after: after, operation: operation, allowPrivileged: true)
                state.sources[i].error = nil
            case "stopProtection":
                state.autoFileLock = false
                for i in state.sources.indices { try unlock(i); state.sources[i].reviewLocked = false }
            default: throw HookError("未知操作：" + request.action)
            }
            try store.save(state)
            for hook in state.hooks where hook.status == .pending && !previousPending.contains(hook.id) { notifyPending(hook.id) }
            if request.action != "snapshot" && request.action != "scan" { try audit(request.action, "操作完成", source: request.id, operation: operation) }
            return try snapshot()
        } catch {
            try audit("操作失败", error.localizedDescription, source: request.id, operation: operation)
            // Preserve any state already committed by a completed file transaction.
            state = try store.load()
            return try snapshot(error: error.localizedDescription)
        }
    }
    private func configureLock(_ i: Int, enabled: Bool, allowPrivileged: Bool = false) throws {
        if !enabled { try unlock(i, allowPrivileged: allowPrivileged); return }
        guard !state.sources[i].readOnly && state.sources[i].watching else { throw HookError("只读或已停止监测的来源不能锁定") }
        let prior = state.sources[i]
        if prior.configLocked && prior.ownsLock {
            if prior.needsRepairSetup && allowPrivileged {
                try DaemonLauncher.authorize(prior, prompt: "Hook Viz 需要管理员权限以启用文件级锁 && 自动恢复：\(prior.path)")
                state.sources[i].daemonEnrolled = true
                try store.save(state)
            }
            try scanSource(i)
            return
        }
        let directory = URL(fileURLWithPath: prior.path).deletingLastPathComponent().path
        if prior.isSystemRequirements, FileManager.default.fileExists(atPath: directory),
           try FileAccess.flags(directory) & FileAccess.immutableMask != 0 {
            throw HookError("目录原本已锁定，不接管原有锁")
        }
        guard let bytes = try FileAccess.read(state.sources[i].path) else {
            state.sources[i].originalFlags = 0
            state.sources[i].ownsLock = true
            state.sources[i].configLocked = true
            state.sources[i].autoLockHandled = true
            try store.save(state)
            do {
                let empty = prior.isSystemRequirements ? Data(Discovery.codexRequirementsDefaultContent.utf8) : Configuration.empty(format: prior.format, trae: prior.products == [.trae])
                try write(sourceIndex: i, before: nil, after: empty, operation: UUID().uuidString, allowPrivileged: allowPrivileged)
            } catch {
                state.sources[i] = prior
                try? store.save(state)
                throw error
            }
            state.sources[i].error = nil
            let file = URL(fileURLWithPath: state.sources[i].path).lastPathComponent
            let message = prior.isSystemRequirements ? "已创建默认配置文件并锁定。" : "已创建空白配置文件并锁定。"
            onNotice?("source:" + prior.id, "Hook Viz 正在修改 \(file) 文件", prior.clientName + " · " + prior.path + "\n" + message)
            return
        }
        _ = try Configuration(data: bytes, format: state.sources[i].format, sourceID: state.sources[i].id)
        let systemParent = state.sources[i].isSystemRequirements
        let lockMask = systemParent ? FileAccess.immutableMask : UInt32(UF_IMMUTABLE)
        let flags = try FileAccess.flags(state.sources[i].path)
        if flags & FileAccess.immutableMask != 0 && !prior.ownsLock { throw HookError("文件原本已锁定，不接管原有锁") }
        state.sources[i].originalFlags = flags & ~lockMask
        if systemParent { state.sources[i].lastHash = Codec.hash(bytes) }
        state.sources[i].requiresAdmin = systemParent || FileAccess.requiresAdmin(prior.path)
        state.sources[i].ownsLock = true; state.sources[i].configLocked = true; state.sources[i].autoLockHandled = true
        // Persist ownership before changing the file flags.
        try store.save(state)
        do {
            if systemParent {
                guard allowPrivileged else { throw HookError("系统文件锁需要管理员授权") }
                try DaemonLauncher.lock(state.sources[i])
                state.sources[i].daemonEnrolled = true
            } else {
                try FileAccess.setImmutable(prior.path, locked: true, allowPrivileged: allowPrivileged)
            }
        } catch {
            state.sources[i] = prior
            try? store.save(state)
            throw error
        }
        state.sources[i].exists = true
        state.sources[i].actualLocked = true; state.sources[i].error = nil
        onNotice?("source:" + state.sources[i].id, "文件级锁 · 已开启", state.sources[i].path + "\n配置文件已锁定。")
    }
    private func unlock(_ i: Int, allowPrivileged: Bool = true) throws {
        let systemParent = state.sources[i].isSystemRequirements
        if state.sources[i].ownsLock && (state.sources[i].daemonEnrolled == true || systemParent) {
            try DaemonLauncher.unlock(state.sources[i])
        } else if state.sources[i].ownsLock && FileManager.default.fileExists(atPath: state.sources[i].path) {
            try FileAccess.setImmutable(state.sources[i].path, locked: false, allowPrivileged: allowPrivileged, lockSystemAndParent: systemParent)
        }
        lastFailedBackup[state.sources[i].id] = nil
        state.sources[i].configLocked = false; state.sources[i].ownsLock = false
        state.sources[i].daemonEnrolled = nil
        state.sources[i].error = nil
        state.sources[i].autoLockHandled = true
        state.sources[i].actualLocked = FileManager.default.fileExists(atPath: state.sources[i].path) ? (try? FileAccess.flags(state.sources[i].path) & (systemParent ? FileAccess.immutableMask : UInt32(UF_IMMUTABLE)) != 0) ?? false : false
        try store.save(state)
    }
    private func enable(_ h: Int, operation: String) throws {
        var hook = state.hooks[h]; let i = try index(hook.sourceID); try writable(state.sources[i])
        guard hook.status != .enabled && hook.status != .observed else { return }
        let current = try ScriptMonitor.hashes(Array(hook.scripts.keys))
        let reviewed = hook.scriptChanges.isEmpty ? hook.scripts : hook.scriptChanges
        if current != reviewed {
            state.hooks[h].scriptChanges = current; state.hooks[h].status = .pending; state.hooks[h].reason = "审核期间脚本再次变化，请重新检查"
            try store.save(state); throw HookError("脚本在审核期间发生变化，请查看最新哈希后再次批准")
        }
        guard !current.values.contains(ScriptMonitor.missing) else { throw HookError("关联脚本不存在，不能批准") }
        let (doc, before) = try document(state.sources[i]); doc.append(hook)
        hook.status = .enabled; hook.reason = nil; hook.scripts = current; hook.scriptChanges = [:]; state.hooks[h] = hook
        try write(sourceIndex: i, before: before, after: doc.serialized(), operation: operation, allowPrivileged: true)
    }
    private func disable(_ h: Int, operation: String) throws {
        let hook = state.hooks[h], i = try index(hook.sourceID); try writable(state.sources[i])
        let (doc, before) = try document(state.sources[i]); let entries = try doc.entries()
        if hook.status == .enabled {
            let peers = state.hooks.filter { $0.sourceID == hook.sourceID && $0.signature == hook.signature && $0.status == .enabled }
            let occurrence = peers.firstIndex { $0.id == hook.id } ?? 0
            let matches = entries.indices.filter { entries[$0].signature == hook.signature }
            guard matches.indices.contains(occurrence) else { throw HookError("配置已变化，请刷新后再禁用") }
            try doc.remove(indices: [matches[occurrence]])
            state.hooks[h].status = .disabled; state.hooks[h].reason = nil
            try write(sourceIndex: i, before: before, after: doc.serialized(), operation: operation, allowPrivileged: true)
        } else { state.hooks[h].status = .disabled; state.hooks[h].reason = nil }
    }
}
