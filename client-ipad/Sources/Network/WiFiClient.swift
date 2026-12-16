import CryptoKit
import Foundation
import Network

struct DiscoveredWiFiHost: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

final class WiFiClient: @unchecked Sendable {
    static let defaultPort: UInt16 = 27351
    static let bonjourServiceType = "_ipadpentablet._tcp"
    private static let handshakeMagic = Data("PTW1".utf8)
    private static let tokenStoragePrefix = "com.local.ipadpentablet.wifiToken."

    private let queue = DispatchQueue(label: "com.local.ipadpentablet.wificlient", qos: .userInteractive)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var hostToIpadKey: SymmetricKey?
    private var ipadToHostKey: SymmetricKey?
    private var rxCounter: UInt64 = 1
    private var txCounter: UInt64 = 1
    private var isAuthenticated = false

    var onDiscoveredHostsChanged: (@Sendable ([DiscoveredWiFiHost]) -> Void)?
    var onConnectionStateChanged: (@Sendable (Bool, String) -> Void)?
    var onPinRequired: (@Sendable (String, String?) -> Void)?
    var onStreamConfig: (@Sendable (StreamConfigMessage) -> Void)?
    var onVideoFrame: (@Sendable (Data, Bool) -> Void)?

    func startBrowsing() {
        queue.async { [weak self] in
            self?.startBrowsingOnQueue()
        }
    }

    func stopBrowsing() {
        queue.async { [weak self] in
            self?.browser?.cancel()
            self?.browser = nil
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            self?.teardownConnection(notifyStatus: "Disconnected from Wi-Fi host")
        }
    }

    func hasSavedToken(for hostKey: String) -> Bool {
        Self.loadToken(for: hostKey) != nil
    }

    func clearSavedToken(for hostKey: String) {
        UserDefaults.standard.removeObject(forKey: Self.tokenStoragePrefix + hostKey)
    }

    func connect(to host: DiscoveredWiFiHost, pin: String?) {
        queue.async { [weak self] in
            self?.startConnectionOnQueue(endpoint: host.endpoint, hostKey: host.id, displayName: host.name, pin: pin)
        }
    }

