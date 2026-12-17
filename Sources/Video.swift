import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

struct VideoSize: Equatable {
    let width: Int
    let height: Int
    static let fps: Int32 = 60

    init?(width: Int, height: Int) {
        guard (320...2880).contains(width), (320...2880).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2) else { return nil }
        self.width = width
        self.height = height
    }

    static func matching(_ screen: CGSize, highDPI: Bool = false) -> VideoSize {
        guard screen.width > 0, screen.height > 0 else {
            return VideoSize(width: 1920, height: 1080)!
        }
        let limit: CGFloat = highDPI ? 2880 : 1920
        let edge = max(screen.width, screen.height)
        let scale = highDPI ? min(1, limit / edge) : limit / edge
        let alignment: CGFloat = highDPI ? 4 : 2
        let width = max(320, Int((screen.width * scale / alignment).rounded() * alignment))
        let height = max(320, Int((screen.height * scale / alignment).rounded() * alignment))
        return VideoSize(width: width, height: height)!
    }
}

enum VideoCodec: UInt8 {
    case h264 = 0
    case hevc = 1

    var type: CMVideoCodecType { self == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264 }
    var profile: CFString { self == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel }
    static var preferredForReceiving: VideoCodec {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? .hevc : .h264
    }

    func parameterSet(_ format: CMFormatDescription, at index: Int,
                      pointer: UnsafeMutablePointer<UnsafePointer<UInt8>?>?,
                      size: UnsafeMutablePointer<Int>?, count: UnsafeMutablePointer<Int>?,
                      headerLength: UnsafeMutablePointer<Int32>?) -> OSStatus {
        switch self {
        case .h264:
            return CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: pointer,
                parameterSetSizeOut: size, parameterSetCountOut: count, nalUnitHeaderLengthOut: headerLength)
        case .hevc:
            return CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: pointer,
                parameterSetSizeOut: size, parameterSetCountOut: count, nalUnitHeaderLengthOut: headerLength)
        }
    }

    func makeDescription(pointers: [UnsafePointer<UInt8>], sizes: [Int],
                         result: inout CMFormatDescription?) -> OSStatus {
        switch self {
        case .h264:
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sizes.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                formatDescriptionOut: &result)
        case .hevc:
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sizes.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
                extensions: nil, formatDescriptionOut: &result)
        }
    }
}

struct StreamFormat {
    let size: VideoSize
    let highDPI: Bool
    let codec: VideoCodec

    var message: Data {
        Data([2, UInt8(size.width >> 8), UInt8(size.width & 255),
              UInt8(size.height >> 8), UInt8(size.height & 255), codec.rawValue, highDPI ? 1 : 0])
    }

    init(size: VideoSize, highDPI: Bool = false, codec: VideoCodec = .h264) {
        self.size = size
        self.highDPI = highDPI
        self.codec = codec
    }

    init?(message: Data, version: Int) {
        let bytes = Array(message)
        guard bytes.count == (version == 1 ? 5 : 7), Int(bytes[0]) == version,
              let size = VideoSize(width: Int(bytes[1]) * 256 + Int(bytes[2]),
                                   height: Int(bytes[3]) * 256 + Int(bytes[4])) else { return nil }
        if version == 1 {
            guard size.width <= 1920, size.height <= 1920 else { return nil }
            self.init(size: size)
        } else {
            guard let codec = VideoCodec(rawValue: bytes[5]), bytes[6] <= 1 else { return nil }
            let highDPI = bytes[6] == 1
            guard !highDPI || (size.width.isMultiple(of: 4) && size.height.isMultiple(of: 4)) else {
                return nil
            }
            self.init(size: size, highDPI: highDPI, codec: codec)
        }
    }
}

#if os(macOS)
enum Main10Video {
    // VPS/SPS/PPS from our 2880x1800 synthetic Main10 ramp, with the same
    // length prefixes as a video packet. No frame payload or screen data.
    static let canDecode: Bool = {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
              let headers = Data(base64Encoded: "AwAYQAEMAf//AiAAAAMAsAAAAwAAAwCcFwJAACVCAQECIAAAAwCwAAADAAADAJygAWggBxHytiBe5FkUv/Ln8T+iAAdEAcBy9FNk") else { return false }
        let probe = VideoSampleBuilder(codec: .hevc)
        guard let description = try? probe.readHeader(headers).format else { return false }
        let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: true]
        let attrs = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]
        var decoder: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
              decoderSpecification: spec as CFDictionary, imageBufferAttributes: attrs as CFDictionary,
              outputCallback: nil, decompressionSessionOut: &decoder) == noErr, let decoder else { return false }
        VTDecompressionSessionInvalidate(decoder)
        return true
    }()
}

