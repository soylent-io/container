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

import ArgumentParser
import ContainerLog
import ContainerNetworkClient
import ContainerNetworkServer
import ContainerNetworkVmnetServer
import ContainerOS
import ContainerPlugin
import ContainerResource
import ContainerXPC
import ContainerizationError
import ContainerizationExtras
import Foundation
import Logging
import SystemPackage

enum Variant: String, ExpressibleByArgument {
    case reserved
    case allocationOnly
}

extension NetworkMode: ExpressibleByArgument {}

extension ReservedAttachment: ExpressibleByArgument {
    public init?(argument: String) {
        self.init(argument)
    }
}

extension NetworkVmnetHelper {
    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "start",
            abstract: "Starts the network plugin"
        )

        @Flag(name: .long, help: "Enable debug logging")
        var debug = false

        @Option(name: .long, help: "XPC service identifier")
        var serviceIdentifier: String

        @Option(name: .shortAndLong, help: "Network identifier")
        var id: String

        @Option(name: .long, help: "Network mode")
        var mode: NetworkMode = .nat

        @Option(name: .customLong("subnet"), help: "CIDR address for the IPv4 subnet")
        var ipv4Subnet: String?

        @Option(name: .customLong("subnet-v6"), help: "CIDR address for the IPv6 prefix")
        var ipv6Subnet: String?

        @Option(name: .long, help: "Addresses a container still has from an earlier helper: <IPv4 address>,[<IPv6 address>],<hostname>")
        var attached: [ReservedAttachment] = []

        @Option(name: .long, help: "Variant of the network helper to use.")
        var variant: Variant = {
            guard #available(macOS 26, *) else {
                return .allocationOnly
            }
            return .reserved
        }()

        var logRoot = LogRoot.path

        func run() async throws {
            let commandName = NetworkVmnetHelper._commandName
            let logPath = logRoot.map { $0.appending("\(commandName)-\(id).log") }
            let log = ServiceLogger.bootstrap(category: "NetworkVmnetHelper", metadata: ["id": "\(id)"], debug: debug, logPath: logPath)
            log.info("starting helper", metadata: ["name": "\(commandName)"])
            defer {
                log.info("stopping helper", metadata: ["name": "\(commandName)"])
            }

            do {
                log.info("configuring XPC server")
                let ipv4Subnet = try self.ipv4Subnet.map { try CIDRv4($0) }
                let ipv6Subnet = try self.ipv6Subnet.map { try CIDRv6($0) }

                let configuration = try NetworkConfiguration(
                    name: id,
                    mode: mode,
                    ipv4Subnet: ipv4Subnet,
                    ipv6Subnet: ipv6Subnet,
                    plugin: NetworkVmnetHelper._commandName,
                    options: ["variant": self.variant.rawValue]
                )
                let network = try Self.createNetwork(
                    configuration: configuration,
                    variant: self.variant,
                    log: log
                )
                let serviceIdentifier = self.serviceIdentifier
                let variant = self.variant
                // Now, as this program's file may be replaced later.
                let signer = try? CodeSigner(pid: getpid())

                let signal = try await NetworkLifecycle.run(network) {
                    let service = try await DefaultNetworkService(network: network, attached: attached, log: log)
                    let harness = NetworkHarness(service: service)
                    let xpc = XPCServer(
                        identifier: serviceIdentifier,
                        routes: [
                            NetworkRoutes.status.rawValue: XPCServer.route(harness.status),
                            NetworkRoutes.allocate.rawValue: { message, session in
                                if #available(macOS 26, *), variant == .reserved, let signer {
                                    try ReservedVmnetNetwork.checkSigner(of: message, own: signer, log: log)
                                }
                                return try await harness.allocate(message, session)
                            },
                            NetworkRoutes.rename.rawValue: XPCServer.route(harness.rename),
                            NetworkRoutes.lookup.rawValue: XPCServer.route(harness.lookup),
                        ],
                        log: log
                    )
                    log.info("starting XPC server")
                    try await xpc.listen()
                }
                if let signal {
                    log.info("exited on signal", metadata: ["signal": "\(signal)"])
                }
            } catch {
                log.error(
                    "helper failed",
                    metadata: [
                        "name": "\(commandName)",
                        "error": "\(error)",
                    ])
                if let error = error as? ContainerizationError, error.code == .timeout {
                    // InternetSharing hangs: tell whoever waits for this helper before launchd starts it again.
                    let refuse = XPCServer.route { _ in throw error }
                    let failed = XPCServer(
                        identifier: serviceIdentifier,
                        routes: [
                            NetworkRoutes.status.rawValue: refuse,
                            NetworkRoutes.allocate.rawValue: refuse,
                            NetworkRoutes.rename.rawValue: refuse,
                            NetworkRoutes.lookup.rawValue: refuse,
                        ],
                        log: log
                    )
                    try? await Timeout.run(for: .seconds(3)) { try await failed.listen() }
                }
                NetworkVmnetHelper.exit(withError: error)
            }
        }

        private static func createNetwork(configuration: NetworkConfiguration, variant: Variant, log: Logger) throws -> Network {
            switch variant {
            case .allocationOnly:
                return try AllocationOnlyVmnetNetwork(configuration: configuration, log: log)
            case .reserved:
                guard #available(macOS 26, *) else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "variant ReservedVmnetNetwork is only available on macOS 26+"
                    )
                }
                return try ReservedVmnetNetwork(configuration: configuration, log: log)
            }
        }
    }
}
