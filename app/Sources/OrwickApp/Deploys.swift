import Foundation

/// The Deploys screen's data, as `orwick --deploy-repos / --deploy-releases / --deploy-status`
/// print it, and the saved watches. Read-only: nothing here talks to Jenkins or Bitbucket.
struct DeployRepo: Decodable, Equatable, Identifiable {
    let repo: String
    let slug: String
    let job: String?
    var id: String { repo }
}

struct DeployRef: Codable, Hashable, Comparable {
    let repo: String
    let branch: String
    static func < (a: DeployRef, b: DeployRef) -> Bool { (a.repo, a.branch) < (b.repo, b.branch) }
    var argument: String { "\(repo)@\(branch)" }
}

struct DeployStage: Decodable, Equatable {
    let name: String
    let status: String
    let durationS: Double?

    /// ✓ done, ✗ failed, ⏸ waiting for input, ● running, · not reached.
    var symbol: String {
        switch status {
        case "SUCCESS": return "✓"
        case "FAILED", "UNSTABLE": return "✗"
        case "PAUSED_PENDING_INPUT": return "⏸"
        case "IN_PROGRESS": return "●"
        default: return "·"
        }
    }

    var duration: String? {
        guard let seconds = durationS else { return nil }
        let total = Int(seconds.rounded())
        return total >= 60 ? "\(total / 60)m \(total % 60)s" : "\(total)s"
    }
}

struct DeployRun: Decodable, Equatable {
    let number: Int
    let url: String?
    let commit: String?
    let isHead: Bool
    let status: String?
    let stages: [DeployStage]?
}

struct DeployPR: Decodable, Equatable, Identifiable {
    let id: Int
    let title: String
    let author: String?
    let mine: Bool?
    let mergedAt: String?
    let url: String?
    let inRun: Bool?
}

struct DeployHead: Decodable, Equatable {
    let hash: String
}

enum DeployTone: Equatable { case blue, orange, green, red, grey }

struct DeployItem: Decodable, Equatable, Identifiable {
    let repo: String
    let branch: String
    let jobUrl: String?
    let head: DeployHead?
    let state: String
    let stateText: String?
    let run: DeployRun?
    let prs: [DeployPR]?
    let error: String?

    var id: String { "\(repo)@\(branch)" }

    var tone: DeployTone { Self.tone(for: state) }

    /// Jenkins will not move this release any further by itself: deployed, failed, stopped,
    /// or it can't be checked. Running, queued, waiting for approval and not started still can.
    var isFinished: Bool {
        error != nil || ["deployed", "done_no_prod", "failed", "aborted", "no_job"].contains(state)
    }

    static func tone(for state: String) -> DeployTone {
        switch state {
        case "running": return .blue
        case "waiting_approval", "no_release": return .orange
        case "deployed": return .green
        case "failed": return .red
        default: return .grey      // queued, not_started, aborted, done_no_prod, no_job
        }
    }

    /// "Open in Jenkins": the run's page, else the job's.
    var jenkinsLink: URL? { (run?.url ?? jobUrl).flatMap(URL.init(string:)) }

    /// "repo · release · Jenkins #N"
    var title: String {
        var text = "\(repo) · \(branch.hasPrefix("release/") ? String(branch.dropFirst(8)) : branch)"
        if let run { text += " · Jenkins #\(run.number)" }
        return text
    }

    /// Set when the shown run didn't build the branch's latest commit.
    var notBuiltNote: String? {
        guard let run, !run.isHead, let head else { return nil }
        let built = run.commit.map { " (\(Self.short($0)))" } ?? ""
        return "Latest commit \(Self.short(head.hash)) not built yet — showing run #\(run.number)\(built)"
    }

    static func short(_ hash: String) -> String { String(hash.prefix(7)) }
}

struct DeployReport: Decodable, Equatable {
    let checkedAt: String
    let items: [DeployItem]

    static func decode(_ data: Data) -> DeployReport? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(DeployReport.self, from: data)
    }

    /// Every release is finished, so checking again would show nothing new.
    var isFinished: Bool { items.allSatisfy(\.isFinished) }

    /// "14:05" in the local time zone.
    var checkedAtText: String { DeployDates.clock(checkedAt) ?? checkedAt }
}

enum DeployDates {
    static func parse(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: text) ?? fractional.date(from: text)
    }

    static func clock(_ text: String) -> String? {
        parse(text).map { $0.formatted(Date.VerbatimFormatStyle(format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .current)) }
    }

    static func day(_ text: String) -> String? {
        parse(text).map { $0.formatted(.dateTime.day().month(.abbreviated)) }
    }
}

struct DeployWatch: Codable, Equatable, Identifiable {
    let name: String
    var items: [DeployRef]
    var target: String? = nil          // the release every repo should have, e.g. 6.00.09
    var mark: DeployMark? = nil        // where you say this deploy is: in QA or in production

    func marked(_ mark: DeployMark?) -> DeployWatch {
        var copy = self
        copy.mark = mark
        return copy
    }

    var id: String { name }
}

/// A mark you set on a deploy yourself; Jenkins doesn't set it.
enum DeployMark: String, Codable, CaseIterable {
    case qa, prod

    var title: String { self == .qa ? "QA" : "Prod" }
    var tone: DeployTone { self == .qa ? .blue : .green }
}

/// `~/.orwick/deploys/watches.json`: the saved selections.
struct DeployStorage {
    var folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orwick/deploys", isDirectory: true)

    private struct Watches: Codable { var watches: [DeployWatch] }

    private func read<T: Decodable>(_ name: String, as type: T.Type) -> T? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, to name: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? encoder.encode(value) { try? data.write(to: folder.appendingPathComponent(name), options: .atomic) }
    }

    func loadWatches() -> [DeployWatch] { read("watches.json", as: Watches.self)?.watches ?? [] }

    /// Saves under the name; a watch with the same name is replaced.
    func saveWatch(_ watch: DeployWatch) {
        var all = loadWatches().filter { $0.name != watch.name }
        all.append(watch)
        write(Watches(watches: all), to: "watches.json")
    }

    func deleteWatch(named name: String) {
        write(Watches(watches: loadWatches().filter { $0.name != name }), to: "watches.json")
    }

}

/// Runs `orwick <arguments>` in the login shell and returns the last JSON object it printed.
enum DeployCommand {
    static func run(_ arguments: String, done: @escaping (Result<Data, DeployFailure>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Session.loginShell)
            process.arguments = ["-l", "-i", "-c", "orwick \(arguments)"]
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try? process.run()
            let out = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let result = parse(out)
            DispatchQueue.main.async { done(result) }
        }
    }

    static func parse(_ out: Data) -> Result<Data, DeployFailure> {
        let lines = String(decoding: out, as: UTF8.self).split(separator: "\n").reversed()
        for line in lines {
            let data = Data(line.utf8)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let message = object["error"] as? String { return .failure(DeployFailure(message: message)) }
            return .success(data)
        }
        return .failure(DeployFailure(message: "Orwick gave no answer. Is the orwick command installed?"))
    }
}

struct DeployFailure: Error, Equatable { let message: String }

struct DeployRepoList: Decodable { let repos: [DeployRepo] }

struct DeployReleases: Decodable {
    let releases: [String: [String]]
    let errors: [String: String]?
}
