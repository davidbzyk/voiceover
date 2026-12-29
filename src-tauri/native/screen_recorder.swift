import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import ScreenCaptureKit

// MARK: - C FFI String Helpers

private func toCString(_ str: String) -> UnsafeMutablePointer<CChar> {
    return strdup(str)!
}

private func toJSONCString(_ obj: [String: Any]) -> UnsafeMutablePointer<CChar> {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let str = String(data: data, encoding: .utf8) {
        return toCString(str)
    }
    return toCString("{\"ok\":false,\"error\":\"Failed to serialize response\"}")
}

@_cdecl("vo_free_string")
public func vo_free_string(_ ptr: UnsafeMutablePointer<CChar>?) {
    if let ptr = ptr {
        free(ptr)
    }
}

@_cdecl("vo_native_capture_supported")
public func vo_native_capture_supported() -> Bool {
    if #available(macOS 14.0, *) {
        return true
    }
    return false
}

// MARK: - Audio Input Enumeration

@_cdecl("vo_list_audio_inputs")
public func vo_list_audio_inputs() -> UnsafeMutablePointer<CChar> {
    let defaultId = AVCaptureDevice.default(for: .audio)?.uniqueID
    let deviceTypes: [AVCaptureDevice.DeviceType]
    if #available(macOS 14.0, *) {
        deviceTypes = [.microphone, .external]
    } else {
        deviceTypes = [.builtInMicrophone, .externalUnknown]
    }
    let session = AVCaptureDevice.DiscoverySession(
        deviceTypes: deviceTypes,
        mediaType: .audio,
        position: .unspecified
    )
    let items: [[String: Any]] = session.devices.map { dev in
        [
            "id": dev.uniqueID,
            "label": dev.localizedName,
            "isDefault": dev.uniqueID == defaultId
        ]
    }
    if let data = try? JSONSerialization.data(withJSONObject: items, options: []),
       let str = String(data: data, encoding: .utf8) {
        return toCString(str)
    }
    return toCString("[]")
}

// MARK: - Stopped Callback Type

public typealias VOStoppedCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void

// MARK: - Picker Observer (macOS 14+)

@available(macOS 14.0, *)
private final class PickerObserver: NSObject, SCContentSharingPickerObserver {
    private let lock = NSLock()
    private var completed = false
    private var onResult: ((Result<SCContentFilter?, Error>) -> Void)?

    init(onResult: @escaping (Result<SCContentFilter?, Error>) -> Void) {
        self.onResult = onResult
    }

    private func finish(_ result: Result<SCContentFilter?, Error>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let cb = onResult
        onResult = nil
        lock.unlock()

        DispatchQueue.main.async {
            let picker = SCContentSharingPicker.shared
            picker.remove(self)
            picker.isActive = false
        }
        cb?(result)
    }

    func cancelExternally() {
        finish(.success(nil))
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        finish(.success(nil))
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        finish(.success(filter))
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        finish(.failure(error))
    }
}

// MARK: - Recording Session (macOS 14+)

