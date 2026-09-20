import SwiftUI
import AppKit
import HookCore

struct HookDetail: View {
    @ObservedObject var model: AppModel
    let initial: Hook
    @Environment(\.dismiss) var dismiss
    private var hook: Hook { model.snapshot.state.hooks.first { $0.id == initial.id } ?? initial }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { VStack(alignment: .leading, spacing: 6) { Text(hook.event).font(.title2.bold()); Text(hook.reason ?? "查看定义与配置状态").font(.caption).foregroundStyle(.secondary) }; Spacer(); statusBadge(hook.status.rawValue, color: statusColor(hook.status)); Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let source = model.source(hook.sourceID) {
                        Text(source.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        Text(source.products.contains(.claude) && source.products.contains(.trae) ? "Claude 配置；Trae 是否启用兼容导入尚未确认" : "关联产品：" + source.products.map(\.rawValue).joined(separator: "、")).font(.caption).foregroundStyle(.secondary)
                        if let error = source.error { notice("该来源存在错误，待审核项可能尚未成功移出配置：" + error, icon: "exclamationmark.triangle") }
                        if !source.watching { notice("来源已停止监测。定义仍保留，重新添加原项目或配置后可以继续管理。", icon: "pause.circle") }
                    }
                    sectionTitle("触发条件", detail: "类型：" + hook.kind)
                    codeBlock(JSONValue.object(hook.group).text)
                    if let previous = hook.previous {
                        sectionTitle("原定义", detail: "变更前")
                        codeBlock(previous.text)
                    }
                    sectionTitle(hook.status == .pending ? "待批准的定义" : "Hook 定义", detail: "不会在此执行")
                    codeBlock(hook.handler.text)
                    sectionTitle("关联脚本", detail: "只检查直接关联文件的内容哈希")
                    if hook.scripts.isEmpty { Text("没有明确关联的本地脚本。复杂命令、动态路径和远程载荷不自动推断。").font(.caption).foregroundStyle(.secondary) }
                    ForEach(hook.scripts.keys.sorted(), id: \.self) { path in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            Text("基线  " + (hook.scripts[path] ?? "")).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                            if let current = hook.scriptChanges[path] { Text("当前  " + current).font(.system(size: 10, design: .monospaced)).foregroundStyle(.orange).textSelection(.enabled) }
                            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }.controlSize(.small)
                        }.padding(14).card()
                    }
                    if model.source(hook.sourceID)?.readOnly == false { Button("手动关联脚本…") { associate() }.disabled(model.busy) }
                    notice("批准只会写入客户端配置。客户端自身的信任审批仍需完成；不会终止已执行的 Hook 或清除运行中会话的缓存。", icon: "info.circle")
                }
            }
            Divider()
            HStack {
                Button("关闭") { dismiss() }; Spacer()
                if hook.status != .observed {
                    if hook.status == .pending {
                        Button("拒绝并保持禁用") { model.send(Request("reject", id: hook.id)) { dismiss() } }
                        Button("批准并写入配置") { model.send(Request("approve", id: hook.id)) { dismiss() } }.buttonStyle(.borderedProminent)
                    } else if hook.status == .enabled {
                        Button("禁用 Hook") { model.send(Request("disable", id: hook.id)) { dismiss() } }
                    } else {
                        Button("启用 Hook") { model.send(Request("enable", id: hook.id)) { dismiss() } }.buttonStyle(.borderedProminent)
                    }
                }
            }.disabled(model.busy || !model.connected || model.source(hook.sourceID)?.watching == false)
        }.padding(26).frame(width: 730, height: 690).background(Color.canvas)
    }
    private func associate() {
        let panel = NSOpenPanel(); panel.prompt = "关联脚本"; panel.message = "选取后仅监测文件，不执行脚本"
        if panel.runModal() == .OK, let url = panel.url { model.send(Request("associateScript", id: hook.id, text: url.path)) }
    }
}

struct ImportView: View {
    @ObservedObject var model: AppModel
    let preferred: Product?
    @State private var product: Product = .trae
    @State private var sourceID = ""
    @State private var text = ""
    @State private var preview: [Hook] = []
    @State private var validationError: String?
    @Environment(\.dismiss) var dismiss
    var sources: [Source] { model.snapshot.state.sources.filter { $0.products.contains(product) && !$0.readOnly && $0.watching } }
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("导入 Hook").font(.title2.bold())
            Text("先存入待审核列表，批准前不会写入生效配置。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Picker("产品", selection: $product) { ForEach(Product.allCases) { Text($0.rawValue).tag($0) } }.frame(width: 210)
                Picker("来源", selection: $sourceID) { ForEach(sources) { Text($0.scope + " · " + URL(fileURLWithPath: $0.path).lastPathComponent).tag($0.id) } }
            }
            if let source = model.source(sourceID) { Text(source.path).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary) }
            HStack { Text("粘贴包含 hooks 的 JSON / TOML 配置").font(.caption); Spacer(); Button("从文件读取…") { readFile() } }
            TextEditor(text: $text).font(.system(size: 12, design: .monospaced)).padding(8).frame(height: 220).background(.white).overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.gray.opacity(0.2)))
            if let validationError { Text(validationError).font(.caption).foregroundStyle(.red) }
            if !preview.isEmpty {
                Text("将新增 \(preview.count) 条待审核 Hook").font(.headline)
                ScrollView { VStack(alignment: .leading, spacing: 10) { ForEach(preview) { hook in HStack(alignment: .top) { Text("+").foregroundStyle(Color.accentGreen); VStack(alignment: .leading, spacing: 5) { Text(hook.event + " · " + hook.matcher).font(.caption.bold()); Text(hook.command).font(.system(size: 11, design: .monospaced)) } } } } }.frame(maxHeight: 135)
            }
            Spacer(minLength: 0)
            HStack { Button("取消") { dismiss() }; Spacer(); Button("预览新增内容") { validate() }; Button("加入待审核") { model.send(Request("import", id: sourceID, text: text)) { model.page = "待审核"; dismiss() } }.buttonStyle(.borderedProminent).disabled(preview.isEmpty || sourceID.isEmpty || model.busy) }
        }.padding(26).frame(width: 720, height: 660)
            .onAppear { product = preferred ?? .trae; sourceID = sources.first?.id ?? "" }
            .onChange(of: product) { _, _ in sourceID = sources.first?.id ?? ""; preview = [] }
            .onChange(of: text) { _, _ in preview = []; validationError = nil }
            .onChange(of: sourceID) { _, _ in preview = [] }
    }
    private func validate() {
        do {
            let doc = try Configuration(data: Data(text.utf8), format: text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ? "json" : "toml", sourceID: sourceID)
            preview = try doc.entries(); validationError = preview.isEmpty ? "没有找到 hooks 条目" : nil
        } catch { validationError = error.localizedDescription; preview = [] }
    }
    private func readFile() {
        let panel = NSOpenPanel(); panel.prompt = "读取配置"
        if panel.runModal() == .OK, let url = panel.url {
            do { text = try String(contentsOf: url, encoding: .utf8) }
            catch { validationError = error.localizedDescription }
        }
    }
}

func codeBlock(_ text: String) -> some View { Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(16).background(Color.white, in: RoundedRectangle(cornerRadius: 8)) }
