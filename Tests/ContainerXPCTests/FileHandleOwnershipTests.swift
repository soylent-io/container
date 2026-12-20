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
import Logging
import Testing

@testable import ContainerXPC

/// Whether `fd` is open and still refers to the file with inode `ino`, so a
/// closed descriptor that another test reused does not count as open.
func isOpen(_ fd: Int32, ino: UInt64) -> Bool {
    var st = stat()
    return fstat(fd, &st) == 0 && st.st_ino == ino
}

func inode(_ fd: Int32) throws -> UInt64 {
    var st = stat()
    try #require(fstat(fd, &st) == 0)
    return st.st_ino
}

struct TestPipe {
    let readFd: Int32
    let writeFd: Int32
    let writeIno: UInt64
    let writer: FileHandle

    init() throws {
        var fds: [Int32] = [0, 0]
        try #require(pipe(&fds) == 0)
        readFd = fds[0]
        writeFd = fds[1]
        writeIno = try inode(writeFd)
        try #require(fcntl(readFd, F_SETFL, O_NONBLOCK) == 0)
        writer = FileHandle(fileDescriptor: writeFd, closeOnDealloc: true)
    }

    var writerOpen: Bool { isOpen(writeFd, ino: writeIno) }

    /// Writes a byte through `fd` and reads it back from the pipe.
    func roundTrip(through fd: Int32) -> Bool {
        var byte: UInt8 = 42
        guard write(fd, &byte, 1) == 1 else { return false }
        byte = 0
        return read(readFd, &byte, 1) == 1 && byte == 42
    }

    /// Whether the pipe reports EOF, i.e. every write end is closed.
    var atEOF: Bool {
        var byte: UInt8 = 0
        return read(readFd, &byte, 1) == 0
    }
}

struct TestError: Error {}

struct FileHandleOwnershipTests {
    @Test
    func setFileHandleLeavesItOpen() throws {
        let p = try TestPipe()
        let message = XPCMessage(route: "test")
        message.set(key: "fd", value: p.writer)

        #expect(p.roundTrip(through: p.writeFd))

        let copy = try #require(message.fileHandle(key: "fd"))
        defer { try? copy.close() }
        #expect(copy.fileDescriptor != p.writeFd)
        #expect(p.roundTrip(through: copy.fileDescriptor))
    }

    @Test
    func setFileHandlesLeavesThemOpen() throws {
        let p1 = try TestPipe()
        let p2 = try TestPipe()
        let message = XPCMessage(route: "test")
        try message.set(key: "fds", value: [p1.writer, p2.writer])

        #expect(p1.writerOpen)
        #expect(p2.writerOpen)
        let copies = try #require(message.fileHandles(key: "fds"))
        defer { for c in copies { try? c.close() } }
        #expect(p1.roundTrip(through: copies[0].fileDescriptor))
        #expect(p2.roundTrip(through: copies[1].fileDescriptor))
    }

    @Test
    func closeHandlesClosesEachHandleOnce() throws {
        let p = try TestPipe()
        // The same handle twice, as for a shared stdout/stderr.
        XPCClient.closeHandles([nil, p.writer, p.writer])
        #expect(!p.writerOpen)
        #expect(p.atEOF)
    }

    @Test
    func failedSendLeavesHandlesOpen() async throws {
        let p = try TestPipe()
        let client = XPCClient(service: "com.apple.container.tests.missing.\(UUID().uuidString)")
        defer { client.close() }
        let message = XPCMessage(route: "test")
        message.set(key: "fd", value: p.writer)

        await #expect(throws: (any Error).self) {
            try await client.send(message, handingOff: [p.writer], responseTimeout: .seconds(30))
        }
        #expect(p.roundTrip(through: p.writeFd))
    }

    @Test
    func handOffClosesHandlesOnlyAfterSuccess() async throws {
        let listener = xpc_connection_create(nil, nil)
        let server = XPCServer(
            connection: listener,
            routes: [
                "ok": XPCServer.route { $0.reply() },
                "fail": XPCServer.route { _ in throw TestError() },
            ],
            log: Logger(label: "FileHandleOwnershipTests")
        )
        let serverTask = Task { try await server.listen() }
        defer { serverTask.cancel() }
        let client = XPCClient(
            connection: xpc_connection_create_from_endpoint(xpc_endpoint_create(listener)),
            label: "FileHandleOwnershipTests"
        )
        defer { client.close() }

        let p = try TestPipe()
        let failing = XPCMessage(route: "fail")
        failing.set(key: "fd", value: p.writer)
        await #expect(throws: (any Error).self) {
            try await client.send(failing, handingOff: [p.writer], responseTimeout: .seconds(30))
        }
        #expect(p.roundTrip(through: p.writeFd))

        let ok = XPCMessage(route: "ok")
        ok.set(key: "fd", value: p.writer)
        try await client.send(ok, handingOff: [p.writer], responseTimeout: .seconds(30))
        #expect(!p.writerOpen)
    }
}
