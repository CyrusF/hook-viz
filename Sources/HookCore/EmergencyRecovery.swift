import Foundation
import Darwin

public enum EmergencyRecovery {
    /// Caller must hold WriterLease. Does not overwrite configuration contents.
    public static func unlockOwned(root: URL) throws {
        let store = try Store(root: root)
        var state = try store.load()
        state.autoFileLock = false
        try store.save(state)
        for i in state.sources.indices {
            let source = state.sources[i]
            if source.ownsLock && (source.daemonEnrolled == true || source.path == Discovery.codexRequirementsPath) {
                try DaemonLauncher.unlock(source)
            } else if source.ownsLock && FileManager.default.fileExists(atPath: source.path) {
                try FileAccess.setImmutable(
                    source.path,
                    locked: false,
                    allowPrivileged: true,
                    lockSystemAndParent: source.path == Discovery.codexRequirementsPath
                )
            }
            state.sources[i].ownsLock = false; state.sources[i].configLocked = false; state.sources[i].reviewLocked = false
            state.sources[i].daemonEnrolled = nil
            state.sources[i].error = nil
            state.sources[i].autoLockHandled = true
            state.sources[i].actualLocked = (try? FileAccess.flags(source.path) & UInt32(UF_IMMUTABLE) != 0) ?? false
            try store.save(state)
        }
        // Keep full interrupted transaction evidence for manual comparison, but prevent it from relocking on restart.
        let archive = root.appendingPathComponent("Recovery")
        for journal in try store.journals() {
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
            try Codec.encode(journal, pretty: true).write(to: archive.appendingPathComponent(journal.id + ".json"), options: .atomic)
            try store.deleteJournal(journal.id)
        }
        try store.event(AuditEvent(operationID: UUID().uuidString, action: "离线解除保护", detail: "仅解除本工具拥有的锁；配置内容保持原样；中断事务已归档到 Recovery 目录"))
    }
}
