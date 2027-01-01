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

import ContainerNetworkClient
import ContainerOS
import ContainerPersistence
import ContainerResource
import ContainerRuntimeClient
import ContainerXPC
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Foundation
import Logging
import NIO
import NIOFoundationCompat
import SocketForwarder
import Synchronization
import SystemPackage

import struct ContainerizationOCI.Mount
import struct ContainerizationOCI.Process

/// An XPC service that manages the lifecycle of a single VM-backed container.
public actor RuntimeService {
    private let connection: xpc_connection_t
    private var root: URL
    private let interfaceStrategies: [NetworkInterfaceKey: InterfaceStrategy]
    private var container: ContainerInfo?
    /// The memory limit set by setMemory, while the container runs.
    private var memoryLimit: UInt64?
    private let monitor: ExitMonitor
    private let eventLoopGroup: any EventLoopGroup
    private var waiters: [String: ExitWaiter] = [:]
    private let lock: AsyncLock = AsyncLock()
    private var isCleaning = false
    private let log: Logging.Logger
    private var state: State = .created
    private var startedDate: Date?
    private var processes: [String: ProcessInfo] = [:]
    private var socketForwarders: [SocketForwarderResult] = []
    private var networkSessions: [XPCClientSession] = []
    private let cleanInterval: Duration?
    /// Set when this service runs a container in another container's pod (`--network container:<id>`).
    private let host: RuntimeService?
    private var periodicCleanTask: Task<Void, Never>? = nil
    /// Idle memory reclaim for the pod's VM, while the container runs. Only the pod's owner reclaims.
    private var memoryReclaimTask: Task<Void, Never>? = nil
    private var memoryReclaimState = MemoryReclaimPolicy.State()
    /// Set while the pod's VM reports its free memory (`--memory-reclaim report`).
    private var freePageReporting: VZFreePageReporting?
    /// Exec sessions running in the pod. Guests count theirs in their host's service.
    private var podExecSessions = 0
    /// Guests added to this service's pod and not stopped yet. The VM runs until they and the owner stop.
    private var activeGuests: Set<String> = []
    /// Whether this service's pod VM was created and not stopped yet.
    private var podLive = false
    /// Counts the starts of this service's container in its pod, so a late exit of an earlier one is ignored.
    private var run = 0

    private static let sshAuthSocketGuestPath = "/var/host-services/ssh-auth.sock"
    private static let sshAuthSocketEnvVar = "SSH_AUTH_SOCK"

    class ExitWaiter {
        public var exitStatus: ExitStatus? = nil
        public var continuations: [CheckedContinuation<ExitStatus, Never>] = []

        public func wait(_ cc: CheckedContinuation<ExitStatus, Never>) {
            if let exitStatus = exitStatus {
                // `doExit` has already been called for this waiter
                cc.resume(returning: exitStatus)
                return
            }
            continuations.append(cc)
        }

        public func doExit(exitStatus: ExitStatus) {
            for cc in continuations {
                cc.resume(returning: exitStatus)
            }

            self.exitStatus = exitStatus
        }
    }

    private static func sshAuthSocketHostUrl(
        config: ContainerConfiguration,
        dynamicEnv: [String: String] = [:],
        log: Logger? = nil
    ) -> URL? {
        guard config.ssh else {
            return nil
        }

        guard let sshSocket = dynamicEnv[Self.sshAuthSocketEnvVar] else {
            log?.warning("ssh forwarding requested but no \(Self.sshAuthSocketEnvVar) found")
            return nil
        }

        return URL(fileURLWithPath: sshSocket)
    }

    public init(
        root: URL,
        interfaceStrategies: [NetworkInterfaceKey: InterfaceStrategy],
        eventLoopGroup: any EventLoopGroup,
        connection: xpc_connection_t,
        cleanInterval: Duration? = .seconds(3600),
        host: RuntimeService? = nil,
        log: Logger
    ) {
        self.root = root
        self.interfaceStrategies = interfaceStrategies
        self.log = log
        self.monitor = ExitMonitor(log: log)
        self.eventLoopGroup = eventLoopGroup
        self.connection = connection
        self.cleanInterval = cleanInterval
        self.host = host
    }

    /// Whether the container stopped or the client shut this service down. Only the pod's owner can be
    /// bootstrapped again: the API server does so while containers sharing its network run in its VM.
    public var isFinished: Bool { self.state == .stopped || self.state == .shuttingDown }

    /// Returns an endpoint from an anonymous xpc connection.
    ///
    /// - Parameters:
    ///   - message: An XPC message with no parameters.
    ///
    /// - Returns: An XPC message with the following parameters:
    ///   - endpoint: An XPC endpoint that can be used to communicate
    ///     with the runtime service.
    @Sendable
    public func createEndpoint(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        let endpoint = xpc_endpoint_create(self.connection)
        let reply = message.reply()
        reply.set(key: RuntimeKeys.runtimeServiceEndpoint.rawValue, value: endpoint)
        return reply
    }

    /// Start the VM and the guest agent process for a container.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - id: The ID of the container in this service.
    ///     - root: The path of its bundle.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func bootstrap(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        if let root = message.string(key: RuntimeKeys.root.rawValue) {
            self.root = URL(fileURLWithPath: root)
        }
        let root = self.root

        // Create the bundle if it doesn't exist yet
        if !self.bundleExists(at: root) {
            try self.createBundle()
        }

        return try await self.lock.withLock { _ in
            if self.host == nil, await self.isFinished {
                if await self.podLive {
                    try await self.rejoinPod(message: message)
                    return message.reply()
                }
                // The containers sharing its network stopped, and the VM with them, since the API
                // server chose to start it in their VM: start it in a new one.
                await self.startNewRun(id: try message.id())
                await self.setState(.created)
            }
            guard await self.state == .created else {
                throw ContainerizationError(
                    .invalidState,
                    message: "container expected to be in created state, got: \(await self.state)"
                )
            }

            let dynamicEnv = try message.dynamicEnv()

            let bundle = ContainerResource.Bundle(path: root)
            try bundle.createLogFile()

            var config = try bundle.configuration
            let hostname = Self.hostname(for: config)
            config.id = try message.id()

            if let host = self.host {
                try await self.bootstrapGuest(host: host, bundle: bundle, config: config, dynamicEnv: dynamicEnv, message: message)
                return message.reply()
            }

            var kernel = try bundle.kernel
            // Built-in defaults keyed by arg name. Each is applied only if the user did not already
            // supply the same key via --kernel-arg, letting custom kernels override them (e.g. lsm=...,bpf).
            let defaultKernelArgs: KeyValuePairs = [
                "oops": "panic",
                "lsm": "lockdown,capability,landlock,yama,apparmor",
            ]
            for (key, value) in defaultKernelArgs {
                guard !kernel.commandLine.kernelArgs.contains(where: { $0.hasPrefix("\(key)=") }) else {
                    continue
                }
                kernel.commandLine.kernelArgs.append("\(key)=\(value)")
            }
            let vmm = VZVirtualMachineManager(
                kernel: kernel,
                initialFilesystem: bundle.initialFilesystem.asMount,
                rosetta: config.rosetta,
                logger: self.log
            )

            let reporting = await self.makeFreePageReporting(config)

            let networkBootstrapInfos = try message.networkBootstrapInfos()

            var sessions: [XPCClientSession] = []
            var attachments: [Attachment] = []
            var interfaces: [Interface] = []
            do {
                for (index, info) in networkBootstrapInfos.enumerated() {
                    let attachmentConfig = config.networks[index]
                    let client = ContainerNetworkClient.NetworkClient(id: attachmentConfig.network, plugin: info.plugin)
                    let session = client.connect()
                    sessions.append(session)
                    var (attachment, additionalData) = try await client.allocate(
                        hostname: attachmentConfig.options.hostname,
                        macAddress: attachmentConfig.options.macAddress,
                        aliases: attachmentConfig.options.aliases,
                        ipv4Address: attachmentConfig.options.ipv4Address,
                        ipv6Address: attachmentConfig.options.ipv6Address,
                        on: session
                    )
                    if let mtu = attachmentConfig.options.mtu {
                        attachment = Attachment(
                            network: attachment.network,
                            hostname: attachment.hostname,
                            ipv4Address: attachment.ipv4Address,
                            ipv4Gateway: attachment.ipv4Gateway,
                            ipv6Address: attachment.ipv6Address,
                            macAddress: attachment.macAddress,
                            mtu: mtu,
                            variant: attachment.variant
                        )
                    }
                    guard let iStrategy = self.interfaceStrategies[NetworkInterfaceKey(plugin: info.plugin, variant: attachment.variant)] else {
                        throw ContainerizationError(
                            .internalError,
                            message: "no available interface strategy for network \(attachment.network), plugin=\(info.plugin) variant=\(attachment.variant ?? "nil")")
                    }
                    var interface = try iStrategy.toInterface(
                        attachment: attachment,
                        interfaceIndex: index,
                        additionalData: additionalData
                    )
                    // Only NATInterface can set a static IPv6 address in the guest.
                    if let requested = attachmentConfig.options.ipv6Address {
                        guard var nat = interface as? NATInterface else {
                            throw ContainerizationError(
                                .unsupported,
                                message: "network \(attachment.network) cannot set a requested IPv6 address in the guest")
                        }
                        guard let ipv6Address = attachment.ipv6Address, ipv6Address.address == requested else {
                            throw ContainerizationError(
                                .internalError,
                                message: "network \(attachment.network) did not assign the requested IPv6 address \(requested)")
                        }
                        nat.ipv6Address = ipv6Address
                        // A static address turns off router advertisements in the guest; route through the vmnet host.
                        if index == 0 {
                            nat.ipv6Gateway = IPv6Address(ipv6Address.lower.value + 1)
                        }
                        interface = nat
                    }
                    attachments.append(attachment)
                    interfaces.append(interface)
                }
            } catch {
                for session in sessions { session.close() }
                throw error
            }

            // Dynamically configure the DNS nameserver from a network if no explicit configuration
            if let dns = config.dns, dns.nameservers.isEmpty {
                let defaultNameservers = self.getDefaultNameservers(from: attachments)
                if !defaultNameservers.isEmpty {
                    config.dns = ContainerConfiguration.DNSConfiguration(
                        nameservers: defaultNameservers,
                        domain: dns.domain,
                        searchDomains: dns.searchDomains,
                        options: dns.options
                    )
                }
            }

            let (stdin, stdout, stderr) = try Self.initProcessIO(message: message, bundle: bundle, config: config)

            let id = config.id
            let rootfs = try bundle.containerRootfs.asMount
            // Give the VM headroom beyond the container's cgroup limits for the guest kernel,
            // vminitd, and the overhead configured via `config.resources.cpuOverhead`.
            let vmResources = VMResources(
                cpus: config.resources.cpus + config.resources.cpuOverhead,
                memoryInBytes: config.resources.memoryInBytes + VMResources.guestMemoryOverhead
            )
            let containerConfig = config
            let podInterfaces = interfaces
            // NOTE: We can support a user providing new entries eventually, but for now craft
            // a default /etc/hosts.
            var hostsEntries = [Hosts.Entry.localHostIPV4()]
            if !podInterfaces.isEmpty {
                hostsEntries.append(
                    Hosts.Entry(
                        ipAddress: podInterfaces[0].ipv4Address.address.description,
                        hostnames: [hostname],
                    ))
            }
            let hosts = Hosts(entries: hostsEntries)
            // The pod's hostname and hosts file apply to every container in it, including
            // containers that join with `--network container:<id>`.
            let pod = try LinuxPod(id, vmm: vmm, vm: vmResources, logger: self.log) { podConfig in
                // If the host doesn't support this, we'll throw on container creation.
                podConfig.virtualization = containerConfig.virtualization
                podConfig.interfaces = podInterfaces
                podConfig.hostname = hostname
                podConfig.hosts = hosts
                podConfig.bootLog = BootLog.file(path: bundle.bootlog, append: true)
                #if os(macOS)
                // Lets containers joining with `--network container:<id>` be added to the running VM.
                podConfig.extensions.append(VZVirtioFSHotplug())
                if let reporting {
                    podConfig.extensions.append(reporting)
                }
                #endif
            }
            try await pod.addContainer(id, rootfs: rootfs) { czConfig in
                try Self.configureContainer(czConfig: &czConfig, config: containerConfig, dynamicEnv: dynamicEnv, log: self.log)
                czConfig.process.stdout = stdout
                czConfig.process.stderr = stderr
                czConfig.process.stdin = stdin
            }

            let ctrInfo = ContainerInfo(
                container: PodContainer(pod: pod, id: id),
                config: config,
                attachments: attachments,
                bundle: bundle,
                io: (in: stdin, out: stdout, err: stderr)
            )
            await self.setContainer(ctrInfo)
            await self.setNetworkSessions(sessions)

            do {
                try await pod.create()
                await self.setPodLive(true)

                try await self.initializeWaiters(for: id)
                try await self.registerExitHandler(id: config.id)
                if !podInterfaces.isEmpty {
                    try await self.startSocketForwarders(attachment: attachments[0], publishedPorts: config.publishedPorts)
                }
                await self.setState(.booted)
            } catch {
                do {
                    try await self.cleanUpContainer(containerInfo: ctrInfo)
                    await self.setState(.stopped)
                } catch {
                    self.log.error("failed to clean up container", metadata: ["error": "\(error)"])
                }
                throw error
            }
            return message.reply()
        }
    }

    /// Start the container workload inside the virtual machine.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - id: A client identifier for the process.
    ///     - stdio: An array of file handles for standard input, output, and error.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func startProcess(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        let isInit = try await self.lock.withLock { lock in
            let id = try message.id()
            let containerInfo = try await self.getContainer()
            let containerId = containerInfo.container.id
            guard id == containerId else {
                try await self.startExecProcess(processId: id, lock: lock)
                return false
            }
            try await self.startInitProcess(lock: lock)
            await self.setStarted()
            await self.startMemoryReclaim()
            return true
        }

        if isInit {
            self.startPeriodicClean()
        }

        return message.reply()
    }

    /// Get statistics for the container.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - id: A client identifier for the process.
    ///     - stdio: An array of file handles for standard input, output, and error.
    ///
    /// - Returns: An XPC message with the following parameters:
    ///   - statistics: JSON serialization of the `ContainerStats`.
    @Sendable
    public func statistics(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        return try await self.lock.withLock { lock in
            let containerInfo = try await self.getContainer()
            let stats = try await containerInfo.container.statistics()

            let containerStats = ContainerStats(
                id: stats.id,
                memoryUsageBytes: stats.memory?.usageBytes,
                memoryLimitBytes: stats.memory?.limitBytes,
                cpuUsageUsec: stats.cpu?.usageUsec,
                networkRxBytes: stats.networks?.reduce(0) { $0 + $1.receivedBytes },
                networkTxBytes: stats.networks?.reduce(0) { $0 + $1.transmittedBytes },
                blockReadBytes: stats.blockIO?.devices.reduce(0) { $0 + $1.readBytes },
                blockWriteBytes: stats.blockIO?.devices.reduce(0) { $0 + $1.writeBytes },
                numProcesses: stats.process?.current,
                memoryBalloonTargetBytes: stats.memoryBalloon?.targetBytes,
                memoryBalloonSizeBytes: stats.memoryBalloon?.sizeBytes
            )

            let reply = message.reply()
            let data = try JSONEncoder().encode(containerStats)
            reply.set(key: RuntimeKeys.statistics.rawValue, value: data)
            return reply
        }
    }

    /// Shutdown the RuntimeService.
    ///
    /// - Parameters:
    ///   - message: An XPC message with no parameters.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func shutdown(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        return try await self.lock.withLock { _ in
            switch await self.state {
            case .created, .stopped, .stopping:
                await self.setState(.shuttingDown)

            default:
                throw ContainerizationError(
                    .invalidState,
                    message: "cannot shutdown: container is not stopped"
                )
            }

            return message.reply()
        }
    }

    /// Create a process inside the virtual machine for the container.
    ///
    /// Use this procedure to run ad hoc processes in the virtual
    /// machine (`container exec`).
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - id: A client identifier for the process.
    ///     - processConfig: JSON serialization of the `ProcessConfiguration`
    ///       containing the process attributes.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func createProcess(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        return try await self.lock.withLock { [self] _ in
            switch await self.state {
            case .running, .booted:
                let id = try message.id()
                let config = try message.processConfig()
                let stdio = message.stdio()

                try await self.addNewProcess(id, config, stdio)

                try await self.initializeWaiters(for: id)
                do {
                    try await self.monitor.registerProcess(
                        id: id,
                        onExit: { id, exitStatus in
                            // Only started processes are tracked, so this exec session was counted.
                            await (self.host ?? self).execSessionEnded()
                            await self.releaseWaiters(for: id, status: exitStatus)

                            guard let process = await self.processes[id]?.process else {
                                throw ContainerizationError(
                                    .invalidState,
                                    message: "ProcessInfo missing for process \(id)"
                                )
                            }
                            try await process.delete()
                            try await self.setProcessState(id: id, state: .stopped)
                        }
                    )
                } catch {
                    await self.releaseWaiters(for: id, status: ExitStatus(exitCode: -1))
                    throw error
                }

                return message.reply()
            default:
                throw ContainerizationError(
                    .invalidState,
                    message: "cannot exec: container is not running"
                )
            }
        }
    }

    /// Return the state for the sandbox and its containers.
    ///
    /// - Parameters:
    ///   - message: An XPC message with no parameters.
    ///
    /// - Returns: An XPC message with the following parameters:
    ///   - snapshot: The JSON serialization of the `SandboxSnapshot`
    ///     that contains the state information.
    @Sendable
    public func state(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        var status: RuntimeStatus = .unknown
        var networks: [Attachment] = []
        var cs: ContainerSnapshot?

        switch state {
        case .created, .stopped, .shuttingDown:
            status = .stopped
        case .booted:
            // Its VM has the attachments already.
            status = .stopped
            networks = (try? getContainer())?.attachments ?? []
        case .running, .paused, .stopping:
            let ctr = try getContainer()

            status = state == .paused ? .paused : state == .stopping ? .stopping : .running
            networks = ctr.attachments
            cs = ContainerSnapshot(
                configuration: ctr.config,
                status: status,
                networks: networks,
                startedDate: startedDate
            )
        }

        let reply = message.reply()
        try reply.setState(
            .init(
                status: status,
                networks: networks,
                containers: cs != nil ? [cs!] : []
            )
        )
        return reply
    }

    /// Stop the container workload, any ad hoc processes, and the underlying
    /// virtual machine.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - stopOptions: JSON serialization of `ContainerStopOptions`
    ///       that modify stop behavior.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func stop(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        let stopOptions = try message.stopOptions()
        let signal = try Signal(stopOptions.signal ?? "SIGTERM")
        let timeout: Duration = .seconds(stopOptions.timeoutInSeconds)

        return try await self.lock.withLock { _ in
            switch await self.state {
            case .running, .paused, .booted:
                // Resume so the workload gets the stop signal.
                try await self.resumeIfPaused()
                let previous = await self.state
                await self.setState(.stopping)
                // Shutting down may take more memory than idling. Reclaim goes on if the VM outlives this container.
                await self.restartMemoryReclaim(reason: "container stops")

                let ctr = try await self.getContainer()
                let (exitStatus, stopError) = await self.gracefulStopContainer(
                    ctr.container,
                    signal: signal,
                    timeout: timeout
                )
                if let stopError, await (self.host ?? self).vmOutlives(ctr.container.id) {
                    // Its processes may still run in the VM the others keep using: don't report it stopped.
                    // A later stop tries again; once its init exits, it stops as usual.
                    await self.setState(previous)
                    throw ContainerizationError(
                        .internalError, message: "failed to stop the container; other containers keep running in its VM", cause: stopError)
                }

                do {
                    if case .stopped = await self.state {
                        return message.reply()
                    }
                    // A process that never started has no status.
                    try await self.cleanUpContainer(containerInfo: ctr, exitStatus: previous == .booted ? ExitStatus(exitCode: -1) : exitStatus)
                } catch {
                    self.log.error("failed to clean up container", metadata: ["error": "\(error)"])
                }
                await self.setState(.stopped)
            default:
                break
            }
            return message.reply()
        }
    }

    /// Pause the virtual machine.
    ///
    /// - Parameters:
    ///   - message: An XPC message with no parameters.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func pause(_ message: XPCMessage) async throws -> XPCMessage {
        try await transition(from: .running, to: .paused) { try await $0.pause() }
        return message.reply()
    }

    /// Resume the paused virtual machine.
    ///
    /// - Parameters:
    ///   - message: An XPC message with no parameters.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func resume(_ message: XPCMessage) async throws -> XPCMessage {
        try await transition(from: .paused, to: .running) { try await $0.resume() }
        return message.reply()
    }

    /// Change the memory limit of the running container.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - memoryInBytes: The new limit, at most the memory the container started with.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func setMemory(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        let bytes = message.uint64(key: RuntimeKeys.memoryInBytes.rawValue)
        try ContainerConfiguration.Resources.validate(memoryInBytes: bytes)
        try await self.lock.withLock { [self] _ in
            guard await self.state == .running else {
                throw ContainerizationError(.invalidState, message: "cannot set memory: container is not running")
            }
            let info = try await getContainer()
            let booted = info.config.resources.memoryInBytes
            guard bytes <= booted else {
                throw ContainerizationError(.invalidArgument, message: "container started with \(booted) bytes of memory, it can't get more")
            }
            try await info.container.setMemory(bytes, from: await self.memoryLimit ?? booted)
            await self.setMemoryLimit(bytes)
        }
        return message.reply()
    }

    private func setMemoryLimit(_ bytes: UInt64) {
        self.memoryLimit = bytes
    }

    private func transition(
        from: State,
        to: State,
        function: String = #function,
        _ operation: @escaping @Sendable (PodContainer) async throws -> Void
    ) async throws {
        self.log.debug("enter", metadata: ["func": "\(function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(function)"]) }

        try await self.lock.withLock { [self] _ in
            let state = await self.state
            guard state == from else {
                throw ContainerizationError(.invalidState, message: "container is \(state), not \(from)")
            }
            try await operation(getContainer().container)
            await self.setState(to)
        }
    }

    /// Resumes a paused container so it can take signals. The caller holds `lock`.
    private func resumeIfPaused() async throws {
        guard state == .paused else {
            return
        }
        try await getContainer().container.resume()
        setState(.running)
    }

    /// Signal a process running in the virtual machine.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - id: The process identifier.
    ///     - signal: The signal value.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func kill(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        let id = try message.id()
        let signal = try Signal(message.signal())

        try await self.lock.withLock { [self] _ in
            switch await self.state {
            case .running, .paused:
                let ctr = try await getContainer()
                if id != ctr.container.id {
                    guard let processInfo = await self.processes[id] else {
                        throw ContainerizationError(.invalidState, message: "process \(id) does not exist")
                    }

                    guard let proc = processInfo.process else {
                        throw ContainerizationError(.invalidState, message: "process \(id) not started")
                    }
                    // A paused guest cannot take signals.
                    try await resumeIfPaused()
                    try await proc.kill(signal)
                    return
                }

                try await resumeIfPaused()
                try await ctr.container.kill(signal)
            default:
                throw ContainerizationError(
                    .invalidState,
                    message: "cannot kill: container is not running"
                )
            }
        }

        // SIGKILL is guaranteed by the kernel to terminate the target, so block
        // until we observe the exit.
        if signal == .kill {
            _ = await withCheckedContinuation { cc in
                self.waitForExit(id: id, cont: cc)
            }
        }

        return message.reply()
    }

    /// Resize the terminal for a process.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - id: The process identifier.
    ///     - width: The terminal width.
    ///     - height: The terminal height.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func resize(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.trace("enter", metadata: ["func": "\(#function)"])
        defer { self.log.trace("exit", metadata: ["func": "\(#function)"]) }

        switch self.state {
        case .running:
            let id = try message.id()
            let ctr = try getContainer()
            let width = message.uint64(key: RuntimeKeys.width.rawValue)
            let height = message.uint64(key: RuntimeKeys.height.rawValue)

            if id != ctr.container.id {
                guard let processInfo = self.processes[id] else {
                    throw ContainerizationError(
                        .invalidState,
                        message: "process \(id) does not exist"
                    )
                }

                guard let proc = processInfo.process else {
                    throw ContainerizationError(
                        .invalidState,
                        message: "process \(id) not started"
                    )
                }

                try await proc.resize(
                    to: .init(
                        width: UInt16(width),
                        height: UInt16(height))
                )
            } else {
                try await ctr.container.resize(
                    to: .init(
                        width: UInt16(width),
                        height: UInt16(height))
                )
            }

            return message.reply()
        default:
            throw ContainerizationError(
                .invalidState,
                message: "cannot resize: container is not running"
            )
        }
    }

    /// Wait for a process.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - id: The process identifier.
    ///
    /// - Returns: An XPC message with the following parameters:
    ///   - exitCode: The exit code for the process.
    @Sendable
    public func wait(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        guard let id = message.string(key: RuntimeKeys.id.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "missing id in wait xpc message")
        }

        let exitStatus = await withCheckedContinuation { cc in
            self.waitForExit(id: id, cont: cc)
        }
        let reply = message.reply()
        reply.set(key: RuntimeKeys.exitCode.rawValue, value: Int64(exitStatus.exitCode))
        reply.set(key: RuntimeKeys.exitedAt.rawValue, value: exitStatus.exitedAt)
        return reply
    }

    /// Copy a file or directory from the host into the container.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - sourcePath: The host path to copy from.
    ///     - destinationPath: The container path to copy to.
    ///     - fileMode: The file permissions mode (UInt64).
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func copyIn(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.info("`copyIn` xpc handler")
        switch self.state {
        case .running, .booted:
            guard let source = message.string(key: RuntimeKeys.sourcePath.rawValue) else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no source path supplied for copyIn"
                )
            }
            guard let destination = message.string(key: RuntimeKeys.destinationPath.rawValue) else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no destination path supplied for copyIn"
                )
            }
            let mode = UInt32(message.uint64(key: RuntimeKeys.fileMode.rawValue))
            let createParents = message.bool(key: RuntimeKeys.createParents.rawValue)

            let ctr = try getContainer()
            try await ctr.container.copyIn(
                from: URL(fileURLWithPath: source),
                to: URL(fileURLWithPath: destination),
                mode: mode,
                createParents: createParents
            )

            return message.reply()
        default:
            throw ContainerizationError(
                .invalidState,
                message: "cannot copyIn: container is not running"
            )
        }
    }

    /// Copy a file or directory from the container to the host.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - sourcePath: The container path to copy from.
    ///     - destinationPath: The host path to copy to.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func copyOut(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.info("`copyOut` xpc handler")
        switch self.state {
        case .running, .booted:
            guard let source = message.string(key: RuntimeKeys.sourcePath.rawValue) else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no source path supplied for copyOut"
                )
            }
            guard let destination = message.string(key: RuntimeKeys.destinationPath.rawValue) else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no destination path supplied for copyOut"
                )
            }

            let createParents = message.bool(key: RuntimeKeys.createParents.rawValue)

            let ctr = try getContainer()
            try await ctr.container.copyOut(
                from: URL(fileURLWithPath: source),
                to: URL(fileURLWithPath: destination),
                createParents: createParents
            )

            return message.reply()
        default:
            throw ContainerizationError(
                .invalidState,
                message: "cannot copyOut: container is not running"
            )
        }
    }

    /// Snapshot the container's root filesystem.
    ///
    /// When the container is running, freeze/thaw around the copy for consistency.
    /// When it is not running, copy directly without freeze/thaw.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - imagePath: The path to the source filesystem image.
    ///     - destinationPath: The path where the snapshot will be written.
    ///
    /// - Returns: An XPC message with no parameters.
    @Sendable
    public func snapshotDisk(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.info("`snapshotDisk` xpc handler")
        switch self.state {
        case .running, .booted:
            guard let imagePath = message.string(key: RuntimeKeys.imagePath.rawValue) else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no image path supplied for snapshotDisk"
                )
            }
            guard let destinationPath = message.string(key: RuntimeKeys.destinationPath.rawValue) else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no destination path supplied for snapshotDisk"
                )
            }

            let ctr = try getContainer()
            let shouldFreeze = self.state == .running

            if shouldFreeze {
                try await ctr.container.filesystemOperation(operation: .freeze, path: "/")
            }

            do {
                try FileManager.default.copyItem(atPath: imagePath, toPath: destinationPath)
            } catch {
                if shouldFreeze {
                    do {
                        try await ctr.container.filesystemOperation(operation: .thaw, path: "/")
                    } catch {
                        self.log.error(
                            "failed to thaw filesystem after snapshotDisk error",
                            metadata: [
                                "error": "\(error)"
                            ])
                    }
                }
                throw error
            }

            if shouldFreeze {
                try await ctr.container.filesystemOperation(operation: .thaw, path: "/")
            }

            return message.reply()
        default:
            throw ContainerizationError(
                .invalidState,
                message: "cannot snapshot disk: container is not running"
            )
        }
    }

    /// Clean up unused space in the container filesystem.
    ///
    /// - Parameter message: An XPC message with the container ID.
    ///
    /// - Returns: An XPC message with no parameters.
    /// - Throws: An error if cleaning fails or the container is not running.
    @Sendable
    public func clean(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.info("`clean` xpc handler")
        guard message.string(key: RuntimeKeys.id.rawValue) != nil else {
            throw ContainerizationError(
                .invalidArgument,
                message: "no id supplied for clean"
            )
        }

        guard self.state == .running else {
            throw ContainerizationError(
                .invalidState,
                message: "cannot clean: container is not running"
            )
        }

        guard !self.isCleaning else {
            throw ContainerizationError(
                .invalidState,
                message: "clean already in progress"
            )
        }

        self.isCleaning = true
        defer { self.isCleaning = false }

        try await self.performClean()

        return message.reply()
    }

    /// Internal helper that performs the filesystem trim operations on the root filesystem and
    /// any block-backed read-write mounts.
    @discardableResult
    private func performClean() async throws -> [String] {
        guard self.state == .running else {
            throw ContainerizationError(
                .invalidState,
                message: "cannot clean: container is not running"
            )
        }

        let ctr = try getContainer()

        var targets: [String] = []
        if !ctr.config.readOnly {
            targets.append("/")
        }
        for mount in ctr.config.mounts where mount.isBlock && !mount.options.readonly {
            targets.append(mount.destination)
        }

        var failed: [String] = []
        for path in targets {
            let clock = ContinuousClock()
            let start = clock.now
            do {
                try await ctr.container.filesystemOperation(operation: .trim, path: path)
                let elapsed = clock.now - start
                self.log.info(
                    "cleaned mount",
                    metadata: [
                        "path": "\(path)",
                        "elapsedSeconds": "\(elapsed.secondsWithMilliseconds)",
                    ]
                )
            } catch {
                let elapsed = clock.now - start
                self.log.error(
                    "failed to clean mount",
                    metadata: [
                        "path": "\(path)",
                        "elapsedSeconds": "\(elapsed.secondsWithMilliseconds)",
                        "error": "\(error)",
                    ]
                )
                failed.append("\(path) (\(error))")
            }
        }

        guard failed.isEmpty else {
            throw ContainerizationError(
                .internalError,
                message: "failed to clean mounts in \(ctr.container.id): \(failed.joined(separator: ", "))"
            )
        }

        return targets
    }

    private func performPeriodicClean() async {
        guard self.state == .running else {
            return
        }

        guard !self.isCleaning else {
            self.log.info("skipping periodic container clean: clean already in progress")
            return
        }

        self.isCleaning = true
        defer { self.isCleaning = false }

        self.log.info("running periodic container clean")
        let clock = ContinuousClock()
        let start = clock.now
        do {
            try await self.performClean()
            let duration = clock.now - start
            self.log.info(
                "periodic container clean completed",
                metadata: ["elapsedSeconds": "\(duration.secondsWithMilliseconds)"]
            )
        } catch {
            let duration = clock.now - start
            self.log.error(
                "periodic container clean failed",
                metadata: [
                    "elapsedSeconds": "\(duration.secondsWithMilliseconds)",
                    "error": "\(error)",
                ]
            )
        }
    }

    private func startPeriodicClean() {
        guard self.periodicCleanTask == nil, let cleanInterval = self.cleanInterval, cleanInterval > .zero else {
            return
        }

        self.periodicCleanTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: cleanInterval)
                } catch {
                    break
                }

                guard !Task.isCancelled else {
                    break
                }

                guard let self else {
                    break
                }

                await self.performPeriodicClean()
            }
        }
    }

    private func stopPeriodicClean() {
        self.periodicCleanTask?.cancel()
        self.periodicCleanTask = nil
    }

    // MARK: Idle memory reclaim

    /// The reclaim policy for a container with `labels`.
    static func memoryReclaimPolicy(labels: [String: String]) -> MemoryReclaimPolicy {
        var policy = MemoryReclaimPolicy()
        if let seconds = labels[ResourceLabelKeys.memoryReclaimSampleInterval].flatMap(Int.init), seconds > 0 {
            policy.sampleInterval = .seconds(seconds)
        }
        if let seconds = labels[ResourceLabelKeys.memoryReclaimIdleWindow].flatMap(Int.init), seconds >= 0 {
            policy.idleWindow = .seconds(seconds)
        }
        return policy
    }

    /// The device through which the pod's VM reports its free memory, if the container asked for it and it's available.
    private func makeFreePageReporting(_ config: ContainerConfiguration) -> VZFreePageReporting? {
        self.freePageReporting = nil
        guard config.memoryReclaim == .report else {
            return nil
        }
        do {
            try VZFreePageReporting.checkAvailability()
            self.freePageReporting = VZFreePageReporting(logger: self.log)
        } catch {
            self.log.warning("reclaiming memory only while the container is idle", metadata: ["reason": "\(error)"])
        }
        return self.freePageReporting
    }

    /// Starts sampling the VM for idle memory reclaim, if the container asked for it and owns the pod.
    private func startMemoryReclaim() {
        guard self.memoryReclaimTask == nil, let info = try? self.getContainer(), info.config.memoryReclaim != .off else {
            return
        }
        guard self.host == nil else {
            self.log.warning("memory reclaim follows the pod's owner: ignoring --memory-reclaim for a container that shares another's network")
            return
        }
        let policy = Self.memoryReclaimPolicy(labels: info.config.labels)
        self.memoryReclaimState = .init()
        self.log.info("starting idle memory reclaim", metadata: ["policy": "\(policy)"])
        self.memoryReclaimTask = Task { [weak self] in
            // Stops while the Mac sleeps, as the guest does.
            let start = SuspendingClock.now
            while !Task.isCancelled {
                guard let self else {
                    break
                }
                await self.reclaimMemory(policy: policy, start: start)
                try? await Task.sleep(for: policy.sampleInterval, clock: .suspending)
            }
        }
    }

    private func resetMemoryReclaimState() {
        self.memoryReclaimState = .init()
    }

    private func cancelMemoryReclaim() {
        self.memoryReclaimTask?.cancel()
        self.memoryReclaimTask = nil
    }

    /// Stops reclaim and gives the VM its memory back. The caller holds `lock`.
    private func stopMemoryReclaim() async {
        guard self.memoryReclaimTask != nil else {
            return
        }
        self.cancelMemoryReclaim()
        await self.restoreMemoryCeiling(reason: "reclaim stopped")
    }

    /// Gives the VM back what reclaim took, if anything.
    private func restoreMemoryCeiling(reason: String) async {
        guard let info = try? self.getContainer() else {
            return
        }
        do {
            let ceiling = self.memoryCeiling(info)
            let size = PodContainer.memoryTarget(forLimit: info.config.resources.memoryInBytes)
            guard let balloon = try await info.container.memoryBalloonTarget(), balloon > size - ceiling else {
                return
            }
            try await info.container.setMemoryTarget(ceiling)
            self.log.info(
                "memory reclaim changed the VM's memory target",
                metadata: ["from": "\(size - balloon)", "to": "\(ceiling)", "reason": "\(reason)"]
            )
        } catch {
            self.log.warning("failed to give the VM its memory back", metadata: ["error": "\(error)"])
        }
    }

    /// The most memory the VM may keep: its size, or less after setMemory.
    private func memoryCeiling(_ info: ContainerInfo) -> UInt64 {
        PodContainer.memoryTarget(forLimit: self.memoryLimit ?? info.config.resources.memoryInBytes)
    }

    /// Gives a shrunk VM its memory back ahead of new work, and starts over. The caller holds `lock`.
    private func restartMemoryReclaim(reason: String) async {
        guard self.memoryReclaimTask != nil else {
            return
        }
        self.resetMemoryReclaimState()
        await self.restoreMemoryCeiling(reason: reason)
    }

    /// Counts an exec session that is about to start, and gives a shrunk VM its memory back first.
    private func execSessionStarted() async {
        self.podExecSessions += 1
        await self.restartMemoryReclaim(reason: "exec session started")
    }

    /// `execSessionStarted` for a guest's exec, under the host's `lock` so it can't interleave with a reclaim step.
    private func guestExecSessionStarted() async {
        await self.lock.withLock { _ in
            await self.execSessionStarted()
        }
    }

    private func execSessionEnded() {
        self.podExecSessions = max(0, self.podExecSessions - 1)
    }

    /// Samples the VM and moves its balloon target as `policy` decides.
    private func reclaimMemory(policy: MemoryReclaimPolicy, start: SuspendingClock.Instant) async {
        guard self.vmRunsUnpaused, let info = try? self.getContainer() else {
            // Paused or stopping: start over when it runs again.
            self.memoryReclaimState = .init()
            return
        }
        // An exec session makes the VM busy whatever the sample says: don't wait for one.
        let sample = self.podExecSessions > 0 ? nil : await Self.sampleMemory(info.container, start: start, log: self.log)
        if let reporting = self.freePageReporting {
            guard reporting.statistics.stopReason == nil else {
                self.log.warning("the guest no longer reports free memory: stopping memory reclaim")
                self.cancelMemoryReclaim()
                return
            }
            await self.dropIdleFileCache(policy: policy, sample: sample, info: info)
            return
        }
        await self.lock.withLock { [self] _ in
            // setMemory may have run, or the VM stopped, while sampling.
            guard await self.vmRunsUnpaused, await self.memoryReclaimTask != nil else {
                await self.resetMemoryReclaimState()
                return
            }
            do {
                let size = PodContainer.memoryTarget(forLimit: info.config.resources.memoryInBytes)
                guard let balloon = try await info.container.memoryBalloonTarget() else {
                    self.log.warning("the VM has no memory balloon: stopping memory reclaim")
                    await self.cancelMemoryReclaim()
                    return
                }
                let memory = MemoryReclaimPolicy.Memory(size: size, ceiling: await self.memoryCeiling(info), target: size - min(size, balloon))
                let decision = await self.stepMemoryReclaim(policy: policy, sample: sample, memory: memory)
                guard case .set(let target, let reason) = decision else {
                    return
                }
                // setTargetVirtualMachineMemory rejects targets the VM can't take.
                try await info.container.setMemoryTarget(target)
                self.log.info(
                    "memory reclaim changed the VM's memory target",
                    metadata: ["from": "\(memory.target)", "to": "\(target)", "reason": "\(reason)"]
                )
            } catch {
                self.log.warning("memory reclaim failed to set the VM's memory target", metadata: ["error": "\(error)"])
            }
        }
    }

    /// Drops the file cache that an idle VM's containers haven't used lately. The guest then reports it as free.
    /// Slow, so without `lock`.
    private func dropIdleFileCache(policy: MemoryReclaimPolicy, sample: MemoryReclaimPolicy.Sample?, info: ContainerInfo) async {
        let size = PodContainer.memoryTarget(forLimit: info.config.resources.memoryInBytes)
        let drop = policy.cacheToDrop(&self.memoryReclaimState, sample: sample, execSessions: self.podExecSessions, size: size)
        for (id, bytes) in drop {
            guard self.podExecSessions == 0, self.vmRunsUnpaused, self.memoryReclaimTask != nil else {
                return
            }
            do {
                try await info.container.pod.reclaimContainerMemory(id, bytes: bytes)
                self.log.info("dropped idle file cache", metadata: ["container": "\(id)", "bytes": "\(bytes)"])
            } catch {
                // The guest dropped less than asked, or the container is gone. Wait for another idle window.
                self.memoryReclaimState.cacheToDrop?[id] = 0
                self.log.info("failed to drop all idle file cache", metadata: ["container": "\(id)", "bytes": "\(bytes)", "error": "\(error)"])
            }
        }
    }

    /// Whether the pod's VM runs and isn't paused.
    private var vmRunsUnpaused: Bool {
        self.podLive && self.state != .paused
    }

    private func stepMemoryReclaim(policy: MemoryReclaimPolicy, sample: MemoryReclaimPolicy.Sample?, memory: MemoryReclaimPolicy.Memory) -> MemoryReclaimPolicy.Decision {
        policy.step(&self.memoryReclaimState, sample: sample, execSessions: self.podExecSessions, memory: memory)
    }

    /// The pod's CPU and memory, summed over its containers. `nil` if the guest doesn't answer or
    /// leaves something out.
    private static func sampleMemory(_ container: PodContainer, start: SuspendingClock.Instant, log: Logger) async -> MemoryReclaimPolicy.Sample? {
        let stats: [ContainerStatistics]
        do {
            // No IDs: the guest reports the containers it runs, leaving out stopped ones the pod still lists.
            stats = try await container.pod.statistics(containerIDs: [], categories: [.cpu, .memory, .memoryBalloon])
        } catch {
            log.debug("memory reclaim sample failed", metadata: ["error": "\(error)"])
            return nil
        }
        // The balloon belongs to the VM, so every container reports the same one.
        guard let balloon = stats.first?.memoryBalloon, let available = balloon.memAvailableBytes else {
            return nil
        }
        var sample = MemoryReclaimPolicy.Sample(
            time: SuspendingClock.now - start, containers: [:], anonBytes: 0, memAvailableBytes: available, balloonBytes: balloon.sizeBytes ?? 0)
        for stat in stats {
            guard let cpu = stat.cpu, let memory = stat.memory else {
                return nil
            }
            sample.containers[stat.id] = .init(
                cpuUsageUsec: cpu.usageUsec, refaults: memory.workingsetRefaultAnon + memory.workingsetRefaultFile,
                inactiveFileBytes: memory.inactiveFile)
            sample.anonBytes += memory.anon
        }
        return sample
    }

    /// Dial a vsock port on the virtual machine.
    ///
    /// - Parameters:
    ///   - message: An XPC message with the following parameters:
    ///     - port: The port number.
    ///
    /// - Returns: An XPC message with the following parameters:
    ///   - fd: The file descriptor for the vsock.
    @Sendable
    public func dial(_ message: XPCMessage) async throws -> XPCMessage {
        self.log.debug("enter", metadata: ["func": "\(#function)"])
        defer { self.log.debug("exit", metadata: ["func": "\(#function)"]) }

        switch self.state {
        case .running, .booted:
            let port = message.uint64(key: RuntimeKeys.port.rawValue)
            guard port > 0 else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "no vsock port supplied for dial"
                )
            }

            let ctr = try getContainer()
            let fh = try await ctr.container.dialVsock(port: UInt32(port))

            let reply = message.reply()
            reply.set(key: RuntimeKeys.fd.rawValue, value: fh)
            try? fh.close()
            return reply
        default:
            throw ContainerizationError(
                .invalidState,
                message: "cannot dial: container is not running"
            )
        }
    }

    private func startInitProcess(lock: AsyncLock.Context) async throws {
        let info = try self.getContainer()
        let container = info.container
        let id = container.id

        guard self.state == .booted else {
            throw ContainerizationError(
                .invalidState,
                message: "container expected to be in booted state, got: \(self.state)"
            )
        }

        do {
            let io = info.io

            try await container.start()
            let waitFunc: ExitMonitor.WaitHandler = {
                let code = try await container.wait()
                if let out = io.out {
                    try out.close()
                }
                if let err = io.err {
                    try err.close()
                }
                return code
            }
            try await self.monitor.track(id: id, waitingOn: waitFunc)
        } catch {
            try? await self.cleanUpContainer(containerInfo: info)
            self.setState(.stopped)
            throw error
        }
    }

    private func startExecProcess(processId id: String, lock: AsyncLock.Context) async throws {
        let container = try self.getContainer().container
        guard let processInfo = self.processes[id] else {
            throw ContainerizationError(.notFound, message: "process with id \(id)")
        }

        let containerInfo = try self.getContainer()
        let czConfig = try self.configureProcessConfig(
            config: processInfo.config,
            stdio: processInfo.io,
            containerConfig: containerInfo.config,
        )

        let process = try await container.exec(id, configuration: czConfig)
        try self.setUnderlyingProcess(id, process)

        // Count the session, which gives a shrunk VM its memory back, before it starts. Tracking
        // can call onExit, which uncounts it, at once.
        if let host = self.host {
            await host.guestExecSessionStarted()
        } else {
            await self.execSessionStarted()
        }
        do {
            try await process.start()
        } catch {
            await (self.host ?? self).execSessionEnded()
            throw error
        }

        let waitFunc: ExitMonitor.WaitHandler = {
            let code = try await process.wait()
            if let out = processInfo.io[1] {
                try self.closeHandle(out.fileDescriptor)
            }
            if let err = processInfo.io[2] {
                try self.closeHandle(err.fileDescriptor)
            }
            return code
        }
        do {
            try await self.monitor.track(id: id, waitingOn: waitFunc)
        } catch {
            await (self.host ?? self).execSessionEnded()
            throw error
        }
    }

    private func startSocketForwarders(attachment: Attachment, publishedPorts: [PublishPort]) async throws {
        guard !publishedPorts.isEmpty else {
            return
        }
        LocalNetworkPrivacy.triggerLocalNetworkPrivacyAlert()

        var forwarders: [SocketForwarderResult] = []
        guard !publishedPorts.hasOverlaps() else {
            throw ContainerizationError(.invalidArgument, message: "host ports for different publish port specs may not overlap")
        }

        try await withThrowingTaskGroup(of: SocketForwarderResult.self) { group in
            for publishedPort in publishedPorts {
                for index in 0..<publishedPort.count {
                    let proxyAddress = try SocketAddress(ipAddress: publishedPort.hostAddress.description, port: Int(publishedPort.hostPort + index))
                    let containerIPAddress: String
                    switch publishedPort.hostAddress {
                    case .v4(_):
                        containerIPAddress = attachment.ipv4Address.address.description
                    case .v6(_):
                        guard let ipv6Address = attachment.ipv6Address else {
                            throw ContainerizationError(.invalidState, message: "cannot configure IPv6 port forwarding for container with unknown IPv6 address")
                        }
                        containerIPAddress = ipv6Address.address.description
                    }
                    let serverAddress = try SocketAddress(ipAddress: containerIPAddress, port: Int(publishedPort.containerPort + index))
                    log.info(
                        "creating forwarder for",
                        metadata: [
                            "proxy": "\(proxyAddress)",
                            "server": "\(serverAddress)",
                            "protocol": "\(publishedPort.proto)",
                        ])
                    group.addTask {
                        let forwarder: SocketForwarder
                        switch publishedPort.proto {
                        case .tcp:
                            forwarder = try TCPForwarder(
                                proxyAddress: proxyAddress,
                                serverAddress: serverAddress,
                                eventLoopGroup: self.eventLoopGroup,
                                log: self.log
                            )
                        case .udp:
                            forwarder = try UDPForwarder(
                                proxyAddress: proxyAddress,
                                serverAddress: serverAddress,
                                eventLoopGroup: self.eventLoopGroup,
                                log: self.log
                            )
                        }
                        do {
                            return try await forwarder.run().get()
                        } catch let error as IOError where error.errnoCode == EACCES {
                            if let port = proxyAddress.port, port < 1024 {
                                throw ContainerizationError(
                                    .invalidArgument,
                                    message: "Permission denied while binding to host port \(port). Binding to ports below 1024 requires root privileges."
                                )
                            }
                            throw error
                        }
                    }
                }
            }
            for try await result in group {
                forwarders.append(result)
            }
        }

        self.socketForwarders = forwarders
    }

    private func stopSocketForwarders() async {
        log.info("closing forwarders")
        for forwarder in self.socketForwarders {
            forwarder.close()
            try? await forwarder.wait()
        }
        self.socketForwarders = []
        log.info("closed forwarders")
    }

    /// Registers the exit handler of this service's container for its current run.
    private func registerExitHandler(id: String) async throws {
        let run = self.run
        try await self.monitor.registerProcess(id: id) { [self] id, exitStatus in
            try await self.onContainerExit(id: id, exitStatus: exitStatus, run: run)
        }
    }

    private func onContainerExit(id: String, exitStatus: ExitStatus, run: Int) async throws {
        self.log.info("init process exited", metadata: ["status": "\(exitStatus)"])

        try await self.lock.withLock { [self] _ in
            // An earlier run's exit, handled late, must not stop the container started since.
            guard await self.run == run else {
                return
            }
            let ctrInfo = try await getContainer()

            switch await self.state {
            case .stopped, .stopping:
                return
            default:
                break
            }

            do {
                try await cleanUpContainer(containerInfo: ctrInfo, exitStatus: exitStatus)
            } catch {
                self.log.error("failed to clean up container", metadata: ["error": "\(error)"])
            }
            await setState(.stopped)
        }
    }

    private static func hostname(for config: ContainerConfiguration) -> String {
        let hostnameSource = config.networks.first?.options.hostname ?? config.id
        return hostnameSource.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { String($0) } ?? config.id
    }

    private static func configureContainer(
        czConfig: inout LinuxPod.ContainerConfiguration,
        config: ContainerConfiguration,
        dynamicEnv: [String: String] = [:],
        log: Logger? = nil,
    ) throws {
        czConfig.cpus = config.resources.cpus
        czConfig.memoryInBytes = config.resources.memoryInBytes
        // Overcommit memory and allow more memory mappings than the kernel default
        // so workloads inside swap-less guest VMs hit limits less easily.
        var sysctls = config.sysctls
        sysctls["vm.overcommit_memory"] = "1"
        sysctls["vm.max_map_count"] = "262144"
        czConfig.sysctl = sysctls
        czConfig.useInit = config.useInit

        // nil leaves LinuxContainer's own default set in place.
        if let maskedPaths = config.maskedPaths {
            czConfig.maskedPaths = maskedPaths
        }
        if let readonlyPaths = config.readonlyPaths {
            czConfig.readonlyPaths = readonlyPaths
        }

        if let shmSize = config.shmSize {
            for i in czConfig.mounts.indices {
                if czConfig.mounts[i].destination == "/dev/shm" {
                    czConfig.mounts[i].options.removeAll { $0.hasPrefix("size=") }
                    czConfig.mounts[i].options.append("size=\(shmSize)")
                }
            }
        }

        for mount in config.mounts {
            if try mount.isSocket() {
                let attrs = try? FileManager.default.attributesOfItem(atPath: mount.source)
                let permissions = (attrs?[.posixPermissions] as? NSNumber)
                    .map { FilePermissions(rawValue: mode_t($0.intValue)) }
                let socket = UnixSocketConfiguration(
                    source: URL(filePath: mount.source),
                    destination: URL(filePath: mount.destination),
                    permissions: permissions,
                    direction: .into,
                )
                czConfig.sockets.append(socket)
            } else {
                czConfig.mounts.append(mount.asMount)
            }
        }

        for publishedSocket in config.publishedSockets {
            // UnixSocketConfiguration (Containerization) takes URL; convert from FilePath at the boundary.
            let socketConfig = UnixSocketConfiguration(
                source: URL(filePath: publishedSocket.containerPath.string),
                destination: URL(filePath: publishedSocket.hostPath.string),
                permissions: publishedSocket.permissions,
                direction: .outOf
            )
            czConfig.sockets.append(socketConfig)
        }

        if let socketUrl = Self.sshAuthSocketHostUrl(config: config, dynamicEnv: dynamicEnv, log: log) {
            let socketPath = socketUrl.path(percentEncoded: false)
            let attrs = try? FileManager.default.attributesOfItem(atPath: socketPath)
            let permissions = (attrs?[.posixPermissions] as? NSNumber)
                .map { FilePermissions(rawValue: mode_t($0.intValue)) }
            let socketConfig = UnixSocketConfiguration(
                source: socketUrl,
                destination: URL(fileURLWithPath: Self.sshAuthSocketGuestPath),
                permissions: permissions,
                direction: .into,
            )
            czConfig.sockets.append(socketConfig)
        }

        if let dns = config.dns {
            czConfig.dns = DNS(
                nameservers: dns.nameservers, domain: dns.domain,
                searchDomains: dns.searchDomains, options: dns.options)
        }

        try Self.configureInitialProcess(czConfig: &czConfig, config: config)
    }

    /// The pod a container joining with `--network container:<id>` is added to, and the network
    /// it shares.
    struct PodContext: Sendable {
        let pod: LinuxPod
        let attachments: [Attachment]
        let dns: ContainerConfiguration.DNSConfiguration?
    }

    func podContext() throws -> PodContext {
        switch self.state {
        case .booted, .running:
            break
        default:
            throw ContainerizationError(.invalidState, message: "container must be running to share its network, got: \(self.state)")
        }
        let info = try self.getContainer()
        return PodContext(pod: info.container.pod, attachments: info.attachments, dns: info.config.dns)
    }

    /// Adds a guest container to this service's pod, holding `lock` so the pod can't stop meanwhile.
    func addGuest(
        _ id: String,
        rootfs: Containerization.Mount,
        configuration: @escaping @Sendable (inout LinuxPod.ContainerConfiguration) throws -> Void
    ) async throws {
        try await self.lock.withLock { [self] _ in
            try await Self.addAgain(id, to: try await self.podContext().pod, rootfs: rootfs, configuration: configuration)
            await self.guestAdded(id)
            await self.restartMemoryReclaim(reason: "container \(id) joins")
        }
    }

    /// Adds container `id` to `pod`, first removing the one an earlier run left there stopped.
    private static func addAgain(
        _ id: String,
        to pod: LinuxPod,
        rootfs: Containerization.Mount,
        configuration: @escaping @Sendable (inout LinuxPod.ContainerConfiguration) throws -> Void
    ) async throws {
        do {
            try await pod.removeContainer(id)
        } catch let error as ContainerizationError where error.code == .notFound {
            // Not in the pod.
        }
        try await pod.addContainer(id, rootfs: rootfs, configuration: configuration)
    }

    /// Drops what the container's earlier run left, before it starts again in this service.
    private func startNewRun(id: String) async {
        self.processes = [:]
        self.waiters[id] = nil
        self.memoryLimit = nil
        self.run += 1
        await self.monitor.stopTracking(id: id)
    }

    /// Adds this service's container to its pod again: its VM kept running the containers sharing its
    /// network since it stopped. Its network and published ports are those it had. The caller holds `lock`.
    private func rejoinPod(message: XPCMessage) async throws {
        guard let previous = self.container else {
            throw ContainerizationError(.invalidState, message: "the container never ran in its VM")
        }
        let bundle = ContainerResource.Bundle(path: self.root)
        try bundle.createLogFile()
        var config = try bundle.configuration
        config.id = try message.id()
        // The nameservers bootstrap picked from the network the VM still has.
        config.dns = previous.config.dns

        await self.startNewRun(id: config.id)

        let pod = previous.container.pod
        try await self.joinPod(
            pod, attachments: previous.attachments, bundle: bundle, config: config, dynamicEnv: try message.dynamicEnv(), message: message
        ) { id, rootfs, configuration in
            try await Self.addAgain(id, to: pod, rootfs: rootfs, configuration: configuration)
        } whenAdded: {
            if let attachment = previous.attachments.first {
                try await self.startSocketForwarders(attachment: attachment, publishedPorts: config.publishedPorts)
            }
            // Even without reclaim: the new run drops the limit a memory update set.
            await self.resetMemoryReclaimState()
            await self.restoreMemoryCeiling(reason: "container restarted")
        }
    }

    /// `memberStopped` for a guest, under the host's `lock`.
    func guestStopped(_ id: String) async {
        await self.lock.withLock { [self] _ in
            await self.memberStopped(id)
        }
    }

    /// Records that container `id` of this service's pod stopped, and stops the VM once the owner and
    /// every guest have. The caller holds `lock`.
    private func memberStopped(_ id: String) async {
        self.activeGuests.remove(id)
        guard id == self.container?.container.id || self.isFinished else {
            return
        }
        guard self.activeGuests.isEmpty else {
            self.log.info("keeping the VM for the containers sharing its network", metadata: ["guests": "\(self.activeGuests.sorted())"])
            return
        }
        await self.stopPod()
    }

    private func guestAdded(_ id: String) {
        self.activeGuests.insert(id)
    }

    private func setPodLive(_ live: Bool) {
        self.podLive = live
    }

    /// Adds this service's container to the host container's pod. Its network, hostname and hosts
    /// file are the pod's.
    private func bootstrapGuest(
        host: RuntimeService,
        bundle: ContainerResource.Bundle,
        config: ContainerConfiguration,
        dynamicEnv: [String: String],
        message: XPCMessage
    ) async throws {
        let context = try await host.podContext()
        var config = config
        if let dns = config.dns, dns.nameservers.isEmpty {
            config.dns = ContainerConfiguration.DNSConfiguration(
                nameservers: context.dns?.nameservers ?? self.getDefaultNameservers(from: context.attachments),
                domain: dns.domain,
                searchDomains: dns.searchDomains,
                options: dns.options
            )
        }
        try await self.joinPod(
            context.pod, attachments: context.attachments, bundle: bundle, config: config, dynamicEnv: dynamicEnv, message: message
        ) { id, rootfs, configuration in
            try await host.addGuest(id, rootfs: rootfs, configuration: configuration)
        }
    }

    /// Boots this service's container in the running `pod`, on its network `attachments`. `add` adds the
    /// container to the pod; `whenAdded` runs before it counts as booted.
    private func joinPod(
        _ pod: LinuxPod,
        attachments: [Attachment],
        bundle: ContainerResource.Bundle,
        config: ContainerConfiguration,
        dynamicEnv: [String: String],
        message: XPCMessage,
        add: (String, Containerization.Mount, @escaping @Sendable (inout LinuxPod.ContainerConfiguration) throws -> Void) async throws -> Void,
        whenAdded: () async throws -> Void = {}
    ) async throws {
        let (stdin, stdout, stderr) = try Self.initProcessIO(message: message, bundle: bundle, config: config)

        let id = config.id
        do {
            try await add(id, try bundle.containerRootfs.asMount) { [config, log = self.log] czConfig in
                try Self.configureContainer(czConfig: &czConfig, config: config, dynamicEnv: dynamicEnv, log: log)
                czConfig.process.stdout = stdout
                czConfig.process.stderr = stderr
                czConfig.process.stdin = stdin
            }
        } catch {
            try? stdin?.close()
            try? stdout.close()
            try? stderr?.close()
            throw error
        }

        let ctrInfo = ContainerInfo(
            container: PodContainer(pod: pod, id: id),
            config: config,
            attachments: attachments,
            bundle: bundle,
            io: (in: stdin, out: stdout, err: stderr)
        )
        self.setContainer(ctrInfo)
        do {
            try self.initializeWaiters(for: id)
            try await self.registerExitHandler(id: id)
            try await whenAdded()
            self.setState(.booted)
        } catch {
            try? await self.cleanUpContainer(containerInfo: ctrInfo)
            self.setState(.stopped)
            throw error
        }
    }

    /// The init process's stdio: the client's handles, with stdout and stderr also written to the container log.
    private static func initProcessIO(
        message: XPCMessage,
        bundle: ContainerResource.Bundle,
        config: ContainerConfiguration
    ) throws -> (in: FileHandle?, out: MultiWriter, err: MultiWriter?) {
        let stdio = message.stdio()
        let containerLog = try FileHandle(forWritingTo: bundle.containerLog)
        let stdout = MultiWriter(handles: [stdio[1], containerLog].compactMap { $0 })
        var stderr: MultiWriter? = nil
        if !config.initProcess.terminal {
            stderr = MultiWriter(handles: [stdio[2], containerLog].compactMap { $0 })
        }
        return (stdio[0] ?? nil, stdout, stderr)
    }

    private nonisolated func getDefaultNameservers(from attachments: [Attachment]) -> [String] {
        for attachment in attachments {
            return [attachment.ipv4Gateway.description]
        }
        return []
    }

    private static func configureInitialProcess(
        czConfig: inout LinuxPod.ContainerConfiguration,
        config: ContainerConfiguration,
    ) throws {
        let process = config.initProcess

        czConfig.process.arguments = [process.executable] + process.arguments
        czConfig.process.environmentVariables = process.environment

        if config.ssh {
            if !czConfig.process.environmentVariables.contains(where: { $0.starts(with: "\(Self.sshAuthSocketEnvVar)=") }) {
                czConfig.process.environmentVariables.append("\(Self.sshAuthSocketEnvVar)=\(Self.sshAuthSocketGuestPath)")
            }
        }

        czConfig.process.terminal = process.terminal
        czConfig.process.workingDirectory = process.workingDirectory
        try czConfig.process.rlimits = process.rlimits.map {
            LinuxRLimit(
                kind: try LinuxRLimit.Kind($0.limit),
                hard: $0.hard,
                soft: $0.soft
            )
        }
        czConfig.process.capabilities = try Self.effectiveCapabilities(
            capAdd: config.capAdd,
            capDrop: config.capDrop
        )
        switch process.user {
        case .raw(let name):
            czConfig.process.user = .init(
                uid: 0,
                gid: 0,
                umask: nil,
                additionalGids: process.supplementalGroups,
                username: name
            )
        case .id(let uid, let gid):
            czConfig.process.user = .init(
                uid: uid,
                gid: gid,
                umask: nil,
                additionalGids: process.supplementalGroups,
                username: ""
            )
        }
    }

    private nonisolated func configureProcessConfig(config: ProcessConfiguration, stdio: [FileHandle?], containerConfig: ContainerConfiguration)
        throws -> LinuxProcessConfiguration
    {
        var proc = LinuxProcessConfiguration()
        proc.stdin = stdio[0]
        proc.stdout = stdio[1]
        proc.stderr = stdio[2]

        proc.arguments = [config.executable] + config.arguments
        proc.environmentVariables = config.environment

        if containerConfig.ssh {
            if !proc.environmentVariables.contains(where: { $0.starts(with: "\(Self.sshAuthSocketEnvVar)=") }) {
                proc.environmentVariables.append("\(Self.sshAuthSocketEnvVar)=\(Self.sshAuthSocketGuestPath)")
            }
        }

        proc.terminal = config.terminal
        proc.workingDirectory = config.workingDirectory
        try proc.rlimits = config.rlimits.map {
            LinuxRLimit(
                kind: try LinuxRLimit.Kind($0.limit),
                hard: $0.hard,
                soft: $0.soft
            )
        }
        proc.capabilities = try Self.effectiveCapabilities(
            capAdd: containerConfig.capAdd,
            capDrop: containerConfig.capDrop
        )
        switch config.user {
        case .raw(let name):
            proc.user = .init(
                uid: 0,
                gid: 0,
                umask: nil,
                additionalGids: config.supplementalGroups,
                username: name
            )
        case .id(let uid, let gid):
            proc.user = .init(
                uid: uid,
                gid: gid,
                umask: nil,
                additionalGids: config.supplementalGroups,
                username: ""
            )
        }

        return proc
    }

    /// Compute effective Linux capabilities from the OCI default set, capAdd, and capDrop.
    /// Steps are processed in order, so later steps override earlier ones:
    /// 1. If "ALL" in capDrop, start empty; otherwise start from OCI defaults.
    /// 2. If "ALL" in capAdd, replace with all caps (overriding step 1); otherwise add individual caps.
    /// 3. Remove individual capDrop entries (skipping "ALL" sentinel).
    private static func effectiveCapabilities(capAdd: [String], capDrop: [String]) throws -> Containerization.LinuxCapabilities {
        // Step 1: Determine base set
        var caps: Set<CapabilityName>
        if capDrop.contains("ALL") {
            caps = []
        } else {
            caps = Set(Containerization.LinuxCapabilities.defaultOCICapabilities.effective)
        }

        // Step 2: Process adds
        if capAdd.contains("ALL") {
            caps = Set(CapabilityName.allCases)
        } else {
            for name in capAdd {
                caps.insert(try CapabilityName(rawValue: name))
            }
        }

        // Step 3: Remove individual drops (skip "ALL" sentinel)
        for name in capDrop where name != "ALL" {
            caps.remove(try CapabilityName(rawValue: name))
        }

        return Containerization.LinuxCapabilities(capabilities: Array(caps))
    }

    private nonisolated func closeHandle(_ handle: Int32) throws {
        guard close(handle) == 0 else {
            guard let errCode = POSIXErrorCode(rawValue: errno) else {
                fatalError("failed to convert errno to POSIXErrorCode")
            }
            throw POSIXError(errCode)
        }
    }

    private func getContainer() throws -> ContainerInfo {
        guard let container else {
            throw ContainerizationError(
                .invalidState,
                message: "no container found"
            )
        }
        return container
    }

    /// Returns the exit status, and the error stopping the container failed with, if it did.
    private func gracefulStopContainer(_ lc: PodContainer, signal: Signal, timeout: Duration) async -> (ExitStatus, (any Error)?) {
        // Try and gracefully shut down the process. Even if this succeeds we need to power off
        // the vm, but we should try this first always.
        var code = ExitStatus(exitCode: 255)
        do {
            code = try await withThrowingTaskGroup(of: ExitStatus.self) { group in
                group.addTask {
                    try await lc.wait()
                }
                group.addTask {
                    try await lc.kill(signal)
                    try await Task.sleep(for: timeout)
                    try await lc.kill(.kill)

                    return ExitStatus(exitCode: 137)
                }
                guard let code = try await group.next() else {
                    throw ContainerizationError(
                        .internalError,
                        message: "failed to get exit code from gracefully stopping container"
                    )
                }
                group.cancelAll()

                return code
            }
        } catch {
            self.log.error("graceful stop failed; killing the container", metadata: ["error": "\(error)"])
        }

        do {
            try await lc.stop()
        } catch {
            self.log.error("failed to stop container", metadata: ["error": "\(error)"])
            return (code, error)
        }

        return (code, nil)
    }

    /// Whether the VM keeps running other containers of the pod once container `id` stops.
    func vmOutlives(_ id: String) -> Bool {
        let owner = self.container?.container.id
        return !self.activeGuests.subtracting([id]).isEmpty || (id != owner && !self.isFinished)
    }

    /// Stops the pod's VM with every container in it, and releases its network addresses. The caller holds `lock`.
    private func stopPod() async {
        await self.stopMemoryReclaim()
        if let info = self.container {
            do {
                try await info.container.pod.stop()
            } catch {
                self.log.error("failed to stop the VM", metadata: ["error": "\(error)"])
            }
        }
        self.podLive = false

        for session in networkSessions { session.close() }
        networkSessions = []
    }

    private func cleanUpContainer(containerInfo: ContainerInfo, exitStatus: ExitStatus? = nil) async throws {
        self.stopPeriodicClean()
        let container = containerInfo.container
        let id = container.id

        // An owner whose bootstrap failed before the VM existed has nothing to stop but its network.
        if self.host != nil || self.podLive {
            do {
                try await container.stop()
            } catch {
                self.log.error("failed to stop container during cleanup", metadata: ["error": "\(error)"])
            }
        }
        if self.host == nil {
            // The published ports are the owner's; containers sharing its network can't publish their own.
            await self.stopSocketForwarders()
        }
        // Before the waiters are released: the API server deregisters the helper once it sees the last member stopped.
        if let host = self.host {
            await host.guestStopped(id)
        } else {
            await self.memberStopped(id)
        }

        let status = exitStatus ?? ExitStatus(exitCode: 255)
        self.releaseWaiters(for: id, status: status)
    }
}