final class VideoEncoder {
    static let frameTag: UInt8 = 2
    private var session: VTCompressionSession?
    let main10: Bool
    private let codec: VideoCodec

    init(format: StreamFormat, wired: Bool = false, fps: Int32 = VideoSize.fps, main10: Bool = false) throws {
        let size = format.size
        self.main10 = main10 && wired && format.codec == .hevc
        self.codec = format.codec
        let key = self.main10 ? kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder
                              : kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder
        let specification = [key as String: true]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(size.width), height: Int32(size.height),
            codecType: codec.type, encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else {
            throw ConnectionProblem("无法启动视频编码器（\(status)）。")
        }
        // Give moving text more headroom on the bridge. Leave LAN bandwidth unchanged.
        let bitsPerPixel = (codec == .hevc ? 6 : 7) + (wired ? 2 : 0)
        let keyFrameSeconds: Int32 = wired ? 2 : 1
        let bitrate = max(12_000_000, size.width * size.height * bitsPerPixel)
        let settings: [String: Any] = [
            kVTCompressionPropertyKey_RealTime as String: true,
            kVTCompressionPropertyKey_AllowFrameReordering as String: false,
            kVTCompressionPropertyKey_ProfileLevel as String: self.main10 ? kVTProfileLevel_HEVC_Main10_AutoLevel : codec.profile,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: fps,
            kVTCompressionPropertyKey_AverageBitRate as String: bitrate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval as String: fps * keyFrameSeconds,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration as String: keyFrameSeconds,
        ]
        let settingsStatus = VTSessionSetProperties(session, propertyDictionary: settings as CFDictionary)
        // Some hardware encoders don't implement the optional delay limit.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        let prepared = VTCompressionSessionPrepareToEncodeFrames(session)
        guard settingsStatus == noErr, prepared == noErr else {
            throw ConnectionProblem("无法配置视频编码器（\(settingsStatus), \(prepared)）。")
        }
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    func encode(_ image: CVImageBuffer, at timestamp: CMTime, forceKeyframe: Bool = false,
                completion: @escaping (Result<Data?, Error>) -> Void) {
        guard let session else {
            DispatchQueue.main.async { completion(.failure(ConnectionProblem("编码器已经关闭。"))) }
            return
        }
        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: image, presentationTimeStamp: timestamp,
            duration: CMTime(value: 1, timescale: VideoSize.fps), frameProperties: properties,
            infoFlagsOut: nil) { [codec] status, flags, sample in
                let result: Result<Data?, Error>
                if status != noErr {
                    result = .failure(ConnectionProblem("视频编码中断（\(status)）。"))
                } else if flags.contains(.frameDropped) {
                    result = .success(nil)
                } else if let sample {
                    result = Result { try Self.packet(for: sample, codec: codec) }
                } else {
                    result = .failure(ConnectionProblem("编码器未返回画面。"))
                }
                DispatchQueue.main.async { completion(result) }
            }
        if status != noErr {
            DispatchQueue.main.async { completion(.failure(ConnectionProblem("无法提交画面（\(status)）。"))) }
        }
    }

