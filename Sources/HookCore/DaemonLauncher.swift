import Foundation
import Darwin

@objc public protocol RepairProtocol {
    func repair(_ id: String, expected: String, operation: String, withReply reply: @escaping (String?) -> Void)
}

/// Only an interactive administrator operation can install or change a repair plan.
/// The daemon takes no command, path or replacement bytes over XPC.
public enum DaemonLauncher {
    public static let service = "dev.hookviz.repair"
    static let directory = "/private/var/db/" + service
    static let executable = "/Library/PrivilegedHelperTools/" + service
    static let plist = "/Library/LaunchDaemons/" + service + ".plist"

    static func authorize(_ source: Source, script: String = ":", prompt: String) throws {
        guard source.isSystemRequirements else { throw HookError("仅系统级 requirements.toml 支持自动恢复") }
        let plan = try RepairPlan(source: source)
        let agent = Bundle.main.bundleURL
        let app = agent.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let binary = app.appendingPathComponent("Contents/MacOS/HookDaemon").path
        let resource = app.appendingPathComponent("Contents/Resources/\(service).plist").path
        guard FileManager.default.isExecutableFile(atPath: binary), FileManager.default.fileExists(atPath: resource) else {
            throw HookError("找不到 HookDaemon，请使用完整的 Hook Viz.app 开启系统文件锁")
        }
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bytes = try Codec.encode(plan)
        try bytes.write(to: staged, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: staged) }
        let setup = installScript(plan, staged: staged, binary: binary, resource: resource, script: script)
        try FileAccess.privilegedRunner(setup, prompt + "\n同时授权 Hook Viz 后台自动恢复此文件。")
    }

    private static var uninstallIfEmpty: String {
        """
        if [ -d \(directory) ] && /bin/rmdir \(directory) 2>/dev/null; then
          if /bin/launchctl print system/\(service) >/dev/null 2>&1; then /bin/launchctl bootout system/\(service); fi
          /bin/rm -f \(plist) \(executable)
        fi
        """
    }

    static func installScript(_ plan: RepairPlan, staged: URL, binary: String, resource: String, script: String) -> String {
        let record = directory + "/" + plan.id
        return """
        set -e
        /usr/bin/install -d -o root -g wheel -m 700 \(directory)
        cleanup() {
          /bin/rm -f \(record).new
          \(uninstallIfEmpty)
        }
        trap cleanup EXIT
        /bin/mkdir -p /Library/PrivilegedHelperTools
        if ! /usr/bin/cmp -s \(FileAccess.shellQuote(binary)) \(executable) || ! /usr/bin/cmp -s \(FileAccess.shellQuote(resource)) \(plist); then
          if /bin/launchctl print system/\(service) >/dev/null 2>&1; then /bin/launchctl bootout system/\(service); fi
          /usr/bin/install -o root -g wheel -m 755 \(FileAccess.shellQuote(binary)) \(executable)
          /usr/bin/install -o root -g wheel -m 644 \(FileAccess.shellQuote(resource)) \(plist)
        fi
        if ! /bin/launchctl print system/\(service) >/dev/null 2>&1; then /bin/launchctl bootstrap system \(plist); fi
        /usr/bin/install -o root -g wheel -m 600 \(FileAccess.shellQuote(staged.path)) \(record).new
        (
        \(script)
        )
        /bin/mv -f \(record).new \(record)
        trap - EXIT
        """
    }

    static func lock(_ source: Source) throws {
        let target = FileAccess.shellQuote(source.path)
        let dir = FileAccess.shellQuote(URL(fileURLWithPath: source.path).deletingLastPathComponent().path)
        let script = """
              /usr/bin/chflags -- uchg,schg \(target)
              if ! /usr/bin/chflags -- uchg,schg \(dir); then
                /usr/bin/chflags -- nouchg,noschg \(target)
                exit 1
              fi
              """
        try authorize(source, script: script, prompt: "Hook Viz 需要管理员权限以锁定配置：\(source.path)")
        guard try FileAccess.isLocked(source.path, lockSystemAndParent: true) else { throw HookError("管理员操作后文件锁校验失败") }
    }

    static func unlock(_ source: Source) throws {
        let path = FileAccess.shellQuote(source.path)
        let dir = FileAccess.shellQuote(URL(fileURLWithPath: source.path).deletingLastPathComponent().path)
        let system = source.path == Discovery.codexRequirementsPath
        let id = Codec.hash(Data(source.path.utf8))
        let script = """
        set -e
        \(system ? "if [ -d \(dir) ]; then /usr/bin/chflags -- nouchg,noschg \(dir); fi" : ":")
        if [ -e \(path) ]; then /usr/bin/chflags -- \(system ? "nouchg,noschg" : "nouchg") \(path); fi
        /bin/rm -f \(directory)/\(id) \(directory)/\(id).new
        \(uninstallIfEmpty)
        """
        try FileAccess.privilegedRunner(script, "Hook Viz 需要管理员权限以解除文件锁并停止自动恢复：\(source.path)")
    }

    static func repair(_ source: Source, before: Data?, operation: String) throws {
        let connection = NSXPCConnection(machServiceName: service, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: RepairProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let done = DispatchSemaphore(value: 0)
        var failure: String?
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
            failure = "无法连接系统修复服务：\(error.localizedDescription)"
            done.signal()
        }) as? RepairProtocol else { throw HookError("系统修复服务不可用") }
        proxy.repair(source.id, expected: before.map(Codec.hash) ?? "missing", operation: operation) {
            failure = $0
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success else { throw HookError("系统修复服务响应超时") }
        if let failure { throw HookError(failure) }
    }
}