extension XPCMessage {
    fileprivate func signal() throws -> String {
        guard let signal = self.string(key: RuntimeKeys.signal.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "missing signal in xpc message")
        }
        return signal
    }

    fileprivate func stopOptions() throws -> ContainerStopOptions {
        guard let data = self.dataNoCopy(key: RuntimeKeys.stopOptions.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "empty StopOptions")
        }
        return try JSONDecoder().decode(ContainerStopOptions.self, from: data)
    }

    fileprivate func setState(_ state: SandboxSnapshot) throws {
        let data = try JSONEncoder().encode(state)
        self.set(key: RuntimeKeys.snapshot.rawValue, value: data)
    }

    fileprivate func stdio() -> [FileHandle?] {
        var handles = [FileHandle?](repeating: nil, count: 3)
        if let stdin = self.fileHandle(key: RuntimeKeys.stdin.rawValue) {
            handles[0] = stdin
        }
        if let stdout = self.fileHandle(key: RuntimeKeys.stdout.rawValue) {
            handles[1] = stdout
        }
        if let stderr = self.fileHandle(key: RuntimeKeys.stderr.rawValue) {
            handles[2] = stderr
        }
        return handles
    }

    fileprivate func setFileHandle(_ handle: FileHandle) {
        self.set(key: RuntimeKeys.fd.rawValue, value: handle)
    }

    fileprivate func processConfig() throws -> ProcessConfiguration {
        guard let data = self.dataNoCopy(key: RuntimeKeys.processConfig.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "empty process configuration")
        }
        return try JSONDecoder().decode(ProcessConfiguration.self, from: data)
    }

    fileprivate func dynamicEnv() throws -> [String: String] {
        let data = self.dataNoCopy(key: RuntimeKeys.dynamicEnv.rawValue)
        let dynamicEnv = try data.map { try JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        return dynamicEnv
    }

}

