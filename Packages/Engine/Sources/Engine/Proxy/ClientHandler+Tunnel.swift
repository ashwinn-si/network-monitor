import Core
import Foundation
import NIOCore
import NIOSSL

/// CONNECT: decide from the first bytes whether to decrypt, parse or just relay.
extension ClientHandler {
    func connect(_ head: RequestHead) {
        guard let (host, port) = HostName.split(head.target, defaultPort: 443) else {
            return respond(.init(400, "Bad Request", "The CONNECT address is not valid."))
        }
        if host == ProxyContext.controlHost, port == 443 {
            // Refusing makes browsers that try HTTPS first fall back to the plain page.
            return respond(.init(502, "Bad Gateway", "Open http://\(host)/ instead."))
        }
        // Waiting here covers everything a tunnel can become, even a client that gives up during TLS.
        phase = .hold
        peeked = takeUnparsedBytes()
        waitForSource(needed: false) {
            guard case .hold = self.phase else { return }
            self.openTunnel(head, host, port)
            switch self.phase {
            case .closing, .closed: return
            default: if self.inputEnded { self.clientFinishedSending() }
            }
            self.resumeReading()
        }
    }

    private func openTunnel(_ head: RequestHead, _ host: String, _ port: Int) {
        if shared.isSelf(host, port) {
            source.start()
            let row = beginRow(host: host, port: port, scheme: "https", headers: head.fields)
            shared.store.finish(row, .failed, error: UpstreamError.loop.reason)
            return respond(.init(.loop))
        }
        tunnel = Tunnel(host: host, port: port)
        if shared.isPassthrough(host) {
            source.start()
            let relay = Relay(self, Destination(host: host, port: port, tls: false), mode: .passthrough)
            relay.record(beginRow(host: host, port: port, scheme: "https", headers: head.fields))
            phase = .relay(relay)
            relay.start()
            if peeked.readableBytes > 0 { relay.clientReceived(peeked) }
            return
        }
        phase = .peek
        send(ByteBuffer(string: "HTTP/1.1 200 Connection Established\r\n\r\n"))
        flush()
        peekTimer = eventLoop.assumeIsolated().scheduleTask(in: shared.options.silence) { self.clientIsSilent() }
        inspect()
    }

    /// Perhaps the server speaks first (SMTP, SSH, MySQL). Connect and listen, but keep an open
    /// mind: slow clients that send TLS later are still decrypted.
    private func clientIsSilent() {
        guard case .peek = phase, candidate == nil, let tunnel, tunnel.host != ProxyContext.controlHost else { return }
        if peeked.readableBytes > 0 {
            // It began something that never became TLS or HTTP. TLS is slow but certain.
            if peeked.getInteger(at: peeked.readerIndex, as: UInt8.self) != 0x16 { startRelay() }
            return
        }
        let relay = Relay(self, Destination(host: tunnel.host, port: tunnel.port, tls: false), mode: .candidate)
        candidate = relay
        relay.start()
    }

    func inspect() {
        guard case .peek = phase, let tunnel else { return }
        switch FirstBytes.inspect(peeked) {
        case .needMore:
            if peeked.readableBytes > 128 * 1024 { startRelay() }
        case .other:
            startRelay()
        case .http:
            decided()
            phase = .http
            restartParser()
            replayPeeked()
        case .tls(let name):
            self.tunnel?.serverName = name
            // The client may have resolved the name itself, so only SNI shows the real host.
            if shared.isPassthrough(name ?? tunnel.host) { startRelay(scheme: "https") } else { startTLS(name ?? tunnel.host) }
        }
    }

    private func decided() {
        peekTimer?.cancel()
        candidate?.cancel()
        candidate = nil
    }

    private func replayPeeked() {
        let bytes = peeked
        peeked = ByteBuffer()
        guard let context, bytes.readableBytes > 0 else { return }
        let pipeline = context.pipeline.syncOperations
        pipeline.fireChannelRead(NIOAny(bytes))
        pipeline.fireChannelReadComplete()
    }

