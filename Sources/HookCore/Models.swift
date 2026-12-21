import Foundation
import CryptoKit

public enum Product: String, Codable, CaseIterable, Identifiable {
    case trae = "Trae", codex = "Codex", claude = "Claude"
    public var id: String { rawValue }
}

public enum JSONValue: Codable, Equatable {
    case object([String: JSONValue]), array([JSONValue]), string(String), integer(Int64), unsigned(UInt64), number(Double), bool(Bool), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(UInt64.self) { self = .unsigned(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .unsigned(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public var object: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
    public var array: [JSONValue]? { if case .array(let v) = self { return v }; return nil }
    public var string: String? { if case .string(let v) = self { return v }; return nil }
    public subscript(_ key: String) -> JSONValue? { object?[key] }
    public var text: String { (try? String(decoding: Codec.encode(self, pretty: true), as: UTF8.self)) ?? "null" }
}

public enum Codec {
    public static func encode<T: Encodable>(_ value: T, pretty: Bool = false) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(value)
    }
    public static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try JSONDecoder().decode(type, from: data) }
    public static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

public struct Source: Codable, Identifiable, Equatable {
    public var id: String
    public var path: String
    public var products: [Product]
    public var scope: String
    public var format: String
    public var readOnly: Bool
    public var watching = true
    public var configLocked = false
    public var reviewLocked = false
    public var ownsLock = false
    public var originalFlags: UInt32 = 0
    public var actualLocked = false
    public var error: String?
    public var exists = false
    public var lastHash: String?
    public var daemonEnrolled: Bool?
    public var isRequirements: Bool {
        products.contains(.codex) && URL(fileURLWithPath: path).lastPathComponent == "requirements.toml"
    }
    public var isSystemRequirements: Bool { path == Discovery.codexRequirementsPath }
    public var needsRepairSetup: Bool {
        isSystemRequirements && configLocked && ownsLock && (daemonEnrolled != true || error != nil)
    }
    public var autoLockHandled: Bool?
    public var requiresAdmin: Bool?
    public var needsAdmin: Bool { requiresAdmin ?? false }
    public var title: String { scope + " · " + URL(fileURLWithPath: path).lastPathComponent }
    public var clientName: String { products.map(\.rawValue).joined(separator: " / ") }
    public init(path: String, products: [Product], scope: String, readOnly: Bool = false, requiresAdmin: Bool? = nil) {
        self.path = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        self.id = Codec.hash(Data(self.path.utf8)); self.products = products; self.scope = scope
        self.format = path.hasSuffix(".toml") ? "toml" : "json"; self.readOnly = readOnly; self.requiresAdmin = requiresAdmin
    }
}

public enum HookStatus: String, Codable { case enabled = "已配置启用", disabled = "已禁用", pending = "待审核", removed = "已移除", observed = "只读" }

public struct Hook: Codable, Identifiable {
    public var id = UUID().uuidString
    public var sourceID: String
    public var event: String
    public var group: [String: JSONValue]
    public var handler: JSONValue
    public var status: HookStatus = .enabled
    public var reason: String?
    public var previous: JSONValue?
    public var scripts: [String: String] = [:]
    public var scriptChanges: [String: String] = [:]
    public var createdAt = Date()
    public var matcher: String { group["matcher"]?.string ?? "全部" }
    public var kind: String { handler["type"]?.string ?? "command" }
    public var command: String { handler["command"]?.string ?? handler["prompt"]?.string ?? handler["url"]?.string ?? handler.text }
    public var signature: String { Codec.hash((try? Codec.encode(JSONValue.object(["event": .string(event), "group": .object(group), "handler": handler]))) ?? Data()) }
    public init(sourceID: String, event: String, group: [String: JSONValue], handler: JSONValue) {
        self.sourceID = sourceID; self.event = event; self.group = group; self.handler = handler
    }
}

public struct AppState: Codable {
    public var sources: [Source] = []
    public var hooks: [Hook] = []
    public var projects: [String] = []
    public var clients: [ClientInfo] = []
    public var lastScan: Date?
    public var autoFileLock: Bool?
    public var notificationError: String?
    public var autoFileLockEnabled: Bool { autoFileLock ?? true }
    public init() {}
}

public struct ClientInfo: Codable, Identifiable {
    public var id: String { path }
    public var name: String
    public var version: String
    public var path: String
    public var compatibility: String
    public var dataFolder: String? = nil
}

public struct AuditEvent: Codable, Identifiable {
    public var id = UUID().uuidString
    public var operationID: String
    public var date = Date()
    public var action: String
    public var sourceID: String?
    public var detail: String
    public init(id: String = UUID().uuidString, operationID: String, date: Date = Date(), action: String, sourceID: String? = nil, detail: String) {
        self.id = id; self.operationID = operationID; self.date = date; self.action = action; self.sourceID = sourceID; self.detail = detail
    }
}

public struct HookExecution: Codable, Identifiable {
    public var id = UUID().uuidString
    public var date: Date
    public var app: String
    public var event: String
    public var command: String
    public var sourceID: String?
    public init(date: Date = Date(), app: String, event: String, command: String, sourceID: String? = nil) {
        self.date = date; self.app = app; self.event = event; self.command = command; self.sourceID = sourceID
    }
}

public struct Backup: Codable, Identifiable {
    public var id = UUID().uuidString
    public var operationID: String
    public var sourceID: String
    public var date = Date()
    public var data: Data
}

public struct WriteJournal: Codable, Identifiable {
    public var id: String
    public var sourceID: String
    public var path: String
    public var before: Data?
    public var after: Data
    public var originalFlags: UInt32
    public var relock: Bool
    public var stage: String
}

public struct Request: Codable {
    public var action: String
    public var id: String?
    public var text: String?
    public var mode: String?
    public var product: Product?
    public var enabled: Bool?
    public init(_ action: String, id: String? = nil, text: String? = nil, mode: String? = nil, product: Product? = nil, enabled: Bool? = nil) {
        self.action = action; self.id = id; self.text = text; self.mode = mode; self.product = product; self.enabled = enabled
    }
}
public struct Snapshot: Codable {
    public var state: AppState
    public var events: [AuditEvent]
    public var executions: [HookExecution]
    public var backups: [Backup]
    public var error: String?
    public static let currentAgentVersion = "1.2.1"
    public var agentVersion = Snapshot.currentAgentVersion
    public var needsAgentUpdate: Bool {
        agentVersion.compare(Self.currentAgentVersion, options: .numeric) == .orderedAscending
    }
    public init(state: AppState, events: [AuditEvent], executions: [HookExecution] = [], backups: [Backup], error: String? = nil) {
        self.state = state; self.events = events; self.executions = executions; self.backups = backups; self.error = error
    }
}

public struct HookError: LocalizedError {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum AppPaths {
    public static let service = "dev.hookviz.agent"
    public static var data: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/HookViz") }
}

@objc public protocol AgentProtocol {
    func perform(_ data: Data, withReply reply: @escaping (Data) -> Void)
}