extension ContainerResource.Bundle {
    func createLogFile() throws {
        // Create the log file we'll write stdio to.
        // O_TRUNC resolves a log delay issue on restarted containers by force-updating internal state
        let fd = Darwin.open(self.containerLog.path, O_CREAT | O_RDONLY | O_TRUNC, 0o644)
        guard fd > 0 else {
            throw POSIXError(.init(rawValue: errno)!)
        }
        close(fd)
    }
}

extension Filesystem {
    var asMount: Containerization.Mount {
        switch self.type {
        case .tmpfs:
            return .any(
                type: "tmpfs",
                source: self.source,
                destination: self.destination,
                options: self.options
            )
        case .virtiofs:
            return .share(
                source: self.source,
                destination: self.destination,
                options: self.options
            )
        case .block(let format, let cacheMode, let syncMode):
            return .block(
                format: format,
                source: self.source,
                destination: self.destination,
                options: self.options,
                runtimeOptions: [
                    "\(Filesystem.CacheMode.vzRuntimeOptionKey)=\(cacheMode.asVZRuntimeOption)",
                    "\(Filesystem.SyncMode.vzRuntimeOptionKey)=\(syncMode.asVZRuntimeOption)",
                ],
            )
        case .volume(_, let format, let cacheMode, let syncMode):
            return .block(
                format: format,
                source: self.source,
                destination: self.destination,
                options: self.options,
                runtimeOptions: [
                    "\(Filesystem.CacheMode.vzRuntimeOptionKey)=\(cacheMode.asVZRuntimeOption)",
                    "\(Filesystem.SyncMode.vzRuntimeOptionKey)=\(syncMode.asVZRuntimeOption)",
                ],
            )
        }
    }

