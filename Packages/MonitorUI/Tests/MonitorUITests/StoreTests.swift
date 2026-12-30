import Core
import Foundation
import Testing
@testable import MonitorUI

@MainActor @Suite struct StoreTests {
    let api = MockMonitorAPI(backlog: 0, perSecond: 0)
    let chrome = Source(id: "app:chrome", name: "Chrome", kind: .browser)
    let slack = Source(id: "app:slack", name: "Slack", kind: .app)

    private func row(_ seq: Int, _ source: Source, tab: String? = nil, host: String = "a.example.com", path: String = "/", status: Int? = 200, type: ResourceType = .json) -> ExchangeSummary {
        var s = ExchangeSummary(seq: seq, source: source, method: seq % 2 == 0 ? "GET" : "POST", scheme: "https", host: host, port: 443, path: path)
        s.tabID = tab; s.status = status; s.type = type; s.state = status == nil ? .pending : .complete; s.responseSize = seq * 10
        return s
    }

    private func list(_ store: MonitorStore, _ scope: SidebarItem = .all) -> TrafficListModel {
        let list = TrafficListModel(store: store, scope: scope)
        list.activate()
        return list
    }

    /// Other tests share the main actor, so fixed delays would be unreliable.
    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func scopesAreSeparate() {
        let store = MonitorStore(api: api)
        store.receive(.exchanges([row(1, chrome, tab: "i-1"), row(2, chrome, tab: "i-2"), row(3, chrome), row(4, slack)]))
        store.receive(.tabs([BrowserTab(id: "i-1", sourceID: chrome.id, title: "One", url: "https://one.example.com/x")]))
        store.flush()
        func seqs(_ item: SidebarItem) -> [Int] { list(store, item).rows.map(\.summary.seq) }
        #expect(seqs(.all) == [1, 2, 3, 4])
        #expect(seqs(.scope(.source(chrome.id))) == [1, 2, 3])
        #expect(seqs(.scope(.tab(sourceID: chrome.id, tabID: "i-1"))) == [1])
        #expect(seqs(.scope(.background(sourceID: chrome.id))) == [3])
        #expect(seqs(.scope(.source(slack.id))) == [4])
        #expect(store.browsers.map(\.count) == [3] && store.apps.map(\.count) == [1])
        #expect(store.browsers[0].tabs.count == 2 && store.browsers[0].backgroundCount == 1)
        #expect(store.title(.scope(.tab(sourceID: chrome.id, tabID: "i-1"))) == "One")
    }

    @Test func cookiesAndRulesFollowTheScope() {
        var cookie = CookieRecord(source: chrome, name: "a", value: "1", domain: "x.com", attributesKnown: true, lastExchange: UUID())
        cookie.tabIDs = ["i-1"]
        let tab = SidebarItem.scope(.tab(sourceID: chrome.id, tabID: "i-1")), other = SidebarItem.scope(.tab(sourceID: chrome.id, tabID: "i-2"))
        #expect(tab.contains(cookie) && !other.contains(cookie) && SidebarItem.scope(.source(chrome.id)).contains(cookie))
        #expect(!SidebarItem.scope(.source(slack.id)).contains(cookie) && !SidebarItem.scope(.background(sourceID: chrome.id)).contains(cookie))
        let rule = CookieRule(action: .block, domain: "x.com", name: "a", sourceID: chrome.id, tabID: "i-1")
        #expect(tab.isAffected(by: rule) && !other.isAffected(by: rule) && SidebarItem.scope(.source(chrome.id)).isAffected(by: rule))
        #expect(!SidebarItem.scope(.source(slack.id)).isAffected(by: rule))
        #expect(other.isAffected(by: CookieRule(action: .block, domain: "x.com", name: "a")))
    }

    @Test func filters() {
        let store = MonitorStore(api: api)
        store.receive(.exchanges([row(1, chrome, host: "shop.example.com", path: "/Cart", status: 500), row(2, chrome, type: .image), row(3, slack, status: 404)]))
        store.flush()
        let list = list(store)
        func seqs(_ filter: TrafficFilter) -> [Int] { list.filter = filter; return list.rows.map(\.summary.seq) }
        #expect(seqs(.init(text: "post 500 cart")) == [1])
        #expect(seqs(.init(text: "404")) == [3])
        #expect(seqs(.init(type: .images)) == [2])
        #expect(seqs(.init(errorsOnly: true)) == [1, 3])
        #expect(seqs(.init(domain: "shop.example.com")) == [1])
        #expect(seqs(.init(text: "nothing")) == [] && list.scopeCount == 3)
    }

    @Test func sortCyclesBackToArrivalOrder() {
        var sort = SortOrder().clicking(.size)
        #expect(sort == SortOrder(column: .size, ascending: true))
        sort = sort.clicking(.size)
        #expect(!sort.ascending)
        #expect(sort.clicking(.size) == SortOrder() && sort.clicking(.host) == SortOrder(column: .host))
    }

    @Test func selectionSurvivesUpdatesAndLeavesWithTheRow() {
        let store = MonitorStore(api: api)
        var a = row(1, chrome, status: nil)
        store.receive(.exchanges([a, row(2, chrome)]))
        store.flush()
        let list = list(store)
        list.sort = SortOrder(column: .status)
        list.selection = [a.id]
        a.status = 503; a.state = .complete
        store.receive(.exchanges([a]))
        store.flush()
        #expect(list.selection == [a.id] && list.rows.map(\.summary.seq) == [2, 1])
        store.receive(.removed([a.id]))
        store.flush()
        #expect(list.selection.isEmpty)
    }

