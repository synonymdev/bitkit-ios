import Foundation

// MARK: - Electrum Server Management

struct ElectrumConnectionResult: Equatable {
    let success: Bool
    let host: String
    let port: String
    var errorMessage: String?
    /// The user connected to the server that was in use already. The screen then shows whether it is connected and
    /// reports no update.
    var wasInUse = false
}

/// What the change of the server asks of the on-chain wallet.
struct OnchainServerChange {
    /// Moves the wallet to a server and syncs there. Throws when that fails; the wallet then has the server it had.
    var move: @MainActor (_ url: String) async throws -> Void
    /// The settings and the wallet may differ now: the next sync takes the wallet to the server of the settings.
    var follow: @MainActor () -> Void
    /// Runs a change that is saved at its end. See `OnchainWalletService.whileChoosingServer`.
    var whileChoosing: @MainActor (_ change: @MainActor () async -> ElectrumConnectionResult?) async -> ElectrumConnectionResult?

    static let live = OnchainServerChange(
        move: { url in
            // Closed Savings take the server from the settings when they open
            guard await OnchainWalletService.shared.openWalletIndex != nil else { return }
            try await OnchainWalletService.shared.setElectrumServer(url)
        },
        follow: { OnchainWalletStarter.shared.requestSync(afterChange: true) },
        whileChoosing: { change in await OnchainWalletService.shared.whileChoosingServer { await change() } }
    )
}

extension SettingsViewModel {
    /// Savings and Lightning both use the server. While Savings cannot be opened the node alone tells.
    static func isElectrumConnected(isNodeRunning: Bool, savings: OnchainReadiness) -> Bool {
        isNodeRunning && (savings.unavailableText != nil || !savings.lastSyncFailed)
    }

    private var isElectrumConnectedNow: Bool {
        Self.isElectrumConnected(
            isNodeRunning: lightningService.status?.isRunning == true, savings: OnchainReadinessSource.shared.current
        )
    }

    func loadElectrumSettings() {
        // Check connection status first
        electrumIsConnected = isElectrumConnectedNow

        // Update form with current server (stored or default)
        let currentServer = electrumConfigService.getCurrentServer()
        electrumCurrentServer = currentServer
        updateForm(with: currentServer)
    }

    func resetElectrumToDefault() async -> ElectrumConnectionResult? {
        guard isCurrentServerConnection(serverConnectionGeneration) else { return nil }
        let defaultServer = electrumConfigService.getDefaultServer()
        updateForm(with: defaultServer)

        return await connectToElectrumServer()
    }

    func connectToElectrumServer() async -> ElectrumConnectionResult? {
        await connectToElectrumServer(restartNode: { electrumUrl, rgsUrl in
            try await self.lightningService.restart(electrumServerUrl: electrumUrl, rgsServerUrl: rgsUrl)
        }, waitForConnection: {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }, isNodeRunning: {
            self.lightningService.status?.isRunning == true
        })
    }

    func connectToElectrumServer(
        restartNode: @escaping (String, String?) async throws -> Void,
        waitForConnection: @escaping () async throws -> Void,
        isNodeRunning: @escaping () -> Bool,
        onchain: OnchainServerChange = .live
    ) async -> ElectrumConnectionResult? {
        await withServerConnection { generation in
            let result = await onchain.whileChoosing {
                await self.performElectrumConnection(
                    generation: generation, restartNode: restartNode, waitForConnection: waitForConnection,
                    isNodeRunning: isNodeRunning, moveOnchain: onchain.move
                )
            }
            // Saved or not: a change that failed after the wallet moved takes it back
            onchain.follow()
            return result
        }
    }

    private func performElectrumConnection(
        generation: UUID,
        restartNode: (String, String?) async throws -> Void,
        waitForConnection: () async throws -> Void,
        isNodeRunning: () -> Bool,
        moveOnchain: (String) async throws -> Void
    ) async -> ElectrumConnectionResult? {
        guard isCurrentServerConnection(generation) else { return nil }
        electrumIsLoading = true
        defer {
            if generation == serverConnectionGeneration {
                electrumIsLoading = false
            }
        }

        let host = electrumHost.trimmingCharacters(in: .whitespaces)
        let port = electrumPort.trimmingCharacters(in: .whitespaces)
        let protocolType = electrumSelectedProtocol

        // Validate input off the main thread (regex could block on pathological input)
        let validationError = await Task.detached { [self] in
            validateElectrumInput(host: host, port: port)
        }.value
        guard isCurrentServerConnection(generation) else { return nil }
        if let validationError {
            return ElectrumConnectionResult(success: false, host: host, port: port, errorMessage: validationError)
        }

        // Create server config (don't save yet - only save after successful connection)
        let serverConfig = ElectrumServer(
            host: host,
            portString: port,
            protocolType: protocolType
        )

        let wasInUse = serverConfig.fullUrl == electrumConfigService.getCurrentServer().fullUrl

        do {
            // Savings first: when they cannot use the server the node is not touched
            if !wasInUse {
                try await moveOnchain(serverConfig.fullUrl)
                guard isCurrentServerConnection(generation) else { return nil }
            }

            // Restart the Lightning node with the new Electrum server
            let currentRgsUrl = rgsConfigService.getCurrentServerUrl()
            try await restartNode(serverConfig.fullUrl, currentRgsUrl.isEmpty ? nil : currentRgsUrl)
            guard isCurrentServerConnection(generation) else { return nil }

            // Wait a bit for the connection to establish and verify it's actually working
            try await waitForConnection()
            guard isCurrentServerConnection(generation) else { return nil }

            // Verify the node is actually running and connected
            guard isNodeRunning() else {
                Logger.error("Electrum connection failed: Node is not running after restart")

                // Reload form and connection status from actual current server (node may have fallen back to previous server)
                let actualServer = electrumConfigService.getCurrentServer()
                updateForm(with: actualServer)
                electrumCurrentServer = actualServer
                // Check if node is actually running with the previous server
                electrumIsConnected = isElectrumConnectedNow

                return ElectrumConnectionResult(success: false, host: host, port: port, errorMessage: t("settings__es__server_error_description"))
            }

            // Only save the configuration after successful connection validation
            electrumConfigService.saveServerConfig(serverConfig)
            // The restart above connected to it, which no start of the wallet's own records.
            electrumConfigService.markServerReached(serverConfig.fullUrl)
            electrumCurrentServer = serverConfig
            electrumIsConnected = true

            Logger.info("Successfully connected to Electrum server: \(serverConfig.fullUrl)")

            return ElectrumConnectionResult(success: true, host: host, port: port, wasInUse: wasInUse)
        } catch {
            guard isCurrentServerConnection(generation) else { return nil }

            Logger.error(error, context: "Failed to connect to Electrum server")

            // Reload form and connection status from actual current server (node may have fallen back to previous server)
            let actualServer = electrumConfigService.getCurrentServer()
            updateForm(with: actualServer)
            electrumCurrentServer = actualServer
            // Check if node is actually running with the previous server
            electrumIsConnected = isElectrumConnectedNow

            return ElectrumConnectionResult(success: false, host: host, port: port, errorMessage: nil)
        }
    }

