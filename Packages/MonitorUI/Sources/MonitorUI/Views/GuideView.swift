import AppKit
import Core
import SwiftUI

/// Quick start in three steps. Each system change happens only on its own button.
struct GuideView: View {
    let window: WindowModel
    @AppStorage(WindowModel.guideAtLaunchKey) private var showsAtLaunch = true

    var body: some View {
        let status = window.store.status
        let connected = !window.store.connectedBrowsers.isEmpty
        let next = !status.certificateTrusted ? 1 : !status.systemProxy ? 2 : connected ? 0 : 3
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set Up Capture").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(next == 0 ? "Everything is ready. Requests appear in the main window as they happen."
                               : "Three steps to see the requests of your browsers and apps. Nothing changes until you click.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 14)
            if let problem = window.errorMessage ?? status.error {
                Banner(symbol: "exclamationmark.triangle", text: problem) {
                    if window.errorMessage != nil { Button("Dismiss") { window.errorMessage = nil } }
                    else if !status.running { Button("Try Again") { window.update { _ in } } }
                }
            }
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    GuideStep(number: 1, title: "Trust the certificate", isDone: status.certificateTrusted, doneText: "Trusted",
                              text: status.certificateTrusted ? "This app can read HTTPS on this Mac."
                                  : "Lets this app read HTTPS. The certificate was made on this Mac and its key stays here. macOS asks for your password.") {
                        if window.isBusy("trust") { Working("Waiting for macOS…") }
                        else if !status.certificateTrusted {
                            GuideButton("Trust Certificate…", isNext: next == 1) { window.setTrusted(true) }.disabled(!status.running)
                        }
                    }
                    Divider().padding(.leading, 60)
                    GuideStep(number: 2, title: "Turn on the system proxy", isDone: status.systemProxy, doneText: "On",
                              text: status.systemProxy ? "Your previous settings come back when you turn it off or quit."
                                  : "Sends the web traffic of this Mac through this app. Your previous settings come back when you turn it off or quit.") {
                        if window.isBusy("proxy") { Working("Changing…") }
                        else if status.systemProxy { Button("Turn Off") { window.setSystemProxy(false) } }
                        else {
                            GuideButton("Turn On", isNext: next == 2) { window.setSystemProxy(true) }
                                .disabled(!status.running || !status.certificateTrusted)
                                .help(status.certificateTrusted ? "Turn on the system proxy" : "Trust the certificate first")
                        }
                    }
                    Divider().padding(.leading, 60)
                    GuideStep(number: 3, title: "Tell browser tabs apart", isDone: connected, doneText: "",
                              text: "A small extension marks each request with its tab. Without it you still see every request, grouped by browser.") {
                        EmptyView()
                    } more: {
                        BrowserSetupList(window: window, isNext: next == 3)
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Toggle("Show this when the app opens", isOn: $showsAtLaunch).toggleStyle(.checkbox)
                Spacer(minLength: 0)
                Button("Try in a Separate Chrome Window") { window.openCaptureBrowser() }
                    .disabled(!status.running || window.isBusy("browser"))
                    .help("Changes nothing on this Mac. Only the new window is captured, and you start signed out in it.")
                if status.certificateTrusted, status.systemProxy {
                    Button("Done") { window.showsGuide = false }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Not Now") { window.showsGuide = false }.keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 640, height: 600)
        .onExitCommand { window.showsGuide = false }
    }
}

/// Only the next thing to do is prominent.
private struct GuideButton: View {
    var title: String
    var isNext: Bool
    var action: () -> Void
    init(_ title: String, isNext: Bool, action: @escaping () -> Void) { self.title = title; self.isNext = isNext; self.action = action }
    var body: some View {
        if isNext { Button(title, action: action).buttonStyle(.borderedProminent) } else { Button(title, action: action) }
    }
}

private struct Working: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(spacing: 6) { ProgressView().controlSize(.small); Text(text).foregroundStyle(.secondary) }
    }
}

private struct GuideStep<Control: View, More: View>: View {
    var number: Int
    var title: String
    var isDone: Bool
    var doneText: String
    var text: String
    @ViewBuilder var control: Control
    @ViewBuilder var more: More

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "\(number).circle")
                .font(.system(size: 22)).foregroundStyle(isDone ? Color(nsColor: Palette.green) : .secondary)
                .frame(width: 24).accessibilityLabel(isDone ? "Step \(number), done" : "Step \(number), not done")
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.headline)
                        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 10) {
                        if isDone, !doneText.isEmpty { Text(doneText).fontWeight(.medium) }
                        control
                    }
                    .fixedSize()
                }
                more
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
    }
}

extension GuideStep where More == EmptyView {
    init(number: Int, title: String, isDone: Bool, doneText: String, text: String, @ViewBuilder control: () -> Control) {
        self.init(number: number, title: title, isDone: isDone, doneText: doneText, text: text, control: control) { EmptyView() }
    }
}

