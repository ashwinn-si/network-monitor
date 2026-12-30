import Core
import Foundation
import NIOCore

/// Holds everything captured, in memory only, and reports changes in batches.
final class CaptureStore: Sendable {
    struct State {
        var records: [UUID: ExchangeRecord] = [:]
        /// Arrival order.
        var order = CircularBuffer<UUID>()
        var cost = 0
        var nextSeq = 1
        var maxExchanges: Int
        var paused = false
        var jar = CookieJar()
        var tabs = TabList()
        var expectsTabReports = true
        var tabCheckScheduled = false
        var tlsFailures: [String: UUID] = [:]
        /// Host and source pairs that completed a handshake, and those that hung up once during one.
        var tlsWorked = Set<String>()
        var tlsHangUps = Set<String>()
        // Changes not reported yet.
        var changed = Set<UUID>()
        var removed: [UUID] = []
        var cleared = false
        var exchangeFlushScheduled = false
        var snapshotFlushScheduled = false
        var cookiesChanged = false
        var tabsChanged = false
        var rulesChanged: [CookieRule]?
    }

    let limits: CaptureLimits
    let state: Locked<State>
    private let tabReportTimeout: TimeInterval
    private let onEvent: @Sendable (EngineEvent) -> Void
    /// Serial, so events arrive in order.
    private let queue = DispatchQueue(label: "network-monitor.events", qos: .userInitiated)

    init(maxExchanges: Int, limits: CaptureLimits, tabReportTimeout: TimeInterval, onEvent: @escaping @Sendable (EngineEvent) -> Void) {
        self.limits = limits
        self.tabReportTimeout = tabReportTimeout
        self.onEvent = onEvent
        state = Locked(State(maxExchanges: max(1, maxExchanges)))
    }

    // MARK: Exchanges

    /// Starts a row. Nil while paused; the exchange is then never recorded.
    func begin(_ make: (Int) -> ExchangeSummary, headers: HTTPFields? = nil) -> UUID? {
        change { state in
            guard !state.paused else { return nil }
            let record = ExchangeRecord(make(state.nextSeq))
            state.nextSeq += 1
            record.cost = 512 + record.detail.summary.path.utf8.count
            if let headers { record.setRequestHeaders(headers) }
            let id = record.detail.id
            state.records[id] = record
            state.order.append(id)
            state.cost += record.cost
            if let tab = record.detail.summary.tabID { state.tabs.use(tab) }
            state.changed.insert(id)
            evict(&state)
            return id
        }
    }

    func update(_ id: UUID?, _ body: (ExchangeRecord) -> Void) {
        guard let id else { return }
        change { state in
            guard let record = state.records[id] else { return }
            let before = record.cost
            body(record)
            state.cost += record.cost - before
            state.changed.insert(id)
            if record.cost > before { evict(&state) }
        }
    }

    func finish(_ id: UUID?, _ result: ExchangeState, error: String? = nil) {
        update(id) { record in
            guard record.detail.summary.state == .pending else { return }
            record.detail.summary.state = result
            record.detail.summary.error = error
            record.detail.summary.duration = Date().timeIntervalSince(record.detail.summary.startedAt)
        }
    }

    func requestBody(_ id: UUID?, _ bytes: ByteBuffer) {
        update(id) { record in
            record.cost += record.request.append(bytes, limit: self.limits.body)
            record.detail.summary.requestSize = record.request.size
        }
    }

    func responseBody(_ id: UUID?, _ bytes: ByteBuffer) {
        update(id) { record in
            record.cost += record.response.append(bytes, limit: self.limits.body)
            record.detail.summary.responseSize = record.response.size
        }
    }

    func message(_ id: UUID?, _ direction: WSMessage.Direction, _ message: WebSocketObserver.Message) {
        guard !isPaused else { return }
        update(id) { record in
            record.detail.messages.append(WSMessage(direction: direction, isText: message.isText, body: message.body))
            record.cost += message.body.data.count + 128
            if direction == .sent {
                record.detail.summary.requestSize += message.body.size
            } else {
                record.detail.summary.responseSize = (record.detail.summary.responseSize ?? 0) + message.body.size
            }
            record.messageBytes += message.body.data.count
            // Dropping a tenth at a time keeps busy sockets cheap.
            while record.detail.messages.count > self.limits.messages
                || (record.messageBytes > self.limits.messageBytes && record.detail.messages.count > 1) {
                let old = record.detail.messages.prefix(max(1, record.detail.messages.count / 10))
                let bytes = old.reduce(0) { $0 + $1.body.data.count }
                record.messageBytes -= bytes
                record.cost -= bytes + 128 * old.count
                record.detail.messages.removeFirst(old.count)
            }
        }
    }

