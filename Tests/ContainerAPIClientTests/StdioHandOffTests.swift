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
import ContainerXPC
import Foundation
import Testing

@testable import ContainerAPIClient

/// When a request fails, `bootstrap` and `createProcess` must leave the
/// caller's stdio handles open.
struct StdioHandOffTests {
    struct TestPipe {
        let reader: FileHandle
        let writer: FileHandle
        // Each pipe end has its own inode, so a closed descriptor that another
        // test reused does not count as open.
        private let fds: [(fd: Int32, ino: UInt64)]

        init() throws {
            var fds: [Int32] = [0, 0]
            try #require(pipe(&fds) == 0)
            self.fds = try fds.map { fd in
                var st = stat()
                try #require(fstat(fd, &st) == 0)
                return (fd, st.st_ino)
            }
            reader = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
            writer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        }

        var open: Bool {
            fds.allSatisfy { fd, ino in
                var st = stat()
                return fstat(fd, &st) == 0 && st.st_ino == ino
            }
        }
    }

    private func unreachableClient() -> ContainerClient {
        ContainerClient(xpcClient: XPCClient(service: "com.apple.container.tests.missing.\(UUID().uuidString)"))
    }

    @Test
    func failedBootstrapLeavesStdioOpen() async throws {
        let stdin = try TestPipe()
        let out = try TestPipe()
        await #expect(throws: (any Error).self) {
            _ = try await unreachableClient().bootstrap(id: "test", stdio: [stdin.reader, out.writer, out.writer])
        }
        #expect(stdin.open)
        #expect(out.open)
    }

    @Test
    func failedCreateProcessLeavesStdioOpen() async throws {
        let stdin = try TestPipe()
        let out = try TestPipe()
        let config = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [], terminal: false)
        await #expect(throws: (any Error).self) {
            _ = try await unreachableClient().createProcess(
                containerId: "test",
                processId: "test",
                configuration: config,
                stdio: [stdin.reader, out.writer, out.writer]
            )
        }
        #expect(stdin.open)
        #expect(out.open)
    }
}