@available(macOS 14.0, *)
private final class NativeRecorderManager: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = NativeRecorderManager()

    private let stateLock = NSLock()
    private let writerQueue = DispatchQueue(label: "com.voiceover.native-recorder.writer", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.voiceover.native-recorder.audio", qos: .userInitiated)
    private let webcamQueue = DispatchQueue(label: "com.voiceover.native-recorder.webcam", qos: .userInitiated)

    // Picker state (guarded by stateLock)
    private var activePickerObserver: PickerObserver?
    private var pendingFilter: SCContentFilter?
    private var audioSyncClock: CMClock?

    // Lifecycle generation counter (guarded by stateLock) to prevent cancelled startups
    // or overlapping cancels from mutating a newer recording session.
    private var recordingGeneration: UInt64 = 0
    // Generation currently owned by writerQueue state
    private var activeRecordingGeneration: UInt64 = 0

    // Active recording state (accessed on writerQueue)
    private var stream: SCStream?
    private var captureSession: AVCaptureSession?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?

    // Timing & pause tracking (accessed on writerQueue)
    private var isRecording = false
    private var isPaused = false
    private var sessionStarted = false
    private var sessionStartPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastAudioPTS: CMTime = .invalid
    private var pauseStartHostTime: CMTime = .invalid
    private var pausedTimeOffset: CMTime = .zero
    private var framesWritten: Int = 0
    private var lastRawVideoBuffer: CVPixelBuffer?
    private var lastVideoWallClock: CFAbsoluteTime = 0
    private var keepaliveTimer: DispatchSourceTimer?

    // Video output config
    private var outputWidth: Int = 0
    private var outputHeight: Int = 0
    private var captureScaleFactor: CGFloat = 2.0

    // Webcam compositing state
    private var webcamEnabled = false
    private var webcamPosition = "bottom-right"
    private let webcamLock = NSLock()
    private var latestWebcamBuffer: CVPixelBuffer?
    private var webcamFrameSeq: UInt64 = 0
    private var lastCompositedWebcamSeq: UInt64 = 0
    private lazy var ciContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()

    // External stop notification
    private var onStoppedCallback: VOStoppedCallback?
    private var onStoppedCtx: UnsafeMutableRawPointer?

    // MARK: Picker

    func pickCaptureSource(mode: String, captureScreenshot: Bool) -> [String: Any] {
        // Cancel any lingering picker first
        cancelPicker()

        let semaphore = DispatchSemaphore(value: 0)
        var pickResult: Result<SCContentFilter?, Error> = .success(nil)

        let observer = PickerObserver { result in
            pickResult = result
            semaphore.signal()
        }

        stateLock.lock()
        activePickerObserver = observer
        pendingFilter = nil
        stateLock.unlock()

        DispatchQueue.main.async {
            let picker = SCContentSharingPicker.shared
            var config = SCContentSharingPickerConfiguration()
            config.allowsChangingSelectedContent = false
            let style: SCShareableContentStyle
            if mode == "window" {
                config.allowedPickerModes = [.singleWindow]
                style = .window
            } else {
                config.allowedPickerModes = [.singleDisplay]
                style = .display
            }
            picker.defaultConfiguration = config
            picker.maximumStreamCount = 1
            picker.add(observer)
            picker.isActive = true
            NSApp.activate(ignoringOtherApps: true)
            picker.present(using: style)
        }

        semaphore.wait()

        stateLock.lock()
        if activePickerObserver === observer {
            activePickerObserver = nil
        }
        stateLock.unlock()

        switch pickResult {
        case .failure(let error):
            return ["ok": false, "error": "Screen picker failed: \(error.localizedDescription)"]
        case .success(nil):
            return ["ok": true, "cancelled": true]
        case .success(let filter?):
            stateLock.lock()
            pendingFilter = filter
            stateLock.unlock()

            let rawScale = CGFloat(filter.pointPixelScale)
            let scale = rawScale >= 1.0 ? rawScale : (NSScreen.main?.backingScaleFactor ?? 2.0)
            let rawRect = filter.contentRect
            let rect = (rawRect.width >= 2 && rawRect.height >= 2)
                ? rawRect
                : (NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080))
            let pixelW = max(2, Int((rect.width * scale).rounded()) & ~1)
            let pixelH = max(2, Int((rect.height * scale).rounded()) & ~1)

            var response: [String: Any] = [
                "ok": true,
                "cancelled": false,
                "width": pixelW,
                "height": pixelH,
                "scaleFactor": Double(scale)
            ]

            if captureScreenshot {
                if let dataUrl = capturePreviewJPEG(filter: filter, pixelW: pixelW, pixelH: pixelH) {
                    response["screenshotDataUrl"] = dataUrl
                } else {
                    return ["ok": false, "error": "Failed to capture screenshot for region selection"]
                }
            }

            return response
        }
    }

    func cancelPicker() {
        stateLock.lock()
        let observer = activePickerObserver
        activePickerObserver = nil
        stateLock.unlock()
        observer?.cancelExternally()
    }

    private func capturePreviewJPEG(filter: SCContentFilter, pixelW: Int, pixelH: Int) -> String? {
        let maxPreviewDim = 2560
        let scaleDown = min(1.0, min(Double(maxPreviewDim) / Double(pixelW), Double(maxPreviewDim) / Double(pixelH)))
        let previewW = max(2, Int((Double(pixelW) * scaleDown).rounded()) & ~1)
        let previewH = max(2, Int((Double(pixelH) * scaleDown).rounded()) & ~1)

        let config = SCStreamConfiguration()
        config.width = previewW
        config.height = previewH
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        config.captureResolution = .best

        let semaphore = DispatchSemaphore(value: 0)
        var capturedImage: CGImage?
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
            capturedImage = image
            semaphore.signal()
        }
        semaphore.wait()

        guard let cgImage = capturedImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            return nil
        }
        return "data:image/jpeg;base64," + jpegData.base64EncodedString()
    }

    private func isGenerationCurrent(_ generation: UInt64) -> Bool {
        stateLock.lock()
        let current = (recordingGeneration == generation)
        stateLock.unlock()
        return current
    }

    // MARK: Start Recording

    func startRecording(
        outputPath: String,
        audioDeviceId: String?,
        webcamEnabled: Bool,
        webcamPosition: String,
        regionRect: CGRect?,
        onStopped: VOStoppedCallback?,
        onStoppedCtx: UnsafeMutableRawPointer?
    ) -> [String: Any] {
        // Ensure clean state for any previous active recording without discarding pendingFilter
        cancelRecording(clearPendingFilter: false)

        stateLock.lock()
        guard let filter = pendingFilter else {
            stateLock.unlock()
            return ["ok": false, "error": "No screen or window selected"]
        }
        pendingFilter = nil
        recordingGeneration &+= 1
        let myGeneration = recordingGeneration
        stateLock.unlock()

        // Ensure microphone permission
        if !ensureMediaPermission(for: .audio) {
            return ["ok": false, "error": "Microphone access denied. Allow VoiceOver in System Settings → Privacy & Security → Microphone."]
        }

        guard isGenerationCurrent(myGeneration) else {
            return ["ok": false, "error": "Recording cancelled"]
        }

        // Camera permission is best-effort (matches existing app behavior)
        var webcamActive = false
        if webcamEnabled {
            webcamActive = ensureMediaPermission(for: .video)
        }

        guard isGenerationCurrent(myGeneration) else {
            return ["ok": false, "error": "Recording cancelled"]
        }

        let rawScale = CGFloat(filter.pointPixelScale)
        let scale = rawScale >= 1.0 ? rawScale : (NSScreen.main?.backingScaleFactor ?? 2.0)
        let rawContentRect = filter.contentRect
        let contentRect = (rawContentRect.width >= 2 && rawContentRect.height >= 2)
            ? rawContentRect
            : (NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080))

        let pixelW: Int
        let pixelH: Int
        var scSourceRect: CGRect? = nil

        if let reg = regionRect, reg.width >= 2, reg.height >= 2 {
            let maxW = max(2, Int((contentRect.width * scale).rounded()))
            let maxH = max(2, Int((contentRect.height * scale).rounded()))
            let clampedX = max(0, min(Int(reg.origin.x.rounded()), maxW - 2))
            let clampedY = max(0, min(Int(reg.origin.y.rounded()), maxH - 2))
            let clampedW = max(2, min(Int(reg.size.width.rounded()), maxW - clampedX)) & ~1
            let clampedH = max(2, min(Int(reg.size.height.rounded()), maxH - clampedY)) & ~1
            pixelW = max(2, clampedW)
            pixelH = max(2, clampedH)
            scSourceRect = CGRect(
                x: CGFloat(clampedX) / scale,
                y: CGFloat(clampedY) / scale,
                width: CGFloat(pixelW) / scale,
                height: CGFloat(pixelH) / scale
            )
        } else {
            pixelW = max(2, Int((contentRect.width * scale).rounded()) & ~1)
            pixelH = max(2, Int((contentRect.height * scale).rounded()) & ~1)
        }

        // Choose codec & fps based on resolution:
        // Apple H.264 hardware encoder caps at 4096px width (and 4K macroblock rate).
        // Use H.264 High profile up to 4K for universal compatibility, and HEVC above 4K
        // so 5K/6K/ultrawide Retina displays (e.g. 6720x1890) record at full native pixels.
        let useHEVC = (pixelW > 4096 || pixelH > 2304)
        let fps = (pixelW * pixelH <= 3840 * 2160) ? 60 : 30
        let codecType: AVVideoCodecType = useHEVC ? .hevc : .h264
        let codecName = useHEVC ? "hevc" : "h264"

        let targetBitrate: Int
        if useHEVC {
            targetBitrate = min(max(pixelW * pixelH * 4, 15_000_000), 45_000_000)
        } else {
            targetBitrate = min(max(pixelW * pixelH * 6, 10_000_000), 35_000_000)
        }

        let url = URL(fileURLWithPath: outputPath)
        try? FileManager.default.removeItem(at: url)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            return ["ok": false, "error": "Failed to create MP4 writer: \(error.localizedDescription)"]
        }
        writer.shouldOptimizeForNetworkUse = true

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: targetBitrate,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoExpectedSourceFrameRateKey: fps,
        ]
        if !useHEVC {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: pixelW,
            AVVideoHeightKey: pixelH,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: compressionProps,
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let sourcePixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: pixelW,
            kCVPixelBufferHeightKey as String: pixelH,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttrs
        )

        guard writer.canAdd(vInput) else {
            return ["ok": false, "error": "AVAssetWriter cannot accept video settings (\(pixelW)x\(pixelH) \(codecName))"]
        }
        writer.add(vInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 192_000,
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(aInput) else {
            return ["ok": false, "error": "AVAssetWriter cannot accept audio settings"]
        }
        writer.add(aInput)

        guard writer.startWriting() else {
            let errMsg = writer.error?.localizedDescription ?? "Unknown error"
            return ["ok": false, "error": "Failed to start writing MP4: \(errMsg)"]
        }

        // Set up AVCaptureSession for microphone (+ optional webcam)
        let session = AVCaptureSession()
        session.beginConfiguration()

        let micDevice: AVCaptureDevice?
        if let reqId = audioDeviceId, !reqId.isEmpty {
            guard let matched = AVCaptureDevice(uniqueID: reqId) else {
                session.commitConfiguration()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
                return ["ok": false, "error": "Selected microphone is unavailable. Choose another microphone or System Default."]
            }
            micDevice = matched
        } else {
            micDevice = AVCaptureDevice.default(for: .audio)
        }

        guard let mic = micDevice else {
            session.commitConfiguration()
            writer.cancelWriting()
            return ["ok": false, "error": "No microphone available"]
        }

        do {
            let micInput = try AVCaptureDeviceInput(device: mic)
            if session.canAddInput(micInput) {
                session.addInput(micInput)
            } else {
                session.commitConfiguration()
                writer.cancelWriting()
                return ["ok": false, "error": "Could not attach microphone '\(mic.localizedName)'"]
            }
        } catch {
            session.commitConfiguration()
            writer.cancelWriting()
            return ["ok": false, "error": "Microphone error: \(error.localizedDescription)"]
        }

        let audioOut = AVCaptureAudioDataOutput()
        audioOut.setSampleBufferDelegate(self, queue: audioQueue)
        if session.canAddOutput(audioOut) {
            session.addOutput(audioOut)
        }

        if webcamActive, let camDevice = AVCaptureDevice.default(for: .video) {
            if let camInput = try? AVCaptureDeviceInput(device: camDevice), session.canAddInput(camInput) {
                session.addInput(camInput)
                let camOut = AVCaptureVideoDataOutput()
                camOut.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
                ]
                camOut.alwaysDiscardsLateVideoFrames = true
                camOut.setSampleBufferDelegate(self, queue: webcamQueue)
                if session.canAddOutput(camOut) {
                    session.addOutput(camOut)
                } else {
                    webcamActive = false
                }
            } else {
                webcamActive = false
            }
        } else {
            webcamActive = false
        }

        session.commitConfiguration()

        // Configure ScreenCaptureKit stream
        let scConfig = SCStreamConfiguration()
        scConfig.width = pixelW
        scConfig.height = pixelH
        scConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        scConfig.pixelFormat = kCVPixelFormatType_32BGRA
        scConfig.showsCursor = true
        scConfig.scalesToFit = true
        scConfig.queueDepth = 8
        scConfig.colorSpaceName = CGColorSpace.sRGB
        scConfig.captureResolution = .best
        scConfig.capturesAudio = false
        if let srcRect = scSourceRect {
            scConfig.sourceRect = srcRect
        }

        let scStream = SCStream(filter: filter, configuration: scConfig, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: writerQueue)
        } catch {
            writer.cancelWriting()
            return ["ok": false, "error": "Failed to add ScreenCaptureKit output: \(error.localizedDescription)"]
        }

        // Store active recording state atomically on writerQueue, aborting if cancelled mid-startup
        var cancelledBeforePublish = false
        writerQueue.sync {
            guard self.isGenerationCurrent(myGeneration) else {
                cancelledBeforePublish = true
                return
            }
            self.activeRecordingGeneration = myGeneration
            self.assetWriter = writer
            self.videoInput = vInput
            self.audioInput = aInput
            self.pixelBufferAdaptor = adaptor
            self.outputURL = url
            self.outputWidth = pixelW
            self.outputHeight = pixelH
            self.captureScaleFactor = scale
            self.webcamEnabled = webcamActive
            self.webcamPosition = (webcamPosition == "bottom-left") ? "bottom-left" : "bottom-right"
            self.isRecording = true
            self.isPaused = false
            self.sessionStarted = false
            self.sessionStartPTS = .invalid
            self.lastVideoPTS = .invalid
            self.lastAudioPTS = .invalid
            self.pauseStartHostTime = .invalid
            self.pausedTimeOffset = .zero
            self.framesWritten = 0
            self.lastRawVideoBuffer = nil
            self.lastVideoWallClock = 0
            self.lastCompositedWebcamSeq = 0
            self.onStoppedCallback = onStopped
            self.onStoppedCtx = onStoppedCtx
            self.captureSession = session
            self.stream = scStream
        }

        if cancelledBeforePublish {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return ["ok": false, "error": "Recording cancelled"]
        }

        webcamLock.lock()
        latestWebcamBuffer = nil
        webcamFrameSeq = 0
        webcamLock.unlock()

        stateLock.lock()
        let stillCurrent = (recordingGeneration == myGeneration)
        if stillCurrent {
            audioSyncClock = session.synchronizationClock
        }
        stateLock.unlock()

        if !stillCurrent {
            cleanupSession(
                forGeneration: myGeneration,
                fallbackStream: scStream,
                shouldStopFallbackStream: false,
                fallbackSession: session,
                fallbackWriter: writer,
                fallbackURL: url
            )
            return ["ok": false, "error": "Recording cancelled"]
        }

        session.startRunning()

        let startSem = DispatchSemaphore(value: 0)
        var startError: Error?
        scStream.startCapture { error in
            startError = error
            startSem.signal()
        }
        startSem.wait()

        if let err = startError {
            cleanupSession(
                forGeneration: myGeneration,
                fallbackStream: scStream,
                shouldStopFallbackStream: false,
                fallbackSession: session,
                fallbackWriter: writer,
                fallbackURL: url
            )
            return ["ok": false, "error": "Screen capture failed to start: \(err.localizedDescription)"]
        }

        if !isGenerationCurrent(myGeneration) {
            cleanupSession(
                forGeneration: myGeneration,
                fallbackStream: scStream,
                shouldStopFallbackStream: true,
                fallbackSession: session,
                fallbackWriter: writer,
                fallbackURL: url
            )
            return ["ok": false, "error": "Recording cancelled"]
        }

        startKeepaliveTimer(forGeneration: myGeneration, webcamActive: webcamActive)

        return [
            "ok": true,
            "width": pixelW,
            "height": pixelH,
            "fps": fps,
            "codec": codecName,
            "webcamActive": webcamActive
        ]
    }

    // MARK: Keepalive Timer (ensures static screens still match audio length & webcam stays smooth)

    private func startKeepaliveTimer(forGeneration generation: UInt64, webcamActive: Bool) {
        writerQueue.sync {
            guard isRecording, activeRecordingGeneration == generation, isGenerationCurrent(generation) else {
                return
            }
            keepaliveTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: writerQueue)
            // Refresh at ~30 fps when webcam is active so PiP stays smooth over static slides;
            // keep 0.5s keepalive cadence when webcam is off.
            let interval: DispatchTimeInterval = webcamActive ? .milliseconds(33) : .milliseconds(500)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                self?.emitKeepaliveFrameIfNeeded()
            }
            timer.resume()
            keepaliveTimer = timer
        }
    }

    private func emitKeepaliveFrameIfNeeded() {
        guard isRecording, !isPaused, sessionStarted,
              let lastBuf = lastRawVideoBuffer,
              let vInput = videoInput, vInput.isReadyForMoreMediaData,
              let adaptor = pixelBufferAdaptor
        else { return }

        let nowWall = CFAbsoluteTimeGetCurrent()
        var currentWebcamSeq: UInt64 = 0
        if webcamEnabled {
            webcamLock.lock()
            currentWebcamSeq = webcamFrameSeq
            webcamLock.unlock()
            let hasNewWebcamFrame = currentWebcamSeq != lastCompositedWebcamSeq
            if !hasNewWebcamFrame && (nowWall - lastVideoWallClock) < 0.4 {
                return
            }
        } else if (nowWall - lastVideoWallClock) < 0.4 {
            return
        }

        let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
        let adjustedPTS = CMTimeSubtract(hostNow, pausedTimeOffset)
        if lastVideoPTS.isValid && CMTimeCompare(adjustedPTS, lastVideoPTS) <= 0 {
            return
        }

        let bufToWrite = webcamEnabled ? (compositeWebcam(onto: lastBuf, adaptor: adaptor) ?? lastBuf) : lastBuf
        if adaptor.append(bufToWrite, withPresentationTime: adjustedPTS) {
            lastVideoPTS = adjustedPTS
            framesWritten += 1
            if webcamEnabled {
                lastCompositedWebcamSeq = currentWebcamSeq
            }
        }
    }

    // MARK: Pause / Resume / Webcam Position

    func pauseRecording() -> Bool {
        var didPause = false
        writerQueue.sync {
            if isRecording && !isPaused {
                isPaused = true
                pauseStartHostTime = CMClockGetTime(CMClockGetHostTimeClock())
                didPause = true
            }
        }
        return didPause
    }

    func resumeRecording() -> Bool {
        var didResume = false
        writerQueue.sync {
            if isRecording && isPaused {
                if pauseStartHostTime.isValid {
                    let now = CMClockGetTime(CMClockGetHostTimeClock())
                    let delta = CMTimeSubtract(now, pauseStartHostTime)
                    if delta.isValid && CMTimeCompare(delta, .zero) > 0 {
                        pausedTimeOffset = CMTimeAdd(pausedTimeOffset, delta)
                    }
                    pauseStartHostTime = .invalid
                }
                isPaused = false
                didResume = true
            }
        }
        return didResume
    }

    func setWebcamPosition(_ position: String) {
        let normalized = (position == "bottom-left") ? "bottom-left" : "bottom-right"
        writerQueue.async {
            self.webcamPosition = normalized
        }
    }

    // MARK: Stop & Cancel

    private func cleanupSession(
        forGeneration generation: UInt64,
        fallbackStream: SCStream,
        shouldStopFallbackStream: Bool,
        fallbackSession: AVCaptureSession,
        fallbackWriter: AVAssetWriter,
        fallbackURL: URL
    ) {
        var takenStream: SCStream?
        var takenSession: AVCaptureSession?
        var takenWriter: AVAssetWriter?
        var takenURL: URL?
        var ownedSession = false

        writerQueue.sync {
            if self.activeRecordingGeneration == generation {
                ownedSession = true
                self.keepaliveTimer?.cancel()
                self.keepaliveTimer = nil
                self.isRecording = false
                self.isPaused = false
                self.onStoppedCallback = nil
                self.onStoppedCtx = nil

                takenStream = self.stream
                takenSession = self.captureSession
                takenWriter = self.assetWriter
                takenURL = self.outputURL

                self.stream = nil
                self.captureSession = nil
                self.assetWriter = nil
                self.videoInput = nil
                self.audioInput = nil
                self.pixelBufferAdaptor = nil
                self.lastRawVideoBuffer = nil
                self.outputURL = nil
                self.sessionStarted = false
                self.framesWritten = 0
                self.activeRecordingGeneration = 0
            }
        }

        // Stop our local handles even if cancelRecording already cleared instance slots,
        // without touching any newer recording session's resources.
        if shouldStopFallbackStream {
            let scStream = takenStream ?? fallbackStream
            let stopSem = DispatchSemaphore(value: 0)
            scStream.stopCapture { _ in stopSem.signal() }
            stopSem.wait()
        }

        let session = takenSession ?? fallbackSession
        if session.isRunning {
            session.stopRunning()
        }

        audioQueue.sync {}
        webcamQueue.sync {}

        if ownedSession {
            stateLock.lock()
            if recordingGeneration == generation {
                audioSyncClock = nil
            }
            stateLock.unlock()
        }

        let writer = takenWriter ?? fallbackWriter
        if writer.status == .writing {
            writer.cancelWriting()
        }
        try? FileManager.default.removeItem(at: takenURL ?? fallbackURL)
    }

    func stopRecording() -> [String: Any] {
        // Invalidate generation so any in-flight startup cannot take over after stop
        stateLock.lock()
        recordingGeneration &+= 1
        stateLock.unlock()

        var activeStream: SCStream?
        var activeSession: AVCaptureSession?
        var writerToFinish: AVAssetWriter?
        var outPath: String?
        var count = 0
        var started = false

        // Atomically finalize tail frame and take ownership of active session handles
        writerQueue.sync {
            keepaliveTimer?.cancel()
            keepaliveTimer = nil
            onStoppedCallback = nil
            onStoppedCtx = nil

            if isRecording && !isPaused && sessionStarted,
               let lastBuf = lastRawVideoBuffer,
               let vInput = videoInput, vInput.isReadyForMoreMediaData,
               let adaptor = pixelBufferAdaptor {
                let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
                let adjustedPTS = CMTimeSubtract(hostNow, pausedTimeOffset)
                if !lastVideoPTS.isValid || CMTimeCompare(adjustedPTS, lastVideoPTS) > 0 {
                    let bufToWrite = webcamEnabled ? (compositeWebcam(onto: lastBuf, adaptor: adaptor) ?? lastBuf) : lastBuf
                    if adaptor.append(bufToWrite, withPresentationTime: adjustedPTS) {
                        lastVideoPTS = adjustedPTS
                        framesWritten += 1
                    }
                }
            }
            isRecording = false
            activeStream = self.stream
            activeSession = self.captureSession
            self.stream = nil
            self.captureSession = nil
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            writerToFinish = assetWriter
            outPath = outputURL?.path
            count = framesWritten
            started = sessionStarted

            assetWriter = nil
            videoInput = nil
            audioInput = nil
            pixelBufferAdaptor = nil
            lastRawVideoBuffer = nil
            outputURL = nil
            sessionStarted = false
            framesWritten = 0
            activeRecordingGeneration = 0
        }

        // Stop only the captured session's stream and capture session
        if let scStream = activeStream {
            let stopSem = DispatchSemaphore(value: 0)
            scStream.stopCapture { _ in stopSem.signal() }
            stopSem.wait()
        }

        if let session = activeSession {
            session.stopRunning()
        }

        // Drain audio & webcam queues so no callbacks race with finishWriting
        audioQueue.sync {}
        webcamQueue.sync {}

        webcamLock.lock()
        latestWebcamBuffer = nil
        webcamLock.unlock()

        guard let writer = writerToFinish, let path = outPath else {
            return ["ok": false, "error": "No active recording"]
        }

        if !started || count == 0 {
            writer.cancelWriting()
            try? FileManager.default.removeItem(atPath: path)
            return ["ok": false, "error": "No recording data — stopped too quickly"]
        }

        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            finishSem.signal()
        }
        finishSem.wait()

        if writer.status == .completed {
            return [
                "ok": true,
                "path": path,
                "framesWritten": count
            ]
        } else {
            let msg = writer.error?.localizedDescription ?? "Writer finished with status \(writer.status.rawValue)"
            try? FileManager.default.removeItem(atPath: path)
            return ["ok": false, "error": "Failed to finalize recording: \(msg)"]
        }
    }

    func cancelRecording(clearPendingFilter: Bool = true) {
        // Bump generation immediately so any in-flight startRecording aborts cleanly.
        // Clearing pendingFilter on external cancel prevents a queued startRecording from
        // starting after cancelRecording finishes out of order.
        stateLock.lock()
        recordingGeneration &+= 1
        if clearPendingFilter {
            pendingFilter = nil
        }
        stateLock.unlock()

        var activeStream: SCStream?
        var activeSession: AVCaptureSession?
        var writerToCancel: AVAssetWriter?
        var urlToDelete: URL?

        // Atomically take ownership of only the current session's resources
        writerQueue.sync {
            keepaliveTimer?.cancel()
            keepaliveTimer = nil
            isRecording = false
            isPaused = false
            onStoppedCallback = nil
            onStoppedCtx = nil

            activeStream = self.stream
            activeSession = self.captureSession
            writerToCancel = self.assetWriter
            urlToDelete = self.outputURL

            self.stream = nil
            self.captureSession = nil
            self.assetWriter = nil
            self.videoInput = nil
            self.audioInput = nil
            self.pixelBufferAdaptor = nil
            self.lastRawVideoBuffer = nil
            self.outputURL = nil
            self.sessionStarted = false
            self.framesWritten = 0
            self.activeRecordingGeneration = 0
        }

        if let scStream = activeStream {
            let stopSem = DispatchSemaphore(value: 0)
            scStream.stopCapture { _ in stopSem.signal() }
            stopSem.wait()
        }

        if let session = activeSession {
            session.stopRunning()
        }

        audioQueue.sync {}
        webcamQueue.sync {}

        // Cancel and delete ONLY the resources captured from this session
        writerToCancel?.cancelWriting()
        if let url = urlToDelete {
            try? FileManager.default.removeItem(at: url)
        }

        webcamLock.lock()
        latestWebcamBuffer = nil
        webcamLock.unlock()
    }

    // MARK: SCStreamOutput (Video Frames)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard isRecording, !isPaused else { return }
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        // Only process complete frames containing an image buffer
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        guard let writer = assetWriter,
              let vInput = videoInput,
              let adaptor = pixelBufferAdaptor
        else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }

        let adjustedPTS = CMTimeSubtract(rawPTS, pausedTimeOffset)
        if !sessionStarted {
            writer.startSession(atSourceTime: adjustedPTS)
            sessionStarted = true
            sessionStartPTS = adjustedPTS
        }

        if lastVideoPTS.isValid && CMTimeCompare(adjustedPTS, lastVideoPTS) <= 0 {
            return
        }

        lastRawVideoBuffer = pixelBuffer
        lastVideoWallClock = CFAbsoluteTimeGetCurrent()

        guard vInput.isReadyForMoreMediaData else { return }

        var currentWebcamSeq: UInt64 = 0
        if webcamEnabled {
            webcamLock.lock()
            currentWebcamSeq = webcamFrameSeq
            webcamLock.unlock()
        }
        let bufToWrite = webcamEnabled ? (compositeWebcam(onto: pixelBuffer, adaptor: adaptor) ?? pixelBuffer) : pixelBuffer
        if adaptor.append(bufToWrite, withPresentationTime: adjustedPTS) {
            lastVideoPTS = adjustedPTS
            framesWritten += 1
            if webcamEnabled {
                lastCompositedWebcamSeq = currentWebcamSeq
            }
        }
    }

    // MARK: SCStreamDelegate (External Stop)

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        var cb: VOStoppedCallback?
        var ctx: UnsafeMutableRawPointer?
        writerQueue.sync {
            if isRecording {
                cb = onStoppedCallback
                ctx = onStoppedCtx
                onStoppedCallback = nil
                onStoppedCtx = nil
            }
        }
        if let cb = cb {
            let reason = error.localizedDescription
            reason.withCString { cstr in
                cb(ctx, cstr)
            }
        }
    }

    // MARK: AVCaptureAudioDataOutput & AVCaptureVideoDataOutput

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
                webcamLock.lock()
                latestWebcamBuffer = pb
                webcamFrameSeq &+= 1
                webcamLock.unlock()
            }
            return
        }

        // Convert audio PTS from AVCaptureSession's synchronizationClock (CoreAudio device clock)
        // into CMClockGetHostTimeClock() so it matches ScreenCaptureKit video timestamps on every
        // mic (built-in, USB, AirPods/Bluetooth).
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }
        let hostClock = CMClockGetHostTimeClock()
        stateLock.lock()
        let syncClock = self.audioSyncClock
        stateLock.unlock()
        let audioHostPTS: CMTime
        if let syncClock = syncClock {
            audioHostPTS = CMSyncConvertTime(rawPTS, from: syncClock, to: hostClock)
        } else {
            audioHostPTS = rawPTS
        }
        guard audioHostPTS.isValid else { return }

        // Audio sample buffer — hop to writerQueue to serialize with AVAssetWriter
        writerQueue.async { [weak self] in
            guard let self = self,
                  self.isRecording,
                  !self.isPaused,
                  self.sessionStarted,
                  let aInput = self.audioInput,
                  aInput.isReadyForMoreMediaData
            else { return }

            let adjustedPTS = CMTimeSubtract(audioHostPTS, self.pausedTimeOffset)
            // Drop audio predating the first video frame so A/V start in exact lockstep
            if CMTimeCompare(adjustedPTS, self.sessionStartPTS) < 0 {
                return
            }

            if self.lastAudioPTS.isValid && CMTimeCompare(adjustedPTS, self.lastAudioPTS) <= 0 {
                return
            }

            let shift = CMTimeSubtract(rawPTS, adjustedPTS)
            if CMTimeCompare(shift, .zero) == 0 {
                if aInput.append(sampleBuffer) {
                    self.lastAudioPTS = adjustedPTS
                }
            } else if let retimed = self.retimeSampleBuffer(sampleBuffer, offset: shift) {
                if aInput.append(retimed) {
                    self.lastAudioPTS = adjustedPTS
                }
            }
        }
    }

    private func retimeSampleBuffer(_ sampleBuffer: CMSampleBuffer, offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0
        else { return nil }

        var timingInfo = Array(
            repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
            count: count
        )
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timingInfo, entriesNeededOut: &count) == noErr else {
            return nil
        }

        for i in 0..<count {
            if timingInfo[i].presentationTimeStamp.isValid {
                timingInfo[i].presentationTimeStamp = CMTimeSubtract(timingInfo[i].presentationTimeStamp, offset)
            }
            if timingInfo[i].decodeTimeStamp.isValid {
                timingInfo[i].decodeTimeStamp = CMTimeSubtract(timingInfo[i].decodeTimeStamp, offset)
            }
        }

        var retimed: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &retimed
        )
        return status == noErr ? retimed : nil
    }

    // MARK: GPU Webcam Bubble Compositor (Metal CoreImage)

    private func compositeWebcam(onto screenBuffer: CVPixelBuffer, adaptor: AVAssetWriterInputPixelBufferAdaptor) -> CVPixelBuffer? {
        webcamLock.lock()
        let camBuf = latestWebcamBuffer
        webcamLock.unlock()

        guard let camBuffer = camBuf, let pool = adaptor.pixelBufferPool else {
            return nil
        }

        var outBufferOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBufferOpt) == kCVReturnSuccess,
              let outBuffer = outBufferOpt
        else { return nil }

        let w = CGFloat(outputWidth)
        let h = CGFloat(outputHeight)
        let scale = captureScaleFactor

        // Match JS computeWebcamBubbleRect scaled for Retina: 12% of width, clamped [100*scale, 240*scale]
        let diameter = max(100.0 * scale, min(240.0 * scale, w * 0.12))
        let margin = max(16.0 * scale, w * 0.02)
        let radius = diameter / 2.0
        let bubbleX = (webcamPosition == "bottom-right") ? (w - diameter - margin) : margin
        // CoreImage has origin at bottom-left, so bottom margin is simply `margin`!
        let bubbleY = margin
        let centerX = bubbleX + radius
        let centerY = bubbleY + radius

        let screenImage = CIImage(cvPixelBuffer: screenBuffer)
        let camImage = CIImage(cvPixelBuffer: camBuffer)
        let camExtent = camImage.extent
        let srcSide = min(camExtent.width, camExtent.height)
        let cropRect = CGRect(
            x: camExtent.midX - srcSide / 2.0,
            y: camExtent.midY - srcSide / 2.0,
            width: srcSide,
            height: srcSide
        )

        // Crop to square, translate to origin, mirror horizontally (selfie), scale to diameter, place at bubble rect
        let scaleFactor = diameter / max(1.0, srcSide)
        let transformedCam = camImage
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
            .transformed(by: CGAffineTransform(scaleX: -scaleFactor, y: scaleFactor))
            .transformed(by: CGAffineTransform(translationX: bubbleX + diameter, y: bubbleY))

        // Antialiased circular alpha mask
        let borderWidth = max(2.0, 3.0 * scale)
        let innerRadius = max(1.0, radius - borderWidth / 2.0)

        guard let maskFilter = CIFilter(name: "CIRadialGradient"),
              let ringFilter = CIFilter(name: "CIRadialGradient"),
              let blendFilter = CIFilter(name: "CIBlendWithAlphaMask")
        else { return nil }

        // Soft 1.5px edge antialiasing on mask
        maskFilter.setValue(CIVector(x: centerX, y: centerY), forKey: "inputCenter")
        maskFilter.setValue(NSNumber(value: Double(innerRadius - 1.5)), forKey: "inputRadius0")
        maskFilter.setValue(NSNumber(value: Double(innerRadius)), forKey: "inputRadius1")
        maskFilter.setValue(CIColor(red: 1, green: 1, blue: 1, alpha: 1), forKey: "inputColor0")
        maskFilter.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 0), forKey: "inputColor1")

        // Subtle slate border ring behind the webcam circle
        ringFilter.setValue(CIVector(x: centerX, y: centerY), forKey: "inputCenter")
        ringFilter.setValue(NSNumber(value: Double(radius - 1.5)), forKey: "inputRadius0")
        ringFilter.setValue(NSNumber(value: Double(radius)), forKey: "inputRadius1")
        ringFilter.setValue(CIColor(red: 51.0 / 255.0, green: 65.0 / 255.0, blue: 85.0 / 255.0, alpha: 0.85), forKey: "inputColor0")
        ringFilter.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 0), forKey: "inputColor1")

        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        guard let maskImg = maskFilter.outputImage?.cropped(to: bounds),
              let ringImg = ringFilter.outputImage?.cropped(to: bounds)
        else { return nil }

        let withRing = ringImg.composited(over: screenImage)

        blendFilter.setValue(transformedCam, forKey: kCIInputImageKey)
        blendFilter.setValue(withRing, forKey: kCIInputBackgroundImageKey)
        blendFilter.setValue(maskImg, forKey: kCIInputMaskImageKey)

        guard let composited = blendFilter.outputImage else { return nil }

        ciContext.render(composited, to: outBuffer, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return outBuffer
    }

    // MARK: Permission Helpers

    private func ensureMediaPermission(for mediaType: AVMediaType) -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: mediaType) { ok in
                granted = ok
                sem.signal()
            }
            sem.wait()
            return granted
        default:
            return false
        }
    }
}

