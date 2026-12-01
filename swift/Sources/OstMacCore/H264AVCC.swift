// H264AVCC.swift — one tested AVCC slice parser shared by both encoders.
//
// P2-B11: the one-shot (H264Encode) and streaming (H264StreamEncoder)
// parsers each walked `CMBlockBufferGetDataPointer` output as though all
// `total` bytes were contiguous, ignored the format description's NAL
// header length, and `break` on a bad length while returning the slices
// gathered so far as success. `totalLengthOut` is not proof of contiguous
// pointer length, and a truncated access unit must fail, not half-succeed.
import CoreMedia
import Foundation

public enum H264AVCC {
    /// NAL length-field size for one sample, read from the format
    /// description. Nil when the description is missing or reports a
    /// size outside the AVCC set {1, 2, 4} (fail closed).
    public static func headerLength(from sample: CMSampleBuffer) -> Int? {
        guard let desc = CMSampleBufferGetFormatDescription(sample) else { return nil }
        var headerLength: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            desc, parameterSetIndex: 0,
            parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: &headerLength)
        guard status == noErr else { return nil }
        return (headerLength == 1 || headerLength == 2 || headerLength == 4)
            ? Int(headerLength) : nil
    }

    /// Split one sample's AVCC block (`[len + NAL]*`) into raw NALs.
    /// The block is copied out with `CMBlockBufferCopyDataBytes`, which
    /// is correct for segmented (noncontiguous) block buffers; the raw
    /// pointer walk of `GetDataPointer` output is never used. Every
    /// length is validated, the whole block must be consumed, and any
    /// malformed shape throws — partial access units never succeed.
    public static func sliceNALs(from sample: CMSampleBuffer) throws -> [Data] {
        guard let block = CMSampleBufferGetDataBuffer(sample) else {
            throw H264EncodeError.noOutput
        }
        let total = CMBlockBufferGetDataLength(block)
        guard total > 0 else { throw H264EncodeError.noOutput }
        var bytes = Data(count: total)
        let status = bytes.withUnsafeMutableBytes { dst -> OSStatus in
            guard let base = dst.baseAddress else { return OSStatus(paramErr) }
            return CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: total, destination: base)
        }
        guard status == noErr else { throw H264EncodeError.noOutput }
        guard let header = headerLength(from: sample) else {
            throw H264EncodeError.noOutput
        }
        return try sliceNALs(fromAVCC: bytes, nalHeaderLength: header)
    }

    /// Pure parser over already-copied AVCC bytes (unit-tested without
    /// VideoToolbox). `nalHeaderLength` must be 1, 2, or 4.
    public static func sliceNALs(fromAVCC bytes: Data, nalHeaderLength header: Int) throws -> [Data] {
        guard header == 1 || header == 2 || header == 4 else {
            throw H264EncodeError.noOutput
        }
        return try bytes.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) throws -> [Data] in
            guard let base = ptr.baseAddress, ptr.count > 0 else {
                throw H264EncodeError.noOutput
            }
            var slices: [Data] = []
            var off = 0
            while off + header <= ptr.count {
                var len = 0
                for i in 0 ..< header {
                    len = (len << 8) | Int((base + off + i).load(as: UInt8.self))
                }
                off += header
                // Zero, overlong, or arithmetic-overflowing lengths are
                // malformed: fail the whole unit (never break + succeed).
                guard len > 0, off + len <= ptr.count else {
                    throw H264EncodeError.noOutput
                }
                slices.append(Data(bytes: base + off, count: len))
                off += len
            }
            // A partial unit is malformed: every byte must be consumed,
            // and at least one slice must exist.
            guard !slices.isEmpty, off == ptr.count else {
                throw H264EncodeError.noOutput
            }
            return slices
        }
    }
}
