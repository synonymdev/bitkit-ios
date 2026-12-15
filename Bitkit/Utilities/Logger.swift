import Foundation
import LDKNode
import os

// MARK: - Logger

class Logger {
    private init() {}
    static let queue = DispatchQueue(label: "bitkit.log", qos: .utility)
    static let maxLogSizeBytes: UInt64 = 5 * 1024 * 1024 // 5 MB
    static let consoleSubsystem = "to.bitkit"
    static let ldkCategory = "ldk"

    /// The file this session writes to. A new one starts once it passes `maxLogSizeBytes`. Only used on `queue`.
    private static var logFile = startLogFile()
    private static var logFileBytes: UInt64 = 0
    private static var logFileCount = 1
    private static let consoleLoggers = OSAllocatedUnfairLock(initialState: [String: os.Logger]())

    static var sessionLogFile: String {
        queue.sync { logFile }
    }

    private static func startLogFile() -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        dateFormatter.timeZone = TimeZone(abbreviation: "UTC")
        let timestamp = dateFormatter.string(from: Date())

        let baseDir = Env.logDirectory
        let contextPrefix = Env.currentExecutionContext.filenamePrefix
        let part = logFileCount > 1 ? ".\(logFileCount)" : ""
        let sessionLogPath = "\(baseDir)/bitkit_\(contextPrefix)_\(timestamp)\(part).log"