// MARK: - C FFI Entrypoints

@_cdecl("vo_pick_capture_source")
public func vo_pick_capture_source(
    _ modePtr: UnsafePointer<CChar>?,
    _ captureScreenshot: Bool
) -> UnsafeMutablePointer<CChar> {
    if #available(macOS 14.0, *) {
        let mode = modePtr.map { String(cString: $0) } ?? "fullscreen"
        return toJSONCString(NativeRecorderManager.shared.pickCaptureSource(mode: mode, captureScreenshot: captureScreenshot))
    }
    return toJSONCString(["ok": false, "error": "Native screen capture requires macOS 14.0 or newer"])
}

@_cdecl("vo_cancel_picker")
public func vo_cancel_picker() {
    if #available(macOS 14.0, *) {
        NativeRecorderManager.shared.cancelPicker()
    }
}

@_cdecl("vo_start_recording")
public func vo_start_recording(
    _ outputPathPtr: UnsafePointer<CChar>?,
    _ audioDeviceIdPtr: UnsafePointer<CChar>?,
    _ webcamEnabled: Bool,
    _ webcamPositionPtr: UnsafePointer<CChar>?,
    _ hasRegion: Bool,
    _ regionX: Double,
    _ regionY: Double,
    _ regionW: Double,
    _ regionH: Double,
    _ onStopped: VOStoppedCallback?,
    _ onStoppedCtx: UnsafeMutableRawPointer?
) -> UnsafeMutablePointer<CChar> {
    if #available(macOS 14.0, *) {
        guard let outputPathPtr = outputPathPtr else {
            return toJSONCString(["ok": false, "error": "Missing output path"])
        }
        let outputPath = String(cString: outputPathPtr)
        let audioDeviceId = audioDeviceIdPtr.map { String(cString: $0) }
        let webcamPos = webcamPositionPtr.map { String(cString: $0) } ?? "bottom-right"
        let region: CGRect? = hasRegion ? CGRect(x: regionX, y: regionY, width: regionW, height: regionH) : nil

        return toJSONCString(
            NativeRecorderManager.shared.startRecording(
                outputPath: outputPath,
                audioDeviceId: audioDeviceId,
                webcamEnabled: webcamEnabled,
                webcamPosition: webcamPos,
                regionRect: region,
                onStopped: onStopped,
                onStoppedCtx: onStoppedCtx
            )
        )
    }
    return toJSONCString(["ok": false, "error": "Native screen capture requires macOS 14.0 or newer"])
}

