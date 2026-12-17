import Foundation

// Parsers for the first bytes of media files: EXIF dates and embedded
// previews, HEIF item locations, ID3v2 / MP4 / FLAC tags and artwork. They
// work on whatever header bytes were read and never ask for the whole file;
// anything that runs past the bytes given is skipped, not trusted.

/// Bounds-checked reads over a header window.
struct ByteView {
    let bytes: [UInt8]
    var count: Int { bytes.count }

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    subscript(_ index: Int) -> UInt8? { index >= 0 && index < bytes.count ? bytes[index] : nil }

    func slice(_ start: Int, _ length: Int) -> [UInt8]? {
        guard start >= 0, length >= 0, start <= bytes.count, length <= bytes.count - start else { return nil }
        return Array(bytes[start..<(start + length)])
    }

    func u16(_ i: Int, little: Bool = false) -> Int? {
        guard let a = self[i], let b = self[i + 1] else { return nil }
        return little ? Int(a) | Int(b) << 8 : Int(a) << 8 | Int(b)
    }

    func u24(_ i: Int) -> Int? {
        guard let a = self[i], let b = self[i + 1], let c = self[i + 2] else { return nil }
        return Int(a) << 16 | Int(b) << 8 | Int(c)
    }

    func u32(_ i: Int, little: Bool = false) -> Int? {
        guard let s = slice(i, 4) else { return nil }
        let value = little
            ? UInt32(s[0]) | UInt32(s[1]) << 8 | UInt32(s[2]) << 16 | UInt32(s[3]) << 24
            : UInt32(s[0]) << 24 | UInt32(s[1]) << 16 | UInt32(s[2]) << 8 | UInt32(s[3])
        return Int(value)
    }

    func u64(_ i: Int) -> UInt64? {
        guard let s = slice(i, 8) else { return nil }
        return s.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    /// Big-endian unsigned integer of 0, 4 or 8 bytes (HEIF iloc fields).
    func uint(_ i: Int, size: Int) -> Int64? {
        switch size {
        case 0: return 0
        case 4: return u32(i).map(Int64.init)
        case 8: return u64(i).flatMap { $0 <= UInt64(Int64.max) ? Int64($0) : nil }
        default: return nil
        }
    }

    func fourCC(_ i: Int) -> String? {
        slice(i, 4).flatMap { String(bytes: $0, encoding: .isoLatin1) }
    }

    func syncsafe(_ i: Int) -> Int? {
        guard let s = slice(i, 4), s.allSatisfy({ $0 & 0x80 == 0 }) else { return nil }
        return Int(s[0]) << 21 | Int(s[1]) << 14 | Int(s[2]) << 7 | Int(s[3])
    }
}

/// A span of the file, in file offsets.
struct FileExtent: Equatable, Sendable {
    var offset: Int64
    var length: Int64
    var end: Int64 { offset + length }
}

// MARK: - EXIF / TIFF

struct ExifInfo: Equatable, Sendable {
    var date: Date?
    /// EXIF orientation 1–8; previews are stored unrotated.
    var orientation: Int?
    /// Embedded JPEG preview, in file offsets.
    var thumbnail: FileExtent?
}

enum ExifReader {
    static let maxThumbnailBytes: Int64 = 1 << 20

    static func isJPEG(_ b: ByteView) -> Bool { b[0] == 0xFF && b[1] == 0xD8 }

    static func isTIFF(_ b: ByteView) -> Bool {
        (b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0) || (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0 && b[3] == 0x2A)
    }

    /// `bytes` start at the beginning of the file.
    static func parseJPEG(_ bytes: [UInt8]) -> ExifInfo? {
        exifSegment(bytes).map { parseTIFF(bytes, tiffStart: $0.tiffStart, base: 0) }
    }

    /// The Exif APP1 segment of a JPEG whose marker is within `bytes` (which
    /// start at the beginning of the file); `end` may lie past the bytes given.
    static func exifSegment(_ bytes: [UInt8]) -> (tiffStart: Int, end: Int)? {
        let b = ByteView(bytes)
        guard isJPEG(b) else { return nil }
        var i = 2
        while i + 4 <= b.count {
            guard b[i] == 0xFF, let marker = b[i + 1] else { return nil }
            if marker == 0xFF { i += 1; continue }
            if marker == 0x01 || (0xD0...0xD8).contains(marker) { i += 2; continue }
            if marker == 0xDA || marker == 0xD9 { return nil }
            guard let length = b.u16(i + 2), length >= 2 else { return nil }
            if marker == 0xE1, b.slice(i + 4, 6) == Array("Exif".utf8) + [0, 0] {
                return (i + 10, i + 2 + length)
            }
            i += 2 + length
        }
        return nil
    }

