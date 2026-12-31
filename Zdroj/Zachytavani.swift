import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Hodnota sdílená mezi vlákny.
final class Sdilene<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

struct Zarizeni: Identifiable, Hashable {
    let id: String
    let name: String
}

struct Hlasitost {
    var left: Float = 0
    var right: Float = 0
}

/// Špičková hlasitost levého a pravého kanálu, 0 až 1.
func zmerHlasitost(_ sample: CMSampleBuffer) -> Hlasitost? {
    guard let asbd = sample.formatDescription?.audioStreamBasicDescription,
          asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
          asbd.mBitsPerChannel == 32 else { return nil }
    return try? sample.withAudioBufferList { list, _ -> Hlasitost in
        var peaks: [Float] = []
        for buffer in list {
            let channels = max(1, Int(buffer.mNumberChannels))
            var local = [Float](repeating: 0, count: channels)
            if let data = buffer.mData {
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                let floats = data.assumingMemoryBound(to: Float.self)
                for i in 0..<count {
                    let v = abs(floats[i])
                    if v > local[i % channels] { local[i % channels] = v }
                }
            }
            peaks.append(contentsOf: local)
        }
        let left = peaks.first ?? 0
        return Hlasitost(left: left, right: peaks.count > 1 ? peaks[1] : left)
    }
}

// MARK: - Kamera

/// Bere z kamery jen obraz. Zvukový vstup do této session nikdy nepřidávat.
final class Kamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let latest = Sdilene<CVPixelBuffer?>(nil)
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "sessionizer.kamera")

    static func devices() -> [Zarizeni] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) {
            types.append(AVCaptureDevice.DeviceType(rawValue: "AVCaptureDeviceTypeExternal"))
        } else {
            types.append(AVCaptureDevice.DeviceType(rawValue: "AVCaptureDeviceTypeExternalUnknown"))
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices.map { Zarizeni(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// Najde formát kamery, který zvládne 60 snímků za vteřinu, co nejblíž Full HD.
    private static func format60(_ device: AVCaptureDevice) -> (AVCaptureDevice.Format, CMTime)? {
        var best: (AVCaptureDevice.Format, CMTime)?
        var bestDistance = Int32.max
        for format in device.formats {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard size.width >= 1280, size.height >= 720,
                  let range = format.videoSupportedFrameRateRanges.first(where: {
                      $0.minFrameRate <= 60.01 && $0.maxFrameRate >= 59.9
                  }) else { continue }
            let distance = abs(size.width - 1920)
            if distance < bestDistance {
                bestDistance = distance
                let duration = range.maxFrameRate <= 60.5 ? range.minFrameDuration : CMTime(value: 1, timescale: 60)
                best = (format, duration)
            }
        }
        return best
    }

    static func supports60(_ deviceID: String) -> Bool {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { return false }
        return format60(device) != nil
    }

    func start(deviceID: String, fps: Int) {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            latest.value = nil
            if let device = AVCaptureDevice(uniqueID: deviceID),
               let input = try? AVCaptureDeviceInput(device: device),
               session.canAddInput(input) {
                session.addInput(input)
            }
            if session.outputs.isEmpty, session.canAddOutput(output) {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: queue)
                session.addOutput(output)
            }
            session.commitConfiguration()
            // Zámek musí držet až do spuštění, jinak si macOS formát zase přepne.
            if fps > 30, let device = AVCaptureDevice(uniqueID: deviceID),
               let (format, duration) = Self.format60(device), (try? device.lockForConfiguration()) != nil {
                device.activeFormat = format
                device.activeVideoMinFrameDuration = duration
                session.startRunning()
                device.unlockForConfiguration()
            } else {
                session.startRunning()
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        latest.value = CMSampleBufferGetImageBuffer(sampleBuffer)
    }
}

// MARK: - Vstup zvukovky (jen záloha, když ho uživatel sám vybere)

final class ZvukovyVstup: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    var onAudio: (@Sendable (CMSampleBuffer) -> Void)?
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "sessionizer.zvukvstup")

    static func devices() -> [Zarizeni] {
        var types: [AVCaptureDevice.DeviceType] = []
        if #available(macOS 14.0, *) {
            types = [AVCaptureDevice.DeviceType(rawValue: "AVCaptureDeviceTypeMicrophone")]
        } else {
            types = [AVCaptureDevice.DeviceType(rawValue: "AVCaptureDeviceTypeBuiltInMicrophone"),
                     AVCaptureDevice.DeviceType(rawValue: "AVCaptureDeviceTypeExternalUnknown")]
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified)
            .devices.filter { !isMicrophone($0) }.map { Zarizeni(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// Mikrofony v Macu, iPhonu, sluchátkách a kamerách se nenabízejí, zbydou jen zvukovky.
    private static func isMicrophone(_ device: AVCaptureDevice) -> Bool {
        let codes: Set<String> = ["bltn", "blue", "blea", "ccwd", "ccwl", "airp"]
        let raw = UInt32(bitPattern: device.transportType)
        let code = String(bytes: [24, 16, 8, 0].map { UInt8((raw >> UInt32($0)) & 255) }, encoding: .ascii) ?? ""
        if codes.contains(code) { return true }
        let name = device.localizedName.lowercased()
        if ["camera", "kamera", "webcam", "facecam"].contains(where: { name.contains($0) }) { return true }
        return Kamera.devices().contains { $0.name == device.localizedName }
    }

    func start(deviceID: String) {
        queue.async { [self] in
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            if let device = AVCaptureDevice(uniqueID: deviceID),
               let input = try? AVCaptureDeviceInput(device: device),
               session.canAddInput(input) {
                session.addInput(input)
            }
            if session.outputs.isEmpty, session.canAddOutput(output) {
                output.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                output.setSampleBufferDelegate(self, queue: queue)
                session.addOutput(output)
            }
            session.commitConfiguration()
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        // Časy převedeme na společné hodiny s obrazem.
        let host = CMClockGetHostTimeClock()
        guard let clock = session.synchronizationClock else {
            onAudio?(sampleBuffer)
            return
        }
        let pts = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), from: clock, to: host)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer,
                                              sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                              sampleBufferOut: &copy)
        onAudio?(copy ?? sampleBuffer)
    }
}