    func isSocket() throws -> Bool {
        if !self.isVirtiofs {
            return false
        }
        let info = try File.info(self.source)
        return info.isSocket
    }
}

extension Filesystem.CacheMode {
    static let vzRuntimeOptionKey = "vzDiskImageCachingMode"

    var asVZRuntimeOption: String {
        switch self {
        case .on: "cached"
        case .off: "uncached"
        case .auto: "automatic"
        }
    }
}

extension Filesystem.SyncMode {
    static let vzRuntimeOptionKey = "vzDiskImageSynchronizationMode"

    var asVZRuntimeOption: String {
        switch self {
        case .full: "full"
        case .fsync: "fsync"
        case .nosync: "none"
        }
    }
}

struct MultiWriter: Writer {
    let handles: [FileHandle]

    init(handles: [FileHandle]) {
        self.handles = handles
    }

    func close() throws {
        for handle in handles {
            try handle.close()
        }
    }

    /// Writes to every handle, so that the container's log goes on when its client is gone.
    func write(_ data: Data) throws {
        var failure: (any Error)?
        for handle in handles {
            do {
                try handle.write(contentsOf: data)
            } catch {
                failure = failure ?? error
            }
        }
        if let failure {
            throw failure
        }
    }
}

extension FileHandle: @retroactive ReaderStream, @retroactive Writer {
    public func write(_ data: Data) throws {
        try self.write(contentsOf: data)
    }

