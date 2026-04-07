import Foundation
import Network

protocol TCPServerDelegate: AnyObject {
    func serverDidStart()
    func serverDidAcceptConnection(from address: String)
    func serverDidDisconnect()
    func serverDidReceiveCommand(_ command: String)
    func serverDidEncounterError(_ error: Error)
}

class TCPServer {

    private let port: UInt16
    private let controlPort: UInt16
    private var listener: NWListener?
    private var controlListener: NWListener?
    private var connection: NWConnection?
    private var controlConnection: NWConnection?
    private let queue = DispatchQueue(label: "com.macintoshbridge.tcpserver")

    weak var delegate: TCPServerDelegate?

    // Current command buffer for Mac client
    private var receiveBuffer = Data()

    // Buffer for control connection responses
    private var controlReceiveBuffer = Data()

    // Track if we're waiting for a response to forward to control client
    private var pendingControlResponse = false

    // Timeout for pending control responses (seconds)
    private let controlResponseTimeout: TimeInterval = 30.0
    private var controlResponseTimer: DispatchWorkItem?

    init(port: UInt16 = 9000, controlPort: UInt16 = 9001) {
        self.port = port
        self.controlPort = controlPort
    }

    // MARK: - Public Methods

    func start() {
        do {
            // Create TCP listener for Mac client (port 9000)
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true

            listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)

            listener?.stateUpdateHandler = { [weak self] state in
                self?.handleListenerState(state)
            }

            listener?.newConnectionHandler = { [weak self] connection in
                self?.handleNewConnection(connection)
            }

            listener?.start(queue: queue)

            // Create control listener (port 9001) - localhost only
            let controlParams = NWParameters.tcp
            controlParams.allowLocalEndpointReuse = true

            controlListener = try NWListener(using: controlParams, on: NWEndpoint.Port(rawValue: controlPort)!)

            controlListener?.stateUpdateHandler = { [weak self] state in
                self?.handleControlListenerState(state)
            }

            controlListener?.newConnectionHandler = { [weak self] connection in
                self?.handleControlConnection(connection)
            }

            controlListener?.start(queue: queue)

        } catch {
            delegate?.serverDidEncounterError(error)
        }
    }

    func stop() {
        connection?.cancel()
        controlConnection?.cancel()
        listener?.cancel()
        controlListener?.cancel()
        connection = nil
        controlConnection = nil
        listener = nil
        controlListener = nil
    }

    func send(data: Data, completion: @escaping (Error?) -> Void) {
        guard let connection = connection else {
            completion(NSError(domain: "TCPServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "No connection"]))
            return
        }

        connection.send(content: data, completion: .contentProcessed { error in
            completion(error)
        })
    }

    func sendString(_ string: String, completion: @escaping (Error?) -> Void) {
        guard let data = string.data(using: .utf8) else {
            completion(NSError(domain: "TCPServer", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid string encoding"]))
            return
        }
        send(data: data, completion: completion)
    }

    // MARK: - Private Methods

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            logInfo("Server listening on port \(port)", event: .listenerStarted)
            DispatchQueue.main.async {
                self.delegate?.serverDidStart()
            }

        case .failed(let error):
            logError("Server failed: \(error)", event: .listenerFailed)
            DispatchQueue.main.async {
                self.delegate?.serverDidEncounterError(error)
            }

        case .cancelled:
            logInfo("Server cancelled")

        case .waiting(let error):
            logWarning("Server waiting: \(error)")

        case .setup:
            logDebug("Server setup in progress")

        @unknown default:
            logWarning("Server unknown state: \(state)")
        }
    }

    private func handleControlListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            logInfo("Control port listening on localhost:\(controlPort)", event: .listenerStarted)
        case .failed(let error):
            logError("Control port failed: \(error)", event: .listenerFailed)
        case .cancelled:
            logInfo("Control port cancelled")
        case .waiting(let error):
            logWarning("Control port waiting: \(error)")
        case .setup:
            logDebug("Control port setup")
        @unknown default:
            logWarning("Control port unknown state")
        }
    }

    private var controlConnectionId: UInt32 = 0

    private func handleControlConnection(_ newConnection: NWConnection) {
        // Allow multiple control connections (close previous)
        if controlConnection != nil {
            logDebug("Closing previous control connection")
            controlConnection?.cancel()
        }

        controlConnectionId += 1
        let connId = controlConnectionId
        controlConnection = newConnection
        controlReceiveBuffer.removeAll()

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                logInfo("Control connection #\(connId) ready", event: .controlConnected)
            case .failed(let error):
                logError("Control connection #\(connId) failed: \(error)")
                self.cleanupControlConnection()
            case .cancelled:
                logInfo("Control connection #\(connId) closed", event: .controlDisconnected)
                self.cleanupControlConnection()
            case .preparing:
                logDebug("Control connection #\(connId) preparing")
            case .waiting(let error):
                logWarning("Control connection #\(connId) waiting: \(error)")
            case .setup:
                logDebug("Control connection #\(connId) setup")
            @unknown default:
                logWarning("Control connection #\(connId) unknown state")
            }
        }

        newConnection.start(queue: queue)
        startReceivingControl()
    }

    private func cleanupControlConnection() {
        controlResponseTimer?.cancel()
        controlResponseTimer = nil
        pendingControlResponse = false
        controlConnection = nil
        controlReceiveBuffer.removeAll()
    }

    private func startReceivingControl() {
        controlConnection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, !data.isEmpty {
                logDebug("Control received \(data.count) bytes", event: .controlCommand)
                self.controlReceiveBuffer.append(data)

                // Try to parse command (newline or null terminated, or just use all data)
                if let fullData = String(data: self.controlReceiveBuffer, encoding: .utf8) {
                    let command = fullData.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !command.isEmpty {
                        logInfo("Control command: \(command.prefix(50))...", event: .controlCommand)
                        self.controlReceiveBuffer.removeAll()

                        // Handle local commands (not forwarded to Mac)
                        if command.uppercased() == "SCREENSHOT" {
                            self.handleControlScreenshot()
                            return
                        }

                        self.forwardCommandToMac(command)
                        // Don't close connection - wait for response to come back
                        return
                    }
                }
            }

            if let error = error {
                logWarning("Control receive error: \(error)")
            }

            if isComplete || error != nil {
                logDebug("Control connection complete/error, pending=\(self.pendingControlResponse)")
                // Only close if not waiting for response
                if !self.pendingControlResponse {
                    self.cleanupControlConnection()
                } else {
                    logDebug("Keeping control connection open for pending response")
                }
            } else {
                self.startReceivingControl()
            }
        }
    }

    /// Handle SCREENSHOT command locally (capture Basilisk window)
    private func handleControlScreenshot() {
        logInfo("Control screenshot requested", event: .controlCommand)

        let screenCapture = ScreenCapture()

        guard let image = screenCapture.captureBasiliskWindow() else {
            logError("Could not capture Basilisk II window")
            sendControlResponse("ERROR: Could not capture Basilisk II window\n")
            return
        }

        guard let imageData = screenCapture.getImageData(image, format: .png) else {
            logError("Could not encode image to PNG")
            sendControlResponse("ERROR: Could not encode image\n")
            return
        }

        logInfo("Screenshot captured: \(imageData.count) bytes")

        // Send image with header: SCREENSHOT:<length>\r\n<data>
        let header = "SCREENSHOT:\(imageData.count)\r\n"
        guard let headerData = header.data(using: .utf8) else {
            sendControlResponse("ERROR: Internal error\n")
            return
        }

        var responseData = Data()
        responseData.append(headerData)
        responseData.append(imageData)

        sendControlData(responseData)
    }

    /// Send binary data back to control client
    private func sendControlData(_ data: Data) {
        guard controlConnection != nil else {
            logWarning("No control connection to send data to")
            return
        }

        logInfo("Sending control data: \(data.count) bytes", event: .controlResponse)

        controlConnection?.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error = error {
                logError("Failed to send control data: \(error)")
            } else {
                Logger.shared.recordBytesSent(data.count)
                logDebug("Control data sent (\(data.count) bytes)")
            }
            self?.controlConnection?.cancel()
            self?.controlConnection = nil
        })
    }

    /// Forward a command from control port to the connected Mac client
    private func forwardCommandToMac(_ command: String) {
        guard connection != nil else {
            logWarning("Cannot forward - no Mac client connected")
            sendControlResponse("ERROR: No Mac client connected\n")
            return
        }

        logInfo("Forwarding to Mac: \(command.prefix(50))...", event: .commandForwarded)
        Logger.shared.recordCommandForwarded()

        // Send command to Mac using the protocol format
        let encoded = command.data(using: .macOSRoman) ?? command.data(using: .utf8)!
        let header = "COMMAND:\(encoded.count)\n".data(using: .ascii)!
        var packet = Data()
        packet.append(header)
        packet.append(encoded)

        pendingControlResponse = true

        // Set timeout for response
        controlResponseTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self = self, self.pendingControlResponse else { return }
            logWarning("Control response timeout after \(self.controlResponseTimeout)s")
            self.sendControlResponse("ERROR: Response timeout\n")
            self.pendingControlResponse = false
        }
        controlResponseTimer = timer
        queue.asyncAfter(deadline: .now() + controlResponseTimeout, execute: timer)

        logDebug("Sending \(packet.count) bytes to Mac")
        Logger.shared.logData("TX to Mac", data: packet)

        connection?.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let error = error {
                logError("Send to Mac failed: \(error)")
                self?.controlResponseTimer?.cancel()
                self?.sendControlResponse("ERROR: Send failed - \(error.localizedDescription)\n")
                self?.pendingControlResponse = false
            } else {
                Logger.shared.recordBytesSent(packet.count)
                logDebug("Sent \(packet.count) bytes to Mac successfully")
            }
        })
    }

    /// Send response back to control client and close connection
    func sendControlResponse(_ response: String) {
        controlResponseTimer?.cancel()
        controlResponseTimer = nil

        guard let data = response.data(using: .utf8) else {
            logError("Failed to encode control response")
            return
        }

        guard controlConnection != nil else {
            logWarning("No control connection to send response to")
            return
        }

        logInfo("Sending control response: \(response.prefix(80))...", event: .controlResponse)
        Logger.shared.recordResponseForwarded()

        controlConnection?.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error = error {
                logError("Failed to send control response: \(error)")
            } else {
                Logger.shared.recordBytesSent(data.count)
                logDebug("Control response sent (\(data.count) bytes)")
            }
            // Close control connection after sending response
            self?.controlConnection?.cancel()
            self?.controlConnection = nil
        })
    }

    private func handleNewConnection(_ newConnection: NWConnection) {
        // Only accept one connection at a time
        if connection != nil {
            logWarning("Rejecting new connection - already connected")
            newConnection.cancel()
            return
        }

        connection = newConnection
        receiveBuffer.removeAll()
        Logger.shared.recordConnectionStart()

        // Get remote address early for logging
        var remoteAddress = "unknown"
        if let endpoint = newConnection.currentPath?.remoteEndpoint,
           case let NWEndpoint.hostPort(host, port) = endpoint {
            remoteAddress = "\(host):\(port)"
        }

        logInfo("New connection from \(remoteAddress)", event: .connectionAccepted)

        newConnection.stateUpdateHandler = { [weak self] state in
            self?.handleConnectionState(state, address: remoteAddress)
        }

        newConnection.start(queue: queue)
        startReceiving()

        DispatchQueue.main.async {
            self.delegate?.serverDidAcceptConnection(from: remoteAddress)
        }
    }

    private func handleConnectionState(_ state: NWConnection.State, address: String = "") {
        switch state {
        case .ready:
            logInfo("Connection ready [\(address)]", event: .connectionReady)
            Logger.shared.logStats()

        case .failed(let error):
            logError("Connection failed [\(address)]: \(error)", event: .connectionFailed)
            Logger.shared.logStats()
            connection = nil
            DispatchQueue.main.async {
                self.delegate?.serverDidDisconnect()
            }

        case .cancelled:
            logInfo("Connection cancelled [\(address)]", event: .connectionClosed)
            Logger.shared.logStats()
            connection = nil
            DispatchQueue.main.async {
                self.delegate?.serverDidDisconnect()
            }

        case .preparing:
            logDebug("Connection preparing [\(address)]")

        case .waiting(let error):
            logWarning("Connection waiting [\(address)]: \(error)")

        case .setup:
            logDebug("Connection setup [\(address)]")

        @unknown default:
            logWarning("Connection unknown state [\(address)]")
        }
    }

    private func startReceiving() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }

            if let data = data, !data.isEmpty {
                Logger.shared.recordBytesReceived(data.count)
                logDebug("Received \(data.count) bytes from Mac (buffer: \(self.receiveBuffer.count) -> \(self.receiveBuffer.count + data.count))", event: .dataReceived)
                self.receiveBuffer.append(data)
                self.processReceivedData()
            }

            if isComplete {
                logInfo("Connection closed by remote", event: .connectionClosed)
                self.connection?.cancel()
                self.connection = nil
                DispatchQueue.main.async {
                    self.delegate?.serverDidDisconnect()
                }
            } else if let error = error {
                logError("Receive error: \(error)")
                self.connection?.cancel()
                self.connection = nil
                DispatchQueue.main.async {
                    self.delegate?.serverDidEncounterError(error)
                }
            } else {
                // Continue receiving
                self.startReceiving()
            }
        }
    }

    private func processReceivedData() {
        // Protocol: 4-byte length prefix (big endian) followed by command data
        // Or for compatibility: Look for \r\n\r\n or \n\n terminator

        logDebug("Processing buffer (\(receiveBuffer.count) bytes)")

        // Try length-prefixed first (only if length looks reasonable, < 1MB)
        if receiveBuffer.count >= 4 {
            let length = receiveBuffer.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }

            // Only treat as length-prefix if reasonable (< 1MB) - otherwise it's probably text
            if length > 0 && length < 1_000_000 {
                logDebug("Length-prefix check: expecting \(length) bytes, have \(receiveBuffer.count - 4)")

                if receiveBuffer.count >= 4 + Int(length) {
                    let commandData = receiveBuffer.subdata(in: 4..<(4 + Int(length)))
                    receiveBuffer.removeFirst(4 + Int(length))

                    // Try UTF-8 first, then MacRoman (classic Mac encoding)
                    if let command = String(data: commandData, encoding: .utf8) {
                        logDebug("Parsed length-prefixed message (\(commandData.count) bytes, UTF-8)")
                        handleCommand(command)
                    } else if let command = String(data: commandData, encoding: .macOSRoman) {
                        logDebug("Parsed length-prefixed message (\(commandData.count) bytes, MacRoman)")
                        handleCommand(command)
                    } else {
                        logWarning("Failed to decode command data as UTF-8 or MacRoman")
                        Logger.shared.logData("Failed data", data: commandData)
                    }
                    return
                }
            }
        }

        // Fallback: Look for line terminators (compatibility with Python client)
        // Try UTF-8 first, then MacRoman
        var string: String?
        var encoding = "UTF-8"
        if let utf8 = String(data: receiveBuffer, encoding: .utf8) {
            string = utf8
        } else if let macRoman = String(data: receiveBuffer, encoding: .macOSRoman) {
            string = macRoman
            encoding = "MacRoman"
        }

        if let string = string {
            // Mac uses CR (\r) as line ending, also check for \r\r
            if string.contains("\r\n\r\n") || string.contains("\n\n") || string.contains("\r\r") {
                let separator: String
                if string.contains("\r\n\r\n") {
                    separator = "\r\n\r\n"
                } else if string.contains("\r\r") {
                    separator = "\r\r"
                } else {
                    separator = "\n\n"
                }
                if let range = string.range(of: separator) {
                    let command = String(string[..<range.lowerBound])
                    let consumedBytes = receiveBuffer.count
                    receiveBuffer.removeAll()
                    logDebug("Parsed terminated message (\(consumedBytes) bytes, \(encoding), separator: \(separator.debugDescription))")
                    handleCommand(command)
                }
            } else {
                logDebug("Waiting for message terminator (buffer: \(receiveBuffer.count) bytes, \(encoding))")
            }
        } else {
            logDebug("Buffer not valid UTF-8 or MacRoman, waiting for more data")
            Logger.shared.logData("Unparseable buffer", data: receiveBuffer)
        }
    }

    private func handleCommand(_ command: String) {
        Logger.shared.recordCommandReceived()
        logInfo("Received from Mac (\(command.count) chars): \(command.prefix(100))...", event: .responseReceived)

        DispatchQueue.main.async {
            self.delegate?.serverDidReceiveCommand(command)
        }

        // If we're waiting for a response to forward to control client
        if pendingControlResponse {
            logInfo("Forwarding response to control client", event: .controlResponse)
            pendingControlResponse = false
            sendControlResponse(command + "\n")
            return
        }

        // Otherwise process command through CommandHandler
        logDebug("Processing command via CommandHandler")
        CommandHandler.shared.handle(command: command, server: self)
    }
}
