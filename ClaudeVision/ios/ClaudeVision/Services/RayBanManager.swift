import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK (1.x session-based API: DeviceSession -> Camera -> Stream)
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var deviceSelector: AutoDeviceSelector?
    private var stateToken: (any AnyListenerToken)?
    private var frameToken: (any AnyListenerToken)?
    private var errorToken: (any AnyListenerToken)?
    private var sessionErrorToken: (any AnyListenerToken)?
    private var startTask: Task<Void, Never>?
    private var deviceMonitorTask: Task<Void, Never>?
    private var devicesTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var lastSessionError: String?
    private var registrationTask: Task<Void, Never>?

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Diagnostics (shown in Settings under the glasses row)

    private var deviceSummary = "No glasses reported by Meta SDK yet"
    private var stepText = "Idle"

    private func refreshDiagnostics() {
        glassesName = "\(deviceSummary)\nStep: \(stepText)"
    }

    private func setStep(_ text: String) {
        stepText = text
        print("[RayBan] Step: \(text)")
        refreshDiagnostics()
    }

    private func describe(_ device: Device) -> String {
        let link: String
        switch device.linkState {
        case .connected: link = "linked"
        case .connecting: link = "linking"
        case .disconnected: link = "not linked"
        }
        return "\(device.nameOrId()) · \(device.deviceType().rawValue) · \(link) · \(device.compatibility().displayString)"
    }

    /// Watch every device the SDK knows about and surface name/type/link/compatibility.
    private func startDeviceDiagnostics(_ wearables: any WearablesInterface) {
        devicesTask?.cancel()
        devicesTask = Task { @MainActor in
            for await ids in wearables.devicesStream() {
                if ids.isEmpty {
                    self.deviceSummary = "Meta SDK sees no glasses"
                } else {
                    var lines: [String] = []
                    var needsFirmware = false
                    for id in ids {
                        if let device = wearables.deviceForIdentifier(id) {
                            lines.append(self.describe(device))
                            if device.compatibility() == .deviceUpdateRequired { needsFirmware = true }
                        } else {
                            lines.append("Unknown device")
                        }
                    }
                    self.deviceSummary = lines.joined(separator: "\n")
                    if needsFirmware {
                        self.connectionStatus = .error("Glasses firmware update required. Opening Meta AI…")
                        try? await wearables.openFirmwareUpdate()
                    }
                }
                self.refreshDiagnostics()
            }
        }
    }

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning else { return }

        // Re-check registration state directly from SDK
        let currentState = Wearables.shared.registrationState
        if currentState == .registered {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState)) — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting device session...")

        // Cancel any earlier attempt that is still running
        startTask?.cancel()
        deviceMonitorTask?.cancel()
        timeoutTask?.cancel()

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector
        startDeviceDiagnostics(wearables)

        // Monitor device availability
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                print("[RayBan] Active device: \(device != nil)")
                self.refreshDiagnostics()
            }
        }

        startTask = Task { @MainActor in
            // Clean up any session left over from a previous attempt
            if let old = self.deviceSession {
                old.stop()
                self.deviceSession = nil
            }
            self.lastSessionError = nil

            // 1. Wait until the SDK reports an available (powered-on, unfolded) device.
            //    Meta: create the session only after the device is available.
            self.setStep("1/5 waiting for glasses to be available")
            var waited = 0
            while !self.hasActiveDevice {
                if Task.isCancelled { return }
                if waited >= 30 {
                    self.connectionStatus = .error("Glasses not available after 30s. Wear them (hinges open) and check they're connected in Meta AI.")
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }

            do {
                // 2-3. Create and start the device session, retrying if it stops right away
                var startedSession: DeviceSession?
                for attempt in 1...3 {
                    if Task.isCancelled { return }
                    self.setStep("2/5 creating session (attempt \(attempt)/3)")
                    let session = try wearables.createSession(deviceSelector: selector)
                    self.deviceSession = session

                    self.sessionErrorToken = session.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
                        Task { @MainActor [weak self] in
                            self?.handleSessionError(error)
                        }
                    }

                    // Subscribe to state BEFORE starting (as in Meta's sample) so no transition is missed
                    let states = session.stateStream()
                    try session.start()
                    self.setStep("3/5 starting session (attempt \(attempt)/3)")

                    if await Self.waitForStart(session: session, states: states, timeoutSeconds: 20) {
                        startedSession = session
                        break
                    }

                    self.setStep("3/5 session stopped (attempt \(attempt)/3): \(self.lastSessionError ?? "no error reported")")
                    session.stop()
                    self.deviceSession = nil
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }

                guard let session = startedSession else {
                    self.connectionStatus = .error("Glasses session keeps stopping. Last error: \(self.lastSessionError ?? "none reported")")
                    return
                }

                // 4. Camera permission (Meta's sample checks it after the session starts)
                self.setStep("4/5 checking camera permission")
                do {
                    if try await wearables.checkPermissionStatus(.camera) != .granted {
                        self.setStep("4/5 requesting camera permission in Meta AI")
                        guard try await wearables.requestPermission(.camera) == .granted else {
                            self.connectionStatus = .error("Camera permission denied. Grant in Meta AI app.")
                            return
                        }
                    }
                } catch {
                    self.setStep("4/5 permission check failed (\(error)), continuing")
                }

                self.setStep("4/5 adding camera")

                // Attach the camera. Medium resolution at 24fps is lighter on the wireless link than high/30.
                let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 24)
                guard let camera = try session.addCamera(config: config) else {
                    self.connectionStatus = .error("Could not access the glasses camera.")
                    return
                }
                self.camera = camera
                let stream = camera.stream

                // Stream state
                self.stateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.setStep("5/5 stream state: \(state)")
                        switch state {
                        case .streaming:
                            self.isRunning = true
                            self.connectionStatus = .connected
                        case .stopped:
                            self.isRunning = false
                            self.connectionStatus = .disconnected
                        case .waitingForDevice, .starting, .stopping, .paused:
                            self.connectionStatus = .connecting
                        @unknown default:
                            break
                        }
                    }
                }

                // Video frames
                self.frameToken = stream.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
                    guard let uiImage = videoFrame.makeUIImage() else { return }
                    Task { @MainActor [weak self] in
                        guard let self else { return }

                        // Always update preview
                        self.latestImage = uiImage
                        self.frameCount += 1

                        // Throttle JPEG for Claude
                        let now = Date()
                        if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                            self.lastCaptureTime = now
                            if let jpegData = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                                self.latestFrame = jpegData
                            }
                        }
                    }
                }

                // Stream errors
                self.errorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let msg = self.formatError(error)
                        print("[RayBan] Stream error: \(msg)")
                        self.connectionStatus = .error(msg)
                    }
                }

                // 4. Start streaming
                self.setStep("5/5 starting video stream")
                stream.start()

                // If no video within 30s, report the stream state
                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    if !self.isRunning {
                        self.connectionStatus = .error("Video stream didn't start after 30s (\(self.stepText)).")
                    }
                }
            } catch let error as DeviceSessionError {
                self.handleSessionError(error)
            } catch {
                print("[RayBan] Unexpected error: \(error)")
                self.connectionStatus = .error("Glasses error: \(error.localizedDescription)")
            }
        }
    }

    /// Waits for the session to reach `.started`. Returns false if it stops or times out.
    private static func waitForStart(session: DeviceSession,
                                     states: AsyncStream<DeviceSessionState>,
                                     timeoutSeconds: UInt64) async -> Bool {
        if session.state == .started { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var sawStarting = false
                for await state in states {
                    print("[RayBan] Session state: \(state)")
                    switch state {
                    case .started: return true
                    case .starting: sawStarting = true
                    case .stopped where sawStarting: return false
                    default: break
                    }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func handleSessionError(_ error: DeviceSessionError) {
        lastSessionError = error.description
        print("[RayBan] Session error: \(error)")
        setStep("session error: \(error.description)")
        connectionStatus = .error(error.errorDescription ?? error.description)
        if error == .datAppOnTheGlassesUpdateRequired {
            Task { try? await Wearables.shared.openDATGlassesAppUpdate() }
        }
    }

    func stop() {
        startTask?.cancel()
        startTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        devicesTask?.cancel()
        devicesTask = nil
        let tokens: [(any AnyListenerToken)?] = [stateToken, frameToken, errorToken, sessionErrorToken]
        Task { for token in tokens { await token?.cancel() } }
        stateToken = nil
        frameToken = nil
        errorToken = nil
        sessionErrorToken = nil
        camera?.stop()
        camera = nil
        deviceSession?.stop()
        deviceSession = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceSelector = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }


    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges (and put them on) to stream."
        case .thermalHot: return "Glasses overheating. Streaming paused."
        case .batteryLow: return "Glasses battery low."
        case .peakPowerLimit: return "Glasses at power limit. Try again shortly."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError: return "Video stream failed. Restart app."
        case .audioStreamingError: return "Audio stream failed."
        case .photoCaptureFailed: return "Photo capture failed."
        case .internalError: return "Internal SDK error. Restart app."
        @unknown default: return "Unknown glasses error."
        }
    }
}