    /// A TIFF structure at `tiffStart` within `bytes`; `base` is the file
    /// offset of `bytes[0]`. Offsets in the result are file offsets.
    static func parseTIFF(_ bytes: [UInt8], tiffStart t: Int, base: Int64) -> ExifInfo {
        let b = ByteView(bytes)
        var info = ExifInfo()
        let little: Bool
        switch (b[t], b[t + 1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return info
        }
        guard b.u16(t + 2, little: little) == 42, let ifd0 = b.u32(t + 4, little: little) else { return info }

        struct Entry { var type: Int; var count: Int; var position: Int }
        func entries(_ offset: Int) -> (tags: [Int: Entry], next: Int?)? {
            let start = t + offset
            guard offset >= 8, let n = b.u16(start, little: little), n < 1000 else { return nil }
            var tags: [Int: Entry] = [:]
            for k in 0..<n {
                let e = start + 2 + k * 12
                guard let tag = b.u16(e, little: little), let type = b.u16(e + 2, little: little), let count = b.u32(e + 4, little: little) else { break }
                tags[tag] = Entry(type: type, count: count, position: e + 8)
            }
            let next = b.u32(start + 2 + n * 12, little: little)
            return (tags, next.flatMap { $0 > 0 ? $0 : nil })
        }
        func number(_ entry: Entry?) -> Int? {
            guard let entry else { return nil }
            switch entry.type {
            case 3: return b.u16(entry.position, little: little)
            case 4, 13: return b.u32(entry.position, little: little)
            default: return nil
            }
        }
        func numbers(_ entry: Entry?) -> [Int] {
            guard let entry, entry.type == 4 || entry.type == 13 || entry.type == 3 else { return [] }
            let width = entry.type == 3 ? 2 : 4
            guard entry.count > 0, entry.count < 64 else { return [] }
            let start = entry.count * width <= 4 ? entry.position : (b.u32(entry.position, little: little).map { t + $0 } ?? -1)
            return (0..<entry.count).compactMap { width == 2 ? b.u16(start + $0 * 2, little: little) : b.u32(start + $0 * 4, little: little) }
        }
        func text(_ entry: Entry?) -> String? {
            guard let entry, entry.type == 2, entry.count > 0, entry.count < 256 else { return nil }
            let start = entry.count <= 4 ? entry.position : (b.u32(entry.position, little: little).map { t + $0 } ?? -1)
            guard let raw = b.slice(start, entry.count) else { return nil }
            return String(bytes: raw.prefix { $0 != 0 }, encoding: .ascii)
        }

        var candidates: [FileExtent] = []
        func preview(_ tags: [Int: Entry], isThumbnailIFD: Bool) {
            if let offset = number(tags[0x0201]), let length = number(tags[0x0202]), length > 0 {
                candidates.append(FileExtent(offset: base + Int64(t + offset), length: Int64(length)))
            } else if let compression = number(tags[0x0103]), compression == 6 || compression == 7,
                      isThumbnailIFD || number(tags[0x00FE]) == 1 {
                let offsets = numbers(tags[0x0111]), lengths = numbers(tags[0x0117])
                if offsets.count == 1, lengths.count == 1, lengths[0] > 0 {
                    candidates.append(FileExtent(offset: base + Int64(t + offsets[0]), length: Int64(lengths[0])))
                }
            }
        }

        guard let first = entries(ifd0) else { return info }
        info.orientation = number(first.tags[0x0112]).flatMap { (1...8).contains($0) ? $0 : nil }
        var date = text(first.tags[0x0132])
        var zone: String?
        if let exif = number(first.tags[0x8769]), let exifIFD = entries(exif) {
            if let original = text(exifIFD.tags[0x9003]) ?? text(exifIFD.tags[0x9004]) { date = original }
            zone = text(exifIFD.tags[0x9011])
        }
        info.date = date.flatMap { parseDate($0, offset: zone) }
        preview(first.tags, isThumbnailIFD: false)
        if let next = first.next, let second = entries(next) { preview(second.tags, isThumbnailIFD: true) }
        for sub in numbers(first.tags[0x014A]).prefix(4) {
            if let subIFD = entries(sub) { preview(subIFD.tags, isThumbnailIFD: false) }
        }
        let usable = candidates.filter { $0.length <= maxThumbnailBytes }.sorted { $0.length < $1.length }
        info.thumbnail = usable.first { $0.length >= 4096 } ?? usable.first
        return info
    }

    /// "2026:11:26 14:03:00", in the photo's own offset when given, else this device's.
    static func parseDate(_ text: String, offset: String? = nil) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 19, !trimmed.hasPrefix("0000") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.timeZone = offset.flatMap(timeZone) ?? .current
        return formatter.date(from: String(trimmed.prefix(19)))
    }

