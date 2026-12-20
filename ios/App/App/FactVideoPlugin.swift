import Foundation
import UIKit
import Capacitor
import AVFoundation
import Photos
import PhotosUI
import QuartzCore
import CoreMedia
import CoreImage
import Metal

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
    private var progressObserver: NSKeyValueObservation?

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
        guard let path = call.getString("path") else { return call.reject("stage=native-export path missing") }
        let head = call.getInt("head") ?? 1
        let spotX = call.getDouble("spotX") ?? 0.5
        let spotY = call.getDouble("spotY") ?? 0.30
        let spotR = call.getDouble("spotR") ?? 0.26
        let width = call.getInt("width") ?? 720
        let height = call.getInt("height") ?? 1280
        let muted = call.getBool("muted") ?? false
        let overlay = call.getString("overlayPng").flatMap { Data(base64Encoded: $0) }.flatMap { UIImage(data: $0) }
        guard let headImg = loadHead(head) else { return call.reject("stage=native-export head template \(head) not found") }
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

        // Custom compositor (NOT AVVideoCompositionCoreAnimationTool):
        // additionalLayer/asTrackID silently never rendered the overlay
        // (v1.0.1: black frame + square video, head/text missing), and
        // postProcessingAsVideoLayer hangs in the simulator. CoreImage
        // compositing is deterministic on simulator + device.
        let overlayImg = makeOverlayImage(size: size, headImg: headImg,
                                          overlay: overlay, circleTop: circleTop)
        let instruction = OverlayInstruction(
            timeRange: range, trackID: compVideo.trackID,
            transform: transform, sourceHeight: natural.height,
            renderSize: size, overlay: overlayImg.flatMap { CIImage(image: $0) })

        let videoComp = AVMutableVideoComposition()
        videoComp.renderSize = size
        videoComp.frameDuration = CMTime(value: 1, timescale: 30)
        videoComp.instructions = [instruction]
        videoComp.customVideoCompositorClass = OverlayCompositor.self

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

    // One pre-rendered overlay image: head with circular hole + ring + text.
    private func makeOverlayImage(size: CGSize, headImg: UIImage, overlay: UIImage?,
                                  circleTop: CGRect) -> UIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            if let holed = headWithHole(headImg, size: size, circle: circleTop) {
                holed.draw(in: CGRect(origin: .zero, size: size))
            }
            let cg = ctx.cgContext
            cg.setStrokeColor(UIColor(white: 1, alpha: 0.9).cgColor)
            cg.setLineWidth(max(2, size.width / 180))
            cg.strokeEllipse(in: circleTop)
            overlay?.draw(in: CGRect(origin: .zero, size: size))
        }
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
                let generated = try makeSampleVideo()
                // Simulate picker import: coordinated copy into Documents,
                // then compose from the copy (file:// sandbox path).
                let copyDest = docs.appendingPathComponent("imported-video-test.mp4")
                try? FileManager.default.removeItem(at: copyDest)
                var coordErr: NSError?
                NSFileCoordinator().coordinate(readingItemAt: generated, options: [.withoutChanges],
                                               error: &coordErr) { readURL in
                    try? FileManager.default.copyItem(at: readURL, to: copyDest)
                }
                if let coordErr = coordErr { return write("FAIL copy \(plugin.errDetail(coordErr))") }
                let sample = copyDest
                write("COMPOSING")
                guard let head = plugin.loadHead(2) else { return write("FAIL head template missing") }
                // Test text overlay (yellow top/bottom bars + text) so the
                // pixel checks also prove the text layer renders.
                let testOverlay = UIGraphicsImageRenderer(
                    size: CGSize(width: 720, height: 1280)).image { ctx in
                    UIColor.yellow.setFill()
                    ctx.fill(CGRect(x: 160, y: 40, width: 400, height: 60))
                    ctx.fill(CGRect(x: 160, y: 1180, width: 400, height: 60))
                }
                plugin.compose(source: sample, headImg: head, overlay: testOverlay,
                               spotX: 0.5, spotY: 0.30, spotR: 0.26,
                               width: 720, height: 1280, muted: false) { result in
                    switch result {
                    case .success(let (url, diag)):
                        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                        let asset = AVURLAsset(url: url)
                        let tracks = asset.tracks(withMediaType: .video).count
                        let dur = CMTimeGetSeconds(asset.duration)
                        // Pixel checks on an extracted frame (v1.0.1 shipped
                        // black+square because nothing verified the picture):
                        // head/text present, video inside circle only.
                        let check = plugin.checkExportFrame(url, docs: docs)
                        write(size > 10000 && tracks == 1 && dur > 1.5 && check.hasPrefix("OK")
                              ? "PASS size=\(size) dur=\(dur) frame=\(check) \(diag)"
                              : "FAIL size=\(size) tracks=\(tracks) dur=\(dur) frame=\(check) \(diag)")
                    case .failure(let failure):
                        write("FAIL \(failure.message)")
                    }
                }
            } catch {
                write("FAIL sample \(plugin.errDetail(error))")
            }
        }
    }


    // Extract frame at 1s, save PNG preview, assert picture content.
    // Circle: center (360,384) r=187 for 720x1280 spot .5/.30/.26.
    // Sample video is uniform gray (~150 at 1s).
    private func checkExportFrame(_ url: URL, docs: URL) -> String {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        guard let cg = try? gen.copyCGImage(at: CMTime(value: 1, timescale: 1),
                                            actualTime: nil) else { return "BAD no-frame" }
        let img = UIImage(cgImage: cg)
        try? img.pngData()?.write(to: docs.appendingPathComponent("export-test-frame.png"))
        let w = cg.width, h = cg.height
        guard w == 720, h == 1280 else { return "BAD dims \(w)x\(h)" }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return "BAD ctx" }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        func px(_ x: Int, _ yTop: Int) -> (Int, Int, Int) {
            // CGContext origin bottom-left; flip y from top-left coords.
            let i = ((h - 1 - yTop) * w + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
        }
        func isGray(_ c: (Int, Int, Int)) -> Bool {
            abs(c.0 - c.1) < 25 && abs(c.1 - c.2) < 25 && c.0 > 80 && c.0 < 220
        }
        var nonBlack = 0, bottomNonBlack = 0
        for y in stride(from: 0, to: h, by: 4) {
            for x in stride(from: 0, to: w, by: 4) {
                let c = px(x, y)
                if c.0 + c.1 + c.2 > 90 {
                    nonBlack += 1
                    if y > h / 2 { bottomNonBlack += 1 }
                }
            }
        }
        let total = (w / 4) * (h / 4)
        let center = px(360, 384)            // inside circle: video gray
        let squareCorner = px(195, 225)      // in video square, outside circle
        let topBar = px(360, 70)             // test overlay yellow bar
        let bottomBar = px(360, 1210)
        let frac = Double(nonBlack) / Double(total)
        let bottomFrac = Double(bottomNonBlack) / Double(total / 2)
        var problems: [String] = []
        if !isGray(center) { problems.append("center=\(center) not video") }
        if isGray(squareCorner) { problems.append("squareCorner=\(squareCorner) video leaks outside circle") }
        if !(topBar.0 > 180 && topBar.1 > 180 && topBar.2 < 120) { problems.append("topText=\(topBar)") }
        if !(bottomBar.0 > 180 && bottomBar.1 > 180 && bottomBar.2 < 120) { problems.append("bottomText=\(bottomBar)") }
        if frac < 0.12 { problems.append("nonBlackFrac=\(String(format: "%.3f", frac)) head missing") }
        if bottomFrac < 0.04 { problems.append("bottomFrac=\(String(format: "%.3f", bottomFrac))") }
        return problems.isEmpty
            ? "OK nonBlack=\(String(format: "%.2f", frac)) bottom=\(String(format: "%.2f", bottomFrac)) center=\(center)"
            : "BAD " + problems.joined(separator: "; ")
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
        guard let result = results.first else { return call.reject("cancelled") }
        // Preferred: PHAsset path with iCloud download allowed + progress.
        // assetIdentifier is present when the picker was configured with the
        // shared photo library and access was granted; otherwise nil and we
        // fall back to the item provider (which also downloads iCloud items).
        if let assetId = result.assetIdentifier,
           let phAsset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject {
            importFromPHAsset(phAsset, fallback: result.itemProvider, call: call)
        } else {
            importFromProvider(result.itemProvider, call: call)
        }
    }

    private func importFromPHAsset(_ phAsset: PHAsset, fallback: NSItemProvider, call: CAPPluginCall) {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        options.progressHandler = { [weak self] progress, _, _, _ in
            self?.notifyListeners("pickProgress", data: ["progress": progress])
        }
        PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { [weak self] asset, _, info in
            guard let self = self else { return }
            if let urlAsset = asset as? AVURLAsset {
                self.copyAndVerify(src: urlAsset.url, via: "phasset-icloud", call: call)
            } else if let asset = asset {
                // Slow-mo / edited: composition asset, export passthrough copy.
                self.exportCopy(asset: asset, via: "phasset-export", call: call)
            } else {
                let err = info?[PHImageErrorKey] as? Error
                // Fall back to provider instead of failing outright.
                self.importFromProvider(fallback, call: call,
                                        note: "phasset failed \(self.errDetail(err)); ")
            }
        }
    }

    private func importFromProvider(_ provider: NSItemProvider, call: CAPPluginCall, note: String = "") {
        let typeId = "public.movie"
        guard provider.hasItemConformingToTypeIdentifier(typeId) else {
            return call.reject("stage=pick not a video · \(note)")
        }
        let progress = provider.loadFileRepresentation(forTypeIdentifier: typeId) { [weak self] url, error in
            guard let self = self else { return }
            guard let url = url else {
                return call.reject("stage=pick loadFileRepresentation \(self.errDetail(error)) · \(note)")
            }
            self.copyAndVerify(src: url, via: "provider", note: note, call: call)
        }
        // iCloud download progress (lazy file provider) -> UI.
        progressObserver = progress.observe(\.fractionCompleted) { [weak self] prog, _ in
            self?.notifyListeners("pickProgress", data: ["progress": prog.fractionCompleted])
        }
    }

    private func exportCopy(asset: AVAsset, via: String, call: CAPPluginCall) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dest = docs.appendingPathComponent("imported-video-\(Int(Date().timeIntervalSince1970)).mov")
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return call.reject("stage=pick exportCopy session nil via=\(via)")
        }
        session.outputURL = dest
        session.outputFileType = .mov
        session.exportAsynchronously { [weak self] in
            guard let self = self else { return }
            if session.status == .completed {
                self.verifyAndResolve(dest: dest, via: via, note: "", call: call)
            } else {
                call.reject("stage=pick exportCopy status=\(session.status.rawValue) \(self.errDetail(session.error))")
            }
        }
    }

    // Copy fully into the sandbox under a coordinated read (triggers any
    // lazy iCloud/file-provider download), then verify before resolving.
    private func copyAndVerify(src: URL, via: String, note: String = "", call: CAPPluginCall) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let ext = src.pathExtension.isEmpty ? "mp4" : src.pathExtension
            let dest = docs.appendingPathComponent("imported-video-\(Int(Date().timeIntervalSince1970)).\(ext)")
            var coordError: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: src, options: [.withoutChanges],
                                           error: &coordError) { readURL in
                do {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: readURL, to: dest)
                } catch { copyError = error }
            }
            if let e = coordError ?? (copyError as NSError?) {
                return call.reject("stage=pick copy via=\(via) \(self.errDetail(e)) · \(note)")
            }
            self.verifyAndResolve(dest: dest, via: via, note: note, call: call)
        }
    }

    private func verifyAndResolve(dest: URL, via: String, note: String, call: CAPPluginCall) {
        let size = ((try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? Int) ?? 0
        let asset = AVURLAsset(url: dest)
        let vTracks = asset.tracks(withMediaType: .video).count
        let dur = CMTimeGetSeconds(asset.duration)
        let diag = "pick OK via=\(via) \(dest.pathExtension) \(size / 1024)KB dur=\(String(format: "%.1f", dur))s vTracks=\(vTracks) \(note)"
        guard size > 1024, vTracks > 0, dur.isFinite, dur > 0 else {
            return call.reject("stage=pick verify failed · \(diag)")
        }
        call.resolve(["path": dest.path, "name": dest.lastPathComponent,
                      "duration": dur, "diag": diag])
    }
}


