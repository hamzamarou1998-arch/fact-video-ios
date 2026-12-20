import Foundation
import UIKit
import Capacitor
import AVFoundation
import Photos
import PhotosUI
import CoreImage

// Fact Video native plugin: pick a video, compose head template + circular
// inner video + text overlay (rendered by JS canvas) into an MP4 with the
// original audio, save to Photos / share sheet. All on-device.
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
    private var cancelled = false
    private var lastExportURL: URL?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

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
        cancelled = true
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
        cancelled = false
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let url = try self.compose(
                    source: URL(fileURLWithPath: path), headImg: headImg, overlay: overlay,
                    spotX: spotX, spotY: spotY, spotR: spotR,
                    width: width, height: height, muted: muted)
                self.lastExportURL = url
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                self.saveToPhotos(url) { saved in
                    call.resolve(["path": url.path, "size": size, "savedToPhotos": saved])
                }
            } catch {
                call.reject(error.localizedDescription)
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

    private enum ExportError: LocalizedError {
        case noVideoTrack, cancelled, writerFailed(String)
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "video has no video track"
            case .cancelled: return "cancelled"
            case .writerFailed(let m): return m
            }
        }
    }

    private func compose(source: URL, headImg: UIImage, overlay: UIImage?,
                         spotX: Double, spotY: Double, spotR: Double,
                         width: Int, height: Int, muted: Bool) throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let vTrack = asset.tracks(withMediaType: .video).first else { throw ExportError.noVideoTrack }
        let aTrack = muted ? nil : asset.tracks(withMediaType: .audio).first
        let duration = asset.duration
        let transform = vTrack.preferredTransform

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fact-video-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)

        let vSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: width >= 720 ? 5_000_000 : 2_500_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(vInput)

        var aInput: AVAssetWriterInput?
        if let aTrack = aTrack {
            let hint = aTrack.formatDescriptions.first as! CMFormatDescription
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            aInput = input
        }

        // Readers (separate instances per track for thread safety)
        let vReader = try AVAssetReader(asset: asset)
        let vOutput = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        vOutput.alwaysCopiesSampleData = false
        vReader.add(vOutput)

        var aReader: AVAssetReader?
        var aOutput: AVAssetReaderTrackOutput?
        if let aTrack = aTrack {
            let r = try AVAssetReader(asset: AVURLAsset(url: source))
            let t = r.asset.tracks(withMediaType: .audio).first ?? aTrack
            let o = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
            o.alwaysCopiesSampleData = false
            r.add(o)
            aReader = r; aOutput = o
        }

        guard writer.startWriting() else {
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "writer failed to start")
        }
        writer.startSession(atSourceTime: .zero)
        vReader.startReading()
        aReader?.startReading()

        let size = CGSize(width: width, height: height)
        let cx = CGFloat(spotX) * size.width
        let cy = CGFloat(spotY) * size.height
        let r = CGFloat(spotR) * size.width
        let circle = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
        let totalSec = max(CMTimeGetSeconds(duration), 0.01)

        let group = DispatchGroup()
        let vQueue = DispatchQueue(label: "factvideo.video")
        let aQueue = DispatchQueue(label: "factvideo.audio")

        group.enter()
        var frameCount = 0
        vInput.requestMediaDataWhenReady(on: vQueue) {
            while vInput.isReadyForMoreMediaData {
                if self.cancelled {
                    vInput.markAsFinished(); group.leave(); return
                }
                guard let sample = vOutput.copyNextSampleBuffer(),
                      let px = CMSampleBufferGetImageBuffer(sample) else {
                    vInput.markAsFinished(); group.leave(); return
                }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                if let frame = self.renderFrame(px: px, transform: transform, headImg: headImg,
                                                overlay: overlay, size: size, circle: circle),
                   let pool = adaptor.pixelBufferPool,
                   let buffer = self.pixelBuffer(from: frame, pool: pool, size: size) {
                    adaptor.append(buffer, withPresentationTime: pts)
                }
                frameCount += 1
                if frameCount % 10 == 0 {
                    let p = min(1.0, CMTimeGetSeconds(pts) / totalSec)
                    self.notifyListeners("exportProgress", data: ["progress": p])
                }
            }
        }

        if let aInput = aInput, let aOutput = aOutput {
            group.enter()
            aInput.requestMediaDataWhenReady(on: aQueue) {
                while aInput.isReadyForMoreMediaData {
                    if self.cancelled {
                        aInput.markAsFinished(); group.leave(); return
                    }
                    guard let sample = aOutput.copyNextSampleBuffer() else {
                        aInput.markAsFinished(); group.leave(); return
                    }
                    aInput.append(sample)
                }
            }
        }

        group.wait()
        if cancelled {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outURL)
            throw ExportError.cancelled
        }
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else {
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "export failed")
        }
        notifyListeners("exportProgress", data: ["progress": 1.0])
        return outURL
    }

    private func renderFrame(px: CVPixelBuffer, transform: CGAffineTransform, headImg: UIImage,
                             overlay: UIImage?, size: CGSize, circle: CGRect) -> UIImage? {
        var ci = CIImage(cvPixelBuffer: px)
        if !transform.isIdentity {
            ci = ci.transformed(by: transform)
            ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x,
                                                      y: -ci.extent.origin.y))
        }
        guard let cgVideo = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        let videoImg = UIImage(cgImage: cgVideo)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            drawCover(headImg, in: CGRect(origin: .zero, size: size))
            let cg = ctx.cgContext
            cg.saveGState()
            cg.addEllipse(in: circle)
            cg.clip()
            drawCover(videoImg, in: circle)
            cg.restoreGState()
            cg.saveGState()
            cg.setStrokeColor(UIColor(white: 1, alpha: 0.9).cgColor)
            cg.setLineWidth(max(2, size.width / 180))
            cg.strokeEllipse(in: circle)
            cg.restoreGState()
            overlay?.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    private func drawCover(_ img: UIImage, in rect: CGRect) {
        let s = max(rect.width / img.size.width, rect.height / img.size.height)
        let dw = img.size.width * s, dh = img.size.height * s
        img.draw(in: CGRect(x: rect.midX - dw / 2, y: rect.midY - dh / 2, width: dw, height: dh))
    }

    private func pixelBuffer(from image: UIImage, pool: CVPixelBufferPool, size: CGSize) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let px = buffer, let cg = image.cgImage else { return nil }
        CVPixelBufferLockBaseAddress(px, [])
        defer { CVPixelBufferUnlockBaseAddress(px, []) }
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(px),
            width: Int(size.width), height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(px),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        return px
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
