import SwiftUI
import CryptoKit
import AVFAudio
import Network
import Darwin

// MARK: - Dual Transport (USB usbmuxd TCP + LAN UDP) Audio Receiver

enum TransportMode: String {
    case waiting = "Đang chờ PC..."
    case usb = "USB Lightning"
    case lan = "Wi-Fi LAN"
}

final class AudioReceiver: NSObject, ObservableObject {
    static let port: UInt16 = 55123
    private static let targetBufferKey = "playbackTargetBufferMs"

    @Published var isRunning: Bool = false
    @Published var mode: TransportMode = .waiting
    @Published var localIP: String = "Đang lấy IP..."
    @Published var outputRoute: String = "Loa ngoài"
    @Published var bufferMs: Double = 0
    @Published var packetsPerSec: Int = 0
    @Published var droppedPackets: Int = 0
    @Published private(set) var latePackets = 0
    @Published private(set) var underruns = 0
    @Published private(set) var effectiveTargetMs = 0.0
    @Published private(set) var lastHandoffMs: Double?
    @Published private(set) var pcIdle = false
    @Published private(set) var needsAudioRecovery = false
    @Published private(set) var usbPairingMessage: String?
    @Published var targetBufferMs = AudioRingBuffer.defaultTargetMs {
        didSet {
            guard targetBufferMs != oldValue else { return }
            ringBuffer.setTargetMs(targetBufferMs)
            UserDefaults.standard.set(targetBufferMs, forKey: Self.targetBufferKey)
            let allowReorder = targetBufferMs >= 25
            let maxAhead = AudioPacketReorder.maxAhead(forTargetMs: targetBufferMs)
            let waitMs = AudioPacketReorder.waitMs(forTargetMs: targetBufferMs)
            netQueue.async { [weak self] in
                guard let self = self else { return }
                self.allowReorder = allowReorder
                self.reorder.maxAhead = maxAhead
                self.reorderWaitMs = waitMs
            }
        }
    }
    @Published var statusMessage: String = "Nhấn Bắt đầu để lắng nghe âm thanh từ PC"

    private let ringBuffer = AudioRingBuffer()
    private let netQueue = DispatchQueue(label: "com.nikvn2105.nikaudio.net", qos: .userInteractive)

    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var telemetryTimer: Timer?
    private var restartWork: DispatchWorkItem?
    private var lastEngineStart: TimeInterval = 0
    private var audioInterrupted = false
    private var lanKey: SymmetricKey?
    private var lanSessions = LANSessionTable()
    private var usbKeyOffer: (token: UUID, key: Data, expiry: TimeInterval)?

    private enum ListenerTransport: String, CaseIterable {
        case usb = "USB TCP"
        case lan = "Wi-Fi UDP"
    }
    private var listeners: [ListenerTransport: NWListener] = [:]
    private var readyListeners: Set<ListenerTransport> = []
    private var networkListenerSession: UUID?
    private var activeTCPConnections: [NWConnection] = []
    private var activeUDPConnections: [NWConnection] = []
    private weak var authenticatedAudioConnection: NWConnection?
    private var listenerSession: UUID?
    private var listenerWaitMessages: [ListenerTransport: String] = [:]
    private var listenerStatus: String {
        listenerWaitMessages.values.sorted().first ?? "Đang chờ kết nối USB hoặc Wi-Fi trên cổng \(Self.port)"
    }
    private var lastPacketTime: TimeInterval = 0
    private var lastTransportIsUSB: Bool = false
    private var lastContactTime: TimeInterval = 0
    private var lastContactIsUSB = false
    private var lateCounter = 0
    private var handoffMs: Double?
    private var packetCounter: Int = 0
    private var droppedCounter: Int = 0
    private var lastSeq: UInt32 = 0
    private var acceptedSequences: UInt64 = 0
    private var allowReorder = false
    private var reorderWaitMs = AudioPacketReorder.waitMs
    private var reorder = AudioPacketReorder()
    private var reorderWork: DispatchWorkItem?
    private var lastTelemetryTime: TimeInterval = 0
    private var hasSeq: Bool = false

