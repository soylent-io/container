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

import CAuditToken
import ContainerNetworkServer
import ContainerOS
import ContainerResource
import ContainerXPC
import ContainerizationError
import ContainerizationExtras
import Foundation
import Logging
import Synchronization
import XPC
import vmnet

/// Creates a vmnet network with reservation APIs.
@available(macOS 26, *)
public final class ReservedVmnetNetwork: ContainerNetworkServer.Network {
    private struct State {
        var starting = false
        var status: NetworkStatus?
        var network: vmnet_network_ref?
        /// Pins the kernel bridge for the helper's lifetime; see `startAnchorInterface`.
        var anchor: Interface?
        var check: AttachCheck?
    }

    // vmnet objects are thread-safe OS objects, but not marked Sendable.
    private struct Interface: @unchecked Sendable {
        let interface: interface_ref
        /// vmnet does not retain this, and dispatches the start completion onto it after
        /// `vmnet_interface_start_with_network` has returned.
        let queue: DispatchQueue
    }

    private struct NetworkInfo: @unchecked Sendable {
        let network: vmnet_network_ref
        let ipv4Subnet: CIDRv4
        let ipv4Gateway: IPv4Address
        let ipv6Subnet: CIDRv6
    }

    private let configuration: NetworkConfiguration
    private let stateMutex: Mutex<State>
    private let log: Logger

    // A stuck InternetSharing never completes a start or stop. launchd allows 20 s to exit.
    private static let createTimeout: Duration = .seconds(10)
    private static let startTimeout: Duration = .seconds(5)
    private static let stopTimeout: Duration = .seconds(3)
    private static let internetSharingHangs =
        "InternetSharing doesn't respond. Run `sudo killall -9 InternetSharing` or restart the Mac, "
        + "then run `container system stop` and `container system start`"

    /// Configure a bridge network that allows external system access using
    /// network address translation.
    public init(
        configuration: NetworkConfiguration,
        log: Logger
    ) throws {
        guard configuration.mode == .nat || configuration.mode == .hostOnly else {
            throw ContainerizationError(.unsupported, message: "invalid network mode \(configuration.mode)")
        }

        log.info("creating vmnet network")
        self.configuration = configuration
        self.log = log
        stateMutex = Mutex(State())
        log.info("created vmnet network")
    }

    public nonisolated var id: String { configuration.id }

    public nonisolated var variant: String? { "reserved" }

    public var status: NetworkStatus? {
        stateMutex.withLock { $0.status }
    }

    public nonisolated func withAdditionalData(_ handler: (XPCMessage?) throws -> Void) throws {
        try stateMutex.withLock { state in
            try handler(state.network.map { try Self.serialize_network_ref(ref: $0) })
        }
    }

    public func start() async throws {
        try stateMutex.withLock { state in
            guard state.status == nil, !state.starting else {
                throw ContainerizationError(.invalidArgument, message: "cannot start network \(configuration.id): already started")
            }
            state.starting = true
        }

        do {
            let networkInfo = try await startNetwork(configuration: configuration, log: log)
            let anchor = try await Self.startAnchorInterface(network: networkInfo.network, id: configuration.id, log: log)
            let status = NetworkStatus(
                ipv4Subnet: networkInfo.ipv4Subnet,
                ipv4Gateway: networkInfo.ipv4Gateway,
                ipv6Subnet: networkInfo.ipv6Subnet
            )
            stateMutex.withLock { state in
                state.status = status
                state.network = networkInfo.network
                state.anchor = anchor
                state.check = Self.attachCheck(network: networkInfo.network, log: log)
            }
        } catch {
            stateMutex.withLock { $0.starting = false }
            throw error
        }
    }