@_cdecl("vo_pause_recording")
public func vo_pause_recording() -> Bool {
    if #available(macOS 14.0, *) {
        return NativeRecorderManager.shared.pauseRecording()
    }
    return false
}

@_cdecl("vo_resume_recording")
public func vo_resume_recording() -> Bool {
    if #available(macOS 14.0, *) {
        return NativeRecorderManager.shared.resumeRecording()
    }
    return false
}

@_cdecl("vo_set_webcam_position")
public func vo_set_webcam_position(_ positionPtr: UnsafePointer<CChar>?) {
    if #available(macOS 14.0, *) {
        let pos = positionPtr.map { String(cString: $0) } ?? "bottom-right"
        NativeRecorderManager.shared.setWebcamPosition(pos)
    }
}

@_cdecl("vo_stop_recording")
public func vo_stop_recording() -> UnsafeMutablePointer<CChar> {
    if #available(macOS 14.0, *) {
        return toJSONCString(NativeRecorderManager.shared.stopRecording())
    }
    return toJSONCString(["ok": false, "error": "Native screen capture requires macOS 14.0 or newer"])
}

@_cdecl("vo_cancel_recording")
public func vo_cancel_recording() {
    if #available(macOS 14.0, *) {
        NativeRecorderManager.shared.cancelRecording()
    }
}