    override init() {
        if let saved = UserDefaults.standard.object(forKey: Self.targetBufferKey) as? Double,
           AudioRingBuffer.targetRange.contains(saved) {
            _targetBufferMs = Published(initialValue: saved)
        }
        super.init()
        updateLocalIP()
        updateOutputRoute()
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEngineConfigChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
    }

    deinit {
        restartWork?.cancel()
        telemetryTimer?.invalidate()
        engine?.stop()
        for listener in listeners.values { listener.cancel() }
        for connection in activeTCPConnections { connection.cancel() }
        for connection in activeUDPConnections { connection.cancel() }
        NotificationCenter.default.removeObserver(self)
    }

    func toggle() {
        if isRunning { stop() } else { start() }
    }

    func start() {
        guard !isRunning else { return }
        let session = UUID()
        listenerSession = session
        audioInterrupted = false
        needsAudioRecovery = false
        let key = try? LANPairing.key()
        let allowReorder = targetBufferMs >= 25
        let maxAhead = AudioPacketReorder.maxAhead(forTargetMs: targetBufferMs)
        let waitMs = AudioPacketReorder.waitMs(forTargetMs: targetBufferMs)
        ringBuffer.setTargetMs(targetBufferMs)
        ringBuffer.reset()

        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.hasSeq = false
            self.allowReorder = allowReorder
            self.reorder.maxAhead = maxAhead
            self.reorderWaitMs = waitMs
            self.droppedCounter = 0
            self.packetCounter = 0
            self.lastPacketTime = 0
            self.lastContactTime = 0
            self.lastTelemetryTime = 0
            self.lateCounter = 0
            self.handoffMs = nil
            self.lanKey = key.map { SymmetricKey(data: $0) }
            self.lanSessions.clear()
        }

