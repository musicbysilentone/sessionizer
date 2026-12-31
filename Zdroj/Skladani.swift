import AVFoundation
import CoreImage
import CoreVideo
import Metal

struct Zaber {
    /// Svislý posun, 0 nahoře, 1 dole.
    var shift: Double = 0.35
    /// Ručně označená čára jako podíl šířky okna.
    var manualLine: Double?
    /// Při označování čáry se ukáže celé okno.
    var marking = false
    /// Jakou část výšky videa zabírá kamera.
    var cameraShare = 1.0 / 3.0

    /// Výšky v pixelech videa, vždy sudé.
    var cameraHeight: Int { Int((Double(Rozmer.height) * cameraShare / 2).rounded()) * 2 }
    var liveHeight: Int { Rozmer.height - cameraHeight }
}

enum Rozmer {
    static let width = 1080
    static let height = 1920
    /// Kolik pixelů videa připadá na bod okna. Na Retina displeji je to 1:1, tedy nejostřejší obraz.
    static let pixeluNaBod = 2.0
}

/// Výřez okna v pixelech, počátek vlevo nahoře. Čára je vždy přesně v polovině šířky.
func vyrez(windowWidth: Double, windowHeight: Double, lineX: Double, pointScale: Double, shift: Double,
           liveHeight: Int) -> CGRect {
    let h = min(windowHeight, Double(liveHeight) / Rozmer.pixeluNaBod * pointScale)
    let w = h * Double(Rozmer.width) / Double(liveHeight)
    let y = min(1, max(0, shift)) * (windowHeight - h)
    return CGRect(x: lineX - w / 2, y: y, width: w, height: h)
}

final class Skladac {
    private let context: CIContext
    private var pool: CVPixelBufferPool?
    private let space = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    private let background = CIColor(red: 0.043, green: 0.039, blue: 0.063)

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            context = CIContext()
        }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Rozmer.width,
            kCVPixelBufferHeightKey as String: Rozmer.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
    }

    func render(camera: CVPixelBuffer?, live: SnimekAbletonu?, zaber: Zaber) -> CVPixelBuffer? {
        guard let pool = pool else { return nil }
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created)
        guard let target = created else { return nil }

        let full = CGRect(x: 0, y: 0, width: Rozmer.width, height: Rozmer.height)
        var result = CIImage(color: background).cropped(to: full)
        if let live = live {
            result = liveImage(live, zaber).composited(over: result)
        }
        if let camera = camera {
            result = cameraImage(camera, zaber).composited(over: result)
        }
        context.render(result, to: target, bounds: full, colorSpace: space)
        return target
    }

    /// Kamera vyplní horní část, přebytek se ořízne.
    private func cameraImage(_ buffer: CVPixelBuffer, _ zaber: Zaber) -> CIImage {
        let image = CIImage(cvPixelBuffer: buffer)
        let size = image.extent.size
        let w = CGFloat(Rozmer.width), h = CGFloat(zaber.cameraHeight)
        let scale = max(w / size.width, h / size.height)
        let area = CGRect(x: 0, y: CGFloat(zaber.liveHeight), width: w, height: h)
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: area.midX - size.width * scale / 2,
                                               y: area.midY - size.height * scale / 2))
            .cropped(to: area)
    }

    private func liveImage(_ live: SnimekAbletonu, _ zaber: Zaber) -> CIImage {
        let image = CIImage(cvPixelBuffer: live.buffer)
        let size = image.extent.size
        let area = CGRect(x: 0, y: 0, width: Rozmer.width, height: zaber.liveHeight)

        if zaber.marking {
            let scale = min(area.width / size.width, area.height / size.height)
            return image
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(translationX: (area.width - size.width * scale) / 2,
                                                   y: (area.height - size.height * scale) / 2))
                .cropped(to: area)
        }

        let line = zaber.manualLine.map { $0 * Double(size.width) } ?? live.lineX ?? Double(size.width) / 2
        let crop = vyrez(windowWidth: Double(size.width), windowHeight: Double(size.height),
                         lineX: line, pointScale: live.pointScale, shift: zaber.shift,
                         liveHeight: zaber.liveHeight)
        let scale = area.width / crop.width
        // Core Image má počátek vlevo dole.
        let bottom = size.height - crop.maxY
        return image
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -bottom))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: area)
    }
}

/// Zapisuje MP4. Všechna volání běží na vlastní frontě.
final class Zapisovac: @unchecked Sendable {
    let url: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let queue = DispatchQueue(label: "sessionizer.zapis", qos: .userInitiated)
    private var started = false
    private var closed = false
    private var startTime = CMTime.zero
    private var lastIndex: Int64 = -1
    private let fps: Int

    init(fps: Int) throws {
        self.fps = fps
        url = FileManager.default.temporaryDirectory.appendingPathComponent("sessionizer-\(UUID().uuidString).mp4")
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Rozmer.width,
            AVVideoHeightKey: Rozmer.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ] as [String: Any],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: fps > 30 ? 22_000_000 : 14_000_000,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ] as [String: Any]
        ])
        video.expectsMediaDataInRealTime = true
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000
        ])
        audio.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "Sessionizer", code: 1)
        }
    }

    func append(video buffer: CVPixelBuffer, at time: CMTime) {
        queue.async { [self] in
            guard !closed, writer.status == .writing else { return }
            if !started {
                started = true
                startTime = time
                writer.startSession(atSourceTime: time)
            }
            // Časy zarovnáme na pravidelnou mřížku, aby mělo video stálou snímkovou frekvenci.
            let index = Int64((CMTimeGetSeconds(CMTimeSubtract(time, startTime)) * Double(fps)).rounded())
            guard index > lastIndex, video.isReadyForMoreMediaData else { return }
            lastIndex = index
            let offset = CMTime(value: index, timescale: CMTimeScale(fps))
            adaptor.append(buffer, withPresentationTime: CMTimeAdd(startTime, offset))
        }
    }

    func append(audio sample: CMSampleBuffer) {
        queue.async { [self] in
            guard !closed, started, writer.status == .writing,
                  CMSampleBufferGetPresentationTimeStamp(sample) >= startTime,
                  audio.isReadyForMoreMediaData else { return }
            audio.append(sample)
        }
    }

    func finish(_ done: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            guard started, writer.status == .writing else {
                done(writer.error ?? NSError(domain: "Sessionizer", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Nahrál se prázdný záznam."]))
                return
            }
            video.markAsFinished()
            audio.markAsFinished()
            writer.finishWriting { [self] in
                done(writer.status == .completed ? nil : (writer.error ?? NSError(domain: "Sessionizer", code: 3)))
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Třicetkrát nebo šedesátkrát za vteřinu složí snímek, pošle ho do náhledu a případně do souboru.
final class Motor: @unchecked Sendable {
    let kamera = Kamera()
    let ableton = ZachytAbletonu()
    let vstup = ZvukovyVstup()
    let zaber = Sdilene(Zaber())
    let zapis = Sdilene<Zapisovac?>(nil)
    var onFrame: (@Sendable (CVPixelBuffer) -> Void)?

    private let skladac = Skladac()
    private let queue = DispatchQueue(label: "sessionizer.skladani", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    func start(fps: Int) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func setFPS(_ fps: Int) {
        timer?.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .milliseconds(1))
    }

    private func tick() {
        let time = CMClockGetTime(CMClockGetHostTimeClock())
        guard let frame = skladac.render(camera: kamera.latest.value, live: ableton.latest.value,
                                         zaber: zaber.value) else { return }
        zapis.value?.append(video: frame, at: time)
        onFrame?(frame)
    }
}
