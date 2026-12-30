import Core
import NIOCore

/// Finds out who opened a connection: once, holding up its traffic briefly at most.
final class SourceLookup {
    private(set) var source: Source?
    private var connection: ClientConnection
    private let eventLoop: any EventLoop
    private let resolver: SourceResolver
    private var started = false
    private var waiting: [Int: (Source) -> Void] = [:]
    private var nextID = 0
    private var waitedOnce = false

    init(_ connection: ClientConnection, eventLoop: any EventLoop, resolver: @escaping SourceResolver) {
        self.connection = connection
        self.eventLoop = eventLoop
        self.resolver = resolver
    }

    func start(userAgent: String? = nil) {
        guard !started else { return }
        started = true
        connection.userAgent = userAgent
        let connection = connection, resolver = resolver, eventLoop = eventLoop
        let bound = NIOLoopBound(self, eventLoop: eventLoop)
        Task {
            let source = await resolver(connection)
            eventLoop.execute { bound.value.resolved(source) }
        }
    }

    private func resolved(_ source: Source) {
        self.source = source
        let actions = waiting.sorted { $0.key < $1.key }.map(\.value)
        waiting = [:]
        for action in actions { action(source) }
    }

    /// Runs `action` as soon as the source is known, in order.
    func whenKnown(_ action: @escaping (Source) -> Void) {
        if let source { return action(source) }
        waiting[nextID] = action
        nextID += 1
    }

    /// Like `wait` the first time. Later calls continue at once, known or not.
    func waitOnce(_ limit: TimeAmount, _ action: @escaping (Source?) -> Void) {
        if waitedOnce { return action(source) }
        waitedOnce = true
        wait(limit, action)
    }

    /// Like `whenKnown`, but gives up after `limit` and continues with nil.
    func wait(_ limit: TimeAmount, _ action: @escaping (Source?) -> Void) {
        if let source { return action(source) }
        let id = nextID
        nextID += 1
        let timer = eventLoop.assumeIsolated().scheduleTask(in: limit) {
            if self.waiting.removeValue(forKey: id) != nil { action(nil) }
        }
        waiting[id] = { source in
            timer.cancel()
            action(source)
        }
    }
}
