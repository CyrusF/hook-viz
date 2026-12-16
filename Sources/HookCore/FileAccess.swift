import Foundation
import Darwin

public enum FileAccess {
    public static var privilegedRunner: (String, String) throws -> Void = defaultPrivilegedRunner
    public static let immutableMask = UInt32(UF_IMMUTABLE | SF_IMMUTABLE)

    public static func requiresAdmin(_ path: String) -> Bool {
        if geteuid() == 0 { return false }
        let url = URL(fileURLWithPath: path)
        var info = stat()
        if stat(path, &info) == 0 {
            return info.st_uid != geteuid() || access(url.deletingLastPathComponent().path, W_OK) != 0
        }
        var directory = url.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: directory.path) && directory.path != "/" {
            directory.deleteLastPathComponent()
        }
        return access(directory.path, W_OK) != 0
    }
    public static func flags(_ path: String) throws -> UInt32 {
        var info = stat()
        guard stat(path, &info) == 0 else { throw posix("读取文件属性", path) }
        return info.st_flags
    }
    public static func isLocked(_ path: String, lockSystemAndParent: Bool = false) throws -> Bool {
        let fileFlags = try flags(path)
        if !lockSystemAndParent { return (fileFlags & UInt32(UF_IMMUTABLE)) != 0 }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let dirFlags = try flags(dir)
        return (fileFlags & immutableMask) == immutableMask && (dirFlags & immutableMask) == immutableMask
    }
    public static func setFlags(_ path: String, _ flags: UInt32) throws {
        guard chflags(path, flags) == 0 else { throw posix("设置文件锁", path) }
    }
    public static func setImmutable(_ path: String, locked: Bool, allowPrivileged: Bool = false, lockSystemAndParent: Bool = false) throws {
        if lockSystemAndParent {
            guard allowPrivileged else { throw HookError("系统级锁定需要管理员权限：\(path)") }
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
            let targetQ = shellQuote(path)
            let dirQ = shellQuote(dir)
            let script: String
            if locked {
                script = [
                    "set -e",
                    "/usr/bin/chflags -- uchg,schg \(targetQ)",
                    "/usr/bin/chflags -- uchg,schg \(dirQ)"
                ].joined(separator: "\n")
            } else {
                script = [
                    "set -e",
                    "if [ -e \(dirQ) ]; then /usr/bin/chflags -- nouchg,noschg \(dirQ); fi",
                    "if [ -e \(targetQ) ]; then /usr/bin/chflags -- nouchg,noschg \(targetQ); fi"
                ].joined(separator: "\n")
            }
            let prompt = locked
                ? "Hook Viz 需要管理员权限以锁定系统配置文件及目录（uchg+schg）：\(path)"
                : "Hook Viz 需要管理员权限以解除系统配置文件及目录锁（uchg+schg）：\(path)"
            try privilegedRunner(script, prompt)
            let fileFlags = try flags(path)
            let dirFlags = try flags(dir)
            if locked {
                guard (fileFlags & immutableMask) == immutableMask && (dirFlags & immutableMask) == immutableMask else {
                    throw HookError("管理员操作后文件/目录锁状态校验失败：\(path)")
                }
            } else {
                guard (fileFlags & immutableMask) == 0 && (dirFlags & immutableMask) == 0 else {
                    throw HookError("管理员操作后文件/目录解锁校验失败：\(path)")
                }
            }
            return
        }
        let current = try flags(path)
        let target = locked ? (current | UInt32(UF_IMMUTABLE)) : (current & ~UInt32(UF_IMMUTABLE))
        if chflags(path, target) == 0 { return }
        let code = errno
        if allowPrivileged && (code == EPERM || code == EACCES) {
            let flag = locked ? "uchg" : "nouchg"
            let prompt = locked
                ? "Hook Viz 需要管理员权限以锁定系统配置文件：\(path)"
                : "Hook Viz 需要管理员权限以解除系统配置文件锁：\(path)"
            try privilegedRunner("/usr/bin/chflags -- \(flag) \(shellQuote(path))", prompt)
            let updated = try flags(path)
            guard (updated & UInt32(UF_IMMUTABLE) != 0) == locked else {
                throw HookError("管理员操作后文件锁状态校验失败：\(path)")
            }
            return
        }
        errno = code
        throw posix("设置文件锁", path)
    }
    public static func writePrivileged(_ path: String, data: Data, unlockFirst: Bool, lockAfter: Bool, createOnly: Bool, lockSystemAndParent: Bool = false, enrollment: Source? = nil) throws {
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("hookviz-stage-" + UUID().uuidString)
        let fd = open(staged.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw posix("创建暂存文件", staged.path) }
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw posix("写入暂存文件", staged.path) }
                    offset += count
                }
            }
            guard fsync(fd) == 0 else { throw posix("同步暂存文件", staged.path) }
            close(fd)
        } catch {
            close(fd)
            throw error
        }
        let target = shellQuote(path)
        let dir = shellQuote(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        let src = shellQuote(staged.path)
        let lockFlags = lockSystemAndParent ? "uchg,schg" : "uchg"
        let unlockFlags = lockSystemAndParent ? "nouchg,noschg" : "nouchg"
        let unlockDirCmd = lockSystemAndParent ? "if [ -e \"$DIR\" ]; then /usr/bin/chflags -- \(unlockFlags) \"$DIR\"; fi" : ":"
        let lockDirCmd = (lockAfter && lockSystemAndParent) ? "/usr/bin/chflags -- \(lockFlags) \"$DIR\"" : ":"
        let relockTrapCmd = lockSystemAndParent
            ? "/usr/bin/chflags -- \(lockFlags) \"$TARGET\" 2>/dev/null || true; /usr/bin/chflags -- \(lockFlags) \"$DIR\" 2>/dev/null || true"
            : "/usr/bin/chflags -- \(lockFlags) \"$TARGET\" 2>/dev/null || true"
        let script: String
        if createOnly {
            let failTrap = (unlockFirst && lockAfter)
                ? "trap '/bin/rm -f -- \"$TMP\"; \(relockTrapCmd)' EXIT"
                : "trap '/bin/rm -f -- \"$TMP\"' EXIT"
            script = [
                "set -e",
                "TARGET=\(target)",
                "DIR=\(dir)",
                "SRC=\(src)",
                unlockDirCmd,
                "/bin/mkdir -p -- \"$DIR\"",
                "if [ -e \"$TARGET\" ]; then echo 'file already exists' >&2; exit 17; fi",
                "TMP=\"$DIR/.hookviz-tmp-$$\"",
                failTrap,
                "/bin/cp -- \"$SRC\" \"$TMP\"",
                "/bin/chmod -- 0644 \"$TMP\"",
                "/usr/sbin/chown -- root:wheel \"$TMP\"",
                "/bin/mv -n -- \"$TMP\" \"$TARGET\"",
                "if [ -e \"$TMP\" ]; then echo 'concurrent create detected' >&2; exit 17; fi",
                "trap - EXIT",
                lockAfter ? "/usr/bin/chflags -- \(lockFlags) \"$TARGET\"" : ":",
                lockDirCmd
            ].joined(separator: "\n")
        } else {
            let failTrap = (unlockFirst && lockAfter)
                ? "trap '/bin/rm -f -- \"$TMP\"; \(relockTrapCmd)' EXIT"
                : "trap '/bin/rm -f -- \"$TMP\"' EXIT"
            script = [
                "set -e",
                "TARGET=\(target)",
                "DIR=\(dir)",
                "SRC=\(src)",
                unlockDirCmd,
                "/bin/mkdir -p -- \"$DIR\"",
                "TMP=\"$DIR/.hookviz-tmp-$$\"",
                failTrap,
                "/bin/cp -- \"$SRC\" \"$TMP\"",
                "if [ -e \"$TARGET\" ]; then",
                "  MODE=$(/usr/bin/stat -f '%Lp' \"$TARGET\")",
                "  OWNER=$(/usr/bin/stat -f '%u:%g' \"$TARGET\")",
                "  /bin/chmod -- \"$MODE\" \"$TMP\"",
                "  /usr/sbin/chown -- \"$OWNER\" \"$TMP\"",
                unlockFirst ? "  /usr/bin/chflags -- \(unlockFlags) \"$TARGET\"" : "  :",
                "else",
                "  /bin/chmod -- 0644 \"$TMP\"",
                "  /usr/sbin/chown -- root:wheel \"$TMP\"",
                "fi",
                "/bin/mv -f -- \"$TMP\" \"$TARGET\"",
                "trap - EXIT",
                lockAfter ? "/usr/bin/chflags -- \(lockFlags) \"$TARGET\"" : ":",
                lockDirCmd
            ].joined(separator: "\n")
        }
        let prompt = "Hook Viz 需要管理员权限以更新并保护系统配置文件：\(path)"
        if let enrollment {
            try DaemonLauncher.authorize(enrollment, script: script, prompt: prompt)
        } else { try privilegedRunner(script, prompt) }
    }
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    public static func appleScriptEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
    public static func defaultPrivilegedRunner(script: String, prompt: String) throws {
        let appleScript = "do shell script \"\(appleScriptEscape(script))\" with prompt \"\(appleScriptEscape(prompt))\" with administrator privileges\n"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-"]
        let input = Pipe()
        let output = Pipe()
        let errorPipe = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorPipe
        try process.run()
        input.fileHandleForWriting.write(Data(appleScript.utf8))
        input.fileHandleForWriting.closeFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errText = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if errText.contains("-128") || errText.localizedCaseInsensitiveContains("User canceled") {
                throw HookError("已取消管理员授权")
            }
            throw HookError("管理员授权执行失败：\(errText.isEmpty ? "exit \(process.terminationStatus)" : errText)")
        }
    }
    public static func posix(_ operation: String, _ path: String) -> HookError { HookError("\(operation)失败：\(path) — \(String(cString: strerror(errno)))") }
    public static func read(_ path: String) throws -> Data? {
        if !FileManager.default.fileExists(atPath: path) { return nil }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }
    public static func replace(_ path: String, data: Data, attributes: [FileAttributeKey: Any]? = nil) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".hookviz-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        if let attributes {
            try FileManager.default.setAttributes(attributes, ofItemAtPath: temporary.path)
        } else if FileManager.default.fileExists(atPath: path),
                  let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path)
        }
        let fd = open(temporary.path, O_RDONLY)
        guard fd >= 0 else { throw posix("打开临时文件", temporary.path) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw posix("同步文件", temporary.path) }
        guard rename(temporary.path, path) == 0 else { throw posix("替换配置", path) }
        let dir = open(url.deletingLastPathComponent().path, O_RDONLY)
        if dir >= 0 { defer { close(dir) }; guard fsync(dir) == 0 else { throw posix("同步目录", path) } }
    }
    /// O_EXCL ensures initialization never replaces a concurrently created user file.
    public static func createLocked(_ path: String, data: Data) throws {
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw posix("创建空配置", path) }
        defer { close(fd) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw posix("初始化空配置", path) }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw posix("同步空配置", path) }
        guard fchflags(fd, UInt32(UF_IMMUTABLE)) == 0 else { throw posix("锁定新配置", path) }
    }
}

/// Prevent a recovery CLI and the background agent from writing concurrently.
public final class WriterLease {
    private var descriptor: Int32 = -1
    public init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        descriptor = open(root.appendingPathComponent("writer.lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if descriptor >= 0 { close(descriptor); descriptor = -1 }
            throw HookError("后台服务正在使用数据库；请先通过 App 停止后台，再执行离线恢复")
        }
    }
    deinit { if descriptor >= 0 { flock(descriptor, LOCK_UN); close(descriptor) } }
}
