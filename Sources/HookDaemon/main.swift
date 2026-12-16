import Foundation
import HookCore
import OSLog

final class RepairService: NSObject, RepairProtocol, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: DaemonLauncher.service)
    let log = Logger(subsystem: "dev.hookviz", category: "repair")

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: RepairProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func repair(_ id: String, expected: String, operation: String, withReply reply: @escaping (String?) -> Void) {
        guard let uid = NSXPCConnection.current()?.effectiveUserIdentifier else { reply("无法确定请求用户"); return }
        queue.async {
            do {
                let plan = try RepairPlan.load(id: id, user: uid)
                try plan.restore(expected: expected)
                self.log.info("operation_id=\(operation, privacy: .public) restored=\(id, privacy: .public)")
                reply(nil)
            } catch {
                self.log.error("operation_id=\(operation, privacy: .public) failed=\(error.localizedDescription, privacy: .public)")
                reply(error.localizedDescription)
            }
        }
    }
}

guard geteuid() == 0 else { fputs("HookDaemon 需要由系统以 root 身份启动\n", stderr); exit(1) }
let service = RepairService()
let listener = NSXPCListener(machServiceName: DaemonLauncher.service)
listener.delegate = service
listener.resume()
RunLoop.main.run()
