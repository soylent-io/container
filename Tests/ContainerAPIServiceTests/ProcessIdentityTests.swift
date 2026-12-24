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

import Foundation
import Testing

@testable import ContainerAPIService

struct ProcessIdentityTests {
    @Test func tellsRunsOfAProgramApart() async throws {
        let program = FileManager.default.temporaryDirectory.appendingPathComponent("pi\(UInt32.random(in: 0...UInt32.max))")
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: program)
        defer { try? FileManager.default.removeItem(at: program) }
        func find() throws -> ProcessIdentity? { try ProcessIdentity.find(named: program.lastPathComponent, uid: getuid()) }

        #expect(try find() == nil)
        var found: [ProcessIdentity] = []
        for _ in 0..<2 {
            let process = Process()
            process.executableURL = program
            process.arguments = ["60"]
            try process.run()
            defer {
                process.terminate()
                process.waitUntilExit()
            }
            let identity = try #require(try find())
            #expect(identity.pid == process.processIdentifier)
            #expect(try find() == identity)
            found.append(identity)
        }
        #expect(found[0] != found[1])
        // Runs as root.
        #expect(try ProcessIdentity.find(named: "launchd", uid: 0)?.pid == 1)
        #expect(try ProcessIdentity.find(named: program.lastPathComponent, uid: 0) == nil)
    }
}
