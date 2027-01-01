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

import CVersion
import ContainerAPIClient
import ContainerNetworkClient
import ContainerPersistence
import ContainerPlugin
import ContainerResource
import ContainerRuntimeClient
import ContainerXPC
import Containerization
import ContainerizationEXT4
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Foundation
import Logging
import SystemPackage

public actor ContainersService {
    struct ContainerState {
        /// Identifies the container also when it is renamed.
        var instance = UUID()
        var snapshot: ContainerSnapshot
        var client: RuntimeClient? = nil
        /// Identifies the bootstrap that `client` comes from, to tell an exit of an earlier run.
        var run: UUID? = nil
        /// What the runtime knows the container by while it runs, and its helper is registered as until its VM
        /// stops: its ID when it was bootstrapped, or another if that was still in use. A rename doesn't
        /// change it. The bundle records it, for a restarted API server: see `RuntimeRecord`.
        var runtimeID: String? = nil
        /// The network attachments of its VM, until that stops.
        var attachments: [Attachment] = []
        /// Being deleted: it still holds its ID, names, networks and volumes, but isn't found any more.
        var isBeingRemoved = false

        /// Stopped and not bootstrapped: a bootstrapped container has a runtime client but stays stopped
        /// until its init process starts.
        var isIdle: Bool { snapshot.status == .stopped && client == nil }

        /// Bootstrapped, and its init process not started yet.
        var isStarting: Bool { snapshot.status == .stopped && !isIdle }

        var statusDescription: String { isStarting ? "starting" : "\(snapshot.status)" }

        /// Records that the container runs, as its runtime reports.
        mutating func markActive(_ sandbox: SandboxSnapshot, client: RuntimeClient) {
            self.client = client
            // One that is stopping counts as running until it exits, as when the API server stops it.
            snapshot.status = sandbox.status == .paused ? .paused : .running
            snapshot.networks = sandbox.networks
            // Runtimes of earlier versions don't report it.
            snapshot.startedDate = sandbox.containers.first?.startedDate
        }

        mutating func markIdle() {
            snapshot.status = .stopped
            snapshot.networks = []
            client = nil
            run = nil
        }

        /// What the runtime knows the init process by.
        var initProcessID: String { runtimeID ?? snapshot.id }

        func getClient() throws -> RuntimeClient {
            guard let client else {
                var message = "no runtime client exists"
                if snapshot.status == .stopped {
                    message += ": container is stopped"
                }
                throw ContainerizationError(.invalidState, message: message)
            }
            return client
        }
    }

    private static let machServicePrefix = "com.apple.container"
    private static let launchdDomainString = try! ServiceManager.getDomainString()

    private let log: Logger
    private let containerRoot: URL
    private let pluginLoader: PluginLoader
    private let runtimePlugins: [Plugin]
    private let exitMonitor: ExitMonitor
    private let containerSystemConfig: ContainerSystemConfig

    private let runtimeHelpers: RuntimeHelpers

    // Two levels of locks, taken in this order:
    //
    // 1. `containerLocks`, by container ID. An operation holds the lock of its container and, for a container
    //    sharing the network of another, of the one whose VM it runs in, VM boots and teardowns included.
    //    The state and bundle of a container only change under its lock, or that of the container whose VM it
    //    runs in.
    // 2. `lock`, for what must be consistent across containers: which IDs, hostnames, aliases, networks and
    //    volumes they hold. It is needed to add to these, or to rely on nothing being added. Never request
    //    a container's lock, or wait for a runtime helper, while holding it.
    private var containerLocks = ContainerLocks()
    /// Held by operations that may free what a container holds, from before they wait for its lock, with its ID.
    private var teardowns: [ContainerLocks.Ticket: String] = [:]
    private let lock: AsyncLock
    private var containers: [String: ContainerState]
    /// Deleted containers whose VM still runs containers sharing its network, by container ID.
    private var retiredPods: [String: RetiredPod] = [:]
    /// Runs of an earlier API server, by container instance, and how they ended, for the clients that were waiting
    /// for them: they may wait again only after the container is stopped or removed. Until the ID is used again.
    private var earlierRuns: [UUID: EarlierRun] = [:]
    private struct EarlierRun {
        /// The ID of the container.
        var id: String
        /// How it ended, or nil while it runs.
        var status: ExitStatus?
    }
    /// How many renames are under way.
    private var renames = 0
    /// The directory under the container root holding retired bundles.
    static let retiredDirectory = ".retired"

    // FIXME: Find a better mechanism for services running on the APIServer to work with each other
    private var networkPlugin: @Sendable (String) async throws -> String? = { _ in nil }
    private var renameAttachment: @Sendable (Attachment, AttachmentOptions) async throws -> Void = { _, _ in }
    /// Running containers that were renamed, maybe not on their networks before the API server crashed.
    private var unsyncedNames: Set<String> = []

    /// Reconnects to the containers that run in `remainingHelpers`: see `remainingRuntimeHelpers`.
    public init(
        appRoot: URL,
        pluginLoader: PluginLoader,
        containerSystemConfig: ContainerSystemConfig,
        log: Logger,
        debugHelpers: Bool = false,
        remainingHelpers: [RuntimeHelper]
    ) async throws {
        try await self.init(
            appRoot: appRoot, pluginLoader: pluginLoader, containerSystemConfig: containerSystemConfig, log: log,
            runtimeHelpers: .launchd(loader: pluginLoader, debug: debugHelpers), remainingHelpers: remainingHelpers)
    }

    init(
        appRoot: URL,
        pluginLoader: PluginLoader,
        containerSystemConfig: ContainerSystemConfig,
        log: Logger,
        runtimeHelpers: RuntimeHelpers,
        remainingHelpers: [RuntimeHelper],
        reconnectTimeout: Duration = .seconds(20)
    ) async throws {
        let containerRoot = appRoot.appendingPathComponent("containers")
        try PathUtils.createDirectoryExcludingFromBackup(containerRoot)
        self.exitMonitor = ExitMonitor(log: log)
        self.lock = AsyncLock(log: log)
        self.containerRoot = containerRoot
        self.pluginLoader = pluginLoader
        self.containerSystemConfig = containerSystemConfig
        self.log = log
        self.runtimeHelpers = runtimeHelpers
        self.runtimePlugins = pluginLoader.findPlugins().filter { $0.hasType(.runtime) }
        let state = try await Self.loadAtBoot(
            root: containerRoot, runtimePlugins: runtimePlugins, dnsDomain: containerSystemConfig.dns.domain, helpers: remainingHelpers,
            reconnector: RuntimeReconnector(helpers: runtimeHelpers, timeout: reconnectTimeout, log: log), log: log)
        self.containers = state.containers
        self.retiredPods = state.retiredPods
        for (id, status) in state.exits {
            guard let container = state.containers[id] else { continue }
            self.earlierRuns[container.instance] = .init(id: id, status: status)
        }
        self.unsyncedNames = state.renamed

        for (id, var container) in state.containers {
            guard let client = container.client else { continue }
            container.run = try await self.registerRun(of: container)
            self.containers[id] = container
            self.earlierRuns[container.instance] = .init(id: id)
            try await self.trackExit(of: container, client: client)
        }
        for id in state.reapable {
            log.info("reap auto-remove container", metadata: ["id": "\(id)"])
            try await self.withContainerLock(id, isTeardown: true, logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
                try await self.cleanUp(id: id, context: context)
            }
        }
    }

    public func setNetworksService(_ service: NetworksService) async {
        self.setNetworkPluginLookup { [weak service] in try await service?.plugin(for: $0) }
        await self.setAttachmentRename { [weak service] in try await service?.rename($0, to: $1) }
    }

    /// Sets how to find the plugin of a network by its ID.
    func setNetworkPluginLookup(_ lookup: @escaping @Sendable (String) async throws -> String?) {
        self.networkPlugin = lookup
    }

    /// Sets how to give an attachment other names on its network, and finishes that for renames that a crash
    /// of the API server interrupted.
    func setAttachmentRename(_ rename: @escaping @Sendable (Attachment, AttachmentOptions) async throws -> Void) async {
        self.renameAttachment = rename
        let states = self.unsyncedNames.compactMap { self.containers[$0] }
        await self.applyNames(states.flatMap { zip($0.attachments, $0.snapshot.configuration.networks.map(\.options)) })
        self.unsyncedNames = []
    }

    /// Runs `body` holding the lock of container `id`, of the container whose network it shares, if any, and
    /// of `other`. `isTeardown` marks an operation that may free what the container holds: see
    /// `waitForTeardowns`.
    private func withContainerLock<T: Sendable>(
        _ id: String,
        and other: String? = nil,
        isTeardown: Bool = false,
        logMetadata: Logger.Metadata,
        _ body: @Sendable @escaping (ContainerLocks.Ticket) async throws -> T
    ) async rethrows -> T {
        func lockIDs() -> Set<String> {
            Set([id, other, self.containers[id]?.snapshot.configuration.networkContainer].compactMap { $0 })
        }

        let teardown = isTeardown ? self.beginTeardown(of: id) : nil
        defer {
            if let teardown {
                self.endTeardown(teardown)
            }
        }

        log.debug("acquiring container lock", metadata: logMetadata)
        var ids: Set<String>
        var ticket: ContainerLocks.Ticket
        while true {
            ids = lockIDs()
            ticket = await self.acquire(ids)
            // The container whose network it shares may have been renamed meanwhile.
            if lockIDs().isSubset(of: ids) { break }
            self.containerLocks.release(ticket)
        }
        log.debug("holding container lock", metadata: logMetadata)
        defer {
            log.debug("releasing container lock", metadata: logMetadata)
            self.containerLocks.release(ticket)
        }
        return try await body(ticket)
    }

    /// The ID that the container `instance` has now, or nil if it is gone.
    private func id(of instance: UUID) -> String? {
        self.containers.first { $0.value.instance == instance }?.key
    }

    /// Runs `body` with the ID of the container `instance`, holding its lock as `withContainerLock` does. A
    /// rename may change the ID while this waits. Returns false if the container is gone.
    @discardableResult
    private func withContainerLock(
        of instance: UUID,
        isTeardown: Bool = false,
        function: String = #function,
        _ body: @Sendable @escaping (String, ContainerLocks.Ticket) async throws -> Void
    ) async throws -> Bool {
        while let id = self.id(of: instance) {
            let isDone = try await self.withContainerLock(id, isTeardown: isTeardown, logMetadata: ["acquirer": "\(function)", "id": "\(id)"]) { context in
                guard await self.id(of: instance) == id else { return false }
                try await body(id, context)
                return true
            }
            if isDone { return true }
        }
        return false
    }

    /// Lets others wait for a teardown of container `id`: see `withReservation`.
    private func beginTeardown(of id: String) -> ContainerLocks.Ticket {
        // Not the ticket for the lock, which a rename may replace.
        let teardown = self.containerLocks.request([])
        self.teardowns[teardown] = id
        return teardown
    }

    private func endTeardown(_ teardown: ContainerLocks.Ticket) {
        self.teardowns[teardown] = nil
        self.containerLocks.release(teardown)
    }

    private func acquire(_ ids: Set<String>, after predecessors: Set<ContainerLocks.Ticket> = []) async -> ContainerLocks.Ticket {
        let ticket = self.containerLocks.request(ids, after: predecessors)
        await withCheckedContinuation { self.containerLocks.wait(for: ticket, $0) }
        return ticket
    }

    /// Runs `body` holding the lock of container `id` and `lock`, to change what the container holds.
    ///
    /// A container being torn down keeps its ID, names, networks and volumes until it's gone. If one of
    /// them is taken, `body` runs again after the teardowns that were requested before this call.
    private func withReservation(
        _ id: String,
        and other: String? = nil,
        logMetadata: Logger.Metadata,
        _ body: @Sendable @escaping (ContainerLocks.Ticket) async throws -> Void
    ) async throws {
        func attempt() async throws {
            try await self.withContainerLock(id, and: other, logMetadata: logMetadata) { context in
                try await self.lock.withLock(logMetadata: logMetadata) { _ in try await body(context) }
            }
        }
        let teardowns = Set(self.teardowns.keys)
        do {
            try await attempt()
        } catch let error as ContainerizationError where error.code == .exists && !teardowns.isEmpty {
            await self.waitForTeardowns(teardowns)
            try await attempt()
        }
    }

    /// Waits for `teardowns`, so that what they free counts as free.
    private func waitForTeardowns(_ teardowns: Set<ContainerLocks.Ticket>) async {
        self.containerLocks.release(await self.acquire([], after: teardowns))
    }

    /// What the service starts with.
    private struct BootState {
        var containers: [String: ContainerState] = [:]
        var retiredPods: [String: RetiredPod] = [:]
        var exits: [String: ExitStatus] = [:]
        /// The auto-remove containers that don't run.
        var reapable: [String] = []
        /// The containers that were renamed while their VM ran, which it still does.
        var renamed: Set<String> = []
    }

    private static func loadAtBoot(
        root: URL, runtimePlugins: [Plugin], dnsDomain: String?, helpers: [RuntimeHelper], reconnector: RuntimeReconnector, log: Logger
    ) async throws -> BootState {
        var directories = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        directories = directories.filter {
            $0.isDirectory && $0.lastPathComponent != Self.retiredDirectory
        }

        var bundles = directories.map { dir in
            StoredBundle(
                path: dir, loaded: Result { try Self.getContainerConfiguration(at: dir) }, runtimeRecord: ContainerResource.Bundle(path: dir).runtimeRecord)
        }
        Self.finishInterruptedRenames(&bundles, root: root, dnsDomain: dnsDomain, log: log)
        let retired = Self.retiredBundles(root: root)

        // Before any bundle is deleted: a VM may run from it.
        let (running, exits, unreachable) = await reconnector.reconnect(
            to: helpers,
            containers: bundles.compactMap { bundle in
                guard let (config, _) = try? bundle.loaded.get(), config.id == bundle.path.lastPathComponent else { return nil }
                return .init(configuration: config, bundle: bundle.path, recordedRuntimeID: bundle.runtimeRecord?.runtimeID)
            },
            retired: retired.compactMap { path, config, runtimeID in config.map { .init(configuration: $0, bundle: path, recordedRuntimeID: runtimeID) } })

        var state = BootState(exits: exits)
        let runningPods = Set(running.values.compactMap(\.snapshot.configuration.networkContainer))
        for (path, configuration, runtimeID) in retired {
            // The VM of one that is unreachable may still run: until a later boot, its ID stays taken.
            if let configuration, runningPods.contains(configuration.id) || unreachable.contains(configuration.id) {
                state.retiredPods[configuration.id] = RetiredPod(configuration: configuration, bundle: path, runtimeID: runtimeID ?? configuration.id)
            } else {
                await Self.deleteBundle(at: path, configuration: configuration, plugins: runtimePlugins, log: log)
            }
        }

        for bundle in bundles {
            let dir = bundle.path
            do {
                let (config, options) = try bundle.loaded.get()
                // Keep a bundle whose interrupted rename failed to finish for a later boot or for repair:
                // the catch below would delete it.
                guard config.id == dir.lastPathComponent else {
                    continue
                }

                guard runtimePlugins.contains(where: { $0.name == config.runtimeHandler }) else {
                    throw ContainerizationError(
                        .internalError,
                        message: "failed to find runtime plugin \(config.runtimeHandler)"
                    )
                }

                var container = running[config.id] ?? ContainerState(snapshot: .init(configuration: config, status: .stopped, networks: []))
                let record = bundle.runtimeRecord
                container.instance = record?.instance ?? container.instance
                if container.client != nil || runningPods.contains(config.id) || unreachable.contains(config.id) {
                    container.runtimeID = record?.runtimeID ?? config.id
                    if record == nil {
                        try? ContainerResource.Bundle(path: dir).setRuntimeRecord(.init(runtimeID: config.id, instance: container.instance))
                    } else if record?.isRenamed == true {
                        state.renamed.insert(config.id)
                    }
                } else {
                    ContainerResource.Bundle(path: dir).removeRuntimeRecord(log: log)
                }
                state.containers[config.id] = container
                // One that is unreachable may still run from its bundle.
                if running[config.id] == nil, !unreachable.contains(config.id), options?.autoRemove ?? false {
                    state.reapable.append(config.id)
                }
            } catch {
                try? FileManager.default.removeItem(at: dir)
                log.warning(
                    "failed to load container",
                    metadata: [
                        "path": "\(dir.path)",
                        "error": "\(error)",
                    ])
            }
        }

        // The runtime reports the names that the attachments had when it was bootstrapped.
        for (id, container) in state.containers where container.client != nil {
            let pod = container.snapshot.configuration.networkContainer ?? id
            let attachments = Self.named(container.snapshot.networks, by: state.containers[pod]?.snapshot.configuration ?? state.retiredPods[pod]?.configuration)
            state.containers[id]?.snapshot.networks = attachments
            state.containers[pod]?.attachments = attachments
        }
        return state
    }

    /// `attachments` of the VM of the container of `configuration`, with the hostnames they have there.
    private static func named(_ attachments: [Attachment], by configuration: ContainerConfiguration?) -> [Attachment] {
        guard let configuration, attachments.count == configuration.networks.count else {
            return attachments
        }
        return zip(attachments, configuration.networks).map { $0.renamed(to: $1.options.hostname) }
    }

    /// `attachments` as the runtime of the container of `configuration` reports them, with their current hostnames.
    private func named(_ attachments: [Attachment], reportedBy configuration: ContainerConfiguration) -> [Attachment] {
        let pod = configuration.networkContainer ?? configuration.id
        return Self.named(attachments, by: self.containers[pod]?.snapshot.configuration ?? self.retiredPods[pod]?.configuration)
    }

    /// The bundles retired while their VM ran other containers, with their configuration if it's readable.
    private static func retiredBundles(root: URL) -> [(path: URL, configuration: ContainerConfiguration?, runtimeID: String?)] {
        let retired = root.appendingPathComponent(Self.retiredDirectory)
        let paths = (try? FileManager.default.contentsOfDirectory(at: retired, includingPropertiesForKeys: nil)) ?? []
        return paths.map {
            let bundle = ContainerResource.Bundle(path: $0)
            return ($0, try? bundle.configuration, bundle.runtimeRecord?.runtimeID)
        }
    }

    /// Runs the runtime's cleanup hook for the bundle at `path`, then deletes it.
    private static func deleteBundle(at path: URL, configuration: ContainerConfiguration?, plugins: [Plugin], log: Logger) async {
        if let configuration {
            if let plugin = plugins.first(where: { $0.name == configuration.runtimeHandler }) {
                await RuntimeCleanupHook.run(plugin: plugin, root: path, id: configuration.id, log: log)
            } else {
                log.warning(
                    "no runtime plugin for container; skipping cleanup hook", metadata: ["id": "\(configuration.id)", "runtime": "\(configuration.runtimeHandler)"])
            }
        }
        // Always try to delete the bundle directory, even if it's incomplete
        do {
            try ContainerResource.Bundle(path: path).delete()
        } catch {
            log.warning("failed to delete bundle for container", metadata: ["path": "\(path.path)", "error": "\(error)"])
        }
    }

    /// The runtime helpers left from an earlier run of the API server, to pass to the service.
    /// Without them it would take running containers for stopped, so don't start it if this fails.
    public static func remainingRuntimeHelpers(loader: PluginLoader) throws -> [RuntimeHelper] {
        let labels = try ServiceManager.enumerate()
        return loader.findPlugins().filter { $0.hasType(.runtime) }.flatMap { plugin in
            Self.instanceIDs(in: labels, of: plugin.getLaunchdLabel()).map { RuntimeHelper(runtime: plugin.name, id: $0) }
        }
    }

    /// The instance IDs of the launchd jobs in `labels` that run instances of the service labelled `label`.
    static func instanceIDs(in labels: [String], of label: String) -> [String] {
        labels.compactMap { $0.hasPrefix("\(label).") ? String($0.dropFirst(label.count + 1)) : nil }
    }

    /// List containers matching the given filters.
    public func list(filters: ContainerListFilters = .all) async throws -> [ContainerSnapshot] {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)"
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)"
                ]
            )
        }

        let labelPatterns: [(key: String, regex: Regex<AnyRegexOutput>)] = try filters.labels.map { key, pattern in
            do {
                return (key: key, regex: try Regex(pattern))
            } catch {
                throw ContainerizationError(
                    .invalidArgument, message: "failed to compile regex '\(pattern)' for \(key)",
                    cause: error)
            }
        }

        return self.containers.values.compactMap { state -> ContainerSnapshot? in
            guard !state.isBeingRemoved else {
                return nil
            }
            let snapshot = state.snapshot

            if !filters.ids.isEmpty {
                guard filters.ids.contains(snapshot.id) else {
                    return nil
                }
            }

            if let status = filters.status {
                guard snapshot.status == status else {
                    return nil
                }
            }

            for (key, regex) in labelPatterns {
                let label = snapshot.configuration.labels[key] ?? ""

                guard label.contains(regex) else {
                    return nil
                }
            }

            return snapshot
        }
    }

    /// The attachments to network `id` of containers whose VM is running, also of those not started yet.
    func attachments(to id: String) async -> [Attachment] {
        // A rename changes the names on the network first. It doesn't wait for a network, but fails.
        while self.renames > 0 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        var attachments = [Attachment]()
        for state in self.containers.values {
            guard let client = state.client else { continue }
            var networks = state.snapshot.networks
            let configuration = state.snapshot.configuration
            if networks.isEmpty, configuration.networkContainer != nil || configuration.networks.contains(where: { $0.network == id }) {
                // Not started yet, so only its runtime knows them.
                do {
                    networks = named(try await Timeout.abandon(after: .seconds(5)) { try await client.state().networks }, reportedBy: configuration)
                } catch {
                    log.warning("failed to get a container's networks", metadata: ["id": "\(configuration.id)", "error": "\(error)"])
                }
            }
            attachments += networks.filter { $0.network == id }
        }
        return attachments
    }

    /// The addresses of `attachments(to:)`, for a new helper of the network to keep.
    func reservedAttachments(to id: String) async -> [ReservedAttachment] {
        await self.attachments(to: id).map {
            ReservedAttachment(hostname: $0.hostname, ipv4Address: $0.ipv4Address.address, ipv6Address: $0.ipv6Address?.address)
        }
    }

    /// Execute an operation with the current container list while maintaining atomicity
    /// This prevents race conditions where containers are created during the operation
    /// The list includes deleted containers whose VM still holds their networks and volumes.
    public func withContainerList<T: Sendable>(
        logMetadata: Logger.Metadata? = nil,
        _ operation: @Sendable @escaping ([ContainerSnapshot]) async throws -> T
    ) async throws -> T {
        await self.waitForTeardowns(Set(self.teardowns.keys))
        return try await lock.withLock(logMetadata: logMetadata) { context in
            let snapshots = await Self.snapshots(of: self.containers, retired: self.retiredPods)
            return try await operation(snapshots)
        }
    }

    /// A deleted container whose VM still runs containers sharing its network.
    struct RetiredPod {
        let configuration: ContainerConfiguration
        /// Its bundle, which the VM runs from.
        let bundle: URL
        /// What its helper is registered as.
        let runtimeID: String
    }

    /// The snapshots of `containers` and, as stopped, of the `retired` pods.
    static func snapshots(of containers: [String: ContainerState], retired: [String: RetiredPod]) -> [ContainerSnapshot] {
        containers.values.map { $0.snapshot }
            + retired.values.map { ContainerSnapshot(configuration: $0.configuration, status: .stopped, networks: [], startedDate: nil) }
    }

    /// Calculate disk usage for containers
    /// - Returns: Tuple of (total count, active count, total size, reclaimable size)
    public func calculateDiskUsage() async -> (Int, Int, UInt64, UInt64) {
        await lock.withLock(logMetadata: ["acquirer": "\(#function)"]) { _ in
            var totalSize: UInt64 = 0
            var reclaimableSize: UInt64 = 0
            var activeCount = 0

            for (id, state) in await self.containers {
                let bundlePath = self.containerRoot.appendingPathComponent(id)
                let containerSize = FileManager.default.allocatedSize(of: bundlePath)
                totalSize += containerSize

                if state.snapshot.status.isActive {
                    activeCount += 1
                } else {
                    // Stopped containers are reclaimable
                    reclaimableSize += containerSize
                }
            }

            return (await self.containers.count, activeCount, totalSize, reclaimableSize)
        }
    }

    /// Get set of image references used by containers (for disk usage calculation)
    /// - Returns: Set of image references currently in use
    public func getActiveImageReferences() async -> Set<String> {
        await lock.withLock(logMetadata: ["acquirer": "\(#function)"]) { _ in
            var imageRefs = Set<String>()
            for (_, state) in await self.containers {
                imageRefs.insert(state.snapshot.configuration.image.reference)
            }
            return imageRefs
        }
    }

    /// Create a new container from the provided id and configuration.
    public func create(configuration: ContainerConfiguration, kernel: Kernel, options: ContainerCreateOptions, initImage: String? = nil, runtimeData: Data? = nil) async throws {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(configuration.id)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(configuration.id)",
                ]
            )
        }

        try await self.withReservation(
            configuration.id, and: configuration.networkContainer, logMetadata: ["acquirer": "\(#function)", "id": "\(configuration.id)"]
        ) { context in
            try await self.checkIDFree(configuration.id)

            try AttachmentNameValidator.validate(networks: configuration.networks, existing: await self.attachments(excluding: nil))
            if let networkContainer = configuration.networkContainer {
                try await self.validateNetworkContainer(networkContainer, for: configuration)
            }

            guard self.runtimePlugins.first(where: { $0.name == configuration.runtimeHandler }) != nil else {
                throw ContainerizationError(
                    .notFound,
                    message: "unable to locate runtime plugin \(configuration.runtimeHandler); pass --runtime to select one"
                )
            }

            try ContainerConfiguration.Resources.validate(memoryInBytes: configuration.resources.memoryInBytes)

            let path = self.containerRoot.appendingPathComponent(configuration.id)
            // A bundle whose interrupted rename failed to finish at boot is kept on disk but not listed.
            // Other leftovers, such as a bundle whose delete failed, are overwritten.
            if let (stored, _) = try? Self.getContainerConfiguration(at: path), stored.id != configuration.id {
                throw ContainerizationError(.exists, message: "container bundle already exists: \(configuration.id)")
            }
            let systemPlatform = kernel.platform

            // Fetch init image (custom or default)
            self.log.debug(
                "ContainersService: get init block",
                metadata: [
                    "id": "\(configuration.id)"
                ]
            )
            let initFilesystem = try await self.getInitBlock(for: systemPlatform.ociPlatform(), imageRef: initImage)

            do {
                self.log.debug(
                    "create snapshot",
                    metadata: [
                        "id": "\(configuration.id)",
                        "ref": "\(configuration.image.reference)",
                    ])
                let containerImage = ClientImage(description: configuration.image)
                let imageFs = try await options.rootFsOverride == nil ? containerImage.getCreateSnapshot(platform: configuration.platform) : nil

                self.log.debug(
                    "configure runtime",
                    metadata: [
                        "id": "\(configuration.id)",
                        "kernel": "\(kernel.path)",
                        "initfs": "\(initImage ?? self.containerSystemConfig.vminit.image)",
                    ])
                let runtimeConfig = RuntimeConfiguration(
                    path: path,
                    initialFilesystem: initFilesystem,
                    kernel: kernel,
                    containerConfiguration: configuration,
                    containerRootFilesystem: imageFs,
                    options: options,
                    runtimeData: runtimeData
                )

                try runtimeConfig.writeRuntimeConfiguration()

                await self.forgetEarlierRun(of: configuration.id)
                let snapshot = ContainerSnapshot(
                    configuration: configuration,
                    status: .stopped,
                    networks: [],
                    startedDate: nil
                )
                await self.setContainerState(configuration.id, ContainerState(snapshot: snapshot), context: context)
            } catch {
                throw error
            }
        }
    }

    /// Bootstrap the init process of the container. Returns what identifies the container also when it is renamed.
    @discardableResult
    public func bootstrap(id: String, stdio: [FileHandle?], dynamicEnv: [String: String]) async throws -> UUID {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "env": "\(dynamicEnv)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        return try await self.withContainerLock(id, logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
            var state = try await self.getContainerState(id: id, context: context)

            // We've already bootstrapped this container. Ideally we should be able to
            // return some sort of error code from the sandbox svc to check here, but this
            // is also a very simple check and faster than doing an rpc to get the same result.
            if state.client != nil {
                return state.instance
            }

            let path = self.containerRoot.appendingPathComponent(id)
            let (config, _) = try Self.getContainerConfiguration(at: path)
            try AttachmentNameValidator.validateStored(id: id, networks: config.networks)

            if let networkContainer = config.networkContainer {
                try await self.bootstrapGuest(
                    id: id, podID: networkContainer, path: path, stdio: stdio, dynamicEnv: dynamicEnv, state: state, context: context)
                return state.instance
            }

            var networkBootstrapInfos = [NetworkBootstrapInfo]()
            for n in config.networks {
                guard let plugin = try await self.networkPlugin(n.network) else {
                    throw ContainerizationError(.internalError, message: "failed to get plugin for network \(n.network)")
                }
                networkBootstrapInfos.append(NetworkBootstrapInfo(plugin: plugin))
            }

            if !(await self.activeGuests(of: id).isEmpty) {
                // Containers sharing its network still run in its VM, whose helper starts it there again,
                // or in a new VM if they stopped since.
                try await self.bootstrapInRunningHelper(
                    id: id, guest: nil, networkBootstrapInfos: networkBootstrapInfos, stdio: stdio, dynamicEnv: dynamicEnv, state: state, context: context)
                return state.instance
            }

            if let previous = state.runtimeID {
                // Deregistering its helper failed when it stopped. Its VM may still run on the same disk.
                try await self.runtimeHelpers.deregister(Self.fullLaunchdServiceLabel(runtimeName: config.runtimeHandler, instanceId: previous))
            }
            let runtimeID = try await self.assignRuntimeID(to: state)
            state.runtimeID = runtimeID
            do {
                try await self.runtimeHelpers.register(
                    self.runtimePlugins.first { $0.name == config.runtimeHandler }!, runtimeID, path)

                let runtime = state.snapshot.configuration.runtimeHandler
                let runtimeClient = try await self.runtimeHelpers.connect(runtimeID, runtime, nil)
                try await runtimeClient.bootstrap(root: path, stdio: stdio, networkBootstrapInfos: networkBootstrapInfos, dynamicEnv: dynamicEnv)

                state.run = try await self.registerRun(of: state)
                state.client = runtimeClient
                await self.setContainerState(id, state, context: context)
            } catch {
                let label = Self.fullLaunchdServiceLabel(
                    runtimeName: config.runtimeHandler,
                    instanceId: runtimeID
                )

                do {
                    try await self.runtimeHelpers.deregister(label)
                    await self.releaseRuntimeID(of: id)
                } catch {
                    self.log.error("failed to deregister runtime service", metadata: ["id": "\(id)", "error": "\(error)"])
                    await self.setContainerState(id, state, context: context)
                }
                throw error
            }
            return state.instance
        }
    }

    /// Create a new process in the container. Returns what identifies the container also when it is renamed.
    @discardableResult
    public func createProcess(
        id: String,
        processID: String,
        config: ProcessConfiguration,
        stdio: [FileHandle?]
    ) async throws -> UUID {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "processId": "\(processID)",
                "command": "\(config.arguments.isEmpty ? "" : config.arguments[0])",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        let state = try self._getContainerState(id: id)
        // Either is taken for the init process: by this service, or by the runtime.
        guard processID != id, processID != state.initProcessID else {
            throw ContainerizationError(.exists, message: "process \(processID) already exists in container \(id)")
        }
        let client = try state.getClient()
        try await client.createProcess(
            processID,
            config: config,
            stdio: stdio
        )
        return state.instance
    }

    /// The state of container `id`: if the caller has a handle, of the container `instance`, which was `id` when it
    /// got that.
    private func currentState(id: String, instance: UUID?) throws -> ContainerState {
        guard let instance else {
            return try self._getContainerState(id: id)
        }
        guard let current = self.id(of: instance) else {
            // Another container may have the ID now.
            throw Self.notFound(id: id)
        }
        return try self._getContainerState(id: current)
    }

    /// Process `processID` of container `id`, as `currentState` finds that, and what the runtime knows it by.
    private func process(
        _ processID: String, of id: String, instance: UUID?
    ) throws -> (state: ContainerState, client: RuntimeClient, isInit: Bool, runtimeProcessID: String) {
        // Not by the current ID, which an exec process may have too after a rename.
        let isInit = Self.isInitProcess(id: id, processID: processID)
        let state = try self.currentState(id: id, instance: instance)
        return (state, try state.getClient(), isInit, isInit ? state.initProcessID : processID)
    }

    /// Start a process in a container. This can either be a process created via
    /// createProcess, or the init process of the container which requires
    /// id == processID.
    ///
    /// Like the other operations on processes, it finds a container renamed since `bootstrap` or
    /// `createProcess` by the `instance` that they returned.
    public func startProcess(id: String, processID: String, instance: UUID? = nil) async throws {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "processId": "\(processID)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                    "processId": "\(processID)",
                ]
            )
        }

        let isInit = Self.isInitProcess(id: id, processID: processID)
        let isFound = try await self.withContainerLock(of: self.currentState(id: id, instance: instance).instance) { id, context in
            var state = try await self.getContainerState(id: id, context: context)

            if state.snapshot.status == .running && isInit {
                return
            }
            if state.snapshot.status == .paused {
                throw ContainerizationError(.invalidState, message: "container \(id) is paused, unpause it instead")
            }

            let client = try state.getClient()
            guard isInit else {
                try await client.startProcess(processID)
                return
            }

            do {
                try await client.startProcess(state.initProcessID)

                try await self.trackExit(of: state, client: client)

                state.markActive(try await client.state(), client: client)
                state.snapshot.networks = await self.named(state.snapshot.networks, reportedBy: state.snapshot.configuration)
                state.attachments = state.snapshot.networks
                state.snapshot.startedDate = state.snapshot.startedDate ?? Date()
                await self.setContainerState(id, state, context: context)
            } catch {
                await self.tearDownFailedStart(id: id, client: client, run: state.run, context: context)
                throw error
            }
        }
        guard isFound else {
            throw Self.notFound(id: id)
        }
    }

    /// Stops a container whose init process failed to start, so that it isn't left bootstrapped: that would
    /// refuse a rename.
    private func tearDownFailedStart(id: String, client: RuntimeClient, run: UUID?, context: ContainerLocks.Ticket) async {
        let teardown = self.beginTeardown(of: id)
        defer { self.endTeardown(teardown) }
        do {
            try await client.stop(options: .default)
        } catch let error as ContainerizationError where error.code == .interrupted {
            // Its helper is gone.
        } catch {
            // Its process may still run in a VM that others use. A later stop tries again.
            self.log.error("failed to stop a container that failed to start", metadata: ["id": "\(id)", "error": "\(error)"])
            return
        }
        try? await self.handleContainerExit(id: id, run: run, code: nil, context: context)
    }

    /// Pause a running container.
    public func pause(id: String) async throws {
        try await transition(id, from: .running, to: .paused) { try await $0.pause() }
    }

    /// Change the memory limit of a running container, up to the memory it was started with.
    public func setMemory(id: String, bytes: UInt64) async throws {
        try ContainerConfiguration.Resources.validate(memoryInBytes: bytes)
        try await self.withContainerLock(id, logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
            // Shrinking the VM would squeeze the containers sharing it.
            try await self.checkNoActiveGuests(of: id, before: "have its memory changed")
            let state = try await self.getContainerState(id: id, context: context)
            guard state.snapshot.status == .running else {
                throw ContainerizationError(.invalidState, message: "container \(id) is \(state.snapshot.status), not running")
            }
            // The runtime checks the limit against the memory the container started with.
            try await state.getClient().setMemory(bytes)
        }
    }

    /// Resume a paused container.
    public func resume(id: String) async throws {
        try await transition(id, from: .paused, to: .running) { try await $0.resume() }
    }

    /// Moves a container's status from `from` to `to`, running `operation` on its runtime first.
    private func transition(
        _ id: String,
        from: RuntimeStatus,
        to: RuntimeStatus,
        _ operation: @escaping @Sendable (RuntimeClient) async throws -> Void
    ) async throws {
        try await self.withContainerLock(id, logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
            var state = try await self.getContainerState(id: id, context: context)
            guard state.snapshot.status == from else {
                throw ContainerizationError(.invalidState, message: "container \(id) is \(state.snapshot.status), not \(from)")
            }
            if to == .paused {
                // Under the lock, so no guest joins before the pause.
                try await self.checkNoActiveGuests(of: id, before: "be paused")
            }
            let client = try state.getClient()
            do {
                try await operation(client)
            } catch {
                // The runtime may have changed state before failing, or be in `to` already.
                guard let status = try? await client.state().status, status == from || status == to else {
                    throw error
                }
                state.snapshot.status = status
                await self.setContainerState(id, state, context: context)
                guard status == to else {
                    throw error
                }
                return
            }
            state.snapshot.status = to
            await self.setContainerState(id, state, context: context)
        }
    }

    /// Send a signal to the container.
    public func kill(id: String, processID: String, instance: UUID? = nil, signal: String) async throws {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "processId": "\(processID)",
                "signal": "\(signal)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                    "processId": "\(processID)",
                ]
            )
        }

        let (state, client, isInit, runtimeProcessID) = try self.process(processID, of: id, instance: instance)
        do {
            try await client.kill(runtimeProcessID, signal: signal)
        } catch {
            await syncResumed(state.instance, client: client)
            throw error
        }

        // SIGKILL is guaranteed to terminate the target. When directed at the
        // container's init process, follow up with the same API-server cleanup
        // that `stop` performs.
        if isInit, (try? Signal(signal)) == .kill {
            try await handleContainerExit(of: state.instance, run: state.run)
        } else {
            await syncResumed(state.instance, client: client)
        }
    }

    /// The runtime resumes a paused container to deliver a signal; mark it running if it did.
    private func syncResumed(_ instance: UUID, client: RuntimeClient) async {
        guard let id = self.id(of: instance), self.containers[id]?.snapshot.status == .paused else {
            return
        }
        _ = try? await self.withContainerLock(of: instance) { id, context in
            var state = try await self.getContainerState(id: id, context: context)
            guard state.snapshot.status == .paused, try await client.state().status == .running else {
                return
            }
            state.snapshot.status = .running
            await self.setContainerState(id, state, context: context)
        }
    }

    /// Stop all containers inside the sandbox, aborting any processes currently
    /// executing inside the container, before stopping the underlying sandbox.
    public func stop(id: String, options: ContainerStopOptions) async throws {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        let state = try self._getContainerState(id: id, includingRemoved: true)

        // Stop should be idempotent.
        let client: RuntimeClient
        do {
            client = try state.getClient()
        } catch {
            return
        }

        var resolvedOptions = options
        if resolvedOptions.signal == nil, let stopSignal = state.snapshot.configuration.stopSignal {
            resolvedOptions.signal = stopSignal
        }

        do {
            try await client.stop(options: resolvedOptions)
        } catch let err as ContainerizationError {
            if err.code != .interrupted {
                throw err
            }
        }
        try await handleContainerExit(of: state.instance, run: state.run)
    }

    public func dial(id: String, port: UInt32) async throws -> FileHandle {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "port": "\(port)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                    "port": "\(port)",
                ]
            )
        }

        let state = try self._getContainerState(id: id)
        let client = try state.getClient()
        return try await client.dial(port)
    }

    /// Wait waits for the container's init process or exec to exit and returns the
    /// exit status.
    public func wait(id: String, processID: String, instance: UUID? = nil) async throws -> ExitStatus {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "processId": "\(processID)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                    "processId": "\(processID)",
                ]
            )
        }

        if Self.isInitProcess(id: id, processID: processID),
            let instance = instance ?? self.containers[id]?.instance ?? self.earlierRuns.first(where: { $0.value.id == id })?.key
        {
            while self.id(of: instance).flatMap({ self.containers[$0]?.client }) == nil, let run = self.earlierRuns[instance] {
                if let status = run.status {
                    return status
                }
                // Being deleted: its status isn't known yet.
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let (_, client, _, runtimeProcessID) = try self.process(processID, of: id, instance: instance)
        return try await client.wait(runtimeProcessID)
    }

    /// Resize resizes the container's PTY if one exists.
    public func resize(id: String, processID: String, instance: UUID? = nil, size: Terminal.Size) async throws {
        log.trace(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "processId": "\(processID)",
            ]
        )
        defer {
            log.trace(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                    "processId": "\(processID)",
                ]
            )
        }

        let (_, client, _, runtimeProcessID) = try self.process(processID, of: id, instance: instance)
        try await client.resize(runtimeProcessID, size: size)
    }

    // Get the logs for the container.
    public func logs(id: String) async throws -> [FileHandle] {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        // Logs doesn't care if the container is running or not, just that
        // the bundle is there; a log file that doesn't exist reads as empty. We do
        // first try and get the container state so we get a nicer error message
        // (container foo not found) however.
        do {
            _ = try _getContainerState(id: id)
            let path = self.containerRoot.appendingPathComponent(id)
            let bundle = ContainerResource.Bundle(path: path)
            // A missing log means there are no messages yet, not that the bundle is broken: the
            // runtime creates both at bootstrap, so a container that has never been started has
            // neither.
            return [
                try self.openLog(bundle.containerLog, of: id),
                try self.openLog(bundle.bootlog, of: id),
            ]
        } catch {
            throw ContainerizationError(
                .internalError,
                message: "failed to open container logs: \(error)"
            )
        }
    }

    /// The log at `url`, or an empty stand-in when it doesn't exist. Other failures throw.
    private func openLog(_ url: URL, of id: String) throws -> FileHandle {
        if let handle = try Self.openIfPresent(url) {
            return handle
        }
        log.debug(
            "ContainersService: log not present, returning it empty",
            metadata: ["id": "\(id)", "log": "\(url.lastPathComponent)"]
        )
        return try Self.emptyLog()
    }

    /// A stand-in for a log that doesn't exist: `/dev/null` opened for reading.
    ///
    /// Not `FileHandle.nullDevice`, which has no file descriptor (`fileDescriptor` is -1): these
    /// handles go to the client over XPC, a -1 dups back as -1, and the client's
    /// `fileHandles(key:)` then returns nil, so `container logs` would still fail.
    static func emptyLog() throws -> FileHandle {
        let fd = open("/dev/null", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Opens `url` for reading, or returns nil if it doesn't exist. Any other failure, such
    /// as a permissions problem, still throws.
    ///
    /// `O_NOFOLLOW`: these are fixed paths inside a container's bundle that runtimes create as
    /// regular files, so a symlink there is never legitimate, and following one would hand
    /// the caller whatever file it points at. A symlink fails with ELOOP rather than ENOENT,
    /// so it is refused, not read as an empty log.
    static func openIfPresent(_ url: URL) throws -> FileHandle? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Copy a file or directory from the host into the container.
    public func copyIn(id: String, source: String, destination: String, mode: UInt32, createParents: Bool = true) async throws {
        self.log.debug("\(#function)")

        let state = try self._getContainerState(id: id)
        guard state.snapshot.status == .running else {
            throw ContainerizationError(.invalidState, message: "container \(id) is not running")
        }
        let client = try state.getClient()
        try await client.copyIn(source: source, destination: destination, mode: mode, createParents: createParents)
    }

    /// Copy a file or directory from the container to the host.
    public func copyOut(id: String, source: String, destination: String, createParents: Bool = true) async throws {
        self.log.debug("\(#function)")

        let state = try self._getContainerState(id: id)
        guard state.snapshot.status == .running else {
            throw ContainerizationError(.invalidState, message: "container \(id) is not running")
        }
        let client = try state.getClient()
        try await client.copyOut(source: source, destination: destination, createParents: createParents)
    }

    /// Get statistics for the container.
    public func stats(id: String) async throws -> ContainerStats {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        let state = try self._getContainerState(id: id)
        let client = try state.getClient()
        var stats = try await client.statistics()
        stats.id = id
        return stats
    }

    /// Delete a container and its resources.
    public func delete(id: String, force: Bool) async throws {
        log.info(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "force": "\(force)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        let state = try self._getContainerState(id: id, includingRemoved: true)
        if state.isBeingRemoved {
            // Not queued for its lock: a container created or renamed meanwhile may have its ID by then.
            await self.waitForTeardowns(Set(self.teardowns.filter { $0.value == id }.keys))
            return
        }
        switch state.snapshot.status {
        case .running, .paused:
            if !force {
                throw ContainerizationError(
                    .invalidState,
                    message: "container \(id) is \(state.snapshot.status) and can not be deleted"
                )
            }
            let opts = ContainerStopOptions(
                timeoutInSeconds: 5,
                signal: "SIGKILL"
            )
            let client = try state.getClient()
            try await client.stop(options: opts)
            try await self.withContainerLock(of: state.instance, isTeardown: true) { id, context in
                self.log.info(
                    "ContainersService: attempt cleanup",
                    metadata: [
                        "func": "\(#function)",
                        "id": "\(id)",
                    ]
                )
                try await self.cleanUp(id: id, context: context)
                self.log.info(
                    "ContainersService: successful cleanup",
                    metadata: [
                        "func": "\(#function)",
                        "id": "\(id)",
                    ]
                )
            }
        case .stopping:
            throw ContainerizationError(
                .invalidState,
                message: "container \(id) is \(state.snapshot.status) and can not be deleted"
            )
        default:
            try await self.withContainerLock(of: state.instance, isTeardown: true) { id, context in
                // It may have been started since: running, or bootstrapped and about to be.
                if !force, let current = try? await self.getContainerState(id: id, context: context),
                    current.snapshot.status != .stopped || (current.run != nil && current.run != state.run)
                {
                    throw ContainerizationError(.invalidState, message: "container \(id) is \(current.statusDescription) and can not be deleted")
                }
                try await self.cleanUp(id: id, context: context)
            }
        }
    }

    /// Rename a container.
    ///
    /// The runtime of a running one keeps knowing it by its `runtimeID`, which the bundle records before
    /// anything else changes. Moving the bundle to the new ID then makes the rename take effect: if the API
    /// server crashes before, the next one keeps the old ID, and after, it finishes the rename.
    public func rename(id: String, newId: String) async throws {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
                "newId": "\(newId)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                    "newId": "\(newId)",
                ]
            )
        }

        try await self.withReservation(id, and: newId, logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
            try await self.rename(id: id, newId: newId, context: context)
        }
    }

    private func rename(id: String, newId: String, context: ContainerLocks.Ticket) async throws {
        self.renames += 1
        defer { self.renames -= 1 }
        let state = try self.getContainerState(id: id, context: context)
        let guests = self.guests(of: id)
        guard !state.isStarting, [.stopped, .running, .paused].contains(state.snapshot.status) else {
            throw ContainerizationError(.invalidState, message: "container \(id) is \(state.statusDescription) and can not be renamed yet")
        }
        if let plugin = state.snapshot.configuration.labels[ResourceLabelKeys.plugin] {
            throw ContainerizationError(.invalidArgument, message: "container \(id) is managed by plugin \(plugin) and can not be renamed")
        }
        try self.checkIDFree(newId)

        let previous = state.snapshot.configuration
        let config = previous.renamed(to: newId, dnsDomain: self.containerSystemConfig.dns.domain)
        try AttachmentNameValidator.validate(networks: config.networks, existing: self.attachments(excluding: id))

        let path = self.containerRoot.appendingPathComponent(id)
        let newPath = self.containerRoot.appendingPathComponent(newId)
        let previousGuests = guests.map {
            GuestBundle(path: self.containerRoot.appendingPathComponent($0.snapshot.id), configuration: $0.snapshot.configuration)
        }
        let renamedGuests = previousGuests.map { $0.sharingNetwork(of: newId) }
        if let runtimeID = state.runtimeID {
            try ContainerResource.Bundle(path: path).setRuntimeRecord(.init(runtimeID: runtimeID, instance: state.instance, isRenamed: true))
        }
        try await self.renameAttachments(state.attachments, from: previous, to: config)
        do {
            try FileManager.default.moveItem(at: path, to: newPath)
        } catch {
            await self.applyNames(Array(zip(state.attachments, previous.networks.map(\.options))))
            throw error
        }
        do {
            try Self.finishRename(at: newPath, from: path, configuration: config, guests: renamedGuests)
        } catch {
            do {
                try Self.store(previousGuests)
                try FileManager.default.moveItem(at: newPath, to: path)
            } catch let rollbackError {
                // The bundle stays under the new ID, where the next boot finishes the rename if this can't.
                try? Self.finishRename(at: newPath, from: path, configuration: config, guests: renamedGuests)
                await self.commitRename(state, guests: guests, configuration: config, context: context)
                self.log.error(
                    "failed to roll back container rename",
                    metadata: [
                        "id": "\(id)",
                        "newId": "\(newId)",
                        "error": "\(rollbackError)",
                    ])
                throw error
            }
            do {
                try Self.relocateBundle(at: path, from: newPath, configuration: previous)
            } catch let rollbackError {
                self.log.error(
                    "failed to roll back container rename",
                    metadata: [
                        "id": "\(id)",
                        "newId": "\(newId)",
                        "error": "\(rollbackError)",
                    ])
            }
            await self.applyNames(Array(zip(state.attachments, previous.networks.map(\.options))))
            throw error
        }

        await self.commitRename(state, guests: guests, configuration: config, context: context)
    }

    /// Gives the `attachments` of a running VM the names in `configuration` instead of those in `previous`, on
    /// all their networks or none.
    private func renameAttachments(
        _ attachments: [Attachment], from previous: ContainerConfiguration, to configuration: ContainerConfiguration
    ) async throws {
        let changed = zip(attachments, zip(previous.networks, configuration.networks)).filter { $1.0.options.hostname != $1.1.options.hostname }
        do {
            for (attachment, (_, network)) in changed {
                try await self.renameAttachment(attachment, network.options)
            }
        } catch {
            // The one that failed too: its answer may only have been late.
            await self.applyNames(changed.map { ($0, $1.0.options) })
            throw error
        }
    }

    /// Gives attachments of running VMs the names they should have, as far as possible.
    private func applyNames(_ names: [(Attachment, AttachmentOptions)]) async {
        let rename = self.renameAttachment
        let log = self.log
        await withTaskGroup(of: Void.self) { group in
            for (attachment, options) in names {
                group.addTask {
                    do {
                        try await rename(attachment, options)
                    } catch {
                        log.error(
                            "failed to set the names of an attachment",
                            metadata: ["network": "\(attachment.network)", "hostname": "\(options.hostname)", "error": "\(error)"])
                    }
                }
            }
        }
    }

    /// The bundle of a container sharing the network of another container, and the configuration to store in it.
    struct GuestBundle {
        let path: URL
        let configuration: ContainerConfiguration

        /// The bundle with its configuration pointed at the container `id`.
        func sharingNetwork(of id: String) -> GuestBundle {
            var configuration = self.configuration
            configuration.networkContainer = id
            return GuestBundle(path: path, configuration: configuration)
        }
    }

    /// A bundle directory read at boot, and what was loaded from it.
    struct StoredBundle {
        let path: URL
        var loaded: Result<(ContainerConfiguration, ContainerCreateOptions?), any Error>
        var runtimeRecord: RuntimeRecord? = nil
    }

    /// Stores the configuration of each of `guests` in its bundle.
    static func store(_ guests: [GuestBundle]) throws {
        for guest in guests {
            try Self.storeConfiguration(guest.configuration, at: guest.path)
        }
    }

    /// Stores `configuration` in the bundle at `path`: the runtime configuration first, and the bundle
    /// configuration, which wins when there is one, last.
    static func storeConfiguration(_ configuration: ContainerConfiguration, at path: URL) throws {
        // Relocating a bundle onto itself only stores the configuration.
        try Self.relocateBundle(at: path, from: path, configuration: configuration)
    }

    /// Stores `guests` and then relocates the bundle moved to `path` from `previousPath`.
    ///
    /// `relocateBundle` writes the bundle's ID last, so until it is written `loadAtBoot` sees an
    /// interrupted rename and finishes it, guests included.
    static func finishRename(at path: URL, from previousPath: URL, configuration: ContainerConfiguration, guests: [GuestBundle]) throws {
        try Self.store(guests)
        try Self.relocateBundle(at: path, from: previousPath, configuration: configuration)
    }

    /// Moves the state of a renamed container to the ID of `configuration` and points `guests` at it.
    private func commitRename(
        _ state: ContainerState, guests: [ContainerState], configuration: ContainerConfiguration, context: ContainerLocks.Ticket
    ) async {
        var state = state
        let id = state.snapshot.id
        state.snapshot.configuration = configuration
        state.snapshot.networks = Self.named(state.snapshot.networks, by: configuration)
        state.attachments = Self.named(state.attachments, by: configuration)
        self.forgetEarlierRun(of: configuration.id)
        self.earlierRuns[state.instance]?.id = configuration.id
        await self.setContainerState(configuration.id, state, context: context)
        await self.setContainerState(id, nil, context: context)
        for var guest in guests {
            guest.snapshot.configuration.networkContainer = configuration.id
            guest.snapshot.networks = Self.named(guest.snapshot.networks, by: configuration)
            await self.setContainerState(guest.snapshot.id, guest, context: context)
        }
    }

    /// Finishes renames that were interrupted: bundles whose ID differs from their directory name.
    ///
    /// Containers sharing the network of a renamed container are pointed at its new ID before the
    /// bundle's ID is written, so a failure here leaves the rename for the next boot. `bundles` is
    /// updated with what was written.
    static func finishInterruptedRenames(_ bundles: inout [StoredBundle], root: URL, dnsDomain: String?, log: Logger) {
        for index in bundles.indices {
            let dir = bundles[index].path
            let newId = dir.lastPathComponent
            guard case .success(let (config, options)) = bundles[index].loaded, config.id != newId else {
                continue
            }
            log.warning(
                "finishing interrupted rename",
                metadata: [
                    "id": "\(config.id)",
                    "newId": "\(newId)",
                ])
            do {
                for guestIndex in bundles.indices {
                    guard guestIndex != index, case .success(let (guest, guestOptions)) = bundles[guestIndex].loaded, guest.networkContainer == config.id
                    else {
                        continue
                    }
                    let renamed = GuestBundle(path: bundles[guestIndex].path, configuration: guest).sharingNetwork(of: newId)
                    try Self.store([renamed])
                    bundles[guestIndex].loaded = .success((renamed.configuration, guestOptions))
                }
                let renamed = config.renamed(to: newId, dnsDomain: dnsDomain)
                try Self.relocateBundle(at: dir, from: root.appendingPathComponent(config.id), configuration: renamed)
                bundles[index].loaded = .success((renamed, options))
            } catch {
                log.error(
                    "failed to finish interrupted rename",
                    metadata: [
                        "path": "\(dir.path)",
                        "error": "\(error)",
                    ])
            }
        }
    }

    /// Updates a bundle moved to `path` from `previousPath` and stores `configuration` in it.
    ///
    /// The runtime configuration is written first and the bundle configuration last. The ID is read from
    /// the bundle configuration when there is one, so until it is written the bundle keeps its old ID and
    /// `loadAtBoot` finishes the rename.
    static func relocateBundle(at path: URL, from previousPath: URL, configuration: ContainerConfiguration) throws {
        // A bundle without a runtime configuration has nothing to update there. Any other failure to read it undoes the rename.
        let runtimeConfigurationPath = path.appendingPathComponent(RuntimeConfiguration.runtimeConfigurationFilename).path
        if FileManager.default.fileExists(atPath: runtimeConfigurationPath) {
            var runtimeConfig = try RuntimeConfiguration.readRuntimeConfiguration(from: path)
            runtimeConfig.path = path
            runtimeConfig.containerConfiguration = configuration
            try runtimeConfig.writeRuntimeConfiguration()
        }
        try ContainerResource.Bundle(path: path).relocate(from: previousPath, configuration: configuration)
    }

    /// Updates the mounts of a stopped container in place. Each mount in `add` replaces the mounts at
    /// its destination, and the mounts at the destinations in `remove` are dropped.
    public func updateMounts(id: String, add: [Filesystem], remove: [String]) async throws {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        try await self.withReservation(id, logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
            var state = try await self.getContainerState(id: id, context: context)
            let previous = state.snapshot.configuration
            var config = previous
            config.mounts = try Self.updatedMounts(previous.mounts, add: add, remove: remove)
            try Self.checkMountsUpdatable(state, to: config.mounts, activeGuests: await self.activeGuests(of: id))
            let path = self.containerRoot.appendingPathComponent(id)
            do {
                try Self.storeConfiguration(config, at: path)
            } catch {
                try? Self.storeConfiguration(previous, at: path)
                throw error
            }
            state.snapshot.configuration = config
            await self.setContainerState(id, state, context: context)
        }
    }

    /// Fails unless the mounts of the container of `state` can be changed to `mounts`: it must be stopped.
    /// A container sharing another's network starts in a running VM, which can't attach block devices.
    /// While `activeGuests` share its network, its VM keeps running with its block devices attached.
    static func checkMountsUpdatable(_ state: ContainerState, to mounts: [Filesystem], activeGuests: [ContainerState]) throws {
        let id = state.snapshot.id
        guard state.isIdle else {
            throw ContainerizationError(.invalidState, message: "container \(id) is \(state.statusDescription); it must be stopped to update its mounts")
        }
        // Options compared as a set, without the default `rw`.
        func blockDevices(_ mounts: [Filesystem]) -> Set<String> {
            Set(mounts.filter(\.isBlock).map { "\($0.type)\n\($0.source)\n\($0.destination)\n\(Set($0.options).subtracting(["rw"]).sorted())" })
        }
        let previous = blockDevices(state.snapshot.configuration.mounts)
        let updated = blockDevices(mounts)
        if let pod = state.snapshot.configuration.networkContainer, !updated.isSubset(of: previous) {
            throw ContainerizationError(
                .unsupported, message: "container \(id) shares the network of \(pod) and runs in its VM, so it can not get volume or block mounts")
        }
        guard activeGuests.isEmpty || updated == previous else {
            throw ContainerizationError(
                .unsupported,
                message:
                    "container \(id) can not change its volume or block mounts while containers \(Self.ids(activeGuests)) sharing its network run in its VM")
        }
    }

    /// `mounts` with the mounts at the destinations in `remove` dropped, and each mount in `add` in
    /// place of the mounts at its destination, or appended. Destinations are compared normalized.
    static func updatedMounts(_ mounts: [Filesystem], add: [Filesystem], remove: [String]) throws -> [Filesystem] {
        func key(_ destination: String) -> String { FilePath(destination).lexicallyNormalized().string }

        var added: [String: Filesystem] = [:]
        for mount in add {
            try Self.validateMount(mount)
            guard added.updateValue(mount, forKey: key(mount.destination)) == nil else {
                throw ContainerizationError(.invalidArgument, message: "more than one mount at \(mount.destination)")
            }
        }
        let existing = Set(mounts.map { key($0.destination) })
        var removed = Set<String>()
        for destination in remove {
            let destinationKey = key(destination)
            guard added[destinationKey] == nil else {
                throw ContainerizationError(.invalidArgument, message: "mount destination \(destination) is both added and removed")
            }
            guard existing.contains(destinationKey) else {
                throw ContainerizationError(.notFound, message: "no mount at \(destination)")
            }
            removed.insert(destinationKey)
        }

        // Each replacement takes the place of the first mount at its destination.
        var pending = added
        let kept = mounts.compactMap { mount -> Filesystem? in
            let destination = key(mount.destination)
            if removed.contains(destination) {
                return nil
            }
            return added[destination] == nil ? mount : pending.removeValue(forKey: destination)
        }
        return kept + add.filter { pending[key($0.destination)] != nil }
    }

    /// Fails unless `mount` has an absolute destination and, unless it is a tmpfs, an absolute source on
    /// the host that exists.
    static func validateMount(_ mount: Filesystem) throws {
        guard FilePath(mount.destination).isAbsolute else {
            throw ContainerizationError(.invalidArgument, message: "mount destination '\(mount.destination)' is not an absolute path")
        }
        guard !mount.isTmpfs else {
            return
        }
        guard mount.source.hasPrefix("/") else {
            throw ContainerizationError(.invalidArgument, message: "mount source \(mount.source) is not an absolute path on the host")
        }
        // Only a missing source is refused: the API server may lack the access the runtime has.
        var info = stat()
        guard stat(mount.source, &info) == 0 || errno != ENOENT else {
            throw ContainerizationError(.invalidArgument, message: "mount source \(mount.source) does not exist")
        }
    }

    public func containerDiskUsage(id: String) async throws -> UInt64 {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        let containerPath = self.containerRoot.appendingPathComponent(id).path

        return FileManager.default.allocatedSize(of: URL(fileURLWithPath: containerPath))
    }

    public func exportRootfs(id: String, archive: URL) async throws {
        self.log.debug("\(#function)")

        let state = try self._getContainerState(id: id)
        let path = self.containerRoot.appendingPathComponent(id)
        let bundle = ContainerResource.Bundle(path: path)
        let rootfs = bundle.containerRootfsBlock

        switch state.snapshot.status {
        case .running:
            // Not in the bundle, which a rename moves. What is left in this directory is deleted at boot.
            let retired = self.containerRoot.appendingPathComponent(Self.retiredDirectory)
            try FileManager.default.createDirectory(at: retired, withIntermediateDirectories: true)
            let snapshot = retired.appendingPathComponent("\(UUID().uuidString).snapshot")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let isRunning = try await self.withContainerLock(of: state.instance) { id, context in
                let client = try await self.getContainerState(id: id, context: context).getClient()
                let rootfs = ContainerResource.Bundle(path: self.containerRoot.appendingPathComponent(id)).containerRootfsBlock
                try await client.snapshotDisk(imagePath: rootfs.path, destinationPath: snapshot.path)
            }
            guard isRunning else {
                throw Self.notFound(id: id)
            }
            try EXT4.EXT4Reader(blockDevice: FilePath(snapshot)).export(archive: FilePath(archive))
        case .stopped:
            try EXT4.EXT4Reader(blockDevice: FilePath(rootfs)).export(archive: FilePath(archive))
        default:
            throw ContainerizationError(.invalidState, message: "container must be running or stopped")
        }
    }

    public func clean(id: String) async throws {
        self.log.debug("\(#function)")

        let state = try self._getContainerState(id: id)
        guard state.snapshot.status == .running else {
            throw ContainerizationError(.invalidState, message: "container is not running")
        }

        let client = try state.getClient()
        try await client.clean(id: id)
    }

    /// Chooses what the runtime knows the container of `state` by in the VM it is about to run in, and records it
    /// in the bundle: its ID, or another while a container that was renamed since still has that one.
    private func assignRuntimeID(to state: ContainerState) throws -> String {
        let id = state.snapshot.id
        let bundle = ContainerResource.Bundle(path: self.containerRoot.appendingPathComponent(id))
        // Not a longer form of the ID, as names of launchd services have a length limit.
        let runtimeID = self.isRuntimeIDOfAnother(id) ? UUID().uuidString.lowercased() : id
        try bundle.setRuntimeRecord(.init(runtimeID: runtimeID, instance: state.instance))
        return runtimeID
    }

    /// Whether a container renamed since has `id` as its runtime ID.
    private func isRuntimeIDOfAnother(_ id: String) -> Bool {
        self.containers.contains { $0.key != id && $0.value.runtimeID == id } || self.retiredPods.values.contains { $0.runtimeID == id }
    }

    /// Forgets the VM of container `id`, and how the runtime knew it there.
    private func releaseRuntimeID(of id: String) {
        guard self.containers[id] != nil else { return }
        self.containers[id]?.runtimeID = nil
        self.containers[id]?.attachments = []
        ContainerResource.Bundle(path: self.containerRoot.appendingPathComponent(id)).removeRuntimeRecord(log: self.log)
    }

    /// Starts a new run of the container of `state`, whose exit will be handled.
    private func registerRun(of state: ContainerState) async throws -> UUID {
        let run = UUID()
        let instance = state.instance
        self.forgetEarlierRun(of: state.snapshot.id)
        try await self.exitMonitor.registerProcess(id: run.uuidString) { _, code in
            try await self.handleContainerExit(of: instance, run: run, code: code)
        }
        return run
    }

    private func stopTracking(_ run: UUID?) async {
        if let run {
            await self.exitMonitor.stopTracking(id: run.uuidString)
        }
    }

    private func forgetEarlierRun(of id: String) {
        self.earlierRuns = self.earlierRuns.filter { $0.value.id != id }
    }

    /// Keeps how the container of `state` ended if an earlier API server started it. Its helper must still run, unless
    /// `status` is known.
    private func recordEarlierExit(of state: ContainerState, client: RuntimeClient, status: ExitStatus? = nil) async {
        let id = state.snapshot.id
        let runtimeID = state.initProcessID
        guard let run = self.earlierRuns[state.instance], run.status == nil else { return }
        var status = status
        if status == nil {
            do {
                status = try await Timeout.abandon(after: .seconds(5)) { try await client.wait(runtimeID) }
            } catch {
                self.log.warning("failed to get exit status", metadata: ["id": "\(id)", "error": "\(error)"])
            }
        }
        // It is -1 if the runtime doesn't know it.
        self.earlierRuns[state.instance] = status.flatMap { $0.exitCode >= 0 ? .init(id: id, status: $0) : nil }
    }

    /// Handles the exit of the container of `state` once its init process ends: see `registerRun`.
    private func trackExit(of state: ContainerState, client: RuntimeClient) async throws {
        guard let run = state.run else { return }
        let log = self.log
        let id = state.snapshot.id
        let runtimeID = state.initProcessID
        try await self.exitMonitor.track(id: run.uuidString) {
            log.info("registering container with exit monitor", metadata: ["id": "\(id)"])
            let code = try await client.wait(runtimeID)
            log.info(
                "container finished in exit monitor",
                metadata: [
                    "id": "\(id)",
                    "rc": "\(code)",
                ])
            return code
        }
    }

    private func handleContainerExit(of instance: UUID, run: UUID?, code: ExitStatus? = nil) async throws {
        try await self.withContainerLock(of: instance, isTeardown: true) { [self] id, context in
            try await handleContainerExit(id: id, run: run, code: code, context: context)
        }
    }

    private func handleContainerExit(id: String, run: UUID?, code: ExitStatus?, context: ContainerLocks.Ticket) async throws {
        if let code {
            self.log.info(
                "handling container exit",
                metadata: [
                    "id": "\(id)",
                    "rc": "\(code)",
                ])
        }

        var state: ContainerState
        do {
            state = try self.getContainerState(id: id, context: context)
            // The container may have been started again since `run` ended.
            if state.isIdle || state.run != run {
                return
            }
        } catch {
            // Was auto removed by the background thread, nothing for us to do.
            return
        }

        await self.stopTracking(run)
        let wasActive = state.client != nil

        // Shutdown and deregister the runtime service
        self.log.info("shutting down runtime service", metadata: ["id": "\(id)"])

        let path = self.containerRoot.appendingPathComponent(id)
        let bundle = ContainerResource.Bundle(path: path)
        let config = try bundle.configuration

        // Try to shutdown the client gracefully, but if the runtime service
        // is already dead (e.g., killed externally), we should still continue
        // with state cleanup.
        if let client = state.client {
            await self.recordEarlierExit(of: state, client: client, status: code)
            do {
                try await client.shutdown()
            } catch {
                self.log.error(
                    "failed to shutdown runtime service",
                    metadata: [
                        "id": "\(id)",
                        "error": "\(error)",
                    ])
            }
        }

        let options = Result { try getContainerCreationOptions(id: id) }
        state.markIdle()
        state.isBeingRemoved = (try? options.get().autoRemove) ?? false
        await self.setContainerState(id, state, context: context)
        await self.releaseHelper(of: config, wasActive: wasActive)

        if try options.get().autoRemove {
            try await self.cleanUp(id: id, context: context)
        }
    }

    /// Deregisters the helper whose VM ran the container of `config`, once nothing runs in that VM.
    private func releaseHelper(of config: ContainerConfiguration, wasActive: Bool) async {
        let id = config.networkContainer ?? config.id
        if config.networkContainer != nil {
            self.releaseRuntimeID(of: config.id)
        }
        guard wasActive, self.containers[id]?.client == nil, self.activeGuests(of: id).isEmpty else {
            return
        }

        // Launchd terminates the process. This may fail if the service was already deregistered or the process was killed externally.
        let runtimeID = self.containers[id]?.runtimeID ?? self.retiredPods[id]?.runtimeID ?? id
        let label = Self.fullLaunchdServiceLabel(runtimeName: config.runtimeHandler, instanceId: runtimeID)
        do {
            try await self.runtimeHelpers.deregister(label)
            self.releaseRuntimeID(of: id)
            self.log.info("deregistered runtime service", metadata: ["id": "\(id)"])
        } catch {
            self.log.error(
                "failed to deregister runtime service",
                metadata: [
                    "id": "\(id)",
                    "error": "\(error)",
                ])
        }
        if let retired = self.retiredPods[id] {
            await Self.deleteBundle(at: retired.bundle, configuration: retired.configuration, plugins: self.runtimePlugins, log: self.log)
            self.retiredPods[id] = nil
        }
    }

    /// Checks that a container can share the network of `podID` (`--network container:<id>`).
    private func validateNetworkContainer(_ podID: String, for configuration: ContainerConfiguration) async throws {
        guard let pod = self.containers[podID]?.snapshot.configuration else {
            throw ContainerizationError(.notFound, message: "container \(podID) not found")
        }
        if let other = pod.networkContainer {
            throw ContainerizationError(
                .invalidArgument, message: "container \(podID) shares the network of \(other); use that container instead")
        }
        guard pod.runtimeHandler == configuration.runtimeHandler else {
            throw ContainerizationError(.invalidArgument, message: "container \(podID) uses runtime \(pod.runtimeHandler)")
        }
        // These are VM settings, and the container runs in the VM of `podID`.
        guard pod.rosetta || !configuration.rosetta, pod.virtualization || !configuration.virtualization else {
            throw ContainerizationError(
                .invalidArgument, message: "a container sharing the network of \(podID) can't use rosetta or virtualization unless it does")
        }
        guard configuration.networks.isEmpty, configuration.publishedPorts.isEmpty, configuration.publishedSockets.isEmpty else {
            throw ContainerizationError(
                .invalidArgument,
                message: "a container sharing the network of \(podID) can not have networks, published ports or published sockets of its own")
        }
    }

    /// Bootstraps a container in the pod of `podID`, served by that container's runtime helper.
    private func bootstrapGuest(
        id: String,
        podID: String,
        path: URL,
        stdio: [FileHandle?],
        dynamicEnv: [String: String],
        state: ContainerState,
        context: ContainerLocks.Ticket
    ) async throws {
        guard let pod = self.containers[podID], pod.client != nil, pod.snapshot.status == .running, let podRuntimeID = pod.runtimeID else {
            throw ContainerizationError(.invalidState, message: "container \(podID) must be running to share its network")
        }
        // The container holding `podID` may not be the one this container was checked against at create time.
        try await self.validateNetworkContainer(podID, for: state.snapshot.configuration)
        try await self.bootstrapInRunningHelper(
            id: id, guest: podRuntimeID, networkBootstrapInfos: [], stdio: stdio, dynamicEnv: dynamicEnv, state: state, context: context)
    }

    /// Bootstraps container `id` in a runtime helper that already runs a VM: that of the pod with the runtime
    /// ID `guest`, else the container's own.
    private func bootstrapInRunningHelper(
        id: String,
        guest pod: String?,
        networkBootstrapInfos: [NetworkBootstrapInfo],
        stdio: [FileHandle?],
        dynamicEnv: [String: String],
        state: ContainerState,
        context: ContainerLocks.Ticket
    ) async throws {
        var state = state
        let path = self.containerRoot.appendingPathComponent(id)
        let runtimeID = try pod != nil ? self.assignRuntimeID(to: state) : state.runtimeID ?? id
        state.runtimeID = runtimeID
        var runtimeClient: RuntimeClient?
        do {
            let client = try await self.runtimeHelpers.connect(
                runtimeID, state.snapshot.configuration.runtimeHandler, pod.map { (pod: $0, root: path) })
            runtimeClient = client
            try await client.bootstrap(root: path, stdio: stdio, networkBootstrapInfos: networkBootstrapInfos, dynamicEnv: dynamicEnv)
            state.run = try await self.registerRun(of: state)
            state.client = client
            await self.setContainerState(id, state, context: context)
        } catch {
            // Take the container back out of the VM, which keeps running the others.
            try? await runtimeClient?.stop(options: .default)
            try? await runtimeClient?.shutdown()
            if pod != nil {
                self.releaseRuntimeID(of: id)
            }
            throw error
        }
    }

    /// Fails if containers sharing the network of `id` run in its VM: pausing it would freeze them
    /// without their runtimes knowing.
    private func checkNoActiveGuests(of id: String, before operation: String) throws {
        let activeGuests = self.activeGuests(of: id)
        guard activeGuests.isEmpty else {
            throw ContainerizationError(
                .unsupported, message: "container \(id) can not \(operation): containers \(Self.ids(activeGuests)) share its network")
        }
    }

    /// Fails if a container `id` exists, or was deleted while its VM still runs containers sharing its
    /// network: they would count as sharing the network of a new container `id`, whose runtime helper
    /// label is still that VM's.
    private func checkIDFree(_ id: String) throws {
        guard self.containers[id] == nil else {
            throw ContainerizationError(.exists, message: "container already exists: \(id)")
        }
        guard self.retiredPods[id] == nil else {
            throw ContainerizationError(
                .exists, message: "container already exists: \(id) was deleted, but its VM still runs containers sharing its network")
        }
    }

    /// The containers sharing the network of `id`.
    private func guests(of id: String) -> [ContainerState] {
        self.containers.values.filter { $0.snapshot.configuration.networkContainer == id }
    }

    /// The containers sharing the network of `id` that run in its VM, or are being started there.
    private func activeGuests(of id: String) -> [ContainerState] {
        self.guests(of: id).filter { $0.client != nil }
    }

    private static func ids(_ states: [ContainerState]) -> String {
        states.map { $0.snapshot.configuration.id }.sorted().joined(separator: ", ")
    }

    static func fullLaunchdServiceLabel(runtimeName: String, instanceId: String) -> String {
        "\(Self.launchdDomainString)/\(Self.machServicePrefix).\(runtimeName).\(instanceId)"
    }

    private func _cleanUp(id: String) async throws {
        log.debug(
            "ContainersService: enter",
            metadata: [
                "func": "\(#function)",
                "id": "\(id)",
            ]
        )
        defer {
            log.debug(
                "ContainersService: exit",
                metadata: [
                    "func": "\(#function)",
                    "id": "\(id)",
                ]
            )
        }

        // Did the exit container handler win?
        guard var state = self.containers[id] else {
            return
        }

        // To be pedantic. This is only needed if something in the "launch
        // the init process" lifecycle fails before actually fork+exec'ing
        // the OCI runtime.
        await self.stopTracking(state.run)
        let path = self.containerRoot.appendingPathComponent(id)

        // Try to get config for service deregistration
        // Don't fail if bundle is incomplete
        var config: ContainerConfiguration?
        let bundle = ContainerResource.Bundle(path: path)
        do {
            config = try bundle.configuration
        } catch {
            self.log.warning(
                "failed to read bundle configuration during cleanup for container",
                metadata: [
                    "id": "\(id)",
                    "error": "\(error)",
                ])
        }

        // Only try to deregister service if we have a valid config
        // TODO: Change this so we don't have to reread the config
        // possibly store the container ID to service label mapping
        let client = state.client
        let wasActive = client != nil
        state.markIdle()
        state.isBeingRemoved = true
        self.containers[id] = state
        defer { self.containers[id] = nil }
        if let client {
            // Bootstrapped and not started: a VM other containers keep running holds it until it stops.
            try? await client.stop(options: .default)
            await self.recordEarlierExit(of: state, client: client)
            try? await client.shutdown()
        }
        if let config {
            await self.releaseHelper(of: config, wasActive: wasActive)
        }
        let runtimeID = self.containers[id]?.runtimeID ?? id
        if let config, config.networkContainer == nil, self.activeGuests(of: id).isEmpty, runtimeID != id || !self.isRuntimeIDOfAnother(id) {
            // In case an earlier deregistration failed: the label would keep the ID from starting again.
            let label = Self.fullLaunchdServiceLabel(runtimeName: config.runtimeHandler, instanceId: runtimeID)
            try? await self.runtimeHelpers.deregister(label)
        }

        // The helper runs the VM from the bundle until containers sharing its network stop. A container
        // with this ID created since can't have run while they do, so its bundle isn't the VM's.
        if let config, config.networkContainer == nil, !self.activeGuests(of: id).isEmpty, self.retiredPods[id] == nil {
            let retired = self.containerRoot.appendingPathComponent(Self.retiredDirectory).appendingPathComponent("\(id)-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(at: retired.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: path, to: retired)
                self.retiredPods[id] = RetiredPod(configuration: config, bundle: retired, runtimeID: runtimeID)
                return
            } catch {
                // Left in place for the VM, and deleted with it. Until then a restarted API server lists it again.
                self.retiredPods[id] = RetiredPod(configuration: config, bundle: path, runtimeID: runtimeID)
                self.log.warning("failed to retire bundle of container", metadata: ["id": "\(id)", "error": "\(error)"])
                return
            }
        }
        await Self.deleteBundle(at: path, configuration: config, plugins: self.runtimePlugins, log: self.log)
    }

    private func cleanUp(id: String, context: ContainerLocks.Ticket) async throws {
        try await self._cleanUp(id: id)
    }

    private func getContainerCreationOptions(id: String) throws -> ContainerCreateOptions {
        let path = self.containerRoot.appendingPathComponent(id)
        let bundle = ContainerResource.Bundle(path: path)
        let options: ContainerCreateOptions = try bundle.load(filename: "options.json")
        return options
    }

    private func getInitBlock(for platform: Platform, imageRef: String? = nil) async throws -> Filesystem {
        let ref = imageRef ?? containerSystemConfig.vminit.image
        let initImage = try await ClientImage.fetch(reference: ref, platform: platform, containerSystemConfig: containerSystemConfig)
        var fs = try await initImage.getCreateSnapshot(platform: platform)
        fs.options = ["ro"]
        return fs
    }

    private func setContainerState(_ id: String, _ state: ContainerState?, context: ContainerLocks.Ticket) async {
        self.containers[id] = state
    }

    /// The network attachments of every container but `id`.
    private func attachments(excluding id: String?) -> [AttachmentConfiguration] {
        // A retired pod's VM keeps its names on the network until it stops.
        self.containers.filter { $0.key != id }.values.flatMap { $0.snapshot.configuration.networks }
            + self.retiredPods.values.flatMap { $0.configuration.networks }
    }

    private func getContainerState(id: String, context: ContainerLocks.Ticket) throws -> ContainerState {
        try self._getContainerState(id: id)
    }

    /// `includingRemoved` also finds a container being removed, which is stopped.
    private func _getContainerState(id: String, includingRemoved: Bool = false) throws -> ContainerState {
        guard let state = self.containers[id], includingRemoved || !state.isBeingRemoved else {
            throw Self.notFound(id: id)
        }
        return state
    }

    private static func notFound(id: String) -> ContainerizationError {
        ContainerizationError(.notFound, message: "container with ID \(id) not found")
    }

    private static func isInitProcess(id: String, processID: String) -> Bool {
        id == processID
    }

    /// Get container configuration, either from existing bundle or from RuntimeConfiguration
    private static func getContainerConfiguration(at path: URL) throws -> (ContainerConfiguration, ContainerCreateOptions?) {
        let bundle = ContainerResource.Bundle(path: path)
        do {
            let config = try bundle.configuration
            let options: ContainerCreateOptions? = try? bundle.load(filename: "options.json")
            return (config, options)
        } catch {
            // Bundle doesn't exist or incomplete, try runtime configuration
            // This handles containers that were created but not started yet
            let runtimeConfig = try RuntimeConfiguration.readRuntimeConfiguration(from: path)
            guard let config = runtimeConfig.containerConfiguration else {
                throw ContainerizationError(.internalError, message: "runtime configuration missing container configuration")
            }
            return (config, runtimeConfig.options)
        }
    }
}

