import Core
import SwiftUI

struct CookiesView: View {
    let window: WindowModel
    @Bindable var workspace: WorkspaceModel
    @Environment(\.undoManager) private var undo
    @FocusState private var tableFocused: Bool
    @AppStorage("split.cookies") private var split = 0.68

    var body: some View {
        @Bindable var model = workspace.cookies
        let rules = window.store.rules.filter { workspace.scope.isAffected(by: $0) }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SearchField(text: $model.search, prompt: "Search cookies", focusRequest: workspace.searchRequest) { tableFocused = true }
                    .frame(minWidth: 120, maxWidth: 260)
                Text(verbatim: model.cookies.count == model.scopeCount ? count(model.scopeCount) : "\(model.cookies.count) of \(count(model.scopeCount))")
                    .font(.callout).foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 0)
                actions(model.selected)
            }
            .controlSize(.regular).padding(.horizontal, 12).padding(.vertical, 8)
            if let note {
                Label { Text(verbatim: note) } icon: { Image(systemName: "info.circle") }
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            SplitPanes(fraction: $split, minTop: 140, minBottom: 100) { table(model) } bottom: {
                RulesView(window: window, workspace: workspace, rules: rules, undo: undo)
            }
        }
        .onAppear { model.refresh() }
        .onChange(of: window.store.cookiesRevision) { model.refresh() }
        .sheet(item: $workspace.ruleDraft) { draft in RuleEditor(window: window, draft: draft).background(AllowsQuitting()) }
    }

    private func count(_ n: Int) -> String { n == 1 ? "1 cookie" : "\(n.formatted()) cookies" }

    private var note: String? {
        guard case .scope(let scope) = workspace.scope, case .tab = scope else { return nil }
        let name = window.store.sourceName(scope.sourceID)
        return scope.isBackground ? "Cookies in \(name) that no tab has used so far."
            : "Only cookies this tab used are listed. \(name) shares its cookies between all tabs."
    }

    @ViewBuilder private func actions(_ cookie: CookieRecord?) -> some View {
        Group {
            Button("Edit Value…") { edit(.override, cookie) }.help("Send a different value from now on")
            Button("Block…") { edit(.block, cookie) }.help("Stop this cookie from being sent or set")
            Button("Delete…") { edit(.expire, cookie) }.help("Delete this cookie from the \(cookie?.source.kind.noun ?? "browser")")
            Menu("Copy") { copyButtons(cookie) }.fixedSize()
        }
        .disabled(cookie == nil)
    }

    @ViewBuilder private func copyButtons(_ cookie: CookieRecord?) -> some View {
        if let cookie {
            Button("Copy Value") { Pasteboard.copy(cookie.value) }
            Button("Copy Name and Value") { Pasteboard.copy("\(cookie.name)=\(cookie.value)") }
        }
    }

    private func edit(_ action: CookieRule.Action, _ cookie: CookieRecord?) {
        if let cookie { workspace.ruleDraft = window.draft(action, for: cookie, in: workspace.scope) }
    }

    private func table(_ model: CookiesModel) -> some View {
        @Bindable var model = model
        return Table(model.cookies, selection: $model.selection, sortOrder: $model.sort) {
            TableColumn("Domain", value: \.domain) { Text(verbatim: $0.domain + ($0.path == "/" ? "" : $0.path)).help($0.domain + $0.path) }.width(min: 90, ideal: 150)
            TableColumn("Name", value: \.name) { Text(verbatim: $0.name).fontWeight(.medium).help($0.name) }.width(min: 80, ideal: 130)
            TableColumn("Value", value: \.value) {
                Text(verbatim: String($0.value.prefix(300))).font(.system(size: 12, design: .monospaced)).help(String($0.value.prefix(2000)))
            }.width(min: 90, ideal: 140)
            TableColumn("Expires") { Text(expiry($0)).foregroundStyle(.secondary) }.width(min: 70, ideal: 90)
            TableColumn("Flags") { Text(flags($0)).foregroundStyle(.secondary).help(flags($0)) }.width(min: 80, ideal: 200)
            if workspace.scope == .all {
                TableColumn("Source", value: \.source.name) { Text(verbatim: $0.source.name) }.width(min: 60, ideal: 90)
            }
        }
        .focused($tableFocused)
        .contextMenu(forSelectionType: CookieRecord.ID.self) { ids in
            if ids.count == 1, let cookie = model.cookies.first(where: { ids.contains($0.id) }) {
                Button("Edit Value…") { edit(.override, cookie) }
                Button("Block…") { edit(.block, cookie) }
                Button("Delete from \(cookie.source.kind.noun.capitalized)…") { edit(.expire, cookie) }
                Divider()
                copyButtons(cookie)
            }
        } primaryAction: { ids in
            if ids.count == 1 { edit(.override, model.cookies.first { ids.contains($0.id) }) }
        }
        .onCopyCommand {
            guard let cookie = model.selected else { return [] }
            return [NSItemProvider(object: "\(cookie.name)=\(cookie.value)" as NSString)]
        }
        .overlay {
            if model.cookies.isEmpty { EmptyNote(model.scopeCount == 0 ? "No cookies seen yet" : "No matching cookies").allowsHitTesting(false) }
        }
    }

    private func expiry(_ cookie: CookieRecord) -> String {
        guard cookie.attributesKnown else { return "Unknown" }
        guard let date = cookie.expires else { return "Session" }
        return date < Date() ? "Expired" : date.formatted(date: .abbreviated, time: .omitted)
    }

    private func flags(_ cookie: CookieRecord) -> String {
        guard cookie.attributesKnown else { return "Unknown" }
        let flags = [cookie.secure ? "Secure" : nil, cookie.httpOnly ? "HttpOnly" : nil, cookie.sameSite.map { "SameSite=\($0)" }].compactMap { $0 }
        return flags.isEmpty ? "None" : flags.joined(separator: ", ")
    }
}