    private static func timeZone(_ offset: String) -> TimeZone? {
        let parts = offset.trimmingCharacters(in: .whitespaces)
        guard parts.count == 6, let sign = parts.first, sign == "+" || sign == "-",
              let hours = Int(parts.dropFirst().prefix(2)), let minutes = Int(parts.suffix(2)) else { return nil }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60))
    }
}

// MARK: - ISO base media boxes (HEIF and MP4)

struct ISOBox: Equatable {
    var type: String
    /// Offset of the box within the bytes given.
    var start: Int
    var headerSize: Int
    /// Whole box size; nil when it runs to the end of its container.
    var size: Int64?
    var contentStart: Int { start + headerSize }
}

enum ISOBoxes {
    static func box(_ b: ByteView, at i: Int) -> ISOBox? {
        guard let size32 = b.u32(i), let type = b.fourCC(i + 4) else { return nil }
        switch size32 {
        case 0: return ISOBox(type: type, start: i, headerSize: 8, size: nil)
        case 1:
            guard let large = b.u64(i + 8), large >= 16, large <= UInt64(Int64.max) else { return nil }
            return ISOBox(type: type, start: i, headerSize: 16, size: Int64(large))
        case 2..<8: return nil
        default: return ISOBox(type: type, start: i, headerSize: 8, size: Int64(size32))
        }
    }

    /// Child boxes between `start` and `end` (exclusive), within the bytes given.
    static func children(_ b: ByteView, from start: Int, to end: Int) -> [ISOBox] {
        var result: [ISOBox] = []
        var i = start
        let limit = min(end, b.count)
        while i + 8 <= limit, result.count < 512, let box = box(b, at: i) {
            result.append(box)
            guard let size = box.size, size <= Int64(limit - i) else { break }
            i += Int(size)
        }
        return result
    }

    static func end(_ box: ISOBox, within limit: Int) -> Int {
        guard let size = box.size, size <= Int64(limit - box.start) else { return limit }
        return box.start + Int(size)
    }

    static func isISOBMFF(_ b: ByteView) -> Bool { b.fourCC(4) == "ftyp" }
}

/// Where a HEIF file keeps its thumbnail and EXIF items.
struct HEIFLayout: Equatable, Sendable {
    var thumbnail: [FileExtent]
    var exif: [FileExtent]
}

enum HEIFReader {
    static func isHEIF(_ b: ByteView) -> Bool {
        guard ISOBoxes.isISOBMFF(b), let major = b.fourCC(8) else { return false }
        let brands: Set<String> = ["heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1", "avif", "avis"]
        if brands.contains(major) { return true }
        guard let size = b.u32(0), size > 16 else { return false }
        return stride(from: 16, to: min(size, b.count) - 3, by: 4).contains { b.fourCC($0).map(brands.contains) ?? false }
    }

    /// The top-level meta box, in file offsets, when its header is in `bytes`.
    static func metaExtent(_ bytes: [UInt8]) -> FileExtent? {
        let b = ByteView(bytes)
        for box in ISOBoxes.children(b, from: 0, to: b.count) where box.type == "meta" {
            return box.size.map { FileExtent(offset: Int64(box.start), length: $0) }
        }
        return nil
    }

    /// `bytes` start at the beginning of the file and hold the meta box.
    static func parse(_ bytes: [UInt8]) -> HEIFLayout? {
        let b = ByteView(bytes)
        guard let meta = ISOBoxes.children(b, from: 0, to: b.count).first(where: { $0.type == "meta" }) else { return nil }
        let metaEnd = ISOBoxes.end(meta, within: b.count)
        var types: [Int: String] = [:]
        var thumbnails: [Int] = []
        var locations: [Int: [FileExtent]] = [:]
        for child in ISOBoxes.children(b, from: meta.contentStart + 4, to: metaEnd) {
            let end = ISOBoxes.end(child, within: metaEnd)
            let c = child.contentStart
            guard let version = b[c] else { continue }
            switch child.type {
            case "iinf":
                let first = c + 4 + (version == 0 ? 2 : 4)
                for entry in ISOBoxes.children(b, from: first, to: end) where entry.type == "infe" {
                    let e = entry.contentStart
                    guard let v = b[e], v >= 2 else { continue }
                    let id = v == 2 ? b.u16(e + 4) : b.u32(e + 4)
                    let typeAt = e + 4 + (v == 2 ? 2 : 4) + 2
                    if let id, let type = b.fourCC(typeAt) { types[id] = type }
                }
            case "iref":
                let wide = version != 0
                for reference in ISOBoxes.children(b, from: c + 4, to: end) where reference.type == "thmb" {
                    let r = reference.contentStart
                    if let from = wide ? b.u32(r) : b.u16(r) { thumbnails.append(from) }
                }
            case "iloc":
                locations = iloc(b, at: c, version: Int(version), end: end)
            default:
                break
            }
        }
        let thumbnail = thumbnails.first { locations[$0] != nil }.flatMap { locations[$0] } ?? []
        let exif = types.first { $0.value == "Exif" }.flatMap { locations[$0.key] } ?? []
        return HEIFLayout(thumbnail: thumbnail, exif: exif)
    }

