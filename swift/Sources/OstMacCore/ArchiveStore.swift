// ArchiveStore.swift — d2-archive lane: chat history export/import.
//
// File format (all ints little-endian):
//   magic "OMAR" (4B) | version UInt16 (1...2) | frameCount UInt32
//   per frame: codecID UInt32 | compLen UInt32 | uncompLen UInt32 | compBytes
//   v2 frames append a CRC-32 trailer (UInt32) of the UNCOMPRESSED bytes.
// Payload is canonical JSONL: one sorted-keys ChatMessage object + "\n" per
// line. JSON string escaping guarantees raw 0x0A never appears inside a line,
// so frames may split mid-line safely.
//
// Both directions stream frame-by-frame through FileHandle: peak extra memory
// is ~2 frames + one line, independent of chat size.
import Foundation

public struct ArchiveStats: Sendable, Equatable {
    public let messageCount: Int
    public let bytesIn: Int
    public let bytesOut: Int
    public let frameCount: Int
    /// D12: codec EVIDENCE, not codec identity. Exports report the codec
    /// actually used (always known — the writer chose it). Loads report
    /// the first frame's codec, or nil when the file carries no single
    /// answer: an empty (0-frame) archive, or frames with mixed codecs.
    /// A nil codec is "unknown", never a claim about the payload.
    public let codec: ArchiveCodecID?

    public init(messageCount: Int, bytesIn: Int, bytesOut: Int, frameCount: Int, codec: ArchiveCodecID?) {
        self.messageCount = messageCount
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.frameCount = frameCount
        self.codec = codec
    }

    public var ratio: Double {
        bytesIn == 0 ? 1.0 : Double(bytesOut) / Double(bytesIn)
    }
}

public enum ArchiveStoreError: Error, Equatable, Sendable {
    case io(String)
    case badMagic
    case badVersion(UInt16)
    case truncated(String)
    case corrupt(String)
    case codec(ArchiveCodecError)
}

// MARK: - Little-endian helpers (shared in-module with LocalSearchStore)

enum ArchiveIO {
    static func putU16(_ v: UInt16, into d: inout Data) {
        d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF))
    }

    static func putU32(_ v: UInt32, into d: inout Data) {
        d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF)); d.append(UInt8((v >> 24) & 0xFF))
    }

    static func getU16(_ d: Data, at off: Int) -> UInt16 {
        UInt16(d[d.startIndex + off]) | (UInt16(d[d.startIndex + off + 1]) << 8)
    }

    static func getU32(_ d: Data, at off: Int) -> UInt32 {
        UInt32(d[d.startIndex + off]) | (UInt32(d[d.startIndex + off + 1]) << 8)
            | (UInt32(d[d.startIndex + off + 2]) << 16) | (UInt32(d[d.startIndex + off + 3]) << 24)
    }

    static func readExactly(_ h: FileHandle, _ count: Int, what: String) throws -> Data {
        var out = Data()
        // Never reserve the disk-declared size up front: the caller must
        // validate it against the file size and the limits first.
        out.reserveCapacity(min(count, 1 << 16))
        while out.count < count {
            guard let chunk = try h.read(upToCount: count - out.count), !chunk.isEmpty else { break }
            out.append(chunk)
        }
        if out.count != count {
            throw ArchiveStoreError.truncated("\(what): got \(out.count) of \(count) bytes")
        }
        return out
    }
}

/// D11: decode-time bounds, validated BEFORE any disk-sized allocation.
/// Small-fixture tests override individual fields (e.g. `maxMessages: 5`).
public struct ArchiveLimits: Sendable, Equatable {
    public var maxFrameCount: Int
    public var maxCompLenPerFrame: Int
    public var maxUncompLenPerFrame: Int
    public var maxTotalExpandedBytes: Int
    public var maxLineBytes: Int
    public var maxMessages: Int

    public static let `default` = ArchiveLimits(
        maxFrameCount: 1_000_000,
        maxCompLenPerFrame: 64 * 1024 * 1024,
        maxUncompLenPerFrame: 64 * 1024 * 1024,
        maxTotalExpandedBytes: 1024 * 1024 * 1024,
        maxLineBytes: 64 * 1024 * 1024,
        maxMessages: 50_000_000)