        do {
            try setupAudioSessionAndEngine()
            netQueue.async { [weak self] in
                guard let self = self else { return }
                self.networkListenerSession = session
                for transport in ListenerTransport.allCases {
                    self.startListener(for: transport, session: session)
                }
            }
            isRunning = true
            droppedPackets = 0
            latePackets = 0
            underruns = 0
            lastHandoffMs = nil
            statusMessage = listenerStatus
            updateLocalIP()
            updateOutputRoute()
            startTelemetry()
        } catch {
            stop(message: "Lỗi khởi động: \(error.localizedDescription)")
        }
    }

    func stop(message: String = "Đã dừng") {
        BulkTraffic.shared.update(lanActive: false, underruns: 0)
        cancelUSBPairing()
        let sessionWasOpen = listenerSession != nil
        listenerSession = nil
        restartWork?.cancel()
        restartWork = nil
        listenerWaitMessages.removeAll()
        telemetryTimer?.invalidate()
        telemetryTimer = nil

        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.networkListenerSession = nil
            for listener in self.listeners.values { listener.cancel() }
            self.listeners.removeAll()
            self.readyListeners.removeAll()

            for conn in self.activeTCPConnections { conn.cancel() }
            self.activeTCPConnections.removeAll()
            for conn in self.activeUDPConnections { conn.cancel() }
            self.activeUDPConnections.removeAll()
            self.authenticatedAudioConnection = nil
            self.lanSessions.clear()
            self.lanKey = nil
            self.packetCounter = 0
            self.hasSeq = false
            self.clearReorder()
            self.ringBuffer.reset()
        }

        engine?.stop()
        engine = nil
        sourceNode = nil
        ringBuffer.reset()
        if sessionWasOpen {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        isRunning = false
        needsAudioRecovery = false
        mode = .waiting
        packetsPerSec = 0
        bufferMs = 0
        pcIdle = false
        effectiveTargetMs = 0
        statusMessage = message
    }

    private func setupAudioSessionAndEngine() throws {
        engine?.stop()
        engine = nil
        sourceNode = nil

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setPreferredSampleRate(48000.0)
        let ioDuration = targetBufferMs >= 40 ? 0.010 : 0.005
        try session.setPreferredIOBufferDuration(ioDuration)
        try session.setActive(true)

        let newEngine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000.0, channels: 2) else {
            throw NSError(domain: "NiKAudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "Không tạo được AudioFormat 48kHz"])
        }

        let rb = self.ringBuffer
        let src = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let count = Int(frameCount)
            if abl.count >= 2,
               let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                rb.pull(left: leftPtr, right: rightPtr, frameCount: count)
            } else if abl.count == 1,
                      let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                rb.pull(left: ptr, right: nil, frameCount: count)
            }
            return noErr
        }

        newEngine.attach(src)
        newEngine.connect(src, to: newEngine.mainMixerNode, format: format)
        newEngine.prepare()
        try newEngine.start()

        lastEngineStart = ProcessInfo.processInfo.systemUptime
        self.engine = newEngine
        self.sourceNode = src
    }

    func pairingCode(renew: Bool = false) throws -> String {
        let key = try (renew ? LANPairing.renewKey() : LANPairing.key())
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.lanKey = SymmetricKey(data: key)
            if renew {
                self.lanSessions.clear()
                self.clearReorder()
            }
        }
        return key.map { String(format: "%02x", $0) }.joined()
    }

    func allowUSBPairing() {
        guard isRunning else { return }
        do {
            let key = try LANPairing.key()
            let token = UUID()
            usbPairingMessage = "Trong 30 giây, bấm Ghép đôi qua USB trên PC."
            netQueue.async { [weak self] in
                self?.usbKeyOffer = (token, key, ProcessInfo.processInfo.systemUptime + 30)
            }
            netQueue.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self = self, self.usbKeyOffer?.token == token else { return }
                self.usbKeyOffer = nil
                DispatchQueue.main.async { self.usbPairingMessage = "Đã hết thời gian gửi khóa." }
            }
        } catch {
            usbPairingMessage = error.localizedDescription
        }
    }

    func cancelUSBPairing() {
        usbPairingMessage = nil
        netQueue.async { [weak self] in self?.usbKeyOffer = nil }
    }

    private func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address):
            return address.rawValue.first == 127
        case .ipv6(let address):
            return address == IPv6Address("::1")
        default:
            return false
        }
    }

    private func replyToUSBPairing(_ request: Data, connection: NWConnection) {
        guard request == Data([78, 73, 75, 80, 1, 0, 0, 0]), isLoopback(connection.endpoint),
              let offer = usbKeyOffer, ProcessInfo.processInfo.systemUptime < offer.expiry,
              offer.key.count == 32 else {
            connection.cancel()
            return
        }
        usbKeyOffer = nil
        let header = Data([78, 73, 75, 81, 1, 0, 32, 0]) // NIKQ, version 1, 32-byte key
        connection.send(content: header + offer.key, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            if error != nil {
                connection.cancel()
            } else {
                self?.netQueue.asyncAfter(deadline: .now() + 3) { connection.cancel() }
            }
            DispatchQueue.main.async {
                self?.usbPairingMessage = error == nil
                    ? "Đã gửi khóa. Xác nhận lưu trên Windows." : "Không gửi được khóa. Hãy thử lại."
            }
        })
    }

    func recoverAudio() {
        guard isRunning else { return }
        audioInterrupted = false
        scheduleEngineRestart()
    }

    func recoverAudioIfNeeded() {
        guard isRunning, audioInterrupted || engine?.isRunning != true else { return }
        recoverAudio()
    }

    private func scheduleEngineRestart(attempt: Int = 0) {
        guard let session = listenerSession, isRunning, !audioInterrupted else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.listenerSession == session, !self.audioInterrupted else { return }
            self.restartWork = nil
            self.engine?.stop()
            self.ringBuffer.prepareForRouteChange()
            do {
                try self.setupAudioSessionAndEngine()
                self.statusMessage = self.listenerStatus
                self.needsAudioRecovery = false
                self.updateOutputRoute()
            } catch {
                self.statusMessage = "Lỗi khôi phục âm thanh: \(error.localizedDescription)"
                if attempt < 2 {
                    self.scheduleEngineRestart(attempt: attempt + 1)
                } else {
                    self.needsAudioRecovery = true
                }
            }
        }
        restartWork = work
        let delay = attempt == 0 ? 180 : 500 * attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
    }

    // Listener ownership and retries stay on netQueue.
    private func startListener(for transport: ListenerTransport, session: UUID, attempts: Int = 0) {
        guard networkListenerSession == session, listeners[transport] == nil,
              let port = NWEndpoint.Port(rawValue: Self.port) else { return }

        let parameters: NWParameters
        switch transport {
        case .usb:
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            parameters = NWParameters(tls: nil, tcp: tcp)
            // usbmux connects to the phone's loopback interface.
            parameters.requiredInterfaceType = .loopback
        case .lan:
            parameters = .udp
            parameters.serviceClass = .interactiveVoice
        }
        parameters.allowLocalEndpointReuse = true

        do {
            let listener = try NWListener(using: parameters, on: port)
            listeners[transport] = listener
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self = self, let listener = listener, self.listeners[transport] === listener else {
                    connection.cancel()
                    return
                }
                switch transport {
                case .usb: self.handleTCPConnection(connection)
                case .lan: self.handleUDPConnection(connection)
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self = self, let listener = listener, self.listeners[transport] === listener else { return }
                switch state {
                case .ready:
                    self.readyListeners.insert(transport)
                    self.reportListener(transport, session: session, message: nil)
                case let .waiting(error):
                    self.reportListener(transport, session: session,
                                        message: "Đang chờ mở cổng \(Self.port) (\(transport.rawValue)): \(error.localizedDescription)")
                case let .failed(error):
                    self.listeners.removeValue(forKey: transport)
                    listener.cancel()
                    let attempt = self.readyListeners.remove(transport) == nil ? attempts : 0
                    self.retryListener(transport, session: session, attempts: attempt, error: error)
                default:
                    break
                }
            }
            listener.start(queue: netQueue)
        } catch {
            retryListener(transport, session: session, attempts: attempts, error: error)
        }
    }

    private func retryListener(_ transport: ListenerTransport, session: UUID, attempts: Int, error: Error) {
        reportListener(transport, session: session,
                       message: "Lỗi mở cổng \(Self.port) (\(transport.rawValue)), đang thử lại: \(error.localizedDescription)")
        let delay = 1 << min(attempts, 3)
        netQueue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
            self?.startListener(for: transport, session: session, attempts: min(attempts + 1, 3))
        }
    }

    private func reportListener(_ transport: ListenerTransport, session: UUID, message: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.listenerSession == session else { return }
            self.listenerWaitMessages[transport] = message
            self.statusMessage = self.listenerStatus
        }
    }

    private func handleTCPConnection(_ conn: NWConnection) {
        activeTCPConnections.append(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            switch state {
            case .failed, .cancelled:
                self.activeTCPConnections.removeAll { $0 === conn }
            default:
                break
            }
        }
        conn.start(queue: netQueue)
        receiveTCPChunk(conn: conn, stream: TCPStream())
    }

    private final class TCPStream {
        var buffer = Data()
        var identifiedAsAudio = false
    }

    private func receiveTCPChunk(conn: NWConnection, stream: TCPStream) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self = self, self.activeTCPConnections.contains(where: { $0 === conn }) else { return }
            if let data = data, !data.isEmpty {
                stream.buffer.append(data)
                if !stream.identifiedAsAudio {
                    if stream.buffer.count < 4 {
                        if isComplete || error != nil { conn.cancel() }
                        else { self.receiveTCPChunk(conn: conn, stream: stream) }
                        return
                    }
                    if stream.buffer.prefix(4) == Data("NIKP".utf8) {
                        if stream.buffer.count >= 8 {
                            self.replyToUSBPairing(stream.buffer, connection: conn)
                        } else if isComplete || error != nil {
                            conn.cancel()
                        } else {
                            self.receiveTCPChunk(conn: conn, stream: stream)
                        }
                        return
                    }
                    stream.identifiedAsAudio = true
                }
                self.parseTCPStream(&stream.buffer)
            }
            if isComplete || error != nil {
                conn.cancel()
                self.activeTCPConnections.removeAll { $0 === conn }
                return
            }
            self.receiveTCPChunk(conn: conn, stream: stream)
        }
    }

    private func parseTCPStream(_ buffer: inout Data) {
        var offset = buffer.startIndex
        let end = buffer.endIndex
        while end - offset >= 12 {
            if buffer[offset] == 0x4E,
               buffer[offset + 1] == 0x49,
               buffer[offset + 2] == 0x4B,
               buffer[offset + 3] == 0x41 {
                let rel = offset - buffer.startIndex
                let seq = buffer.readUInt32LE(at: rel + 4)
                let payloadLen = Int(buffer.readUInt16LE(at: rel + 8))
                let flags = buffer.readUInt16LE(at: rel + 10)
                if !isValidPacket(payloadLen: payloadLen, flags: flags) {
                    offset += 4
                    continue
                }
                let totalLen = 12 + payloadLen
                if end - offset < totalLen { break }
                let payload = buffer.subdata(in: (offset + 12)..<(offset + totalLen))
                offset += totalLen
                self.ingestPacket(seq: seq, payload: payload, isUSB: true, captureResumed: flags == 2)
            } else {
                offset += 1
            }
        }
        let consumed = offset - buffer.startIndex
        if consumed > 0 {
            buffer.removeFirst(consumed)
        }
    }

    private func handleUDPConnection(_ conn: NWConnection) {
        if activeUDPConnections.count >= 16,
           let index = activeUDPConnections.firstIndex(where: { $0 !== authenticatedAudioConnection }) {
            activeUDPConnections.remove(at: index).cancel()
        }
        activeUDPConnections.append(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            switch state {
            case .failed, .cancelled:
                self.activeUDPConnections.removeAll { $0 === conn }
            default:
                break
            }
        }
        conn.start(queue: netQueue)
        receiveUDPMessage(conn: conn)
    }

    private func receiveUDPMessage(conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self, self.activeUDPConnections.contains(where: { $0 === conn }) else { return }
            if let data = data { self.handleLANDatagram(data, connection: conn) }
            if error == nil {
                self.receiveUDPMessage(conn: conn)
            } else {
                conn.cancel()
                self.activeUDPConnections.removeAll { $0 === conn }
            }
        }
    }

    private func isValidPacket(payloadLen: Int, flags: UInt16) -> Bool {
        ((flags == 0 || flags == 2) && payloadLen == 480) || (flags == 1 && payloadLen == 0)
    }

    private func hasMagic(_ data: Data, _ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        guard data.count >= 4 else { return false }
        let s = data.startIndex
        return data[s] == b0 && data[s + 1] == b1 && data[s + 2] == b2 && data[s + 3] == b3
    }

    private func handleLANDatagram(_ data: Data, connection: NWConnection) {
        guard let key = lanKey else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if data.count == 4 + LANPairing.nonceSize + LANPairing.tagSize,
           hasMagic(data, 0x4E, 0x49, 0x4B, 0x44) {
            let signed = data.dropLast(LANPairing.tagSize)
            let tag = data.suffix(LANPairing.tagSize)
            guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: signed, using: key) else { return }
            let challenge = Data(signed.dropFirst(4))
            let session = lanSessions.session(for: challenge, now: now) {
                guard let nonce = LANPairing.randomBytes(count: LANPairing.nonceSize) else { return nil }
                let material = HMAC<SHA256>.authenticationCode(for: nonce, using: key)
                return LANSession(challenge: challenge, nonce: nonce, expiresAt: now + 25,
                                  key: SymmetricKey(data: Data(material)),
                                  lastAudioSeq: nil, lastHeartbeatSeq: nil)
            }
            guard let session = session else { return }
            var response = Data("NIKR".utf8)
            response.append(challenge)
            response.append(session.nonce)
            response.append(contentsOf: HMAC<SHA256>.authenticationCode(for: response, using: key))
            connection.send(content: response, completion: .idempotent)
            return
        }

        let prefixSize = 12 + LANPairing.nonceSize
        guard data.count >= prefixSize + LANPairing.cipherTagSize,
              hasMagic(data, 0x4E, 0x49, 0x4B, 0x41) else { return }
        let payloadLen = Int(data.readUInt16LE(at: 8))
        let flags = data.readUInt16LE(at: 10)
        guard isValidPacket(payloadLen: payloadLen, flags: flags),
              data.count == prefixSize + payloadLen + LANPairing.cipherTagSize else { return }
        let prefix = data.prefix(prefixSize)
        let nonce = Data(prefix.suffix(LANPairing.nonceSize))
        guard var session = lanSessions.lookup(nonce, now: now) else { return }
        let seq = data.readUInt32LE(at: 4)
        guard let payload = session.decrypt(data, prefixSize: prefixSize, payloadLength: payloadLen,
                                            flags: flags) else { return }
        guard session.accept(seq: seq, heartbeat: flags == 1, maxAhead: reorder.maxAhead) else {
            if flags != 1 { recordLatePacket(seq: seq) }
            return
        }
        lanSessions.update(session, audio: flags != 1)
        authenticatedAudioConnection = connection
        ingestPacket(seq: seq, payload: payload, isUSB: false, captureResumed: flags == 2)
    }

    private func recordLatePacket(seq: UInt32) {
        guard hasSeq else { return }
        let behind = Int64(Int32(bitPattern: lastSeq &- seq))
        if behind > 0 && (behind >= 64 || (acceptedSequences & (1 << behind)) == 0) {
            lateCounter += 1
        }
    }

    private func ingestPacket(seq: UInt32, payload: Data, isUSB: Bool, captureResumed: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if payload.isEmpty {
            ringBuffer.markSenderIdle()
            if now - lastPacketTime > 0.4 && (isUSB || !lastContactIsUSB || now - lastContactTime > 0.7) {
                lastContactTime = now
                lastContactIsUSB = isUSB
            }
            return
        }
        let packet = AudioPacketReorder.Packet(seq: seq, payload: payload, isUSB: isUSB, captureResumed: captureResumed)
        let delta = Int32(bitPattern: seq &- lastSeq)
        let continuing = hasSeq && now - lastPacketTime <= 1
        if continuing && allowReorder && !isUSB && !captureResumed && reorder.hold(packet, after: lastSeq) {
            if reorderWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.drainReorder(flush: true, now: ProcessInfo.processInfo.systemUptime)
                }
                reorderWork = work
                netQueue.asyncAfter(deadline: .now() + .milliseconds(reorderWaitMs), execute: work)
            }
            return
        }
        if !continuing {
            clearReorder()
        } else if delta > 1 && !reorder.isEmpty {
            drainReorder(flush: true, now: now, before: seq)
        }
        commitAudio(packet, now: now)
        if !reorder.isEmpty { drainReorder(flush: false, now: now) }
    }

    private func drainReorder(flush: Bool, now: TimeInterval, before seq: UInt32? = nil) {
        while let packet = reorder.next(after: lastSeq, flush: flush, before: seq) {
            commitAudio(packet, now: now)
        }
        if reorder.isEmpty {
            reorderWork?.cancel()
            reorderWork = nil
        }
    }

    private func clearReorder() {
        reorderWork?.cancel()
        reorderWork = nil
        let maxAhead = reorder.maxAhead
        reorder = AudioPacketReorder(maxAhead: maxAhead)
    }

    private func commitAudio(_ packet: AudioPacketReorder.Packet, now: TimeInterval) {
        let seq = packet.seq
        let isUSB = packet.isUSB
        let gap = now - lastPacketTime
        if hasSeq && gap <= 1 {
            let delta = Int32(bitPattern: seq &- lastSeq)
            if delta <= 0 {
                recordLatePacket(seq: seq)
                return
            }
            acceptedSequences = delta < 64 ? (acceptedSequences << delta) | 1 : 1
            if delta < 1000 { droppedCounter += Int(delta - 1) }
            if delta > 1 && delta <= 3 && !packet.captureResumed {
                ringBuffer.concealPacketLoss(frames: Int(delta - 1) * 120)
            }
        } else {
            acceptedSequences = 1
        }
        if hasSeq && isUSB != lastTransportIsUSB { handoffMs = gap * 1000 }

        hasSeq = true
        lastSeq = seq
        lastTransportIsUSB = isUSB
        lastPacketTime = now
        lastContactTime = now
        lastContactIsUSB = isUSB
        packetCounter += 1
        ringBuffer.pushPCM16(packet.payload, isUSB: isUSB, captureResumed: packet.captureResumed)
    }

    private func startTelemetry() {
        telemetryTimer?.invalidate()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, let session = self.listenerSession else { return }
            self.netQueue.async {
                let now = ProcessInfo.processInfo.systemUptime
                let currentMode: TransportMode
                if self.lastContactTime > 0 && now - self.lastContactTime < 1.0 {
                    currentMode = self.lastContactIsUSB ? .usb : .lan
                } else {
                    currentMode = .waiting
                }
                let elapsed = self.lastTelemetryTime > 0 ? max(0.1, now - self.lastTelemetryTime) : 0.5
                self.lastTelemetryTime = now
                let pps = Int(Double(self.packetCounter) / elapsed)
                self.packetCounter = 0
                self.ringBuffer.updateAdaptiveTarget(activeLAN: currentMode == .lan && pps > 200,
                                                     elapsed: min(elapsed, 1))
                let dropped = self.droppedCounter
                let diagnostics = self.ringBuffer.diagnostics()
                let late = self.lateCounter
                let handoff = self.handoffMs
                let idle = currentMode != .waiting && now - self.lastPacketTime > 0.5

                DispatchQueue.main.async {
                    guard self.listenerSession == session else { return }
                    self.mode = currentMode
                    self.packetsPerSec = pps
                    self.droppedPackets = dropped
                    self.bufferMs = diagnostics.bufferMs
                    self.effectiveTargetMs = diagnostics.targetMs
                    BulkTraffic.shared.update(lanActive: currentMode == .lan && !idle,
                                              underruns: diagnostics.underruns)
                    self.underruns = diagnostics.underruns
                    self.latePackets = late
                    self.lastHandoffMs = handoff
                    self.pcIdle = idle
                }
            }
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        updateOutputRoute()
        guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
              reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
        DispatchQueue.main.async { [weak self] in self?.scheduleEngineRestart() }
    }

    @objc private func handleEngineConfigChange(_ notification: Notification) {
        guard let changedEngine = notification.object as? AVAudioEngine else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.engine === changedEngine,
                  !changedEngine.isRunning ||
                  ProcessInfo.processInfo.systemUptime - self.lastEngineStart > 0.5 else { return }
            self.scheduleEngineRestart()
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.audioInterrupted = false
            self?.scheduleEngineRestart()
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
        let optionBits = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionBits).contains(.shouldResume)
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isRunning else { return }
            switch type {
            case .began:
                self.audioInterrupted = true
                self.needsAudioRecovery = true
                self.restartWork?.cancel()
                self.restartWork = nil
            case .ended:
                if shouldResume {
                    self.recoverAudio()
                } else {
                    self.audioInterrupted = true
                    self.needsAudioRecovery = true
                }
            @unknown default:
                break
            }
        }
    }

    func updateOutputRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let name = outputs.first?.portName ?? "Loa ngoài"
        DispatchQueue.main.async { self.outputRoute = name }
    }

    func updateLocalIP() {
        var address = "Không có Wi-Fi"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr {
            var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
            while let current = ptr {
                let flags = Int32(current.pointee.ifa_flags)
                ptr = current.pointee.ifa_next
                guard let socketAddress = current.pointee.ifa_addr else { continue }
                let addr = socketAddress.pointee
                if (flags & (IFF_UP | IFF_RUNNING | IFF_LOOPBACK)) == (IFF_UP | IFF_RUNNING),
                   addr.sa_family == UInt8(AF_INET) {
                    let name = String(cString: current.pointee.ifa_name)
                    if name == "en0" {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        getnameinfo(
                            socketAddress,
                            socklen_t(addr.sa_len),
                            &hostname,
                            socklen_t(hostname.count),
                            nil,
                            0,
                            NI_NUMERICHOST
                        )
                        address = String(cString: hostname)
                        break
                    }
                }
            }
            freeifaddrs(ifaddr)
        }
        DispatchQueue.main.async { self.localIP = address }
    }
}

private extension Data {
    func readUInt32LE(at offset: Int) -> UInt32 {
        let idx = startIndex + offset
        let b0 = UInt32(self[idx])
        let b1 = UInt32(self[idx + 1]) << 8
        let b2 = UInt32(self[idx + 2]) << 16
        let b3 = UInt32(self[idx + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        let idx = startIndex + offset
        let b0 = UInt16(self[idx])
        let b1 = UInt16(self[idx + 1]) << 8
        return b0 | b1
    }
}

@main
struct NiKAudioApp: App {
    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView()
                    .tabItem { Label("Âm thanh", systemImage: "waveform") }
                FileTransferView()
                    .tabItem { Label("Tệp", systemImage: "folder") }
            }
            .tint(GlassTheme.mint)
            .preferredColorScheme(.dark)
        }
    }
}
