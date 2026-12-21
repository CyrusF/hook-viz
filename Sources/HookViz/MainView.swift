import SwiftUI
import Charts
import HookCore
import ServiceManagement

extension Color {
    static let accentGreen = Color(red: 0.16, green: 0.40, blue: 0.32)
    static let ink = Color(red: 0.12, green: 0.19, blue: 0.17)
    static let canvas = Color(red: 0.96, green: 0.965, blue: 0.95)
}

struct Confirmation: Identifiable {
    let id = UUID(); var title: String; var detail: String; var action: () -> Void
}

private struct FileResetChartEntry: Identifiable {
    let start: Date
    let kind: String
    let count: Int
    var id: String { "\(start.timeIntervalSince1970)-\(kind)" }
}

private enum HistoryChartRange: String, CaseIterable, Identifiable {
    case twentyFourHours = "24hr"
    case sevenDays = "7d"
    case thirtyDays = "30d"
    var id: String { rawValue }
}

private struct ExecutionChartEntry: Identifiable {
    let start: Date
    let count: Int
    var id: Date { start }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    @State private var selectedHook: Hook?
    @State private var importing = false
    @State private var confirmation: Confirmation?
    @State private var sourceFilter: String?
    @State private var selectedBackup: Backup?
    @State private var fileResetChartRange: HistoryChartRange = .twentyFourHours
    private let pages = [("总览","square.grid.2x2"),("Trae","sparkles"),("Codex","terminal"),("Claude","asterisk"),("待审核","tray"),("变更记录","clock.arrow.circlepath"),("设置","slider.horizontal.3")]
    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 208)
            Divider()
            VStack(spacing: 0) {
                header
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 25) {
                        if model.demo { notice("只读界面预览 · 当前展示示例数据", icon: "eye") }
                        if !model.connected { connectionPanel }
                        if let error = model.connectionError { notice(error, icon: "exclamationmark.triangle") }
                        if model.page == "总览" { overview }
                        else if model.page == "设置" { settings }
                        else if model.page == "变更记录" { history }
                        else { hookPage }
                    }.padding(30)
                }
                footer
            }.background(Color.canvas)
        }
        .preferredColorScheme(.light)
        .sheet(item: $selectedHook) { HookDetail(model: model, initial: $0) }
        .sheet(isPresented: $importing) { ImportView(model: model, preferred: Product(rawValue: model.page)) }
        .sheet(item: $selectedBackup) { BackupDetail(model: model, backup: $0) }
        .sheet(item: $confirmation) { item in
            VStack(alignment: .leading, spacing: 20) {
                Text(item.title).font(.title2.bold())
                ScrollView { Text(item.detail).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 300)
                HStack { Spacer(); Button("取消") { confirmation = nil }; Button("确认") { item.action(); confirmation = nil }.buttonStyle(.borderedProminent) }
            }.padding(28).frame(width: 530)
        }
        .alert("操作未完成", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) { Button("知道了") { model.error = nil } } message: { Text(model.error ?? "") }
        .onChange(of: model.page) { _, _ in sourceFilter = nil; model.query = "" }
        .onChange(of: model.focusHookID) { _, id in selectedHook = model.snapshot.state.hooks.first { $0.id == id } }
        .onChange(of: model.snapshot.state.lastScan) { _, _ in
            if let id = model.focusHookID, selectedHook == nil { selectedHook = model.snapshot.state.hooks.first { $0.id == id } }
        }
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "shield.lefthalf.filled").font(.system(size: 29)).foregroundStyle(Color.accentGreen)
                VStack(alignment: .leading, spacing: 2) { Text("Hook Viz").font(.system(size: 20, weight: .bold)); Text("本地 HOOK 管理").font(.system(size: 9, weight: .medium)).tracking(1.4).foregroundStyle(.secondary) }
            }.padding(.horizontal, 23).padding(.top, 35).padding(.bottom, 37)
            ForEach(pages.indices, id: \.self) { index in
                if index == 1 || index == 4 { Text(index == 1 ? "客户端" : "保护中心").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 26).padding(.top, 23).padding(.bottom, 10) }
                let page = pages[index]
                Button { model.page = page.0 } label: {
                    HStack(spacing: 12) {
                        Image(systemName: page.1).font(.system(size: 16)).frame(width: 21)
                        Text(page.0).font(.system(size: 13, weight: model.page == page.0 ? .semibold : .regular))
                        Spacer()
                        if page.0 == "待审核" && !model.pending.isEmpty { Text("\(model.pending.count)").font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 2).background(Color.orange.opacity(0.15), in: Capsule()) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .foregroundStyle(model.page == page.0 ? Color.accentGreen : Color.ink.opacity(0.75)).padding(.horizontal, 13).padding(.vertical, 11)
                        .background(model.page == page.0 ? Color.accentGreen.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).frame(maxWidth: .infinity).padding(.horizontal, 12).padding(.bottom, 3)
            }
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                Label(model.connected ? "后台已连接" : "后台未运行", systemImage: model.connected ? "circle.fill" : "circle").font(.system(size: 11)).foregroundStyle(model.connected ? Color.accentGreen : .secondary)
                Text(model.demo ? "界面预览" : "当前用户 · " + NSUserName()).font(.system(size: 10)).foregroundStyle(.secondary)
                Text("数据保存在这台 Mac 上").font(.system(size: 10)).foregroundStyle(.secondary)
            }.padding(24)
        }.frame(maxHeight: .infinity).background(Color.white)
    }
    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(model.page).font(.system(size: 24, weight: .semibold)).foregroundStyle(Color.ink)
                Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Button { model.send(Request("scan")) } label: { Image(systemName: "arrow.clockwise") }.help("重新扫描").disabled(!model.connected || model.busy)
            Button { importing = true } label: { Label("导入 Hook", systemImage: "plus") }.buttonStyle(.borderedProminent).disabled(!model.connected || model.busy)
        }.padding(.horizontal, 30).padding(.top, 28).padding(.bottom, 23).background(.white)
    }
    private var subtitle: String {
        switch model.page {
        case "总览": return "看清每一条 Hook，掌握每一次变化。"
        case "待审核": return "未批准的 Hook 持续禁用，确认后才写入配置。"
        case "变更记录": return "检查操作记录、配置备份与恢复结果。"
        case "设置": return "配置后台运行、通知和受管项目。"
        default: return "独立管理配置来源、启用状态与两层保护。"
        }
    }
    private var footer: some View {
        HStack {
            Image(systemName: "internaldrive"); Text("仅本机 · 无云端同步")
            Spacer()
            if let date = model.snapshot.state.lastScan { Text("上次核对 " + date.formatted(date: .omitted, time: .standard)) }
        }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 30).padding(.vertical, 12)
    }
    private var connectionPanel: some View {
        HStack(spacing: 18) {
            Image(systemName: "powerplug").font(.largeTitle).foregroundStyle(Color.accentGreen)
            VStack(alignment: .leading, spacing: 7) { Text("开启后台，开始管理 Hooks").font(.headline); Text("首次扫描不会修改配置。关闭窗口后，后台仍可持续监测。").font(.caption).foregroundStyle(.secondary) }
            Spacer(); Button("启用后台服务") { model.start() }.buttonStyle(.borderedProminent)
        }.padding(23).card()
    }
    private var overview: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .top, spacing: 24) {
                Image(systemName: "shield.lefthalf.filled").font(.system(size: 54, weight: .light)).foregroundStyle(Color.accentGreen).padding(8)
                VStack(alignment: .leading, spacing: 10) {
                    Text(protectionTitle).font(.system(size: 25, weight: .semibold)).foregroundStyle(Color.ink)
                    Text("文件级锁保护文件，仅hook锁管理变更。\n实际保护范围以各来源的状态为准。").font(.system(size: 13)).foregroundStyle(.secondary).lineSpacing(5)
                    HStack(spacing: 10) { statusBadge("本地管理", color: .accentGreen); statusBadge("\(model.snapshot.state.sources.filter { $0.configLocked && $0.actualLocked && $0.error == nil }.count) 个文件已锁定", color: .accentGreen) }.padding(.top, 6)
                }
                Spacer()
                Text("PROTECTION\nOVERVIEW").font(.system(size: 10, weight: .medium, design: .monospaced)).tracking(2).foregroundStyle(Color.accentGreen.opacity(0.5)).lineSpacing(5)
            }.padding(28).background(Color(red: 0.90, green: 0.94, blue: 0.90), in: RoundedRectangle(cornerRadius: 15))
            HStack(spacing: 15) {
                metric("已配置启用", value: model.snapshot.state.hooks.filter { $0.status == .enabled }.count, icon: "bolt", color: .accentGreen)
                metric("待审核", value: model.pending.count, icon: "tray", color: .orange)
                metric("已禁用", value: model.snapshot.state.hooks.filter { $0.status == .disabled }.count, icon: "pause.circle", color: .secondary)
                metric("配置来源", value: model.snapshot.state.sources.filter(\.exists).count, icon: "doc.text", color: .accentGreen)
            }
            if !model.pending.isEmpty {
                HStack { Label("有 \(model.pending.count) 条 Hook 等待你确认", systemImage: "tray.full").font(.system(size: 13, weight: .medium)); Spacer(); Button("前往审核 →") { model.page = "待审核" }.buttonStyle(.plain) }.foregroundStyle(Color(red: 0.57, green: 0.34, blue: 0.08)).padding(19).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            sectionTitle("客户端", detail: "按产品分别管理")
            HStack(spacing: 15) { ForEach(Product.allCases) { product in productCard(product) } }
            sectionTitle("需要关注", detail: "状态与保护范围")
            if model.snapshot.state.sources.contains(where: { $0.error != nil }) {
                ForEach(model.snapshot.state.sources.filter { $0.error != nil }) { source in notice(source.path + "\n" + (source.error ?? ""), icon: "exclamationmark.triangle") }
            } else {
                notice("\(model.snapshot.state.sources.filter { !$0.reviewLocked && !$0.readOnly && !$0.needsAdmin }.count) 个来源尚未开启仅hook锁。启用前会列出当前 Hooks，供你确认基线。", icon: "info.circle")
            }
            notice("“已配置启用”不代表客户端已加载；部分客户端还需要信任审批或重启会话。", icon: "arrow.triangle.2.circlepath")
        }
    }
    private var protectionTitle: String {
        if !model.connected { return "保护尚未启动" }
        if model.snapshot.state.sources.contains(where: { $0.error != nil }) { return "有配置需要检查" }
        if !model.pending.isEmpty { return "变化已发现，等待你的决定" }
        if model.snapshot.state.sources.contains(where: { $0.reviewLocked || $0.configLocked }) { return "已开启部分来源保护" }
        return "配置已就绪，保护由你开启"
    }
    private func productCard(_ product: Product) -> some View {
        let sources = model.sources(for: product)
        let count = model.snapshot.state.hooks.filter { hook in hook.status != .removed && sources.contains { $0.id == hook.sourceID } }.count
        return Button { model.page = product.rawValue } label: {
            VStack(alignment: .leading, spacing: 19) {
                HStack { Image(systemName: product == .codex ? "terminal" : product == .claude ? "asterisk" : "sparkles").font(.system(size: 22)); Spacer(); Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary) }
                Text(product.rawValue).font(.system(size: 18, weight: .semibold))
                HStack { Text("\(count) 条 Hooks"); Spacer(); Text("\(sources.filter(\.exists).count) 个来源").foregroundStyle(.secondary) }.font(.system(size: 11))
            }.foregroundStyle(Color.ink).padding(22).frame(maxWidth: .infinity, alignment: .leading).card()
        }.buttonStyle(.plain)
    }
    private var hookPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let product = Product(rawValue: model.page) {
                sectionTitle("配置来源", detail: "按文件选择保护模式")
                ForEach(model.sources(for: product)) { source in sourceRow(source) }
                if product == .trae {
                    notice("以上是 Trae 自有配置：国内版 ~/.trae-cn/hooks.json，国际版 ~/.trae/hooks.json，项目内 .trae/hooks.json。文件不存在表示该位置尚未创建配置。", icon: "doc.text")
                    Toggle("显示 Claude 兼容来源（未确认 Trae 是否已启用导入）", isOn: $model.showClaudeCompatibility).font(.callout)
                    if model.showClaudeCompatibility {
                        ForEach(model.sources(for: .trae, includeCompatible: true).filter { $0.products.contains(.claude) }) { source in sourceRow(source) }
                        notice("这些 Hooks 属于 Claude 配置。只有在 Trae 设置 → Hooks 中开启“导入 CLAUDE 中的 Hooks 配置”后，Trae 才会读取；此处展示不表示已生效。", icon: "link")
                    }
                }
            }
            HStack { sectionTitle(model.page == "待审核" ? "等待确认" : "Hooks", detail: "\(filteredHooks.count) 条"); Spacer(); TextField("搜索事件、命令或路径", text: $model.query).textFieldStyle(.roundedBorder).frame(width: 250) }
            if sourceFilter != nil { Button("清除来源筛选") { sourceFilter = nil }.font(.caption) }
            if filteredHooks.isEmpty { emptyState(model.page == "待审核" ? "暂无待审核的 Hook" : "这里还没有 Hooks", detail: "来源缺失、解析错误和兼容限制会单独显示。") }
            ForEach(filteredHooks) { hook in hookRow(hook) }
        }
    }
    private var filteredHooks: [Hook] { model.visible.filter { sourceFilter == nil || $0.sourceID == sourceFilter } }
    private func sourceRow(_ source: Source) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: source.readOnly ? "doc.text.magnifyingglass" : "doc.text").font(.title3).foregroundStyle(Color.accentGreen)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(source.title).font(.system(size: 12, weight: .semibold))
                        if !source.exists { statusBadge("文件不存在", color: .secondary) }
                        if source.readOnly { statusBadge("只读", color: .secondary) }
                        if source.needsAdmin && !source.readOnly { statusBadge("需管理员", color: .orange) }
                        if source.actualLocked && !source.configLocked { statusBadge("外部已锁定", color: .secondary) }
                    }
                    Button(source.path) { sourceFilter = source.id }.buttonStyle(.plain).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(source.path)
                }
                Spacer()
                if !source.readOnly && source.watching && source.isSystemRequirements {
                    Button("重置配置") { confirmResetRequirements(source) }
                        .controlSize(.small)
                        .help("重置为仅包含 [features] hooks = true 的内容")
                }
                if !source.readOnly && source.watching && source.needsRepairSetup {
                    Button("关闭") { confirmProtection(source, mode: "off") }
                    Button(fileLockLabel(source)) { confirmProtection(source, mode: "file") }
                        .buttonStyle(.borderedProminent)
                } else if !source.readOnly && source.watching {
                    Picker("保护模式", selection: Binding(
                        get: { protectionMode(source) },
                        set: { confirmProtection(source, mode: $0) }
                    )) {
                        Text("关闭").tag("off")
                        if !source.needsAdmin { Text("仅hook锁").tag("review") }
                        Text(fileLockLabel(source)).tag("file")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: source.isSystemRequirements ? 320 : (source.needsAdmin ? 190 : 270))
                    .help(source.needsAdmin ? "系统级配置仅支持文件级锁（开启/关闭需管理员授权）" : "选择此配置文件的保护模式")
                }
            }
            if let error = source.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if source.isSystemRequirements && !source.readOnly && source.watching {
                Text(repairDescription).font(.caption).foregroundStyle(.secondary)
            } else if source.needsAdmin && !source.readOnly {
                Text("修改配置或开关文件级锁需要管理员授权。").font(.caption).foregroundStyle(.secondary)
            } else if !source.exists && !source.readOnly {
                Text(model.snapshot.state.autoFileLockEnabled && source.autoLockHandled != true ? "等待后台创建有效空配置并锁定；如未成功，请检查上方错误。" : "开启文件级锁后，将自动创建空白配置文件并锁定。").font(.caption).foregroundStyle(.secondary)
            }
            if !source.watching { Text("已停止监测 · 重新添加原项目后可继续管理保留的定义").font(.caption).foregroundStyle(.secondary) }
            if source.products.contains(.claude) && source.products.contains(.trae) {
                Text("Claude 配置 · Trae 可选兼容，启用情况未确认；修改会影响 Claude").font(.system(size: 10)).foregroundStyle(.secondary)
            } else if source.products.count > 1 { Text("关联产品：" + source.products.map(\.rawValue).joined(separator: "、") + " · 修改会影响共享配置").font(.system(size: 10)).foregroundStyle(.secondary) }
        }.padding(16).card().disabled(model.busy || !model.connected)
    }
    private func hookRow(_ hook: Hook) -> some View {
        HStack(alignment: .top, spacing: 15) {
            Image(systemName: hook.status == .pending ? "tray.and.arrow.down" : "point.3.connected.trianglepath.dotted").font(.system(size: 18)).foregroundStyle(hook.status == .pending ? Color.orange : .accentGreen).frame(width: 24).padding(.top, 3)
            VStack(alignment: .leading, spacing: 8) {
                HStack { Text(hook.event).font(.system(size: 13, weight: .semibold)); statusBadge(hook.matcher, color: .secondary); statusBadge(hook.status.rawValue, color: statusColor(hook.status)) }
                Text(hook.command).font(.system(size: 12, design: .monospaced)).lineLimit(2).foregroundStyle(Color.ink)
                Text(hook.reason ?? model.source(hook.sourceID)?.scope ?? "").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer()
            Button(hook.status == .pending ? "查看并审核" : "详情") { selectedHook = hook }.controlSize(.small)
            if hook.status == .enabled { Button { model.send(Request("disable", id: hook.id)) } label: { Image(systemName: "pause.fill") }.help("禁用 Hook").controlSize(.small).disabled(model.busy) }
        }.padding(20).card()
    }
    private func fileLockLabel(_ source: Source) -> String {
        source.isSystemRequirements ? "文件级锁 && 自动恢复" : "文件级锁"
    }
    private let repairDescription = "开启后，文件被修改、删除或锁失效时，后台会重置为仅含 [features] hooks = true 的默认配置并重新锁定。"
    private func protectionMode(_ source: Source) -> String {
        if source.configLocked { return "file" }
        if source.reviewLocked { return "review" }
        return "off"
    }
    private func confirmProtection(_ source: Source, mode: String) {
        guard mode != protectionMode(source) || (mode == "file" && source.needsRepairSetup) else { return }
        let adminNote = source.needsAdmin ? "\n\n此文件位于系统目录，确认后会弹出 macOS 管理员授权（密码或触控 ID）。" : ""
        if mode == "off" {
            confirmation = Confirmation(title: "关闭保护", detail: source.path + "\n\n关闭后，文件可被外部修改，新发现的 Hook 也不会自动进入审核。已有待审核项仍保持禁用。" + adminNote) {
                model.send(Request("protectionMode", id: source.id, mode: "off"))
            }
            return
        }
        if mode == "file" {
            let missing = source.exists ? "" : "\n\n当前文件不存在，确认后会创建并锁定配置文件。"
            let service = source.isSystemRequirements
                ? "\n\n" + repairDescription + "\n\n一次管理员授权即可锁定文件并安装 root 修复服务。关闭保护时会卸载该服务。"
                : adminNote
            confirmation = Confirmation(title: "开启" + fileLockLabel(source), detail: source.path + "\n\n文件级锁会锁定整份配置，包括其他设置。" + missing + service) {
                model.send(Request("protectionMode", id: source.id, mode: "file"))
            }
            return
        }
        let hooks = model.snapshot.state.hooks.filter { $0.sourceID == source.id && $0.status == .enabled }
        let baseline = hooks.map { "• " + $0.event + "\n  " + $0.command + "\n  " + $0.scripts.keys.sorted().joined(separator: "\n  ") }.joined(separator: "\n\n")
        confirmation = Confirmation(title: "开启仅hook锁", detail: source.path + "\n\n以下 \(hooks.count) 条配置将作为批准基线。之后新增、定义修改和关联脚本变化将进入审核。此模式不会设置文件级锁，属于发现后禁用。\n\n" + baseline) {
            model.send(Request("protectionMode", id: source.id, text: source.lastHash ?? "missing", mode: "review"))
        }
    }
    private func confirmResetRequirements(_ source: Source) {
        let relockNote = source.configLocked ? "\n重置完成后会自动重新加上文件级锁。" : ""
        let adminNote = source.needsAdmin ? "\n此文件位于系统目录，确认后会弹出 macOS 管理员授权（密码或触控 ID）。" : ""
        confirmation = Confirmation(
            title: "重置 requirements.toml",
            detail: source.path + "\n\n将文件内容重置为以下内容（原文件会先保存到本地备份）：\n\n" + Discovery.codexRequirementsDefaultContent.trimmingCharacters(in: .newlines) + relockNote + adminNote
        ) {
            model.send(Request("resetRequirements", id: source.id))
        }
    }
    private var history: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionTitle("Hook 执行统计", detail: "最近 24 小时 · 由客户端或 Hook 主动上报")
            Chart(executionChartEntries) { entry in
                BarMark(
                    x: .value("时间", entry.start),
                    y: .value("执行次数", entry.count)
                )
                .foregroundStyle(Color.accentGreen)
            }
            .chartYScale(domain: 0...executionChartUpperBound)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                    AxisGridLine().foregroundStyle(Color.gray.opacity(0.10))
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .frame(height: 92)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .card()
            HStack(spacing: 15) {
                metric("今日执行", value: executionsToday, icon: "bolt.fill", color: .accentGreen)
                metric("近 7 天", value: executionsThisWeek, icon: "calendar", color: .accentGreen)
                metric("执行类型", value: Set(model.snapshot.executions.map(\.event)).count, icon: "point.3.connected.trianglepath.dotted", color: .orange)
            }
            if model.snapshot.executions.isEmpty {
                notice("暂无可核验的执行记录。Hook Viz 不执行 Hook；客户端需要通过 hookctl report-execution 主动上报。", icon: "chart.bar")
            } else {
                ForEach(executionGroups.prefix(8), id: \.key) { group in
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(group.key).font(.headline)
                            Text(group.value.latest.command).font(.system(size: 10, design: .monospaced)).lineLimit(1).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(group.value.count) 次").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentGreen)
                    }.padding(16).card()
                }
            }
            sectionTitle("文件重置历史", detail: "最近 500 条操作记录 · 最多保留 30 天")
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Spacer()
                    Picker("统计范围", selection: $fileResetChartRange) {
                        ForEach(HistoryChartRange.allCases) { range in Text(range.rawValue).tag(range) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 178)
                }
                ZStack {
                    Chart(fileResetChartEntries) { entry in
                        BarMark(
                            x: .value("时间", entry.start),
                            y: .value("次数", entry.count)
                        )
                        .foregroundStyle(by: .value("类型", entry.kind))
                    }
                    .chartForegroundStyleScale([
                        "手动重置": Color.accentGreen,
                        "自动恢复": Color.orange
                    ])
                    .chartLegend(position: .top, alignment: .leading, spacing: 14)
                    .chartXAxis {
                        switch fileResetChartRange {
                        case .twentyFourHours:
                            AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                                AxisGridLine().foregroundStyle(Color.gray.opacity(0.12))
                                AxisValueLabel(format: .dateTime.hour())
                            }
                        case .sevenDays:
                            AxisMarks(values: .stride(by: .day, count: 1)) { _ in
                                AxisGridLine().foregroundStyle(Color.gray.opacity(0.12))
                                AxisValueLabel(format: .dateTime.weekday(.abbreviated))
                            }
                        case .thirtyDays:
                            AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                                AxisGridLine().foregroundStyle(Color.gray.opacity(0.12))
                                AxisValueLabel(format: .dateTime.month().day())
                            }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { _ in
                            AxisGridLine().foregroundStyle(Color.gray.opacity(0.12))
                            AxisValueLabel()
                        }
                    }
                    if fileResetEvents.isEmpty {
                        Text("暂无文件重置记录").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(height: 170)
            }
            .padding(16)
            .card()
            sectionTitle("操作记录", detail: "保留 30 天 · 最近 500 条")
            if model.snapshot.events.isEmpty { emptyState("还没有操作记录", detail: "启停、锁定、变更与审批都将记录在这里。") }
            ForEach(model.snapshot.events.prefix(100)) { event in
                HStack(alignment: .top, spacing: 15) {
                    Image(systemName: event.action.contains("失败") ? "exclamationmark.circle" : "clock").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) { Text(event.action).font(.headline); Text(event.detail).font(.caption).textSelection(.enabled); Text("operation_id: " + event.operationID).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled) }
                    Spacer(); Text(event.date.formatted()).font(.caption2).foregroundStyle(.secondary)
                }.padding(16).card()
            }
            sectionTitle("配置备份", detail: "恢复前查看内容；恢复的 Hooks 仍需逐条审核")
            ForEach(model.snapshot.backups) { backup in
                HStack {
                    VStack(alignment: .leading, spacing: 6) { Text(model.source(backup.sourceID)?.path ?? "来源已移除").font(.caption).lineLimit(1); Text(backup.date.formatted()).font(.caption2).foregroundStyle(.secondary) }
                    Spacer()
                    Button("查看差异并恢复") { selectedBackup = backup }.disabled(model.source(backup.sourceID) == nil || model.busy)
                }.padding(16).card()
            }
        }
    }
    private var executionsToday: Int {
        model.snapshot.executions.filter { Calendar.current.isDateInToday($0.date) }.count
    }
    private var executionsThisWeek: Int {
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        return model.snapshot.executions.filter { $0.date >= cutoff }.count
    }
    private var executionGroups: [(key: String, value: (count: Int, latest: HookExecution))] {
        let groups = Dictionary(grouping: model.snapshot.executions) { $0.app + " · " + $0.event }
        return groups.compactMap { key, values in values.first.map { (key, (values.count, $0)) } }.sorted { $0.value.count > $1.value.count }
    }
    private var executionChartEntries: [ExecutionChartEntry] {
        let calendar = Calendar.current
        let currentBucket = calendar.dateInterval(of: .hour, for: Date())?.start ?? Date()
        let firstBucket = calendar.date(byAdding: .hour, value: -23, to: currentBucket) ?? currentBucket
        let grouped = Dictionary(grouping: model.snapshot.executions) { execution in
            calendar.dateInterval(of: .hour, for: execution.date)?.start ?? execution.date
        }
        return (0..<24).map { offset in
            let start = calendar.date(byAdding: .hour, value: offset, to: firstBucket) ?? firstBucket
            return ExecutionChartEntry(start: start, count: grouped[start]?.count ?? 0)
        }
    }
    private var executionChartUpperBound: Int {
        max(1, executionChartEntries.map(\.count).max() ?? 0)
    }
    private var fileResetEvents: [(event: AuditEvent, kind: String)] {
        model.snapshot.events.compactMap { event in
            switch event.action {
            case "resetRequirements": return (event, "手动重置")
            case "自动恢复文件级锁": return (event, "自动恢复")
            default: return nil
            }
        }
    }
    private var fileResetChartEntries: [FileResetChartEntry] {
        let calendar = Calendar.current
        let unit: Calendar.Component = fileResetChartRange == .twentyFourHours ? .hour : .day
        let bucketCount = fileResetChartRange == .twentyFourHours ? 24 : fileResetChartRange == .sevenDays ? 7 : 30
        let currentBucket = calendar.dateInterval(of: unit, for: Date())?.start ?? Date()
        let firstBucket = calendar.date(byAdding: unit, value: -(bucketCount - 1), to: currentBucket) ?? currentBucket
        let grouped = Dictionary(grouping: fileResetEvents) { item in
            calendar.dateInterval(of: unit, for: item.event.date)?.start ?? item.event.date
        }
        return (0..<bucketCount).flatMap { offset -> [FileResetChartEntry] in
            let start = calendar.date(byAdding: unit, value: offset, to: firstBucket) ?? firstBucket
            let events = grouped[start] ?? []
            return [
                FileResetChartEntry(start: start, kind: "手动重置", count: events.filter { $0.kind == "手动重置" }.count),
                FileResetChartEntry(start: start, kind: "自动恢复", count: events.filter { $0.kind == "自动恢复" }.count)
            ]
        }
    }
    private var settings: some View {
        VStack(alignment: .leading, spacing: 22) {
            sectionTitle("后台与通知", detail: "用户级服务 · 系统配置操作时按需请求管理员授权")
            VStack(spacing: 18) {
                HStack { Label("后台服务", systemImage: "power"); Spacer(); Text(model.serviceStatus).foregroundStyle(.secondary); Button("系统设置") { SMAppService.openSystemSettingsLoginItems() } }
                Divider()
                HStack { Label("系统通知", systemImage: "bell"); Spacer(); Text(model.notificationStatus).foregroundStyle(.secondary); Button("请求通知权限") { model.notifications(request: true) } }
                HStack { Label("通知检查", systemImage: "paperplane"); Spacer(); Button("发送测试通知") { model.send(Request("testNotification")) }.disabled(!model.connected || model.busy) }
                if let error = model.snapshot.state.notificationError { Text(error).font(.caption).foregroundStyle(.red) }
                Text("待审核、保护异常和 App 批准的文件修改会发送通知。外部工具可主动上报写入被拒绝；普通文件锁无法捕获所有程序被拒绝的写入尝试。").font(.caption).foregroundStyle(.secondary)
                Text("关闭窗口与 ⌘Q 只退出界面。后台由 macOS 管理，登录后运行。卸载 App 前请先停止保护并解除文件锁。").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(20).card()
            sectionTitle("默认保护", detail: "已有文件保持内容；缺失文件初始化有效空配置")
            Toggle("默认开启新发现来源的文件级锁", isOn: Binding(get: { model.snapshot.state.autoFileLockEnabled }, set: { model.send(Request("autoFileLock", enabled: $0)) })).disabled(!model.connected || model.busy)
            Text("首次接入时自动锁定可管理的配置。不存在的文件会创建空配置后马上锁定。手动解除的锁不会在下一轮扫描被重新开启；关闭默认保护不会解除已存在的锁。").font(.caption).foregroundStyle(.secondary)
            sectionTitle("受管项目", detail: "只读取你选择的目录")
            ForEach(model.snapshot.state.projects, id: \.self) { path in
                HStack { Text(path).font(.system(size: 12, design: .monospaced)); Spacer(); Button("移除") { confirmation = Confirmation(title: "移除项目", detail: "解除该项目由本工具添加的文件锁，并停止监测。被禁用和待审核的 Hooks 不会写回。\n" + path) { model.send(Request("removeProject", text: path)) } } }.padding(15).card()
            }
            HStack { Button("添加项目目录") { model.chooseProject() }; Menu("添加自定义配置") { ForEach(Product.allCases) { product in Button(product.rawValue) { chooseCustom(product) } } } }.disabled(!model.connected || model.busy)
            sectionTitle("客户端兼容情况", detail: "配置解析与运行验证分别标记")
            ForEach(model.snapshot.state.clients) { client in
                HStack { VStack(alignment: .leading, spacing: 5) { Text(client.name + " · " + client.version).font(.headline); Text(client.path).font(.caption2).foregroundStyle(.secondary); if let folder = client.dataFolder { Text("数据目录：~/" + folder).font(.caption).foregroundStyle(.secondary) } }; Spacer(); Text(client.compatibility).font(.caption).foregroundStyle(.secondary).frame(maxWidth: 240) }.padding(16).card()
            }
            notice("CLI 安装和未安装的国际版不据此判定兼容。插件文件可只读展示；内存中的会话 Hooks 不在本地文件保护范围内。TOML 写回会规范化格式与注释，原始文件保存在备份中。", icon: "info.circle")
            sectionTitle("停止保护", detail: "仅解除本工具添加的锁")
            Button("停止保护并关闭后台服务", role: .destructive) {
                confirmation = Confirmation(title: "停止保护", detail: "解除本工具设置的文件级锁、关闭仅hook锁并停止后台服务。不会恢复禁用或待审核的 Hooks，也不会解除原有文件锁。") { model.stop() }
            }.disabled(!model.connected || model.busy)
            Text("离线恢复：Hook Viz.app/Contents/MacOS/hookctl recover-unlock\n请先在系统设置中停止后台服务，再执行离线恢复。").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
    private func chooseCustom(_ product: Product) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json, .text, .data]; panel.prompt = "添加配置"; panel.message = "选择 hooks.json、settings.json 或 config.toml"
        if panel.runModal() == .OK, let url = panel.url { model.send(Request("addSource", text: url.path, product: product)) }
    }
}

