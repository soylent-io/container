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
        /// Identifies the run since the last bootstrap.
        var run: UUID? = nil
        /// What the runtime knows the container by while it runs, and its helper is registered as: its ID when it
        /// was bootstrapped, or another if that was still in use. A rename doesn't change it. The bundle records
        /// it, for a restarted API server: see `RuntimeRecord`.
        var runtimeID: String? = nil
        /// Being deleted: it still holds its ID, names, networks and volumes, but can't be used any more.
        var isBeingRemoved = false

        /// Bootstrapped, and its init process not started yet.
        var isStarting: Bool { snapshot.status == .stopped && client != nil }

        var statusDescription: String { isStarting ? "starting" : "\(snapshot.status)" }

        mutating func markStopped() {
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
    private let runtimePlugins: [Plugin]
    private let exitMonitor: ExitMonitor
    private let containerSystemConfig: ContainerSystemConfig

    private let runtimeHelpers: RuntimeHelpers

    // Two levels of locks, taken in this order:
    //
    // 1. `containerLocks`, by container ID. The state and bundle of a container only change under its lock,
    //    which is held while its VM boots or is torn down.
    // 2. `lock`, for what must be consistent across containers: which IDs, hostnames, aliases, networks and
    //    volumes they hold. It is needed to add to these, or to rely on nothing being added. Never request
    //    a container's lock, or wait for a runtime helper, while holding it.
    private var containerLocks = ContainerLocks()
    /// The requests for a container's lock, granted or not, that may free what the container holds, with its ID.
    private var teardowns: [ContainerLocks.Ticket: String] = [:]
    private let lock: AsyncLock
    private var containers: [String: ContainerState]
    /// How runs of an earlier API server end, by container instance, for the clients that were waiting for them:
    /// they may wait again only after the container is stopped or removed. Until the ID is used again.
    /// Nil if the runtime doesn't know. `finishEarlierRun` must come before the run's helper exits.
    private var earlierRuns: [UUID: EarlierRun] = [:]
    private struct EarlierRun {
        /// The ID of the container.
        var id: String
        let status: Task<ExitStatus?, Never>
    }
    /// The directory under the container root for the disk snapshots that `exportRootfs` reads.
    private static let exportDirectory = ".export"

    // FIXME: Find a better mechanism for services running on the APIServer to work with each other
    private var networkPlugin: @Sendable (String) async throws -> String? = { _ in nil }
    private var renameAttachment: @Sendable (Attachment, AttachmentOptions) async throws -> Void = { _, _ in }
    /// Running containers that were renamed, maybe not on their networks before the API server crashed.
    private var unsyncedNames: Set<String> = []

    public init(
        appRoot: URL,
        pluginLoader: PluginLoader,
        containerSystemConfig: ContainerSystemConfig,
        log: Logger,
        debugHelpers: Bool = false,
        remainingHelpers: [RuntimeHelper]
    ) async throws {
        try await self.init(
            appRoot: appRoot,
            pluginLoader: pluginLoader,
            containerSystemConfig: containerSystemConfig,
            log: log,
            runtimeHelpers: .launchd(loader: pluginLoader, debug: debugHelpers),
            remainingHelpers: remainingHelpers
        )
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
        self.containerSystemConfig = containerSystemConfig
        self.log = log
        self.runtimeHelpers = runtimeHelpers
        self.runtimePlugins = pluginLoader.findPlugins().filter { $0.hasType(.runtime) }
        try? FileManager.default.removeItem(at: containerRoot.appendingPathComponent(Self.exportDirectory))
        let state = try await Self.loadAtBoot(
            root: containerRoot, runtimePlugins: runtimePlugins, dnsDomain: containerSystemConfig.dns.domain, helpers: remainingHelpers,
            reconnector: RuntimeReconnector(helpers: runtimeHelpers, timeout: reconnectTimeout, log: log), log: log)
        self.containers = state.containers
        self.earlierRuns = state.earlierRuns
        self.unsyncedNames = state.renamed

        for (id, var container) in state.containers {
            guard let client = container.client else { continue }
            container.run = try await self.registerRun(of: container)
            self.containers[id] = container
            let runtimeID = container.initProcessID
            self.earlierRuns[container.instance] = .init(id: id, status: Task { try? await client.wait(runtimeID).ifKnown })
            try await self.trackExit(of: container, client: client)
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
        let snapshots = self.unsyncedNames.compactMap { self.containers[$0]?.snapshot }
        await self.applyNames(snapshots.flatMap { zip($0.networks, $0.configuration.networks.map(\.options)) })
        self.unsyncedNames = []
    }

    /// Runs `body` holding the lock of container `id`, and of `other`. `isTeardown` marks an operation that may
    /// free what the container holds: see `waitForTeardowns`.
    private func withContainerLock<T: Sendable>(
        _ id: String,
        and other: String? = nil,
        isTeardown: Bool = false,
        logMetadata: Logger.Metadata,
        _ body: @Sendable @escaping (ContainerLocks.Ticket) async throws -> T
    ) async rethrows -> T {
        log.debug("acquiring container lock", metadata: logMetadata)
        let ticket = self.containerLocks.request(Set([id, other].compactMap { $0 }))
        if isTeardown {
            self.teardowns[ticket] = id
        }
        await self.wait(for: ticket)
        log.debug("holding container lock", metadata: logMetadata)
        defer {
            log.debug("releasing container lock", metadata: logMetadata)
            self.teardowns[ticket] = nil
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

    private func wait(for ticket: ContainerLocks.Ticket) async {
        await withCheckedContinuation { self.containerLocks.wait(for: ticket, $0) }
    }

    /// Runs `body` holding the locks of container `id` and of `other`, and `lock`, to add to what containers hold.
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

    /// Waits until container `id` is removed. Not queued for its lock: a container created meanwhile may have its ID
    /// by then.
    private func waitForRemoval(of id: String) async {
        await self.waitForTeardowns(Set(self.teardowns.filter { $0.value == id }.keys))
    }

    /// Waits for `teardowns`, so that what they free counts as free.
    private func waitForTeardowns(_ teardowns: Set<ContainerLocks.Ticket>) async {
        let ticket = self.containerLocks.request([], after: teardowns)
        await self.wait(for: ticket)
        self.containerLocks.release(ticket)
    }

    /// What the service starts with.
    private struct BootState {
        var containers: [String: ContainerState] = [:]
        var earlierRuns: [UUID: EarlierRun] = [:]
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
            $0.isDirectory
        }

        var bundles = directories.map { dir in
            StoredBundle(
                path: dir, loaded: Result { try Self.getContainerConfiguration(at: dir) }, runtimeRecord: ContainerResource.Bundle(path: dir).runtimeRecord)
        }
        Self.finishInterruptedRenames(&bundles, root: root, dnsDomain: dnsDomain, log: log)

        // Before any bundle is deleted: a VM may run from it.
        let outcomes = await reconnector.reconnect(
            to: helpers,
            containers: bundles.compactMap { bundle in
                guard let (config, _) = try? bundle.loaded.get(), config.id == bundle.path.lastPathComponent else { return nil }
                return .init(configuration: config, recordedRuntimeID: bundle.runtimeRecord?.runtimeID)
            })

        var state = BootState()
        for bundle in bundles {
            let dir = bundle.path
            do {
                let (config, options) = try bundle.loaded.get()
                // Keep a bundle whose interrupted rename failed to finish for a later boot or for repair:
                // the catch below would delete it.
                guard config.id == dir.lastPathComponent else {
                    continue
                }

                guard let plugin = runtimePlugins.first(where: { $0.name == config.runtimeHandler }) else {
                    throw ContainerizationError(
                        .internalError,
                        message: "failed to find runtime plugin \(config.runtimeHandler)"
                    )
                }

                let record = bundle.runtimeRecord
                let runtimeID = record?.runtimeID ?? config.id
                let outcome = outcomes[config.id]
                if case .running(var container) = outcome {
                    container.runtimeID = runtimeID
                    // The runtime reports the names that the attachments had when it was bootstrapped.
                    container.snapshot.networks = Self.named(container.snapshot.networks, by: config)
                    if let record {
                        container.instance = record.instance
                        if record.isRenamed {
                            state.renamed.insert(config.id)
                        }
                    } else {
                        try? ContainerResource.Bundle(path: dir).setRuntimeRecord(.init(runtimeID: runtimeID, instance: container.instance))
                    }
                    state.containers[config.id] = container
                    continue
                }

                var container = ContainerState(snapshot: .init(configuration: config, status: .stopped, networks: [], startedDate: nil))
                container.instance = record?.instance ?? container.instance
                if case .stopped(let status?, _) = outcome {
                    state.earlierRuns[container.instance] = .init(id: config.id, status: Task { status })
                }
                if case .stopped(_, isHelperLeft: true) = outcome {
                    container.runtimeID = runtimeID
                } else {
                    ContainerResource.Bundle(path: dir).removeRuntimeRecord(log: log)
                }

                // A VM that may still run does so from its bundle.
                if container.runtimeID == nil, options?.autoRemove ?? false {
                    log.info(
                        "reap auto-remove container",
                        metadata: [
                            "id": "\(config.id)"
                        ])

                    await RuntimeCleanupHook.run(plugin: plugin, root: dir, id: config.id, log: log)

                    let bundle = ContainerResource.Bundle(path: dir)
                    try? bundle.delete()
                    continue
                }

                state.containers[config.id] = container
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
        return state
    }

    /// `attachments` of the VM of the container of `configuration`, with the hostnames they have there.
    private static func named(_ attachments: [Attachment], by configuration: ContainerConfiguration) -> [Attachment] {
        guard attachments.count == configuration.networks.count else {
            return attachments
        }
        return zip(attachments, configuration.networks).map { $0.renamed(to: $1.options.hostname) }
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
            // Also those being removed, as stopped: `stop` and `delete` wait for the removal.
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

    /// Execute an operation with the current container list while maintaining atomicity
    /// This prevents race conditions where containers are created during the operation
    public func withContainerList<T: Sendable>(
        logMetadata: Logger.Metadata? = nil,
        _ operation: @Sendable @escaping ([ContainerSnapshot]) async throws -> T
    ) async throws -> T {
        await self.waitForTeardowns(Set(self.teardowns.keys))
        return try await lock.withLock(logMetadata: logMetadata) { context in
            let snapshots = await self.containers.values.map { $0.snapshot }
            return try await operation(snapshots)
        }
    }

    /// The bundle directory for the container `id`.
    ///
    /// `id` has to be a single ordinary path component, so it can't name a directory outside
    /// `containerRoot`. This checks path safety only. `ContainersHarness` applies the container
    /// naming rules to IDs from clients, and a container created by an earlier release can have a
    /// name that those rules reject, so this doesn't repeat them.
    private nonisolated func containerBundlePath(id: String) throws -> URL {
        // `FilePath.Component` truncates at a NUL instead of rejecting it, so also check that the
        // component is the whole ID. Otherwise two different IDs could name the same directory.
        guard let component = FilePath.Component(id), component.kind == .regular, component.string == id else {
            throw ContainerizationError(.invalidArgument, message: "container ID is not a valid path component")
        }
        return self.containerRoot.appendingPathComponent(component.string)
    }

    /// Calculate disk usage for containers
    /// - Returns: Tuple of (total count, active count, total size, reclaimable size)
    public func calculateDiskUsage() async -> (Int, Int, UInt64, UInt64) {
        await lock.withLock(logMetadata: ["acquirer": "\(#function)"]) { _ in
            var totalSize: UInt64 = 0
            var reclaimableSize: UInt64 = 0
            var activeCount = 0

            let containers = await self.containers.filter { !$0.value.isBeingRemoved }
            for (id, state) in containers {
                guard let bundlePath = try? self.containerBundlePath(id: id) else {
                    continue
                }
                let containerSize = FileManager.default.allocatedSize(of: bundlePath)
                totalSize += containerSize

                if state.snapshot.status == .running {
                    activeCount += 1
                } else {
                    // Stopped containers are reclaimable
                    reclaimableSize += containerSize
                }
            }

            return (containers.count, activeCount, totalSize, reclaimableSize)
        }
    }

    /// Get set of image references used by containers (for disk usage calculation)
    /// - Returns: Set of image references currently in use
    public func getActiveImageReferences() async -> Set<String> {
        await lock.withLock(logMetadata: ["acquirer": "\(#function)"]) { _ in
            var imageRefs = Set<String>()
            for (_, state) in await self.containers where !state.isBeingRemoved {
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

        // Refuse an ID that can't be a single directory name before taking the lock or touching the disk.
        let path = try self.containerBundlePath(id: configuration.id)

        try await self.withReservation(configuration.id, logMetadata: ["acquirer": "\(#function)", "id": "\(configuration.id)"]) { context in
            guard await self.containers[configuration.id] == nil else {
                throw ContainerizationError(
                    .exists,
                    message: "container already exists: \(configuration.id)"
                )
            }

            try AttachmentNameValidator.validate(networks: configuration.networks, existing: await self.attachments(excluding: configuration.id))

            guard self.runtimePlugins.first(where: { $0.name == configuration.runtimeHandler }) != nil else {
                throw ContainerizationError(
                    .notFound,
                    message: "unable to locate runtime plugin \(configuration.runtimeHandler); pass --runtime to select one"
                )
            }

            try ContainerConfiguration.Resources.validate(memoryInBytes: configuration.resources.memoryInBytes)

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

            let path = try self.containerBundlePath(id: id)
            let (config, _) = try Self.getContainerConfiguration(at: path)
            try AttachmentNameValidator.validateStored(id: id, networks: config.networks)

            var networkBootstrapInfos = [NetworkBootstrapInfo]()
            for n in config.networks {
                guard let plugin = try await self.networkPlugin(n.network) else {
                    throw ContainerizationError(.internalError, message: "failed to get plugin for network \(n.network)")
                }
                networkBootstrapInfos.append(NetworkBootstrapInfo(plugin: plugin))
            }

            if let previous = state.runtimeID {
                // Deregistering its helper failed when it stopped. Its VM may still run on the same disk.
                try await self.runtimeHelpers.deregister(Self.fullLaunchdServiceLabel(runtimeName: config.runtimeHandler, instanceId: previous))
            }
            let runtimeID = try await self.assignRuntimeID(to: state)
            do {
                try await self.runtimeHelpers.register(
                    self.runtimePlugins.first { $0.name == config.runtimeHandler }!, runtimeID, path)

                let runtime = state.snapshot.configuration.runtimeHandler
                let runtimeClient = try await self.runtimeHelpers.connect(runtimeID, runtime)
                try await runtimeClient.bootstrap(stdio: stdio, networkBootstrapInfos: networkBootstrapInfos, dynamicEnv: dynamicEnv)

                state.run = try await self.registerRun(of: state)
                state.client = runtimeClient
                state.runtimeID = runtimeID
                await self.setContainerState(id, state, context: context)
            } catch {
                let label = Self.fullLaunchdServiceLabel(
                    runtimeName: config.runtimeHandler,
                    instanceId: runtimeID
                )

                state.runtimeID = runtimeID
                do {
                    try await self.runtimeHelpers.deregister(label)
                    state.runtimeID = nil
                    ContainerResource.Bundle(path: path).removeRuntimeRecord(log: self.log)
                } catch {
                    self.log.error("failed to deregister runtime service", metadata: ["id": "\(id)", "error": "\(error)"])
                }
                await self.setContainerState(id, state, context: context)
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

    /// The current state of container `id`: if the caller has a process handle, of the container `instance`, which
    /// was `id` when it got that.
    private func currentState(id: String, instance: UUID?) throws -> ContainerState {
        // If it is gone, another container may have the ID now.
        guard let current = instance.map({ self.id(of: $0) }) ?? id else {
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

        let instance = try self.currentState(id: id, instance: instance).instance
        let isFound = try await self.withContainerLock(of: instance) { [id] currentID, context in
            var (state, client, isInit, runtimeProcessID) = try await self.process(processID, of: id, instance: instance)
            if state.snapshot.status == .running && isInit {
                return
            }

            guard isInit else {
                try await client.startProcess(runtimeProcessID)
                return
            }

            do {
                try await client.startProcess(runtimeProcessID)

                try await self.trackExit(of: state, client: client)

                let sandboxSnapshot = try await client.state()
                state.snapshot.status = .running
                state.snapshot.networks = Self.named(sandboxSnapshot.networks, by: state.snapshot.configuration)
                state.snapshot.startedDate = sandboxSnapshot.containers.first?.startedDate ?? Date()
                await self.setContainerState(currentID, state, context: context)
            } catch {
                await self.markTeardown(of: currentID, context: context)
                try? await client.stop(options: ContainerStopOptions.default)
                // Not left bootstrapped: a stop wouldn't change that, and a new start would skip the bootstrap.
                try? await self.handleContainerExit(id: currentID, run: state.run, code: nil, context: context)
                throw error
            }
        }
        guard isFound else {
            throw Self.notFound(id: id)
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
        try await client.kill(runtimeProcessID, signal: signal)

        // SIGKILL is guaranteed to terminate the target. When directed at the
        // container's init process, follow up with the same API-server cleanup
        // that `stop` performs.
        if isInit, (try? Signal(signal)) == .kill {
            try await handleContainerExit(of: state.instance, run: state.run)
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
        if state.isBeingRemoved {
            await self.waitForRemoval(of: id)
            return
        }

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
            let instance = instance ?? self.containers[id]?.instance ?? self.earlierRuns.first(where: { $0.value.id == id })?.key,
            self.id(of: instance).flatMap({ self.containers[$0]?.client }) == nil,
            let status = await self.earlierRuns[instance]?.status.value
        {
            return status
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
            let path = try self.containerBundlePath(id: id)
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
            await self.waitForRemoval(of: id)
            return
        }
        switch state.snapshot.status {
        case .running:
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
        let state = try self.getContainerState(id: id, context: context)
        guard !state.isStarting, [.stopped, .running].contains(state.snapshot.status) else {
            throw ContainerizationError(.invalidState, message: "container \(id) is \(state.statusDescription) and can not be renamed yet")
        }
        if let plugin = state.snapshot.configuration.labels[ResourceLabelKeys.plugin] {
            throw ContainerizationError(.invalidArgument, message: "container \(id) is managed by plugin \(plugin) and can not be renamed")
        }
        guard self.containers[newId] == nil else {
            throw ContainerizationError(.exists, message: "container already exists: \(newId)")
        }

        let previous = state.snapshot.configuration
        let config = previous.renamed(to: newId, dnsDomain: self.containerSystemConfig.dns.domain)
        try AttachmentNameValidator.validate(networks: config.networks, existing: self.attachments(excluding: id))

        let path = try self.containerBundlePath(id: id)
        let newPath = try self.containerBundlePath(id: newId)
        if let runtimeID = state.runtimeID {
            try ContainerResource.Bundle(path: path).setRuntimeRecord(.init(runtimeID: runtimeID, instance: state.instance, isRenamed: true))
        }
        func restoreNames() async {
            await self.applyNames(Array(zip(state.snapshot.networks, previous.networks.map(\.options))))
        }
        func logFailedRollback(_ error: any Error) {
            self.log.error(
                "failed to roll back container rename",
                metadata: [
                    "id": "\(id)",
                    "newId": "\(newId)",
                    "error": "\(error)",
                ])
        }

        try await self.renameAttachments(state.snapshot.networks, from: previous, to: config)
        do {
            try FileManager.default.moveItem(at: path, to: newPath)
        } catch {
            await restoreNames()
            throw error
        }
        do {
            try Self.relocateBundle(at: newPath, from: path, configuration: config)
        } catch {
            do {
                try FileManager.default.moveItem(at: newPath, to: path)
            } catch let rollbackError {
                // The bundle stays under the new ID, where the next boot finishes the rename if this can't.
                try? Self.relocateBundle(at: newPath, from: path, configuration: config)
                await self.commitRename(state, configuration: config, context: context)
                logFailedRollback(rollbackError)
                throw error
            }
            do {
                try Self.relocateBundle(at: path, from: newPath, configuration: previous)
            } catch let rollbackError {
                logFailedRollback(rollbackError)
            }
            await restoreNames()
            throw error
        }

        await self.commitRename(state, configuration: config, context: context)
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

    /// Moves the state of a renamed container to the ID of `configuration`.
    private func commitRename(_ state: ContainerState, configuration: ContainerConfiguration, context: ContainerLocks.Ticket) async {
        var state = state
        let id = state.snapshot.id
        state.snapshot.configuration = configuration
        state.snapshot.networks = Self.named(state.snapshot.networks, by: configuration)
        self.forgetEarlierRun(of: configuration.id)
        self.earlierRuns[state.instance]?.id = configuration.id
        await self.setContainerState(configuration.id, state, context: context)
        await self.setContainerState(id, nil, context: context)
    }

    /// A bundle directory read at boot, and what was loaded from it.
    private struct StoredBundle {
        let path: URL
        var loaded: Result<(ContainerConfiguration, ContainerCreateOptions?), any Error>
        let runtimeRecord: RuntimeRecord?
    }

    /// Finishes renames that were interrupted. A rename moves the bundle first and writes the ID last, so
    /// these are the bundles whose ID differs from their directory name. `bundles` is updated with what was
    /// written; a failure leaves the rename for the next boot.
    private static func finishInterruptedRenames(_ bundles: inout [StoredBundle], root: URL, dnsDomain: String?, log: Logger) {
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
            try runtimeConfig.replaceRuntimeConfiguration()
        }
        try ContainerResource.Bundle(path: path).relocate(from: previousPath, configuration: configuration)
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

        let containerPath = try self.containerBundlePath(id: id).path

        return FileManager.default.allocatedSize(of: URL(fileURLWithPath: containerPath))
    }

    public func exportRootfs(id: String, archive: URL) async throws {
        self.log.debug("\(#function)")

        let state = try self._getContainerState(id: id)
        let path = try self.containerBundlePath(id: id)
        let bundle = ContainerResource.Bundle(path: path)
        let rootfs = bundle.containerRootfsBlock

        switch state.snapshot.status {
        case .running:
            // Not in the bundle, which a rename moves. What is left in this directory is deleted at boot.
            let directory = self.containerRoot.appendingPathComponent(Self.exportDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let snapshot = directory.appendingPathComponent("\(UUID().uuidString).snapshot")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let isRunning = try await self.withContainerLock(of: state.instance) { id, context in
                let client = try await self.getContainerState(id: id, context: context).getClient()
                let rootfs = ContainerResource.Bundle(path: try self.containerBundlePath(id: id)).containerRootfsBlock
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
        let bundle = ContainerResource.Bundle(path: try self.containerBundlePath(id: id))
        // Not a longer form of the ID, as names of launchd services have a length limit.
        let isTaken = self.containers.contains { $0.key != id && $0.value.runtimeID == id }
        let runtimeID = isTaken ? ManagedContainer.generateId() : id
        try bundle.setRuntimeRecord(.init(runtimeID: runtimeID, instance: state.instance))
        return runtimeID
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

    private func forgetEarlierRun(of id: String) {
        self.earlierRuns = self.earlierRuns.filter { $0.value.id != id }
    }

    /// Waits until it is known how the earlier run of the stopped container of `state` ended. If its helper doesn't tell,
    /// as after a stop that failed, deregisters the helper, which ends the request.
    private func finishEarlierRun(of state: ContainerState, label: String) async {
        guard let run = self.earlierRuns[state.instance] else { return }
        let helpers = self.runtimeHelpers
        do {
            _ = try await HelperReadiness.awaitReady(
                timeout: .seconds(5),
                request: { await run.status.value },
                expire: { try? await helpers.deregister(label) }
            )
        } catch {
            self.log.warning("runtime service didn't report how its container ended", metadata: ["id": "\(state.snapshot.id)"])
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
            // Its client is gone if this was handled, and another run if it was started again since.
            if state.client == nil || state.run != run {
                return
            }
        } catch {
            // Was auto removed by the background thread, nothing for us to do.
            return
        }

        await self.stopTracking(run)

        // Shutdown and deregister the runtime service
        self.log.info("shutting down runtime service", metadata: ["id": "\(id)"])

        let path = try self.containerBundlePath(id: id)
        let bundle = ContainerResource.Bundle(path: path)
        let config = try bundle.configuration
        let label = Self.fullLaunchdServiceLabel(
            runtimeName: config.runtimeHandler,
            instanceId: state.runtimeID ?? id
        )

        // Try to shutdown the client gracefully, but if the runtime service
        // is already dead (e.g., killed externally), we should still continue
        // with state cleanup.
        if let client = state.client {
            await self.finishEarlierRun(of: state, label: label)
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
        state.markStopped()
        state.isBeingRemoved = (try? options.get().autoRemove) ?? false
        if state.isBeingRemoved {
            await self.setContainerState(id, state, context: context)
        }

        // Deregister the service, launchd will terminate the process.
        // This may also fail if the service was already deregistered or
        // the process was killed externally.
        do {
            try await self.runtimeHelpers.deregister(label)
            state.runtimeID = nil
            bundle.removeRuntimeRecord(log: self.log)
            self.log.info("deregistered runtime service", metadata: ["id": "\(id)"])
        } catch {
            self.log.error(
                "failed to deregister runtime service",
                metadata: [
                    "id": "\(id)",
                    "error": "\(error)",
                ])
        }

        await self.setContainerState(id, state, context: context)

        if try options.get().autoRemove {
            try await self.cleanUp(id: id, context: context)
        }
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
        let path = try self.containerBundlePath(id: id)
        let run = state.run
        state.markStopped()
        state.isBeingRemoved = true
        self.containers[id] = state
        defer { self.containers[id] = nil }

        // To be pedantic. This is only needed if something in the "launch
        // the init process" lifecycle fails before actually fork+exec'ing
        // the OCI runtime.
        await self.stopTracking(run)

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
        let plugin = config.flatMap { config in self.runtimePlugins.first { $0.name == config.runtimeHandler } }
        if let config = config {
            if let runtimeID = state.runtimeID {
                let label = Self.fullLaunchdServiceLabel(
                    runtimeName: config.runtimeHandler,
                    instanceId: runtimeID
                )
                await self.finishEarlierRun(of: state, label: label)
                do {
                    try await self.runtimeHelpers.deregister(label)
                } catch {
                    self.log.error("failed to deregister runtime helper during cleanup", metadata: ["id": "\(id)", "label": "\(label)", "error": "\(error)"])
                }
            }

            if let plugin {
                await RuntimeCleanupHook.run(plugin: plugin, root: path, id: id, log: self.log)
            } else {
                self.log.warning("no runtime plugin for container; skipping cleanup hook", metadata: ["id": "\(id)", "runtime": "\(config.runtimeHandler)"])
            }
        }

        // Always try to delete the bundle directory, even if it's incomplete
        do {
            try bundle.delete()
        } catch {
            self.log.warning(
                "failed to delete bundle for container",
                metadata: [
                    "id": "\(id)",
                    "error": "\(error)",
                ])
        }
    }

    private func cleanUp(id: String, context: ContainerLocks.Ticket) async throws {
        try await self._cleanUp(id: id)
    }

    private func getContainerCreationOptions(id: String) throws -> ContainerCreateOptions {
        let path = try self.containerBundlePath(id: id)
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
    private func attachments(excluding id: String) -> [AttachmentConfiguration] {
        self.containers.filter { $0.key != id }.values.flatMap { $0.snapshot.configuration.networks }
    }

    private func getContainerState(id: String, context: ContainerLocks.Ticket) throws -> ContainerState {
        try self._getContainerState(id: id)
    }

    /// Counts an operation as a teardown, once it turns out to be one.
    private func markTeardown(of id: String, context: ContainerLocks.Ticket) {
        self.teardowns[context] = id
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
