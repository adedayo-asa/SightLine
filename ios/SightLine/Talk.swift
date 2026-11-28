import AVFoundation
import SwiftUI

/// Talk mode: a spoken back-and-forth with the SightLine agent (ElevenLabs Agents, Claude as the brain),
/// over the agent WebSocket directly, using Apple's own audio stack (no SDK, no WebRTC download).
///
/// Protocol (ElevenLabs Agents WebSocket): open a signed URL from our backend, send
/// conversation_initiation_client_data, stream 16 kHz PCM mic audio as user_audio_chunk, play the
/// agent's audio events, stop playback on interruption, answer ping with pong, and answer
/// client_tool_call with client_tool_result. The agent sees through the glasses via two tools:
/// - look(question): grab what the glasses see and ask Claude about it (cloud /look)
/// - scan_room(mode): run the full clutter scan or progress check and update the cards on screen
@MainActor
@Observable
final class Talk {
    enum Status: Equatable {
        case off, connecting, listening, thinking, speaking
        case failed(String)

        var label: String {
            switch self {
            case .off, .failed: return "Talk"
            case .connecting: return "Connecting…"
            case .listening: return "Listening…"
            case .thinking: return "Thinking…"
            case .speaking: return "Speaking…"
            }
        }
    }

    private(set) var status: Status = .off
    private(set) var lastUser: String?
    private(set) var lastAgent: String?
    var active: Bool {
        switch status {
        case .off, .failed: return false
        default: return true
        }
    }

    @ObservationIgnored private weak var model: AppModel?
    /// Called when a conversation ends, so the app can go back to listening for "Michael".
    @ObservationIgnored var onEnded: (() -> Void)?
    /// Said straight after the wake word ("Michael, where should this go?"); sent as the first message.
    @ObservationIgnored private var firstQuestion: String?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let player = AVAudioPlayerNode()
    @ObservationIgnored private var converter: AVAudioConverter?
    @ObservationIgnored private var outRate: Double = 16000
    @ObservationIgnored private var inRate: Double = 16000
    @ObservationIgnored private var pendingBuffers = 0
    /// Audio events up to this id were interrupted by the user and must not be played.
    @ObservationIgnored private var interruptedUpTo = -1

    func attach(_ model: AppModel) { self.model = model }

    func toggle() { if active { stop() } else { model?.startConversation(firstQuestion: nil) } }

    // MARK: - Start / stop