// MARK: - Okno Abletonu

struct OknoAbletonu: Identifiable {
    let id: CGWindowID
    let title: String
    let pid: pid_t
    let size: CGSize
    let window: SCWindow
}

struct SnimekAbletonu {
    let buffer: CVPixelBuffer
    let lineX: Double?
    /// Kolik pixelů připadá na jeden bod okna.
    let pointScale: Double
}

final class ZachytAbletonu: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let latest = Sdilene<SnimekAbletonu?>(nil)
    var onAudio: (@Sendable (CMSampleBuffer) -> Void)?
    var onStop: (@Sendable (String) -> Void)?

    private var stream: SCStream?
    private let pointWidth = Sdilene<Double>(1)
    private let finder = HledacCary()
    private let videoQueue = DispatchQueue(label: "sessionizer.okno", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "sessionizer.zvuk", qos: .userInteractive)

    static func windows() async throws -> [OknoAbletonu] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.windows.compactMap { window -> OknoAbletonu? in
            guard let app = window.owningApplication else { return nil }
            let isLive = app.bundleIdentifier.lowercased().hasPrefix("com.ableton")
                || app.applicationName.hasPrefix("Ableton Live")
            guard isLive, window.windowLayer == 0,
                  window.frame.width > 600, window.frame.height > 400 else { return nil }
            return OknoAbletonu(id: window.windowID, title: window.title ?? "",
                                pid: app.processID, size: window.frame.size, window: window)
        }
        .sorted { $0.size.width * $0.size.height > $1.size.width * $1.size.height }
    }

    func start(_ target: OknoAbletonu, scale: CGFloat) {
        stop()
        pointWidth.value = max(1, Double(target.size.width))
        videoQueue.async { self.finder.reset() }
        let config = SCStreamConfiguration()
        config.width = Int(target.size.width * scale)
        config.height = Int(target.size.height * scale)
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 6
        config.showsCursor = false
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let new = SCStream(filter: SCContentFilter(desktopIndependentWindow: target.window),
                           configuration: config, delegate: self)
        do {
            try new.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            try new.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        } catch {
            onStop?(error.localizedDescription)
            return
        }
        stream = new
        new.startCapture { [weak self] error in
            if let error = error { self?.onStop?(error.localizedDescription) }
        }
    }

    func stop() {
        guard let old = stream else { return }
        stream = nil
        latest.value = nil
        old.stopCapture { _ in }
    }

    func findLineAgain() {
        videoQueue.async { self.finder.reset() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        if type == .audio {
            onAudio?(sampleBuffer)
            return
        }
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        latest.value = SnimekAbletonu(buffer: buffer, lineX: finder.process(buffer),
                                      pointScale: Double(CVPixelBufferGetWidth(buffer)) / pointWidth.value)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stream === self.stream else { return }
        self.stream = nil
        latest.value = nil
        onStop?(error.localizedDescription)
    }
}
