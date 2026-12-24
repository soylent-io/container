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

import ContainerizationOS
import Darwin
import Foundation

/// Tells one run of a program from another.
struct ProcessIdentity: Equatable, Sendable {
    let pid: pid_t
    let startSeconds: Int
    let startMicroseconds: Int32

    /// The running process named `name` of user `uid`, or nil if there is none. If there are several, the oldest.
    /// Names are at most 16 bytes.
    static func find(named name: String, uid: uid_t) throws -> ProcessIdentity? {
        try processes(of: uid)
            .filter { process in
                // One that has exited stays in the list until it's reaped.
                Int32(process.kp_proc.p_stat) != SZOMB
                    && withUnsafeBytes(of: process.kp_proc.p_comm) { $0.prefix { $0 != 0 }.elementsEqual(name.utf8) }
            }
            .map { process in
                let start = process.kp_proc.p_un.__p_starttime
                return ProcessIdentity(pid: process.kp_proc.p_pid, startSeconds: start.tv_sec, startMicroseconds: start.tv_usec)
            }
            .min { ($0.startSeconds, $0.startMicroseconds) < ($1.startSeconds, $1.startMicroseconds) }
    }

    private static func processes(of uid: uid_t) throws -> [kinfo_proc] {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: uid)]
        for _ in 0..<10 {
            var size = 0
            guard sysctl(&query, u_int(query.count), nil, &size, nil, 0) == 0 else {
                throw POSIXError.fromErrno()
            }
            // Room for processes started since.
            var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 32)
            size = processes.count * MemoryLayout<kinfo_proc>.stride
            if sysctl(&query, u_int(query.count), &processes, &size, nil, 0) == 0 {
                return Array(processes.prefix(size / MemoryLayout<kinfo_proc>.stride))
            }
            guard errno == ENOMEM else {
                throw POSIXError.fromErrno()
            }
        }
        throw POSIXError(.ENOMEM)
    }
}
