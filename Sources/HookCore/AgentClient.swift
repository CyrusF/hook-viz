import Foundation

public final class AgentClient {
    private let service: String
    public init(service: String = AppPaths.service) { self.service = service }
    public func send(_ request: Request, completion: @escaping (Result<Snapshot, Error>) -> Void) {
        let connection = NSXPCConnection(machServiceName: service)
        connection.remoteObjectInterface = NSXPCInterface(with: AgentProtocol.self)
        let gate = NSLock()
        var finished = false
        func finish(_ result: Result<Snapshot, Error>) {
            gate.lock(); let first = !finished; finished = true; gate.unlock()
            if first { connection.invalidate(); completion(result) }
        }
        connection.interruptionHandler = { finish(.failure(HookError("后台连接中断"))) }
        connection.resume()
        do {
            let data = try Codec.encode(request)
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ finish(.failure($0)) }) as? AgentProtocol else { throw HookError("无法连接后台服务") }
            proxy.perform(data) { bytes in
                do { finish(.success(try Codec.decode(Snapshot.self, bytes))) }
                catch { finish(.failure(error)) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) { finish(.failure(HookError("后台响应超时；操作结果未知，请刷新状态后再操作"))) }
        } catch { finish(.failure(error)) }
    }
}
