import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct AIBoardApp: App {
    @StateObject private var store = QuotaStore()

    var body: some Scene {
        MenuBarExtra("AI Board", systemImage: "gauge.with.dots.needle.50percent") {
            BoardView(store: store)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct BoardView: View {
    @ObservedObject var store: QuotaStore
    @State private var showingSettings = false
    @State private var editing: String?
    @State private var alias = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if showingSettings {
                settings.padding(16)
            } else {
                accountList.padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
        .frame(width: 375)
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(showingSettings ? "设置" : "使用额度")
                    .font(.headline)
                if !showingSettings {
                    Text(store.site.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !showingSettings {
                Button(action: store.refresh) {
                    if store.isRefreshing {
                        ProgressView().controlSize(.small).frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "arrow.clockwise").frame(width: 18, height: 18)
                    }
                }
                .disabled(store.isRefreshing)
                .accessibilityLabel("刷新额度")
                .help("刷新额度")
            }
            Button {
                showingSettings.toggle()
                editing = nil
            } label: {
                Image(systemName: showingSettings ? "chevron.backward" : "gearshape")
                    .frame(width: 18, height: 18)
            }
            .accessibilityLabel(showingSettings ? "返回额度" : "设置")
            .help(showingSettings ? "返回额度" : "设置")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var accountList: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue = store.sourceIssue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                if !store.rows.isEmpty {
                    Text("以下 GLM 读数来自上次刷新")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if store.rows.isEmpty {
                if store.isRefreshing && store.sourceIssue == nil {
                    Text("正在读取账号…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Button("选择 OpenCode 配置", action: chooseSource)
                }
            } else if store.rows.count > 3 {
                ScrollView {
                    cards.padding(.trailing, 3)
                }
                .frame(height: 395)
            } else {
                cards
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cards: some View {
        VStack(spacing: 8) {
            ForEach(store.rows) { row in
                VStack(alignment: .leading, spacing: 9) {
                    if editing == row.id {
                        HStack(spacing: 6) {
                            TextField("账号别名", text: $alias, prompt: Text("留空使用配置项名称"))
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { saveAlias(row.id) }
                            Button("保存") { saveAlias(row.id) }
                            Button("取消") { editing = nil }
                        }
                    } else {
                        accountTitle(row)
                    }
                    if let snapshot = row.snapshot {
                        ForEach(snapshot.windows, id: \.minutes) { window in
                            QuotaMeter(window: window)
                        }
                        if row.id.hasPrefix(store.keyPrefix) {
                            if !snapshot.windows.contains(where: { $0.minutes == 300 }) {
                                unavailableWindow("5 小时")
                            }
                            if !snapshot.windows.contains(where: { $0.minutes == 10_080 }) {
                                unavailableWindow("每周")
                            }
                        }
                        Text("更新于 \(snapshot.updatedAt.formatted(.dateTime.month().day().hour().minute()))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let issue = row.issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if row.snapshot == nil && store.isRefreshing {
                        Text("正在查询…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func accountTitle(_ row: QuotaRow) -> some View {
        HStack {
            Text(row.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer()
            if row.id.hasPrefix(store.keyPrefix) {
                Button {
                    alias = row.name
                    editing = row.id
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("编辑账号别名")
                .help("编辑账号别名")
            }
        }
    }

    private func unavailableWindow(_ name: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text("暂无数据")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("OpenCode 配置").font(.subheadline.weight(.semibold))
                Text(store.source.path).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("选择文件…", action: chooseSource)
                TextField("API Key 配置项前缀", text: Binding(
                    get: { store.keyPrefix },
                    set: { store.setKeyPrefix($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .help("读取 env 中以该前缀开头的配置项")
            }
            Picker("GLM 站点", selection: Binding(get: { store.site }, set: { store.setSite($0) })) {
                ForEach(GLMSite.allCases) { Text($0.label).tag($0) }
            }
            Picker("自动刷新", selection: Binding(get: { store.interval }, set: { store.setInterval($0) })) {
                ForEach(QuotaStore.refreshOptions, id: \.self) { minutes in
                    Text(minutes > 0 ? "每 \(minutes) 分钟" : "关闭").tag(minutes)
                }
            }
            Divider()
            Toggle("显示 OpenAI Codex 额度", isOn: Binding(
                get: { store.codexEnabled },
                set: { store.enableCodex($0) }
            ))
            if store.codexEnabled {
                Text(store.codexExecutable?.path ?? "自动查找已安装的 Codex CLI")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("选择 Codex CLI…", action: chooseCodex)
                    if store.codexExecutable != nil {
                        Button("恢复自动查找") { store.setCodexExecutable(nil) }
                    }
                }
            }
            Divider()
            Button("退出 AI Board") { NSApp.terminate(nil) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func saveAlias(_ id: String) {
        store.setAlias(alias, for: id)
        editing = nil
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.message = "选择包含 ZAI_API_KEY 配置项的 service.json"
        panel.directoryURL = store.source.deletingLastPathComponent()
        panel.allowedContentTypes = [.json]
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { result in
            if result == .OK, let url = panel.url { store.setSource(url) }
        }
    }

    private func chooseCodex() {
        let panel = NSOpenPanel()
        panel.message = "选择已安装的 codex 可执行文件"
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = (store.codexExecutable ?? CodexClient.executable(configured: nil))?.deletingLastPathComponent()
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { result in
            if result == .OK, let url = panel.url { store.setCodexExecutable(url) }
        }
    }
}

private struct QuotaMeter: View {
    let window: QuotaWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(window.label)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("剩余 \((window.remaining / 100).formatted(.percent.precision(.fractionLength(0...1))))")
                    .monospacedDigit()
                    .fontWeight(.medium)
            }
            .font(.caption)
            ProgressView(value: window.remaining, total: 100)
                .tint(window.remaining <= 15 ? .red : window.remaining <= 30 ? .orange : .accentColor)
                .accessibilityLabel("\(window.label)剩余额度")
            if let resetsAt = window.resetsAt {
                Text("\(resetsAt.formatted(.dateTime.month().day().hour().minute())) 重置")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
