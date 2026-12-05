import Foundation

protocol UsageDiscoveryWatching: AnyObject, Sendable {
    var isWatching: Bool { get }
    func stop()
}

extension FileChangeObserver: UsageDiscoveryWatching {}

/// FSEvents may wait in native parent-directory registration. It is an
/// optimization, so it must never own the usage actor's ability to read or stop.
final class UsageDiscoveryObservation: @unchecked Sendable {
    typealias Factory = @Sendable ([String], @escaping @Sendable (FileChanges) -> Void) -> any UsageDiscoveryWatching
    private struct Request { var revision: Int; var paths: [String] }
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let factory: Factory
    private let onChange: @Sendable (FileChanges) -> Void
    private var pending: Request?
    private var revision = 0
    private var running = false
    private var stopped = false
    private var watching = false
    // Only the registration queue accesses the native observer.
    private var observer: (any UsageDiscoveryWatching)?

    init(queue: DispatchQueue = DispatchQueue(label: "com.aibro.usage-observation", qos: .utility),
         factory: @escaping Factory = { FileChangeObserver(paths: $0, onChange: $1) },
         onChange: @escaping @Sendable (FileChanges) -> Void) {
        self.queue = queue; self.factory = factory; self.onChange = onChange
    }

    var isWatching: Bool { lock.withLock { watching } }

    func update(paths: [String]) {
        let schedule = lock.withLock {
            guard !stopped else { return false }
            revision += 1
            pending = Request(revision: revision, paths: paths)
            watching = false
            guard !running else { return false }
            running = true
            return true
        }
        if schedule { queue.async { self.registerPending() } }
    }

    func stop() {
        let schedule = lock.withLock {
            guard !stopped else { return false }
            stopped = true; revision += 1; pending = nil; watching = false
            guard !running else { return false }
            running = true
            return true
        }
        if schedule { queue.async { self.registerPending() } }
    }

    private func registerPending() {
        while true {
            let (request, mustStop): (Request?, Bool) = lock.withLock {
                let next = stopped ? nil : pending
                pending = nil
                if next == nil { running = false }
                return (next, stopped)
            }
            if mustStop { observer?.stop(); observer = nil }
            guard let request else { return }
            observer?.stop(); observer = nil
            guard !request.paths.isEmpty else { continue }
            let candidate = factory(request.paths) { [weak self] changes in
                guard let self, self.lock.withLock({ !self.stopped && self.watching && self.revision == request.revision }) else { return }
                self.onChange(changes)
            }
            let accepted = lock.withLock {
                guard !stopped, revision == request.revision else { return false }
                watching = candidate.isWatching
                return true
            }
            if accepted { observer = candidate } else { candidate.stop() }
        }
    }

    deinit { observer?.stop() }
}
