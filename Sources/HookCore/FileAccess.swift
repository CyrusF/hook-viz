import Foundation
import Darwin

public enum FileAccess {
    public static func flags(_ path: String) throws -> UInt32 {
        var info = stat()
        guard stat(path, &info) == 0 else { throw posix("读取文件属性", path) }
        return info.st_flags
    }
    public static func setFlags(_ path: String, _ flags: UInt32) throws {
        guard chflags(path, flags) == 0 else { throw posix("设置文件锁", path) }
    }
    public static func posix(_ operation: String, _ path: String) -> HookError { HookError("\(operation)失败：\(path) — \(String(cString: strerror(errno)))") }
    public static func read(_ path: String) throws -> Data? {
        if !FileManager.default.fileExists(atPath: path) { return nil }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }
    public static func replace(_ path: String, data: Data) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let attributes = try FileManager.default.fileExists(atPath: path) ? FileManager.default.attributesOfItem(atPath: path) : [:]
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".hookviz-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        if let permissions = attributes[.posixPermissions] { try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path) }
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
