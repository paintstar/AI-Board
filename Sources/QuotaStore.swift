import Combine
import Foundation

struct QuotaRow: Identifiable, Codable {
    let id: String
    var name: String
    var snapshot: QuotaSnapshot?
    var issue: String?
}

@MainActor
final class QuotaStore: ObservableObject {
    nonisolated static let codexID = "codex"
    static let refreshOptions = [5, 10, 30, 0]

    @Published private(set) var rows: [QuotaRow] = []
    @Published private(set) var sourceIssue: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var source: URL
    @Published private(set) var site: GLMSite
    @Published private(set) var interval: Int
    @Published private(set) var codexEnabled: Bool
    @Published private(set) var codexExecutable: URL?
    @Published private(set) var keyPrefix: String

    private let defaults: UserDefaults
    private let client = GLMClient()
    private var aliases: [String: String]
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var generation = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        source = defaults.string(forKey: "sourcePath").map { URL(fileURLWithPath: $0) } ?? GLMAccount.defaultSource
        site = defaults.string(forKey: "glmSite").flatMap(GLMSite.init(rawValue:)) ?? .china
        let savedInterval = defaults.object(forKey: "refreshMinutes") as? Int ?? 10
        interval = Self.refreshOptions.contains(savedInterval) ? savedInterval : 10
        codexEnabled = defaults.bool(forKey: "codexEnabled")
        codexExecutable = defaults.string(forKey: "codexExecutable").map { URL(fileURLWithPath: $0) }
        let savedPrefix = defaults.string(forKey: "keyPrefix")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        keyPrefix = savedPrefix.flatMap { $0.isEmpty ? nil : $0 } ?? GLMAccount.defaultKeyPrefix
        aliases = defaults.dictionary(forKey: "accountAliases") as? [String: String] ?? [:]
        if let cached = defaults.data(forKey: "quotaCache"),
           let saved = try? JSONDecoder().decode([QuotaRow].self, from: cached) {
            rows = saved.filter { codexEnabled || $0.id != Self.codexID }
        }
        scheduleTimer()
        refresh()
    }

    func setSource(_ url: URL) {
        guard url.isFileURL, url.standardizedFileURL != source.standardizedFileURL else { return }
        source = url.standardizedFileURL
        defaults.set(source.path, forKey: "sourcePath")
        replaceGLMSource()
    }

    func setSite(_ value: GLMSite) {
        guard value != site else { return }
        site = value
        defaults.set(value.rawValue, forKey: "glmSite")
        replaceGLMSource()
    }

    private func replaceGLMSource() {
        rows.removeAll { $0.id != Self.codexID }
        sourceIssue = nil
        persist()
        restartRefresh()
    }

    func setInterval(_ minutes: Int) {
        guard Self.refreshOptions.contains(minutes), minutes != interval else { return }
        interval = minutes
        defaults.set(minutes, forKey: "refreshMinutes")
        scheduleTimer()
    }

    func enableCodex(_ enabled: Bool) {
        guard enabled != codexEnabled else { return }
        codexEnabled = enabled
        defaults.set(enabled, forKey: "codexEnabled")
        if !enabled { rows.removeAll { $0.id == Self.codexID } }
        persist()
        restartRefresh()
    }

    func setCodexExecutable(_ url: URL?) {
        guard url != codexExecutable else { return }
        codexExecutable = url
        defaults.set(url?.path, forKey: "codexExecutable")
        if codexEnabled { restartRefresh() }
    }

    func setKeyPrefix(_ value: String) {
        let prefix = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, prefix != keyPrefix else { return }
        keyPrefix = prefix
        defaults.set(prefix, forKey: "keyPrefix")
        restartRefresh()
    }

    func setAlias(_ alias: String, for id: String) {
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = rows.firstIndex(where: { $0.id == id }), id != Self.codexID else { return }
        aliases[id] = name.isEmpty ? nil : name
        rows[index].name = aliases[id] ?? GLMAccount(id: id, key: nil).name(prefix: keyPrefix)
        defaults.set(aliases, forKey: "accountAliases")
        persist()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard interval > 0 else { return }
        let timer = Timer(timeInterval: TimeInterval(interval) * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func restartRefresh() {
        task?.cancel()
        task = nil
        refresh()
    }

    func refresh() {
        guard task == nil else { return }
        generation += 1
        let current = generation
        isRefreshing = true
        task = Task { [weak self] in await self?.refresh(generation: current) }
    }

    private func refresh(generation current: Int) async {
        defer {
            if generation == current {
                task = nil
                isRefreshing = false
                persist()
            }
        }
        let file = source
        let currentSite = site
        let cli = codexExecutable
        let trackCodex = codexEnabled
        let prefix = keyPrefix
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var accounts: [GLMAccount] = []
        do {
            accounts = try await Task.detached(priority: .utility) { try GLMAccount.read(from: file, keyPrefix: prefix) }.value
            guard !Task.isCancelled, generation == current else { return }
            sourceIssue = nil
            rows = accounts.map {
                QuotaRow(id: $0.id, name: aliases[$0.id] ?? $0.name(prefix: prefix), snapshot: previous[$0.id]?.snapshot, issue: nil)
            }
        } catch {
            guard !Task.isCancelled, generation == current else { return }
            sourceIssue = Self.issue(error)
            if case QuotaError.noAccounts = error {
                rows.removeAll()
            } else {
                rows.removeAll { $0.id == Self.codexID }
            }
        }
        if trackCodex {
            rows.append(QuotaRow(id: Self.codexID, name: "OpenAI Codex", snapshot: previous[Self.codexID]?.snapshot, issue: nil))
        }

        await withTaskGroup(of: (String, Result<QuotaSnapshot, Error>).self) { group in
            for account in accounts {
                group.addTask { [client] in
                    guard let key = account.key else { return (account.id, .failure(QuotaError.invalidKey)) }
                    do {
                        return (account.id, .success(try await client.fetch(key: key, site: currentSite)))
                    } catch {
                        return (account.id, .failure(error))
                    }
                }
            }
            if trackCodex {
                group.addTask {
                    do {
                        return (Self.codexID, .success(try await CodexClient.fetch(configured: cli)))
                    } catch {
                        return (Self.codexID, .failure(error))
                    }
                }
            }
            for await (id, result) in group {
                guard !Task.isCancelled, generation == current else { break }
                guard let index = rows.firstIndex(where: { $0.id == id }) else { continue }
                switch result {
                case .success(let snapshot):
                    rows[index].snapshot = snapshot
                    rows[index].issue = nil
                case .failure(let error):
                    rows[index].issue = Self.issue(error)
                }
            }
        }
    }

    private static func issue(_ error: Error) -> String {
        if let error = error as? QuotaError, let reason = error.errorDescription { return reason }
        if let error = error as? URLError, error.code == .timedOut { return "请求超时" }
        return "连接失败，请稍后刷新"
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rows) { defaults.set(data, forKey: "quotaCache") }
    }
}
