import Foundation

/// Event types specific to command handling
enum CommandEvent: String {
    case commandReceived = "CMD_RECV"
    case screenshotRequested = "SCREENSHOT_REQ"
    case screenshotCaptured = "SCREENSHOT_OK"
    case screenshotFailed = "SCREENSHOT_FAIL"
    case pingReceived = "PING"
    case toolServerStart = "TOOLSRV_START"
    case toolServerComplete = "TOOLSRV_DONE"
    case toolServerError = "TOOLSRV_ERR"
    case responseSent = "RESP_SENT"
}

class CommandHandler {

    static let shared = CommandHandler()

    private let screenCapture = ScreenCapture()

    private init() {
        logInfo("CommandHandler initialized")
    }

    // MARK: - Command Processing

    func handle(command: String, server: TCPServer) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let startTime = Date()

        logInfo("Handling command: \(trimmed.prefix(50))... (\(trimmed.count) chars)")

        // Check for special commands
        if trimmed.uppercased() == "SCREENSHOT" {
            logInfo("Screenshot command received", event: .screenshotRequested)
            handleScreenshot(server: server)
            logDebug("Screenshot handling completed in \(String(format: "%.3f", Date().timeIntervalSince(startTime)))s")
            return
        }

        if trimmed.uppercased() == "PING" {
            logDebug("PING received, sending PONG", event: .pingReceived)
            sendResponse("PONG", to: server)
            return
        }

        // Forward command to ToolServer via AppleScript
        logInfo("Forwarding to ToolServer: \(trimmed.prefix(50))...", event: .toolServerStart)
        forwardToToolServer(command: trimmed, server: server, startTime: startTime)
    }

    // MARK: - Screenshot Handling

    private func handleScreenshot(server: TCPServer) {
        let captureStart = Date()

        guard let image = screenCapture.captureBasiliskWindow() else {
            logError("Could not capture Basilisk II window", event: .screenshotFailed)
            sendResponse("ERROR:Could not capture Basilisk II window", to: server)
            return
        }

        let captureTime = Date().timeIntervalSince(captureStart)
        logDebug("Window captured in \(String(format: "%.3f", captureTime))s")

        guard let imageData = screenCapture.getImageData(image, format: .png) else {
            logError("Could not encode image to PNG", event: .screenshotFailed)
            sendResponse("ERROR:Could not encode image", to: server)
            return
        }

        logInfo("Screenshot captured: \(imageData.count) bytes (\(String(format: "%.1f", Double(imageData.count) / 1024))KB)", event: .screenshotCaptured)

        // Send image with header: SCREENSHOT:<length>\r\n<data>
        let header = "SCREENSHOT:\(imageData.count)\r\n"
        guard let headerData = header.data(using: .utf8) else {
            logError("Failed to encode header")
            sendResponse("ERROR:Internal error", to: server)
            return
        }

        var responseData = Data()
        responseData.append(headerData)
        responseData.append(imageData)

        logDebug("Sending screenshot response (\(responseData.count) total bytes)")

        server.send(data: responseData) { error in
            if let error = error {
                logError("Failed to send screenshot: \(error)")
            } else {
                logInfo("Screenshot sent successfully (\(imageData.count) bytes)", event: .responseSent)
                Logger.shared.recordBytesSent(responseData.count)
            }
        }
    }

    // MARK: - ToolServer Forwarding

    private func forwardToToolServer(command: String, server: TCPServer, startTime: Date = Date()) {
        // Use osascript to send Apple Event to ToolServer
        let script = """
        tell application "ToolServer"
            do script "\(escapeForAppleScript(command))"
        end tell
        """

        logDebug("AppleScript: \(script.prefix(100))...")

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", script]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        task.standardOutput = stdoutPipe
        task.standardError = stderrPipe

        let osascriptStart = Date()

        do {
            try task.run()
            logDebug("osascript started (pid: \(task.processIdentifier))")

            task.waitUntilExit()

            let osascriptTime = Date().timeIntervalSince(osascriptStart)
            let totalTime = Date().timeIntervalSince(startTime)

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""

            let status = task.terminationStatus

            logInfo("ToolServer completed: status=\(status), stdout=\(stdoutData.count)B, stderr=\(stderrData.count)B, time=\(String(format: "%.3f", osascriptTime))s", event: .toolServerComplete)

            if status != 0 {
                logWarning("ToolServer non-zero exit: \(status)")
                if !stderr.isEmpty {
                    logDebug("ToolServer stderr: \(stderr.prefix(200))")
                }
            }

            // Format response similar to Python version
            let response = formatResponse(status: Int(status), stdout: stdout, stderr: stderr)
            logDebug("Response formatted (\(response.count) chars), total time: \(String(format: "%.3f", totalTime))s")
            sendResponse(response, to: server)

        } catch {
            logError("osascript failed: \(error)", event: .toolServerError)
            sendResponse("ERROR:Failed to execute command - \(error.localizedDescription)", to: server)
        }
    }

    // MARK: - Response Formatting

    private func formatResponse(status: Int, stdout: String, stderr: String) -> String {
        let stdoutTrimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrTrimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)

        var response = "STATUS:\(status)\r\n"
        response += "STDOUT:\(stdoutTrimmed.count)\r\n"
        response += stdoutTrimmed
        response += "\r\n"
        response += "STDERR:\(stderrTrimmed.count)\r\n"
        response += stderrTrimmed
        response += "\r\n\r\n"

        return response
    }

    private func sendResponse(_ response: String, to server: TCPServer) {
        logDebug("Sending response (\(response.count) chars): \(response.prefix(80))...", event: .responseSent)

        server.sendString(response) { error in
            if let error = error {
                logError("Failed to send response: \(error)")
            } else {
                Logger.shared.recordBytesSent(response.utf8.count)
                logInfo("Response sent successfully (\(response.count) chars)", event: .responseSent)
            }
        }
    }

    private func escapeForAppleScript(_ string: String) -> String {
        // Escape backslashes and quotes for AppleScript
        return string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