    private static func iloc(_ b: ByteView, at c: Int, version: Int, end: Int) -> [Int: [FileExtent]] {
        guard let sizes = b[c + 4], let sizes2 = b[c + 5] else { return [:] }
        let offsetSize = Int(sizes >> 4), lengthSize = Int(sizes & 0x0F)
        let baseSize = Int(sizes2 >> 4), indexSize = version == 1 || version == 2 ? Int(sizes2 & 0x0F) : 0
        var i = c + 6
        guard let count = version < 2 ? b.u16(i) : b.u32(i) else { return [:] }
        i += version < 2 ? 2 : 4
        var result: [Int: [FileExtent]] = [:]
        for _ in 0..<min(count, 4096) {
            guard i < end, let id = version < 2 ? b.u16(i) : b.u32(i) else { break }
            i += version < 2 ? 2 : 4
            var method = 0
            if version == 1 || version == 2 {
                guard let raw = b.u16(i) else { break }
                method = raw & 0x0F
                i += 2
            }
            i += 2 // data_reference_index
            guard let baseOffset = b.uint(i, size: baseSize) else { break }
            i += baseSize
            guard let extents = b.u16(i) else { break }
            i += 2
            var spans: [FileExtent] = []
            for _ in 0..<extents {
                i += indexSize
                guard let offset = b.uint(i, size: offsetSize), let length = b.uint(i + offsetSize, size: lengthSize) else { return result }
                i += offsetSize + lengthSize
                spans.append(FileExtent(offset: baseOffset + offset, length: length))
            }
            if method == 0, !spans.isEmpty, spans.allSatisfy({ $0.length > 0 }) { result[id] = spans }
        }
        return result
    }
}

// MARK: - Audio tags

struct AudioTags: Equatable, Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var track: Int?
    var disc: Int?
    var year: Int?
    var duration: Double?
    var artwork: Data?

    /// APIC and FLAC PICTURE share their type codes. Keep a small, stable
    /// shortlist so an undecodable first cover doesn't hide the next one.
    /// MP4 covr doesn't declare a role. Never retain a link as a candidate.
    struct Picture: Equatable, Sendable {
        let type: Int
        let data: Data

        var priority: Int {
            switch type {
            case 3: 0       // front
            case 0: 1       // unspecified
            case 4: 2       // back
            case 1, 2: 4    // file icons
            default: 3
            }
        }
    }

    static let pictureLimit = 4
    var pictures: [Picture] = []

    mutating func addPicture(_ picture: Picture) {
        guard (0...20).contains(picture.type), !picture.data.isEmpty, picture.data.count <= MediaLimits.perFileBudget else { return }
        let index = pictures.firstIndex { $0.priority > picture.priority } ?? pictures.count
        guard index < Self.pictureLimit else { return }
        pictures.insert(picture, at: index)
        if pictures.count > Self.pictureLimit { pictures.removeLast() }
    }

    /// Keep the single-image API for the catalog. Only inspect properties;
    /// playback can also try the next candidate if actual decoding fails.
    mutating func selectArtwork() {
        artwork = pictures.first { MusicArtwork.hasUsableDimensions($0.data) }?.data
    }

    /// Fills what this lacks from `other`.
    func merged(with other: AudioTags) -> AudioTags {
        var result = AudioTags(
            title: title ?? other.title, artist: artist ?? other.artist, album: album ?? other.album,
            albumArtist: albumArtist ?? other.albumArtist, track: track ?? other.track, disc: disc ?? other.disc,
            year: year ?? other.year, duration: duration ?? other.duration, artwork: artwork ?? other.artwork
        )
        result.pictures = pictures
        for picture in other.pictures { result.addPicture(picture) }
        if artwork != nil, other.artwork != nil, !result.pictures.isEmpty { result.selectArtwork() }
        return result
    }

    static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{0}")))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// "3/12" → 3.
    static func leadingNumber(_ value: String?) -> Int? {
        guard let value else { return nil }
        let digits = value.trimmingCharacters(in: .whitespaces).prefix { $0.isASCII && $0.isNumber }
        return Int(digits).flatMap { $0 > 0 ? $0 : nil }
    }

    static func year(_ value: String?) -> Int? {
        guard let value, value.count >= 4, let year = Int(value.prefix(4)), (1000...9999).contains(year) else { return nil }
        return year
    }
}

