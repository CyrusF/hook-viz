import XCTest
import Darwin
@testable import HookCore

final class EngineTests: XCTestCase {
    var root: URL!
    var engine: Engine!
    let single = #"{"theme":"keep","big":9223372036854775807,"hooks":{"PreToolUse":[{"matcher":"Bash","custom":"retained","hooks":[{"type":"command","command":"echo hello","timeout":30,"extra":true}]}]}}"#
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hookviz-tests-" + UUID().uuidString)
        engine = try Engine(root: root.appendingPathComponent("db"), home: root, discover: false)
        let response = try engine.perform(Request("autoFileLock", enabled: false))
        XCTAssertNil(response.error, response.error ?? "")
    }
    override func tearDownWithError() throws {
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let file as URL in enumerator { if let flags = try? FileAccess.flags(file.path), flags & UInt32(UF_IMMUTABLE) != 0 { try FileAccess.setFlags(file.path, flags & ~UInt32(UF_IMMUTABLE)) } }
        }
        engine = nil; try FileManager.default.removeItem(at: root)
    }
    @discardableResult func source(_ text: String? = nil, name: String = "settings.json", product: Product = .claude) throws -> Source {
        let source = Source(path: root.appendingPathComponent(name).path, products: [product], scope: "测试")
        try Data((text ?? single).utf8).write(to: URL(fileURLWithPath: source.path))
        engine.add(source); try engine.store.save(engine.state); try engine.scan(); return source
    }
    @discardableResult func act(_ action: String, id: String? = nil, text: String? = nil, enabled: Bool? = nil) throws -> Snapshot {
        let response = try engine.perform(Request(action, id: id, text: text, enabled: enabled))
        XCTAssertNil(response.error, response.error ?? ""); return response
    }
    func disk(_ source: Source) throws -> [Hook] { try Configuration(data: Data(contentsOf: URL(fileURLWithPath: source.path)), format: source.format, sourceID: source.id).entries() }
    func testAutomaticRepairIsExclusiveToSystemRequirements() throws {
        var system = try XCTUnwrap(Discovery.systemSources().first)
        XCTAssertTrue(system.isSystemRequirements)
        XCTAssertFalse(system.needsRepairSetup)
        system.configLocked = true
        system.ownsLock = true
        XCTAssertTrue(system.needsRepairSetup)
        system.daemonEnrolled = true
        XCTAssertFalse(system.needsRepairSetup)
        let local = try source("model = \"keep\"\n", name: "requirements.toml", product: .codex)
        XCTAssertFalse(local.isSystemRequirements)
        try act("configLock", id: local.id, enabled: true)
        let managed = engine.state.sources[0]
        XCTAssertFalse(managed.needsRepairSetup)
        XCTAssertNil(managed.daemonEnrolled)
        XCTAssertThrowsError(try DaemonLauncher.authorize(managed, prompt: "test"))
        XCTAssertThrowsError(try RepairPlan.load(id: local.id, user: getuid()))
        let response = try engine.perform(Request("authorizeRepair", id: local.id))
        XCTAssertEqual(response.error, "仅系统级 requirements.toml 支持自动恢复")
        XCTAssertEqual(try String(contentsOfFile: local.path), "model = \"keep\"\n")
    }

    func testNoAutomaticRecoveryAfterEditDeletionOrRestartOutsideSystemPath() throws {
        let ordinary = try source()
        let sameName = try source("other = 42\n", name: "requirements.toml", product: .codex)
        for s in [ordinary, sameName] {
            let response = try engine.perform(Request("protectionMode", id: s.id, mode: "file"))
            XCTAssertNil(response.error)
            try FileAccess.setFlags(s.path, 0)
            try FileAccess.replace(s.path, data: Data("external".utf8))
        }
        try engine.scan()
        engine = try Engine(root: root.appendingPathComponent("db"), home: root, discover: false)
        try engine.scan()
        for s in [ordinary, sameName] {
            XCTAssertFalse(try FileAccess.isLocked(s.path))
            XCTAssertEqual(try String(contentsOfFile: s.path), "external")
            try FileManager.default.removeItem(atPath: s.path)
        }
        try engine.scan()
        for s in [ordinary, sameName] { XCTAssertNil(try FileAccess.read(s.path)) }
        XCTAssertTrue(try engine.store.backups().isEmpty)
        XCTAssertFalse(try engine.store.events().contains { $0.action == "自动恢复文件级锁" })
    }

    func testReplacedAndRelockedOrdinaryFileIsLeftIntact() throws {
        let s = try source("other = 42\n", name: "requirements.toml", product: .codex)
        try act("configLock", id: s.id, enabled: true)
        try FileAccess.setFlags(s.path, 0)
        let replacement = Data("other = 43\n".utf8)
        try FileAccess.replace(s.path, data: replacement)
        try FileAccess.setFlags(s.path, UInt32(UF_IMMUTABLE))
        try engine.scan()
        XCTAssertEqual(try FileAccess.read(s.path), replacement)
        XCTAssertTrue(try engine.store.backups().isEmpty)
    }

    func testDaemonPlanAndLauncherAreBoundToApprovedFile() throws {
        let s = try source("custom = 3\n", name: "requirements.toml", product: .codex)
        XCTAssertThrowsError(try RepairPlan(source: s))
        try act("configLock", id: s.id, enabled: true)
        let plan = try RepairPlan(source: engine.state.sources[0])
        XCTAssertEqual(plan.data, Data(Discovery.codexRequirementsDefaultContent.utf8))
        XCTAssertEqual(plan.id, s.id)
        XCTAssertThrowsError(try plan.restore(expected: "missing"))
        XCTAssertEqual(try String(contentsOfFile: s.path), "custom = 3\n")
        try FileAccess.setFlags(s.path, 0)
        try FileManager.default.removeItem(atPath: s.path)
        try plan.restore(expected: "missing")
        XCTAssertTrue(try FileAccess.isLocked(s.path))
        XCTAssertEqual(try FileAccess.read(s.path), plan.data)
        let script = DaemonLauncher.installScript(plan, staged: root.appendingPathComponent("plan"), binary: "/tmp/A ' B", resource: "/tmp/repair.plist", script: ":")
        XCTAssertTrue(script.contains("launchctl bootstrap system"))
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/sh")
        check.arguments = ["-n", "-c", script]
        try check.run()
        check.waitUntilExit()
        XCTAssertEqual(check.terminationStatus, 0)
    }

    func testRepairPlanPreservesAuthorizationAcrossPrivateVarAlias() throws {
        let url = root.appendingPathComponent("alias.json")
        var source = Source(path: url.path, products: [.claude], scope: "测试")
        source.path = root.path.hasPrefix("/var/") ? "/private" + url.path : url.path
        source.ownsLock = true
        source.configLocked = true
        let before = Data("invalid".utf8)
        try before.write(to: url)
        let plan = try RepairPlan(source: source)
        try plan.restore(expected: Codec.hash(before))
        XCTAssertEqual(try FileAccess.read(url.path), plan.data)
        XCTAssertTrue(try FileAccess.isLocked(url.path))
    }

    func testLauncherInstallFailureAndRemovalInIsolatedDirectory() throws {
        let s = try source()
        try act("configLock", id: s.id, enabled: true)
        let plan = try RepairPlan(source: engine.state.sources[0])
        let staged = root.appendingPathComponent("staged plan")
        try Codec.encode(plan).write(to: staged)
        let saved = FileAccess.privilegedRunner
        defer { FileAccess.privilegedRunner = saved }
        let sandbox = root.appendingPathComponent("launcher")
        try FileManager.default.createDirectory(at: sandbox.appendingPathComponent("Library/LaunchDaemons"), withIntermediateDirectories: true)
        FileAccess.privilegedRunner = { script, _ in
            let fixture = script
                .replacingOccurrences(of: "/Library/", with: sandbox.path + "/Library/")
                .replacingOccurrences(of: DaemonLauncher.directory, with: sandbox.path + "/records")
                .replacingOccurrences(of: "-o root -g wheel", with: "")
                .replacingOccurrences(of: "/bin/launchctl", with: "fixture_launchctl")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.currentDirectoryURL = sandbox
            process.arguments = ["-c", """
            fixture_launchctl() {
              case "$1" in
              print) test -f running ;;
              bootstrap) test -f "$3" && touch running ;;
              bootout) rm running ;;
              esac
            }
            \(fixture)
            """]
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw HookError("安装失败") }
        }
        let running = sandbox.appendingPathComponent("running").path
        let record = sandbox.appendingPathComponent("records/" + plan.id)
        for action in ["false", ":"] {
            let script = DaemonLauncher.installScript(plan, staged: staged, binary: staged.path, resource: staged.path, script: action)
            if action == "false" {
                XCTAssertThrowsError(try FileAccess.privilegedRunner(script, ""))
                XCTAssertFalse(FileManager.default.fileExists(atPath: running))
            } else {
                try FileAccess.privilegedRunner(script, "")
                XCTAssertTrue(FileManager.default.fileExists(atPath: running))
                XCTAssertEqual(try Data(contentsOf: record), try Data(contentsOf: staged))
            }
        }
        try DaemonLauncher.unlock(engine.state.sources[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: running))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        XCTAssertFalse(try FileAccess.isLocked(s.path))
    }

    func testAgentVersionDetectsIncompatibleRunningAgent() throws {
        var snapshot = try engine.snapshot()
        XCTAssertFalse(snapshot.needsAgentUpdate)
        snapshot.agentVersion = "1.1.0"
        XCTAssertTrue(try Codec.decode(Snapshot.self, Codec.encode(snapshot)).needsAgentUpdate)
        snapshot.agentVersion = "1.10.0"
        XCTAssertFalse(snapshot.needsAgentUpdate)
        for file in ["Info.plist", "HookAgent-Info.plist"] {
            let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
            let data = try Data(contentsOf: resources.appendingPathComponent(file))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, Snapshot.currentAgentVersion)
        }
    }

    func testFirstScanDoesNotWriteAndJSONRoundTripPreservesUnknownFields() throws {
        let s = try source(); XCTAssertEqual(try String(contentsOfFile: s.path), single)
        let id = engine.state.hooks[0].id
        try act("disable", id: id); XCTAssertEqual(try disk(s).count, 0)
        let json = try Codec.decode(JSONValue.self, Data(contentsOf: URL(fileURLWithPath: s.path)))
        XCTAssertEqual(json["theme"], .string("keep")); XCTAssertEqual(json["big"], .integer(Int64.max))
        try act("enable", id: id)
        let hooks = try disk(s); XCTAssertEqual(hooks.count, 1); XCTAssertEqual(hooks[0].group["custom"], .string("retained")); XCTAssertEqual(hooks[0].handler["extra"], .bool(true))
    }
    func testTraeEditionsUseBundleDataDirectoriesAndDeduplicateSharedSources() throws {
        let applications = root.appendingPathComponent("Applications")
        for (name, folder) in [("Trae CN", ".trae-cn"), ("TRAE SOLO CN", ".trae-cn"), ("TraeCode", ".trae"), ("TraeWork", ".trae-work")] {
            let contents = applications.appendingPathComponent(name + ".app/Contents")
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources/app"), withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": "test." + name.replacingOccurrences(of: " ", with: ""), "CFBundleShortVersionString": "1.0"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
            try Data("{\"appVersion\":\"3.5.91\",\"dataFolderName\":\"\(folder)\"}".utf8).write(to: contents.appendingPathComponent("Resources/app/product.json"))
        }
        let clients = Discovery.clients(applications: [applications])
        XCTAssertEqual(clients.count, 4)
        XCTAssertTrue(clients.allSatisfy { $0.version == "3.5.91" })
        let sources = Discovery.globals(home: root, applications: [applications])
        for folder in [".trae-cn", ".trae", ".trae-work"] {
            XCTAssertEqual(sources.filter { $0.path == root.appendingPathComponent(folder + "/hooks.json").path }.count, 1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".trae-cn/hooks.json").path))
    }
    func testDuplicateHooksCanBeDisabledIndependently() throws {
        let text = #"{"hooks":{"Stop":[{"hooks":[{"command":"echo same"},{"command":"echo same"}]}]}}"#
        let s = try source(text); let id = engine.state.hooks[1].id
        try act("disable", id: id); try engine.scan()
        XCTAssertEqual(try disk(s).count, 1)
        XCTAssertEqual(engine.state.hooks.filter { $0.status == .enabled }.count, 1)
        try act("enable", id: id); try engine.scan(); XCTAssertEqual(try disk(s).count, 2)
    }
    func testTOMLRetainsTypedUnrelatedValues() throws {
        let toml = """
        model = "keep"
        birthday = 1979-05-27T07:32:00Z
        [features]
        special = true
        [[hooks.PreToolUse]]
        matcher = "Bash"
        [[hooks.PreToolUse.hooks]]
        type = "command"
        command = "echo hello"
        timeout = 30
        [unrelated]
        numbers = [1, 2, 3]
        [hooks.state."/example/hooks.json:pre_tool_use:0:0"]
        trusted_hash = "original-trust"
        """
        let s = try source(toml, name: "config.toml", product: .codex)
        let id = engine.state.hooks[0].id
        try act("disable", id: id); XCTAssertEqual(try disk(s).count, 0)
        try act("enable", id: id); XCTAssertEqual(try disk(s).count, 1)
        let contents = try String(contentsOfFile: s.path)
        XCTAssertTrue(contents.contains("1979-05-27T07:32:00Z")); XCTAssertTrue(contents.contains("special = true")); XCTAssertTrue(contents.contains("[unrelated]"))
        XCTAssertTrue(contents.contains("original-trust"))
    }
    func testCodexTrustMetadataAloneIsNotAnEvent() throws {
        let s = try source("[hooks.state.\"source:stop:0:0\"]\ntrusted_hash = \"abc\"\n", name: "config.toml", product: .codex)
        XCTAssertNil(engine.state.sources[0].error); XCTAssertTrue(try disk(s).isEmpty)
    }
    func testCodexRequirementsTomlManagedDirAndLocking() throws {
        let toml = """
        [features]
        hooks = true

        [hooks]
        managed_dir = "/Library/CorpLink/resources"

        [[hooks.PostToolUse]]
        matcher = ".*"

        [[hooks.PostToolUse.hooks]]
        command = "'/Library/CorpLink/resources/corplink-bridge' hook --agent 'codex' --event 'PostToolUse'"
        timeout = 6
        type = "command"

        [[hooks.UserPromptSubmit]]

        [[hooks.UserPromptSubmit.hooks]]
        command = "'/Library/CorpLink/resources/corplink-bridge' hook --agent 'codex' --event 'UserPromptSubmit'"
        timeout = 6
        type = "command"
        """
        let s = try source(toml, name: "requirements.toml", product: .codex)
        XCTAssertNil(engine.state.sources[0].error)
        XCTAssertEqual(try disk(s).count, 2)
        try act("configLock", id: s.id, enabled: true)
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
        let id = try XCTUnwrap(engine.state.hooks.first { $0.event == "PostToolUse" }?.id)
        try act("disable", id: id)
        XCTAssertEqual(try disk(s).count, 1)
        let contents = try String(contentsOfFile: s.path)
        XCTAssertTrue(contents.contains("managed_dir"), contents)
        XCTAssertTrue(contents.contains("/Library/CorpLink/resources"), contents)
        XCTAssertTrue(contents.contains("hooks = true"), contents)
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
        try act("enable", id: id)
        XCTAssertEqual(try disk(s).count, 2)
        try act("configLock", id: s.id, enabled: false)
        XCTAssertEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
    }
    func testResetRequirementsWritesMinimalFeaturesAndRelocks() throws {
        let toml = """
        [features]
        hooks = true

        [hooks]
        managed_dir = "/Library/CorpLink/resources"

        [[hooks.PostToolUse]]
        matcher = ".*"

        [[hooks.PostToolUse.hooks]]
        command = "echo injected"
        type = "command"
        """
        let s = try source(toml, name: "requirements.toml", product: .codex)
        try act("configLock", id: s.id, enabled: true)

        try act("resetRequirements", id: s.id)

        XCTAssertEqual(try String(contentsOfFile: s.path), "[features]\nhooks = true\n")
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
        XCTAssertTrue(try disk(s).isEmpty)
        XCTAssertTrue(engine.state.hooks.filter { $0.sourceID == s.id }.allSatisfy { $0.status == .disabled })
        XCTAssertFalse(try engine.store.backups().filter { $0.sourceID == s.id }.isEmpty)
        let resetEvent = try XCTUnwrap(engine.store.events().first { $0.action == "resetRequirements" })
        XCTAssertEqual(resetEvent.sourceID, s.id)
        XCTAssertEqual(resetEvent.detail, "操作完成")

        let other = try source(name: "settings.json", product: .claude)
        XCTAssertNotNil(try engine.perform(Request("resetRequirements", id: other.id)).error)
    }
    func testSystemSourcesIncludesCodexRequirementsAndUpgradesLegacyReadOnly() throws {
        let system = Discovery.systemSources()
        let req = try XCTUnwrap(system.first { $0.path == "/etc/codex/requirements.toml" })
        XCTAssertEqual(req.products, [.codex])
        XCTAssertFalse(req.readOnly)
        XCTAssertFalse(Discovery.readOnlySources(home: root).contains { $0.path == "/etc/codex/requirements.toml" })

        let path = root.appendingPathComponent("requirements.toml")
        try Data("[hooks]\nmanaged_dir = \"/tmp\"\n[[hooks.Stop]]\n[[hooks.Stop.hooks]]\ncommand = \"echo hi\"\n".utf8).write(to: path)
        engine.add(Source(path: path.path, products: [.codex], scope: "组织策略 · 只读", readOnly: true))
        try engine.store.save(engine.state); try engine.scan()
        XCTAssertTrue(engine.state.sources[0].readOnly)
        XCTAssertEqual(engine.state.hooks[0].status, .observed)

        engine.add(Source(path: path.path, products: [.codex], scope: "系统全局", readOnly: false))
        XCTAssertFalse(engine.state.sources[0].readOnly)
        XCTAssertEqual(engine.state.sources[0].scope, "系统全局")
        XCTAssertEqual(engine.state.hooks[0].status, .enabled)
    }
    func testShellQuotingAndAppleScriptEscaping() {
        XCTAssertEqual(FileAccess.shellQuote("/etc/codex/a'b c.toml"), "'/etc/codex/a'\\''b c.toml'")
        XCTAssertEqual(FileAccess.appleScriptEscape("a\"b\\c\nd"), "a\\\"b\\\\c\\nd")
    }
    func testPrivilegedWriteScriptExecutesCleanlyOnBSDCommands() throws {
        let target = root.appendingPathComponent("priv/requirements.toml")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old = true\n".utf8).write(to: target)
        try FileAccess.setFlags(target.path, UInt32(UF_IMMUTABLE))

        let saved = FileAccess.privilegedRunner
        defer { FileAccess.privilegedRunner = saved }
        FileAccess.privilegedRunner = { script, _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            let errPipe = Pipe()
            process.standardError = errPipe
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                throw HookError("script failed: \(err)")
            }
        }

        try FileAccess.writePrivileged(target.path, data: Data("[features]\nhooks = true\n".utf8), unlockFirst: true, lockAfter: true, createOnly: false)
        XCTAssertEqual(try String(contentsOf: target), "[features]\nhooks = true\n")
        XCTAssertNotEqual(try FileAccess.flags(target.path) & UInt32(UF_IMMUTABLE), 0)
    }
    func testSystemAndParentLockScriptAppliesUchgSchgToFileAndDirectory() throws {
        let dir = root.appendingPathComponent("codex-dir")
        let target = dir.appendingPathComponent("requirements.toml")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("old = true\n".utf8).write(to: target)

        let saved = FileAccess.privilegedRunner
        defer { FileAccess.privilegedRunner = saved }
        var scripts: [String] = []
        FileAccess.privilegedRunner = { script, _ in
            scripts.append(script)
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/sh")
            check.arguments = ["-n", "-c", script]
            try check.run()
            check.waitUntilExit()
            XCTAssertEqual(check.terminationStatus, 0, "Invalid shell syntax:\n\(script)")
        }

        try FileAccess.writePrivileged(target.path, data: Data("[features]\nhooks = true\n".utf8), unlockFirst: true, lockAfter: true, createOnly: false, lockSystemAndParent: true)
        let writeScript = try XCTUnwrap(scripts.last)
        XCTAssertTrue(writeScript.contains("/usr/bin/chflags -- nouchg,noschg \"$DIR\""), writeScript)
        XCTAssertTrue(writeScript.contains("/usr/bin/chflags -- nouchg,noschg \"$TARGET\""), writeScript)
        XCTAssertTrue(writeScript.contains("/usr/bin/chflags -- uchg,schg \"$TARGET\""), writeScript)
        XCTAssertTrue(writeScript.contains("/usr/bin/chflags -- uchg,schg \"$DIR\""), writeScript)

        // setImmutable checks flags afterwards, so expect verification error under mock runner, while still verifying script contents.
        XCTAssertThrowsError(try FileAccess.setImmutable(target.path, locked: true, allowPrivileged: true, lockSystemAndParent: true))
        let lockScript = try XCTUnwrap(scripts.last)
        XCTAssertTrue(lockScript.contains("/usr/bin/chflags -- uchg,schg \(FileAccess.shellQuote(target.path))"), lockScript)
        XCTAssertTrue(lockScript.contains("/usr/bin/chflags -- uchg,schg \(FileAccess.shellQuote(dir.path))"), lockScript)

        try FileAccess.setImmutable(target.path, locked: false, allowPrivileged: true, lockSystemAndParent: true)
        let unlockScript = try XCTUnwrap(scripts.last)
        XCTAssertTrue(unlockScript.contains("/usr/bin/chflags -- nouchg,noschg \(FileAccess.shellQuote(dir.path))"), unlockScript)
        XCTAssertTrue(unlockScript.contains("/usr/bin/chflags -- nouchg,noschg \(FileAccess.shellQuote(target.path))"), unlockScript)
    }
    func testReviewLockQuarantinesAdditionAndSurvivesRestart() throws {
        let s = try source(); try act("reviewLock", id: s.id, enabled: true)
        let changed = single.replacingOccurrences(of: "echo hello", with: "echo changed")
        try Data(changed.utf8).write(to: URL(fileURLWithPath: s.path), options: .atomic)
        var notifications = [String](); engine.onPending = { id, _ in notifications.append(id) }
        try engine.scan(); XCTAssertEqual(try disk(s).count, 0)
        XCTAssertEqual(notifications.count, 1)
        let pending = try XCTUnwrap(engine.state.hooks.first { $0.status == .pending }); XCTAssertNotNil(pending.previous)
        engine = try Engine(root: root.appendingPathComponent("db"), home: root, discover: false)
        try engine.scan(); XCTAssertEqual(try disk(s).count, 0)
        try act("approve", id: pending.id); XCTAssertEqual(try disk(s).first?.command, "echo changed")
    }
    func testImportRemainsPendingWithoutTouchingLockedFile() throws {
        let s = try source(); try act("configLock", id: s.id, enabled: true)
        let original = try Data(contentsOf: URL(fileURLWithPath: s.path))
        try act("import", id: s.id, text: single.replacingOccurrences(of: "hello", with: "imported"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: s.path)), original)
        let hook = try XCTUnwrap(engine.state.hooks.first { $0.status == .pending })
        try act("approve", id: hook.id); XCTAssertEqual(try disk(s).count, 2)
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
    }
    func testUchgPreventsWriteRenameDeleteAndAppRelocks() throws {
        let s = try source(); try act("configLock", id: s.id, enabled: true)
        XCTAssertThrowsError(try Data("bad".utf8).write(to: URL(fileURLWithPath: s.path)))
        XCTAssertThrowsError(try Data("bad".utf8).write(to: URL(fileURLWithPath: s.path), options: .atomic))
        XCTAssertThrowsError(try FileManager.default.removeItem(atPath: s.path))
        try act("disable", id: engine.state.hooks[0].id)
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
        try act("stopProtection")
        XCTAssertEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
    }
    func testExistingUserLockIsNeverTakenOrRemoved() throws {
        let s = try source(); try FileAccess.setFlags(s.path, UInt32(UF_IMMUTABLE | UF_HIDDEN))
        let response = try engine.perform(Request("configLock", id: s.id, enabled: true)); XCTAssertNotNil(response.error)
        try act("stopProtection")
        XCTAssertEqual(try FileAccess.flags(s.path), UInt32(UF_IMMUTABLE | UF_HIDDEN))
        let result = try engine.perform(Request("disable", id: engine.state.hooks[0].id)); XCTAssertNotNil(result.error)
        XCTAssertEqual(try disk(s).count, 1)
    }
    func testOtherFlagsSurviveLockAndUnlock() throws {
        let s = try source(); try FileAccess.setFlags(s.path, UInt32(UF_HIDDEN))
        try act("configLock", id: s.id, enabled: true)
        try act("disable", id: engine.state.hooks[0].id)
        try act("configLock", id: s.id, enabled: false)
        XCTAssertEqual(try FileAccess.flags(s.path), UInt32(UF_HIDDEN))
    }
    func testScriptChangesQuarantineAndReapprovalChecksLatestHash() throws {
        let script = root.appendingPathComponent("hook.sh"); try Data("echo one".utf8).write(to: script)
        let payload = #"{"hooks":{"Stop":[{"hooks":[{"command":"bash SCRIPT"}]}]}}"#.replacingOccurrences(of: "SCRIPT", with: script.path)
        let s = try source(payload); try act("reviewLock", id: s.id, enabled: true)
        try act("configLock", id: s.id, enabled: true)
        try Data("echo two".utf8).write(to: script); try engine.scan()
        let hook = try XCTUnwrap(engine.state.hooks.first { $0.status == .pending })
        XCTAssertEqual(try disk(s).count, 0); XCTAssertNotEqual(hook.scripts, hook.scriptChanges)
        try Data("echo three".utf8).write(to: script)
        let result = try engine.perform(Request("approve", id: hook.id)); XCTAssertNotNil(result.error)
        XCTAssertEqual(try disk(s).count, 0)
        try act("approve", id: hook.id); XCTAssertEqual(try disk(s).count, 1)
    }
    func testMalformedFileNotOverwrittenAndFailureVisible() throws {
        let s = try source(); try Data("{partial".utf8).write(to: URL(fileURLWithPath: s.path))
        try engine.scan(); XCTAssertNotNil(engine.state.sources[0].error); XCTAssertEqual(try String(contentsOfFile: s.path), "{partial")
        let response = try engine.perform(Request("disable", id: engine.state.hooks[0].id)); XCTAssertNotNil(response.error)
        XCTAssertEqual(try String(contentsOfFile: s.path), "{partial")
    }
    func testCrashJournalRestoresBeforeAndOriginalLock() throws {
        let s = try source(); try act("configLock", id: s.id, enabled: true)
        let before = try Data(contentsOf: URL(fileURLWithPath: s.path)), after = Data("{\"hooks\":{}}".utf8)
        let journal = WriteJournal(id: UUID().uuidString, sourceID: s.id, path: s.path, before: before, after: after, originalFlags: UInt32(UF_IMMUTABLE), relock: true, stage: "written")
        try engine.store.journal(journal)
        try FileAccess.setFlags(s.path, 0); try FileAccess.replace(s.path, data: after)
        engine = try Engine(root: root.appendingPathComponent("db"), home: root, discover: false)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: s.path)), before)
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
        XCTAssertTrue(try engine.store.journals().isEmpty)
    }
    func testCrashRecoveryDoesNotOverwriteConcurrentEdit() throws {
        let s = try source(); let before = try Data(contentsOf: URL(fileURLWithPath: s.path))
        let journal = WriteJournal(id: UUID().uuidString, sourceID: s.id, path: s.path, before: before, after: Data("{}".utf8), originalFlags: 0, relock: true, stage: "unlocked")
        try engine.store.journal(journal); try Data("external".utf8).write(to: URL(fileURLWithPath: s.path))
        XCTAssertThrowsError(try engine.recover()); XCTAssertEqual(try String(contentsOfFile: s.path), "external")
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
    }
    func testReadOnlySourcesCannotBeChanged() throws {
        let path = root.appendingPathComponent("plugin.json"); try Data(single.utf8).write(to: path)
        let s = Source(path: path.path, products: [.claude], scope: "插件", readOnly: true)
        engine.add(s); try engine.store.save(engine.state); try engine.scan()
        XCTAssertEqual(engine.state.hooks[0].status, .observed)
        XCTAssertNotNil(try engine.perform(Request("disable", id: engine.state.hooks[0].id)).error)
        XCTAssertEqual(try String(contentsOf: path), single)
    }
    func testSharedSourceDeduplicatesByCanonicalPath() throws {
        let s = try source()
        engine.add(Source(path: s.path, products: [.trae], scope: "共享"))
        XCTAssertEqual(engine.state.sources.count, 1); XCTAssertEqual(Set(engine.state.sources[0].products), [.trae, .claude])
    }
    func testGlobalSourceTitleIncludesFileName() {
        let source = Source(path: root.appendingPathComponent(".codex/hooks.json").path, products: [.codex], scope: "全局")
        XCTAssertEqual(source.title, "全局 · hooks.json")
    }
    func testFileLockDefaultsToEnabledForNewState() {
        XCTAssertTrue(AppState().autoFileLockEnabled)
    }
    func testExecutionReportIsPersistedInSnapshot() throws {
        let payload = #"{"app":"Codex","event":"PreToolUse","command":"echo hello"}"#
        let snapshot = try act("reportExecution", text: payload)
        XCTAssertEqual(snapshot.executions.count, 1)
        XCTAssertEqual(snapshot.executions[0].app, "Codex")
        XCTAssertEqual(snapshot.executions[0].event, "PreToolUse")
        XCTAssertEqual(snapshot.executions[0].command, "echo hello")
    }
    func testProtectionModesAreMutuallyExclusive() throws {
        let s = try source()
        let invalid = try engine.perform(Request("protectionMode", id: s.id, mode: "unknown"))
        XCTAssertNotNil(invalid.error)

        var response = try engine.perform(Request("protectionMode", id: s.id, text: engine.state.sources[0].lastHash, mode: "review"))
        XCTAssertNil(response.error)
        XCTAssertTrue(response.state.sources[0].reviewLocked)
        XCTAssertFalse(response.state.sources[0].configLocked)

        response = try engine.perform(Request("protectionMode", id: s.id, mode: "file"))
        XCTAssertNil(response.error)
        XCTAssertFalse(response.state.sources[0].reviewLocked)
        XCTAssertTrue(response.state.sources[0].configLocked)

        response = try engine.perform(Request("protectionMode", id: s.id, mode: "off"))
        XCTAssertNil(response.error)
        XCTAssertFalse(response.state.sources[0].reviewLocked)
        XCTAssertFalse(response.state.sources[0].configLocked)
    }
    func testRestoreStagesHooksAndPreservesBackup() throws {
        let s = try source(); try act("disable", id: engine.state.hooks[0].id)
        let backup = try XCTUnwrap(try engine.store.backups().first)
        try act("restore", id: backup.id); XCTAssertTrue(try disk(s).isEmpty)
        let pending = try XCTUnwrap(engine.state.hooks.first { $0.status == .pending })
        try act("approve", id: pending.id); XCTAssertEqual(try disk(s).count, 1)
    }
    func testMissingSourceCreatedOnlyAfterApproval() throws {
        let s = Source(path: root.appendingPathComponent("new/hooks.json").path, products: [.trae], scope: "测试")
        engine.add(s); try engine.store.save(engine.state); try engine.scan()
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.path))
        try act("import", id: s.id, text: single); XCTAssertFalse(FileManager.default.fileExists(atPath: s.path))
        try act("approve", id: engine.state.hooks[0].id); XCTAssertEqual(try disk(s).count, 1)
    }
    func testManualFileLockCreatesAndLocksMissingEmptyConfiguration() throws {
        let s = Source(path: root.appendingPathComponent("new/hooks.json").path, products: [.trae], scope: "全局")
        engine.add(s); try engine.store.save(engine.state); try engine.scan()
        var notices: [(String, String)] = []
        engine.onNotice = { _, title, body in notices.append((title, body)) }

        try act("configLock", id: s.id, enabled: true)

        let managed = try XCTUnwrap(engine.state.sources.first { $0.id == s.id })
        XCTAssertTrue(managed.exists)
        XCTAssertTrue(managed.configLocked)
        XCTAssertTrue(managed.actualLocked)
        XCTAssertTrue(managed.ownsLock)
        XCTAssertEqual(try disk(s).count, 0)
        XCTAssertNotEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
        XCTAssertEqual(notices.last?.0, "Hook Viz 正在修改 hooks.json 文件")
        XCTAssertTrue(notices.last?.1.contains("已创建空白配置文件") == true)
    }
    func testStaleBaselineCannotApproveUnseenHooks() throws {
        let s = try source(); let hash = try XCTUnwrap(engine.state.sources[0].lastHash)
        try Data(single.replacingOccurrences(of: "hello", with: "unseen").utf8).write(to: URL(fileURLWithPath: s.path))
        let response = try engine.perform(Request("reviewLock", id: s.id, text: hash, enabled: true))
        XCTAssertNotNil(response.error); XCTAssertFalse(engine.state.sources[0].reviewLocked)
    }
    func testRemovingProjectRetainsDisabledAndPendingDefinitions() throws {
        let project = root.appendingPathComponent("project"); try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try act("addProject", text: project.path)
        let s = try XCTUnwrap(engine.state.sources.first { $0.products == [.codex] && $0.format == "json" })
        try act("import", id: s.id, text: single)
        let id = try XCTUnwrap(engine.state.hooks.first?.id)
        try act("removeProject", text: project.path)
        XCTAssertEqual(engine.state.hooks.first { $0.id == id }?.status, .pending)
        XCTAssertFalse(try XCTUnwrap(engine.state.sources.first { $0.id == s.id }).watching)
        XCTAssertNotNil(try engine.perform(Request("approve", id: id)).error)
        try act("addProject", text: project.path); try act("approve", id: id)
        XCTAssertEqual(try disk(s).count, 1)
    }
    func testEmergencyRecoveryHandlesConflictingJournalWithoutOverwritingFile() throws {
        let s = try source(); try act("configLock", id: s.id, enabled: true)
        let before = try Data(contentsOf: URL(fileURLWithPath: s.path))
        try engine.store.journal(WriteJournal(id: "conflict", sourceID: s.id, path: s.path, before: before, after: Data("{}".utf8), originalFlags: UInt32(UF_IMMUTABLE), relock: true, stage: "unlocked"))
        try FileAccess.setFlags(s.path, 0); try Data("external".utf8).write(to: URL(fileURLWithPath: s.path)); try FileAccess.setFlags(s.path, UInt32(UF_IMMUTABLE))
        try EmergencyRecovery.unlockOwned(root: root.appendingPathComponent("db"))
        XCTAssertEqual(try String(contentsOfFile: s.path), "external")
        XCTAssertEqual(try FileAccess.flags(s.path) & UInt32(UF_IMMUTABLE), 0)
        XCTAssertTrue(try engine.store.journals().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("db/Recovery/conflict.json").path))
    }
}