    @Test func eventOrderIsRespected() {
        let store = MonitorStore(api: api)
        var a = row(1, chrome)
        store.receive(.exchanges([a]))
        store.receive(.cleared)
        store.receive(.exchanges([row(2, chrome)]))
        store.flush()
        #expect(list(store).rows.map(\.summary.seq) == [2])
        store.receive(.cleared)
        store.flush()
        #expect(store.total == 0 && store.browsers.isEmpty && store.hasSeenTraffic)
        // A late "pending" does not undo a finished request.
        store.receive(.exchanges([a]))
        store.flush()
        a.state = .pending; a.status = nil
        store.receive(.exchanges([a]))
        store.flush()
        #expect(list(store).rows[0].summary.status == 200)
    }

    @Test func eventsArriveWithoutAnExplicitFlush() async throws {
        let store = MonitorStore(api: api)
        api.onEvent?(.exchanges([row(1, chrome)]))
        #expect(store.total == 0)
        try await wait { store.total == 1 }
        #expect(store.total == 1)
    }

    /// Random inserts, updates and removals: incremental lists must equal lists built from scratch.
    @Test func incrementalListsMatchFullRebuilds() {
        var random = SplitMix(state: 7)
        let store = MonitorStore(api: api)
        let lists = [list(store), list(store, .scope(.source(chrome.id))), list(store), list(store)]
        lists[1].filter = TrafficFilter(errorsOnly: true)
        lists[2].sort = SortOrder(column: .size, ascending: false)
        lists[3].sort = SortOrder(column: .host)
        lists[3].filter = TrafficFilter(text: "post")
        var live: [ExchangeSummary] = [], seq = 0
        for _ in 0..<300 {
            for _ in 0..<Int.random(in: 0...8, using: &random) {
                seq += 1
                let new = row(seq, Bool.random(using: &random) ? chrome : slack, host: "h\(seq % 5).com", status: nil)
                live.append(new)
                store.receive(.exchanges([new]))
            }
            for _ in 0..<5 where !live.isEmpty {
                let i = Int.random(in: 0..<live.count, using: &random)
                live[i].status = [200, 404, 500].randomElement(using: &random)
                live[i].state = .complete
                live[i].responseSize = Int.random(in: 0...50, using: &random)
                store.receive(.exchanges([live[i]]))
            }
            if live.count > 60 { store.receive(.removed(live.prefix(5).map(\.id))); live.removeFirst(5) }
            store.flush()
            for list in lists {
                let fresh = TrafficListModel(store: store, scope: list.scope)
                fresh.filter = list.filter
                fresh.sort = list.sort
                fresh.activate()
                #expect(list.rows.map(\.id) == fresh.rows.map(\.id))
                #expect(list.visibleBytes == fresh.visibleBytes && list.scopeCount == fresh.scopeCount && list.hosts == fresh.hosts)
                fresh.deactivate()
            }
        }
        #expect(store.total == live.count)
        #expect(store.browsers.reduce(0) { $0 + $1.count } + store.apps.reduce(0) { $0 + $1.count } == live.count)
    }

    /// 5,000 stored rows, 40 changes per batch. A batch arrives about 8 times a second.
    @Test func updatesStayFastWhenFull() {
        let store = MonitorStore(api: api)
        var live = (1...5000).map { row($0, chrome, host: "h\($0 % 50).com") }
        store.receive(.exchanges(live))
        store.flush()
        let lists = [list(store), list(store, .scope(.source(chrome.id)))]
        var seq = 5000
        let time = ContinuousClock().measure {
            for _ in 0..<100 {
                let removed = live.prefix(10).map(\.id)
                live.removeFirst(10)
                let new = (0..<10).map { _ in seq += 1; return row(seq, chrome, status: nil) }
                live += new
                for i in 4960..<4990 { live[i].responseSize = seq }
                store.receive(.exchanges(new + live[4960..<4990]))
                store.receive(.removed(removed))
                store.flush()
            }
        }
        print("Average flush with 5,000 rows: \(time / 100)")
        #expect(lists.allSatisfy { $0.rows.count == 5000 })
        #expect(time / 100 < .milliseconds(15))
    }

    @Test func ruleDraftsKeepTheirReach() {
        let window = WindowModel(store: MonitorStore(api: api))
        let cookie = CookieRecord(source: chrome, name: "a", value: "1", domain: "x.com", attributesKnown: false, lastExchange: UUID())
        let draft = window.draft(.override, for: cookie, in: .scope(.tab(sourceID: chrome.id, tabID: "i-1")))
        #expect(draft.rule.tabID == "i-1" && draft.rule.sourceID == chrome.id && draft.rule.value == "1" && draft.rule.path == nil)
        #expect(window.draft(.block, for: cookie, in: .all).rule.tabID == nil)
    }

    @Test func errorsAreShownAndUntrustedProxyAsksFirst() async throws {
        let window = WindowModel(store: MonitorStore(api: api))
        window.setSystemProxy(true)
        #expect(window.confirmsUntrustedProxy)
        api.failure = UserFacingError("The password was not accepted.")
        window.setTrusted(true)
        try await wait { window.errorMessage != nil && !window.isBusy("trust") }
        #expect(window.errorMessage == "The password was not accepted.")
        #expect(!window.isBusy("trust"))
    }
}