enum ID3Reader {
    static func isID3(_ b: ByteView) -> Bool { b.slice(0, 3) == Array("ID3".utf8) }

    /// Whole tag length including header and footer, from its 10-byte header.
    static func tagSize(_ bytes: [UInt8]) -> Int? {
        let b = ByteView(bytes)
        guard isID3(b), let flags = b[5], let size = b.syncsafe(6) else { return nil }
        return 10 + size + (flags & 0x10 != 0 ? 10 : 0)
    }

    /// `bytes` start at "ID3". A tag cut short by the read keeps the frames before the cut.
    static func parse(_ bytes: [UInt8]) -> AudioTags {
        let header = ByteView(bytes)
        guard isID3(header), let major = header[3], (2...4).contains(major), let flags = header[5], let size = header.syncsafe(6) else { return AudioTags() }
        var body = Array(bytes.dropFirst(10).prefix(size))
        if flags & 0x80 != 0, major < 4 { body = removeUnsynchronisation(body) }
        let b = ByteView(body)
        var i = 0
        if flags & 0x40 != 0, major >= 3 {
            if major == 3, let extended = b.u32(0) { i = 4 + extended }
            if major == 4, let extended = b.syncsafe(0) { i = extended }
        }
        var tags = AudioTags()
        let idLength = major == 2 ? 3 : 4
        let headerLength = major == 2 ? 6 : 10
        while i + headerLength <= b.count, !Task.isCancelled {
            guard let idBytes = b.slice(i, idLength), idBytes[0] != 0, let id = String(bytes: idBytes, encoding: .ascii) else { break }
            let frameSize: Int?
            switch major {
            case 2: frameSize = b.u24(i + 3)
            case 3: frameSize = b.u32(i + 4)
            default: frameSize = b.syncsafe(i + 4) ?? b.u32(i + 4)
            }
            guard let frameSize, frameSize > 0 else { break }
            let start = i + headerLength
            i = start + frameSize
            guard var frame = b.slice(start, min(frameSize, b.count - start)) else { break }
            if major >= 3, let format = b[start - 1] {
                let compressed = major == 3 ? format & 0x80 != 0 : format & 0x08 != 0
                let encrypted = major == 3 ? format & 0x40 != 0 : format & 0x04 != 0
                if compressed || encrypted { continue }
                if major == 3, format & 0x20 != 0 { frame = Array(frame.dropFirst()) }
                if major == 4 {
                    if format & 0x01 != 0 { frame = Array(frame.dropFirst(4)) }
                    if format & 0x02 != 0 { frame = removeUnsynchronisation(frame) }
                }
            }
            guard frameSize <= b.count - start || id == "APIC" || id == "PIC" else { break }
            switch id {
            case "TIT2", "TT2": tags.title = tags.title ?? text(frame)
            case "TPE1", "TP1": tags.artist = tags.artist ?? text(frame)
            case "TALB", "TAL": tags.album = tags.album ?? text(frame)
            case "TPE2", "TP2": tags.albumArtist = tags.albumArtist ?? text(frame)
            case "TRCK", "TRK": tags.track = tags.track ?? AudioTags.leadingNumber(text(frame))
            case "TPOS", "TPA": tags.disc = tags.disc ?? AudioTags.leadingNumber(text(frame))
            case "TDRC", "TYER", "TYE", "TDOR": tags.year = tags.year ?? AudioTags.year(text(frame))
            case "APIC", "PIC":
                // A picture cut off by the read is dropped, never shown half-decoded.
                if frameSize <= b.count - start, let picture = picture(frame, v22: id == "PIC") { tags.addPicture(picture) }
            default: break
            }
        }
        tags.selectArtwork()
        return tags
    }

    static func removeUnsynchronisation(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var previous: UInt8 = 0
        for byte in bytes {
            if !(previous == 0xFF && byte == 0x00) { result.append(byte) }
            previous = byte
        }
        return result
    }

    static func text(_ frame: [UInt8]) -> String? {
        guard let encoding = frame.first else { return nil }
        let (value, _) = string(Array(frame.dropFirst()), encoding: encoding)
        return AudioTags.cleaned(value)
    }

