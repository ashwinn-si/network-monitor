import AppKit
import Core
import SwiftUI

/// The system search field, because the down arrow has to move into the results.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var prompt: String
    var focusRequest: Int
    var onDown: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.focusRequest = focusRequest
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != prompt { field.placeholderString = prompt; field.setAccessibilityLabel(prompt) }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            field.window?.makeFirstResponder(field)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SearchField
        var focusRequest = 0
        init(_ parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.onDown()
            return true
        }
    }
}

/// Read-only text with selection and copy. Links and other detectors stay off: the text is untrusted.
struct PlainTextView: NSViewRepresentable {
    var text: String
    var label: String
    var wraps = true

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var text: String? }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.usesFindBar = true
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.drawsBackground = false
        scroll.drawsBackground = false
        view.setAccessibilityLabel(label)
        if !wraps {
            view.isHorizontallyResizable = true
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            scroll.hasHorizontalScroller = true
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard context.coordinator.text != text, let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = text
        view.string = text
        view.scrollToBeginningOfDocument(nil)
    }
}

/// Name and value pairs with real text selection. Values wrap, so nothing is hidden.
struct FieldList: View {
    var fields: [Field]
    var empty: String
    static let limit = 500

    var body: some View {
        if fields.isEmpty {
            EmptyNote(empty)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(fields.prefix(Self.limit)) { field in
                        FieldRow(name: field.name, value: field.value)
                        Divider()
                    }
                    if fields.count > Self.limit {
                        Text("Showing the first \(Self.limit) of \(fields.count).").font(.callout).foregroundStyle(.secondary).padding(10)
                    }
                }
            }
        }
    }
}

struct FieldRow: View {
    var name: String
    var value: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: name).fontWeight(.medium).foregroundStyle(.secondary)
                .frame(width: 140, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                // Laying out a huge value would block the main thread.
                Text(verbatim: value.isEmpty ? "(empty)" : String(value.prefix(8000)) + (value.utf8.count > 32_000 ? "…" : ""))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(value.isEmpty ? .secondary : .primary)
                if let detail { Text(verbatim: detail).font(.callout).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12))
        .textSelection(.enabled)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .contextMenu {
            Button("Copy Value") { Pasteboard.copy(value) }
            Button("Copy Name") { Pasteboard.copy(name) }
            Button("Copy Name and Value") { Pasteboard.copy("\(name): \(value)") }
        }
    }
}

struct EmptyNote: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(verbatim: text).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A message that stays until its cause is gone.
struct Banner<Actions: View>: View {
    var symbol: String
    var text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            actions.controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.quaternary.opacity(0.6))
    }
}

/// By default macOS refuses to quit an app while a sheet is open. Quitting is how the user gets
/// their own proxy settings back, so our sheets must never stand in the way.
struct AllowsQuitting: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.preventsApplicationTerminationWhenModal = false
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