    func setSource(_ id: UUID?, _ source: Source) {
        update(id) { $0.detail.summary.source = source }
    }

    func exchanges() -> [ExchangeSummary] {
        state.with { state in state.order.compactMap { state.records[$0]?.detail.summary } }
    }

    func detail(_ id: UUID) -> ExchangeDetail? {
        guard let found = state.with({ state in
            state.records[id].map { ($0.detail, $0.request, $0.response, $0.requestEncodings, $0.responseEncodings) }
        }) else { return nil }
        // Decoding can take a while, so it happens outside the lock.
        var detail = found.0
        detail.requestBody = found.1.body(encodings: found.3, keep: limits.body)
        detail.responseBody = found.2.body(encodings: found.4, keep: limits.body)
        return detail
    }

    /// Forgets the traffic. Cookies stay: they describe the browser, not single requests.
    func clear() {
        change { state in
            state.records.removeAll()
            state.order.removeAll()
            state.tlsFailures.removeAll()
            state.tlsHangUps.removeAll()
            state.cost = 0
            state.changed.removeAll()
            state.removed.removeAll()
            state.cleared = true
            if state.tabs.unuseAll() { state.tabsChanged = true }
        }
    }

    var isPaused: Bool {
        get { state.with { $0.paused } }
        set { state.with { $0.paused = newValue } }
    }

    func setMaxExchanges(_ count: Int) {
        change { state in
            state.maxExchanges = max(1, count)
            evict(&state)
        }
    }

    private func evict(_ state: inout State) {
        while state.order.count > state.maxExchanges || (state.cost > limits.total && state.order.count > 1) {
            forget(state.order.removeFirst(), &state)
        }
    }

    /// `id` must be out of `order` already.
    private func forget(_ id: UUID, _ state: inout State) {
        guard let record = state.records.removeValue(forKey: id) else { return }
        state.cost -= record.cost
        state.changed.remove(id)
        state.removed.append(id)
        if record.detail.summary.state == .tlsFailed {
            state.tlsFailures[Self.failureKey(record.detail.summary.host, record.detail.summary.source.id)] = nil
        }
        if let tab = record.detail.summary.tabID, state.tabs.unuse(tab) { state.tabsChanged = true }
    }

    // MARK: Client TLS failures

    /// One row per host and source; repeats only raise its count.
    /// - Parameter silent: the client just hung up. Browsers do that to spare connections, so it only
    ///   counts for hosts that never worked, and from the second time on.
    func tlsFailure(host: String, port: Int, source: Source, reason: String, silent: Bool) {
        let key = Self.failureKey(host, source.id)
        if silent {
            let counts = state.with { state in
                if state.paused || state.tlsWorked.contains(key) { return false }
                if state.tlsHangUps.count >= Self.tlsMemory { state.tlsHangUps.removeAll() }
                return !state.tlsHangUps.insert(key).inserted
            }
            guard counts else { return }
        }
        let known = state.with { state in state.tlsFailures[key].flatMap { state.records[$0] == nil ? nil : $0 } }
        if let known, !isPaused {
            update(known) { record in
                record.attempts += 1
                if !silent { record.isGuess = false }
                record.detail.summary.error = "\(reason) (\(record.attempts) attempts)"
            }
            return
        }
        let id = begin { seq in
            var row = ExchangeSummary(seq: seq, source: source, method: "CONNECT", scheme: "https", host: host, port: port, path: "")
            row.state = .tlsFailed
            row.error = silent ? "\(reason) (2 attempts)" : reason
            return row
        }
        guard let id else { return }
        state.with { state in
            state.tlsFailures[key] = id
            state.records[id]?.attempts = silent ? 2 : 1
            state.records[id]?.isGuess = silent
        }
    }

    /// The host works now; a later failure is news again. A row that was only a guess was wrong.
    func tlsSucceeded(host: String, source: Source) {
        let key = Self.failureKey(host, source.id)
        change { state in
            if state.tlsWorked.count >= Self.tlsMemory { state.tlsWorked.removeAll() }
            state.tlsWorked.insert(key)
            state.tlsHangUps.remove(key)
            guard let id = state.tlsFailures.removeValue(forKey: key), state.records[id]?.isGuess == true else { return }
            state.order.removeAll { $0 == id }
            forget(id, &state)
        }
    }

