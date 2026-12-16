import Foundation

public enum Discovery {
    public static let applicationDirectories = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    public static func globals(home: URL = FileManager.default.homeDirectoryForCurrentUser, applications: [URL] = applicationDirectories) -> [Source] {
        var sources: [Source] = []
        for directory in [".trae", ".trae-cn"] {
            sources.append(Source(path: home.appendingPathComponent(directory + "/hooks.json").path, products: [.trae], scope: directory == ".trae" ? "国际版 · 全局" : "国内版 · 全局"))
        }
        for file in ["hooks.json", "config.toml"] { sources.append(Source(path: home.appendingPathComponent(".codex/" + file).path, products: [.codex], scope: "全局")) }
        sources.append(Source(path: home.appendingPathComponent(".claude/settings.json").path, products: [.claude, .trae], scope: "全局 · Trae 可选读取"))
        for client in clients(applications: applications) {
            guard let directory = client.dataFolder, directory.hasPrefix(".trae"), !directory.contains("/") else { continue }
            let source = Source(path: home.appendingPathComponent(directory + "/hooks.json").path, products: [.trae], scope: "全局 · " + client.name)
            if !sources.contains(where: { $0.id == source.id }) { sources.append(source) }
        }
        return sources
    }
    public static func project(_ path: String) -> [Source] {
        let root = URL(fileURLWithPath: path)
        return [(".trae/hooks.json", [Product.trae]), (".codex/hooks.json", [.codex]), (".codex/config.toml", [.codex]), (".claude/settings.json", [.claude, .trae]), (".claude/settings.local.json", [.claude, .trae])].map {
            Source(path: root.appendingPathComponent($0.0).path, products: $0.1, scope: "项目 · " + root.lastPathComponent)
        }
    }
    public static func clients(applications: [URL] = applicationDirectories) -> [ClientInfo] {
        var result: [ClientInfo] = []
        for directory in applications {
            guard let apps = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { continue }
            for app in apps where ["trae", "codex", "claude"].contains(where: { app.lastPathComponent.lowercased().contains($0) }) && app.pathExtension == "app" {
                let bundle = Bundle(url: app)
                var version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
                var dataFolder: String?
                if let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Resources/app/product.json")), let json = try? Codec.decode(JSONValue.self, data) {
                    if let v = json["appVersion"]?.string { version = v }
                    dataFolder = json["dataFolderName"]?.string
                }
                result.append(ClientInfo(name: app.deletingPathExtension().lastPathComponent, version: version, path: app.path, compatibility: "已发现安装 · 运行行为未实测", dataFolder: dataFolder))
            }
        }
        return result
    }
    public static let codexRequirementsPath = "/etc/codex/requirements.toml"
    public static let codexRequirementsDefaultContent = "[features]\nhooks = true\n"
    public static func systemSources() -> [Source] {
        return [Source(path: codexRequirementsPath, products: [.codex], scope: "系统全局", requiresAdmin: FileAccess.requiresAdmin(codexRequirementsPath))]
    }
    public static func readOnlySources(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Source] {
        var result: [Source] = []
        for (directory, product) in [(".claude/plugins/cache", Product.claude), (".codex/plugins/cache", .codex)] {
            let root = home.appendingPathComponent(directory)
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator {
                if enumerator.level > 6 { enumerator.skipDescendants(); continue }
                if url.lastPathComponent == "hooks.json" {
                    result.append(Source(path: url.path, products: [product], scope: "插件文件 · 启用状态未确认", readOnly: true))
                }
            }
        }
        for (path, product) in [("/Library/Application Support/ClaudeCode/managed-settings.json", Product.claude), ("/etc/codex/managed_config.toml", .codex)] where FileManager.default.fileExists(atPath: path) {
            result.append(Source(path: path, products: [product], scope: "组织策略 · 只读", readOnly: true))
        }
        return result
    }
}

public enum ScriptMonitor {
    public static let missing = "文件不存在"
    /// Deliberately accept only simple commands. Never invoke a shell to resolve a path.
    public static func paths(command: String, source: Source, home: URL) -> [String] {
        guard ![";", "|", "&&", "`", "$(", "\n", "<", ">"].contains(where: command.contains) else { return [] }
        let regex = try! NSRegularExpression(pattern: #""([^"]*)"|'([^']*)'|([^\s]+)"#)
        let ns = command as NSString
        let parts = regex.matches(in: command, range: NSRange(location: 0, length: ns.length)).map { match -> String in
            for n in 1...3 where match.range(at: n).location != NSNotFound { return ns.substring(with: match.range(at: n)) }
            return ""
        }
        guard !parts.isEmpty else { return [] }
        let interpreter = ["bash", "sh", "zsh", "python", "python3", "node", "ruby", "perl"].contains(URL(fileURLWithPath: parts[0]).lastPathComponent)
        let token: String
        if interpreter { guard parts.count > 1, !parts[1].hasPrefix("-") else { return [] }; token = parts[1] }
        else { token = parts[0] }
        if !interpreter && !token.contains("/") && !token.hasPrefix("$") && !token.hasPrefix("~") { return [] }
        var expanded = token.replacingOccurrences(of: "${HOME}", with: home.path).replacingOccurrences(of: "$HOME", with: home.path)
        if expanded.hasPrefix("~/") { expanded = home.path + expanded.dropFirst() }
        let config = URL(fileURLWithPath: source.path)
        let project = config.deletingLastPathComponent().deletingLastPathComponent()
        if source.scope.hasPrefix("项目") {
            for variable in ["${CLAUDE_PROJECT_DIR}", "$CLAUDE_PROJECT_DIR", "${TRAE_PROJECT_DIR}", "$TRAE_PROJECT_DIR"] { expanded = expanded.replacingOccurrences(of: variable, with: project.path) }
            if !expanded.hasPrefix("/"), !expanded.contains("$") { expanded = project.appendingPathComponent(expanded).path }
        }
        guard expanded.hasPrefix("/"), !expanded.contains("$") else { return [] }
        // Keep the lexical path, so replacement of a symbolic link is detected on every scan.
        return [URL(fileURLWithPath: expanded).standardizedFileURL.path]
    }
    public static func hashes(_ paths: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in paths { result[path] = try FileAccess.read(path).map(Codec.hash) ?? missing }
        return result
    }
}
