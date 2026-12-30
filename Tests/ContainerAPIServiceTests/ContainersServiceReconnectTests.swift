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

import ContainerResource
import ContainerTestSupport
import ContainerizationError
import Foundation
import Testing

@testable import ContainerAPIService

/// Tests of a service that starts while helpers of an earlier API server still run, with a fake runtime.
struct ContainersServiceReconnectTests {
    private typealias Fixture = ContainersServiceFixture

    /// The state an earlier API server left, for services to start with.
    private struct Host {
        let appRoot: URL
        let runtime = FakeRuntime()

        func add(_ id: String, autoRemove: Bool = false) throws {
            let path = try Fixture.createBundle(appRoot: appRoot, directory: id, configuration: Fixture.configuration(id: id))
            if autoRemove {
                try Fixture.autoRemove(at: path)
            }
        }

        func hasBundle(_ id: String) -> Bool {
            FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("containers").appendingPathComponent(id).path)
        }

        func boot(reconnectTimeout: Duration = .seconds(20)) async throws -> ContainersService {
            let service = try await Fixture.makeService(
                appRoot: appRoot, runtimeHelpers: runtime.runtimeHelpers, remainingHelpers: await runtime.helpers.sorted(),
                reconnectTimeout: reconnectTimeout)
            await service.setNetworkPluginLookup { _ in "test" }
            return service
        }
    }

    private static func withHost(_ body: @escaping @Sendable (Host) async throws -> Void) async throws {
        try await TemporaryStorage.withTempDir { root in
            let host = Host(appRoot: URL(fileURLWithPath: root.string))
            try await host.runtime.releasingAll { try await body(host) }
        }
    }

    private static func status(_ id: String, in service: ContainersService) async throws -> RuntimeStatus? {
        try await service.list().first { $0.id == id }?.status
    }

    @Test
    func findsInstancesByLabel() {
        let labels = ["com.example.linux.a", "com.example.linux.b.c", "com.example.linux", "com.example.linux2.d", "com.example.other.e"]
        #expect(ContainersService.instanceIDs(in: labels, of: "com.example.linux") == ["a", "b.c"])
    }

    @Test
    func keepsRunningContainers() async throws {
        try await Self.withHost { host in
            for id in ["running", "stopping", "idle"] {
                try host.add(id)
            }
            await host.runtime.leaveRunning("running")
            await host.runtime.leaveRunning("stopping", status: .stopping)

            let service = try await host.boot()
            let running = try #require(try await service.list().first { $0.id == "running" })
            #expect(running.status == .running)
            #expect(running.startedDate == FakeRuntime.startedDate)
            #expect(try await Self.status("stopping", in: service) == .running)
            #expect(try await Self.status("idle", in: service) == .stopped)
            #expect(await host.runtime.helpers == ["running", "stopping"])
            #expect(await !host.runtime.steps.contains(.stop("running")))

            // They are managed as before: one exits by itself, one is stopped and started again.
            await host.runtime.exit("stopping")
            try await Fixture.eventually("stopping is stopped") { try await Self.status("stopping", in: service) == .stopped }
            try await service.stop(id: "running", options: .default)
            try await Fixture.eventually("helpers are gone") { await host.runtime.helpers.isEmpty }
            try await service.bootstrap(id: "running", stdio: [], dynamicEnv: [:])
            try await service.startProcess(id: "running", processID: "running")
            #expect(try await Self.status("running", in: service) == .running)
        }
    }

    @Test
    func removesAutoRemoveContainers() async throws {
        try await Self.withHost { host in
            for id in ["running", "exited", "gone"] {
                try host.add(id, autoRemove: true)
            }
            await host.runtime.leaveRunning("running")
            await host.runtime.leaveHelper("exited")

            let service = try await host.boot()
            #expect(try await service.list().map(\.id) == ["running"])
            #expect(await host.runtime.helpers == ["running"])
            #expect(!host.hasBundle("exited"))
            #expect(!host.hasBundle("gone"))

            await host.runtime.exit("running")
            try await Fixture.eventually("helpers are gone") { await host.runtime.helpers.isEmpty }
            try await Fixture.eventually("bundle is gone") { !host.hasBundle("running") }
            #expect(try await service.list().isEmpty)
        }
    }

    @Test
    func deregistersHelpersThatRunNothing() async throws {
        try await Self.withHost { host in
            try host.add("exited")
            await host.runtime.leaveHelper("exited")
            await host.runtime.leaveRunning("unknown")

            let service = try await host.boot()
            #expect(await host.runtime.helpers.isEmpty)
            #expect(try await service.list().map(\.status) == [.stopped])
            try await service.bootstrap(id: "exited", stdio: [], dynamicEnv: [:])
        }
    }

    /// As one that hangs, or of a version whose answer can't be read.
    @Test(arguments: [true, false])
    func deregistersHelpersThatFailToAnswer(hangs: Bool) async throws {
        try await Self.withHost { host in
            for id in ["bad", "good"] {
                try host.add(id)
                await host.runtime.leaveRunning(id)
            }
            if hangs {
                await host.runtime.hold(.state("bad"))
            } else {
                await host.runtime.fail(.state("bad"))
            }

            let service = try await host.boot(reconnectTimeout: .seconds(5))
            #expect(await host.runtime.helpers == ["good"])
            #expect(try await Self.status("bad", in: service) == .stopped)
            #expect(try await Self.status("good", in: service) == .running)
        }
    }

    /// Clients that waited when the API server crashed ask again for the exit code.
    @Test(arguments: [true, false])
    func keepsExitCodes(autoRemove: Bool) async throws {
        try await Self.withHost { host in
            for id in ["exited", "running", "bootstrapped"] {
                try host.add(id, autoRemove: autoRemove)
            }
            await host.runtime.leaveHelper("exited", exitCode: 7)
            await host.runtime.leaveRunning("running")
            await host.runtime.leaveHelper("bootstrapped")

            let service = try await host.boot()
            #expect(try await service.wait(id: "exited", processID: "exited").exitCode == 7)
            await host.runtime.exit("running", code: 8)
            try await Fixture.eventually("running is stopped") { try await Self.status("running", in: service) != .running }
            #expect(try await service.wait(id: "running", processID: "running").exitCode == 8)
            await Fixture.expectError(autoRemove ? .notFound : .invalidState) {
                _ = try await service.wait(id: "bootstrapped", processID: "bootstrapped")
            }

            guard !autoRemove else { return }
            // Not for a later run.
            try await service.bootstrap(id: "exited", stdio: [], dynamicEnv: [:])
            try await service.startProcess(id: "exited", processID: "exited")
            try await service.stop(id: "exited", options: .default)
            await Fixture.expectError(.invalidState) { _ = try await service.wait(id: "exited", processID: "exited") }
        }
    }

    /// Also if the exit is handled by an operation that doesn't know the code.
    @Test(arguments: ["stop", "kill", "delete"])
    func keepsExitCodeOfContainerEndedByOperation(operation: String) async throws {
        try await Self.withHost { host in
            try host.add("a")
            await host.runtime.leaveRunning("a", exitCode: 143)
            let service = try await host.boot()
            switch operation {
            case "stop": try await service.stop(id: "a", options: .default)
            case "kill": try await service.kill(id: "a", processID: "a", signal: "KILL")
            default: try await service.delete(id: "a", force: true)
            }
            #expect(try await service.wait(id: "a", processID: "a").exitCode == 143)
        }
    }

    /// A stop that failed in the runtime leaves its `wait` requests without an answer.
    @Test(arguments: ["stop", "delete"])
    func endsContainerWhoseExitIsNotReported(operation: String) async throws {
        try await Self.withHost { host in
            try host.add("a")
            await host.runtime.leaveRunning("a")
            await host.runtime.hold(.wait("a"))
            let service = try await host.boot()
            if operation == "stop" {
                try await service.stop(id: "a", options: .default)
                #expect(try await Self.status("a", in: service) == .stopped)
            } else {
                try await service.delete(id: "a", force: true)
                #expect(!host.hasBundle("a"))
            }
            #expect(await host.runtime.helpers.isEmpty)
        }
    }
}