    public func stream() -> AsyncStream<Data> {
        .init { cont in
            self.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    self.readabilityHandler = nil
                    cont.finish()
                    return
                }
                cont.yield(data)
            }
        }
    }
}

// MARK: State handler and bundle creation helpers

extension RuntimeService {
    private func initializeWaiters(for id: String) throws {
        guard waiters[id] == nil else {
            throw ContainerizationError(.invalidState, message: "waiter for \(id) already initialized")
        }
        waiters[id] = ExitWaiter()
    }

    private func waitForExit(id: String, cont: CheckedContinuation<ExitStatus, Never>) {
        guard let waiter = waiters[id] else {
            // No waiter was initialized at all, resume immediately
            cont.resume(returning: ExitStatus(exitCode: -1))
            return
        }

        waiter.wait(cont)
    }

    private func releaseWaiters(for id: String, status: ExitStatus) {
        waiters[id]?.doExit(exitStatus: status)
    }

    private func setUnderlyingProcess(_ id: String, _ process: LinuxProcess) throws {
        guard var info = self.processes[id] else {
            throw ContainerizationError(.invalidState, message: "process \(id) not found")
        }
        info.process = process
        self.processes[id] = info
    }

    private func setProcessState(id: String, state: State) throws {
        guard var info = self.processes[id] else {
            throw ContainerizationError(.invalidState, message: "process \(id) not found")
        }
        info.state = state
        self.processes[id] = info
    }