    func onElectrumScan(_ data: String) async -> ElectrumConnectionResult? {
        guard isCurrentServerConnection(serverConnectionGeneration) else { return nil }
        let parseResult = parseElectrumScanData(data)

        guard let serverPeer = parseResult else {
            // Return nil for invalid scan data
            return nil
        }

        updateForm(with: serverPeer)

        // Try to connect
        return await connectToElectrumServer()
    }

    private func updateForm(with server: ElectrumServer) {
        electrumHost = server.host
        electrumPort = server.portString
        electrumSelectedProtocol = server.protocolType
    }

    nonisolated func validateElectrumInput(host: String, port: String) -> String? {
        // Check if both host and port are empty
        if host.isEmpty && port.isEmpty {
            return t("settings__es__error_host_port")
        }

        // Check if host is empty
        if host.isEmpty {
            return t("settings__es__error_host")
        }

        // Check if port is empty
        if port.isEmpty {
            return t("settings__es__error_port")
        }

        // Check if port is a valid number
        guard let portInt = Int(port) else {
            return t("settings__es__error_port_invalid")
        }

        // Check port range
        guard portInt > 0 && portInt <= 65535 else {
            return t("settings__es__error_port_invalid")
        }

        // Check URL format
        let url = "\(host):\(port)"
        if !isValidElectrumURL(url) {
            return t("settings__es__error_invalid_http")
        }

        return nil // No validation errors
    }

    nonisolated func isValidElectrumURL(_ data: String) -> Bool {
        // Add 'http://' if the protocol is missing to enable URL parsing
        let normalizedData = data.hasPrefix("http://") || data.hasPrefix("https://") ? data : "http://\(data)"

        guard let url = URL(string: normalizedData) else {
            return false
        }

        let hostname = url.host ?? ""

        // Reject over-long hosts before running the regex
        guard hostname.count <= URLValidationPattern.maxHostLength else {
            return false
        }

        // Always allow .local domains
        if hostname.hasSuffix(".local") {
            return true
        }

        // Allow localhost in development mode
        if Env.isDebug && data.contains("localhost") {
            return true
        }

        // Allow standard domains, custom TLDs, and IPv4 addresses
        return hostname.range(
            of: URLValidationPattern.electrumHost,
            options: .regularExpression, range: nil, locale: nil
        ) != nil
    }

    private func parseElectrumScanData(_ data: String) -> ElectrumServer? {
        // Handle URLs with tcp:// or ssl:// prefix
        if data.hasPrefix("tcp://") || data.hasPrefix("ssl://") {
            let protocolType: ElectrumProtocol = data.hasPrefix("ssl://") ? .ssl : .tcp
            let urlWithoutProtocol = String(data.dropFirst(6)) // Remove "ssl://" or "tcp://"
            let components = urlWithoutProtocol.split(separator: ":")

            guard components.count >= 2 else { return nil }

            let host = String(components[0])
            let port = String(components[1])

            return ElectrumServer(host: host, portString: port, protocolType: protocolType)
        }

        // Handle plain format: host:port or host:port:s (Umbrel format)
        if !data.hasPrefix("http://") && !data.hasPrefix("https://") {
            let parts = data.split(separator: ":")
            guard parts.count >= 2 else { return nil }

            let host = String(parts[0])
            let port = String(parts[1])
            let shortProtocol = parts.count > 2 ? String(parts[2]) : nil

            let protocolType: ElectrumProtocol = if let shortProtocol {
                // Support Umbrel connection URL format
                shortProtocol == "s" ? .ssl : .tcp
            } else {
                // Prefix protocol for common ports if missing
                electrumConfigService.getProtocolForPort(port)
            }

            return ElectrumServer(host: host, portString: port, protocolType: protocolType)
        }

        // Handle URLs with http:// or https:// prefix
        guard let url = URL(string: data) else { return nil }

        let host = url.host ?? ""
        let port = (url.port ?? 0) > 0 ? String(url.port ?? 0) : (url.scheme == "https" ? "443" : "80")
        let protocolType: ElectrumProtocol = url.scheme == "https" ? .ssl : .tcp

        return ElectrumServer(host: host, portString: port, protocolType: protocolType)
    }
}
