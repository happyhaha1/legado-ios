import SwiftUI

struct RuleSubscriptionView: View {
    @EnvironmentObject private var bookSources: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @EnvironmentObject private var rssSources: RSSLibraryModel
    @EnvironmentObject private var model: RuleSubscriptionModel
    @Environment(\.openURL) private var openURL
    @State private var editing: RuleSub?

    var body: some View {
        List {
            if model.values.isEmpty { ReadingUnavailableView("没有规则订阅", systemImage: "link.badge.plus") }
            ForEach(model.values) { value in
                Button { open(value) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: typeIcon(value.type)).foregroundStyle(ReadingTheme.accent).frame(width: 22)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(value.name.isEmpty ? value.url : value.name).foregroundStyle(.primary).lineLimit(1)
                                Text(typeName(value.type)).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            }
                            Text(value.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if value.autoUpdate { Image(systemName: value.silentUpdate ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath.circle").foregroundStyle(.secondary) }
                        if model.pendingIDs.contains(value.id) { Text("有更新").font(.caption2).foregroundStyle(.orange) }
                    }
                }.swipeActions(edge: .leading) { Button("编辑", systemImage: "pencil") { editing = value }.tint(.blue) }
            }.onDelete { offsets in
                Task { await model.remove(at: offsets) }
            }
        }
        .navigationTitle("规则订阅")
        .toolbar { ToolbarItem(placement: .primaryAction) { Button("新建", systemImage: "plus") { editing = RuleSub() } }; ToolbarItem(placement: .primaryAction) { EditButton() } }
        .task { await model.load() }
        .sheet(item: $editing) { value in RuleSubscriptionEditView(value: value) { item in await model.save(item) } }
        .alert("规则订阅", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) { Button("好") { model.errorMessage = nil } } message: { Text(model.errorMessage ?? "") }
    }

    private func open(_ value: RuleSub) {
        model.clearPending(value.id)
        switch value.type {
        case 1:
            Task {
                if !(await rssSources.importText(value.url)) {
                    model.errorMessage = rssSources.errorMessage ?? "订阅解析失败"
                }
            }
        case 2:
            Task { await replaceRules.importRemoteURL(value.url) }
        case 3:
            guard let url = automaticImportURL(value.url) else { model.errorMessage = "订阅URL无效"; return }
            openURL(url)
        default:
            Task { await bookSources.previewRemoteURL(value.url) }
        }
    }
    private func automaticImportURL(_ value: String) -> URL? {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: raw), ["legado", "yuedu"].contains(url.scheme?.lowercased() ?? "") { return url }
        var components = URLComponents()
        components.scheme = "legado"
        components.host = "import"
        components.path = "/auto"
        components.queryItems = [URLQueryItem(name: "src", value: raw)]
        return components.url
    }
    private func typeName(_ type: Int) -> String {
        switch type {
        case 1: "订阅"
        case 2: "净化规则"
        case 3: "自动识别"
        default: "书源"
        }
    }
    private func typeIcon(_ type: Int) -> String {
        switch type {
        case 1: "dot.radiowaves.left.and.right"
        case 2: "wand.and.stars"
        case 3: "sparkles"
        default: "book.closed"
        }
    }
}

private struct RuleSubscriptionEditView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var value: RuleSub
    @State private var saving = false
    let save: (RuleSub) async -> Bool
    init(value: RuleSub, save: @escaping (RuleSub) async -> Bool) { _value = State(initialValue: value); self.save = save }
    var body: some View {
        ReadingNavigationStack {
            Form {
                Picker("类型", selection: $value.type) {
                    Text("书源").tag(0)
                    Text("订阅").tag(1)
                    Text("净化规则").tag(2)
                    Text("自动识别").tag(3)
                }
                if value.type == 3 {
                    Text("自动识别会按订阅内容判断书源、订阅或净化规则，不会当作书源导入。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("名称", text: $value.name)
                ReadingTextField("订阅URL", text: $value.url, axis: .vertical).textInputAutocapitalization(.never).disableAutocorrection(true)
                Toggle("自动更新", isOn: $value.autoUpdate)
                if value.autoUpdate {
                    Stepper("更新间隔：\(value.updateInterval) 小时", value: $value.updateInterval, in: 1...720)
                    Toggle("静默更新", isOn: $value.silentUpdate)
                }
            }.navigationTitle("规则订阅").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(saving ? "保存中…" : "保存") { saving = true; Task { if await save(value) { dismiss() }; saving = false } }.disabled(saving || value.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
            }
        }
    }
}
