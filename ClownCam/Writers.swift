import AVFoundation
import Photos
import CoreImage
import CoreLocation
import ImageIO
import UniformTypeIdentifiers

/// Pool of buffers that composited frames are rendered into.
final class BufferPool {
    private var pool: CVPixelBufferPool?
    private var key = ""

    /// `limit` caps the buffers in use; beyond it the frame is dropped rather than using more memory.
    func buffer(width: Int, height: Int, format: OSType, limit: Int = 0) -> CVPixelBuffer? {
        let k = "\(width)x\(height)-\(format)"
        if k != key {
            key = k
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        let aux: [String: Any] = limit > 0 ? [kCVPixelBufferPoolAllocationThresholdKey as String: limit] : [:]
        CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux as CFDictionary, &out)
        return out
    }
}

/// Writes composited frames to a temporary movie. Original camera frames never reach this class.
final class MovieRecorder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private var audio: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var started = false

    init(width: Int, height: Int, codec: AVVideoCodecType, hdr: Bool, withAudio: Bool,
         metadata: [AVMetadataItem] = [], stillTime: CMTime? = nil) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height]
        if hdr {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
            settings[AVVideoCompressionPropertiesKey] = [AVVideoProfileLevelKey: "HEVC_Main10_AutoLevel"]
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)
        if withAudio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
            ])
            a.expectsMediaDataInRealTime = true
            if writer.canAdd(a) { writer.add(a); audio = a }
        }
        writer.metadata = metadata

        // Live Photos need a timed marker saying which moment is the still.
        var marker: AVAssetWriterInputMetadataAdaptor?
        if stillTime != nil {
            let spec: [String: Any] = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                    "mdta/com.apple.quicktime.still-image-time",
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                    "com.apple.metadata.datatype.int8"
            ]
            var desc: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: nil, metadataType: kCMMetadataFormatType_Boxed,
                metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
            let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
            marker = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
            writer.add(input)
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        if let stillTime, let marker {
            writer.startSession(atSourceTime: .zero)
            started = true
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = "com.apple.quicktime.still-image-time" as NSString
            item.value = 0 as NSNumber
            item.dataType = "com.apple.metadata.datatype.int8"
            marker.append(AVTimedMetadataGroup(items: [item],
                timeRange: CMTimeRange(start: stillTime, duration: CMTime(value: 1, timescale: 100))))
        }
    }

    @discardableResult
    func append(_ buffer: CVPixelBuffer, at time: CMTime) -> Bool {
        if !started { writer.startSession(atSourceTime: time); started = true }
        guard video.isReadyForMoreMediaData else { return false }
        return adaptor.append(buffer, withPresentationTime: time)
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        if started, let audio, audio.isReadyForMoreMediaData { audio.append(sample) }
    }

    var isReady: Bool { video.isReadyForMoreMediaData }

    func finish(_ done: @escaping (URL?) -> Void) {
        guard started else { writer.cancelWriting(); done(nil); return }
        video.markAsFinished()
        audio?.markAsFinished()
        writer.finishWriting { [self] in done(writer.status == .completed ? url : nil) }
    }
}

enum Library {
    static func encode(_ image: CIImage, context: CIContext, highEfficiency: Bool, liveID: String? = nil) -> Data? {
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        guard let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space) else { return nil }
        let data = NSMutableData()
        let type = (highEfficiency ? UTType.heic : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        if let liveID { props[kCGImagePropertyMakerAppleDictionary] = ["17": liveID] }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func save(photo: Data? = nil, video: URL? = nil, paired: URL? = nil,
                     location: CLLocation?, done: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { done(false); return }
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.location = location
                if let photo { request.addResource(with: .photo, data: photo, options: nil) }
                if let video { request.addResource(with: .video, fileURL: video, options: nil) }
                if let paired { request.addResource(with: .pairedVideo, fileURL: paired, options: nil) }
            } completionHandler: { ok, _ in
                if ok { [video, paired].compactMap { $0 }.forEach { try? FileManager.default.removeItem(at: $0) } }
                done(ok)
            }
        }
    }
}
