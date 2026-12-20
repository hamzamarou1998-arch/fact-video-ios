import Foundation
import UIKit
import Capacitor
import AVFoundation
import Photos
import PhotosUI
import QuartzCore
import CoreMedia

// Fact Video native plugin: pick a video, compose head template + circular
// inner video + text overlay into an MP4 with original audio, save to
// Photos / share. Export uses AVAssetExportSession + AVMutableComposition +
// AVMutableVideoComposition with a CoreAnimation overlay (head image with a
// circular hole punched where the video sits, ring, text). All on-device.
@objc(FactVideoPlugin)
public class FactVideoPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "FactVideoPlugin"
    public let jsName = "FactVideo"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "pickVideo", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "exportVideo", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancelExport", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "shareLast", returnType: CAPPluginReturnPromise),
    ]

    private var pickCall: CAPPluginCall?
    private var lastExportURL: URL?
    private var exportSession: AVAssetExportSession?
    private var progressTimer: Timer?

    // MARK: - Pick video (PHPicker, no library permission needed)
    @objc func pickVideo(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            var config = PHPickerConfiguration(photoLibrary: .shared())
            config.filter = .videos
            config.selectionLimit = 1
            let picker = PHPickerViewController(configuration: config)
            picker.delegate = self
            self.pickCall = call
            self.bridge?.viewController?.present(picker, animated: true)
        }
    }

    @objc func cancelExport(_ call: CAPPluginCall) {
        exportSession?.cancelExport()
        call.resolve()
    }

    @objc func shareLast(_ call: CAPPluginCall) {
        guard let url = lastExportURL else { return call.reject("no exported video yet") }
        DispatchQueue.main.async {
            let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let pop = vc.popoverPresentationController, let view = self.bridge?.viewController?.view {
                pop.sourceView = view
                pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            }
            self.bridge?.viewController?.present(vc, animated: true)
            call.resolve()
        }
    }

    // MARK: - Export
    @objc func exportVideo(_ call: CAPPluginCall) {
        guard let path = call.getString("path") else { return call.reject("path missing") }
        let head = call.getInt("head") ?? 1
        let spotX = call.getDouble("spotX") ?? 0.5
        let spotY = call.getDouble("spotY") ?? 0.30
        let spotR = call.getDouble("spotR") ?? 0.26
        let width = call.getInt("width") ?? 720
        let height = call.getInt("height") ?? 1280
        let muted = call.getBool("muted") ?? false
        let overlay = call.getString("overlayPng").flatMap { Data(base64Encoded: $0) }.flatMap { UIImage(data: $0) }
        guard let headImg = loadHead(head) else { return call.reject("head template \(head) not found") }
        DispatchQueue.global(qos: .userInitiated).async {
            self.compose(source: URL(fileURLWithPath: path), headImg: headImg, overlay: overlay,
                         spotX: spotX, spotY: spotY, spotR: spotR,
                         width: width, height: height, muted: muted) { result in
                switch result {
                case .success(let (url, diag)):
                    self.lastExportURL = url
                    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                    self.saveToPhotos(url) { saved in
                        call.resolve(["path": url.path, "size": size, "savedToPhotos": saved, "diag": diag])
                    }
                case .failure(let failure):
                    let message = failure.message
                    // Full diag inside the message itself: Capacitor only
                    // surfaces err.message to JS, so nothing is swallowed.
                    call.reject(message)
                }
            }
        }
    }

    private func loadHead(_ n: Int) -> UIImage? {
        let candidates = [
            Bundle.main.path(forResource: "head-\(n)", ofType: "webp", inDirectory: "public/assets"),
            Bundle.main.path(forResource: "head-\(n)", ofType: "webp", inDirectory: "assets"),
            Bundle.main.path(forResource: "head-\(n)", ofType: "webp"),
        ]
        for c in candidates {
            if let c = c, let img = UIImage(contentsOfFile: c) { return img }
        }
        return nil
    }

    private func saveToPhotos(_ url: URL, done: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return done(false) }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, _ in done(ok) }
        }
    }

    struct ExportFailure: Error { let message: String }

    // MARK: - Diag helpers
    private func fourCC(_ any: Any?) -> String {
        guard let any = any else { return "?" }
        let t = any as! CMFormatDescription
        let code = CMFormatDescriptionGetMediaSubType(t)
        let bytes: [UInt8] = [UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
                              UInt8((code >> 8) & 0xff), UInt8(code & 0xff)]
        return String(bytes: bytes, encoding: .ascii) ?? "\(code)"
    }

    private func errDetail(_ error: Error?) -> String {
        guard let e = error as NSError? else { return "no NSError" }
        var s = "[\(e.domain) \(e.code)] \(e.localizedDescription)"
        if let under = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            s += " | underlying [\(under.domain) \(under.code)] \(under.localizedDescription)"
        }
        if let reason = e.userInfo[NSLocalizedFailureReasonErrorKey] as? String {
            s += " | reason: \(reason)"
        }
        return s
    }

    private func sourceDiag(_ asset: AVURLAsset, _ url: URL) -> String {
        let fm = FileManager.default
        let size = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int) ?? 0
        var parts = ["src \(url.pathExtension) \(size / 1024)KB",
                     "dur \(String(format: "%.1f", CMTimeGetSeconds(asset.duration)))s"]
        if let v = asset.tracks(withMediaType: .video).first {
            let disp = v.naturalSize.applying(v.preferredTransform)
            parts.append("video \(fourCC(v.formatDescriptions.first)) "
                + "\(Int(abs(disp.width)))x\(Int(abs(disp.height))) "
                + "\(String(format: "%.0f", v.nominalFrameRate))fps")
        } else { parts.append("video NONE") }
        if let a = asset.tracks(withMediaType: .audio).first {
            parts.append("audio \(fourCC(a.formatDescriptions.first))")
        } else { parts.append("audio NONE") }
        return parts.joined(separator: " · ")
    }

    private func intersect(_ a: CMTimeRange, _ b: CMTimeRange) -> CMTimeRange {
        let start = CMTimeMaximum(a.start, b.start)
        let end = CMTimeMinimum(a.end, b.end)
        return CMTimeRange(start: start, duration: CMTimeMaximum(CMTimeSubtract(end, start), .zero))
    }

    // MARK: - Compose via AVAssetExportSession
    private func compose(source: URL, headImg: UIImage, overlay: UIImage?,
                         spotX: Double, spotY: Double, spotR: Double,
                         width: Int, height: Int, muted: Bool,
                         done: @escaping (Result<(URL, String), ExportFailure>) -> Void) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            return done(.failure(ExportFailure(message: "source file missing: \(source.lastPathComponent)")))
        }
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let diag = sourceDiag(asset, source)
        guard let vTrack = asset.tracks(withMediaType: .video).first else {
            return done(.failure(ExportFailure(message: "no video track · \(diag)")))
        }
        let duration = asset.duration
        let range = CMTimeRange(start: .zero, duration: duration)

        // Attempts: (muted?, preset). If audio breaks export, retry muted so
        // the user still gets a video; diag records every attempt.
        var attempts: [(Bool, String)] = [(muted, AVAssetExportPresetHighestQuality)]
        if !muted { attempts.append((true, AVAssetExportPresetHighestQuality)) }
        attempts.append((true, AVAssetExportPresetMediumQuality))

        func run(_ idx: Int, _ log: [String]) {
            if idx >= attempts.count {
                return done(.failure(ExportFailure(message: "export failed · \(diag) · " + log.joined(separator: " | "))))
            }
            let (mute, preset) = attempts[idx]
            do {
                let (session, outURL) = try makeSession(
                    asset: asset, vTrack: vTrack, range: range, headImg: headImg, overlay: overlay,
                    spotX: spotX, spotY: spotY, spotR: spotR,
                    width: width, height: height, muted: mute, preset: preset)
                exportSession = session
                startProgress(session)
                session.exportAsynchronously {
                    self.stopProgress()
                    let status = session.status
                    if status == .completed, fm.fileExists(atPath: outURL.path) {
                        self.notifyListeners("exportProgress", data: ["progress": 1.0])
                        let note = idx == 0 ? "" : " (attempt \(idx + 1)\(mute && !muted ? ", muted fallback" : ""))"
                        done(.success((outURL, diag + " · export OK" + note)))
                    } else if status == .cancelled {
                        done(.failure(ExportFailure(message: "cancelled")))
                    } else {
                        let entry = "try\(idx + 1) preset=\(preset.replacingOccurrences(of: "AVAssetExportPreset", with: ""))"
                            + " muted=\(mute) status=\(status.rawValue) \(self.errDetail(session.error))"
                        run(idx + 1, log + [entry])
                    }
                }
            } catch {
                run(idx + 1, log + ["try\(idx + 1) setup \(errDetail(error))"])
            }
        }
        run(0, [])
    }

    private func makeSession(asset: AVURLAsset, vTrack: AVAssetTrack, range: CMTimeRange,
                             headImg: UIImage, overlay: UIImage?,
                             spotX: Double, spotY: Double, spotR: Double,
                             width: Int, height: Int, muted: Bool,
                             preset: String) throws -> (AVAssetExportSession, URL) {
        let size = CGSize(width: width, height: height)
        let cx = CGFloat(spotX) * size.width
        let cyTop = CGFloat(spotY) * size.height
        let r = CGFloat(spotR) * size.width
        let circleTop = CGRect(x: cx - r, y: cyTop - r, width: r * 2, height: r * 2)

        let comp = AVMutableComposition()
        guard let compVideo = comp.addMutableTrack(withMediaType: .video,
                                                   preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "FactVideo", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "cannot add composition video track"])
        }
        let vRange = intersect(range, vTrack.timeRange)
        try compVideo.insertTimeRange(vRange, of: vTrack, at: .zero)
        var compAudioTrack: AVMutableCompositionTrack?
        if !muted, let aTrack = asset.tracks(withMediaType: .audio).first,
           let compAudio = comp.addMutableTrack(withMediaType: .audio,
                                                preferredTrackID: kCMPersistentTrackID_Invalid) {
            let aRange = intersect(range, aTrack.timeRange)
            if (try? compAudio.insertTimeRange(aRange, of: aTrack, at: .zero)) != nil {
                compAudioTrack = compAudio
            }
        }

        // Transform: preferredTransform -> normalize origin -> aspect-fill
        // the circle rect -> translate into place (top-left coords; video
        // composition instructions use top-left origin).
        let natural = vTrack.naturalSize
        let pref = vTrack.preferredTransform
        let dispRect = CGRect(origin: .zero, size: natural).applying(pref)
        let dispW = abs(dispRect.width), dispH = abs(dispRect.height)
        let scale = max(circleTop.width / max(dispW, 1), circleTop.height / max(dispH, 1))
        let tx = circleTop.minX - (dispW * scale - circleTop.width) / 2
        let ty = circleTop.minY - (dispH * scale - circleTop.height) / 2
        let transform = pref
            .concatenating(CGAffineTransform(translationX: -dispRect.minX, y: -dispRect.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = range
        instruction.backgroundColor = UIColor.black.cgColor
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
        layerInstruction.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layerInstruction]

        let videoComp = AVMutableVideoComposition()
        videoComp.renderSize = size
        videoComp.frameDuration = CMTime(value: 1, timescale: 30)
        videoComp.instructions = [instruction]
        videoComp.animationTool = makeAnimationTool(
            size: size, headImg: headImg, overlay: overlay, circleTop: circleTop)

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fact-video-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)
        guard let session = AVAssetExportSession(asset: comp, presetName: preset) else {
            throw NSError(domain: "FactVideo", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "export session nil for preset \(preset)"])
        }
        session.outputURL = outURL
        session.outputFileType = .mp4
        session.videoComposition = videoComp
        if let compAudioTrack = compAudioTrack {
            let mix = AVMutableAudioMix()
            let params = AVMutableAudioMixInputParameters(track: compAudioTrack)
            params.setVolume(1.0, at: .zero)
            mix.inputParameters = [params]
            session.audioMix = mix
        }
        session.shouldOptimizeForNetworkUse = false
        return (session, outURL)
    }

    // Overlay layers (CoreAnimation coords: origin bottom-left).
    // Order: black bg, video layer, head-with-circular-hole, ring, text.
    // The punched head covers everything outside the circle, so the video
    // is clipped to the circle without relying on layer masks.
    private func makeAnimationTool(size: CGSize, headImg: UIImage, overlay: UIImage?,
                                   circleTop: CGRect) -> AVVideoCompositionCoreAnimationTool {
        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: size)
        parent.backgroundColor = UIColor.black.cgColor
        parent.isGeometryFlipped = true

        let videoLayer = CALayer()
        videoLayer.frame = CGRect(origin: .zero, size: size)
        parent.addSublayer(videoLayer)

        if let holed = headWithHole(headImg, size: size, circle: circleTop),
           let cg = holed.cgImage {
            let headLayer = CALayer()
            headLayer.frame = CGRect(origin: .zero, size: size)
            headLayer.contents = cg
            headLayer.contentsGravity = .resize
            parent.addSublayer(headLayer)
        }

        let ring = CAShapeLayer()
        ring.frame = CGRect(origin: .zero, size: size)
        ring.path = UIBezierPath(ovalIn: circleTop).cgPath
        ring.fillColor = UIColor.clear.cgColor
        ring.strokeColor = UIColor(white: 1, alpha: 0.9).cgColor
        ring.lineWidth = max(2, size.width / 180)
        parent.addSublayer(ring)

        if let overlay = overlay, let cg = overlay.cgImage {
            let textLayer = CALayer()
            textLayer.frame = CGRect(origin: .zero, size: size)
            textLayer.contents = cg
            textLayer.contentsGravity = .resize
            parent.addSublayer(textLayer)
        }
        return AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer, in: parent)
    }

    private func headWithHole(_ headImg: UIImage, size: CGSize, circle: CGRect) -> UIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // aspect-fill head
            let s = max(size.width / headImg.size.width, size.height / headImg.size.height)
            let dw = headImg.size.width * s, dh = headImg.size.height * s
            headImg.draw(in: CGRect(x: (size.width - dw) / 2, y: (size.height - dh) / 2,
                                    width: dw, height: dh))
            // punch the circle
            ctx.cgContext.setBlendMode(.clear)
            ctx.cgContext.fillEllipse(in: circle)
            ctx.cgContext.setBlendMode(.normal)
        }
    }

    private func startProgress(_ session: AVAssetExportSession) {
        DispatchQueue.main.async {
            self.progressTimer?.invalidate()
            self.progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
                self.notifyListeners("exportProgress", data: ["progress": Double(session.progress)])
            }
        }
    }

    private func stopProgress() {
        DispatchQueue.main.async {
            self.progressTimer?.invalidate()
            self.progressTimer = nil
        }
    }

    // MARK: - Simulator export self-test (-FVExportTest launch arg, CI)
    private static var testPlugin: FactVideoPlugin?
    public static func runExportTestIfNeeded() {
        guard ProcessInfo.processInfo.arguments.contains("-FVExportTest") else { return }
        let plugin = FactVideoPlugin()
        testPlugin = plugin
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let resultURL = docs.appendingPathComponent("export-test.txt")
        func write(_ s: String) { try? s.write(to: resultURL, atomically: true, encoding: .utf8) }
        write("RUNNING")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                write("SAMPLE")
                let sample = try makeSampleVideo()
                write("COMPOSING")
                guard let head = plugin.loadHead(2) else { return write("FAIL head template missing") }
                plugin.compose(source: sample, headImg: head, overlay: nil,
                               spotX: 0.5, spotY: 0.30, spotR: 0.26,
                               width: 720, height: 1280, muted: false) { result in
                    switch result {
                    case .success(let (url, diag)):
                        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                        let asset = AVURLAsset(url: url)
                        let tracks = asset.tracks(withMediaType: .video).count
                        let dur = CMTimeGetSeconds(asset.duration)
                        write(size > 10000 && tracks == 1 && dur > 1.5
                              ? "PASS size=\(size) dur=\(dur) \(diag)"
                              : "FAIL size=\(size) tracks=\(tracks) dur=\(dur) \(diag)")
                    case .failure(let failure):
                        write("FAIL \(failure.message)")
                    }
                }
            } catch {
                write("FAIL sample \(plugin.errDetail(error))")
            }
        }
    }

    private static func makeSampleVideo() throws -> URL {
        // 2s, 360x640, moving color + AAC tone, generated on the fly.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fv-sample.mp4")
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 360, AVVideoHeightKey: 640,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 360,
                kCVPixelBufferHeightKey as String: 640,
            ])
        writer.add(vInput)
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64000,
        ])
        writer.add(aInput)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<60 {
            while !vInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            if let buffer = buffer {
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    memset(base, Int32(60 + i * 3), CVPixelBufferGetDataSize(buffer))
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
            }
        }
        vInput.markAsFinished()
        // 2s of silence as PCM -> AAC
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM, mFormatFlags: 0xC,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                       layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &format)
        if let format = format {
            let frames = 44100 * 2
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: frames * 2,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: frames * 2, flags: 0, blockBufferOut: &block)
            if let block = block {
                CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                           dataLength: frames * 2)
                var sample: CMSampleBuffer?
                CMSampleBufferCreateReady(
                    allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                    sampleCount: frames, sampleTimingEntryCount: 1,
                    sampleTimingArray: [CMSampleTimingInfo(
                        duration: CMTime(value: 1, timescale: 44100),
                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)],
                    sampleSizeEntryCount: 1, sampleSizeArray: [2], sampleBufferOut: &sample)
                if let sample = sample {
                    while !aInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
                    aInput.append(sample)
                }
            }
        }
        aInput.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "FactVideo", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "sample writer failed"])
        }
        return url
    }
}

extension FactVideoPlugin: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let call = pickCall else { return }
        pickCall = nil
        guard let provider = results.first?.itemProvider else {
            return call.reject("cancelled")
        }
        let typeId = "public.movie"
        guard provider.hasItemConformingToTypeIdentifier(typeId) else {
            return call.reject("not a video")
        }
        provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
            guard let url = url else {
                return call.reject(error?.localizedDescription ?? "could not load video")
            }
            do {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
                let dest = docs.appendingPathComponent("imported-video.\(ext)")
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: url, to: dest)
                let asset = AVURLAsset(url: dest)
                call.resolve([
                    "path": dest.path,
                    "name": url.lastPathComponent,
                    "duration": CMTimeGetSeconds(asset.duration),
                ])
            } catch {
                call.reject(error.localizedDescription)
            }
        }
    }
}
