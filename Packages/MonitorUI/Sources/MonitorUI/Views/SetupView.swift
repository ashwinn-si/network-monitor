import AppKit
import Core
import CoreImage.CIFilterBuiltins
import SwiftUI

struct SetupView: View {
    @Bindable var window: WindowModel

    private var status: SystemStatus { window.store.status }

    var body: some View {
        VStack(spacing: 0) {
            Picker("What to capture", selection: $window.setupPage) { ForEach(SetupPage.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) {
                    if let home = window.home { Button("Back", systemImage: "chevron.left") { window.selection = home }.padding(.leading, 12) }
                }
            Form {
                switch window.setupPage {
                case .browser: browser
                case .mac: mac
                case .phone: phone
                case .tabs: tabs
                }
                Section("What can’t be captured") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Apps that ignore the macOS proxy setting, some VPN traffic, and Safari traffic that goes through iCloud Private Relay.")
                        Text("Contents of apps that accept only their own certificate. Those connections are listed as TLS errors.")
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Pages

    @ViewBuilder private var browser: some View {
        Section {
            LabeledContent {
                Button("Open Capture Browser") { window.openCaptureBrowser() }
                    .buttonStyle(.borderedProminent).disabled(window.isBusy("browser") || !status.running)
            } label: {
                Text("Separate Chrome window")
                Text("Changes nothing on this Mac. It has its own profile, so you start signed out, and only its traffic is captured.")
            }
        } header: { Text("Quickest way to start") } footer: {
            Text("To capture the browsers and apps you already use, choose This Mac.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var mac: some View {
        Section("1. Trust the certificate") {
            LabeledContent {
                HStack {
                    if status.certificateTrusted { Button("Remove Trust") { window.setTrusted(false) } }
                    else { Button("Trust Certificate…") { window.setTrusted(true) }.buttonStyle(.borderedProminent) }
                }
                .disabled(window.isBusy("trust"))
            } label: {
                StatusLabel(done: status.certificateTrusted, yes: "Trusted", no: "Not trusted")
                Text("Your account on this Mac will trust a certificate that was made here and whose key never leaves this Mac, so HTTPS can be read. macOS asks for your password.")
            }
            if !status.certificateFingerprint.isEmpty {
                LabeledContent("SHA-256 fingerprint") {
                    Text(verbatim: status.certificateFingerprint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).multilineTextAlignment(.trailing)
                }
            }
            LabeledContent("Certificate file") { Button("Show in Finder") { window.store.api.revealCertificate() } }
        }
        Section("2. Turn on the system proxy") {
            LabeledContent {
                HStack {
                    if status.systemProxy { Button("Turn Off") { window.setSystemProxy(false) } }
                    else if status.certificateTrusted { Button("Turn On") { window.setSystemProxy(true) }.buttonStyle(.borderedProminent) }
                    else { Button("Turn On") {}.disabled(true) }
                }
                .disabled(window.isBusy("proxy") || (!status.running && !status.systemProxy))
            } label: {
                StatusLabel(done: status.systemProxy, yes: "On", no: status.certificateTrusted ? "Off" : "Off. Trust the certificate first.")
                Text("macOS network settings will send web traffic from your browsers and apps through this app. Your previous settings come back when you turn it off or quit.")
            }
        }
    }

    @ViewBuilder private var phone: some View {
        let port = String(status.settings.port)
        Section("1. Let the phone connect") {
            Toggle(isOn: Binding(get: { status.settings.allowLAN }, set: { on in window.update { $0.allowLAN = on } })) {
                Text("Allow devices on this network")
                Text("Caution: while this is on, anyone on the same network can use this proxy. Use it on networks you trust, and turn it off afterwards.")
            }
            .toggleStyle(.switch).disabled(window.isBusy("settings"))
        }
        if status.settings.allowLAN {
            Section("2. Set the phone’s proxy") {
                if status.lanAddresses.isEmpty { Text("This Mac is not connected to a network.") }
                ForEach(status.lanAddresses, id: \.self) { address in
                    LabeledContent(address == status.lanAddresses.first ? "Server" : "Or") { Text(verbatim: address).textSelection(.enabled).monospacedDigit() }
                }
                LabeledContent("Port") { Text(verbatim: port).textSelection(.enabled).monospacedDigit() }
                Text("iPhone: Settings > Wi-Fi > the info button next to your network > Configure Proxy > Manual.")
                Text("Android: Settings > Wi-Fi > your network > Edit > Proxy > Manual.")
            }
            Section("3. Install the certificate on the phone") {
                HStack(alignment: .top, spacing: 16) {
                    if let code = QRCode.image(PhoneSetup.setupURL) {
                        Image(decorative: code, scale: 1).interpolation(.none).resizable().frame(width: 116, height: 116)
                            .accessibilityElement().accessibilityLabel("QR code for \(PhoneSetup.setupURL)")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Scan the code, or open this address on the phone:")
                        Text(verbatim: PhoneSetup.setupURL).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        Text("It works only after the phone’s proxy is set in step 2.").foregroundStyle(.secondary)
                    }
                }
            }
            Section("4. Trust it") {
                Text("iPhone: install the profile in Settings > General > VPN & Device Management. Then switch it on in Settings > General > About > Certificate Trust Settings.")
                Text("Android: install it as a CA certificate in Settings > Security > Encryption & credentials. The names differ between phones. Many Android apps ignore certificates you install, so expect to see browsers but not every app.")
            }
            Section("When you finish") {
                Text("Set the phone’s proxy back to Off, or it will lose its connection when this app is not running. Remove the certificate too if you no longer need it.")
            }
        } else {
            Section { Text("Turn this on to see the address, the QR code and the steps for iPhone and Android.").foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var tabs: some View {
        Section {
            LabeledContent("Companion extension") {
                StatusLabel(done: window.store.extensionConnected, yes: "Connected", no: "Not connected")
            }
            Text("Chrome, Arc, Brave and Edge can show each tab on its own once this extension is loaded. It marks requests with their tab; the mark is removed before anything leaves this Mac.")
                .foregroundStyle(.secondary)
        } header: { Text("See each tab on its own") }
        Section("Load it once in each browser") {
            LabeledContent("1. Find the extension folder") { Button("Show in Finder") { window.store.api.revealExtension() } }
            LabeledContent("2. Open the extensions page in the browser") {
                HStack {
                    Text(verbatim: "chrome://extensions").font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    Button("Copy") { Pasteboard.copy("chrome://extensions") }
                }
            }
            Text("3. Turn on Developer mode.")
            Text("4. Click Load unpacked and choose the folder.")
            Text("5. The browser’s traffic must reach this app: use the system proxy or the capture browser.")
        }
        Section { Text("Safari and Firefox are shown as a whole. Their tabs can’t be told apart.").foregroundStyle(.secondary) }
    }
}

private struct StatusLabel: View {
    var done: Bool
    var yes: String
    var no: String
    var body: some View {
        Label(done ? yes : no, systemImage: done ? "checkmark.circle.fill" : "circle").fontWeight(.medium)
    }
}

enum QRCode {
    static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        // The quiet zone is part of the picture, so it also scans in dark mode.
        guard let code = filter.outputImage else { return nil }
        let area = code.extent.insetBy(dx: -3, dy: -3)
        return CIContext().createCGImage(code.composited(over: CIImage(color: .white).cropped(to: area)).transformed(by: .init(scaleX: 8, y: 8)),
                                         from: area.applying(.init(scaleX: 8, y: 8)))
    }
}
