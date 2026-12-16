import Foundation

/// Only a verified daily count and its Beijing update time leave the reader.
public enum SQLReading: Equatable, Sendable {
    case idle, reading
    case ready(count: Int, time: String)
    case failed(Problem)

    public enum Problem: Sendable {
        case component, busy, signIn, owner, access, project, network, incomplete

        init(code: String?) {
            switch code {
            case "runtime", "runtime_error": self = .component
            case "busy": self = .busy
            case "needs_login": self = .signIn
            case "owner_unconfirmed": self = .owner
            case "forbidden": self = .access
            case "project_unavailable", "wrong_site": self = .project
            case "network", "request_failed", "validation_failed": self = .network
            default: self = .incomplete
            }
        }
    }
}

public struct PanlongSQLReader: Sendable {
    struct Request: Sendable, Equatable {
        let day: String
        let ticket: String
        var month: String { String(day.prefix(7)) }

        init(now: Date, ticket: Int) {
            day = PanlongSQLReader.dayKey(now)
            self.ticket = String(ticket)
        }
    }

    static func dayKey(_ now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return AttendanceTime.dateKey(for: now, calendar: calendar)
    }

    private let home: URL
    public init() { self.init(home: FileManager.default.homeDirectoryForCurrentUser) }
    init(home: URL) { self.home = home }

    private var support: URL { home.appendingPathComponent("Library/Application Support") }
    private var runtime: URL { support.appendingPathComponent("PanlongCLI/runtime") }
    private var python: URL { runtime.appendingPathComponent("python-venv/bin/python") }
    private var adapter: URL { support.appendingPathComponent("PanlongSessionRefresh/AIBro/panel.py") }

    var isPresent: Bool {
        FileManager.default.fileExists(atPath: adapter.path) || FileManager.default.fileExists(atPath: python.path)
    }

    func read(_ request: Request, cancelled: () -> Bool) -> SQLReading {
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: adapter.path) else { return .failed(.component) }
        // No account, credentials, user input, or configurable command crosses this boundary.
        let argument = "history:\(request.month):\(request.ticket)"
        guard argument.wholeMatch(of: /history:[0-9]{4}-[0-9]{2}:[0-9]{1,12}/) != nil else {
            return .failed(.incomplete)
        }
        let environment = [
            "HOME=" + home.path, "LANG=en_US.UTF-8",
            "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "PLAYWRIGHT_BROWSERS_PATH=" + runtime.appendingPathComponent("ms-playwright").path,
        ]
        guard let reply = AttendanceWorkerPipe.read(
            [python.path, "-B", "-E", "-s", adapter.path, argument],
            environment: environment, maxBytes: 16 * 1024 * 1024, timeout: .seconds(215), cancelled: cancelled
        ), !cancelled() else { return .failed(.incomplete) }
        let reading = Self.decode(reply.data, for: request)
        // A failed child may explain e.g. an expired login, but cannot certify a count.
        if !reply.succeeded, case .ready = reading { return .failed(.incomplete) }
        return reading
    }

    private struct Frame: Decodable {
        let kind, ticket, status: String
        let error_code: String?
        let history: History?
    }

    /// The adapter emits newline-delimited JSON. Collect bounded stdout through EOF first,
    /// so a partial line, a progress frame or a non-zero exit can never be published as a count.
    static func decode(_ data: Data, for request: Request) -> SQLReading {
        guard data.last == 10 else { return .failed(.incomplete) }
        let decoder = JSONDecoder()
        var result: SQLReading?
        for line in data.split(separator: 10) {
            guard let frame = try? decoder.decode(Frame.self, from: line), frame.kind == "history" else {
                return .failed(.incomplete)
            }
            guard frame.ticket == request.ticket else { continue }
            guard result == nil else { return .failed(.incomplete) }
            switch frame.status {
            case "loading": continue
            case "failed": result = .failed(.init(code: frame.error_code))
            case "ready": result = frame.history?.reading(for: request) ?? .failed(.incomplete)
            default: return .failed(.incomplete)
            }
        }
        return result ?? .failed(.incomplete)
    }

    /// The local adapter only supports a month request. Validate its coverage and totals here,
    /// then discard all records, including identifiers and engine names.
    private struct History: Decodable {
        struct Day: Decodable { let date: String; let count: Int }
        struct Engine: Decodable { let name: String; let count: Int }
        struct Record: Decodable {
            let id, time, engine: String
            let rows, runtime: Int?
        }
        let month, through, checked: String
        let submitted, success, active: Int
        let days: [Day]
        let engines: [Engine]
        let records: [Record]

        func reading(for request: Request) -> SQLReading {
            guard month == request.month, through == request.day, checked.prefix(10) == through,
                  Self.isTimestamp(checked), submitted >= success, success == records.count,
                  days.count == Int(through.suffix(2)), let today = days.last, today.date == through,
                  days.filter({ $0.count > 0 }).count == active, engines.count <= 64 else {
                return .failed(.incomplete)
            }

            var ids = Set<String>(), byDay = [String: Int](), byEngine = [String: Int]()
            for record in records {
                guard Self.isTimestamp(record.time), record.time <= checked,
                      (1...32).contains(record.id.utf8.count), record.id.utf8.allSatisfy({ (48...57).contains($0) }),
                      ids.insert(record.id).inserted, (1...64).contains(record.engine.utf8.count),
                      (record.rows ?? 0) >= 0, (record.runtime ?? 0) >= 0 else { return .failed(.incomplete) }
                byDay[String(record.time.prefix(10)), default: 0] += 1
                byEngine[record.engine, default: 0] += 1
            }
            for (index, day) in days.enumerated() {
                guard day.date == month + String(format: "-%02d", index + 1),
                      day.count == (byDay.removeValue(forKey: day.date) ?? 0) else { return .failed(.incomplete) }
            }
            for engine in engines {
                guard byEngine.removeValue(forKey: engine.name) == engine.count else { return .failed(.incomplete) }
            }
            guard byDay.isEmpty, byEngine.isEmpty else { return .failed(.incomplete) }
            return .ready(count: today.count, time: String(checked.dropFirst(11).prefix(5)))
        }

        private static func isTimestamp(_ text: String) -> Bool {
            text.utf8.count == 19 &&
                text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2} ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]/) != nil
        }
    }
}
