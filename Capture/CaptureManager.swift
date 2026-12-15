import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import AppKit
import OSLog

private let log = Logger(subsystem: "com.sfegette.radcap", category: "CaptureManager")

final class CaptureManager: NSObject, ObservableObject {

    // MARK: - Published State

    @Published var availableCameras: [AVCaptureDevice] = []
    @Published var availableMicrophones: [AVCaptureDevice] = []
    @Published var selectedCamera: AVCaptureDevice?
    @Published var selectedMicrophone: AVCaptureDevice?
    @Published var isRecording = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var cropMode: CropMode = .none
    @Published var recordingMode: RecordingMode = .videoAndAudio
    @Published var sessionRunning = false
    @Published var lastError: String?
    @Published var isSpeaking = false
    private(set) var windowVisible = false

    private let speechThreshold: Float = 0.008   // RMS ≈ -42 dBFS
    private var rmsLogCounter = 0
    private var micConfigureRetried = false

    // MARK: - Capture Session (session-queue only)

    let captureSession = AVCaptureSession()
    private var currentVideoInput: AVCaptureDeviceInput?
    private var currentAudioInput: AVCaptureDeviceInput?
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.sfegette.radcap.session", qos: .userInitiated)
    let outputQueue  = DispatchQueue(label: "com.sfegette.radcap.output",  qos: .userInitiated)

    // MARK: - Recording State (output-queue only)

    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStarted = false
    private var isRecordingInternal = false
    private var activeCropRect: CGRect = .zero
    private var speakingStateInternal = false
    private var speakingHoldWorkItem: DispatchWorkItem?
    private var reportedFailedWriter: AVAssetWriter?
    private var speechDetectionEnabled = false

    private var durationTimer: Timer?
    private var currentWriter: AVAssetWriter?   // main thread only
    private var heldWriterError: String?        // main thread only

    // Called on the main thread when the writer dies mid-recording.
    var onRecordingFailure: (() -> Void)?

    // MARK: - Types

    enum CropMode: String, CaseIterable, Identifiable {
        case none     = "Full Frame"
        case square   = "Square (1:1)"
        case vertical = "Vertical (9:16)"
        var id: String { rawValue }
    }

    enum RecordingMode: String, CaseIterable, Identifiable {
        case videoAndAudio = "Video + Audio"
        case audioOnly     = "Audio Only"
        var id: String { rawValue }
    }

    // MARK: - Init