    /// Relays the tunnel untouched, including what was read so far.
    @discardableResult
    func startRelay(scheme: String = "tcp") -> Relay {
        peekTimer?.cancel()
        source.start()
        let tunnel = tunnel!
        let relay = candidate ?? Relay(self, Destination(host: tunnel.host, port: tunnel.port, tls: false), mode: .candidate)
        let isNew = candidate == nil
        candidate = nil
        relay.record(beginRow(host: tunnel.serverName ?? tunnel.host, port: tunnel.port, scheme: scheme, headers: nil))
        phase = .relay(relay)
        relay.commit()
        if isNew { relay.start() }
        if peeked.readableBytes > 0 {
            let bytes = peeked
            peeked = ByteBuffer()
            relay.clientReceived(bytes)
            relay.clientReadComplete()
        }
        return relay
    }

    private func beginRow(host: String, port: Int, scheme: String, headers: HTTPFields?) -> UUID? {
        let known = source.source
        let id = shared.store.begin({ seq in
            ExchangeSummary(seq: seq, source: known ?? .unknown, method: "CONNECT", scheme: scheme, host: host, port: port, path: "")
        }, headers: headers)
        if known == nil { source.whenKnown { [store = shared.store] in store.setSource(id, $0) } }
        return id
    }

    // MARK: TLS

    private func startTLS(_ host: String) {
        decided()
        guard let context else { return }
        do {
            let handler = NIOSSLServerHandler(context: try shared.leaves.context(for: host))
            phase = .handshake
            try context.pipeline.syncOperations.addHandler(handler, position: .before(self))
        } catch {
            return close()
        }
        peekTimer = eventLoop.assumeIsolated().scheduleTask(in: shared.options.handshakeTimeout) { self.close() }
        replayPeeked()
    }

    func handshakeCompleted() {
        guard case .handshake = phase, let tunnel else { return }
        peekTimer?.cancel()
        self.tunnel?.tls = true
        phase = .http
        restartParser()
        let store = shared.store, host = tunnel.serverName ?? tunnel.host
        source.whenKnown { store.tlsSucceeded(host: host, source: $0) }
    }

    func handshakeFailed(_ error: any Error) {
        phase = .closing
        peekTimer?.cancel()
        source.start()
        if let tunnel, tunnel.host != ProxyContext.controlHost {
            let host = tunnel.serverName ?? tunnel.host
            let store = shared.store, reason = ClientTLSFailure.reason(error, host: host)
            let silent = ClientTLSFailure.isHangUp(error)
            // Repeats are folded per source, so learn the source first.
            source.wait(shared.options.sourceWait) { source in
                store.tlsFailure(host: host, port: tunnel.port, source: source ?? .unknown, reason: reason, silent: silent)
            }
        }
        close()
    }
}

enum ClientTLSFailure {
    /// The client left without saying why, as opposed to a TLS alert.
    static func isHangUp(_ error: any Error) -> Bool { error is IOError || TLSErrorText.isEOF(error) }

    static func reason(_ error: any Error, host: String) -> String {
        let advice = "Either this app or device does not trust the Network Monitor certificate yet, or the app pins its own certificates. "
            + "Trust the certificate, or add \(host) to the passthrough hosts."
        let name = TLSErrorText.name(error)
        if ["CERTIFICATE_UNKNOWN", "UNKNOWN_CA", "BAD_CERTIFICATE", "ACCESS_DENIED", "CERTIFICATE_REVOKED", "CERTIFICATE_EXPIRED"]
            .contains(where: name.contains) {
            return "The client rejected the certificate. " + advice
        }
        if isHangUp(error) {
            return "The client closed the connection while it was being secured. " + advice
        }
        let detail = name.isEmpty ? "" : " (\(name.replacingOccurrences(of: "_", with: " ").lowercased()))"
        return "The secure connection with the client failed\(detail). If this keeps happening, add \(host) to the passthrough hosts."
    }
}
