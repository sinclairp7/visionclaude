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
    private var registrationTask: Task<Void, Never>?

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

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

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector

        // Monitor device availability
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                if device != nil {
                    self.glassesName = "Meta Glasses"
                    print("[RayBan] Device active")
                } else {
                    self.glassesName = "No Device"
                    print("[RayBan] No active device")
                }
            }
        }

        startTask = Task { @MainActor in
            // 1. Camera permission (granted through the Meta AI app)
            do {
                let status = try await wearables.checkPermissionStatus(.camera)
                print("[RayBan] Camera permission status: \(status)")
                if status != .granted {
                    print("[RayBan] Requesting camera permission (will open Meta AI)...")
                    let result = try await wearables.requestPermission(.camera)
                    if result != .granted {
                        self.connectionStatus = .error("Camera permission denied. Grant in Meta AI app.")
                        return
                    }
                }
            } catch {
                // Developer Mode may bypass permissions; try to continue
                print("[RayBan] Permission check error: \(error) — continuing")
            }

            do {
                // 2. Create and start a device session
                let session = try wearables.createSession(deviceSelector: selector)
                self.deviceSession = session

                self.sessionErrorToken = session.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        print("[RayBan] Session error: \(error)")
                        self.connectionStatus = .error(error.errorDescription ?? error.description)
                    }
                }

                try session.start()

                // Wait until the session is started
                if session.state != .started {
                    for await state in session.stateStream() {
                        print("[RayBan] Session state: \(state)")
                        if state == .started { break }
                        if state == .stopped {
                            self.connectionStatus = .error("Glasses session stopped. Check the glasses are on and connected.")
                            return
                        }
                    }
                }

                // 3. Attach the camera and configure the video stream (30fps, 720x1280)
                let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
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
                        print("[RayBan] Stream state: \(state)")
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
                stream.start()
                print("[RayBan] Stream start requested")
            } catch let error as DeviceSessionError {
                print("[RayBan] Session error: \(error)")
                self.connectionStatus = .error(error.errorDescription ?? error.description)
            } catch {
                print("[RayBan] Unexpected error: \(error)")
                self.connectionStatus = .error("Glasses error: \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        startTask?.cancel()
        startTask = nil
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
