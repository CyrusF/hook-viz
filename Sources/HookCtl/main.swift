import Foundation
import HookCore
import ServiceManagement

var args = Array(CommandLine.arguments.dropFirst())
var serviceName = AppPaths.service
if let i = args.firstIndex(of: "--service"), args.indices.contains(i + 1) { serviceName = args[i + 1]; args.removeSubrange(i...i+1) }
if args.first == "service-unregister" {
    do {
        try SMAppService.agent(plistName: "dev.hookviz.agent.plist").unregister()
        print("后台服务已注销；配置和文件锁保持不变。")
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
} else if args.first == "service-register" {
    do {
        let service = SMAppService.agent(plistName: "dev.hookviz.agent.plist")
        try service.register()
        print("后台服务已注册（状态：\(service.status.rawValue)）。")
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
} else if args.first == "recover-unlock" {
    do {
        let lease = try WriterLease(root: AppPaths.data)
        try EmergencyRecovery.unlockOwned(root: AppPaths.data)
        withExtendedLifetime(lease) { print("已停止审核保护，并解除本工具添加的文件锁。") }
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
} else if ["status", "scan", "unlock-all", "report-execution", "request"].contains(args.first ?? "") {
    let action = args.first == "status" ? "snapshot" : args.first == "unlock-all" ? "stopProtection" : "scan"
    let request: Request
    do {
        if args.first == "request" {
            guard args.count == 2 else { throw HookError("request 需要一个 JSON 参数") }
            request = try Codec.decode(Request.self, Data(args[1].utf8))
        } else if args.first == "report-execution" {
            guard args.count >= 4 else { throw HookError("report-execution 需要 APP、EVENT、COMMAND") }
            let payload: [String: String] = ["app": args[1], "event": args[2], "command": args[3]]
            request = Request("reportExecution", text: String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self))
        } else { request = Request(action) }
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
    AgentClient(service: serviceName).send(request) { result in
        do {
            let snapshot = try result.get()
            print(String(decoding: try Codec.encode(snapshot, pretty: true), as: UTF8.self))
            exit(snapshot.error == nil ? 0 : 1)
        } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
    }
    RunLoop.main.run()
} else {
    print("""
    hookctl status          查看后台状态
    hookctl scan            扫描受管配置
    hookctl unlock-all      通过后台停止保护并解除本工具的锁
    hookctl recover-unlock  后台已停止时的离线恢复
    hookctl service-unregister  更新 App 前注销后台（不解除保护锁）
    hookctl report-execution APP EVENT COMMAND  上报一次 Hook 执行
    hookctl request JSON    开发调试：发送结构化本地请求
    """)
}
