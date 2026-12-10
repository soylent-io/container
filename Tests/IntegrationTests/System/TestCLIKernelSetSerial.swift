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

import ContainerPersistence
import ContainerTestSupport
import ContainerizationArchive
import Foundation
import Testing

/// Tests for `container system kernel set`. Each test modifies the global default
/// kernel binary, so the suite must run fully serialised.
///
/// None of these tests touch the network: they capture the bytes of whatever
/// kernel is already installed (from the previous test, or from the initial
/// `system start --enable-kernel-install`) and repackage them into a fixture
/// tar via ``KernelFixture``, so the real install/extract/digest-verify/
/// guest-boot code paths are still exercised end to end.
@Suite(.serialized)
struct TestCLIKernelSetSerial {
    private let fixture = KernelFixture()

    // MARK: - Tests

    @Test func remoteTarCannotBeShadowedByLocalPath() async throws {
        try await ContainerFixture.with { f in
            let shadow = URL(filePath: f.testDir.string)
                .appending(path: "https:")
                .appending(path: "example.com")
                .appending(path: "kernel.tar")
            try FileManager.default.createDirectory(
                at: shadow.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data().write(to: shadow)

            let result = try f.run(
                [
                    "system", "kernel", "set",
                    "--tar", "https://example.com/kernel.tar",
                    "--binary", "vmlinux",
                ],
                currentDirectory: f.testDir)

            #expect(result.status != 0)
            #expect(result.error.contains("'--digest' is required when '--tar' is a remote URL"))
        }
    }

    @Test func fromLocalTar() async throws {
        try await ContainerFixture.with { f in
            let capturedBinary = try prepareFixture(f)
            let tarPath = URL(filePath: f.testDir.string).appending(path: "kernel.tar")
            let digest = try fixture.writeTar(binary: capturedBinary, binaryArchivePath: capturedBinary.lastPathComponent, to: tarPath)

            try f.run([
                "system", "kernel", "set",
                "--force",
                "--tar", tarPath.path,
                "--binary", capturedBinary.lastPathComponent,
                "--digest", digest,
            ]).check()
            try await validateGuestKernel(f, release: KernelFixture.release(ofKernelAt: capturedBinary))
        }
    }

    @Test func fromRemoteTarSymlink() async throws {
        try await ContainerFixture.with { f in
            let capturedBinary = try prepareFixture(f)
            let tarPath = URL(filePath: f.testDir.string).appending(path: "kernel.tar")
            let digest = try fixture.writeTar(binary: capturedBinary, binaryArchivePath: nestedArchivePath(capturedBinary), to: tarPath)

            let server = try LoopbackFileServer(serving: try Data(contentsOf: tarPath))
            defer { server.shutdown() }

            try f.run([
                "system", "kernel", "set",
                "--force",
                "--tar", server.url.absoluteString,
                "--binary", symlinkBinaryPath(nestedArchivePath(capturedBinary)),
                "--digest", digest,
            ]).check()
            try await validateGuestKernel(f, release: KernelFixture.release(ofKernelAt: capturedBinary))
        }
    }

    @Test func fromLocalDisk() async throws {
        try await ContainerFixture.with { f in
            let capturedBinary = try prepareFixture(f)
            try f.run(["system", "kernel", "set", "--force", "--binary", capturedBinary.path]).check()
            try await validateGuestKernel(f, release: KernelFixture.release(ofKernelAt: capturedBinary))
        }
    }

    // MARK: - Private helpers

    /// A path in a subdirectory, as in Kata's archives.
    private func nestedArchivePath(_ binary: URL) -> String {
        "opt/kata/share/kata-containers/\(binary.lastPathComponent)"
    }

    /// The archive path `fromRemoteTarSymlink` requests — the symlink `writeTar` puts next to
    /// the binary at `archivePath`, exercising `KernelService.extractFile`'s symlink-following
    /// branch. `fromLocalTar` requests the binary itself, as the default archives have it.
    private func symlinkBinaryPath(_ archivePath: String) -> String {
        URL(filePath: archivePath)
            .deletingLastPathComponent()
            .appending(path: "vmlinux.container")
            .relativePath
    }

    /// Captures the currently-installed kernel binary and registers cleanup to
    /// restore it regardless of test outcome. The upcoming `kernel set --force`
    /// command overwrites whatever is currently installed, so there's no need
    /// to clear it out first.
    private func prepareFixture(_ f: ContainerFixture) throws -> URL {
        // Named like the installed kernel, so restoring it keeps that name.
        let capturedBinary = URL(filePath: f.testDir.string).appending(path: fixture.installedBinaryName)
        try fixture.captureInstalledBinary(to: capturedBinary)
        f.addCleanup { Self.restoreCapturedKernel(f, from: capturedBinary) }
        return capturedBinary
    }

    /// Restores the kernel captured at the start of a test. Used as cleanup at the
    /// end of every test so a failure here doesn't silently affect the next test —
    /// the suite is serialised and the kernel is global state. The fixture's
    /// cleanup runner swallows throws with `try?`, so we record an issue against
    /// the current test rather than rely on error propagation.
    private static func restoreCapturedKernel(_ f: ContainerFixture, from capturedBinary: URL) {
        do {
            let result = try f.run(["system", "kernel", "set", "--force", "--binary", capturedBinary.path])
            if result.status != 0 {
                Issue.record("kernel restore from captured binary failed (status \(result.status)): \(result.error)")
            }
        } catch {
            Issue.record("kernel restore from captured binary could not run: \(error)")
        }
    }

    /// Boots a container and verifies that the guest runs the kernel just set on the host:
    /// `uname -r` matches `release`, read from that kernel's image.
    private func validateGuestKernel(_ f: ContainerFixture, release expected: String) async throws {
        let image = WarmupImage.alpine320.rawValue
        if try !f.isImagePresent(image) { try f.doPull(image) }
        try await f.withContainer(image: image) { name in
            let release = try f.doExec(name, cmd: ["uname", "-r"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(release == expected, "expected guest kernel \(expected), got \(release)")
        }
    }
}