    private static func packet(for sample: CMSampleBuffer, codec: VideoCodec) throws -> Data {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            throw ConnectionProblem("编码帧缺少视频数据。")
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[String: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false)
        // Include the protocol tag here so the main queue can seal the
        // completed frame without copying the entire payload to prepend it.
        var packet = Data([frameTag, 0])
        if isKeyframe {
            var count = 0
            var headerLength: Int32 = 0
            let status = codec.parameterSet(format, at: 0, pointer: nil, size: nil,
                                            count: &count, headerLength: &headerLength)
            guard status == noErr, (2...8).contains(count), headerLength == 4 else {
                throw ConnectionProblem("无法读取视频编码参数。")
            }
            packet[1] = UInt8(count)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var length = 0
                let result = codec.parameterSet(format, at: index, pointer: &pointer, size: &length,
                                                count: nil, headerLength: nil)
                guard result == noErr, let pointer, (1...65_535).contains(length) else {
                    throw ConnectionProblem("视频编码参数无效。")
                }
                packet.append(contentsOf: [UInt8(length >> 8), UInt8(length & 255)])
                packet.append(pointer, count: length)
            }
        }
        let length = CMBlockBufferGetDataLength(block)
        guard (1...3_900_000).contains(length) else {
            throw ConnectionProblem("视频帧大小无效。")
        }
        // Append contiguous encoder output directly, avoiding a zero-fill
        // of the full payload. Fragmented blocks still use CoreMedia's copy.
        var source: UnsafeMutablePointer<Int8>?
        var contiguous = 0
        if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                        totalLengthOut: nil, dataPointerOut: &source) == noErr,
           let source, contiguous == length {
            packet.append(UnsafeRawPointer(source).assumingMemoryBound(to: UInt8.self), count: length)
            return packet
        }
        let offset = packet.count
        packet.count += length
        let status = packet.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length,
                                       destination: bytes.baseAddress!.advanced(by: offset))
        }
        guard status == noErr else { throw ConnectionProblem("无法读取编码后的画面。") }
        return packet
    }
}

#endif

final class VideoSampleBuilder {
    private let codec: VideoCodec
    private var format: CMFormatDescription?
    private var frame: Int64 = 0

    init(codec: VideoCodec) {
        self.codec = codec
    }

    fileprivate func readHeader(_ data: Data) throws -> (format: CMVideoFormatDescription?, cursor: Int) {
        guard let count = data.first, count <= 8 else {
            throw ConnectionProblem("视频帧头无效。")
        }
        var cursor = data.startIndex + 1
        if count > 0 {
            var parameters = [NSData]()
            for _ in 0..<count {
                guard data.endIndex - cursor >= 2 else { throw ConnectionProblem("视频参数缺失。") }
                let length = Int(data[cursor]) * 256 + Int(data[cursor + 1])
                cursor += 2
                guard length > 0, data.endIndex - cursor >= length else {
                    throw ConnectionProblem("视频参数长度无效。")
                }
                parameters.append(data.subdata(in: cursor..<(cursor + length)) as NSData)
                cursor += length
            }
            let pointers = parameters.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            let sizes = parameters.map(\.length)
            var updatedFormat: CMFormatDescription?
            let status = withExtendedLifetime(parameters) {
                codec.makeDescription(pointers: pointers, sizes: sizes, result: &updatedFormat)
            }
            guard status == noErr, let updatedFormat else {
                throw ConnectionProblem("接收端无法识别视频格式（\(status)）。")
            }
            format = updatedFormat
        }
        return (format, cursor)
    }

    func sample(for data: Data) throws -> CMSampleBuffer? {
        let (description, cursor) = try readHeader(data)
        guard let format = description else { return nil }
        var size = data.endIndex - cursor
        guard size > 0 else { throw ConnectionProblem("视频帧为空。") }
        let block = try Self.makeBlock(data, offset: cursor - data.startIndex)
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(value: frame, timescale: VideoSize.fps),
            decodeTimeStamp: .invalid)
        frame += 1
        var output: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &output)
        guard status == noErr, let output else { throw ConnectionProblem("无法解码视频帧（\(status)）。") }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(output, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let first = CFArrayGetValueAtIndex(attachments, 0) {
            CFDictionarySetValue(unsafeBitCast(first, to: CFMutableDictionary.self),
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return output
    }

    static func makeBlock(_ data: Data, offset: Int) throws -> CMBlockBuffer {
        let size = data.count - offset
        // Small frames are cheaper to copy. For large frames the decoder only
        // reads the payload. Retain immutable storage until Core Media releases
        // the block, including when the packet is a nonzero-index Data slice.
        if size >= 64 * 1024 {
            let storage = data as NSData
            let bytes = UnsafeMutableRawBufferPointer(
                start: UnsafeMutableRawPointer(mutating: storage.bytes.advanced(by: offset)), count: size)
            return try CMBlockBuffer(buffer: bytes, deallocator: { [storage] _, _ in
                withExtendedLifetime(storage) {}
            })
        }
        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard blockStatus == noErr, let block else { throw ConnectionProblem("无法分配视频缓冲区。") }
        let copied = data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!.advanced(by: offset),
                                          blockBuffer: block, offsetIntoDestination: 0, dataLength: size)
        }
        guard copied == noErr else { throw ConnectionProblem("无法读取视频帧。") }
        return block
    }
}