/// The browsers on this Mac with their own status and steps. Also used on the setup page.
struct BrowserSetupList: View {
    let window: WindowModel
    var isNext = true

    var body: some View {
        let browsers = window.browsers
        VStack(alignment: .leading, spacing: 8) {
            if browsers.isEmpty {
                Text("No browser that can use the extension was found. Chrome, Arc, Brave, Edge and similar browsers can.").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(browsers) { browser in
                        if browser != browsers.first { Divider() }
                        row(browser)
                        if window.browserInSetup == browser.id, window.status(of: browser) != .connected { steps(browser) }
                    }
                }
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            }
            Text("Safari and Firefox need no extension. They are shown as a whole, without tabs.").font(.callout).foregroundStyle(.secondary)
        }
        .onAppear { window.findBrowsers() }
    }

    private func row(_ browser: GuideBrowser) -> some View {
        let status = window.status(of: browser)
        return HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: browser.url.path)).resizable().frame(width: 24, height: 24).accessibilityHidden(true)
            Text(verbatim: browser.name).fontWeight(.medium)
            Spacer(minLength: 0)
            switch status {
            case .connected:
                Label { Text("Connected") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: Palette.green)) }
            case .setUpBefore:
                Text(window.store.status.systemProxy ? "Set up earlier. Waiting for it…" : "Set up earlier. Connects when the proxy is on.").foregroundStyle(.secondary)
            case .notConnected:
                Text("Not connected").foregroundStyle(.secondary)
            }
            if status != .connected {
                GuideButton(status == .setUpBefore ? "Set Up Again" : "Set Up", isNext: isNext && status == .notConnected && window.browserInSetup == nil && browser == window.browsers.first) {
                    window.setUp(browser)
                }
                .disabled(window.isBusy("extension"))
                .help("Shows the extension folder, copies the address and opens \(browser.name)")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func steps(_ browser: GuideBrowser) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            step(1, "In \(browser.name), open the extensions page. If it did not open by itself, paste this address (already copied):")
            HStack(spacing: 8) {
                Text(verbatim: GuideBrowser.extensionsPage).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                Button("Copy") { Pasteboard.copy(GuideBrowser.extensionsPage) }.controlSize(.small)
            }
            .padding(.leading, 22)
            step(2, "Turn on Developer mode.")
            step(3, "Click Load unpacked. Drag the Browser Extension folder from Finder into the dialog, then confirm.")
            HStack { Button("Show Folder Again") { window.revealExtension() }.controlSize(.small) }.padding(.leading, 22)
            Text(window.store.status.systemProxy ? "Keep \(browser.name) open. Connecting can take up to 30 seconds."
                                                 : "It connects only while \(browser.name) is open and the system proxy is on (step 2 of the guide).")
                .font(.callout).foregroundStyle(.secondary).padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 46).padding(.trailing, 12).padding(.bottom, 12)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "\(number).").monospacedDigit().foregroundStyle(.secondary).frame(width: 16, alignment: .trailing)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Always visible under the sidebar, so it is never a guess whether this Mac is being captured.
struct CaptureIndicator: View {
    let window: WindowModel

    var body: some View {
        let state = CaptureState(window.store.status)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: symbol(state)).foregroundStyle(color(state)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: state.detail).font(.callout).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true).help(state.detail)
                }
            }
            .accessibilityElement(children: .combine)
            Group {
                switch state {
                case .proxyOff: CaptureButton(window: window)
                case .paused: Button("Resume") { window.togglePause() }
                case .failed: Button("Try Again") { window.update { _ in } }.disabled(window.isBusy("settings"))
                case .starting, .capturing: EmptyView()
                }
            }
            .controlSize(.small).padding(.leading, 21)
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(_ state: CaptureState) -> String {
        switch state {
        case .capturing: "record.circle.fill"
        case .proxyOff, .starting: "circle.dashed"
        case .paused: "pause.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private func color(_ state: CaptureState) -> Color {
        switch state {
        case .capturing: Color(nsColor: Palette.green)
        case .paused, .proxyOff: Color(nsColor: Palette.orange)
        case .failed: Color(nsColor: Palette.red)
        case .starting: Color(nsColor: .secondaryLabelColor)
        }
    }
}

/// Starts capturing this Mac, or opens the guide when the certificate still has to be trusted.
struct CaptureButton: View {
    let window: WindowModel
    var body: some View {
        Button(window.store.status.certificateTrusted ? "Capture This Mac" : "Set Up…") {
            if window.store.status.certificateTrusted { window.setSystemProxy(true) } else { window.showsGuide = true }
        }
        .disabled(window.isBusy("proxy") || !window.store.status.running)
        .help(window.store.status.certificateTrusted ? "Turn on the system proxy" : "Open the guided setup")
    }
}