    // Tests pass `false` to get a manager that never touches camera or microphone.
    init(configureCapture: Bool = true) {
        super.init()
        NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: captureSession,
            queue: nil
        ) { [weak self] note in
            guard let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error else { return }
            DispatchQueue.main.async { self?.lastError = "Session error: \(error.localizedDescription)" }
        }
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.discoverDevices()
            }
        }
        if configureCapture { requestPermissionsAndConfigure() }
    }

    // MARK: - Permissions

    private func requestPermissionsAndConfigure() {
        let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        log.info("Startup auth — audio: \(audioStatus.rawValue), video: \(videoStatus.rawValue)")

        let group = DispatchGroup()

        if videoStatus == .notDetermined {
            group.enter()
            AVCaptureDevice.requestAccess(for: .video) { _ in group.leave() }
        }
        if audioStatus == .notDetermined {
            group.enter()
            AVCaptureDevice.requestAccess(for: .audio) { _ in group.leave() }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.discoverDevices()

            var denied: [String] = []
            if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
                denied.append("Microphone access denied — open System Settings → Privacy & Security → Microphone to enable it.")
            }
            if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                denied.append("Camera access denied — open System Settings → Privacy & Security → Camera to enable it.")
            }
            if !denied.isEmpty { self.lastError = denied.joined(separator: "\n") }

            self.configureSession()
        }
    }

    // MARK: - Device Discovery

    func discoverDevices() {
        let videoTypes: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .continuityCamera,
            .deskViewCamera,
            .external
        ]
        let cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: videoTypes, mediaType: .video, position: .unspecified
        ).devices

        let micTypes: [AVCaptureDevice.DeviceType] = [
            .microphone,
            .external
        ]
        let mics = AVCaptureDevice.DiscoverySession(
            deviceTypes: micTypes, mediaType: .audio, position: .unspecified
        ).devices

        // Called on main thread; set synchronously so configureSession() sees the devices
        // when it dispatches to sessionQueue immediately after.
        availableCameras = cameras
        if selectedCamera == nil || !cameras.contains(where: { $0.uniqueID == selectedCamera?.uniqueID }) {
            selectedCamera = AVCaptureDevice.default(for: .video) ?? cameras.first
        }
        availableMicrophones = mics
        if selectedMicrophone == nil || !mics.contains(where: { $0.uniqueID == selectedMicrophone?.uniqueID }) {
            selectedMicrophone = AVCaptureDevice.default(for: .audio) ?? mics.first
        }
    }

    // MARK: - Session Lifecycle

    func setWindowVisible(_ visible: Bool) {
        windowVisible = visible
        if visible { discoverDevices() }
        updateSessionState()
    }

    private func updateSessionState() {
        let shouldRun = windowVisible || isRecording
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if shouldRun {
                if !self.captureSession.isRunning { self.captureSession.startRunning() }
            } else {
                if self.captureSession.isRunning { self.captureSession.stopRunning() }
            }
            DispatchQueue.main.async { self.sessionRunning = self.captureSession.isRunning }
        }
    }

    // MARK: - Mic Authorization Error Recovery

    // AVErrorApplicationIsNotAuthorizedToUseDevice (-11852) fires when the TCC grant was
    // created by a differently-signed binary (e.g. debug → Developer ID release). The
    // bundle-level authorizationStatus says "authorized" but device access is actually blocked.
    // Resetting the TCC entry forces a fresh prompt on next launch.
    private func handleMicInputError(_ error: Error, deviceName: String) {
        let code = (error as NSError).code
        log.error("AVCaptureDeviceInput(mic) failed for '\(deviceName)': \(error)")

        guard code == -11852 else {
            DispatchQueue.main.async { [weak self] in
                self?.lastError = "Could not open microphone \"\(deviceName)\": \(error.localizedDescription)"
            }
            return
        }

        // -11852 (AVErrorApplicationIsNotAuthorizedToUseDevice) fires when TCC and the
        // hardware disagree — common after a signing-identity change or tccutil reset.
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        log.info("Mic -11852: authorizationStatus = \(status.rawValue)")

        switch status {
        case .notDetermined:
            // TCC has no entry — request access to get the system prompt.
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                if granted {
                    log.info("Mic access granted after -11852; reconfiguring audio input")
                    self.reconfigureAudioInput()
                } else {
                    log.error("Mic access denied after -11852 prompt")
                    DispatchQueue.main.async { self.showMicResetAlert() }
                }
            }
        case .authorized:
            // TCC says authorized but device creation failed. On first use of a fresh TCC
            // grant the hardware isn't always ready immediately — retry once with a fresh
            // device reference before giving up.
            if !self.micConfigureRetried {
                self.micConfigureRetried = true
                log.info("Mic -11852 with .authorized — retrying in 1 s with fresh device")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.reconfigureAudioInput()
                }
            } else {
                log.error("Mic -11852 with .authorized after retry — showing reset alert")
                DispatchQueue.main.async { self.showMicResetAlert() }
            }
        case .denied:
            log.error("Mic access denied — user must enable in System Settings")
            DispatchQueue.main.async { self.showMicDeniedAlert() }
        default:
            log.error("Mic -11852 with status \(status.rawValue) — showing reset alert")
            DispatchQueue.main.async { self.showMicResetAlert() }
        }
    }

    private func reconfigureAudioInput() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            // Use a fresh device reference in case the stored one is stale.
            guard let mic = AVCaptureDevice.default(for: .audio) ?? self.selectedMicrophone else { return }
            log.info("reconfigureAudioInput — device: '\(mic.localizedName)' suspended:\(mic.isSuspended)")
            self.captureSession.beginConfiguration()
            if let old = self.currentAudioInput {
                self.captureSession.removeInput(old)
                self.currentAudioInput = nil
            }
            do {
                let input = try AVCaptureDeviceInput(device: mic)
                if self.captureSession.canAddInput(input) {
                    self.captureSession.addInput(input)
                    self.currentAudioInput = input
                    self.micConfigureRetried = false
                    log.info("Audio input re-added after recovery: \(mic.localizedName)")
                } else {
                    log.error("canAddInput false during audio recovery for: \(mic.localizedName)")
                }
            } catch {
                log.error("Audio input recovery failed: \(error)")
                DispatchQueue.main.async { self.showMicResetAlert() }
            }
            self.captureSession.commitConfiguration()
        }
    }

    private func showMicDeniedAlert() {
        let alert = NSAlert()
        alert.messageText = "Microphone Access Denied"
        alert.informativeText = "Radcap doesn't have permission to use the microphone.\n\nOpen System Settings → Privacy & Security → Microphone and enable Radcap, then relaunch."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Dismiss")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
    }

    private func showMicResetAlert() {
        let alert = NSAlert()
        alert.messageText = "Microphone Access Needs Reset"
        alert.informativeText = """
            Radcap's microphone permission has become stale — this can happen after updating, reinstalling, or running diagnostics on the app.

            To reset this app's microphone permission, open Terminal and run:

                tccutil reset Microphone com.sfegette.radcap

            Then quit and relaunch Radcap. macOS will prompt for microphone access again.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Terminal")
        alert.addButton(withTitle: "Dismiss")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"))
        }
    }

    // MARK: - Session Configuration

    func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureSession.beginConfiguration()
            self.captureSession.sessionPreset = .high

            if let camera = self.selectedCamera,
               let input = try? AVCaptureDeviceInput(device: camera),
               self.captureSession.canAddInput(input) {
                self.captureSession.addInput(input)
                self.currentVideoInput = input
            }

            let mic = self.selectedMicrophone ?? AVCaptureDevice.default(for: .audio)
            if let mic {
                log.info("Mic candidate: '\(mic.localizedName)' id:\(mic.uniqueID) suspended:\(mic.isSuspended) connected:\(mic.isConnected)")
                do {
                    let input = try AVCaptureDeviceInput(device: mic)
                    if self.captureSession.canAddInput(input) {
                        self.captureSession.addInput(input)
                        self.currentAudioInput = input
                        log.info("Audio input added: \(mic.localizedName)")
                    } else {
                        log.error("canAddInput returned false for mic: \(mic.localizedName)")
                    }
                } catch {
                    self.handleMicInputError(error, deviceName: mic.localizedName)
                }
            } else {
                log.error("No microphone device available during configureSession")
            }

            self.videoDataOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            self.videoDataOutput.alwaysDiscardsLateVideoFrames = true
            self.videoDataOutput.setSampleBufferDelegate(self, queue: self.outputQueue)
            if self.captureSession.canAddOutput(self.videoDataOutput) {
                self.captureSession.addOutput(self.videoDataOutput)
            }

            self.audioDataOutput.setSampleBufferDelegate(self, queue: self.outputQueue)
            if self.captureSession.canAddOutput(self.audioDataOutput) {
                self.captureSession.addOutput(self.audioDataOutput)
                log.info("Audio data output added to session")
            } else {
                log.error("canAddOutput returned false for audioDataOutput")
            }

            self.captureSession.commitConfiguration()
            log.info("Session configured — inputs: \(self.captureSession.inputs.count), outputs: \(self.captureSession.outputs.count)")
            self.captureSession.startRunning()

            DispatchQueue.main.async {
                self.sessionRunning = self.captureSession.isRunning
            }
        }
    }

    // MARK: - Device Switching

    func switchCamera(to device: AVCaptureDevice) {
        DispatchQueue.main.async { self.selectedCamera = device }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureSession.beginConfiguration()
            if let old = self.currentVideoInput { self.captureSession.removeInput(old) }
            if let input = try? AVCaptureDeviceInput(device: device),
               self.captureSession.canAddInput(input) {
                self.captureSession.addInput(input)
                self.currentVideoInput = input
            }
            self.captureSession.commitConfiguration()
        }
    }

    func switchMicrophone(to device: AVCaptureDevice) {
        DispatchQueue.main.async { self.selectedMicrophone = device }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureSession.beginConfiguration()
            if let old = self.currentAudioInput { self.captureSession.removeInput(old) }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.captureSession.canAddInput(input) {
                    self.captureSession.addInput(input)
                    self.currentAudioInput = input
                    log.info("Mic switched to: \(device.localizedName)")
                } else {
                    self.currentAudioInput = nil
                    log.error("canAddInput false when switching mic to: \(device.localizedName)")
                }
            } catch {
                self.currentAudioInput = nil
                self.handleMicInputError(error, deviceName: device.localizedName)
            }
            self.captureSession.commitConfiguration()
        }
    }

    // MARK: - Recording

    func toggleRecording() {
        if isRecording { stopRecording() } else { _ = startRecording() }
    }

    @discardableResult
    func startRecording() -> Bool {
        guard !isRecording else { return false }
        // lastError is not cleared here: an earlier recording's failure must stay visible until dismissed.

        let sourceDims: CMVideoDimensions
        if let camera = selectedCamera {
            sourceDims = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription)
        } else {
            sourceDims = CMVideoDimensions(width: 1280, height: 720)
        }
        let outDims  = croppedDimensions(from: sourceDims, mode: cropMode)
        let cropRect = makeCropRect(source: sourceDims, output: outDims)

        let outputDirectory = AppSettings.shared.effectiveOutputDirectory
        if let outputDirectoryError = Self.outputDirectoryValidationError(for: outputDirectory) {
            let message = "\(outputDirectoryError) Choose another folder in Settings."
            log.error("Output-directory preflight failed for \(outputDirectory.path, privacy: .public): \(outputDirectoryError, privacy: .public)")
            showWriterError(message)
            return false
        }

        let outputURL = generateOutputURL(in: outputDirectory)
        let fileType: AVFileType = recordingMode == .audioOnly ? AppSettings.shared.audioFormat.avFileType : AppSettings.shared.videoFormat.avFileType
        let outputFile = outputURL.lastPathComponent

        log.info("Preparing writer for \(outputFile, privacy: .public) mode=\(self.recordingMode.rawValue, privacy: .public) type=\(fileType.rawValue, privacy: .public) source=\(sourceDims.width)x\(sourceDims.height) output=\(outDims.width)x\(outDims.height)")

        guard let writer = try? AVAssetWriter(outputURL: outputURL, fileType: fileType) else {
            log.error("AVAssetWriter init failed for \(outputFile, privacy: .public) type=\(fileType.rawValue, privacy: .public)")
            DispatchQueue.main.async { self.showWriterError("Could not create output file at \(outputURL.path).") }
            return false
        }

        // Video writer input
        var vInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?

        if recordingMode == .videoAndAudio {
            let vSettings: [String: Any] = [
                AVVideoCodecKey:  AVVideoCodecType.h264,
                AVVideoWidthKey:  Int(outDims.width),
                AVVideoHeightKey: Int(outDims.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey:       10_000_000,
                    AVVideoProfileLevelKey:          AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalKey:   30
                ] as [String: Any]
            ]
            log.debug("Video writer settings for \(outputFile, privacy: .public): \(String(describing: vSettings), privacy: .public)")
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
            vi.expectsMediaDataInRealTime = true
            if writer.canAdd(vi) {
                writer.add(vi)
                vInput = vi
                let pixelAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey  as String: Int(outDims.width),
                    kCVPixelBufferHeightKey as String: Int(outDims.height)
                ]
                adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: vi,
                    sourcePixelBufferAttributes: pixelAttrs
                )
            }

            guard vInput != nil else {
                log.error("writer.canAdd(video) returned false for \(outputFile, privacy: .public) type=\(fileType.rawValue, privacy: .public)")
                DispatchQueue.main.async { self.showWriterError("Could not configure video encoding for the recording.") }
                return false
            }
        }

        // Use the capture output's recommended settings for this container.
        // Hardcoded LPCM/AAC settings caused two bugs: (1) AVAssetWriterInput throws an
        // uncaught NSException when settings are unsupported by the chosen container — the
        // crash in v1.0.3; (2) hardcoded 44.1 kHz doesn't match typical mic output (48 kHz),
        // silently dropping audio frames. recommendedAudioSettingsForAssetWriter returns
        // container-correct, mic-compatible settings that never trigger the exception.
        let aSettings = audioDataOutput.recommendedAudioSettingsForAssetWriter(writingTo: fileType)
        log.debug("Audio writer settings for \(outputFile, privacy: .public): \(String(describing: aSettings), privacy: .public)")
        let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        ai.expectsMediaDataInRealTime = true
        guard writer.canAdd(ai) else {
            log.error("writer.canAdd(audio) returned false for \(outputFile, privacy: .public) type=\(fileType.rawValue, privacy: .public) settings=\(String(describing: aSettings), privacy: .public)")
            DispatchQueue.main.async { self.showWriterError("Could not configure audio encoding for the recording.") }
            return false
        }
        writer.add(ai)

        guard writer.startWriting() else {
            log.error("writer.startWriting failed for \(outputFile, privacy: .public) status=\(self.writerStatusDescription(writer.status), privacy: .public) error=\(writer.error?.localizedDescription ?? "none", privacy: .public)")
            DispatchQueue.main.async {
                self.showWriterError(self.writerErrorMessage(prefix: "Could not start recording", writer: writer, outputURL: outputURL))
            }
            return false
        }

        log.info("Writer started for \(outputFile, privacy: .public) type=\(fileType.rawValue, privacy: .public)")

        beginRecording(writer: writer, videoInput: vInput, audioInput: ai, adaptor: adaptor, cropRect: cropRect)
        updateSessionState()
        return true
    }

    // Takes over a writer that has already started. Main thread only.
    func beginRecording(writer: AVAssetWriter,
                        videoInput: AVAssetWriterInput?,
                        audioInput: AVAssetWriterInput?,
                        adaptor: AVAssetWriterInputPixelBufferAdaptor? = nil,
                        cropRect: CGRect = .zero) {
        outputQueue.async { [weak self] in
            guard let self else { return }
            self.assetWriter        = writer
            self.videoWriterInput   = videoInput
            self.audioWriterInput   = audioInput
            self.pixelBufferAdaptor = adaptor
            self.activeCropRect     = cropRect
            self.sessionStarted     = false
            self.isRecordingInternal = true
            self.resetSpeakingState()
        }

        currentWriter = writer
        isRecording = true
        recordingDuration = 0
        durationTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.recordingDuration += 1
            // A writer can fail with no further samples arriving to reveal it.
            self.outputQueue.async { self.checkWriterHealth() }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        speechDetectionEnabled = false
        updateSessionState()
        durationTimer?.invalidate()
        durationTimer = nil
        isSpeaking = false
        if let held = heldWriterError {
            heldWriterError = nil
            showWriterError(held)
        }

        outputQueue.async { [weak self] in
            guard let self else { return }
            self.isRecordingInternal = false
            self.resetSpeakingState()
            self.videoWriterInput?.markAsFinished()
            self.audioWriterInput?.markAsFinished()
            let writer = self.assetWriter
            let outputURL = writer?.outputURL
            self.assetWriter        = nil
            self.videoWriterInput   = nil
            self.audioWriterInput   = nil
            self.pixelBufferAdaptor = nil
            self.sessionStarted     = false
            log.info("Stopping writer for \(outputURL?.lastPathComponent ?? "unknown", privacy: .public) status=\(self.writerStatusDescription(writer?.status), privacy: .public)")
            switch writer?.status {
            case .some(.writing):
                writer?.finishWriting { [weak self] in
                    self?.outputQueue.async { self?.handleWriterCompletion(writer, outputURL: outputURL) }
                }
            case .some(.unknown):
                writer?.cancelWriting()
                self.handleWriterCompletion(writer, outputURL: outputURL)
            case .some:
                self.handleWriterCompletion(writer, outputURL: outputURL)
            case .none:
                break
            }
        }
    }

    // MARK: - Helpers

    private func croppedDimensions(from src: CMVideoDimensions, mode: CropMode) -> CMVideoDimensions {
        let w = src.width, h = src.height
        switch mode {
        case .none:     return src
        case .square:
            let side = min(w, h)
            return CMVideoDimensions(width: side, height: side)
        case .vertical:
            let tw = Int32(Double(h) * 9.0 / 16.0)
            if tw <= w { return CMVideoDimensions(width: tw, height: h) }
            let th = Int32(Double(w) * 16.0 / 9.0)
            return CMVideoDimensions(width: w, height: min(th, h))
        }
    }

    private func makeCropRect(source src: CMVideoDimensions, output out: CMVideoDimensions) -> CGRect {
        CGRect(
            x: CGFloat(src.width  - out.width)  / 2,
            y: CGFloat(src.height - out.height) / 2,
            width: CGFloat(out.width),
            height: CGFloat(out.height)
        )
    }

    private func generateOutputURL(in outputDirectory: URL) -> URL {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HHmmss"
        let ext = recordingMode == .audioOnly ? AppSettings.shared.audioFormat.fileExtension : AppSettings.shared.videoFormat.fileExtension
        let name = "Radcap_\(fmt.string(from: Date())).\(ext)"
        return outputDirectory.appendingPathComponent(name)
    }

    static func outputDirectoryValidationError(for directory: URL) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "The selected recording folder is unavailable."
        }

        let probeURL = directory.appendingPathComponent(".radcap-write-probe-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probeURL.path, contents: Data()) else {
            return "The selected recording folder is not writable."
        }
        do {
            try FileManager.default.removeItem(at: probeURL)
            return nil
        } catch {
            return "The selected recording folder cannot be cleaned up after writing."
        }
    }

    var durationString: String {
        let t = Int(recordingDuration)
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    // MARK: - Pixel Buffer Crop

    private func cropPixelBuffer(_ src: CVPixelBuffer, to rect: CGRect, using pool: CVPixelBufferPool? = nil) -> CVPixelBuffer? {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }

        guard let srcBase = CVPixelBufferGetBaseAddress(src) else { return nil }

        let srcW   = CVPixelBufferGetWidth(src)
        let srcH   = CVPixelBufferGetHeight(src)
        let srcBPR = CVPixelBufferGetBytesPerRow(src)
        let fmt    = CVPixelBufferGetPixelFormatType(src)

        let cx = max(0, Int(rect.origin.x))
        let cy = max(0, Int(rect.origin.y))
        let cw = min(Int(rect.width),  srcW - cx)
        let ch = min(Int(rect.height), srcH - cy)
        guard cw > 0, ch > 0 else { return nil }

        var dst: CVPixelBuffer?
        let createStatus: CVReturn
        if let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess {
            createStatus = kCVReturnSuccess
        } else {
            createStatus = CVPixelBufferCreate(kCFAllocatorDefault, cw, ch, fmt, nil, &dst)
        }
        guard createStatus == kCVReturnSuccess, let dst else { return nil }

        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let dstBPR = CVPixelBufferGetBytesPerRow(dst)

        for row in 0..<ch {
            memcpy(
                dstBase.advanced(by: row * dstBPR),
                srcBase.advanced(by: (cy + row) * srcBPR + cx * 4),
                cw * 4
            )
        }
        return dst
    }

    // MARK: - Camera warmup (issue #29)
    //
    // Lock focus/exposure/WB at the start of the countdown so the camera cannot
    // re-adjust when the UI changes (window hides, overlay appears). The settings
    // are already stable at this point — locking just freezes them so the first
    // frame of the recording is clean.

    func prepareForRecording() {
        speechDetectionEnabled = true
        guard let camera = selectedCamera else { return }
        sessionQueue.async {
            guard (try? camera.lockForConfiguration()) != nil else { return }
            if camera.isFocusModeSupported(.locked)         { camera.focusMode         = .locked }
            if camera.isExposureModeSupported(.locked)      { camera.exposureMode      = .locked }
            if camera.isWhiteBalanceModeSupported(.locked)  { camera.whiteBalanceMode  = .locked }
            camera.unlockForConfiguration()
        }
    }

    func unprepareForRecording() {
        speechDetectionEnabled = false
        guard let camera = selectedCamera else { return }
        sessionQueue.async {
            guard (try? camera.lockForConfiguration()) != nil else { return }
            if camera.isFocusModeSupported(.continuousAutoFocus)         { camera.focusMode         = .continuousAutoFocus }
            if camera.isExposureModeSupported(.continuousAutoExposure)   { camera.exposureMode      = .continuousAutoExposure }
            if camera.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { camera.whiteBalanceMode = .continuousAutoWhiteBalance }
            camera.unlockForConfiguration()
        }
    }

    // MARK: - Writer completion (PR #24 / issue #20)

    // Output queue only.
    private func checkWriterHealth() {
        guard isRecordingInternal, let writer = assetWriter,
              writer.status == .failed || writer.status == .cancelled else { return }
        handleFailureWhileRecording(writer)
    }

    private func handleFailureWhileRecording(_ writer: AVAssetWriter) {
        isRecordingInternal = false
        publishWriterFailureIfNeeded(writerErrorMessage(prefix: "Recording failed while writing", writer: writer, outputURL: writer.outputURL), for: writer)
        DispatchQueue.main.async { [weak self] in
            // The user may have stopped, or started again, since this was queued.
            guard let self, self.isRecording, self.currentWriter === writer else { return }
            self.onRecordingFailure?()
        }
    }

    func handleWriterCompletion(_ writer: AVAssetWriter?, outputURL: URL?) {
        guard let writer else { return }
        switch writer.status {
        case .completed:
            log.info("Recording finalized: \(outputURL?.lastPathComponent ?? writer.outputURL.lastPathComponent, privacy: .public) status=\(self.writerStatusDescription(writer.status), privacy: .public)")
        case .failed:
            publishWriterFailureIfNeeded(writerErrorMessage(prefix: "Recording could not be saved", writer: writer, outputURL: outputURL), for: writer)
        case .cancelled:
            publishWriterFailureIfNeeded(writerErrorMessage(prefix: "Recording was cancelled", writer: writer, outputURL: outputURL), for: writer)
        case .unknown:
            publishWriterFailureIfNeeded(writerErrorMessage(prefix: "Recording stopped before the file could be finalized", writer: writer, outputURL: outputURL), for: writer)
        case .writing:
            publishWriterFailureIfNeeded("Recording is still writing and did not finish cleanly.", for: writer)
        @unknown default:
            publishWriterFailureIfNeeded("Recording ended in an unknown writer state.", for: writer)
        }
    }

    private func writerErrorMessage(prefix: String, writer: AVAssetWriter, outputURL: URL?) -> String {
        let file = outputURL?.lastPathComponent ?? writer.outputURL.lastPathComponent
        if let err = writer.error?.localizedDescription, !err.isEmpty { return "\(prefix) for \(file): \(err)" }
        return "\(prefix) for \(file)."
    }

    private func writerStatusDescription(_ status: AVAssetWriter.Status?) -> String {
        switch status {
        case .some(.unknown): return "unknown"
        case .some(.writing): return "writing"
        case .some(.completed): return "completed"
        case .some(.failed): return "failed"
        case .some(.cancelled): return "cancelled"
        case .none: return "nil"
        @unknown default: return "unknown-default"
        }
    }

    // Once per writer, so one recording's failure never hides another's.
    private func publishWriterFailureIfNeeded(_ message: String, for writer: AVAssetWriter) {
        guard reportedFailedWriter !== writer else { return }
        reportedFailedWriter = writer
        log.error("\(message)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // An earlier recording's error waits until the current one ends.
            if self.isRecording && self.currentWriter !== writer {
                self.heldWriterError = [self.heldWriterError, message].compactMap { $0 }.joined(separator: "\n")
            } else {
                self.showWriterError(message)
            }
        }
    }

    // Adds to an alert not yet dismissed, so one failure never replaces another.
    private func showWriterError(_ message: String) {
        lastError = [lastError, message].compactMap { $0 }.joined(separator: "\n")
    }

    // MARK: - Speaking state (PR #25 / issue #19)

    private func resetSpeakingState() {
        speakingHoldWorkItem?.cancel()
        speakingHoldWorkItem = nil
        speakingStateInternal = false
    }

    private func publishSpeakingState(_ speaking: Bool, rms: Float? = nil) {
        DispatchQueue.main.async { [weak self] in self?.isSpeaking = speaking }
        if speaking, let rms {
            log.debug("isSpeaking → true (rms=\(rms, format: .fixed(precision: 5)))")
        } else if !speaking {
            log.debug("isSpeaking → false")
        }
    }
}

// MARK: - Sample Buffer Delegates

extension CaptureManager: AVCaptureVideoDataOutputSampleBufferDelegate,
                           AVCaptureAudioDataOutputSampleBufferDelegate {

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {

        // Voice detection runs only while the recording flow is active (countdown through stop).
        if output === audioDataOutput, speechDetectionEnabled {
            measureAudioLevel(sampleBuffer)
        }

        if output === videoDataOutput {
            processSample(sampleBuffer, isVideo: true)
        } else if output === audioDataOutput {
            processSample(sampleBuffer, isVideo: false)
        }
    }

    // Writes one captured sample. Output queue only.
    func processSample(_ sampleBuffer: CMSampleBuffer, isVideo: Bool) {
        checkWriterHealth()
        guard isRecordingInternal,
              let writer = assetWriter,
              writer.status == .writing else { return }
        defer { checkWriterHealth() }   // a failed append is often the last sign of life

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
            log.info("Writer session started for \(writer.outputURL.lastPathComponent, privacy: .public) at \(CMTimeGetSeconds(pts), format: .fixed(precision: 3))s")
        }

        if isVideo {
            guard recordingMode == .videoAndAudio,
                  let vInput = videoWriterInput,
                  vInput.isReadyForMoreMediaData else { return }

            if cropMode == .none {
                if !vInput.append(sampleBuffer) {
                    log.error("Video append failed for \(writer.outputURL.lastPathComponent, privacy: .public) status=\(self.writerStatusDescription(writer.status), privacy: .public) error=\(writer.error?.localizedDescription ?? "none", privacy: .public)")
                }
            } else if let adaptor = pixelBufferAdaptor,
                      adaptor.assetWriterInput.isReadyForMoreMediaData,
                      let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                      let cropped = cropPixelBuffer(imageBuffer, to: activeCropRect, using: adaptor.pixelBufferPool) {
                if !adaptor.append(cropped, withPresentationTime: pts) {
                    log.error("Cropped video append failed for \(writer.outputURL.lastPathComponent, privacy: .public) status=\(self.writerStatusDescription(writer.status), privacy: .public) error=\(writer.error?.localizedDescription ?? "none", privacy: .public)")
                }
            } else {
                if !vInput.append(sampleBuffer) {
                    log.error("Fallback video append failed for \(writer.outputURL.lastPathComponent, privacy: .public) status=\(self.writerStatusDescription(writer.status), privacy: .public) error=\(writer.error?.localizedDescription ?? "none", privacy: .public)")
                }
            }

        } else {
            guard let aInput = audioWriterInput,
                  aInput.isReadyForMoreMediaData else { return }
            if !aInput.append(sampleBuffer) {
                log.error("Audio append failed for \(writer.outputURL.lastPathComponent, privacy: .public) status=\(self.writerStatusDescription(writer.status), privacy: .public) error=\(writer.error?.localizedDescription ?? "none", privacy: .public)")
            }
        }
    }

    // Called on outputQueue — dispatches result to main thread.
    private func measureAudioLevel(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0,
                                    lengthAtOffsetOut: nil,
                                    totalLengthOut: &totalLength,
                                    dataPointerOut: &dataPointer)
        guard let ptr = dataPointer, totalLength > 0 else { return }

        let raw = UnsafeRawPointer(ptr)
        var sumSq: Double = 0
        var sampleCount = 0

        if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 {
            let count = totalLength / 4
            let samples = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float32.self), count: count)
            for s in samples { sumSq += Double(s) * Double(s) }
            sampleCount = count
        } else if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 64 {
            let count = totalLength / 8
            let samples = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float64.self), count: count)
            for s in samples { sumSq += s * s }
            sampleCount = count
        } else if asbd.mBitsPerChannel == 16 {
            let count = totalLength / 2
            let samples = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Int16.self), count: count)
            let scale = 1.0 / Double(Int16.max)
            for s in samples { let f = Double(s) * scale; sumSq += f * f }
            sampleCount = count
        } else if asbd.mBitsPerChannel == 32 {
            let count = totalLength / 4
            let samples = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Int32.self), count: count)
            let scale = 1.0 / Double(Int32.max)
            for s in samples { let f = Double(s) * scale; sumSq += f * f }
            sampleCount = count
        }

        guard sampleCount > 0 else { return }
        let rms = Float(sqrt(sumSq / Double(sampleCount)))
        guard rms.isFinite else { return }

        // Log RMS every ~120 frames (~2 s at 60 fps) so Console shows audio is flowing.
        rmsLogCounter += 1
        if rmsLogCounter >= 120 {
            rmsLogCounter = 0
            log.debug("Audio RMS: \(rms, format: .fixed(precision: 5)) threshold: \(self.speechThreshold)")
        }

        updateSpeakingState(rms: rms)
    }

    // Called on outputQueue. Only edge transitions dispatch to the main thread.
    // Hold "speaking" for 800ms after audio drops below threshold to smooth
    // over natural breath gaps and brief mid-sentence pauses.
    private func updateSpeakingState(rms: Float) {
        if rms > speechThreshold {
            speakingHoldWorkItem?.cancel()
            speakingHoldWorkItem = nil
            if !speakingStateInternal {
                speakingStateInternal = true
                publishSpeakingState(true, rms: rms)
            }
        } else if speakingStateInternal, speakingHoldWorkItem == nil {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.speakingHoldWorkItem = nil
                guard self.speakingStateInternal else { return }
                self.speakingStateInternal = false
                self.publishSpeakingState(false)
            }
            speakingHoldWorkItem = workItem
            outputQueue.asyncAfter(deadline: .now() + 0.8, execute: workItem)
        }
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {}
}