    /// Decodes up to the encoding's terminator; returns the text and the bytes used.
    static func string(_ bytes: [UInt8], encoding: UInt8) -> (String?, Int) {
        let wide = encoding == 1 || encoding == 2
        var end = bytes.count
        var used = bytes.count
        if wide {
            var k = 0
            while k + 1 < bytes.count {
                if bytes[k] == 0 && bytes[k + 1] == 0 { end = k; used = k + 2; break }
                k += 2
            }
        } else if let zero = bytes.firstIndex(of: 0) {
            end = zero; used = zero + 1
        }
        let raw = Array(bytes[0..<end])
        let value: String?
        switch encoding {
        case 0: value = String(bytes: raw, encoding: .isoLatin1)
        case 1:
            if raw.starts(with: [0xFF, 0xFE]) { value = String(bytes: raw.dropFirst(2), encoding: .utf16LittleEndian) }
            else if raw.starts(with: [0xFE, 0xFF]) { value = String(bytes: raw.dropFirst(2), encoding: .utf16BigEndian) }
            else { value = String(bytes: raw, encoding: .utf16LittleEndian) }
        case 2: value = String(bytes: raw, encoding: .utf16BigEndian)
        default: value = String(bytes: raw, encoding: .utf8)
        }
        return (value, used)
    }

    private static func picture(_ frame: [UInt8], v22: Bool) -> AudioTags.Picture? {
        guard let encoding = frame.first, encoding <= 3 else { return nil }
        var i = 1
        if v22 {
            guard frame.count >= 4, !frame[1..<4].elementsEqual("-->".utf8) else { return nil }
            i += 3
        } else {
            guard let zero = frame[i...].firstIndex(of: 0), !frame[i..<zero].elementsEqual("-->".utf8) else { return nil }
            i = zero + 1
        }
        guard i < frame.count else { return nil }
        let type = frame[i]
        i += 1
        // The description is not displayed. Skip its aligned terminator
        // without allocating or interpreting the rest of the picture as text.
        if encoding == 1 || encoding == 2 {
            while i + 1 < frame.count, frame[i] != 0 || frame[i + 1] != 0 { i += 2 }
            i += 2
        } else {
            guard let zero = frame[i...].firstIndex(of: 0) else { return nil }
            i = zero + 1
        }
        guard i < frame.count else { return nil }
        return AudioTags.Picture(type: Int(type), data: Data(frame[i...]))
    }
}

/// MP3 duration from the first frame: Xing/Info or VBRI frame counts, else
/// the constant bitrate over the audio's byte length.
enum MPEGAudioReader {
    private static let bitrates: [[Int]] = [
        [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448], // MPEG-1 Layer I
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],    // MPEG-1 Layer II
        [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],     // MPEG-1 Layer III
        [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],    // MPEG-2/2.5 Layer I
        [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],         // MPEG-2/2.5 Layer II/III
    ]

    struct Frame { var bitrate: Int; var sampleRate: Int; var samples: Int; var length: Int; var mpeg1: Bool; var mono: Bool }

    static func frame(_ b: ByteView, at p: Int) -> Frame? {
        guard b[p] == 0xFF, let b1 = b[p + 1], b1 & 0xE0 == 0xE0, let b2 = b[p + 2], let b3 = b[p + 3] else { return nil }
        let version = Int(b1 >> 3) & 3, layer = Int(b1 >> 1) & 3
        let bitrateIndex = Int(b2 >> 4), rateIndex = Int(b2 >> 2) & 3
        guard version != 1, layer != 0, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }
        let mpeg1 = version == 3
        let table = mpeg1 ? (3 - layer) : (layer == 3 ? 3 : 4)
        let bitrate = bitrates[table][bitrateIndex] * 1000
        let rates = mpeg1 ? [44100, 48000, 32000] : (version == 2 ? [22050, 24000, 16000] : [11025, 12000, 8000])
        let sampleRate = rates[rateIndex]
        let padding = Int(b2 >> 1) & 1
        let samples = layer == 3 ? 384 : (layer == 2 || mpeg1 ? 1152 : 576)
        let length = layer == 3 ? (12 * bitrate / sampleRate + padding) * 4 : samples / 8 * bitrate / sampleRate + padding
        return Frame(bitrate: bitrate, sampleRate: sampleRate, samples: samples, length: length, mpeg1: mpeg1, mono: b3 >> 6 == 3)
    }

    /// `bytes` start at file offset 0; audio begins at `audioStart`.
    static func duration(_ bytes: [UInt8], audioStart: Int, fileSize: Int64?) -> Double? {
        let b = ByteView(bytes)
        var p = audioStart
        let searchEnd = min(b.count - 4, audioStart + 64 * 1024)
        var found: Frame?
        while p < searchEnd {
            if let candidate = frame(b, at: p), candidate.length > 4 {
                // A second header right after confirms this isn't stray 0xFF data.
                let next = p + candidate.length
                if next + 4 > b.count || frame(b, at: next) != nil { found = candidate; break }
            }
            p += 1
        }
        guard let found else { return nil }
        let side = found.mpeg1 ? (found.mono ? 17 : 32) : (found.mono ? 9 : 17)
        let xing = p + 4 + side
        if let tag = b.fourCC(xing), tag == "Xing" || tag == "Info", let flags = b.u32(xing + 4), flags & 1 != 0, let frames = b.u32(xing + 8), frames > 0 {
            return Double(frames * found.samples) / Double(found.sampleRate)
        }
        if b.fourCC(p + 36) == "VBRI", let frames = b.u32(p + 36 + 14), frames > 0 {
            return Double(frames * found.samples) / Double(found.sampleRate)
        }
        guard let fileSize, fileSize > Int64(p) else { return nil }
        return Double(fileSize - Int64(p)) * 8 / Double(found.bitrate)
    }
}

