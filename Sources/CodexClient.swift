import Darwin
import Foundation

enum CodexClient {
    static func executable(configured: URL?) -> URL? {
        let fm = FileManager.default
        if let configured {
            return fm.isExecutableFile(atPath: configured.path) ? configured : nil
        }
        let home = fm.homeDirectoryForCurrentUser
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = path.split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
        let standalone = directories.map { URL(fileURLWithPath: $0).appendingPathComponent("codex") }
        let applications = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
            .map { $0.appendingPathComponent("Codex.app/Contents/Resources/codex") }
        let fnm = [home.appendingPathComponent(".local/share/fnm"), home.appendingPathComponent("Library/Application Support/fnm")]
        let node = fnm.flatMap { root in
            let versions = root.appendingPathComponent("node-versions", isDirectory: true)
            return ((try? fm.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
                .map { $0.appendingPathComponent("installation/bin/codex") }
        }
        return (standalone + node + applications).first { fm.isExecutableFile(atPath: $0.path) }
    }

    static func fetch(configured: URL?) async throws -> QuotaSnapshot {
        try await Task.detached(priority: .utility) {
            guard let executable = executable(configured: configured) else { throw QuotaError.missingCodex }
            return try query(executable)
        }.value
    }

    private static func query(_ executable: URL) throws -> QuotaSnapshot {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw QuotaError.codexUnavailable
        }
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var env = ProcessInfo.processInfo.environment
        let bin = executable.deletingLastPathComponent().path
        env["PATH"] = [bin, env["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin"].compactMap { $0 }.joined(separator: ":")
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: deadline)
        defer {
            deadline.cancel()
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        func send(_ object: [String: Any]) throws {
            var message = try JSONSerialization.data(withJSONObject: object)
            message.append(10)
            try input.fileHandleForWriting.write(contentsOf: message)
        }

        var buffered = Data()
        func response(id: Int) throws -> [String: Any] {
            for _ in 0..<512 {
                if let end = buffered.firstIndex(of: 10) {
                    let line = buffered.prefix(upTo: end)
                    buffered.removeSubrange(...end)
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          object["id"] as? Int == id
                    else { continue }
                    guard let result = object["result"] as? [String: Any] else {
                        throw QuotaError.codexUnavailable
                    }
                    return result
                }
                let next = output.fileHandleForReading.availableData
                guard !next.isEmpty, buffered.count + next.count <= 1_048_576 else { break }
                buffered.append(next)
            }
            throw QuotaError.codexUnavailable
        }

        try send([
            "id": 1, "method": "initialize",
            "params": ["clientInfo": ["name": "ai-board", "version": "1"]]
        ])
        _ = try response(id: 1)
        try send(["method": "initialized"])
        try send(["id": 2, "method": "account/rateLimits/read"])
        return try parse(response(id: 2))
    }

    static func parse(_ object: [String: Any], now: Date = .now) throws -> QuotaSnapshot {
        let byID = object["rateLimitsByLimitId"] as? [String: [String: Any]]
        guard let limits = byID?["codex"] ?? object["rateLimits"] as? [String: Any] else {
            throw QuotaError.codexUnavailable
        }
        let windows = ["primary", "secondary"].compactMap { key -> QuotaWindow? in
            guard let window = limits[key] as? [String: Any],
                  let percent = (window["usedPercent"] as? NSNumber)?.doubleValue, percent.isFinite,
                  let duration = (window["windowDurationMins"] as? NSNumber)?.doubleValue,
                  let minutes = Int(exactly: duration), minutes > 0
            else { return nil }
            let reset = (window["resetsAt"] as? NSNumber)?.doubleValue
            let resetsAt = reset.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            return QuotaWindow(minutes: minutes, usedPercent: min(100, max(0, percent)), resetsAt: resetsAt)
        }
        guard !windows.isEmpty else { throw QuotaError.noQuota }
        return QuotaSnapshot(windows: windows.sorted { $0.minutes < $1.minutes }, updatedAt: now)
    }
}