/// How the runtime knows a container whose VM runs, and what process handles refer to it by, kept in its bundle
/// from bootstrap until the VM stops, so that both outlive the API server.
struct RuntimeRecord: Codable {
    /// See `ContainersService.ContainerState`.
    let runtimeID: String
    let instance: UUID
    /// It was renamed since its VM started, so its names on its networks may need an update.
    var isRenamed = false
}

extension ContainerResource.Bundle {
    private static let runtimeRecordFilename = "runtime-record.json"

    var runtimeRecord: RuntimeRecord? { try? load(filename: Self.runtimeRecordFilename) }

    func setRuntimeRecord(_ record: RuntimeRecord) throws {
        try write(filename: Self.runtimeRecordFilename, value: record, options: .atomic)
    }

    func removeRuntimeRecord(log: Logger) {
        let path = filePath(for: Self.runtimeRecordFilename)
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        do {
            try FileManager.default.removeItem(at: path)
        } catch {
            log.error("failed to remove a container's runtime record", metadata: ["path": "\(path.path)", "error": "\(error)"])
        }
    }
}

extension XPCMessage {
    /// Which container a process handle refers to, if it says.
    func containerInstance() -> UUID? {
        self.string(key: .containerInstance).flatMap { UUID(uuidString: $0) }
    }