    func start(firstQuestion: String? = nil) {
        guard let model, !active else { return }
        status = .connecting
        lastUser = nil
        lastAgent = nil
        let q = firstQuestion?.trimmingCharacters(in: .whitespaces) ?? ""
        self.firstQuestion = q.isEmpty ? nil : q
        let server = model.serverURL, token = model.token
        Task {
            do {
                Log.d("talk: asking mic permission")
                guard await Self.microphoneAllowed() else {
                    status = .failed("SightLine needs microphone access. Allow it in Settings > SightLine.")
                    return
                }
                Log.d("talk: mic ok, fetching signed URL")
                let url = try await API.convaiSignedURL(server: server, token: token)
                Log.d("talk: got URL, configuring audio")
                try configureAudio()
                Log.d("talk: audio running")
                let ws = URLSession.shared.webSocketTask(with: url)
                socket = ws
                ws.resume()
                var initiation: [String: Any] = ["type": "conversation_initiation_client_data"]
                var override: [String: Any] = ["tts": ["voice_id": model.voiceID, "speed": model.voiceSpeed]]
                if self.firstQuestion != nil {
                    // They already asked something after "Michael": skip the greeting and answer that.
                    override["agent"] = ["first_message": ""]
                }
                initiation["conversation_config_override"] = override
                // The agent's prompt and greeting use {{assistant_name}}: whatever the user called them.
                initiation["dynamic_variables"] = ["assistant_name": model.assistantName]
                send(initiation)
                receiveLoop(ws)
                Log.d("talk socket opened")
            } catch {
                Log.d("talk failed: \(error)")
                teardown()
                status = .failed("Couldn't start Talk. \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        Log.d("talk stop")
        teardown()
        status = .off
        onEnded?()
    }

    private func teardown() {
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        pendingBuffers = 0
    }

    private static func microphoneAllowed() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplication.requestRecordPermission { cont.resume(returning: $0) }
        }
    }

    // MARK: - Audio

    private func configureAudio() throws {
        // voiceChat mode turns on Apple's echo cancellation; the shared setup routes mic + speech through the glasses.
        AudioSetup.activate(voiceChat: true)

        try engine.inputNode.setVoiceProcessingEnabled(true)
        if !engine.attachedNodes.contains(player) { engine.attach(player) }
        let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outRate, channels: 1, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)

        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: inRate, channels: 1, interleaved: true)!
        converter = AVAudioConverter(from: micFormat, to: sendFormat)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: micFormat) { [weak self] buffer, _ in
            self?.sendMic(buffer, to: sendFormat)
        }
        engine.prepare()
        try engine.start()
        player.play()
    }

    /// Mic tap (audio thread): convert to 16 kHz mono Int16 and send as base64.
    nonisolated private func sendMic(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) {
        guard let converter = converterSnapshot else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return }
        let data = Data(bytes: ch[0], count: Int(out.frameLength) * 2)
        let message = "{\"user_audio_chunk\":\"\(data.base64EncodedString())\"}"
        socketSnapshot?.send(.string(message)) { _ in }
    }

    // Snapshots read from the audio thread; set on the main actor before audio starts.
    nonisolated(unsafe) private var converterSnapshot: AVAudioConverter?
    nonisolated(unsafe) private var socketSnapshot: URLSessionWebSocketTask?

    private func play(base64: String, eventID: Int) {
        guard eventID > interruptedUpTo, let data = Data(base64Encoded: base64), data.count >= 2 else { return }
        let frames = data.count / 2
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outRate, channels: 1, interleaved: false)!
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let dst = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        pendingBuffers += 1
        status = .speaking
        player.scheduleBuffer(buf) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                if self.pendingBuffers == 0, self.status == .speaking { self.status = .listening }
            }
        }
        if !player.isPlaying { player.play() }
    }

    // MARK: - Socket

    private func send(_ object: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { error in if let error { Log.d("talk send error: \(error)") } }
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) {
        converterSnapshot = converter
        socketSnapshot = ws
        Task { [weak self] in
            while true {
                let message: URLSessionWebSocketTask.Message
                do { message = try await ws.receive() } catch {
                    await MainActor.run {
                        guard let self, self.socket === ws else { return }
                        Log.d("talk socket closed: \(error.localizedDescription)")
                        self.teardown()
                        self.status = .off
                        self.onEnded?()
                    }
                    return
                }
                guard case .string(let text) = message,
                      let event = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
                await self?.handle(event)
            }
        }
    }

    private func handle(_ e: [String: Any]) async {
        switch e["type"] as? String {
        case "conversation_initiation_metadata":
            let md = e["conversation_initiation_metadata_event"] as? [String: Any]
            Log.d("talk ready: out \(md?["agent_output_audio_format"] ?? "?") in \(md?["user_input_audio_format"] ?? "?")")
            status = .listening
            if let q = firstQuestion {
                firstQuestion = nil
                lastUser = q
                send(["type": "user_message", "text": q])
            }
        case "audio":
            let a = e["audio_event"] as? [String: Any]
            if let b64 = a?["audio_base_64"] as? String { play(base64: b64, eventID: a?["event_id"] as? Int ?? 0) }
        case "interruption":
            // The user started talking over the agent: drop what's queued so it stops at once.
            interruptedUpTo = (e["interruption_event"] as? [String: Any])?["event_id"] as? Int ?? interruptedUpTo
            player.stop()
            player.play()
            pendingBuffers = 0
            status = .listening
        case "user_transcript":
            lastUser = (e["user_transcription_event"] as? [String: Any])?["user_transcript"] as? String
            lastUserSpeech = Date()
            status = .thinking
        case "agent_response":
            lastAgent = (e["agent_response_event"] as? [String: Any])?["agent_response"] as? String
        case "ping":
            let id = (e["ping_event"] as? [String: Any])?["event_id"] as? Int ?? 0
            send(["type": "pong", "event_id": id])
        case "client_tool_call":
            guard let call = e["client_tool_call"] as? [String: Any],
                  let name = call["tool_name"] as? String, let id = call["tool_call_id"] as? String else { return }
            let params = call["parameters"] as? [String: Any] ?? [:]
            status = .thinking
            await runTool(name: name, id: id, params: params)
        default:
            break
        }
    }

    /// Whether Michael is free to make an unprompted remark (connected, not mid-sentence, nobody talking).
    var canInterject: Bool { status == .listening && Date().timeIntervalSince(lastUserSpeech) > 3 }
    @ObservationIgnored private var lastUserSpeech = Date.distantPast

    /// Tell Michael what the camera just noticed so he can mention it. Sent as a message clearly marked as
    /// coming from the camera, not the user (his prompt explains these).
    func cameraNoticed(_ remark: String) {
        guard canInterject else { return }
        Log.d("camera update -> assistant: \(remark)")
        send(["type": "user_message", "text": "[Camera update, not the user speaking] \(remark)"])
    }

    private func runTool(name: String, id: String, params: [String: Any]) async {
        Log.d("tool \(name) \(params)")
        var result = ""
        var isError = false
        do {
            guard let model else { throw ClientToolErrorText.failed }
            switch name {
            case "look":
                result = try await model.lookForAgent(params["question"] as? String ?? "What am I looking at?")
            case "scan_room":
                result = try await model.scanForAgent(progress: (params["mode"] as? String) == "progress")
            default:
                throw ClientToolErrorText.unknownTool(name)
            }
        } catch {
            result = error.localizedDescription
            isError = true
        }
        send(["type": "client_tool_result", "tool_call_id": id, "result": result, "is_error": isError])
    }
}
