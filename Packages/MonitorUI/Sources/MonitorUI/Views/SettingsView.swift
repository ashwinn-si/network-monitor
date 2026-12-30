import Core
import SwiftUI

/// For the App's Settings scene.
public struct SettingsView: View {
    @State private var window: WindowModel
    @State private var port = ""
    @State private var portProblem: String?
    @State private var newHost = ""
    @State private var selectedHost: String?
    @FocusState private var portFocused: Bool

    public init(store: MonitorStore) { _window = State(initialValue: WindowModel(store: store)) }

    public var body: some View {
        let settings = window.store.status.settings
        Form {
            Section("Proxy") {
                TextField("Port", text: $port).focused($portFocused).onSubmit(savePort).monospacedDigit()
                if let portProblem { Text(portProblem).foregroundStyle(.secondary) }
                else { Text("If you change it, update the proxy on connected phones too.").font(.callout).foregroundStyle(.secondary) }
                Picker("Requests to keep", selection: Binding(get: { settings.maxExchanges }, set: { count in window.update { $0.maxExchanges = count } })) {
                    ForEach(Set([1000, 2000, 5000, 10_000, 20_000, settings.maxExchanges]).sorted(), id: \.self) { Text(verbatim: $0.formatted()).tag($0) }
                }
                Text("The oldest requests are dropped first. Keeping more uses more memory.").font(.callout).foregroundStyle(.secondary)
            }
            Section {
                List(settings.passthroughHosts, id: \.self, selection: $selectedHost) { Text(verbatim: $0) }
                    .frame(height: 150).accessibilityLabel("Hosts that are not decrypted")
                    .onDeleteCommand(perform: removeHost)
                HStack {
                    TextField("Host", text: $newHost, prompt: Text(verbatim: "example.com or *.example.com")).labelsHidden().onSubmit(addHost)
                    Button("Add", action: addHost).disabled(cleanHost == nil)
                    Button("Remove", action: removeHost).disabled(selectedHost == nil)
                    Button("Restore Defaults") { window.update { $0.passthroughHosts = Core.Settings.defaultPassthroughHosts } }
                        .disabled(settings.passthroughHosts == Core.Settings.defaultPassthroughHosts)
                }
            } header: {
                Text("Don’t decrypt these hosts")
            } footer: {
                Text("Their traffic passes through untouched and can’t be read here. Apple services and some apps stop working if they are decrypted.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 520)
        .disabled(window.isBusy("settings"))
        .onAppear { port = String(settings.port) }
        .onChange(of: settings.port) { _, new in port = String(new) }
        .onChange(of: portFocused) { _, focused in if !focused { savePort() } }
        .alert("Something Went Wrong", isPresented: Binding(get: { window.errorMessage != nil }, set: { if !$0 { window.errorMessage = nil; port = String(settings.port) } })) {
            Button("OK") {}
        } message: { Text(verbatim: window.errorMessage ?? "") }
    }

    private func savePort() {
        guard let number = Int(port.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(number) else {
            portProblem = "Enter a number from 1024 to 65535."
            return
        }
        portProblem = nil
        window.update { $0.port = number }
    }

    private var cleanHost: String? { HostPattern.clean(newHost) }

    private func addHost() {
        guard let host = cleanHost else { return }
        window.update { if !$0.passthroughHosts.contains(host) { $0.passthroughHosts.append(host) } }
        newHost = ""
    }

    private func removeHost() {
        guard let host = selectedHost else { return }
        window.update { $0.passthroughHosts.removeAll { $0 == host } }
        selectedHost = nil
    }
}

package enum HostPattern {
    /// Accepts a host, a "*." pattern or a pasted URL; nil if there is no host in it.
    package static func clean(_ text: String) -> String? {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.contains("://") { host = URL(string: host)?.host() ?? "" }
        host = String(host.prefix { $0 != "/" })
        let name = host.hasPrefix("*.") ? host.dropFirst(2) : host[...]
        guard !name.isEmpty, !name.contains("*"), !name.contains(where: \.isWhitespace) else { return nil }
        return host
    }
}