    func signal() throws -> String {
        guard let signal = self.string(key: .signal) else {
            throw ContainerizationError(.invalidArgument, message: "missing signal in xpc message")
        }
        return signal
    }

    func stopOptions() throws -> ContainerStopOptions {
        guard let data = self.dataNoCopy(key: .stopOptions) else {
            throw ContainerizationError(.invalidArgument, message: "empty StopOptions")
        }
        return try JSONDecoder().decode(ContainerStopOptions.self, from: data)
    }

    func setState(_ state: SandboxSnapshot) throws {
        let data = try JSONEncoder().encode(state)
        self.set(key: .snapshot, value: data)
    }

    func stdio() -> [FileHandle?] {
        var handles = [FileHandle?](repeating: nil, count: 3)
        if let stdin = self.fileHandle(key: .stdin) {
            handles[0] = stdin
        }
        if let stdout = self.fileHandle(key: .stdout) {
            handles[1] = stdout
        }
        if let stderr = self.fileHandle(key: .stderr) {
            handles[2] = stderr
        }
        return handles
    }

    func setFileHandle(_ handle: FileHandle) {
        self.set(key: .fd, value: handle)
    }

    func processConfig() throws -> ProcessConfiguration {
        guard let data = self.dataNoCopy(key: .processConfig) else {
            throw ContainerizationError(.invalidArgument, message: "empty process configuration")
        }
        return try JSONDecoder().decode(ProcessConfiguration.self, from: data)
    }
}