// MARK: - Custom video compositor (CoreImage)
// Renders: black bg -> source video (transformed aspect-fill into the
// circle rect) -> pre-rendered overlay (head with hole + ring + text).
// The overlay hole is what clips the video to the circle.
final class OverlayInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = false
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID
    let transform: CGAffineTransform      // top-left coords, natural -> render
    let sourceHeight: CGFloat
    let renderSize: CGSize
    let overlay: CIImage?

    init(timeRange: CMTimeRange, trackID: CMPersistentTrackID,
         transform: CGAffineTransform, sourceHeight: CGFloat,
         renderSize: CGSize, overlay: CIImage?) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.requiredSourceTrackIDs = [NSNumber(value: trackID)]
        self.transform = transform
        self.sourceHeight = sourceHeight
        self.renderSize = renderSize
        self.overlay = overlay
        super.init()
    }
}

final class OverlayCompositor: NSObject, AVVideoCompositing {
    private let queue = DispatchQueue(label: "factvideo.compositor")
    private let ciContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device)
        }
        return CIContext()
    }()
    private var renderSize = CGSize(width: 720, height: 1280)

    var sourcePixelBufferAttributes: [String: Any]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }
    var requiredPixelBufferAttributesForRenderContext: [String: Any] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }
    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        renderSize = newRenderContext.size
    }
    func cancelAllPendingVideoCompositionRequests() {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let instruction = request.videoCompositionInstruction as? OverlayInstruction,
                  let srcBuffer = request.sourceFrame(byTrackID: instruction.trackID),
                  let outBuffer = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(domain: "FactVideo", code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "compositor: missing instruction/frame"]))
                return
            }
            let size = instruction.renderSize
            let rect = CGRect(origin: .zero, size: size)
            var frame = CIImage(color: .black).cropped(to: rect)
            // Convert top-left transform to CI bottom-left coords:
            // ciT = F_src . T . F_render, F_h(x,y) = (x, h-y).
            let fSrc = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                         tx: 0, ty: instruction.sourceHeight)
            let fRender = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                            tx: 0, ty: size.height)
            let ciTransform = fSrc.concatenating(instruction.transform)
                                  .concatenating(fRender)
            let video = CIImage(cvPixelBuffer: srcBuffer)
                .transformed(by: ciTransform)
                .cropped(to: rect)
            frame = video.composited(over: frame)
            if let overlay = instruction.overlay {
                frame = overlay.cropped(to: rect).composited(over: frame)
            }
            self.ciContext.render(frame, to: outBuffer, bounds: rect,
                                  colorSpace: CGColorSpaceCreateDeviceRGB())
            request.finish(withComposedVideoFrame: outBuffer)
        }
    }
}