    /// Stop the anchor, releasing the network object vmnet retains on its behalf.
    ///
    /// Exiting with the anchor still started strands the network's subnet: InternetSharing does not
    /// reclaim one whose client died holding a live interface, and after 64 of them every
    /// `vmnet_network_create` on the host fails with `VMNET_FAILURE` until reboot.
    ///
    /// Call after `start()` returns.
    public func stop() async {
        let (anchor, check) = stateMutex.withLock { state in
            defer { state.anchor = nil }
            return (state.anchor, state.check)
        }
        // Exiting with the check's interface still started would strand the subnet too.
        if let check, await !check.close(timeout: Self.stopTimeout) {
            log.error("check interface did not stop in time", metadata: ["id": "\(configuration.id)", "timeout": "\(Self.stopTimeout)"])
        }
        if let anchor {
            await Self.stopAnchorInterface(anchor, id: configuration.id, log: log)
        }
    }

    /// Start one interface on the network and hold it until `stop()`, so the bridge ifnet and its
    /// gateway exist for as long as the network does.
    ///
    /// Without it the bridge is destroyed when the last interface detaches. Its unit number can then
    /// be reassigned to a sibling network, and that network's later teardown destroys the recycled
    /// ifnet out from under our live attachments, which presents as a network that is up but has
    /// silently lost all egress. Holding a reference removes the window entirely.
    private static func startAnchorInterface(network: vmnet_network_ref, id: String, log: Logger) async throws -> Interface {
        let queue = DispatchQueue(label: "com.apple.container.vmnet.anchor.\(id)")
        let started = VmnetCompletion()
        guard let interface = startInterface(network: network, queue: queue, completion: { started.complete($0) }) else {
            throw ContainerizationError(.unsupported, message: "failed to start anchor interface for network \(id)")
        }
        let anchor = Interface(interface: interface, queue: queue)

        switch await started.wait(timeout: startTimeout) {
        case .VMNET_SUCCESS:
            return anchor
        case nil:
            // Still pending: stop it so a late start can't strand the subnet. vmnet runs the stop once the
            // start is answered, if the helper still runs then.
            await stopAnchorInterface(anchor, id: id, log: log)
            throw ContainerizationError(.timeout, message: "\(internetSharingHangs) (anchor interface for network \(id) did not start within \(startTimeout))")
        case .some(let status):
            throw ContainerizationError(.unsupported, message: "failed to start anchor interface for network \(id): \(status)")
        }
    }

