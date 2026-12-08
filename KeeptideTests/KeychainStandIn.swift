import Foundation
import Security
@testable import Keeptide

/// The app's keychain in memory, which also records what it was asked and whether on the main thread. It keeps items as
/// `MemoryKeychain` does, finding only those named as Keeptide's are; `answer(_:data:to:)` makes the next call of one
/// kind give what the test chooses instead.
final class KeychainStandIn: Keychain, @unchecked Sendable {
    enum Call { case add, copy, delete }

    private let lock = NSLock()
    private let kept = MemoryKeychain()
    private var forced: [Call: (status: OSStatus, data: Data?)] = [:]
    private var recordedAdds: [[String: Any]] = []
    private var recordedQueries: [[String: Any]] = []
    private var recordedDeletes: [[String: Any]] = []
    private var recordedThreads: [Bool] = []
    private var meanwhileCopying: (@Sendable () -> Void)?
    private var meanwhileAdding: (@Sendable () -> Void)?
    private var meanwhileDeleting: (@Sendable () -> Void)?

    var added: [[String: Any]] { lock.withLock { recordedAdds } }
    var queried: [[String: Any]] { lock.withLock { recordedQueries } }
    var deleted: [[String: Any]] { lock.withLock { recordedDeletes } }
    var onMainThread: [Bool] { lock.withLock { recordedThreads } }

    func answer(_ status: OSStatus, data: Data? = nil, to call: Call) {
        lock.withLock { forced[call] = (status, data) }
    }

    /// Runs `action` as the next item is read, before it is given; once.
    func whileCopying(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { meanwhileCopying = action }
    }

    /// Runs `action` as the next item is added, before it is; once.
    func whileAdding(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { meanwhileAdding = action }
    }

    /// Runs `action` as the next item is deleted, before it is; once.
    func whileDeleting(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { meanwhileDeleting = action }
    }

    func add(_ item: [String: Any]) -> OSStatus {
        lock.withLock { () -> (@Sendable () -> Void)? in
            defer { meanwhileAdding = nil }
            return meanwhileAdding
        }?()
        let answer = lock.withLock {
            recordedAdds.append(item)
            recordedThreads.append(Thread.isMainThread)
            return forced.removeValue(forKey: .add)
        }
        return answer?.status ?? kept.add(item)
    }

    func copyData(matching query: [String: Any]) -> (status: OSStatus, data: Data?) {
        lock.withLock { () -> (@Sendable () -> Void)? in
            defer { meanwhileCopying = nil }
            return meanwhileCopying
        }?()
        let answer = lock.withLock {
            recordedQueries.append(query)
            recordedThreads.append(Thread.isMainThread)
            return forced.removeValue(forKey: .copy)
        }
        return answer ?? kept.copyData(matching: query)
    }

    func delete(matching query: [String: Any]) -> OSStatus {
        lock.withLock { () -> (@Sendable () -> Void)? in
            defer { meanwhileDeleting = nil }
            return meanwhileDeleting
        }?()
        let answer = lock.withLock {
            recordedDeletes.append(query)
            recordedThreads.append(Thread.isMainThread)
            return forced.removeValue(forKey: .delete)
        }
        return answer?.status ?? kept.delete(matching: query)
    }
}