    func connectManual(ipAddress: String, port: UInt16 = WiFiClient.defaultPort, pin: String?) {
        let trimmed = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            onConnectionStateChanged?(false, "Invalid IP address or port")
            return
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmed), port: nwPort)
        let hostKey = "manual:\(trimmed):\(port)"
        queue.async { [weak self] in
            self?.startConnectionOnQueue(endpoint: endpoint, hostKey: hostKey, displayName: trimmed, pin: pin)
        }
    }

    func send(_ frameData: Data) {
        queue.async { [weak self] in
            guard let self, self.isAuthenticated,
                  let conn = self.connection,
                  let txKey = self.ipadToHostKey
            else {
                return
            }
            guard let record = self.sealRecord(frameData, key: txKey) else { return }
            conn.send(content: record, completion: .contentProcessed { _ in })
        }
    }

    private func startBrowsingOnQueue() {
        guard browser == nil else { return }
        let descriptor = NWBrowser.Descriptor.bonjour(type: Self.bonjourServiceType, domain: nil)
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: descriptor, using: params)

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            var hosts: [DiscoveredWiFiHost] = []
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint {
                    hosts.append(DiscoveredWiFiHost(id: name, name: name, endpoint: result.endpoint))
                }
            }
            hosts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            self?.onDiscoveredHostsChanged?(hosts)
        }

        browser = newBrowser
        newBrowser.start(queue: queue)
    }

    private func startConnectionOnQueue(
        endpoint: NWEndpoint,
        hostKey: String,
        displayName: String,
        pin: String?
    ) {
        teardownConnection(notifyStatus: nil)

        let trimmedPin = pin?.trimmingCharacters(in: .whitespacesAndNewlines)
        let authSecret: Data
        let authMode: UInt8

        if let p = trimmedPin, !p.isEmpty {
            authSecret = Data(p.utf8)
            authMode = 0x01
        } else if let savedToken = Self.loadToken(for: hostKey) {
            authSecret = savedToken
            authMode = 0x02
        } else {
            onPinRequired?(hostKey, nil)
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(to: endpoint, using: params)
        connection = conn

        onConnectionStateChanged?(false, "Connecting to \(displayName)...")

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === conn else { return }
            switch state {
            case .ready:
                self.onConnectionStateChanged?(false, "Authenticating with \(displayName)...")
                self.performHandshake(
                    on: conn,
                    hostKey: hostKey,
                    displayName: displayName,
                    authMode: authMode,
                    authSecret: authSecret
                )
            case .failed(let error):
                self.teardownConnection(notifyStatus: "Wi-Fi connection failed: \(error.localizedDescription)")
            case .cancelled:
                if self.connection === conn {
                    self.connection = nil
                    self.isAuthenticated = false
                }
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func performHandshake(
        on conn: NWConnection,
        hostKey: String,
        displayName: String,
        authMode: UInt8,
        authSecret: Data
    ) {
        // 1. Read 48-byte ServerHello: "PTW1" + serverPub(32) + serverNonce(12)
        conn.receive(minimumIncompleteLength: 48, maximumLength: 48) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === conn else { return }
            guard error == nil, !isComplete, let data, data.count == 48,
                  data.prefix(4) == Self.handshakeMagic
            else {
                self.teardownConnection(notifyStatus: "Wi-Fi handshake failed (invalid server hello)")
                return
            }

            let serverPubBytes = Data(data[4..<36])
            let serverNonce = Data(data[36..<48])

            guard let serverPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverPubBytes) else {
                self.teardownConnection(notifyStatus: "Invalid server public key")
                return
            }

            let clientPriv = Curve25519.KeyAgreement.PrivateKey()
            let clientPubBytes = clientPriv.publicKey.rawRepresentation
            var clientNonceBytes = [UInt8](repeating: 0, count: 12)
            for idx in 0..<12 {
                clientNonceBytes[idx] = UInt8.random(in: 0...255)
            }
            let clientNonce = Data(clientNonceBytes)

            var macInput = Data("PTW1-AUTH".utf8)
            macInput.append(serverPubBytes)
            macInput.append(clientPubBytes)
            macInput.append(serverNonce)
            macInput.append(clientNonce)
            let mac = HMAC<SHA256>.authenticationCode(for: macInput, using: SymmetricKey(data: authSecret))

            var clientAuth = Data(capacity: 81)
            clientAuth.append(Self.handshakeMagic)
            clientAuth.append(clientPubBytes)
            clientAuth.append(authMode)
            clientAuth.append(clientNonce)
            clientAuth.append(contentsOf: mac)

            guard let shared = try? clientPriv.sharedSecretFromKeyAgreement(with: serverPub) else {
                self.teardownConnection(notifyStatus: "Key agreement failed")
                return
            }

            var salt = Data(capacity: 24)
            salt.append(serverNonce)
            salt.append(clientNonce)
            let h2iKey = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: salt,
                sharedInfo: Data("PTW1-H2I".utf8),
                outputByteCount: 32
            )
            let i2hKey = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: salt,
                sharedInfo: Data("PTW1-I2H".utf8),
                outputByteCount: 32
            )

            conn.send(content: clientAuth, completion: .contentProcessed { [weak self] sendErr in
                guard let self, self.connection === conn else { return }
                if let sendErr {
                    self.teardownConnection(notifyStatus: "Handshake send failed: \(sendErr.localizedDescription)")
                    return
                }
                self.readAuthResponse(
                    on: conn,
                    hostKey: hostKey,
                    displayName: displayName,
                    h2iKey: h2iKey,
                    i2hKey: i2hKey
                )
            })
        }
    }

    private func readAuthResponse(
        on conn: NWConnection,
        hostKey: String,
        displayName: String,
        h2iKey: SymmetricKey,
        i2hKey: SymmetricKey
    ) {
        // Read 5-byte status header: "PTW1" + status(1)
        conn.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === conn else { return }
            guard error == nil, !isComplete, let data, data.count == 5,
                  data.prefix(4) == Self.handshakeMagic
            else {
                self.teardownConnection(notifyStatus: "Wi-Fi authentication interrupted")
                return
            }

            let status = data[4]
            if status == 0x00 {
                self.clearSavedToken(for: hostKey)
                self.teardownConnection(notifyStatus: "Authentication rejected — check the 6-digit PIN")
                self.onPinRequired?(hostKey, "Incorrect PIN or pairing reset. Enter the 6-digit PIN from Windows.")
                return
            }

            if status == 0x01 {
                // Read 48-byte encrypted pairing token (32-byte token + 16-byte tag, counter 0)
                conn.receive(minimumIncompleteLength: 48, maximumLength: 48) { [weak self] tokenData, _, isDone, err in
                    guard let self, self.connection === conn else { return }
                    guard err == nil, !isDone, let tokenData, tokenData.count == 48,
                          let nonce = Self.counterNonce(0),
                          let box = try? ChaChaPoly.SealedBox(
                              nonce: nonce,
                              ciphertext: tokenData.prefix(32),
                              tag: tokenData.suffix(16)
                          ),
                          let plainToken = try? ChaChaPoly.open(box, using: h2iKey)
                    else {
                        self.teardownConnection(notifyStatus: "Failed to decrypt pairing token")
                        return
                    }
                    Self.saveToken(plainToken, for: hostKey)
                    self.finishAuthenticatedSession(on: conn, displayName: displayName, h2iKey: h2iKey, i2hKey: i2hKey)
                }
            } else if status == 0x02 {
                self.finishAuthenticatedSession(on: conn, displayName: displayName, h2iKey: h2iKey, i2hKey: i2hKey)
            } else {
                self.teardownConnection(notifyStatus: "Unknown Wi-Fi auth status")
            }
        }
    }

    private func finishAuthenticatedSession(
        on conn: NWConnection,
        displayName: String,
        h2iKey: SymmetricKey,
        i2hKey: SymmetricKey
    ) {
        hostToIpadKey = h2iKey
        ipadToHostKey = i2hKey
        rxCounter = 1
        txCounter = 1
        isAuthenticated = true

        onConnectionStateChanged?(true, "Connected to \(displayName) (Wi-Fi Encrypted)")
        if let idrRecord = sealRecord(WirePacketBuilder.requestIdrFrame(), key: i2hKey) {
            conn.send(content: idrRecord, completion: .contentProcessed { _ in })
        }
        readNextRecordLength(on: conn)
    }

    private func readNextRecordLength(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === conn else { return }
            if error != nil || isComplete {
                self.teardownConnection(notifyStatus: "Wi-Fi host disconnected")
                return
            }
            guard let data, data.count == 4 else {
                self.teardownConnection(notifyStatus: "Wi-Fi stream framing error")
                return
            }
            let recLen = Int(data.readUInt32LE(at: 0))
            guard recLen >= WireConstants.headerSize + 16, recLen <= 9 * 1024 * 1024 else {
                self.teardownConnection(notifyStatus: "Invalid encrypted frame length")
                return
            }
            self.readEncryptedRecord(on: conn, length: recLen)
        }
    }

    private func readEncryptedRecord(on conn: NWConnection, length: Int) {
        conn.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === conn else { return }
            if error != nil || isComplete {
                self.teardownConnection(notifyStatus: "Wi-Fi host disconnected")
                return
            }
            guard let data, data.count == length,
                  let rxKey = self.hostToIpadKey,
                  let nonce = Self.counterNonce(self.rxCounter)
            else {
                self.teardownConnection(notifyStatus: "Encrypted read error")
                return
            }
            self.rxCounter &+= 1

            let cipherLen = length - 16
            guard let box = try? ChaChaPoly.SealedBox(
                nonce: nonce,
                ciphertext: data.prefix(cipherLen),
                tag: data.suffix(16)
            ),
            let plaintext = try? ChaChaPoly.open(box, using: rxKey)
            else {
                self.teardownConnection(notifyStatus: "Decryption failed — disconnected")
                return
            }

            self.handlePlaintextFrame(plaintext)
            self.readNextRecordLength(on: conn)
        }
    }

    private func handlePlaintextFrame(_ plaintext: Data) {
        guard let header = WireFrameHeader.decode(from: plaintext) else { return }
        let payloadEnd = WireConstants.headerSize + Int(header.payloadLen)
        guard plaintext.count >= payloadEnd else { return }
        let payload = plaintext.subdata(in: WireConstants.headerSize..<payloadEnd)

        switch header.msgType {
        case .streamConfig:
            if let config = StreamConfigMessage.decode(from: payload) {
                onStreamConfig?(config)
            }
        case .videoFrame:
            guard payload.count > WireConstants.videoFrameHeaderSize else { return }
            let flags = payload.readUInt32LE(at: 12)
            let isKeyframe = (flags & 1) != 0
            let annexB = payload.subdata(in: WireConstants.videoFrameHeaderSize..<payload.count)
            onVideoFrame?(annexB, isKeyframe)
        case .ping:
            var pong = WireFrameHeader(msgType: .pong, payloadLen: UInt32(payload.count)).encode()
            pong.append(payload)
            if let txKey = ipadToHostKey, let record = sealRecord(pong, key: txKey) {
                connection?.send(content: record, completion: .contentProcessed { _ in })
            }
        default:
            break
        }
    }

    private func sealRecord(_ plaintext: Data, key: SymmetricKey) -> Data? {
        guard let nonce = Self.counterNonce(txCounter) else { return nil }
        txCounter &+= 1
        guard let sealed = try? ChaChaPoly.seal(plaintext, using: key, nonce: nonce) else {
            return nil
        }
        let bodyLen = UInt32(sealed.ciphertext.count + sealed.tag.count)
        var out = Data(capacity: 4 + Int(bodyLen))
        out.appendLE(bodyLen)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    private func teardownConnection(notifyStatus: String?) {
        connection?.cancel()
        connection = nil
        hostToIpadKey = nil
        ipadToHostKey = nil
        isAuthenticated = false
        rxCounter = 1
        txCounter = 1
        if let notifyStatus {
            onConnectionStateChanged?(false, notifyStatus)
        }
    }

    private static func counterNonce(_ counter: UInt64) -> ChaChaPoly.Nonce? {
        var bytes = Data(count: 12)
        var le = counter.littleEndian
        Swift.withUnsafeBytes(of: &le) { raw in
            bytes.replaceSubrange(4..<12, with: raw)
        }
        return try? ChaChaPoly.Nonce(data: bytes)
    }

    private static func loadToken(for hostKey: String) -> Data? {
        UserDefaults.standard.data(forKey: tokenStoragePrefix + hostKey)
    }

    private static func saveToken(_ token: Data, for hostKey: String) {
        UserDefaults.standard.set(token, forKey: tokenStoragePrefix + hostKey)
    }
}