        // Create directory if it doesn't exist
        let directory = URL(fileURLWithPath: baseDir)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                print("Failed to create log directory: \(error)")
            }
        }

        // Run cleanup in background, when the app starts and each time a new log file starts
        DispatchQueue.global(qos: .background).async {
            Logger.cleanUpOldLogFiles()
        }

        print("Bitkit logger initialized with session log: \(sessionLogPath)")

        return sessionLogPath
    }

    static func info(
        _ message: Any, context: String = "", category: String? = nil, file: String = #file, function: String = #function, line: Int = #line
    ) {
        handle("INFOℹ️: \(message)", context: context, category: category, file: file, function: function, line: line)
    }

    static func debug(
        _ message: Any, context: String = "", category: String? = nil, file: String = #file, function: String = #function, line: Int = #line
    ) {
        handle("DEBUG: \(message)", context: context, category: category, file: file, function: function, line: line)
    }

    static func warn(
        _ message: Any, context: String = "", category: String? = nil, file: String = #file, function: String = #function, line: Int = #line
    ) {
        handle("WARN⚠️: \(message)", context: context, category: category, file: file, function: function, line: line)
    }

    static func error(
        _ message: Any, context: String = "", category: String? = nil, file: String = #file, function: String = #function, line: Int = #line
    ) {
        handle("ERROR❌: \(message)", context: context, category: category, level: .error, file: file, function: function, line: line)
    }

    static func test(_ message: Any, context: String = "", file: String = #file, function: String = #function, line: Int = #line) {
        handle("🧪🧪🧪: \(message)", context: context, file: file, function: function, line: line)
    }

    static func performance(_ message: Any, context: String = "", file: String = #file, function: String = #function, line: Int = #line) {
        handle("PERF: \(message)", context: context, file: file, function: function, line: line)
    }

    /// Writes the line to the session log file and, when `Env.isConsoleLogEnabled`, to the device console.
    /// Console lines go out at default level or above, which the console shows without extra flags.
    private static func handle(
        _ message: Any,
        context: String = "",
        category: String? = nil,
        level: OSLogType = .default,
        file: String = #file,
        function: String = #function,
        line: Int = #line
    ) {
        let fileName = URL(fileURLWithPath: file).lastPathComponent
        let line = "\(message) \(context == "" ? "" : "- \(context) ")[\(fileName): \(function) line: \(line)]"

        if Env.isConsoleLogEnabled {
            consoleLogger(category ?? URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent)
                .log(level: level, "\(line, privacy: .public)")
        } else {
            print(line)
        }

        queue.async {
            writeToFile(line, logFilePath: logFile)
            logFileBytes += UInt64(line.utf8.count + 30) // the timestamp prefix and newline
            if logFileBytes >= maxLogSizeBytes {
                logFileCount += 1
                logFile = startLogFile()
                logFileBytes = 0
            }
        }
    }

    private static func consoleLogger(_ category: String) -> os.Logger {
        consoleLoggers.withLock { loggers in
            if let logger = loggers[category] {
                return logger
            }
            let logger = os.Logger(subsystem: consoleSubsystem, category: category)
            loggers[category] = logger
            return logger
        }
    }

    static func writeToFile(_ message: String, logFilePath: String) {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        dateFormatter.timeZone = TimeZone(abbreviation: "UTC")
        let timestamp = dateFormatter.string(from: Date())
        let logMessage = "[\(timestamp) UTC] \(message)\n"

        // Write to file
        if FileManager.default.fileExists(atPath: logFilePath) {
            if let fileHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logFilePath)) {
                fileHandle.seekToEndOfFile()
                if let data = logMessage.data(using: .utf8) {
                    fileHandle.write(data)
                }
                fileHandle.closeFile()
            }
        } else {
            do {
                // Wallet wipes remove the parent directory while the process retains its session log path.
                let directory = URL(fileURLWithPath: logFilePath).deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try logMessage.write(toFile: logFilePath, atomically: true, encoding: .utf8)
            } catch {
                print("Failed to write to log file: \(error)")
            }
        }
    }

    /// Deletes the log directory on the logger queue, so a pending write cannot recreate a file mid-removal.
    static func removeLogDirectory(atPath path: String = Env.logDirectory) throws {
        try queue.sync {
            guard FileManager.default.fileExists(atPath: path) else { return }
            try FileManager.default.removeItem(at: URL(fileURLWithPath: path))
        }
    }

    /// Cleans up log files
    static func cleanUpOldLogFiles(maxTotalSizeMB: Int = 20) {
        queue.async {
            let baseDir = Env.logDirectory

            let fileManager = FileManager.default
            guard let fileURLs = try? fileManager.contentsOfDirectory(at: URL(fileURLWithPath: baseDir),
                                                                      includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
                                                                      options: .skipsHiddenFiles)
            else {
                return
            }

            // Filter log files and get their sizes and creation dates
            var logFiles: [(url: URL, size: UInt64, date: Date)] = []
            var totalSize: UInt64 = 0

            for fileURL in fileURLs {
                if fileURL.pathExtension == "log" {
                    guard let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path),
                          let creationDate = attributes[.creationDate] as? Date,
                          let fileSize = attributes[.size] as? UInt64
                    else {
                        continue
                    }

                    logFiles.append((fileURL, fileSize, creationDate))
                    totalSize += fileSize
                }
            }

            // Sort by creation date (oldest first)
            logFiles.sort { $0.date < $1.date }

            // Delete oldest files until we're under the size limit
            let maxSizeBytes = UInt64(maxTotalSizeMB) * 1024 * 1024

            for logFile in logFiles {
                if totalSize <= maxSizeBytes {
                    break
                }

                do {
                    try fileManager.removeItem(at: logFile.url)
                    totalSize -= logFile.size
                } catch {
                    print("Failed to delete log file: \(error)")
                }
            }
        }
    }
}

// MARK: - LdkLogWriter

final class LdkLogWriter: LogWriter {
    private let maxLogLevel: LogLevel

    init(maxLogLevel: LogLevel = Env.ldkLogLevel) {
        self.maxLogLevel = maxLogLevel
    }

    func log(record: LogRecord) {
        guard logLevelOrder(record.level) >= logLevelOrder(maxLogLevel) else { return }

        let context = "[LDK] [\(record.modulePath):\(record.line)]"

        switch record.level {
        case .gossip, .trace, .debug:
            Logger.debug(record.args, context: context, category: Logger.ldkCategory)
        case .info:
            Logger.info(record.args, context: context, category: Logger.ldkCategory)
        case .warn:
            Logger.warn(record.args, context: context, category: Logger.ldkCategory)
        case .error:
            Logger.error(record.args, context: context, category: Logger.ldkCategory)
        }
    }

    /// Returns the numeric order of a LogLevel for comparison purposes.
    /// Higher values are more severe (error > warn > info > debug > trace > gossip).
    private func logLevelOrder(_ level: LogLevel) -> Int {
        switch level {
        case .gossip: return 1
        case .trace: return 2
        case .debug: return 3
        case .info: return 4
        case .warn: return 5
        case .error: return 6
        }
    }
}