    private func setContainer(_ info: ContainerInfo) {
        self.container = info
    }

    private func setNetworkSessions(_ sessions: [XPCClientSession]) {
        self.networkSessions = sessions
    }

    private func addNewProcess(_ id: String, _ config: ProcessConfiguration, _ io: [FileHandle?]) throws {
        guard self.processes[id] == nil else {
            throw ContainerizationError(.invalidArgument, message: "process \(id) already exists")
        }
        self.processes[id] = ProcessInfo(config: config, process: nil, state: .created, io: io)
    }

    private struct ProcessInfo {
        let config: ProcessConfiguration
        var process: LinuxProcess?
        var state: State
        let io: [FileHandle?]
    }

    private struct ContainerInfo {
        let container: PodContainer
        let config: ContainerConfiguration
        let attachments: [Attachment]
        let bundle: ContainerResource.Bundle
        let io: (in: FileHandle?, out: MultiWriter?, err: MultiWriter?)
    }

    /// States the underlying sandbox can be in.
    public enum State: Sendable, Equatable {
        /// Sandbox is created. This should be what the service starts the sandbox in.
        case created
        /// Bootstrap will transition a .created state to .booted.
        case booted
        /// startProcess on the init process will transition .booted to .running.
        case running
        /// pause() moves .running to .paused; resume(), kill() and stop() move it back.
        case paused
        /// At the beginning of stop() .running or .paused will be transitioned to .stopping.
        case stopping
        /// Once a stop is successful, .stopping will transition to .stopped.
        case stopped
        /// .shuttingDown will be the last state the runtime service will ever be in. Shortly
        /// afterwards the process will exit.
        case shuttingDown
    }

