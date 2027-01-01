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
import ContainerResource
import ContainerXPC
import ContainerizationError
import ContainerizationExtras
import DNSServer
import Logging

public actor DefaultNetworkService: NetworkService {
    private let network: any Network
    private let log: Logger
    private var allocator: AttachmentAllocator
    private var macAddresses: [UInt32: MACAddress]
    /// Canonical hostnames whose addresses are only reserved: see `init`.
    private var reservedHostnames: Set<String> = []
    private var allocationsBySession: [XPCServerSession: [(hostname: String, index: UInt32)]]

    /// Set up a network service for the specified network.
    ///
    /// - Parameters:
    ///   - network: The network, which must be running.
    ///   - attached: Addresses that containers still have from an earlier helper of the network. Each stays
    ///     reserved until the container attaches again.
    ///   - log: The destination for log messages.
    public init(
        network: any Network,
        attached: [ReservedAttachment] = [],
        log: Logger
    ) async throws {
        guard let status = await network.status else {
            throw ContainerizationError(.invalidState, message: "network \(network.id) must be running")
        }

        let subnet = status.ipv4Subnet
        let size = Int(subnet.upper.value - subnet.lower.value - 3)
        self.network = network
        self.log = log
        self.allocator = try AttachmentAllocator(lower: subnet.lower.value + 2, size: size)
        self.macAddresses = [:]
        self.allocationsBySession = [:]
        for attachment in attached {
            do {
                try await allocator.allocate(
                    hostname: attachment.hostname, index: attachment.ipv4Address.value, ipv6Address: attachment.ipv6Address)
                reservedHostnames.insert(AttachmentOptions.canonicalHostname(attachment.hostname))
            } catch {
                log.warning("failed to keep an address reserved", metadata: ["attachment": "\(attachment)", "error": "\(error)"])
            }
        }
    }

    @Sendable
    public func status() async throws -> NetworkStatus {
        guard let status = await network.status else {
            throw ContainerizationError(.invalidState, message: "network \(network.id) is not running")
        }
        return status
    }

    @Sendable
    public func allocate(
        hostname: String,
        macAddress: MACAddress?,
        aliases: [String],
        ipv4Address: IPv4Address?,
        ipv6Address: IPv6Address?,
        session: XPCServerSession
    ) async throws -> (attachment: Attachment, additionalData: XPCMessage?) {
        log.debug("enter", metadata: ["func": "\(#function)"])
        defer { log.debug("exit", metadata: ["func": "\(#function)"]) }

        guard let status = await network.status else {
            throw ContainerizationError(.invalidState, message: "network \(network.id) must be running")
        }
        try await network.checkAttachable()

        let macAddress = macAddress ?? MACAddress((UInt64.random(in: 0...UInt64.max) & 0x0cff_ffff_ffff) | 0xf200_0000_0000)
        let rules = try matchRules(aliases: aliases, hostname: hostname)
        let v6 = try Self.ipv6Address(requested: ipv6Address, macAddress: macAddress, subnet: status.ipv6Subnet)
        let canonicalHostname = AttachmentOptions.canonicalHostname(hostname)
        if reservedHostnames.contains(canonicalHostname), ipv4Address != nil || ipv6Address != nil {
            // It may ask for other addresses than it had.
            try await allocator.deallocate(hostname: hostname)
            reservedHostnames.remove(canonicalHostname)
        }
        let index = try await allocator.allocate(
            hostname: hostname,
            aliases: rules,
            index: ipv4Address?.value,
            ipv6Address: v6,
            ipv6Requested: ipv6Address != nil
        )
        reservedHostnames.remove(canonicalHostname)
        let attachment = try makeAttachment(hostname: hostname, index: index, macAddress: macAddress, ipv6Address: v6, status: status)
        log.info(
            "allocated attachment",
            metadata: [
                "hostname": "\(hostname)",
                "ipv4Address": "\(attachment.ipv4Address)",
                "ipv4Gateway": "\(attachment.ipv4Gateway)",
                "ipv6Address": "\(attachment.ipv6Address?.description ?? "unavailable")",
                "macAddress": "\(attachment.macAddress?.description ?? "unspecified")",
            ])

        var additionalData: XPCMessage?
        try network.withAdditionalData {
            additionalData = $0
        }
        macAddresses[index] = macAddress

        let isNewSession = allocationsBySession[session] == nil
        allocationsBySession[session, default: []].append((hostname: hostname, index: index))
        if isNewSession {
            await session.onDisconnect { [weak self] in
                await self?.releaseSession(session)
            }
        }

        return (attachment: attachment, additionalData: additionalData)
    }

    /// The aliases come over XPC, so check them against the same rules as the API server does,
    /// instead of trusting that the caller did.
    private func matchRules(aliases: [String], hostname: String) throws -> [DNSMatchRule] {
        do {
            let name = try? DNSName(AttachmentOptions.canonicalHostname(hostname))
            return try AliasPolicy.validate(aliases: aliases, hostname: name, network: network.id)
        } catch {
            throw ContainerizationError(.invalidArgument, message: "invalid aliases for \(hostname): \(error)")
        }
    }

    @Sendable
    public func rename(ipv4Address: IPv4Address, macAddress: MACAddress?, hostname: String, aliases: [String]) async throws {
        log.debug("enter", metadata: ["func": "\(#function)"])
        defer { log.debug("exit", metadata: ["func": "\(#function)"]) }

        let index = ipv4Address.value
        // That of an address that is only reserved isn't known.
        if let macAddress, let known = macAddresses[index], known != macAddress {
            throw ContainerizationError(.notFound, message: "no attachment has the addresses \(ipv4Address) and \(macAddress)")
        }
        let previous = try await allocator.rename(index: index, to: hostname, aliases: matchRules(aliases: aliases, hostname: hostname))
        var isAllocated = reservedHostnames.remove(previous) != nil
        if isAllocated {
            reservedHostnames.insert(AttachmentOptions.canonicalHostname(hostname))
        }
        for (session, allocations) in allocationsBySession {
            // The index alone may be left from an allocation whose address was given to another host.
            for (offset, allocation) in allocations.enumerated()
            where allocation.index == index && AttachmentOptions.canonicalHostname(allocation.hostname) == previous {
                allocationsBySession[session]?[offset].hostname = hostname
                isAllocated = true
            }
        }
        guard isAllocated else {
            // Its session was released meanwhile, by the previous hostname.
            try await allocator.deallocate(hostname: hostname)
            throw ContainerizationError(.notFound, message: "no attachment has the address \(ipv4Address)")
        }
        log.info("renamed attachment", metadata: ["ipv4Address": "\(ipv4Address)", "from": "\(previous)", "to": "\(hostname)"])
    }

    private func releaseSession(_ session: XPCServerSession) async {
        guard let allocations = allocationsBySession.removeValue(forKey: session) else {
            return
        }
        for allocation in allocations {
            _ = try? await allocator.deallocate(hostname: allocation.hostname)
            macAddresses.removeValue(forKey: allocation.index)
        }
        log.info("released session", metadata: ["allocations": "\(allocations.count)"])
    }

    @Sendable
    public func lookup(name: String) async throws -> NetworkMatch? {
        log.debug("enter", metadata: ["func": "\(#function)"])
        defer { log.debug("exit", metadata: ["func": "\(#function)"]) }

        guard let status = await network.status else {
            throw ContainerizationError(.invalidState, message: "network \(network.id) must be running")
        }

        guard let match = try await allocator.match(name: name) else {
            return nil
        }
        // Invariant: hostname -> index if and only if index -> MAC address
        guard let macAddress = macAddresses[match.index] else {
            return nil
        }

        let attachment = try makeAttachment(
            hostname: match.hostname,
            index: match.index,
            macAddress: macAddress,
            ipv6Address: match.ipv6Address,
            status: status
        )
        switch match.kind {
        case .hostname:
            return NetworkMatch(attachment: attachment, kind: .hostname)
        case .alias:
            return NetworkMatch(attachment: attachment, kind: .alias)
        case .subtree(let baseLabelCount):
            return NetworkMatch(attachment: attachment, kind: .subtree(baseLabelCount: baseLabelCount))
        }
    }

    /// The IPv6 address for an attachment: the requested one, checked against the subnet, or else
    /// the one derived from the MAC address. Nil when the network has no IPv6 subnet.
    private static func ipv6Address(requested: IPv6Address?, macAddress: MACAddress, subnet: CIDRv6?) throws -> IPv6Address? {
        guard let requested else {
            return try subnet.map { try macAddress.ipv6Address(network: $0.lower) }
        }
        guard let subnet else {
            throw ContainerizationError(.invalidArgument, message: "the network has no IPv6 subnet for \(requested)")
        }
        // Not the subnet address, the host's address (vmnet gives it the first one) or the last address.
        guard subnet.contains(requested), requested != subnet.lower, requested.value != subnet.lower.value + 1, requested != subnet.upper
        else {
            throw ContainerizationError(.invalidArgument, message: "\(requested) is not a usable host address of \(subnet)")
        }
        return requested
    }

    private func makeAttachment(
        hostname: String,
        index: UInt32,
        macAddress: MACAddress,
        ipv6Address: IPv6Address?,
        status: NetworkStatus
    ) throws -> Attachment {
        let address = IPv4Address(index)
        let subnet = status.ipv4Subnet
        let ipv4Address = try CIDRv4(address, prefix: subnet.prefix)
        let ipv6CIDR = try status.ipv6Subnet.flatMap { subnet in
            try ipv6Address.map { try CIDRv6($0, prefix: subnet.prefix) }
        }
        let attachment = Attachment(
            network: network.id,
            hostname: hostname,
            ipv4Address: ipv4Address,
            ipv4Gateway: status.ipv4Gateway,
            ipv6Address: ipv6CIDR,
            macAddress: macAddress,
            variant: network.variant
        )
        log.debug(
            "lookup attachment",
            metadata: [
                "hostname": "\(hostname)",
                "address": "\(address)",
            ])

        return attachment
    }
}
