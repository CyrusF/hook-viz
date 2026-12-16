import Foundation
import AppKit
import UserNotifications
import HookCore
import OSLog

final class Service: NSObject, AgentProtocol, NSXPCListenerDelegate, UNUserNotificationCenterDelegate {
    let engine: Engine
    let lease: WriterLease
    let queue = DispatchQueue(label: "dev.hookviz.agent.operations")
    var timer: DispatchSourceTimer?
    var watchers: [DispatchSourceFileSystemObject] = []
    var watched = [String: ino_t]()
    var wakeObserver: NSObjectProtocol?
    var lastPrune = Date()
    let logger = Logger(subsystem: "dev.hookviz", category: "agent")
    let notificationsEnabled: Bool
    init(root: URL, fixtureHome: URL? = nil) throws {
        notificationsEnabled = fixtureHome == nil
        lease = try WriterLease(root: root)
        engine = try Engine(root: root, home: fixtureHome ?? FileManager.default.homeDirectoryForCurrentUser, discover: fixtureHome == nil)
        if let fixtureHome { for source in Discovery.globals(home: fixtureHome, applications: []) { engine.add(source) } }
        super.init()
        if notificationsEnabled { UNUserNotificationCenter.current().delegate = self }
        engine.onPending = { [weak self] id, body in
            let lines = body.components(separatedBy: "\n")
            self?.notify(id, Array(lines.dropFirst()).joined(separator: "\n"), title: lines.first ?? "仅hook锁 · 需要审核")
        }
        engine.onFault = { [weak self] id, body in self?.notify("source:" + id, body, title: "Hook Viz · 保护异常") }
        engine.onNotice = { [weak self] id, title, body in self?.notify(id, body, title: title) }
        try engine.scan()
        updateWatchers()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.scan() }
        timer.resume(); self.timer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in self?.queue.async { self?.scan() } }
    }
    func scan() {
        do {
            try engine.scan(); updateWatchers()
            if Date().timeIntervalSince(lastPrune) > 86400 { try engine.store.prune(); lastPrune = Date() }
        }
        catch { logger.error("扫描失败：\(error.localizedDescription, privacy: .public)") }
    }
    func updateWatchers() {
        let activeSources = Set(engine.state.sources.filter(\.watching).map(\.id))
        var paths = Set(engine.state.sources.filter(\.watching).map { URL(fileURLWithPath: $0.path).deletingLastPathComponent().path })
        paths.formUnion(engine.state.hooks.filter { activeSources.contains($0.sourceID) }.flatMap { $0.scripts.keys }.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path })
        paths = Set(paths.map { path in
            var url = URL(fileURLWithPath: path)
            while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" { url.deleteLastPathComponent() }
            return url.path
        })
        // Directory events cover atomic replacement. Watch file vnodes too for
        // in-place writes and chflags, and rebind when a path gets a new inode.
        paths.formUnion(engine.state.sources.filter { $0.isSystemRequirements && $0.watching && $0.configLocked && $0.ownsLock && $0.exists }.map(\.path))
        var inodes = [String: ino_t]()
        for path in paths {
            var info = stat()
            if stat(path, &info) == 0 { inodes[path] = info.st_ino }
        }
        guard inodes != watched else { return }
        watchers.forEach { $0.cancel() }; watchers = []; watched = [:]
        for path in paths {
            let fd = open(path, O_EVTONLY)
            if fd < 0 { logger.error("路径监测失败：\(path, privacy: .public)"); continue }
            watched[path] = inodes[path]
            let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .attrib, .extend], queue: queue)
            watcher.setEventHandler { [weak self] in self?.scan() }
            watcher.setCancelHandler { close(fd) }; watcher.resume(); watchers.append(watcher)
        }
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: AgentProtocol.self)
        connection.exportedObject = self; connection.resume(); return true
    }
    func perform(_ data: Data, withReply reply: @escaping (Data) -> Void) {
        queue.async {
            do {
                let request = try Codec.decode(Request.self, data)
                if request.action == "requestNotificationPermission" {
                    self.requestNotificationPermission(reply: reply)
                    return
                }
                let snapshot = try self.engine.perform(request)
                self.updateWatchers()
                reply(try Codec.encode(snapshot))
            } catch {
                self.logger.error("请求失败：\(error.localizedDescription, privacy: .public)")
                let fallback = Snapshot(state: self.engine.state, events: [], backups: [], error: error.localizedDescription)
                reply((try? Codec.encode(fallback)) ?? Data())
            }
        }
    }
    func requestNotificationPermission(reply: @escaping (Data) -> Void) {
        guard notificationsEnabled else {
            reply((try? Codec.encode((try? engine.snapshot()) ?? Snapshot(state: engine.state, events: [], backups: []))) ?? Data())
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            guard let self else { return }
            self.queue.async {
                do {
                    let message = error?.localizedDescription ?? (granted ? nil : "系统通知未获授权，请在系统设置中允许 Hook Viz 通知。")
                    try self.engine.recordNotificationFailure(message)
                    reply(try Codec.encode(self.engine.snapshot(error: message)))
                } catch {
                    let fallback = Snapshot(state: self.engine.state, events: [], backups: [], error: error.localizedDescription)
                    reply((try? Codec.encode(fallback)) ?? Data())
                }
            }
        }
    }
    func notify(_ id: String, _ body: String, title: String) {
        guard notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body
        content.userInfo = ["hookID": id]; content.sound = .default
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                self?.notificationResult("系统通知未获授权，请在 Hook Viz 设置中允许通知。"); return
            }
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
                self?.notificationResult(error?.localizedDescription)
            }
        }
    }
    func notificationResult(_ error: String?) {
        queue.async {
            do { try self.engine.recordNotificationFailure(error) }
            catch { self.logger.error("保存通知状态失败：\(error.localizedDescription, privacy: .public)") }
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["hookID"] as? String ?? ""
        if let url = URL(string: "hookviz://review/" + id) { NSWorkspace.shared.open(url) }
        completionHandler()
    }
}

do {
    let args = CommandLine.arguments
    func option(_ name: String) -> String? { guard let i = args.firstIndex(of: name), args.indices.contains(i + 1) else { return nil }; return args[i + 1] }
    let fixture = option("--fixture-root").map { URL(fileURLWithPath: $0) }
    let service = try Service(root: fixture?.appendingPathComponent("data") ?? AppPaths.data, fixtureHome: fixture?.appendingPathComponent("home"))
    let listener = NSXPCListener(machServiceName: option("--service") ?? AppPaths.service)
    listener.delegate = service; listener.resume()
    withExtendedLifetime(service) { RunLoop.main.run() }
} catch {
    Logger(subsystem: "dev.hookviz", category: "agent").fault("后台启动失败：\(error.localizedDescription, privacy: .public)")
    fputs("HookAgent: \(error.localizedDescription)\n", stderr)
    exit(1)
}
