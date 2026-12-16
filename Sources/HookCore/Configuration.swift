import Foundation
import TOMLKit

/// Each adapter edits only the hooks value, retaining all other typed TOML values / JSON keys.
/// TOML serialization normalizes formatting and comments; original bytes are retained in backups.
public final class Configuration {
    private var root: [String: JSONValue]
    private var toml: TOMLTable?
    public let sourceID: String
    public init(data: Data, format: String, sourceID: String) throws {
        self.sourceID = sourceID
        if format == "toml" {
            let table = try TOMLTable(string: String(decoding: data, as: UTF8.self))
            toml = table
            // Read only hooks through JSON: TOML date/time fields elsewhere remain typed in the original table.
            let json = Data(table.convert(to: .json).utf8)
            guard let object = try Codec.decode(JSONValue.self, json).object else { throw HookError("TOML 根节点必须是表") }
            root = object
        } else {
            guard let object = try Codec.decode(JSONValue.self, data).object else { throw HookError("配置必须是 JSON 对象") }
            root = object
        }
        _ = try entries()
    }
    /// Codex stores non-event metadata fields alongside lifecycle event arrays under `[hooks]`.
    private static let nonEventKeys: Set<String> = ["state", "managed_dir"]
    public func entries() throws -> [Hook] {
        guard let value = root["hooks"] else { return [] }
        guard let events = value.object else { throw HookError("hooks 必须是对象") }
        var result: [Hook] = []
        for event in events.keys.sorted() {
            if Self.nonEventKeys.contains(event) { continue }
            guard let groups = events[event]?.array else { throw HookError("hooks.\(event) 必须是数组") }
            for value in groups {
                guard var group = value.object, let handlers = group.removeValue(forKey: "hooks")?.array else { throw HookError("\(event) 的 hook 组必须包含 hooks 数组") }
                for handler in handlers {
                    guard handler.object != nil else { throw HookError("hook 定义必须是对象") }
                    result.append(Hook(sourceID: sourceID, event: event, group: group, handler: handler))
                }
            }
        }
        return result
    }
    /// Remove exact occurrences, so identical duplicate hooks remain independent.
    public func remove(indices: Set<Int>) throws {
        guard var events = root["hooks"]?.object else { return }
        var offset = 0
        for event in events.keys.sorted() {
            if Self.nonEventKeys.contains(event) { continue }
            guard let groups = events[event]?.array else { continue }
            var updated: [JSONValue] = []
            for value in groups {
                var group = value.object!
                let handlers = group["hooks"]!.array!
                var kept: [JSONValue] = []
                for handler in handlers { if !indices.contains(offset) { kept.append(handler) }; offset += 1 }
                group["hooks"] = .array(kept)
                updated.append(.object(group))
            }
            events[event] = .array(updated)
        }
        root["hooks"] = .object(events)
    }
    public func append(_ hook: Hook) {
        var events = root["hooks"]?.object ?? [:]
        var groups = events[hook.event]?.array ?? []
        if let index = groups.firstIndex(where: { value in
            var meta = value.object ?? [:]; meta.removeValue(forKey: "hooks"); return meta == hook.group
        }) {
            var group = groups[index].object!
            group["hooks"] = .array((group["hooks"]?.array ?? []) + [hook.handler]); groups[index] = .object(group)
        } else {
            var group = hook.group; group["hooks"] = .array([hook.handler]); groups.append(.object(group))
        }
        events[hook.event] = .array(groups); root["hooks"] = .object(events)
    }
    public func serialized() throws -> Data {
        if let toml {
            toml["hooks"] = try Self.tomlValue(root["hooks"] ?? .object([:]))
            let data = Data(toml.convert(to: .toml).utf8)
            _ = try Configuration(data: data, format: "toml", sourceID: sourceID)
            return data
        }
        return try Codec.encode(JSONValue.object(root), pretty: true)
    }
    public static func empty(format: String, trae: Bool = false) -> Data {
        Data((format == "toml" ? "" : (trae ? "{\"version\":1,\"hooks\":{}}" : "{\"hooks\":{}}" )).utf8)
    }
    private static func tomlValue(_ value: JSONValue) throws -> TOMLValueConvertible {
        switch value {
        case .object(let object):
            let table = TOMLTable()
            for (key, value) in object { table[key] = try tomlValue(value) }
            return table
        case .array(let values):
            let array = TOMLArray()
            for value in values { array.append(try tomlValue(value)) }
            return array
        case .string(let value): return value
        case .integer(let value): return Int(value)
        case .unsigned(let value):
            guard let integer = Int(exactly: value) else { throw HookError("TOML 整数超出支持范围") }; return integer
        case .number(let value): return value
        case .bool(let value): return value
        case .null: throw HookError("TOML 不支持 null；请将此 Hook 导入 JSON 来源")
        }
    }
}