func sectionTitle(_ title: String, detail: String) -> some View { HStack { Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.ink); Text(detail).font(.system(size: 10)).foregroundStyle(.secondary) } }
func statusBadge(_ text: String, color: Color) -> some View { Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(color).padding(.horizontal, 8).padding(.vertical, 4).background(color.opacity(0.08), in: Capsule()) }
func notice(_ text: String, icon: String) -> some View { HStack(alignment: .top, spacing: 12) { Image(systemName: icon).foregroundStyle(Color.accentGreen); Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(4); Spacer(minLength: 0) }.padding(18).card() }
func metric(_ title: String, value: Int, icon: String, color: Color) -> some View { VStack(alignment: .leading, spacing: 14) { HStack { Text(title).font(.system(size: 11)).foregroundStyle(.secondary); Spacer(); Image(systemName: icon).foregroundStyle(color) }; Text("\(value)").font(.system(size: 31, weight: .medium, design: .rounded)).foregroundStyle(Color.ink) }.padding(20).frame(maxWidth: .infinity, alignment: .leading).card() }
func emptyState(_ title: String, detail: String) -> some View { VStack(spacing: 13) { Image(systemName: "tray").font(.system(size: 32, weight: .light)).foregroundStyle(Color.accentGreen); Text(title).font(.headline); Text(detail).font(.caption).foregroundStyle(.secondary) }.frame(maxWidth: .infinity).padding(45).card() }
func statusColor(_ status: HookStatus) -> Color { status == .pending ? .orange : status == .enabled ? .accentGreen : .secondary }
extension View { func card() -> some View { self.background(Color.white, in: RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.055), lineWidth: 1)) } }
