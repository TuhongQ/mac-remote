import CoreMedia
import Foundation

enum H264Packet {
    static func configuration(_ packet: Data) -> CMVideoFormatDescription? {
        // Packet = kind (1) + width/height (4 bytes) + AVCDecoderConfigurationRecord.
        let bytes = Array(packet.dropFirst(5))
        guard packet.first == 1, bytes.count >= 7, bytes[0] == 1 else { return nil }
        let nalLength = Int32((bytes[4] & 3) + 1)
        guard [1, 2, 4].contains(nalLength) else { return nil }
        var offset = 6
        var parameters: [NSData] = []
        func readSets(_ count: Int) -> Bool {
            guard count > 0 else { return false }
            for _ in 0..<count {
                guard offset + 2 <= bytes.count else { return false }
                let length = Int(bytes[offset]) * 256 + Int(bytes[offset + 1])
                offset += 2
                guard length > 0, offset + length <= bytes.count else { return false }
                parameters.append(Data(bytes[offset..<(offset + length)]) as NSData)
                offset += length
            }
            return true
        }
        guard readSets(Int(bytes[5] & 31)), offset < bytes.count else { return nil }
        let ppsCount = Int(bytes[offset])
        offset += 1
        guard readSets(ppsCount) else { return nil }
        let pointers = parameters.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = parameters.map(\.length)
        var format: CMVideoFormatDescription?
        let result = withExtendedLifetime(parameters) {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: nalLength, formatDescriptionOut: &format)
        }
        return result == noErr ? format : nil
    }

    static func sample(_ packet: Data, format: CMVideoFormatDescription, timestamp: CMTime) -> CMSampleBuffer? {
        guard let kind = packet.first, kind == 2 || kind == 3, packet.count > 1 else { return nil }
        var length = packet.count - 1
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = packet.withUnsafeBytes { buffer in
            CMBlockBufferReplaceDataBytes(with: buffer.baseAddress!.advanced(by: 1),
                                          blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }
        var output: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: timestamp, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &length, sampleBufferOut: &output) == noErr,
            let output, let attachments = CMSampleBufferGetSampleAttachmentsArray(output, createIfNecessary: true) else { return nil }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()
        let value = Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        CFDictionarySetValue(dictionary, key, value)
        return output
    }
}
