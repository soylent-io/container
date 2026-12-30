//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerAPIClient
import ContainerNetworkClient
import ContainerPersistence
import ContainerPlugin
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOS
import Foundation
import Logging
import SystemPackage

public actor NetworksService {
    struct NetworkEntry {
        var configuration: NetworkConfiguration
        var status: NetworkStatus
        var client: ContainerNetworkClient.NetworkClient
    }

    private struct FailedNetwork {
        var configuration: NetworkConfiguration
        var error: any Error
    }

    private let resourceRoot: FilePath
    private let containersService: ContainersService
    private let log: Logger
    private let debugHelpers: Bool
    private let helpers: NetworkHelpers

    private let store: FilesystemEntityStore<NetworkConfiguration>
    private let networkPlugins: [Plugin]
    private var busyNetworks = Set<String>()

    /// How long to wait for a network's helper to answer. A helper normally answers in milliseconds, but the first one
    /// started on a fresh system can take several seconds.
    private static let helperReadyTimeout: Duration = .seconds(20)
    /// The same for the first helper started with the API server, which can take considerably longer on a fresh system,
    /// and for the default network, without which the API server doesn't start.
    private static let startupReadyTimeout: Duration = .seconds(120)

    private let stateLock = AsyncLock()
    private var serviceStates = [String: NetworkEntry]()
    /// Stored networks that aren't running, as their last start failed. A container that needs one starts it again.
    private var failedNetworks = [String: FailedNetwork]()
    /// The starts of failed networks that are under way.
    private var starts = [String: Task<Void, any Error>]()

    public init(
        pluginLoader: PluginLoader,
        resourceRoot: FilePath,
        containersService: ContainersService,
        defaultNetworkConfiguration: NetworkConfiguration,
        log: Logger,
        debugHelpers: Bool = false,
    ) async throws {
        try await self.init(
            pluginLoader: pluginLoader, resourceRoot: resourceRoot, containersService: containersService,
            defaultNetworkConfiguration: defaultNetworkConfiguration, log: log, debugHelpers: debugHelpers,
            helpers: .launchd(loader: pluginLoader))
    }

    init(
        pluginLoader: PluginLoader,
        resourceRoot: FilePath,
        containersService: ContainersService,
        defaultNetworkConfiguration: NetworkConfiguration,
        log: Logger,
        debugHelpers: Bool = false,
        helpers: NetworkHelpers
    ) async throws {
        self.helpers = helpers
        self.resourceRoot = resourceRoot
        self.containersService = containersService
        self.log = log
        self.debugHelpers = debugHelpers

        try FileManager.default.createDirectory(atPath: resourceRoot.string, withIntermediateDirectories: true)
        self.store = try FilesystemEntityStore<NetworkConfiguration>(
            path: resourceRoot,
            type: "network",
            log: log
        )

        let networkPlugins =
            pluginLoader
            .findPlugins()
            .filter { $0.hasType(.network) }
        guard !networkPlugins.isEmpty else {
            throw ContainerizationError(.internalError, message: "cannot find any plugins with type network")
        }
        self.networkPlugins = networkPlugins

        let configurations = try await store.list()
        var hang: FailedNetwork?
        for configuration in configurations {
            var effectiveConfiguration = configuration

            // If there's a default network in the store, always update it with the
            // computed default network configuration from the apiserver to ensure we
            // have the correct default values configured.
            if effectiveConfiguration.id == NetworkClient.defaultNetworkName {
                effectiveConfiguration = defaultNetworkConfiguration
                try await store.update(effectiveConfiguration)
            }

            // Start up the network.
            // This call will normally take ~20-100ms to complete after service
            // registration, but on a fresh system (e.g. CI runner), it may take
            // 5 seconds or considerably more from the registration of this first
            // network service to its execution.
            do {
                serviceStates[effectiveConfiguration.id] = try await startStored(effectiveConfiguration, hang: hang)
            } catch {
                let failed = FailedNetwork(configuration: effectiveConfiguration, error: error)
                if Self.isHang(error, of: effectiveConfiguration) {
                    hang = hang ?? failed
                }
                log.error(
                    "failed to start network",
                    metadata: [
                        "id": "\(effectiveConfiguration.id)",
                        "error": "\(error)",
                    ])
                failedNetworks[effectiveConfiguration.id] = failed
                // The API server doesn't start without it.
                if effectiveConfiguration.id == NetworkClient.defaultNetworkName {
                    throw error
                }
            }
        }
    }

    /// Starts a stored network.
    ///
    /// - Parameter hang: How an earlier network failed because InternetSharing hangs. A new helper would only wait for
    ///   it again, but one left from an earlier API server may still have its network.
    private func startStored(_ configuration: NetworkConfiguration, hang: FailedNetwork?) async throws -> NetworkEntry {
        if let hang, Self.usesInternetSharing(configuration), (try? isServiceRegistered(configuration: configuration)) == false {
            throw ContainerizationError(.timeout, message: "skipped, as network \(hang.configuration.id) failed to start: \(hang.error)")
        }
        let isFirst = serviceStates.isEmpty && failedNetworks.isEmpty
        let isDefault = configuration.id == NetworkClient.defaultNetworkName
        return try await start(configuration, timeout: isFirst || isDefault ? Self.startupReadyTimeout : Self.helperReadyTimeout)
    }

    /// Starts the helper of a stored network, and removes it if it fails.
    private func start(_ configuration: NetworkConfiguration, timeout: Duration) async throws -> NetworkEntry {
        do {
            try await registerService(configuration: configuration)
            let client = try Self.getClient(configuration: configuration)
            let status = try await awaitHelper(of: configuration, client: client, timeout: timeout)
            return NetworkEntry(configuration: configuration, status: status, client: client)
        } catch {
            try? await deregisterService(configuration: configuration)
            throw error
        }
    }

    /// Waits for a network's helper to report the status, and deregisters it if that takes longer than `timeout`.
    private func awaitHelper(
        of configuration: NetworkConfiguration, client: ContainerNetworkClient.NetworkClient, timeout: Duration
    ) async throws -> NetworkStatus {
        do {
            return try await HelperReadiness.awaitReady(
                timeout: timeout,
                request: { try await self.helpers.status(client) },
                expire: { try? await self.deregisterService(configuration: configuration) }
            )
        } catch let error as ContainerizationError where error.code == .interrupted {
            throw helperExitedError(configuration: configuration, underlying: error)
        }
    }

    /// Whether the helper of a network reported that InternetSharing doesn't respond.
    private static func isHang(_ error: any Error, of configuration: NetworkConfiguration) -> Bool {
        usesInternetSharing(configuration) && (error as? ContainerizationError)?.code == .timeout
    }

    /// Whether InternetSharing has the network for as long as its helper runs.
    private static func usesInternetSharing(_ configuration: NetworkConfiguration) -> Bool {
        guard #available(macOS 26, *) else {
            return false
        }
        return configuration.plugin == "container-network-vmnet" && configuration.options["variant"] != "allocationOnly"
    }

    /// List all networks, including those that failed to start.
    public func list() async throws -> [NetworkResource] {
        log.debug("NetworksService: enter", metadata: ["func": "\(#function)"])
        defer { log.debug("NetworksService: exit", metadata: ["func": "\(#function)"]) }

        let running = serviceStates.values.map { NetworkResource(configuration: $0.configuration, status: $0.status) }
        let failed = failedNetworks.values.map { NetworkResource(configuration: $0.configuration, startError: "\($0.error)") }
        return (running + failed).sorted { $0.id < $1.id }
    }

    /// Create a new network from the provided configuration.
    public func create(configuration: NetworkConfiguration) async throws -> NetworkResource {
        log.debug(
            "NetworksService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(configuration.id)",
            ]
        )
        defer {
            log.debug(
                "NetworksService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(configuration.id)",
                ]
            )
        }

        //Ensure that the network is not named "none"
        if configuration.id == NetworkClient.noNetworkName {
            throw ContainerizationError(.unsupported, message: "network \(configuration.id) is not a valid name")
        }

        // Ensure nobody is manipulating the network already.
        guard !busyNetworks.contains(configuration.id) else {
            throw ContainerizationError(.exists, message: "network \(configuration.id) has a pending operation")
        }

        busyNetworks.insert(configuration.id)
        defer { busyNetworks.remove(configuration.id) }

        // Ensure the network doesn't already exist.
        return try await self.stateLock.withLock { _ in
            guard await self.serviceStates[configuration.id] == nil else {
                throw ContainerizationError(.exists, message: "network \(configuration.id) already exists")
            }
            // A network that is persisted but isn't in the state is one that failed to start, or whose record this
            // version couldn't read. It exists either way, and its record must not be touched.
            if try self.store.hasMetadata(configuration.id) {
                let path = try self.store.entityPath(configuration.id)
                let failure = await self.failedNetworks[configuration.id].map { ": \($0.error)" } ?? ""
                let reason = try await self.store.retrieve(configuration.id) == nil ? "its record could not be read" : "it is not running\(failure)"
                throw ContainerizationError(
                    .exists,
                    message: "network \(configuration.id) exists on disk at \(path) but \(reason)"
                )
            }

            if let other = await self.failedNetwork(
                overlapping: configuration.ipv4Subnet, configuration.ipv6Subnet, except: configuration.id)
            {
                throw ContainerizationError(
                    .exists,
                    message: "the subnet of network \(configuration.id) overlaps that of network \(other), which failed to start")
            }

            do {
                // The network isn't running and isn't persisted, so a launchd job with its label was left behind by
                // an attempt that failed or was interrupted. Remove it first: launchd refuses to load a second job
                // with the same label, and the helper would be started with the old job's arguments.
                try? await self.deregisterService(configuration: configuration)

                // Create and start the network.
                try await self.registerService(configuration: configuration)
                let client = try Self.getClient(configuration: configuration)

                // Ensure the network is running. The helper is started by launchd, and one that can't create its network
                // exits and is respawned. A request to it can then wait without ever getting a reply or an error.
                let networkStatus: NetworkStatus
                do {
                    networkStatus = try await self.awaitHelper(of: configuration, client: client, timeout: Self.helperReadyTimeout)
                } catch is HelperReadiness.Expired {
                    throw ContainerizationError(
                        .timeout,
                        message:
                            "the helper for network \(configuration.id) did not become ready within \(Self.helperReadyTimeout), "
                            + "it may have exited, check `container system logs`"
                    )
                }

                let finalConfiguration = try NetworkConfiguration(
                    name: configuration.name,
                    mode: configuration.mode,
                    ipv4Subnet: configuration.ipv4Subnet,
                    ipv6Subnet: configuration.ipv6Subnet,
                    labels: configuration.labels,
                    plugin: configuration.plugin,
                    options: configuration.options
                )

                let entry = NetworkEntry(configuration: finalConfiguration, status: networkStatus, client: client)
                try await self.addStarted(entry)

                // Persist the configuration data.
                try await self.store.create(finalConfiguration)
                return NetworkResource(configuration: finalConfiguration, status: networkStatus)
            } catch {
                await self.cleanUpFailedCreate(configuration: configuration)
                throw error
            }
        }
    }

    /// The error for a network helper that went away before it could report its status.
    ///
    /// The helper starts on its own after its service is registered. When it can't create the network it logs why and
    /// exits, and all the caller sees is the connection to it dropping. Don't pass that on as it is: it reads as if the
    /// connection to the API server had failed, which it hasn't.
    private func helperExitedError(configuration: NetworkConfiguration, underlying: ContainerizationError) -> ContainerizationError {
        log.error(
            "network helper exited before reporting its status",
            metadata: [
                "id": "\(configuration.id)",
                "error": "\(underlying)",
            ])

        let message = "the helper for network \(configuration.id) exited before it was ready, check `container system logs`"
        return ContainerizationError(.internalError, message: message)
    }

    /// Undo whatever a failed `create` left behind. The helper starts on its own after the service is
    /// registered, so the failure can come after the launchd job exists, for example when the helper
    /// exits because it cannot create the network.
    private func cleanUpFailedCreate(configuration: NetworkConfiguration) async {
        removeServiceState(key: configuration.id)

        do {
            try await deregisterService(configuration: configuration)
        } catch {
            log.error(
                "failed to deregister network service after failed creation",
                metadata: [
                    "id": "\(configuration.id)",
                    "error": "\(error.localizedDescription)",
                ])
        }

        // Registering the service created the network's directory. `create` checked that there was no record on disk
        // before it registered anything, and nothing else writes the network's directory while it holds the lock, so
        // anything in it, including a record that was only partly written, belongs to the attempt that failed.
        guard let path = try? store.entityPath(configuration.id) else {
            return
        }
        try? FileManager.default.removeItem(atPath: path.string)
    }

    /// Delete a network.
    public func delete(id: String) async throws {
        log.debug(
            "NetworksService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "NetworksService: enter",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        // check actor busy state
        guard !busyNetworks.contains(id) else {
            throw ContainerizationError(.exists, message: "network \(id) has a pending operation")
        }

        // make actor state busy for this network
        busyNetworks.insert(id)
        defer { busyNetworks.remove(id) }

        log.info(
            "deleting network",
            metadata: [
                "id": "\(id)"
            ]
        )

        try await stateLock.withLock { _ in
            guard let configuration = await self.configuration(of: id) else {
                throw ContainerizationError(.notFound, message: "no network for id \(id)")
            }

            // basic sanity checks on network itself
            if configuration.labels.isBuiltin {
                throw ContainerizationError(.invalidArgument, message: "cannot delete builtin network: \(id)")
            }

            // prevent container operations while we atomically check and delete
            try await self.containersService.withContainerList(logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { containers in
                // find all containers that refer to the network
                var referringContainers = Set<String>()
                for container in containers {
                    for attachmentConfiguration in container.configuration.networks {
                        if attachmentConfiguration.network == id {
                            referringContainers.insert(container.configuration.id)
                            break
                        }
                    }
                }

                // bail if any referring containers
                guard referringContainers.isEmpty else {
                    throw ContainerizationError(
                        .invalidState,
                        message: "cannot delete subnet \(id) with referring containers: \(referringContainers.joined(separator: ", "))"
                    )
                }

                // start network deletion, this is the last place we'll want to throw
                do {
                    try await self.deregisterService(configuration: configuration)
                } catch {
                    self.log.error(
                        "failed to deregister network service",
                        metadata: [
                            "id": "\(id)",
                            "error": "\(error.localizedDescription)",
                        ])
                }

                // deletion is underway, do not throw anything now
                do {
                    try await self.store.delete(id)
                } catch {
                    self.log.error(
                        "failed to delete network from configuration store",
                        metadata: [
                            "id": "\(id)",
                            "error": "\(error.localizedDescription)",
                        ])
                }
            }

            // having deleted successfully, remove the runtime state
            await self.removeServiceState(key: id)
        }
    }

    /// Perform a hostname lookup on all networks.
    ///
    /// The name can be the hostname of an attachment, an alias of it, or a name below a subtree alias.
    /// A hostname or an exact alias is returned as soon as a network reports it. Otherwise every network
    /// is asked, and the subtree alias with the longest base wins.
    ///
    /// The network helpers are called without holding `stateLock`. Network create and delete hold it
    /// for as long as a helper takes to start or stop, and a DNS answer must not wait for them. A
    /// network that cannot answer, because its helper is starting or stopping, is skipped.
    ///
    /// - Parameter hostname: A canonical DNS hostname with a trailing dot (e.g. `"example.com."`).
    public func lookup(hostname: String) async throws -> Attachment? {
        let sources = self.serviceStates.map { id, entry in
            let client = entry.client
            return (name: id, lookup: { @Sendable in try await client.lookup(name: hostname) })
        }
        let log = self.log
        let match = await NetworkMatchSelector.select(from: sources) { network, error in
            log.warning(
                "network lookup failed",
                metadata: [
                    "network": "\(network)",
                    "name": "\(hostname)",
                    "error": "\(error)",
                ])
        }
        return match?.attachment
    }

    /// The plugin of a network that a container is about to join. Starts the network if that failed before.
    ///
    /// Doesn't take `stateLock`: the caller may hold the lock of the containers, which a network's deletion waits for.
    public func plugin(for id: String) async throws -> String {
        if failedNetworks[id] != nil {
            try await startFailed(id).value
        }
        guard let serviceState = serviceStates[id] else {
            throw ContainerizationError(.notFound, message: "no network for id \(id)")
        }
        return serviceState.configuration.plugin
    }

    /// The task that starts a failed network again. Callers at the same time share it.
    private func startFailed(_ id: String) -> Task<Void, any Error> {
        if let task = starts[id] {
            return task
        }
        let task = Task {
            defer { starts[id] = nil }
            try await restart(id)
        }
        starts[id] = task
        return task
    }

    private func restart(_ id: String) async throws {
        guard !busyNetworks.contains(id) else {
            throw ContainerizationError(.invalidState, message: "network \(id) has a pending operation")
        }
        guard let configuration = failedNetworks[id]?.configuration else {
            // Deleted meanwhile.
            return
        }
        busyNetworks.insert(id)
        defer { busyNetworks.remove(id) }
        do {
            // The helper of the last attempt may have taken too long to exit.
            try? await deregisterService(configuration: configuration)
            let entry = try await start(configuration, timeout: Self.helperReadyTimeout)
            do {
                try addStarted(entry)
            } catch {
                try? await deregisterService(configuration: configuration)
                throw error
            }
        } catch {
            failedNetworks[id]?.error = error
            throw ContainerizationError(.invalidState, message: "network \(id) is not running: \(error)")
        }
    }

    /// Checks and adds in one step, as networks can be started at the same time.
    private func addStarted(_ entry: NetworkEntry) throws {
        try checkSubnets(entry.status, of: entry.configuration)
        setServiceState(key: entry.configuration.id, value: entry)
    }

    /// Checks that a network that was just started doesn't have the subnet of another, running or not.
    private func checkSubnets(_ status: NetworkStatus, of configuration: NetworkConfiguration) throws {
        // `registerService` checked this, but another network may have been started at the same time.
        let running = serviceStates.first { id, entry in
            guard id != configuration.id else {
                return false
            }
            if let subnet = configuration.ipv4Subnet, subnet.overlaps(entry.status.ipv4Subnet) {
                return true
            }
            if let subnet = configuration.ipv6Subnet, let other = entry.status.ipv6Subnet, subnet.overlaps(other) {
                return true
            }
            return false
        }
        if let running {
            throw ContainerizationError(.exists, message: "the subnet of network \(configuration.id) overlaps that of network \(running.key)")
        }
        // Failed networks that were created with overlapping subnets must not block each other.
        let ipv4Subnet = configuration.ipv4Subnet == nil ? status.ipv4Subnet : nil
        let ipv6Subnet = configuration.ipv6Subnet == nil ? status.ipv6Subnet : nil
        if let other = failedNetwork(overlapping: ipv4Subnet, ipv6Subnet, except: configuration.id) {
            let subnets = [ipv4Subnet?.description, ipv6Subnet?.description].compactMap { $0 }.joined(separator: ", ")
            throw ContainerizationError(
                .exists,
                message: "network \(configuration.id) got \(subnets), which overlaps the subnet of network \(other), which failed to start: "
                    + "start a container on \(other) or delete it, then try again")
        }
    }

    /// A network that failed to start keeps the subnets it was created with.
    private func failedNetwork(overlapping ipv4Subnet: CIDRv4?, _ ipv6Subnet: CIDRv6?, except id: String) -> String? {
        failedNetworks.first { other, failed in
            guard other != id else {
                return false
            }
            if let ipv4Subnet, let taken = failed.configuration.ipv4Subnet, taken.overlaps(ipv4Subnet) {
                return true
            }
            if let ipv6Subnet, let taken = failed.configuration.ipv6Subnet, taken.overlaps(ipv6Subnet) {
                return true
            }
            return false
        }?.key
    }

    private func configuration(of id: String) -> NetworkConfiguration? {
        serviceStates[id]?.configuration ?? failedNetworks[id]?.configuration
    }

    private static func getClient(configuration: NetworkConfiguration) throws -> ContainerNetworkClient.NetworkClient {
        NetworkClient(id: configuration.id, plugin: configuration.plugin)
    }

    private func registerService(configuration: NetworkConfiguration) async throws {
        guard configuration.mode == .nat || configuration.mode == .hostOnly else {
            throw ContainerizationError(.invalidArgument, message: "unsupported network mode \(configuration.mode.rawValue)")
        }

        let networkPlugin = try networkPlugin(of: configuration)
        guard let serviceIdentifier = networkPlugin.getMachService(instanceId: configuration.id, type: .network) else {
            throw ContainerizationError(.invalidArgument, message: "unsupported network mode \(configuration.mode.rawValue)")
        }
        var args = [
            "start",
            "--id",
            configuration.id,
            "--service-identifier",
            serviceIdentifier,
            "--mode",
            configuration.mode.rawValue,
        ]
        if debugHelpers {
            args.append("--debug")
        }

        if let ipv4Subnet = configuration.ipv4Subnet {
            if let overlap = serviceStates.values.map(\.status.ipv4Subnet).first(where: { $0.overlaps(ipv4Subnet) }) {
                throw ContainerizationError(.exists, message: "IPv4 subnet \(ipv4Subnet) overlaps an existing network with subnet \(overlap)")
            }

            args += ["--subnet", ipv4Subnet.description]
        }

        if let ipv6Subnet = configuration.ipv6Subnet {
            if let overlap = serviceStates.values.compactMap(\.status.ipv6Subnet).first(where: { $0.overlaps(ipv6Subnet) }) {
                throw ContainerizationError(.exists, message: "IPv6 subnet \(ipv6Subnet) overlaps an existing network with subnet \(overlap)")
            }

            args += ["--subnet-v6", ipv6Subnet.description]
        }

        if let variant = configuration.options["variant"] {
            args += ["--variant", variant]
        }

        let entityPath = try store.entityPath(configuration.id)
        try helpers.register(networkPlugin, configuration.id, URL(filePath: entityPath.string), args)
    }

    private func deregisterService(configuration: NetworkConfiguration) async throws {
        try helpers.deregister(networkPlugin(of: configuration), configuration.id)
    }

    private func isServiceRegistered(configuration: NetworkConfiguration) throws -> Bool {
        try helpers.isRegistered(networkPlugin(of: configuration), configuration.id)
    }

    private func networkPlugin(of configuration: NetworkConfiguration) throws -> Plugin {
        guard let networkPlugin = self.networkPlugins.first(where: { $0.name == configuration.plugin }) else {
            throw ContainerizationError(
                .notFound,
                message: "unable to locate network plugin \(configuration.plugin)"
            )
        }
        return networkPlugin
    }
}

extension NetworksService {
    private func removeServiceState(key: String) {
        self.serviceStates.removeValue(forKey: key)
        self.failedNetworks[key] = nil
    }

    private func setServiceState(key: String, value: NetworkEntry) {
        self.serviceStates[key] = value
        self.failedNetworks[key] = nil
    }
}

extension CIDRv4 {
    fileprivate func overlaps(_ other: CIDRv4) -> Bool {
        contains(other.lower) || other.contains(lower)
    }
}

extension CIDRv6 {
    fileprivate func overlaps(_ other: CIDRv6) -> Bool {
        contains(other.lower) || other.contains(lower)
    }
}