    public init(
        maxFrameCount: Int = ArchiveLimits.default.maxFrameCount,
        maxCompLenPerFrame: Int = ArchiveLimits.default.maxCompLenPerFrame,
        maxUncompLenPerFrame: Int = ArchiveLimits.default.maxUncompLenPerFrame,
        maxTotalExpandedBytes: Int = ArchiveLimits.default.maxTotalExpandedBytes,
        maxLineBytes: Int = ArchiveLimits.default.maxLineBytes,
        maxMessages: Int = ArchiveLimits.default.maxMessages
    ) {
        self.maxFrameCount = maxFrameCount
        self.maxCompLenPerFrame = maxCompLenPerFrame
        self.maxUncompLenPerFrame = maxUncompLenPerFrame
        self.maxTotalExpandedBytes = maxTotalExpandedBytes
        self.maxLineBytes = maxLineBytes
        self.maxMessages = maxMessages
    }

    /// Custom limits are validated before use: a negative bound fails
    /// closed (every check throws) but silently accepts nothing, so a
    /// misconfigured caller gets one explicit error, not a file that
    /// can never load. Zero stays legal (existing tests pin
    /// `maxFrameCount: 0` as "reject everything").
    public func validated() throws -> ArchiveLimits {
        for (name, value) in [
            ("maxFrameCount", maxFrameCount),
            ("maxCompLenPerFrame", maxCompLenPerFrame),
            ("maxUncompLenPerFrame", maxUncompLenPerFrame),
            ("maxTotalExpandedBytes", maxTotalExpandedBytes),
            ("maxLineBytes", maxLineBytes),
            ("maxMessages", maxMessages),
        ] as [(String, Int)] {
            guard value >= 0 else {
                throw ArchiveStoreError.io("invalid ArchiveLimits: \(name) < 0")
            }
        }
        return self
    }
}

public enum ArchiveStore {
    public static let magic = Data([0x4F, 0x4D, 0x41, 0x52]) // "OMAR"
    /// On-disk format version the writer emits. Readers accept v1 (no
    /// per-frame checksum) and v2 (CRC-32 trailer per frame). Never
    /// remove a version from the reader without a migration.
    public static let version: UInt16 = 2
    public static let headerSize = 10
    public static let frameHeaderSize = 12
    /// Per-frame trailer in v2 files: CRC-32 of the uncompressed bytes.
    public static let frameTrailerSize = 4