enum MP4TagReader {
    /// `bytes` hold a whole or truncated moov box starting at index 0.
    static func parseMoov(_ bytes: [UInt8]) -> AudioTags {
        let b = ByteView(bytes)
        var tags = AudioTags()
        guard let moov = ISOBoxes.box(b, at: 0), moov.type == "moov" else { return tags }
        let moovEnd = ISOBoxes.end(moov, within: b.count)
        for child in ISOBoxes.children(b, from: moov.contentStart, to: moovEnd) {
            let end = ISOBoxes.end(child, within: moovEnd)
            switch child.type {
            case "mvhd":
                let c = child.contentStart
                guard let version = b[c] else { break }
                let scale = version == 1 ? b.u32(c + 20) : b.u32(c + 12)
                let length: UInt64? = version == 1 ? b.u64(c + 24) : b.u32(c + 16).map(UInt64.init)
                if let scale, scale > 0, let length, length > 0, length != UInt64(UInt32.max) {
                    tags.duration = Double(length) / Double(scale)
                }
            case "udta":
                for meta in ISOBoxes.children(b, from: child.contentStart, to: end) where meta.type == "meta" {
                    tags = tags.merged(with: parseMeta(b, meta, within: end))
                }
            case "meta":
                tags = tags.merged(with: parseMeta(b, child, within: moovEnd))
            default: break
            }
        }
        tags.selectArtwork()
        return tags
    }

    private static func parseMeta(_ b: ByteView, _ meta: ISOBox, within limit: Int) -> AudioTags {
        let end = ISOBoxes.end(meta, within: limit)
        // ISO meta is a full box; QuickTime's isn't. The hdlr child tells which.
        let first = b.fourCC(meta.contentStart + 4) == "hdlr" ? meta.contentStart : meta.contentStart + 4
        var tags = AudioTags()
        for list in ISOBoxes.children(b, from: first, to: end) where list.type == "ilst" {
            let listEnd = ISOBoxes.end(list, within: end)
            for item in ISOBoxes.children(b, from: list.contentStart, to: listEnd) {
                guard !Task.isCancelled else { return tags }
                let itemEnd = ISOBoxes.end(item, within: listEnd)
                let fields = ISOBoxes.children(b, from: item.contentStart, to: itemEnd)
                if item.type == "covr" {
                    // There can be multiple data atoms in one cover item.
                    for data in fields where data.type == "data" {
                        guard let size = data.size, size <= Int64(itemEnd - data.start),
                              size > Int64(data.headerSize + 8), let kind = b.u32(data.contentStart),
                              [0, 13, 14, 27].contains(kind & 0xFFFFFF) else { continue }
                        let start = data.contentStart + 8
                        let payload = Data(b.bytes[start..<(data.start + Int(size))])
                        tags.addPicture(.init(type: 0, data: payload))
                    }
                    continue
                }
                guard let data = fields.first(where: { $0.type == "data" }),
                      let size = data.size, size <= Int64(itemEnd - data.start) else { continue }
                let payloadStart = data.contentStart + 8
                guard let payload = b.slice(payloadStart, data.start + Int(size) - payloadStart) else { continue }
                let text = { AudioTags.cleaned(String(bytes: payload, encoding: .utf8)) }
                switch item.type {
                case "\u{A9}nam": tags.title = tags.title ?? text()
                case "\u{A9}ART": tags.artist = tags.artist ?? text()
                case "\u{A9}alb": tags.album = tags.album ?? text()
                case "aART": tags.albumArtist = tags.albumArtist ?? text()
                case "\u{A9}day": tags.year = tags.year ?? AudioTags.year(text())
                case "trkn": tags.track = tags.track ?? ByteView(payload).u16(2).flatMap { $0 > 0 ? $0 : nil }
                case "disk": tags.disc = tags.disc ?? ByteView(payload).u16(2).flatMap { $0 > 0 ? $0 : nil }
                default: break
                }
            }
        }
        return tags
    }
}

