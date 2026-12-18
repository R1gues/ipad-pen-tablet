import Foundation
import Network

final class USBServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.local.ipadpentablet.usbserver", qos: .userInteractive)
    private var listener: NWListener?
    private var activeConnection: NWConnection?

    var onConnectionStateChanged: (@Sendable (Bool, String) -> Void)?
    var onStreamConfig: (@Sendable (StreamConfigMessage) -> Void)?
    var onVideoFrame: (@Sendable (Data, Bool) -> Void)?

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.activeConnection?.cancel()
            self?.activeConnection = nil
            self?.listener?.cancel()
            self?.listener = nil
        }
    }

    func restart() {
        queue.async { [weak self] in
            self?.activeConnection?.cancel()
            self?.activeConnection = nil
            self?.listener?.cancel()
            self?.listener = nil
            self?.startOnQueue()
        }
    }

    func send(_ frameData: Data) {
        queue.async { [weak self] in
            guard let conn = self?.activeConnection else { return }
            conn.send(content: frameData, completion: .contentProcessed { _ in })
        }
    }

    private func startOnQueue() {
        guard listener == nil else { return }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        guard let port = NWEndpoint.Port(rawValue: WireConstants.defaultUSBPort),
              let newListener = try? NWListener(using: params, on: port)
        else {
            onConnectionStateChanged?(false, "Failed to bind TCP port \(WireConstants.defaultUSBPort)")
            return
        }

        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onConnectionStateChanged?(false, "Listening on USB-C port \(WireConstants.defaultUSBPort)...")
            case .failed(let error):
                self?.onConnectionStateChanged?(false, "Listener failed: \(error.localizedDescription)")
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.acceptConnection(connection)
        }

        listener = newListener
        newListener.start(queue: queue)
    }

    private func acceptConnection(_ connection: NWConnection) {
        activeConnection?.cancel()
        activeConnection = connection

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onConnectionStateChanged?(true, "Connected to Windows Host (USB-C)")
                connection.send(content: WirePacketBuilder.requestIdrFrame(), completion: .contentProcessed { _ in })
                self?.readNextHeader(on: connection)
            case .failed, .cancelled:
                if self?.activeConnection === connection {
                    self?.activeConnection = nil
                    self?.onConnectionStateChanged?(false, "Disconnected — waiting for Windows Host...")
                }
            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    private func readNextHeader(on connection: NWConnection) {
        connection.receive(
            minimumIncompleteLength: WireConstants.headerSize,
            maximumLength: WireConstants.headerSize
        ) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            guard let data, let header = WireFrameHeader.decode(from: data) else {
                connection.cancel()
                return
            }
            if header.payloadLen == 0 {
                self.handlePayload(header: header, payload: Data())
                self.readNextHeader(on: connection)
            } else {
                self.readPayload(on: connection, header: header)
            }
        }
    }

    private func readPayload(on connection: NWConnection, header: WireFrameHeader) {
        let len = Int(header.payloadLen)
        connection.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            if let data, data.count == len {
                self.handlePayload(header: header, payload: data)
            }
            self.readNextHeader(on: connection)
        }
    }

    private func handlePayload(header: WireFrameHeader, payload: Data) {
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
            activeConnection?.send(content: pong, completion: .contentProcessed { _ in })
        default:
            break
        }
    }
}