    static func canonicalEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }

    /// Canonical bytes for one message (sorted keys, no whitespace).
    /// D9: the versioned snapshot form — host-side flags (`isOwn`,
    /// `edited`, `deleted`) round-trip instead of decoding back false.
    /// Legacy wire lines still import (see `load`).
    public static func canonicalJSON(_ message: ChatMessage) throws -> Data {
        try canonicalJSON(message, encoder: canonicalEncoder())
    }

    /// D12: one encoder per export — callers reuse a single instance
    /// instead of allocating one per message.
    static func canonicalJSON(_ message: ChatMessage, encoder: JSONEncoder) throws -> Data {
        do {
            // D9: the versioned snapshot form — host-side flags (`isOwn`,
            // `edited`, `deleted`) round-trip instead of decoding back
            // false. Legacy wire lines still import (see `load`).
            return try encoder.encode(StoredChatMessage(message))
        } catch {
            throw ArchiveStoreError.io("encode message \(message.id): \(error)")
        }
    }

    /// Canonical bytes for a thread (whole-array form). Round-trip identity
    /// is defined as byte-equality of this form before/after export.
    /// Encodes the versioned snapshot form, not the wire DTO: host-side
    /// flags (`isOwn`, `edited`, `deleted`) are part of the fingerprint,
    /// matching what the per-line export payload carries.
    public static func canonicalData(_ messages: [ChatMessage]) throws -> Data {
        do {
            return try canonicalEncoder().encode(messages.map { StoredChatMessage($0) })
        } catch {
            throw ArchiveStoreError.io("encode thread: \(error)")
        }
    }

    // MARK: - Export (streaming)

    /// Upper bound for `frameSize`. Frames are held uncompressed in memory
    /// and `frameSize + 4096` is reserved up front, so an unbounded size is
    /// a memory-exhaustion vector, not a tuning knob.
    public static let maxExportFrameSize = 16 * 1024 * 1024

    /// Export messages to `url`. Nothing is written to the destination until
    /// the archive is complete and validated: frames go to a unique sibling
    /// temporary file, which is closed, verified, and moved over the
    /// destination last. A failed export leaves any pre-existing file intact
    /// and removes the temporary. Frames are compressed and written as they
    /// fill, so peak extra RAM is ~2 frames + one line.
    @discardableResult
    public static func export(
        _ messages: [ChatMessage],
        to url: URL,
        codec preferredCodec: ArchiveCodecID = ArchiveCodec.defaultCodec,
        frameSize: Int = ArchiveCodec.defaultFrameSize
    ) throws -> ArchiveStats {
        let codec = ArchiveCodec.resolve(preferredCodec)
        guard frameSize > 0, frameSize <= maxExportFrameSize else {
            throw ArchiveStoreError.io("frameSize \(frameSize) out of 1...\(maxExportFrameSize)")
        }
        let (frameCap, frameCapOverflow) = frameSize.addingReportingOverflow(4096)
        guard !frameCapOverflow else {
            throw ArchiveStoreError.io("frameSize \(frameSize) overflows frame capacity")
        }

        // Export/import compatibility: an export accepted by default must
        // be importable by default. A single line, message count, or
        // expanded total the default importer rejects is an export-time
        // error — the temp file is removed and any pre-existing file
        // stays intact.
        let compat = ArchiveLimits.default
        guard messages.count <= compat.maxMessages else {
            throw ArchiveStoreError.io(
                "export of \(messages.count) messages exceeds default import maxMessages \(compat.maxMessages)")
        }

        let fm = FileManager.default
        let tmpURL = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else {
            throw ArchiveStoreError.io("create temp file: \(tmpURL.path)")
        }
        guard let out = FileHandle(forWritingAtPath: tmpURL.path) else {
            try? fm.removeItem(at: tmpURL)
            throw ArchiveStoreError.io("open for write: \(tmpURL.path)")
        }
        var closed = false
        do {
            let stats = try writeArchive(
                messages, to: out, codec: codec,
                frameSize: frameSize, frameCap: frameCap)
            try out.close()
            closed = true
            try validateTempArchive(at: tmpURL, expected: stats)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItem(
                    at: url, withItemAt: tmpURL,
                    backupItemName: nil, options: [], resultingItemURL: nil)
            } else {
                try fm.moveItem(at: tmpURL, to: url)
            }
            return stats
        } catch {
            if !closed { try? out.close() }
            try? fm.removeItem(at: tmpURL)
            throw error
        }
    }

    /// Stream frames into an already-open handle. Separated from `export`
    /// so the temp-file/replace dance stays auditable in one place.
    private static func writeArchive(
        _ messages: [ChatMessage],
        to out: FileHandle,
        codec: ArchiveCodecID,
        frameSize: Int,
        frameCap: Int
    ) throws -> ArchiveStats {
        // Placeholder header; patched with the true frame count at the end.
        var header = Data()
        header.append(magic)
        ArchiveIO.putU16(version, into: &header)
        ArchiveIO.putU32(0, into: &header)
        try out.write(contentsOf: header)

        let encoder = canonicalEncoder()
        var frameBuf = Data()
        frameBuf.reserveCapacity(frameCap)
        var bytesIn = 0
        var bytesOut = headerSize
        var frameCount = 0

        func flush() throws {
            let comp: Data
            do {
                comp = try ArchiveCodec.encode(frameBuf, codec: codec)
            } catch let e as ArchiveCodecError {
                throw ArchiveStoreError.codec(e)
            }
            // Exact conversions: a frame that does not fit UInt32 is
            // rejected, never wrapped.
            guard let compLen = UInt32(exactly: comp.count),
                  let uncompLen = UInt32(exactly: frameBuf.count),
                  let count = UInt32(exactly: frameCount + 1)
            else {
                throw ArchiveStoreError.io("frame \(frameCount) exceeds archive limits")
            }
            var fh = Data()
            ArchiveIO.putU32(codec.rawValue, into: &fh)
            ArchiveIO.putU32(compLen, into: &fh)
            ArchiveIO.putU32(uncompLen, into: &fh)
            try out.write(contentsOf: fh)
            try out.write(contentsOf: comp)
            var trailer = Data()
            ArchiveIO.putU32(ArchiveCodec.crc32(frameBuf), into: &trailer)
            try out.write(contentsOf: trailer)
            bytesOut += frameHeaderSize + comp.count + frameTrailerSize
            frameCount = Int(count)
            frameBuf.removeAll(keepingCapacity: true)
        }

        func appendSlice(_ slice: Data) throws {
            if !frameBuf.isEmpty, frameBuf.count + slice.count > frameSize {
                try flush()
            }
            frameBuf.append(slice)
            bytesIn += slice.count
        }

        for m in messages {
            var line = try canonicalJSON(m, encoder: encoder)
            line.append(0x0A)
            // Default-import compatibility: a line the default importer
            // rejects must fail here, not produce an unloadable file.
            // (Mid-line splits below keep every frame within frameSize;
            // that is a framing detail, not a license for unbounded lines.)
            guard line.count <= ArchiveLimits.default.maxLineBytes else {
                throw ArchiveStoreError.io(
                    "message \(m.id) line \(line.count) bytes exceeds default import maxLineBytes \(ArchiveLimits.default.maxLineBytes)")
            }
            if line.count > frameSize {
                // Mid-line splits are safe (JSON escaping guarantees no raw
                // 0x0A inside a line): chunk the line so no frame exceeds
                // frameSize instead of appending it whole.
                if !frameBuf.isEmpty { try flush() }
                var off = line.startIndex
                while off < line.endIndex {
                    let end = line.index(off, offsetBy: frameSize, limitedBy: line.endIndex) ?? line.endIndex
                    frameBuf.append(line[off ..< end])
                    bytesIn += line.distance(from: off, to: end)
                    off = end
                    if frameBuf.count >= frameSize { try flush() }
                }
            } else {
                try appendSlice(line)
            }
        }
        if !frameBuf.isEmpty { try flush() }

        guard bytesIn <= ArchiveLimits.default.maxTotalExpandedBytes else {
            throw ArchiveStoreError.io(
                "export expanded \(bytesIn) bytes exceeds default import maxTotalExpandedBytes \(ArchiveLimits.default.maxTotalExpandedBytes)")
        }

        try out.seek(toOffset: 0)
        var patched = Data()
        patched.append(magic)
        ArchiveIO.putU16(version, into: &patched)
        guard let finalCount = UInt32(exactly: frameCount) else {
            throw ArchiveStoreError.io("frame count \(frameCount) exceeds archive limits")
        }
        ArchiveIO.putU32(finalCount, into: &patched)
        try out.write(contentsOf: patched)

        return ArchiveStats(
            messageCount: messages.count, bytesIn: bytesIn,
            bytesOut: bytesOut, frameCount: frameCount, codec: codec)
    }

    /// Post-close validation of the temporary archive before it replaces
    /// the destination: exact file size and a re-readable frame count.
    /// Close errors propagate from the caller (`export`), never swallowed.
    private static func validateTempArchive(at tmpURL: URL, expected: ArchiveStats) throws {
        let attrsSize = (try? FileManager.default.attributesOfItem(atPath: tmpURL.path)[.size] as? Int) ?? -1
        guard attrsSize == expected.bytesOut else {
            throw ArchiveStoreError.corrupt(
                "temp archive size \(attrsSize), expected \(expected.bytesOut)")
        }
        guard let fh = FileHandle(forReadingAtPath: tmpURL.path) else {
            throw ArchiveStoreError.io("reopen temp archive: \(tmpURL.path)")
        }
        defer { try? fh.close() }
        let header = try ArchiveIO.readExactly(fh, headerSize, what: "temp header")
        guard header.prefix(4) == magic,
              ArchiveIO.getU16(header, at: 4) == version,
              Int(ArchiveIO.getU32(header, at: 6)) == expected.frameCount
        else {
            throw ArchiveStoreError.corrupt("temp archive header mismatch")
        }
    }

    // MARK: - Import (streaming)

    /// Decode an archive. Frames are read and decompressed one at a time;
    /// only the resulting messages accumulate.
    public static func load(from url: URL) throws -> (messages: [ChatMessage], stats: ArchiveStats) {
        try load(from: url, limits: .default)
    }

    /// Decode an archive under explicit bounds. Every disk-declared size
    /// is validated against the file size and `limits` BEFORE allocation.
    public static func load(from url: URL, limits: ArchiveLimits) throws -> (messages: [ChatMessage], stats: ArchiveStats) {
        var messages: [ChatMessage] = []
        let stats = try forEachMessage(from: url, limits: limits) { messages.append($0) }
        return (messages, stats)
    }

    /// Visit each decoded message without accumulating them — for callers
    /// that do not need all messages in memory at once.
    @discardableResult
    public static func forEachMessage(
        from url: URL, limits: ArchiveLimits = .default,
        _ visit: (ChatMessage) throws -> Void
    ) throws -> ArchiveStats {
        let limits = try limits.validated()
        guard let fh = FileHandle(forReadingAtPath: url.path) else {
            throw ArchiveStoreError.io("open for read: \(url.path)")
        }
        defer { try? fh.close() }
        // Handle-based size, not a path stat: a file extended after an
        // initial stat would leave trailing bytes undetected. A racing
        // writer can still extend the file mid-read; the end check below
        // re-reads the handle size, so growth lands as trailing bytes.
        let fileSize = Int(try fh.seekToEnd())
        try fh.seek(toOffset: 0)

        let header = try ArchiveIO.readExactly(fh, headerSize, what: "header")
        guard header.prefix(4) == magic else { throw ArchiveStoreError.badMagic }
        let ver = ArchiveIO.getU16(header, at: 4)
        guard ver == 1 || ver == version else { throw ArchiveStoreError.badVersion(ver) }
        let frameCount = Int(ArchiveIO.getU32(header, at: 6))

        // Every frame needs at least its 12-byte header on disk.
        guard fileSize >= headerSize,
              frameCount <= limits.maxFrameCount,
              frameCount <= (fileSize - headerSize) / frameHeaderSize
        else {
            throw ArchiveStoreError.corrupt("frame count \(frameCount) exceeds file size \(fileSize)")
        }
        var carry = Data() // partial line spanning a frame boundary
        var bytesIn = 0
        var messageCount = 0
        var firstCodec: ArchiveCodecID?
        var mixedCodecs = false

        for i in 0 ..< frameCount {
            let frameOffset = try fh.offset()
            let fhdr = try ArchiveIO.readExactly(fh, frameHeaderSize, what: "frame \(i) header")
            let codecRaw = ArchiveIO.getU32(fhdr, at: 0)
            let compLen = Int(ArchiveIO.getU32(fhdr, at: 4))
            let uncompLen = Int(ArchiveIO.getU32(fhdr, at: 8))
            guard let codec = ArchiveCodecID(rawValue: codecRaw) else {
                throw ArchiveStoreError.corrupt("frame \(i): unknown codec 0x\(String(codecRaw, radix: 16))")
            }
            if let first = firstCodec {
                mixedCodecs = mixedCodecs || first != codec
            } else {
                firstCodec = codec
            }
            // Validate BEFORE allocating or reading: payload must fit the
            // file remainder, and both lengths must fit the limits. v2
            // frames also carry their checksum trailer on disk.
            let trailer = ver == version ? frameTrailerSize : 0
            let payloadCeiling = fileSize - (Int(frameOffset) + frameHeaderSize)
            guard compLen <= limits.maxCompLenPerFrame, compLen + trailer <= payloadCeiling else {
                throw ArchiveStoreError.corrupt("frame \(i): compLen \(compLen) exceeds limit/file (\(payloadCeiling) left)")
            }
            guard uncompLen <= limits.maxUncompLenPerFrame else {
                throw ArchiveStoreError.corrupt("frame \(i): uncompLen \(uncompLen) exceeds limit")
            }
            guard compLen > 0 || uncompLen == 0 else {
                throw ArchiveStoreError.corrupt("frame \(i): empty payload claims \(uncompLen) bytes")
            }
            let (expanded, overflow) = bytesIn.addingReportingOverflow(uncompLen)
            guard !overflow, expanded <= limits.maxTotalExpandedBytes else {
                throw ArchiveStoreError.corrupt("frame \(i): total expanded bytes exceed limit")
            }
            let comp = try ArchiveIO.readExactly(fh, compLen, what: "frame \(i) payload")
            let plain: Data
            do {
                plain = try ArchiveCodec.decode(comp, codec: codec, expectedSize: uncompLen)
            } catch let e as ArchiveCodecError {
                throw ArchiveStoreError.codec(e)
            }
            if ver == version {
                let stored = try ArchiveIO.readExactly(fh, frameTrailerSize, what: "frame \(i) checksum")
                guard ArchiveIO.getU32(stored, at: 0) == ArchiveCodec.crc32(plain) else {
                    throw ArchiveStoreError.corrupt("frame \(i): checksum mismatch")
                }
            }
            bytesIn += plain.count
            // Split lines, carrying a partial tail into the next frame.
            // D9: snapshot lines first, legacy wire lines behind them.
            // Capacity is checked BEFORE every append — including the
            // unterminated tail — so `carry` can never grow past the
            // line limit across a run of newline-free frames.
            var start = plain.startIndex
            for idx in plain.indices where plain[idx] == 0x0A {
                let segLen = plain.distance(from: start, to: idx)
                let (grown, growOverflow) = carry.count.addingReportingOverflow(segLen)
                guard !growOverflow, grown <= limits.maxLineBytes else {
                    throw ArchiveStoreError.corrupt("frame \(i): line exceeds limit")
                }
                carry.append(contentsOf: plain[start ..< idx])
                guard messageCount < limits.maxMessages else {
                    throw ArchiveStoreError.corrupt("message count exceeds limit")
                }
                // Decode first: a visitor's own throw is the visitor's
                // error and must propagate unwrapped, never disguised
                // as "bad message JSON".
                let message: ChatMessage
                do {
                    // D9: snapshot lines first, legacy wire lines behind
                    // them; bounds above still gate every allocation.
                    message = try ChatSnapshot.decodeLine(carry)
                } catch let e as ArchiveStoreError {
                    throw e
                } catch {
                    throw ArchiveStoreError.corrupt("frame \(i): bad message JSON: \(error)")
                }
                try visit(message)
                messageCount += 1
                carry.removeAll(keepingCapacity: true)
                start = plain.index(after: idx)
            }
            let tailLen = plain.distance(from: start, to: plain.endIndex)
            let (grown, growOverflow) = carry.count.addingReportingOverflow(tailLen)
            guard !growOverflow, grown <= limits.maxLineBytes else {
                throw ArchiveStoreError.corrupt("frame \(i): line exceeds limit")
            }
            carry.append(contentsOf: plain[start...])
        }
        if !carry.isEmpty {
            throw ArchiveStoreError.truncated("dangling partial line (\(carry.count) bytes)")
        }
        // Exact EOF on the handle's own size: archives that accept
        // trailing bytes hide a zero-frame placeholder (or any other
        // payload) with data behind it, including bytes appended after
        // the file was opened.
        let endOffset = Int(try fh.offset())
        let endSize = Int(try fh.seekToEnd())
        guard endOffset == endSize else {
            throw ArchiveStoreError.corrupt("trailing bytes: end \(endOffset), file \(endSize)")
        }
        return ArchiveStats(
            messageCount: messageCount, bytesIn: bytesIn,
            bytesOut: endSize, frameCount: frameCount,
            codec: mixedCodecs ? nil : firstCodec)
    }
}