enum FLACReader {
    static func isFLAC(_ b: ByteView, at i: Int = 0) -> Bool { b.slice(i, 4) == Array("fLaC".utf8) }

    /// Tags from metadata blocks starting at "fLaC" (`start`). `neededEnd` is the
    /// end of the first block the bytes cut short, if any.
    static func parse(_ bytes: [UInt8], start: Int = 0) -> (tags: AudioTags, neededEnd: Int?) {
        let b = ByteView(bytes)
        var tags = AudioTags()
        guard isFLAC(b, at: start) else { return (tags, nil) }
        var i = start + 4
        var neededEnd: Int?
        for _ in 0..<128 {
            guard !Task.isCancelled else { return (AudioTags(), nil) }
            guard let header = b[i], let length = b.u24(i + 1) else { neededEnd = i + 4; break }
            let body = i + 4
            guard body + length <= b.count else { neededEnd = body + length; break }
            switch header & 0x7F {
            case 0:
                if length >= 18, let packed = b.u64(body + 10) {
                    let rate = Int(packed >> 44), total = packed & 0xF_FFFF_FFFF
                    if rate > 0, total > 0 { tags.duration = Double(total) / Double(rate) }
                }
            case 4:
                tags = tags.merged(with: vorbisComments(b, at: body, end: body + length))
            case 6:
                if let picture = picture(b, at: body, end: body + length) { tags.addPicture(picture) }
            default: break
            }
            if header & 0x80 != 0 { break }
            i = body + length
        }
        tags.selectArtwork()
        return (tags, neededEnd)
    }

    static func vorbisComments(_ b: ByteView, at start: Int, end: Int) -> AudioTags {
        var tags = AudioTags()
        guard let vendor = b.u32(start, little: true), let count = b.u32(start + 4 + vendor, little: true) else { return tags }
        var i = start + 8 + vendor
        for _ in 0..<min(count, 1024) {
            guard let length = b.u32(i, little: true), i + 4 + length <= end, let raw = b.slice(i + 4, length) else { break }
            i += 4 + length
            guard let comment = String(bytes: raw, encoding: .utf8), let equals = comment.firstIndex(of: "=") else { continue }
            let key = comment[..<equals].uppercased()
            let value = AudioTags.cleaned(String(comment[comment.index(after: equals)...]))
            switch key {
            case "TITLE": tags.title = tags.title ?? value
            case "ARTIST": tags.artist = tags.artist ?? value
            case "ALBUM": tags.album = tags.album ?? value
            case "ALBUMARTIST", "ALBUM ARTIST": tags.albumArtist = tags.albumArtist ?? value
            case "TRACKNUMBER": tags.track = tags.track ?? AudioTags.leadingNumber(value)
            case "DISCNUMBER": tags.disc = tags.disc ?? AudioTags.leadingNumber(value)
            case "DATE", "YEAR": tags.year = tags.year ?? AudioTags.year(value)
            default: break
            }
        }
        return tags
    }

    private static func picture(_ b: ByteView, at start: Int, end: Int) -> AudioTags.Picture? {
        // Every length is relative to this block, never to the rest of the
        // header. A broken block must not borrow bytes from the next one.
        guard end - start >= 32, let type = b.u32(start), type <= 20,
              let mimeLength = b.u32(start + 4), mimeLength <= min(255, end - start - 32),
              let mime = b.slice(start + 8, mimeLength), mime.allSatisfy({ (0x21...0x7e).contains($0) }),
              let mediaType = String(bytes: mime, encoding: .ascii), mediaType.lowercased().hasPrefix("image/"),
              mimeLength > 6 else { return nil } // excludes --> links
        let descriptionAt = start + 8 + mimeLength
        guard let description = b.u32(descriptionAt), description <= end - descriptionAt - 24 else { return nil }
        let dimensions = descriptionAt + 4 + description
        // Zero means unspecified. The encoded image is independently checked
        // before decoding; declarations alone are never trusted.
        guard let width = b.u32(dimensions), let height = b.u32(dimensions + 4),
              MusicArtwork.withinDimensionLimits(width: width, height: height),
              let length = b.u32(dimensions + 16), length > 0, length <= MediaLimits.perFileBudget,
              length == end - dimensions - 20 else { return nil }
        return AudioTags.Picture(type: type, data: Data(b.bytes[(dimensions + 20)..<end]))
    }
}
