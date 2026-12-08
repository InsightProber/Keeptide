import Foundation
@testable import Keeptide

/// The providers' lists as a test says them, which records who was asked with which key. What `whileListing` gives
/// runs as the next list is being read, before it is given, so that a test can change things at that moment.
final class ProvidersStandIn: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [ProviderPreset.ID: Result<[RemoteModel], any Error>] = [:]
    private var recorded: [(provider: ProviderPreset.ID, key: String)] = []
    private var meanwhile: (@Sendable () async -> Void)?

    var asked: [(provider: ProviderPreset.ID, key: String)] { lock.withLock { recorded } }

    /// Gives `result` for each list `provider` is asked for from now on; until then, a list of no models.
    func answer(_ provider: ProviderPreset.ID, with result: Result<[RemoteModel], any Error>) {
        lock.withLock { answers[provider] = result }
    }

    /// Runs `action` as the next list is read, once.
    func whileListing(_ action: @escaping @Sendable () async -> Void) {
        lock.withLock { meanwhile = action }
    }

    var list: ModelLister {
        { provider, key in
            let (answer, meanwhile) = self.lock.withLock {
                self.recorded.append((provider, key.value))
                defer { self.meanwhile = nil }
                return (self.answers[provider], self.meanwhile)
            }
            await meanwhile?()
            return try (answer ?? .success([])).get()
        }
    }
}

/// A clock a test sets.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date) {
        value = start
    }

    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A moment one side says has come, from any thread, and the other waits for.
struct Signal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    func give() {
        continuation.yield()
    }

    /// Waits until the moment comes, or ten seconds pass; whether it came.
    func wait() async -> Bool {
        let stream = stream
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return false
            }
            let came = await group.next() ?? false
            group.cancelAll()
            return came
        }
    }
}