public struct RepairPlan: Codable {
    let path: String
    var data: Data { Data(Discovery.codexRequirementsDefaultContent.utf8) }
    let user: uid_t
    let owner: uid_t
    let group: gid_t
    let mode: mode_t
    var id: String { Codec.hash(Data(path.utf8)) }

    init(source: Source) throws {
        guard source.ownsLock, source.configLocked, source.watching, !source.readOnly else { throw HookError("缺少已授权的文件级锁或恢复内容") }
        self.path = source.path
        user = getuid()
        var info = stat()
        if stat(path, &info) == 0 {
            owner = info.st_uid; group = info.st_gid; mode = info.st_mode & 0o777
        } else {
            guard errno == ENOENT else { throw FileAccess.posix("读取配置属性", path) }
            owner = 0; group = 0; mode = 0o644
        }
    }

    public static func load(id: String, user: uid_t) throws -> RepairPlan {
        guard id == Codec.hash(Data(Discovery.codexRequirementsPath.utf8)) else { throw HookError("无效的来源编号") }
        let file = URL(fileURLWithPath: DaemonLauncher.directory).appendingPathComponent(id)
        let plan = try Codec.decode(Self.self, Data(contentsOf: file))
        guard plan.path == Discovery.codexRequirementsPath, plan.id == id, plan.user == user else { throw HookError("此用户未授权该配置") }
        return plan
    }

    public func restore(expected: String) throws {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent().path
        // macOS may normalize /private/var to /var only once the file exists.
        // Check the parent independently of the leaf (checked with lstat below).
        let parent = url.deletingLastPathComponent().standardizedFileURL
        guard parent.resolvingSymlinksInPath().path == parent.path else {
            throw HookError("授权后配置路径发生变化")
        }
        let system = path == Discovery.codexRequirementsPath
        let mask = system ? FileAccess.immutableMask : UInt32(UF_IMMUTABLE)
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw HookError("恢复目标不是独立的普通文件") }
        } else if errno != ENOENT { throw FileAccess.posix("检查恢复目标", path) }
        let current = try FileAccess.read(path)
        guard (current.map(Codec.hash) ?? "missing") == expected else { throw HookError("备份后文件再次发生变化") }
        let flags = current == nil ? 0 : try FileAccess.flags(path)
        if current != data {
            let parentFlags = system && FileManager.default.fileExists(atPath: dir) ? try FileAccess.flags(dir) : 0
            do {
                if parentFlags & mask != 0 { try FileAccess.setFlags(dir, parentFlags & ~mask) }
                if flags & mask != 0 { try FileAccess.setFlags(path, flags & ~mask) }
                guard try FileAccess.read(path) == current else { throw HookError("解锁后文件再次发生变化") }
                try FileAccess.replace(path, data: data, attributes: [.ownerAccountID: owner, .groupOwnerAccountID: group, .posixPermissions: mode])
            } catch {
                if flags & mask != 0 { try? FileAccess.setFlags(path, flags) }
                if parentFlags & mask != 0 { try? FileAccess.setFlags(dir, parentFlags) }
                throw error
            }
        }
        try FileAccess.setFlags(path, flags | mask)
        if system { try FileAccess.setFlags(dir, try FileAccess.flags(dir) | mask) }
        guard try FileAccess.isLocked(path, lockSystemAndParent: system), try FileAccess.read(path) == data else {
            throw HookError("系统配置恢复校验失败")
        }
    }
}
