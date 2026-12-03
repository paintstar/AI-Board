import CoreFoundation
import Foundation

struct QuotaWindow: Codable, Equatable, Sendable {
    let minutes: Int
    let usedPercent: Double
    let resetsAt: Date?

    var remaining: Double { 100 - usedPercent }

    var label: String {
        if minutes == 10_080 { return "每周" }
        if minutes.isMultiple(of: 1_440) { return "\(minutes / 1_440) 天" }
        if minutes.isMultiple(of: 60) { return "\(minutes / 60) 小时" }
        return "\(minutes) 分钟"
    }
}

struct QuotaSnapshot: Codable, Equatable, Sendable {
    let windows: [QuotaWindow]
    let updatedAt: Date
}

enum QuotaError: LocalizedError {
    case missingFile, invalidFile, noAccounts(prefix: String), invalidKey, credentials, rateLimited
    case unavailable, invalidResponse, noQuota, missingCodex, codexUnavailable

    var errorDescription: String? {
        switch self {
        case .missingFile: "找不到 OpenCode 配置"
        case .invalidFile: "无法读取 OpenCode 配置"
        case .noAccounts(let prefix): "env 中没有 \(prefix) 开头的配置项"
        case .invalidKey: "配置项不是可用的 API Key"
        case .credentials: "鉴权失败，请检查 Key 和站点"
        case .rateLimited: "请求过于频繁，请稍后刷新"
        case .unavailable: "服务暂时不可用"
        case .invalidResponse: "无法识别额度响应"
        case .noQuota: "该账号没有返回套餐额度"
        case .missingCodex: "找不到 Codex CLI，可在设置中选择"
        case .codexUnavailable: "无法读取 Codex 额度，请检查 CLI 登录"
        }
    }
}

enum GLMSite: String, Codable, CaseIterable, Identifiable, Sendable {
    case china, global

    var id: Self { self }
    var label: String { self == .china ? "智谱国内站" : "Z.ai 国际站" }
    var host: String { self == .china ? "open.bigmodel.cn" : "api.z.ai" }
}

struct GLMAccount: Identifiable, Sendable {
    static let defaultKeyPrefix = "ZAI_API_KEY"

    let id: String
    let key: String?

    func name(prefix: String) -> String {
        let suffix = id.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        return suffix.isEmpty ? "GLM 默认账号" : "GLM · \(suffix)"
    }

    static var defaultSource: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configRoot = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? home.appendingPathComponent(".config", isDirectory: true)
        return configRoot.appendingPathComponent("opencode/service.json")
    }

    static func read(from url: URL, keyPrefix: String = defaultKeyPrefix) throws -> [Self] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw QuotaError.missingFile
        } catch {
            throw QuotaError.invalidFile
        }
        guard
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let env = object["env"] as? [String: Any]
        else { throw QuotaError.invalidFile }

        let accounts = env.keys.filter { $0.hasPrefix(keyPrefix) }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }.map { id in
            let value = (env[id] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = value.flatMap { value in
                !value.isEmpty && value.utf8.allSatisfy { (33...126).contains($0) }
                    && !value.hasPrefix("{") && !value.hasPrefix("$") && !value.hasPrefix("env:")
                    ? value : nil
            }
            return Self(id: id, key: key)
        }
        guard !accounts.isEmpty else { throw QuotaError.noAccounts(prefix: keyPrefix) }
        return accounts
    }
}

final class GLMClient: Sendable {
    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 18
        configuration.httpMaximumConnectionsPerHost = 3
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    func fetch(key: String, site: GLMSite) async throws -> QuotaSnapshot {
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = site.host
        endpoint.path = "/api/monitor/usage/quota/limit"
        guard let url = endpoint.url else { throw QuotaError.unavailable }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw QuotaError.unavailable }
        try Self.checkStatus(status)
        return try Self.parse(data)
    }

    private static func checkStatus(_ code: Int) throws {
        switch code {
        case 200...299: return
        case 401, 403, 1001, 1002, 1003, 1004: throw QuotaError.credentials
        case 429, 1302: throw QuotaError.rateLimited
        default: throw QuotaError.unavailable
        }
    }

    static func parse(_ data: Data, now: Date = .now) throws -> QuotaSnapshot {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaError.invalidResponse
        }
        if let code = numeric(body["code"]), (100...9_999).contains(code), code.rounded() == code {
            try checkStatus(Int(code))
        }
        guard body["success"] as? Bool != false else { throw QuotaError.noQuota }
        guard let content = body["data"] as? [String: Any],
              let limits = content["limits"] as? [[String: Any]]
        else { throw QuotaError.invalidResponse }

        var windows: [Int: QuotaWindow] = [:]
        for limit in limits {
            guard let type = (limit["type"] as? String)?.uppercased(),
                  type == "CREDIT_LIMIT" || type == "TOKENS_LIMIT"
            else { continue }
            let unit = numeric(limit["unit"])
            let number = numeric(limit["number"])
            let minutes: Int
            switch (unit, number) {
            case (3, 5), (3, nil): minutes = 300
            case (6, 1), (6, nil): minutes = 10_080
            default: continue
            }

            let remaining = numeric(limit["remaining"])
            let total = numeric(limit["usage"])
            let used = numeric(limit["currentValue"])
            let usedPercent: Double
            if let percent = numeric(limit["percentage"]) {
                usedPercent = percent
            } else if let total, total > 0, let remaining, remaining >= 0 {
                usedPercent = (1 - remaining / total) * 100
            } else if let total, total > 0, let used, used >= 0 {
                usedPercent = used / total * 100
            } else {
                continue
            }
            let reset = numeric(limit["nextResetTime"]).flatMap { timestamp -> Date? in
                guard timestamp > 0 else { return nil }
                return Date(timeIntervalSince1970: timestamp > 100_000_000_000 ? timestamp / 1_000 : timestamp)
            }
            let window = QuotaWindow(minutes: minutes, usedPercent: min(100, max(0, usedPercent)), resetsAt: reset)
            if let previous = windows[minutes] {
                if (window.resetsAt ?? .distantPast) > (previous.resetsAt ?? .distantPast)
                    || (window.resetsAt == previous.resetsAt && window.usedPercent > previous.usedPercent) {
                    windows[minutes] = window
                }
            } else {
                windows[minutes] = window
            }
        }
        guard !windows.isEmpty else { throw QuotaError.noQuota }
        return QuotaSnapshot(windows: windows.values.sorted { $0.minutes < $1.minutes }, updatedAt: now)
    }

    private static func numeric(_ value: Any?) -> Double? {
        let result: Double?
        if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
            result = value.doubleValue
        } else if let value = value as? String {
            result = Double(value)
        } else {
            result = nil
        }
        guard let result, result.isFinite else { return nil }
        return result
    }
}
