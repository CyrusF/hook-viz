import SwiftUI
import HookCore

struct BackupDetail: View {
    @ObservedObject var model: AppModel
    let backup: Backup
    @Environment(\.dismiss) var dismiss
    @State private var current = ""
    @State private var failure: String?
    @State private var expectedHash = "missing"
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("检查备份差异").font(.title2.bold())
            Text(model.source(backup.sourceID)?.path ?? "来源已移除").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading) { Text("当前文件").font(.headline); ScrollView([.vertical, .horizontal]) { codeBlock(current) } }
                VStack(alignment: .leading) { Text("备份 · " + backup.date.formatted()).font(.headline); ScrollView([.vertical, .horizontal]) { codeBlock(String(decoding: backup.data, as: UTF8.self)) } }
            }.frame(maxHeight: .infinity)
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
            notice("恢复将替换其他设置并禁用当前 Hooks。备份中的 Hooks 全部进入待审核；逐条批准后才会写入。", icon: "info.circle")
            HStack {
                Button("取消") { dismiss() }; Spacer()
                Button("确认恢复，Hooks 进入待审核") { model.send(Request("restore", id: backup.id, text: expectedHash)) { dismiss() } }
                    .buttonStyle(.borderedProminent).disabled(failure != nil || model.busy || model.source(backup.sourceID)?.watching != true)
            }
        }.padding(25).frame(width: 930, height: 640)
        .onAppear {
            do {
                guard let source = model.source(backup.sourceID) else { throw HookError("来源已移除") }
                let bytes = try FileAccess.read(source.path)
                current = bytes.map { String(decoding: $0, as: UTF8.self) } ?? "文件不存在"
                expectedHash = bytes.map(Codec.hash) ?? "missing"
            } catch { failure = error.localizedDescription }
        }
    }
}