    private static let tlsMemory = 10_000

    private static func failureKey(_ host: String, _ source: String) -> String { host + "|" + source }

    // MARK: Cookies and tabs

    func cookies() -> [CookieRecord] { state.with { $0.jar }.list() }
    func tabs() -> [BrowserTab] { state.with { $0.tabs.snapshot } }

    func editJar(_ body: (inout CookieJar) -> Void) {
        change { state in
            body(&state.jar)
            state.cookiesChanged = true
        }
    }

    func setTabs(instance: String, _ tabs: [BrowserTab]) {
        change { state in
            guard state.expectsTabReports else { return }
            state.tabs.replace(instance: instance, with: tabs, at: Self.awakeTime)
            state.tabsChanged = true
        }
        scheduleTabCheck()
    }

    /// While false nobody reports tabs, so silence says nothing about them.
    var expectsTabReports: Bool {
        get { state.with { $0.expectsTabReports } }
        set {
            state.with { state in
                if newValue, !state.expectsTabReports { state.tabs.restartClocks(at: Self.awakeTime) }
                state.expectsTabReports = newValue
            }
            scheduleTabCheck()
        }
    }

    /// Does not advance while the Mac sleeps, when no reports can arrive.
    private static var awakeTime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// A browser that quit or crashed simply stops reporting.
    private func scheduleTabCheck() {
        let delay = state.with { state -> TimeInterval? in
            guard state.expectsTabReports, !state.tabCheckScheduled, let oldest = state.tabs.oldestReport else { return nil }
            state.tabCheckScheduled = true
            return max(0.01, oldest + tabReportTimeout - Self.awakeTime + 0.01)
        }
        guard let delay else { return }
        queue.asyncAfter(deadline: .now() + delay) {
            self.change { state in
                state.tabCheckScheduled = false
                guard state.expectsTabReports else { return }
                if state.tabs.closeSilent(since: Self.awakeTime - self.tabReportTimeout) { state.tabsChanged = true }
            }
            self.scheduleTabCheck()
        }
    }

    func report(rules: [CookieRule]) {
        change { $0.rulesChanged = rules }
        queue.async { self.flushSnapshots(rulesOnly: true) }
    }

    // MARK: Events

    private func change<R>(_ body: (inout State) -> R) -> R {
        var exchangesDue = false, snapshotsDue = false
        let result = state.with { state in
            let result = body(&state)
            if !state.exchangeFlushScheduled, state.cleared || !state.changed.isEmpty || !state.removed.isEmpty {
                state.exchangeFlushScheduled = true
                exchangesDue = true
            }
            if !state.snapshotFlushScheduled, state.cookiesChanged || state.tabsChanged {
                state.snapshotFlushScheduled = true
                snapshotsDue = true
            }
            return result
        }
        if exchangesDue { queue.asyncAfter(deadline: .now() + 0.1) { self.flushExchanges() } }
        if snapshotsDue { queue.asyncAfter(deadline: .now() + 0.5) { self.flushSnapshots(rulesOnly: false) } }
        return result
    }

    private func flushExchanges() {
        let (cleared, removed, rows) = state.with { state in
            defer {
                state.exchangeFlushScheduled = false
                state.cleared = false
                state.removed = []
                state.changed = []
            }
            let rows = state.changed.compactMap { state.records[$0]?.detail.summary }
            return (state.cleared, state.removed, rows)
        }
        if cleared { onEvent(.cleared) }
        if !removed.isEmpty { onEvent(.removed(removed)) }
        if !rows.isEmpty { onEvent(.exchanges(rows.sorted { $0.seq < $1.seq })) }
    }

    private func flushSnapshots(rulesOnly: Bool) {
        let (rules, cookies, tabs) = state.with { state in
            let rules = state.rulesChanged
            state.rulesChanged = nil
            guard !rulesOnly else { return (rules, CookieJar?.none, [BrowserTab]?.none) }
            state.snapshotFlushScheduled = false
            let cookies = state.cookiesChanged ? state.jar : nil
            let tabs = state.tabsChanged ? state.tabs.snapshot : nil
            state.cookiesChanged = false
            state.tabsChanged = false
            return (rules, cookies, tabs)
        }
        if let rules { onEvent(.rules(rules)) }
        if let cookies { onEvent(.cookies(cookies.list())) }
        if let tabs { onEvent(.tabs(tabs)) }
    }
}
