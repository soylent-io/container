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

/// The locks of containers, by ID.
///
/// Requests for the same container are granted in order. A request can also wait for other earlier ones to
/// be released. Since a request only waits for earlier ones, they can't deadlock.
struct ContainerLocks {
    /// A request for a lock; once granted, it proves that its holder has it.
    struct Ticket: Hashable, Sendable {
        fileprivate let number: UInt64
    }

    private struct Request {
        let id: String?
        var blockers: Set<Ticket>
        var waiter: CheckedContinuation<Void, Never>? = nil
    }

    private var requests: [Ticket: Request] = [:]
    private var nextNumber: UInt64 = 0

    /// Requests the lock of container `id`, if any, to be granted once `predecessors` are released too.
    mutating func request(_ id: String?, after predecessors: Set<Ticket> = []) -> Ticket {
        let blockers = requests.filter { predecessors.contains($0.key) || (id != nil && $0.value.id == id) }
        let ticket = Ticket(number: nextNumber)
        nextNumber += 1
        requests[ticket] = Request(id: id, blockers: Set(blockers.keys))
        return ticket
    }

    /// Resumes `waiter` once the request is granted.
    mutating func wait(for ticket: Ticket, _ waiter: CheckedContinuation<Void, Never>) {
        guard let request = requests[ticket], !request.blockers.isEmpty else {
            waiter.resume()
            return
        }
        requests[ticket]?.waiter = waiter
    }

    /// Releases the lock of a request and grants the requests that waited only for it.
    mutating func release(_ ticket: Ticket) {
        requests[ticket] = nil
        for (other, var request) in requests where request.blockers.remove(ticket) != nil {
            if request.blockers.isEmpty {
                request.waiter?.resume()
            }
            requests[other] = request
        }
    }
}
