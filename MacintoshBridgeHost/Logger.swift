import Foundation

/// Logging levels for filtering output
enum LogLevel: Int, Comparable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        return lhs.rawValue < rhs.rawValue
    }

    var prefix: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }
}

/// Connection event types for tracking state changes
enum ConnectionEvent: String {
    case listenerStarted = "LISTENER_STARTED"
    case listenerFailed = "LISTENER_FAILED"
    case connectionAccepted = "CONN_ACCEPTED"
    case connectionReady = "CONN_READY"
    case connectionFailed = "CONN_FAILED"
    case connectionClosed = "CONN_CLOSED"
    case dataSent = "DATA_SENT"
    case dataReceived = "DATA_RECV"
    case commandForwarded = "CMD_FORWARD"
    case responseReceived = "RESP_RECV"
    case controlConnected = "CTRL_CONN"
    case controlDisconnected = "CTRL_DISC"
    case controlCommand = "CTRL_CMD"
    case controlResponse = "CTRL_RESP"
}

/// Statistics for monitoring connection health
struct ConnectionStats {
    var bytesReceived: Int = 0
    var bytesSent: Int = 0
    var commandsReceived: Int = 0
    var commandsForwarded: Int = 0
    var responsesForwarded: Int = 0
    var errors: Int = 0
    var connectTime: Date?
    var lastActivityTime: Date?

    var uptime: TimeInterval? {
        guard let start = connectTime else { return nil }
        return Date().timeIntervalSince(start)
    }

    var description: String {
        let uptimeStr = uptime.map { String(format: "%.1fs", $0) } ?? "N/A"
        return "Stats[rx:\(bytesReceived) tx:\(bytesSent) cmds:\(commandsReceived) fwd:\(commandsForwarded) resp:\(responsesForwarded) err:\(errors) up:\(uptimeStr)]"
    }
}

/// Central logger for the bridge application
class Logger {
    static let shared = Logger()

    var minLevel: LogLevel = .debug
    var includeTimestamp = true
    var includeStats = true

    private let dateFormatter: DateFormatter
    private var connectionStats = ConnectionStats()
    private var eventHistory: [(Date, ConnectionEvent, String)] = []
    private let maxHistorySize = 100

    private init() {
        dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "HH:mm:ss.SSS"
    }

    // MARK: - Logging Methods

    func log(_ level: LogLevel, _ message: String, event: ConnectionEvent? = nil) {
        guard level >= minLevel else { return }

        var output = ""

        if includeTimestamp {
            output += "[\(dateFormatter.string(from: Date()))] "
        }

        output += "[\(level.prefix)]"

        if let event = event {
            output += " [\(event.rawValue)]"
            recordEvent(event, message)
        }

        output += " \(message)"

        print(output)
    }

    /// Log with a raw event tag string (for CommandEvent support)
    func log(_ level: LogLevel, _ message: String, eventTag: String) {
        guard level >= minLevel else { return }

        var output = ""

        if includeTimestamp {
            output += "[\(dateFormatter.string(from: Date()))] "
        }

        output += "[\(level.prefix)] [\(eventTag)] \(message)"

        print(output)
    }

    func debug(_ message: String, event: ConnectionEvent? = nil) {
        log(.debug, message, event: event)
    }

    func info(_ message: String, event: ConnectionEvent? = nil) {
        log(.info, message, event: event)
    }

    func warning(_ message: String, event: ConnectionEvent? = nil) {
        log(.warning, message, event: event)
    }

    func error(_ message: String, event: ConnectionEvent? = nil) {
        connectionStats.errors += 1
        log(.error, message, event: event)
    }

    // MARK: - Statistics Tracking

    func recordBytesSent(_ count: Int) {
        connectionStats.bytesSent += count
        connectionStats.lastActivityTime = Date()
    }

    func recordBytesReceived(_ count: Int) {
        connectionStats.bytesReceived += count
        connectionStats.lastActivityTime = Date()
    }

    func recordCommandReceived() {
        connectionStats.commandsReceived += 1
    }

    func recordCommandForwarded() {
        connectionStats.commandsForwarded += 1
    }

    func recordResponseForwarded() {
        connectionStats.responsesForwarded += 1
    }

    func recordConnectionStart() {
        connectionStats = ConnectionStats()
        connectionStats.connectTime = Date()
    }

    func getStats() -> ConnectionStats {
        return connectionStats
    }

    func logStats() {
        info(connectionStats.description)
    }

    // MARK: - Event History

    private func recordEvent(_ event: ConnectionEvent, _ detail: String) {
        eventHistory.append((Date(), event, detail))
        if eventHistory.count > maxHistorySize {
            eventHistory.removeFirst()
        }
    }

    func getRecentEvents(count: Int = 10) -> [(Date, ConnectionEvent, String)] {
        return Array(eventHistory.suffix(count))
    }

    func dumpEventHistory() {
        info("=== Event History (last \(eventHistory.count) events) ===")
        for (date, event, detail) in eventHistory {
            print("  [\(dateFormatter.string(from: date))] \(event.rawValue): \(detail)")
        }
    }

    // MARK: - Data Logging Helpers

    func logData(_ label: String, data: Data, maxBytes: Int = 64) {
        let preview = data.prefix(maxBytes)
        let hex = preview.map { String(format: "%02x", $0) }.joined(separator: " ")
        let ascii = String(data: preview, encoding: .utf8)?
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            ?? "(non-utf8)"

        let truncated = data.count > maxBytes ? "...(+\(data.count - maxBytes) bytes)" : ""
        debug("\(label) [\(data.count) bytes]: \(ascii)\(truncated)")
        debug("\(label) HEX: \(hex)\(truncated)")
    }
}

// MARK: - Global convenience functions

func logDebug(_ message: String, event: ConnectionEvent? = nil) {
    Logger.shared.debug(message, event: event)
}

func logInfo(_ message: String, event: ConnectionEvent? = nil) {
    Logger.shared.info(message, event: event)
}

func logWarning(_ message: String, event: ConnectionEvent? = nil) {
    Logger.shared.warning(message, event: event)
}

func logError(_ message: String, event: ConnectionEvent? = nil) {
    Logger.shared.error(message, event: event)
}

// MARK: - CommandEvent overloads (for CommandHandler)

func logDebug(_ message: String, event: CommandEvent) {
    Logger.shared.log(.debug, message, eventTag: event.rawValue)
}

func logInfo(_ message: String, event: CommandEvent) {
    Logger.shared.log(.info, message, eventTag: event.rawValue)
}

func logWarning(_ message: String, event: CommandEvent) {
    Logger.shared.log(.warning, message, eventTag: event.rawValue)
}

func logError(_ message: String, event: CommandEvent) {
    Logger.shared.log(.error, message, eventTag: event.rawValue)
}