    private func setStarted() {
        self.startedDate = Date()
        self.setState(.running)
    }

    func setState(_ new: State) {
        self.state = new
    }

    /// Check if a bundle exists at the given path
    private func bundleExists(at path: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return false
        }

        let bundle = ContainerResource.Bundle(path: path)
        do {
            _ = try bundle.configuration
            return true
        } catch {
            return false
        }
    }

    /// Create bundle from RuntimeConfiguration
    private func createBundle() throws {
        do {
            let runtimeConfig = try RuntimeConfiguration.readRuntimeConfiguration(from: self.root)
            _ = try ContainerResource.Bundle.create(
                path: runtimeConfig.path,
                initialFilesystem: runtimeConfig.initialFilesystem,
                kernel: runtimeConfig.kernel,
                containerConfiguration: runtimeConfig.containerConfiguration,
                containerRootFilesystem: runtimeConfig.containerRootFilesystem,
                options: runtimeConfig.options
            )
            self.log.info("created bundle", metadata: ["configPath": "\(runtimeConfig.path)"])
        } catch {
            self.log.error("failed to create bundle", metadata: ["error": "\(error)"])
            throw error
        }
    }
}

extension Duration {
    /// Seconds as a string with millisecond resolution, e.g. "12.345".
    fileprivate var secondsWithMilliseconds: String {
        let (seconds, attoseconds) = self.components
        let ms = seconds * 1000 + attoseconds / 1_000_000_000_000_000
        return String(format: "%d.%03d", ms / 1000, ms % 1000)
    }
}
