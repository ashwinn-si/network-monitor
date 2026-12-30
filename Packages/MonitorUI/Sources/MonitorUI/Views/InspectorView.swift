import AppKit
import Core
import SwiftUI

struct InspectorView: View {
    let window: WindowModel
    let workspace: WorkspaceModel

    var body: some View {
        let selected = workspace.list.selection.count
        Group {
            if selected > 1 {
                EmptyNote("\(selected) requests selected. Select one to see its details.")
            } else if let detail = workspace.inspector.detail, selected == 1 {
                DetailView(window: window, detail: detail)
            } else if selected == 1, workspace.inspector.isMissing {
                EmptyNote("This request is no longer stored.")
            } else if selected == 1 {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyNote("Select a request to see what was sent and what came back.")
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

private struct DetailView: View {
    let window: WindowModel
    let detail: ExchangeDetail
    @State private var side = Side.response
    @AppStorage("inspector.request") private var requestSection = RequestSection.headers
    @AppStorage("inspector.response") private var responseSection = ResponseSection.body

    enum Side: String, CaseIterable { case request = "Request", response = "Response" }

    var body: some View {
        VStack(spacing: 0) {
            SummaryBar(window: window, detail: detail)
            Divider()
            GeometryReader { space in
                if space.size.width >= 700 {
                    HStack(spacing: 0) {
                        RequestPane(window: window, detail: detail, section: $requestSection, title: "Request")
                            .frame(width: (space.size.width - 1) / 2)
                        Divider()
                        ResponsePane(window: window, detail: detail, section: $responseSection, title: "Response")
                    }
                } else {
                    VStack(spacing: 0) {
                        Picker("Side", selection: $side) { ForEach(Side.allCases, id: \.self) { Text($0.rawValue) } }
                            .pickerStyle(.segmented).labelsHidden().padding(.top, 8).padding(.horizontal, 12)
                        if side == .request { RequestPane(window: window, detail: detail, section: $requestSection, title: nil) }
                        else { ResponsePane(window: window, detail: detail, section: $responseSection, title: nil) }
                    }
                }
            }
        }
    }
}

private struct Badge: View {
    var text: String
    var color: NSColor
    init(_ text: String, _ color: NSColor) { self.text = text; self.color = color }
    var body: some View {
        Text(verbatim: text).fontWeight(.semibold).foregroundStyle(Color(nsColor: color)).lineLimit(1).fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color(nsColor: color).opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }
}

private struct SummaryBar: View {
    let window: WindowModel
    let detail: ExchangeDetail

    var body: some View {
        let s = detail.summary
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Badge(s.method, Palette.method(s.method))
                Badge(s.statusDescription, Palette.status(s))
                Text(verbatim: facts).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(facts)
                Spacer(minLength: 0)
                Menu("Copy") {
                    Button("URL") { Pasteboard.copy(s.url) }
                    Button("cURL Command") { window.copyCurl(s.id) }
                    Divider()
                    Button("Request Headers") { Pasteboard.copy(text(detail.requestHeaders)) }
                    Button("Response Headers") { Pasteboard.copy(text(detail.responseHeaders)) }.disabled(detail.responseHeaders.isEmpty)
                    Divider()
                    Button("Request Body") { copy(detail.requestBody, detail.requestHeaders) }.disabled(isEmpty(detail.requestBody))
                    Button("Response Body") { copy(detail.responseBody, detail.responseHeaders) }.disabled(isEmpty(detail.responseBody))
                }
                .fixedSize().controlSize(.small)
            }
            Text(address(s)).font(.system(size: 13, design: .monospaced)).lineLimit(2).truncationMode(.middle)
                .textSelection(.enabled).help(String(s.url.prefix(2000))).accessibilityLabel("URL")
            if s.state == .tlsFailed || s.state == .failed || s.state == .aborted { problem(s) }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    /// The host stands out; it answers "who is this going to?".
    private func address(_ s: ExchangeSummary) -> AttributedString {
        var text = AttributedString(String(s.url.prefix(4000)))
        if let host = text.range(of: s.host) { text[host].font = .system(size: 13, weight: .semibold, design: .monospaced) }
        return text
    }

    @ViewBuilder private func problem(_ s: ExchangeSummary) -> some View {
        let settings = window.store.status.settings
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label {
                Text(verbatim: s.error ?? (s.state == .aborted ? "The connection was closed before the response finished." : "The request failed."))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } icon: { Image(systemName: "exclamationmark.triangle") }
            Spacer(minLength: 0)
            if s.state == .tlsFailed {
                if settings.isPassthrough(s.host) {
                    Text("New connections to this host are not decrypted.").foregroundStyle(.secondary)
                    if settings.passthroughHosts.contains(where: { $0.caseInsensitiveCompare(s.host) == .orderedSame }) {
                        Button("Decrypt Again") { window.setPassthrough(s.host, false) }.controlSize(.small)
                    }
                } else {
                    Button("Don’t Decrypt This Host") { window.setPassthrough(s.host, true) }.controlSize(.small)
                        .help("Lets this host work normally. Its requests will no longer be readable here.")
                }
            }
        }
        .font(.callout)
    }

    private var facts: String {
        let s = detail.summary
        var facts: [String] = []
        if let duration = s.duration { facts.append(Format.duration(duration)) }
        if let size = s.responseSize { facts.append("\(Format.bytes(size)) received") }
        if s.requestSize > 0 { facts.append("\(Format.bytes(s.requestSize)) sent") }
        facts.append(Format.time(s.startedAt))
        if s.modified { facts.append("Changed by a cookie rule") }
        var from = s.source.name
        if let tab = s.tabID { from += ", " + window.store.tabName(sourceID: s.source.id, tabID: tab) }
        facts.append(from)
        if let version = detail.httpVersion { facts.append(version) }
        return facts.joined(separator: "  ·  ")
    }

    private func text(_ headers: [Header]) -> String { headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n") }
    private func isEmpty(_ body: Core.Body?) -> Bool { body?.data.isEmpty ?? true }
    private func copy(_ body: Core.Body?, _ headers: [Header]) {
        if let body { window.copyBody(body, contentType: HTTPParsing.value("content-type", in: headers)) }
    }
}

private enum RequestSection: String, CaseIterable { case headers = "Headers", query = "Query", cookies = "Cookies", body = "Body" }
private enum ResponseSection: String, CaseIterable { case headers = "Headers", cookies = "Cookies", body = "Body", messages = "Messages", timing = "Timing" }

/// Title on the left, sections on the right.
private struct PaneHeader<Section: Hashable & RawRepresentable>: View where Section.RawValue == String {
    var title: String?
    var sections: [Section]
    @Binding var selection: Section
    var badge: (Section) -> Int

    var body: some View {
        HStack(spacing: 10) {
            if let title { Text(title).font(.headline).accessibilityAddTraits(.isHeader) }
            Spacer(minLength: 0)
            Picker("Section", selection: $selection) {
                ForEach(sections, id: \.self) { section in
                    let count = badge(section)
                    Text(verbatim: count > 0 ? "\(section.rawValue) \(count)" : section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }
}

private struct RequestPane: View {
    let window: WindowModel
    let detail: ExchangeDetail
    @Binding var section: RequestSection
    var title: String?

    var body: some View {
        let query = HTTPParsing.query(detail.summary.path)
        let cookies = HTTPParsing.requestCookies(detail.requestHeaders)
        VStack(spacing: 0) {
            PaneHeader(title: title, sections: RequestSection.allCases, selection: $section) {
                switch $0 {
                case .headers: detail.requestHeaders.count
                case .query: query.count
                case .cookies: cookies.count
                case .body: 0
                }
            }
            Divider()
            switch section {
            case .headers: FieldList(fields: HTTPParsing.fields(detail.requestHeaders), empty: detail.summary.state == .tlsFailed ? "The connection could not be decrypted, so there are no headers." : "No headers")
            case .query: FieldList(fields: query, empty: "No query parameters")
            case .cookies: FieldList(fields: cookies, empty: "No cookies were sent")
            case .body:
                BodyView(window: window, content: detail.requestBody, headers: detail.requestHeaders, key: "\(detail.id)-request",
                         fileName: "request", empty: "This request has no body")
            }
        }
    }
}

private struct ResponsePane: View {
    let window: WindowModel
    let detail: ExchangeDetail
    @Binding var section: ResponseSection
    var title: String?

    var body: some View {
        let cookies = HTTPParsing.responseCookies(detail.responseHeaders)
        let isSocket = detail.summary.type == .websocket || !detail.messages.isEmpty
        // The remembered section may not exist for this request.
        let shown: ResponseSection = isSocket ? (section == .body ? .messages : section) : (section == .messages ? .body : section)
        VStack(spacing: 0) {
            PaneHeader(title: title, sections: ResponseSection.allCases.filter { $0 != (isSocket ? .body : .messages) },
                       selection: Binding(get: { shown }, set: { section = $0 })) {
                switch $0 {
                case .headers: detail.responseHeaders.count
                case .cookies: cookies.count
                case .messages: detail.messages.count
                case .body, .timing: 0
                }
            }
            Divider()
            switch shown {
            case .headers: FieldList(fields: HTTPParsing.fields(detail.responseHeaders), empty: pending ?? "No headers")
            case .cookies: SetCookieList(cookies: cookies)
            case .body:
                BodyView(window: window, content: detail.responseBody, headers: detail.responseHeaders, key: "\(detail.id)-response",
                         fileName: fileName, empty: pending ?? "This response has no body")
            case .messages: MessagesView(window: window, messages: detail.messages)
            case .timing: TimingView(detail: detail)
            }
        }
    }

    private var pending: String? {
        switch detail.summary.state {
        case .pending: "Waiting for the response…"
        case .failed, .tlsFailed: "There was no response."
        case .aborted, .complete: nil
        }
    }

    private var fileName: String {
        let path = detail.summary.path.prefix { $0 != "?" && $0 != "#" }
        let last = path.split(separator: "/").last.map(String.init) ?? ""
        let safe = (last.removingPercentEncoding ?? last).filter { $0 != "/" && $0 != ":" && !$0.isNewline }.prefix(100)
        return safe.isEmpty || safe.hasPrefix(".") ? "response" : String(safe)
    }
}

private struct SetCookieList: View {
    var cookies: [SetCookie]
    var body: some View {
        if cookies.isEmpty { EmptyNote("No cookies were set") } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(cookies) { cookie in
                        FieldRow(name: cookie.name, value: cookie.value, detail: cookie.attributes.isEmpty ? "Session cookie" : cookie.attributes.joined(separator: "  ·  "))
                        Divider()
                    }
                }
            }
        }
    }
}

private struct TimingView: View {
    let detail: ExchangeDetail

    private struct Phase: Identifiable { var id: String; var start: Double; var end: Double }

    private var phases: [Phase] {
        let total = detail.summary.duration
        var phases: [Phase] = []
        let sent = detail.requestSent
        if let sent { phases.append(Phase(id: "Connect and send", start: 0, end: sent)) }
        if let first = detail.firstByte {
            phases.append(Phase(id: "Wait for server", start: sent ?? 0, end: first))
            if let total { phases.append(Phase(id: "Download", start: first, end: total)) }
        }
        return phases
    }

    var body: some View {
        let phases = phases
        let length = max(detail.summary.duration ?? phases.last?.end ?? 0, 0.000_001)
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                ForEach(phases) { phase in
                    GridRow {
                        Text(phase.id)
                        GeometryReader { space in
                            Rectangle().fill(.secondary)
                                .frame(width: max(2, space.size.width * min(1, max(0, phase.end - phase.start) / length)))
                                .offset(x: space.size.width * min(1, phase.start / length))
                        }
                        .frame(height: 8).accessibilityHidden(true)
                        Text(Format.duration(phase.end - phase.start)).monospacedDigit().gridColumnAlignment(.trailing)
                    }
                }
                if !phases.isEmpty { Divider() }
                GridRow {
                    Text("Total").fontWeight(.semibold)
                    Color.clear.frame(height: 1)
                    Text(Format.duration(detail.summary.duration)).fontWeight(.semibold).monospacedDigit().gridColumnAlignment(.trailing)
                }
                GridRow {
                    Text("Started")
                    Text(detail.summary.startedAt.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary).gridCellColumns(2)
                }
            }
            .padding(12)
        }
    }
}

private struct MessagesView: View {
    let window: WindowModel
    var messages: [WSMessage]
    @State private var selection: WSMessage.ID?
    @State private var split = 0.5
    private static let limit = 1000

    var body: some View {
        if messages.isEmpty { EmptyNote("No messages yet") } else {
            let selected = messages.last { $0.id == selection }
            SplitPanes(fraction: $split, minTop: 60, minBottom: 80, showsBottom: selected != nil) {
                VStack(spacing: 0) {
                    if messages.count > Self.limit {
                        Text("Showing the last \(Self.limit) of \(messages.count) messages.").font(.callout).foregroundStyle(.secondary).padding(6)
                    }
                    List(messages.suffix(Self.limit), selection: $selection) { message in
                        HStack(spacing: 8) {
                            Image(systemName: message.direction == .sent ? "arrow.up" : "arrow.down").foregroundStyle(.secondary)
                                .accessibilityLabel(message.direction == .sent ? "Sent" : "Received")
                            Text(verbatim: preview(message)).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                            Spacer(minLength: 0)
                            Text(verbatim: "\(Format.bytes(message.body.size))   \(Format.time(message.at))").font(.callout).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                        }
                    }
                    .listStyle(.plain).environment(\.defaultMinListRowHeight, 22)
                }
            } bottom: {
                if let message = selected {
                    BodyView(window: window, content: message.body, headers: message.isText ? [Header("Content-Type", "text/plain")] : [],
                             key: message.id.uuidString, fileName: "message", empty: "Empty message")
                }
            }
        }
    }

    private func preview(_ message: WSMessage) -> String {
        guard message.isText else { return "Binary" }
        return String(decoding: message.body.data.prefix(300), as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
    }
}

/// Shows a body in the clearest way available, with the raw text and bytes one click away.
struct BodyView: View {
    let window: WindowModel
    var content: Core.Body?
    var headers: [Header]
    var key: String
    var fileName: String
    var empty: String
    @State private var prepared: (key: String, content: BodyContent)?
    @State private var mode: BodyMode?
    @State private var selectedNode: JSONNode?

    private var contentType: String? { HTTPParsing.value("content-type", in: headers) }

    var body: some View {
        if let content, !content.data.isEmpty {
            // Comparing sizes avoids comparing megabytes on the main thread.
            let version = "\(key)-\(content.data.count)-\(content.size)-\(contentType ?? "")"
            VStack(spacing: 0) {
                if let prepared, prepared.key.hasPrefix(key) { ready(prepared.content, content) }
                else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .task(id: version) {
                let new = await BodyContent.prepare(content, contentType: contentType)
                guard !Task.isCancelled else { return }
                selectedNode = nil
                prepared = (version, new)
            }
        } else if let content, content.size > 0 {
            EmptyNote("The body (\(Format.bytes(content.size))) was not kept.")
        } else {
            EmptyNote(empty)
        }
    }

    @ViewBuilder private func ready(_ shown: BodyContent, _ content: Core.Body) -> some View {
        let current = mode.flatMap { shown.modes.contains($0) ? $0 : nil } ?? shown.modes.first ?? .hex
        HStack(spacing: 8) {
            if shown.modes.count > 1 {
                Picker("Show as", selection: Binding(get: { current }, set: { mode = $0 })) {
                    ForEach(shown.modes) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            Text(verbatim: [contentType?.split(separator: ";").first.map(String.init), Format.bytes(content.size)].compactMap { $0 }.joined(separator: "  ·  "))
                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            Button("Copy Body", systemImage: "doc.on.doc") { window.copyBody(content, contentType: contentType) }
                .labelStyle(.iconOnly).help("Copy body").disabled(shown.text.isEmpty)
            Button("Save Body…", systemImage: "square.and.arrow.down") { window.saveBody(content, suggestedName: fileName) }
                .labelStyle(.iconOnly).help("Save body to a file")
        }
        .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 6)
        ForEach(shown.notes + (current == .text ? [shown.textNote].compactMap { $0 } : []), id: \.self) { note in
            Label { Text(verbatim: note) } icon: { Image(systemName: "info.circle") }
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        Divider()
        switch current {
        case .tree:
            if let json = shown.json {
                JSONTreeView(root: json) { selectedNode = $0 }
                if let node = selectedNode, node.kind == .string, node.text.utf8.count > 40 {
                    Divider()
                    // The table cuts long strings short; the selected one is shown in full.
                    ScrollView {
                        Text(verbatim: String(node.text.prefix(8000))).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                    .frame(height: 72)
                }
            }
        case .form: FieldList(fields: shown.fields, empty: "No fields")
        case .image:
            if let image = shown.image {
                VStack(spacing: 6) {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFit()
                        .frame(maxWidth: min(shown.imageSize.width, 1600), maxHeight: min(shown.imageSize.height, 1600))
                        .accessibilityElement().accessibilityLabel("Image preview")
                    Text(verbatim: "\(Int(shown.imageSize.width)) × \(Int(shown.imageSize.height)) pixels").font(.callout).foregroundStyle(.secondary)
                }
                .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .text: PlainTextView(text: shown.text, label: "Body text")
        case .hex:
            PlainTextView(text: shown.hex, label: "Body bytes", wraps: false)
            if content.data.count > BodyContent.hexLimit {
                Text(verbatim: "Showing the first \(Format.bytes(BodyContent.hexLimit)).").font(.callout).foregroundStyle(.secondary).padding(4)
            }
        }
    }
}
