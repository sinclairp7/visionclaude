import Foundation
import Combine
import UIKit

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

@MainActor
class SessionViewModel: ObservableObject {
    @Published var state: SessionState = .disconnected
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .channel

    // Wake word / sleep
    @Published var isAsleep: Bool = false
    private var awaitingRequest = false          // said just "Jawvis" -> next sentence needs no wake word
    private var autoSleepTask: Task<Void, Never>?

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            speechManager.setAppleVoice(identifier: config.appleVoiceIdentifier, rate: config.speechRate)
            if oldValue.autoSleepMinutes != config.autoSleepMinutes { scheduleAutoSleep() }
            config.save()
        }
    }

    // Frame sources
    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet { switchFrameSource() }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        rayBanManager.startMonitoringRegistration()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .assign(to: &$isConnected)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audioUrl in
            Task { @MainActor [weak self] in
                guard let self else { return }

                self.transcript.append(TranscriptMessage(role: .assistant, text: text))
                self.isProcessing = false

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.isConnected, self.state == .speaking else { return }
                            self.startListening()
                        }
                    }
                } else {
                    // Fallback to local TTS
                    self.state = .speaking
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    try? AudioSessionManager.shared.configureForVoiceChat()
                    self.startActiveFrameSource()
                    self.isAsleep = false
                    self.scheduleAutoSleep()
                    // With the wake word on, start listening right away (hands-free)
                    if self.config.wakeWordEnabled {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                            guard let self, self.isConnected, !self.speechManager.isListening else { return }
                            self.startListening()
                        }
                    }
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.state = .disconnected
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = "I scanned a \(code.type) code: \(code.value). What is this?"
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = "I scanned a \(code.type) code: \(code.value). What is this?"
        Task { await self.sendText(message) }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil

        // If the server is the standalone gateway (e.g. on Windows), use REST mode
        if let health = try? await bridge.checkHealth(),
           health.status == "ok", health.mode != "channel", health.uptime != nil {
            print("[Session] Gateway server detected — using REST mode")
            bridge.stopWebSocket()          // stop any leftover WebSocket retries from an earlier attempt
            bridge.mode = .gateway
            bridge.isConnected = true
            bridge.onStatus?("connected")   // same setup as a channel connect: audio, camera/glasses, idle state
            return
        }

        // Otherwise channel mode (WebSocket -> Claude Code session)
        bridge.mode = .channel
        bridge.connectWebSocket()

        // Also check health endpoint for status
        do {
            let health = try await bridge.checkHealth()
            if health.status == "ok" {
                print("[Session] Channel server health OK")
            }
        } catch {
            print("[Session] Health check failed (channel may still connect via WS): \(error.localizedDescription)")
        }
    }

    func disconnect() {
        autoSleepTask?.cancel()
        isAsleep = false
        awaitingRequest = false
        speechManager.stopListening()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        state = .disconnected
    }

    func connectGlasses() async {
        await rayBanManager.register()
    }

    // MARK: - Frame Source

    private func switchFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()

        if activeFrameSource == .rayBan {
            // Reconfigure audio session for Bluetooth, then route mic
            try? AudioSessionManager.shared.configureForVoiceChat()
            // Retry mic routing after DAT SDK has had time to set up streaming
            // The SDK may reset the audio route when it starts
            for delay in [0.5, 1.5, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    AudioSessionManager.shared.routeToBluetoothMicIfAvailable()
                }
            }
            if isConnected && !speechManager.isListening {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.startListening()
                }
            }
        }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        print("[Session] Speaking interrupted by user — resuming listening")
        // Brief delay for audio session to settle after stopping playback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Voice

    func toggleListening() {
        if speechManager.isListening {
            speechManager.stopListening()
            state = .idle
        } else {
            startListening()
        }
    }

    func startListening() {
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        do {
            try speechManager.startListening()
            state = .listening
            errorMessage = nil
        } catch {
            errorMessage = "Mic: \(error.localizedDescription)"
        }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                await self?.handleVoiceInput(text)
            }
        }

        // Keep the mic alive: recognition can stop by itself (timeouts, audio route changes)
        speechManager.onRecognitionStopped = { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.isConnected, !self.isProcessing,
                      !self.speechManager.isSpeaking, !self.speechManager.isListening else { return }
                self.startListening()
            }
        }

        speechManager.setPauseThreshold(config.speechPauseThreshold)
        speechManager.setAppleVoice(identifier: config.appleVoiceIdentifier, rate: config.speechRate)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.speechManager.stopListening()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await handleUserSpeech(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func handleUserSpeech(_ text: String) async {
        guard !isProcessing else { return }
        isProcessing = true

        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = modeManager.activeMode.systemPrompt
        let fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // Grab latest frame
        var image: Data?
        let source: String
        switch activeFrameSource {
        case .iPhone:
            image = cameraManager.consumeFrame()
            source = "iphone"
        case .rayBan:
            image = rayBanManager.consumeFrame()
            source = "rayban"
        }

        if bridge.mode == .channel {
            // Channel mode: send via WebSocket or HTTP upload
            if let imageData = image, imageData.count > 100_000 {
                // Large images: use HTTP multipart (avoids base64 bloat)
                do {
                    try await bridge.uploadImage(text: fullText, image: imageData, source: source)
                } catch {
                    print("[Session] Upload error, falling back to WS: \(error)")
                    bridge.sendMessage(text: fullText, image: imageData, source: source)
                }
            } else {
                // Small images or text-only: send via WebSocket
                bridge.sendMessage(text: fullText, image: image, source: source)
            }
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")
            // Reply comes back via onReply callback — don't set isProcessing = false here

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText,
                                                         images: image.map { [$0] } ?? [],
                                                         think: config.thinkingEnabled)
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                observeSpeechCompletion()
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
                resumeListening()
            }
            isProcessing = false
            scheduleAutoSleep()
        }
    }

    private func observeSpeechCompletion() {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isConnected, self.state == .speaking else { return }
                self.startListening()
            }
            .store(in: &cancellables)
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
    }

    // MARK: - Wake word ("Jawvis"), sleep, and thinking commands
    //
    //  "Jawvis, what am I looking at?"          -> answers
    //  "Jawvis"  ...  "what is this?"           -> bare wake word, then the next sentence is the request
    //  "Jawvis, go to sleep"                    -> pauses the camera; only listens for "Jawvis"
    //  "Jawvis, wake up" / "Jawvis, <request>"  -> wakes (restarts the camera) and answers
    //  "Jawvis, enable thinking, <request>"     -> turns thinking on (stays on), then answers
    //  "Jawvis, disable thinking, <request>"    -> turns thinking off, then answers
    //
    // Speech recognition usually hears "Jawvis" as "Jarvis", so close matches are accepted.

    private static let wakeVariants: [[String]] = [
        ["jawvis"], ["jarvis"], ["javis"], ["jervis"], ["jarvus"], ["jarvas"], ["jarvis's"],
        ["java's"], ["javas"], ["java", "is"], ["jaw", "vis"], ["jaws"], ["jarbis"],
    ]
    private static let sleepPhrases = [["go", "to", "sleep"], ["go", "sleep"], ["sleep"],
                                       ["good", "night"], ["goodnight"], ["sleep", "mode"]]
    private static let wakePhrases = [["wake", "up"]]
    private static let thinkOnPhrases = [["enable", "thinking"], ["turn", "on", "thinking"],
                                         ["thinking", "on"], ["think", "harder"], ["enable", "think"]]
    private static let thinkOffPhrases = [["disable", "thinking"], ["turn", "off", "thinking"],
                                          ["thinking", "off"], ["stop", "thinking"], ["disable", "think"]]
    private static let fillerWords: Set<String> = ["and", "then", "also", "please", "okay", "ok", "so"]

    /// Lower-case a word and strip punctuation around it ("Jarvis," -> "jarvis").
    private static func norm(_ word: Substring) -> String {
        let straight = word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let edges = CharacterSet.punctuationCharacters.union(.symbols).subtracting(CharacterSet(charactersIn: "'"))
        return straight.trimmingCharacters(in: edges).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
    }

    /// If `words` starts (within the first few words) with one of `phrases`, returns the words after it.
    private static func strip(_ phrases: [[String]], from words: [Substring], within lookahead: Int = 0) -> [Substring]? {
        let normalized = words.map(norm)
        for start in 0...min(lookahead, max(words.count - 1, 0)) {
            for phrase in phrases where start + phrase.count <= words.count {
                if Array(normalized[start..<(start + phrase.count)]) == phrase {
                    return Array(words[(start + phrase.count)...])
                }
            }
        }
        return nil
    }

    private static func dropFillers(_ words: [Substring]) -> [Substring] {
        var w = words
        while let first = w.first, fillerWords.contains(norm(first)) || norm(first).isEmpty { w.removeFirst() }
        return w
    }

    private func handleVoiceInput(_ text: String) async {
        // Wake word turned off in Settings: behave like the original app
        guard config.wakeWordEnabled else {
            if isAsleep { await wakeUp() }
            await handleUserSpeech(text)
            return
        }

        var words = text.split(whereSeparator: { $0.isWhitespace })

        if let afterWake = Self.strip(Self.wakeVariants, from: words, within: 3) {
            words = Self.dropFillers(afterWake)
            awaitingRequest = false
        } else if awaitingRequest && !isAsleep {
            awaitingRequest = false            // follow-up right after a bare "Jawvis"
        } else {
            resumeListening()                  // not talking to Jawvis: ignore
            return
        }

        // Sleep
        if Self.strip(Self.sleepPhrases, from: words) != nil {
            goToSleep(announce: true)
            return
        }

        // Wake + thinking toggles
        var acknowledgements: [String] = []
        if let rest = Self.strip(Self.wakePhrases, from: words) { words = Self.dropFillers(rest) }
        if let rest = Self.strip(Self.thinkOnPhrases, from: words) {
            config.thinkingEnabled = true
            acknowledgements.append("Thinking enabled.")
            words = Self.dropFillers(rest)
        } else if let rest = Self.strip(Self.thinkOffPhrases, from: words) {
            config.thinkingEnabled = false
            acknowledgements.append("Thinking disabled.")
            words = Self.dropFillers(rest)
        }

        let wasAsleep = isAsleep
        if wasAsleep { await wakeUp() }

        let request = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if request.isEmpty {
            if !acknowledgements.isEmpty {
                say(acknowledgements.joined(separator: " "))
            } else {
                awaitingRequest = true
                say(wasAsleep ? "I'm awake." : "Yes?")
            }
            scheduleAutoSleep()
            return
        }

        await handleUserSpeech(request)
    }

    /// Speak a short reply, then go back to listening.
    private func say(_ text: String) {
        transcript.append(TranscriptMessage(role: .assistant, text: text))
        state = .speaking
        speechManager.speak(text)
        observeSpeechCompletion()
    }

    private func resumeListening() {
        guard isConnected else { return }
        startListening()
    }

    func goToSleep(announce: Bool) {
        autoSleepTask?.cancel()
        awaitingRequest = false
        isAsleep = true
        cameraManager.stop()
        rayBanManager.stop()
        print("[Session] Asleep — camera paused, listening only for the wake word")
        if announce { say("Going to sleep.") } else { resumeListening() }
    }

    /// Restart the camera and wait (up to ~20s) for the first frame so the question includes a picture.
    func wakeUp() async {
        guard isAsleep else { return }
        isAsleep = false
        print("[Session] Waking up — restarting camera")
        startActiveFrameSource()

        let deadline = Date().addingTimeInterval(activeFrameSource == .rayBan ? 20 : 4)
        while Date() < deadline {
            let frame: Data? = (activeFrameSource == .rayBan) ? rayBanManager.consumeFrame() : cameraManager.consumeFrame()
            if frame != nil { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        scheduleAutoSleep()
    }

    /// Pause the camera after the configured idle time (0 = never).
    func scheduleAutoSleep() {
        autoSleepTask?.cancel()
        let minutes = config.autoSleepMinutes
        guard minutes > 0, isConnected, !isAsleep else { return }
        autoSleepTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard let self, !Task.isCancelled, !self.isAsleep,
                  !self.isProcessing, !self.speechManager.isSpeaking else { return }
            self.goToSleep(announce: false)
        }
    }
}