private struct RulesView: View {
    let window: WindowModel
    let workspace: WorkspaceModel
    var rules: [CookieRule]
    var undo: UndoManager?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Cookie Rules").font(.headline).padding(.horizontal, 12).padding(.vertical, 7).accessibilityAddTraits(.isHeader)
            Divider()
            if rules.isEmpty {
                EmptyNote("No rules. Select a cookie above to edit, block or delete it.")
            } else {
                List(rules) { rule in
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(get: { rule.enabled }, set: { var new = rule; new.enabled = $0; window.store.api.saveCookieRule(new) })) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: title(rule)).lineLimit(1)
                                Text(verbatim: detail(rule)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .toggleStyle(.checkbox)
                        Spacer(minLength: 0)
                        Button("Edit…") { edit(rule) }
                        Button("Remove") { window.delete(rule, undo: undo) }
                    }
                    .controlSize(.small)
                }
                .listStyle(.plain)
            }
        }
    }

    private func edit(_ rule: CookieRule) {
        let scope = workspace.scope.workspace
        workspace.ruleDraft = RuleDraft(rule: rule, isNew: false, sourceID: rule.sourceID ?? scope?.sourceID, tabID: rule.tabID ?? scope?.tabID)
    }

    private func title(_ rule: CookieRule) -> String {
        switch rule.action {
        case .block: "Block \(rule.name)"
        case .override: "Send \(rule.name) = \((rule.value ?? "").prefix(200))"
        case .expire: "Delete \(rule.name) from the browser"
        }
    }

    private func detail(_ rule: CookieRule) -> String {
        var place = "Everywhere"
        if let source = rule.sourceID {
            place = window.store.sourceName(source)
            if let tab = rule.tabID { place += ", " + window.store.tabName(sourceID: source, tabID: tab) }
        }
        var text = "\(rule.domain)\(rule.path ?? "")  ·  \(place)"
        if rule.action == .expire { text += rule.enabled ? "  ·  Waiting for the site’s next response" : "  ·  Off. It switches itself off once sent." }
        return text
    }
}

private struct RuleEditor: View {
    let window: WindowModel
    @State var draft: RuleDraft
    @State private var reach: Reach
    @Environment(\.dismiss) private var dismiss
    @FocusState private var valueFocused: Bool

    enum Reach: Hashable { case tab, source, everywhere }

    init(window: WindowModel, draft: RuleDraft) {
        self.window = window
        _draft = State(initialValue: draft)
        _reach = State(initialValue: draft.rule.tabID != nil ? .tab : draft.rule.sourceID != nil ? .source : .everywhere)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $draft.rule.name)
                TextField("Domain", text: $draft.rule.domain)
                TextField("Path", text: Binding(get: { draft.rule.path ?? "" }, set: { draft.rule.path = $0.isEmpty ? nil : $0 }), prompt: Text("Any"))
                if draft.rule.action == .override {
                    TextField("Value", text: Binding(get: { draft.rule.value ?? "" }, set: { draft.rule.value = $0 }), axis: .vertical).lineLimit(2...6).focused($valueFocused)
                }
                Picker("Applies to", selection: $reach) {
                    if let source = draft.sourceID, let tab = draft.tabID {
                        Text(verbatim: "This tab (\(window.store.tabName(sourceID: source, tabID: tab)))").tag(Reach.tab)
                    }
                    if let source = draft.sourceID {
                        Text(verbatim: "This \(noun) (\(window.store.sourceName(source)))").tag(Reach.source)
                    }
                    Text("Every browser, app and device").tag(Reach.everywhere)
                }
                .pickerStyle(.radioGroup)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.isNew ? verb : "Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty || domain.isEmpty)
            }
        }
        .padding(20).frame(width: 460)
        .onAppear { valueFocused = draft.rule.action == .override }
    }

    private var name: String { draft.rule.name.trimmingCharacters(in: .whitespaces) }
    private var domain: String {
        draft.rule.domain.trimmingCharacters(in: .whitespaces).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
    private var noun: String { draft.sourceID.flatMap { window.store.source($0)?.source.kind.noun } ?? "browser" }

    private var title: String {
        switch draft.rule.action {
        case .override: "Edit Cookie Value"
        case .block: "Block Cookie"
        case .expire: "Delete Cookie from \(noun.capitalized)"
        }
    }
    private var verb: String {
        switch draft.rule.action {
        case .override: "Use This Value"
        case .block: "Block"
        case .expire: "Delete"
        }
    }
    private var explanation: String {
        switch draft.rule.action {
        case .override: "Requests will carry this value instead of the real one. The cookie stored in the \(noun) does not change."
        case .block: "The cookie is removed from requests, and the site can’t set it again. The copy stored in the \(noun) stays."
        case .expire: "The \(noun) deletes the cookie when this site next responds, so reload the page to finish. A site can set it again later."
        }
    }

    private func save() {
        var rule = draft.rule
        rule.name = name
        rule.domain = domain
        rule.sourceID = reach == .everywhere ? nil : draft.sourceID
        rule.tabID = reach == .tab ? draft.tabID : nil
        if draft.isNew { rule.enabled = true }
        window.store.api.saveCookieRule(rule)
        dismiss()
    }
}