    private static func startInterface(
        network: vmnet_network_ref, queue: DispatchQueue, completion: @escaping @Sendable (vmnet_return_t) -> Void
    ) -> interface_ref? {
        let description = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, true)
        // The handler captures `queue`: vmnet doesn't retain it, and may call back after a timeout.
        return vmnet_interface_start_with_network(network, description, queue) { [queue] status, _ in
            _ = queue
            completion(status)
        }
    }

    private static func stopAnchorInterface(_ anchor: Interface, id: String, log: Logger) async {
        // The call itself blocks while InternetSharing doesn't answer a pending start.
        let stopped = await completion(within: stopTimeout) { stopped in
            vmnet_stop_interface(anchor.interface, anchor.queue) { [queue = anchor.queue] status in
                _ = queue
                stopped.complete(status)
            }
        }
        switch stopped {
        case .VMNET_SUCCESS:
            break
        case nil:
            log.error("anchor interface did not stop in time", metadata: ["id": "\(id)", "timeout": "\(stopTimeout)"])
        case .some(let status):
            log.error("anchor interface failed to stop", metadata: ["id": "\(id)", "status": "\(status)"])
        }
    }

    /// Fails if the sender of `message` is signed differently from this process. macOS would refuse to attach its VM
    /// to the network, and a few such refusals make InternetSharing crash or hang, which breaks all vmnet networks.
    /// `own` is this process's signer.
    public static func checkSigner(of message: XPCMessage, own: CodeSigner, log: Logger) throws {
        var token = audit_token_t()
        xpc_dictionary_get_audit_token(message.underlying, &token)
        let client: CodeSigner
        do {
            client = try CodeSigner(pid: audit_token_to_pid(token))
        } catch {
            log.warning("failed to read the signature of the container runtime", metadata: ["error": "\(error)"])
            return
        }
        guard client == own else {
            throw ContainerizationError(
                .invalidState,
                message: "the container runtime (\(client)) and the network helper (\(own)) have different signatures. "
                    + "Install both from the same package, then run `container system stop` and `container system start`")
        }
    }

    private static func serialize_network_ref(ref: vmnet_network_ref) throws -> XPCMessage {
        var status: vmnet_return_t = .VMNET_SUCCESS
        guard let refObject = vmnet_network_copy_serialization(ref, &status) else {
            throw ContainerizationError(.invalidArgument, message: "cannot serialize vmnet_network_ref to XPC object, status \(status)")
        }
        return XPCMessage(object: refObject)
    }

    /// Fails if InternetSharing hangs. macOS would start a VM on the network anyway, but never connect it.
    public func checkAttachable() async throws {
        guard let check = stateMutex.withLock({ $0.check }) else {
            return
        }
        let status = await check.run()
        try Task.checkCancellation()
        guard let status else {
            throw ContainerizationError(.timeout, message: "cannot attach to network \(id): \(Self.internetSharingHangs)")
        }
        if status != .VMNET_SUCCESS {
            log.warning("check interface failed to start", metadata: ["id": "\(id)", "status": "\(status)"])
        }
    }

    private static func attachCheck(network: vmnet_network_ref, log: Logger) -> AttachCheck {
        nonisolated(unsafe) let network = network
        return AttachCheck(timeout: createTimeout, log: log) { started in
            let queue = DispatchQueue(label: "com.apple.container.vmnet.check.interface")
            guard let interface = startInterface(network: network, queue: queue, completion: started) else {
                return nil
            }
            let started = Interface(interface: interface, queue: queue)
            return { stopped in
                vmnet_stop_interface(started.interface, started.queue) { [queue = started.queue] status in
                    _ = queue
                    stopped(status)
                }
            }
        }
    }

    /// Runs `call`, which may block, and waits until it completes the `VmnetCompletion` or returns a failure:
    /// vmnet calls a handler only when the call itself succeeds. Returns `nil` if that takes longer than `timeout`.
    private static func completion(
        within timeout: Duration, of call: @escaping @Sendable (VmnetCompletion) -> vmnet_return_t
    ) async -> vmnet_return_t? {
        let completion = VmnetCompletion()
        DispatchQueue.global().async {
            let status = call(completion)
            if status != .VMNET_SUCCESS {
                completion.complete(status)
            }
        }
        return await completion.wait(timeout: timeout)
    }

    /// Runs `create`, which blocks for as long as InternetSharing doesn't answer, for at most `timeout`.
    static func createNetwork(
        timeout: Duration, _ create: @escaping @Sendable (inout vmnet_return_t) -> vmnet_network_ref?
    ) async throws -> vmnet_network_ref {
        // Written before `created` completes, and read only after.
        nonisolated(unsafe) var network: vmnet_network_ref?
        let status = await completion(within: timeout) { created in
            var status: vmnet_return_t = .VMNET_SUCCESS
            network = create(&status)
            created.complete(status)
            return status
        }
        guard let status else {
            throw ContainerizationError(.timeout, message: internetSharingHangs)
        }
        guard let network, status == .VMNET_SUCCESS else {
            throw ContainerizationError(.unsupported, message: "failed to create vmnet network with status \(status)")
        }
        return network
    }

    private func startNetwork(configuration: NetworkConfiguration, log: Logger) async throws -> NetworkInfo {
        log.info(
            "starting vmnet network",
            metadata: [
                "id": "\(configuration.id)",
                "mode": "\(configuration.mode)",
            ]
        )

        // set up the vmnet configuration
        var status: vmnet_return_t = .VMNET_SUCCESS
        let mode: vmnet.operating_modes_t = configuration.mode == .hostOnly ? .VMNET_HOST_MODE : .VMNET_SHARED_MODE
        guard let vmnetConfiguration = vmnet_network_configuration_create(mode, &status), status == .VMNET_SUCCESS else {
            throw ContainerizationError(.unsupported, message: "failed to create vmnet config with status \(status)")
        }

        vmnet_network_configuration_disable_dhcp(vmnetConfiguration)

        let ipv4Subnet = configuration.ipv4Subnet
        let ipv6Subnet = configuration.ipv6Subnet

        // set the IPv4 subnet
        if let ipv4Subnet {
            // vmnet reports a subnet that it refuses only as a general failure, so check what it documents first.
            try VmnetSubnetRules.validate(ipv4Subnet)
            let gateway = VmnetSubnetRules.hostAddress(of: ipv4Subnet)
            var gatewayAddr = in_addr()
            inet_pton(AF_INET, gateway.description, &gatewayAddr)
            let mask = IPv4Address(ipv4Subnet.prefix.prefixMask32)
            var maskAddr = in_addr()
            inet_pton(AF_INET, mask.description, &maskAddr)
            log.info(
                "configuring vmnet IPv4 subnet",
                metadata: ["cidr": "\(ipv4Subnet)"]
            )
            let status = vmnet_network_configuration_set_ipv4_subnet(vmnetConfiguration, &gatewayAddr, &maskAddr)
            guard status == .VMNET_SUCCESS else {
                throw ContainerizationError(.internalError, message: "failed to set subnet \(ipv4Subnet) for IPv4 network \(configuration.id)")
            }
        }

        // set the IPv6 network prefix
        if let ipv6Subnet {
            let gateway = IPv6Address(ipv6Subnet.lower.value + 1)
            var gatewayAddr = in6_addr()
            inet_pton(AF_INET6, gateway.description, &gatewayAddr)
            log.info(
                "configuring vmnet IPv6 prefix",
                metadata: ["cidr": "\(ipv6Subnet)"]
            )
            let status = vmnet_network_configuration_set_ipv6_prefix(vmnetConfiguration, &gatewayAddr, ipv6Subnet.prefix.length)
            guard status == .VMNET_SUCCESS else {
                throw ContainerizationError(.internalError, message: "failed to set prefix \(ipv6Subnet) for IPv6 network \(configuration.id)")
            }
        }

        // reserve the network
        // Not used concurrently.
        nonisolated(unsafe) let requested = vmnetConfiguration
        let network = try await Self.createNetwork(timeout: Self.createTimeout) { vmnet_network_create(requested, &$0) }

        // retrieve the subnet since the caller may not have provided one
        var subnetAddr = in_addr()
        var maskAddr = in_addr()
        vmnet_network_get_ipv4_subnet(network, &subnetAddr, &maskAddr)
        let subnetValue = UInt32(bigEndian: subnetAddr.s_addr)
        let maskValue = UInt32(bigEndian: maskAddr.s_addr)
        let lower = IPv4Address(subnetValue & maskValue)
        let upper = IPv4Address(lower.value + ~maskValue)
        let runningSubnet = try CIDRv4(lower: lower, upper: upper)
        let runningGateway = IPv4Address(runningSubnet.lower.value + 1)

        var prefixAddr = in6_addr()
        var prefixLength = UInt8(0)
        vmnet_network_get_ipv6_prefix(network, &prefixAddr, &prefixLength)
        guard let prefix = Prefix(length: prefixLength) else {
            throw ContainerizationError(.internalError, message: "invalid IPv6 prefix length \(prefixLength) for network \(configuration.id)")
        }
        let prefixIpv6Bytes = withUnsafeBytes(of: prefixAddr.__u6_addr.__u6_addr8) {
            Array($0)
        }
        let prefixIpv6Addr = try IPv6Address(prefixIpv6Bytes)
        let runningV6Subnet = try CIDRv6(prefixIpv6Addr, prefix: prefix)

        log.info(
            "started vmnet network",
            metadata: [
                "id": "\(configuration.id)",
                "mode": "\(configuration.mode)",
                "cidr": "\(runningSubnet)",
                "cidrv6": "\(runningV6Subnet)",
            ]
        )

        return NetworkInfo(
            network: network,
            ipv4Subnet: runningSubnet,
            ipv4Gateway: runningGateway,
            ipv6Subnet: runningV6Subnet,
        )
    }
}
