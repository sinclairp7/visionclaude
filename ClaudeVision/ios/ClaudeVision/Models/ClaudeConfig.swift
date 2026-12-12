import Foundation

struct ClaudeConfig: Codable {
    var gatewayHost: String = "MR-DULA-SOLUTIONS.local"
    var gatewayPort: Int = 18790
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsAPIKey: String = ""
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel (default)
    var channelToken: String = ""

    // Assistant behaviour
    var wakeWordEnabled: Bool = true          // only respond to sentences starting with "Jawvis"
    var autoSleepMinutes: Int = 2             // pause the camera after this many idle minutes (0 = never)
    var thinkingEnabled: Bool = false         // ask the model to "think harder" (slower)

    // Apple voice
    var appleVoiceIdentifier: String = ""     // "" = best available US English voice
    var speechRate: Double = 0.5              // 0.3 (slow) ... 0.6 (fast)

    init() {}

    // Tolerant decoding: settings saved by older versions (without the newer keys)
    // still load instead of resetting everything to defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ClaudeConfig()
        gatewayHost = try c.decodeIfPresent(String.self, forKey: .gatewayHost) ?? d.gatewayHost
        gatewayPort = try c.decodeIfPresent(Int.self, forKey: .gatewayPort) ?? d.gatewayPort
        videoFrameInterval = try c.decodeIfPresent(TimeInterval.self, forKey: .videoFrameInterval) ?? d.videoFrameInterval
        videoJPEGQuality = try c.decodeIfPresent(Double.self, forKey: .videoJPEGQuality) ?? d.videoJPEGQuality
        speechPauseThreshold = try c.decodeIfPresent(TimeInterval.self, forKey: .speechPauseThreshold) ?? d.speechPauseThreshold
        elevenLabsAPIKey = try c.decodeIfPresent(String.self, forKey: .elevenLabsAPIKey) ?? d.elevenLabsAPIKey
        elevenLabsVoiceId = try c.decodeIfPresent(String.self, forKey: .elevenLabsVoiceId) ?? d.elevenLabsVoiceId
        channelToken = try c.decodeIfPresent(String.self, forKey: .channelToken) ?? d.channelToken
        wakeWordEnabled = try c.decodeIfPresent(Bool.self, forKey: .wakeWordEnabled) ?? d.wakeWordEnabled
        autoSleepMinutes = try c.decodeIfPresent(Int.self, forKey: .autoSleepMinutes) ?? d.autoSleepMinutes
        thinkingEnabled = try c.decodeIfPresent(Bool.self, forKey: .thinkingEnabled) ?? d.thinkingEnabled
        appleVoiceIdentifier = try c.decodeIfPresent(String.self, forKey: .appleVoiceIdentifier) ?? d.appleVoiceIdentifier
        speechRate = try c.decodeIfPresent(Double.self, forKey: .speechRate) ?? d.speechRate
    }

    private enum CodingKeys: String, CodingKey {
        case gatewayHost, gatewayPort, videoFrameInterval, videoJPEGQuality, speechPauseThreshold
        case elevenLabsAPIKey, elevenLabsVoiceId, channelToken
        case wakeWordEnabled, autoSleepMinutes, thinkingEnabled, appleVoiceIdentifier, speechRate
    }

    var baseURL: URL {
        URL(string: "http://\(gatewayHost):\(gatewayPort)")!
    }

    var wsURL: URL {
        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = gatewayHost
        comps.port = gatewayPort
        comps.path = "/ws"
        if !channelToken.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: channelToken)]
        }
        return comps.url!
    }

    var chatURL: URL { baseURL.appendingPathComponent("chat") }
    var healthURL: URL { baseURL.appendingPathComponent("health") }
    var toolsURL: URL { baseURL.appendingPathComponent("tools") }

    // MARK: - Persistence

    private static let storageKey = "ClaudeConfig"

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let config = try? JSONDecoder().decode(ClaudeConfig.self, from: data) else {
            return ClaudeConfig()
        }
        return config
    }
}
