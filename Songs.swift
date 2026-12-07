// Better Rocksmith - Songs tab: the song library (the game's dlc folder plus
// the songs in songs.psarc), the PC-to-Mac converter and the song editor.
//
// Each song is a .psarc file. Its index (TOC) is AES encrypted with a key the
// community published long ago; the files inside are zlib blocks. From each
// song we read only small parts: the manifests (JSON, the same data the game
// reads), toolkit.version (only custom songs have it) and the album art (DDS,
// which macOS's ImageIO decodes). Reading never changes a song file; only
// Save in the edit form does. What was read is cached, so the tab opens
// instantly next time.

import SwiftUI
import AppKit
import CommonCrypto
import Compression
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Crypto and zlib helpers

enum Bytes {
    static func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    static func be(_ b: [UInt8], _ o: Int, _ n: Int) -> Int {
        var v = 0
        for k in 0..<n { v = v << 8 | Int(b[o + k]) }
        return v
    }

    static func putBE(_ v: Int, _ n: Int) -> [UInt8] {
        (0..<n).map { UInt8((v >> (8 * (n - 1 - $0))) & 0xFF) }
    }

    /// AES-256 in CFB (PSARC index) or CTR (SNG song data) mode.
    static func aes(_ data: [UInt8], key: [UInt8], iv: [UInt8], ctr: Bool, encrypt: Bool) throws -> [UInt8] {
        let padded = ctr ? data : data + [UInt8](repeating: 0, count: (16 - data.count % 16) % 16)
        var ref: CCCryptorRef?
        guard CCCryptorCreateWithMode(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCMode(ctr ? kCCModeCTR : kCCModeCFB),
                                      CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding), iv, key, key.count,
                                      nil, 0, 0, CCModeOptions(ctr ? kCCModeOptionCTR_BE : 0), &ref) == kCCSuccess,
              let ref else { throw PsarcError.crypto }
        defer { CCCryptorRelease(ref) }
        var out = [UInt8](repeating: 0, count: padded.count)
        var moved = 0
        guard CCCryptorUpdate(ref, padded, padded.count, &out, out.count, &moved) == kCCSuccess else { throw PsarcError.crypto }
        return Array(out.prefix(data.count))
    }

    /// zlib stream (2-byte header + deflate) to exactly `size` bytes, or nil.
    static func inflate(_ z: ArraySlice<UInt8>, size: Int) -> [UInt8]? {
        guard z.count > 2, size > 0 else { return nil }
        var out = [UInt8](repeating: 0, count: size)
        let body = Array(z.dropFirst(2))
        let n = body.withUnsafeBufferPointer { compression_decode_buffer(&out, size, $0.baseAddress!, body.count, nil, COMPRESSION_ZLIB) }
        return n == size ? out : nil
    }

    /// zlib stream: header, deflate data, Adler-32.
    static func deflate(_ data: ArraySlice<UInt8>) -> [UInt8]? {
        let src = Array(data)
        guard !src.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: src.count + 64)
        let n = src.withUnsafeBufferPointer { compression_encode_buffer(&out, out.count, $0.baseAddress!, src.count, nil, COMPRESSION_ZLIB) }
        guard n > 0 else { return nil }
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in src { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        let adler = b << 16 | a
        return [0x78, 0xDA] + out.prefix(n) + putBE(Int(adler), 4)
    }
}

// MARK: - PSARC reader

enum PsarcError: Error { case format, crypto, read }

final class PsarcFile {
    static let key = Bytes.hex("C53DB23870A1A2F71CAE64061FDD0E1157309DC85204D4C5BFDF25090DF2572C")

    private(set) var names: [String] = []
    let entry0Hash: [UInt8]
    private let fh: FileHandle
    private let blockSize: Int
    private let entries: [(block: Int, length: Int, offset: Int)]
    private let blockSizes: [Int]

    init(url: URL) throws {
        fh = try FileHandle(forReadingFrom: url)
        let head = try Self.bytes(fh, at: 0, count: 32)
        guard head.count == 32, Array(head[0..<4]) == Array("PSAR".utf8), Array(head[8..<12]) == Array("zlib".utf8) else { throw PsarcError.format }
        let tocLen = Bytes.be(head, 12, 4), esz = Bytes.be(head, 16, 4), n = Bytes.be(head, 20, 4)
        let bs = Bytes.be(head, 24, 4), flags = Bytes.be(head, 28, 4)
        guard tocLen > 32, esz >= 30, n > 0, bs > 0, n * esz <= tocLen - 32 else { throw PsarcError.format }
        var toc = try Self.bytes(fh, at: 32, count: tocLen - 32)
        guard toc.count == tocLen - 32 else { throw PsarcError.read }
        if flags & 4 != 0 { toc = try Bytes.aes(toc, key: Self.key, iv: [UInt8](repeating: 0, count: 16), ctr: false, encrypt: false) }
        let width = bs <= 0x10000 ? 2 : (bs <= 0x1000000 ? 3 : 4)        // bytes per block-size entry
        var ents: [(Int, Int, Int)] = []
        for i in 0..<n {
            let o = i * esz
            ents.append((Bytes.be(toc, o + 16, 4), Bytes.be(toc, o + 20, 5), Bytes.be(toc, o + 25, 5)))
        }
        var sizes: [Int] = []
        var p = n * esz
        while p + width <= toc.count { sizes.append(Bytes.be(toc, p, width)); p += width }
        entry0Hash = Array(toc[0..<16])
        blockSize = bs
        entries = ents.map { (block: $0.0, length: $0.1, offset: $0.2) }
        blockSizes = sizes
        let list = try read(index: 0)
        names = String(decoding: list, as: UTF8.self).components(separatedBy: "\n")
    }

    deinit { try? fh.close() }

    /// Contents of the file `name` (as listed in `names`).
    func data(_ name: String) -> Data? {
        guard let i = names.firstIndex(of: name) else { return nil }
        return try? read(index: i + 1)
    }

    private func read(index i: Int) throws -> Data {
        guard i < entries.count else { throw PsarcError.format }
        let e = entries[i]
        var out = Data()
        out.reserveCapacity(e.length)
        var pos = e.offset, bi = e.block
        while out.count < e.length {
            guard bi < blockSizes.count else { throw PsarcError.format }
            let want = min(blockSize, e.length - out.count)
            let z = blockSizes[bi] == 0 ? blockSize : blockSizes[bi]
            let blk = try Self.bytes(fh, at: pos, count: z)
            guard blk.count == z else { throw PsarcError.read }
            pos += z; bi += 1
            if z == want { out.append(contentsOf: blk) }
            else if let d = Bytes.inflate(blk[...], size: want) { out.append(contentsOf: d) }
            else { throw PsarcError.format }
        }
        return out
    }

    private static func bytes(_ fh: FileHandle, at offset: Int, count: Int) throws -> [UInt8] {
        try fh.seek(toOffset: UInt64(offset))
        return [UInt8](try fh.read(upToCount: count) ?? Data())
    }
}

// MARK: - PSARC writer

enum PsarcWriter {
    static let blockSize = 65536

    /// A PSARC 1.4 archive like the game's: zlib blocks of 64 KB, index
    /// encrypted, each file found by the MD5 of its path.
    static func build(_ files: [(name: String, data: Data)], entry0Hash: [UInt8]) throws -> Data {
        let all = [Data(files.map(\.name).joined(separator: "\n").utf8)] + files.map(\.data)
        var sizes: [Int] = []
        var blobs = Data()
        var entries: [(block: Int, length: Int, start: Int)] = []
        for d in all {
            let bytes = [UInt8](d)
            entries.append((sizes.count, bytes.count, blobs.count))
            var p = 0
            while p < bytes.count {
                let chunk = bytes[p..<min(p + blockSize, bytes.count)]
                if let z = Bytes.deflate(chunk), z.count < chunk.count {
                    blobs.append(contentsOf: z); sizes.append(z.count)
                } else {
                    blobs.append(contentsOf: chunk); sizes.append(chunk.count == blockSize ? 0 : chunk.count)
                }
                p += blockSize
            }
        }
        let tocLen = 32 + all.count * 30 + sizes.count * 2
        var toc: [UInt8] = []
        for (i, e) in entries.enumerated() {
            toc += i == 0 ? entry0Hash : Array(Insecure.MD5.hash(data: Data(files[i - 1].name.utf8)))
            toc += Bytes.putBE(e.block, 4) + Bytes.putBE(e.length, 5) + Bytes.putBE(tocLen + e.start, 5)
        }
        for s in sizes { toc += Bytes.putBE(s, 2) }
        let enc = try Bytes.aes(toc, key: PsarcFile.key, iv: [UInt8](repeating: 0, count: 16), ctr: false, encrypt: true)
        var head = Array("PSAR".utf8) + Bytes.putBE(0x0001_0004, 4) + Array("zlib".utf8)
        head += Bytes.putBE(tocLen, 4) + Bytes.putBE(30, 4) + Bytes.putBE(all.count, 4) + Bytes.putBE(blockSize, 4) + Bytes.putBE(4, 4)
        return Data(head + enc) + blobs
    }
}

// MARK: - PC to Mac conversion
//
// Worked out by comparing the PC and Mac files of the same official song: they
// differ only in (1) the folders songs/bin/generic and audio/windows, which are
// songs/bin/macos and audio/mac on Mac; (2) the song data (.sng), the same
// content encrypted with a per-platform key; (3) aggregategraph.nt, which tags
// files "dx9" on PC and "macos" on Mac. Audio, art and manifests are identical.
// The same steps as RS Convert (glebb) and pyrocksmith (0x0L).

enum SongConverter {
    enum Failure: LocalizedError {
        case unreadable, songData(String), check
        var errorDescription: String? {
            switch self {
            case .unreadable: return "the file couldn't be read"
            case .songData(let n): return "the song data (\(n)) couldn't be decrypted"
            case .check: return "the converted file didn't pass the check"
            }
        }
    }

    static let pcKey = Bytes.hex("CB648DF3D12A16BF71701414E69619EC171CCA5D2A142E3E59DE7ADDA18A3A30")
    static let macKey = Bytes.hex("9821330E34B91F70D0A48CBD625993126970CEA09192C0E6CDA676CC9838289D")

    /// Writes the Mac version of the PC song `src` to `dst`, then reads it back to check it.
    static func pcToMac(_ src: URL, to dst: URL) throws {
        guard let ps = try? PsarcFile(url: src) else { throw Failure.unreadable }
        var files: [(name: String, data: Data)] = []
        for name in ps.names where !name.isEmpty {
            guard var data = ps.data(name) else { throw Failure.unreadable }
            let newName = name.replacingOccurrences(of: "songs/bin/generic/", with: "songs/bin/macos/")
                .replacingOccurrences(of: "audio/windows/", with: "audio/mac/")
            if name.hasSuffix(".sng") { data = try sngToMac(data, name: (name as NSString).lastPathComponent) }
            else if name.hasSuffix("aggregategraph.nt") { data = graphToMac(data) }
            files.append((newName, data))
        }
        let out = try PsarcWriter.build(files, entry0Hash: ps.entry0Hash)
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".brs-converting-\(UUID().uuidString)")
        try out.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Check: every file reads back the same, and the song data opens with the Mac key.
        guard let back = try? PsarcFile(url: tmp), back.names == files.map(\.name) else { throw Failure.check }
        for f in files {
            guard back.data(f.name) == f.data else { throw Failure.check }
            if f.name.hasSuffix(".sng"), sngPayload([UInt8](f.data), key: macKey) == nil, isEncrypted([UInt8](f.data)) { throw Failure.check }
        }
        if FileManager.default.fileExists(atPath: dst.path) { try FileManager.default.removeItem(at: dst) }
        try FileManager.default.moveItem(at: tmp, to: dst)
    }

    /// SNG: magic 0x4A, flags, 16-byte IV, then AES-CTR data (size + zlib, then a signature).
    private static func isEncrypted(_ b: [UInt8]) -> Bool {
        b.count > 24 && b[0] == 0x4A && b[1] == 0 && b[4] & 1 == 1
    }

    private static func sngPayload(_ b: [UInt8], key: [UInt8]) -> [UInt8]? {
        guard isEncrypted(b), let plain = try? Bytes.aes(Array(b[24...]), key: key, iv: Array(b[8..<24]), ctr: true, encrypt: false),
              plain.count > 6, plain[4] == 0x78 else { return nil }
        let size = Int(plain[0]) | Int(plain[1]) << 8 | Int(plain[2]) << 16 | Int(plain[3]) << 24
        guard size > 0, size < 64 << 20 else { return nil }
        return Bytes.inflate(plain[4...], size: size)
    }

    private static func sngToMac(_ data: Data, name: String) throws -> Data {
        let b = [UInt8](data)
        guard isEncrypted(b) else { return data }                       // not encrypted: same on both
        if sngPayload(b, key: macKey) != nil { return data }            // already Mac
        guard sngPayload(b, key: pcKey) != nil else { throw Failure.songData(name) }
        let iv = Array(b[8..<24])
        let plain = try Bytes.aes(Array(b[24...]), key: pcKey, iv: iv, ctr: true, encrypt: false)
        let mac = try Bytes.aes(plain, key: macKey, iv: iv, ctr: true, encrypt: true)
        return Data(b[0..<24] + mac)
    }

    private static func graphToMac(_ data: Data) -> Data {
        var t = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "/songs/bin/generic", with: "/songs/bin/macos")
            .replacingOccurrences(of: "/audio/windows", with: "/audio/mac")
            .replacingOccurrences(of: "\"dx9\"", with: "\"macos\"")
        // Official Mac songs also tag each song-data file "macos".
        let nl = t.contains("\r\n") ? "\r\n" : "\n"
        let lines = t.components(separatedBy: nl)
        let tagged = Set(lines.filter { $0.hasSuffix("/tag> \"macos\".") }.compactMap { $0.split(separator: " ").first })
        let songData = lines.filter { $0.contains("/relpath> \"/songs/bin/macos/") }.compactMap { $0.split(separator: " ").first }
        let missing = songData.filter { !tagged.contains($0) }
        if !missing.isEmpty {
            let extra = missing.map { "\($0) <http://emergent.net/aweb/1.0/tag> \"macos\"." }.joined(separator: nl)
            t = t.hasSuffix(nl) ? t + extra + nl : t + nl + extra
        }
        return Data(t.utf8)
    }
}

// MARK: - Editing a custom song's details
//
// The game takes a song's title, artist, album and year from the manifests
// (manifests/…/*.json, one per part) and the header file (*.hsan) inside the
// .psarc. Editing changes just those values, as text, so everything else in the
// files stays byte for byte as it was. Only custom songs: official files are
// signed by Ubisoft.

struct SongDetails: Equatable {
    var title: String
    var artist: String
    var album: String
    var year: Int?
    var art: URL? = nil        // a new picture for the album art
}

enum SongEditor {
    enum Failure: LocalizedError {
        case unreadable, notOneSong, check, picture, noArt
        var errorDescription: String? {
            switch self {
            case .unreadable: return "the file couldn't be read"
            case .notOneSong: return "the file holds more than one song"
            case .check: return "the edited file didn't pass the check"
            case .picture: return "the picture couldn't be opened"
            case .noArt: return "this song has no album art to replace"
            }
        }
    }

    /// Rewrites the song file `url` with `new` (only the values that differ from `old`).
    static func save(_ url: URL, old: SongDetails, new: SongDetails) throws {
        guard let ps = try? PsarcFile(url: url) else { throw Failure.unreadable }
        var changes: [(key: String, value: Any)] = []
        if new.title != old.title { changes += [("SongName", new.title), ("SongNameSort", sortName(new.title))] }
        if new.artist != old.artist { changes += [("ArtistName", new.artist), ("ArtistNameSort", sortName(new.artist))] }
        if new.album != old.album { changes += [("AlbumName", new.album), ("AlbumNameSort", sortName(new.album))] }
        if new.year != old.year, let y = new.year { changes.append(("SongYear", y)) }
        let art = try new.art.map { try AlbumArtEncoder.dds(from: $0) }     // by size: 64, 128, 256
        guard !changes.isEmpty || art != nil else { return }
        var artReplaced = false

        var files: [(name: String, data: Data)] = []
        var keys = Set<String>()
        for name in ps.names where !name.isEmpty {
            guard var data = ps.data(name) else { throw Failure.unreadable }
            if (name.hasPrefix("manifests/") && name.hasSuffix(".json")) || name.hasSuffix(".hsan") {
                var text = String(decoding: data, as: UTF8.self)
                keys.formUnion(values(of: "SongKey", in: text))
                for c in changes { text = set(c.key, to: c.value, in: text) }
                data = Data(text.utf8)
            } else if let art, name.hasPrefix("gfxassets/album_art/"), name.hasSuffix(".dds"),
                      let size = name.split(separator: "_").last.flatMap({ Int($0.dropLast(4)) }), let d = art[size] {
                data = d
                artReplaced = true
            }
            files.append((name, data))
        }
        guard keys.count <= 1 else { throw Failure.notOneSong }
        if art != nil, !artReplaced { throw Failure.noArt }

        let out = try PsarcWriter.build(files, entry0Hash: ps.entry0Hash)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".brs-editing-\(UUID().uuidString)")
        try out.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let back = try? PsarcFile(url: tmp), back.names == ps.names else { throw Failure.check }
        for f in files where back.data(f.name) != f.data { throw Failure.check }
        // Swapped in whole: the file keeps its "added" date, and a game that has
        // the old file open keeps reading the old one.
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    /// How the song tools sort names: without a leading "The ".
    static func sortName(_ s: String) -> String {
        s.lowercased().hasPrefix("the ") ? String(s.dropFirst(4)) : s
    }

    private static let jsonString = #""(?:[^"\\]|\\.)*""#

    /// Every string value of `key` in the JSON `text`.
    private static func values(of key: String, in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "\"\(key)\"\\s*:\\s*(\(jsonString))") else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// Sets every `"key": value` in the JSON `text` (string or number), leaving the rest as it is.
    private static func set(_ key: String, to value: Any, in text: String) -> String {
        let literal: String
        if let n = value as? Int { literal = String(n) }
        else {
            let d = (try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
            literal = String(String(decoding: d, as: UTF8.self).dropFirst().dropLast())   // drop [ ]
        }
        let pattern = "(\"\(key)\"\\s*:\\s*)(?:\(jsonString)|-?\\d+(?:\\.\\d+)?|null)"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        return re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                           withTemplate: "$1" + NSRegularExpression.escapedTemplate(for: literal))
    }
}

// MARK: - Album art pictures
//
// Every song keeps its album art as three square DDS textures (64, 128 and 256
// px), compressed as DXT1 without mipmaps. Same header as the official songs.

enum AlbumArtEncoder {
    static let sizes = [64, 128, 256]

    /// The picture at `url`, cropped to a square from its center, as DDS files by size.
    static func dds(from url: URL) throws -> [Int: Data] {
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,     // photos the right way up
                                     kCGImageSourceThumbnailMaxPixelSize: 1024]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw SongEditor.Failure.picture }
        let side = min(img.width, img.height)
        guard side > 0, let square = img.cropping(to: CGRect(x: (img.width - side) / 2, y: (img.height - side) / 2, width: side, height: side))
        else { throw SongEditor.Failure.picture }
        var out: [Int: Data] = [:]
        for n in sizes {
            guard let px = pixels(square, n) else { throw SongEditor.Failure.picture }
            out[n] = Data(header(n) + bc1(px, n))
        }
        return out
    }

    /// RGBA pixels of `img` drawn at n x n, top row first, on black.
    private static func pixels(_ img: CGImage, _ n: Int) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: n, height: n))
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        return ok ? px : nil
    }

    private static func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8((v >> (8 * $0)) & 0xFF) } }

    /// DDS header: DXT1, n x n, no mipmaps (flags and caps as in the official songs).
    static func header(_ n: Int) -> [UInt8] {
        var h = Array("DDS ".utf8) + le(124, 4) + le(0x1007, 4) + le(n, 4) + le(n, 4)
        h += [UInt8](repeating: 0, count: 4 * 3 + 4 * 11)              // pitch, depth, mipmaps, reserved
        h += le(32, 4) + le(4, 4) + Array("DXT1".utf8) + [UInt8](repeating: 0, count: 20)   // pixel format
        h += le(0x1000, 4) + [UInt8](repeating: 0, count: 16)            // caps
        return h
    }

    /// DXT1 (BC1): each 4x4 block as two 5:6:5 colors and a 2-bit index per pixel.
    static func bc1(_ px: [UInt8], _ n: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(n * n / 2)
        var block = [SIMD3<Float>](repeating: .zero, count: 16)
        for by in stride(from: 0, to: n, by: 4) {
            for bx in stride(from: 0, to: n, by: 4) {
                for y in 0..<4 { for x in 0..<4 {
                    let i = ((by + y) * n + bx + x) * 4
                    block[y * 4 + x] = SIMD3(Float(px[i]), Float(px[i + 1]), Float(px[i + 2]))
                } }
                out += encode(block)
            }
        }
        return out
    }

    private static func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { (a * b).sum() }

    private static func encode(_ c: [SIMD3<Float>]) -> [UInt8] {
        // The line the block's colors spread along (main axis), ends slightly inset.
        let mean = c.reduce(.zero, +) / 16
        var xx: Float = 0, xy: Float = 0, xz: Float = 0, yy: Float = 0, yz: Float = 0, zz: Float = 0
        for p in c { let d = p - mean; xx += d.x * d.x; xy += d.x * d.y; xz += d.x * d.z; yy += d.y * d.y; yz += d.y * d.z; zz += d.z * d.z }
        var axis = SIMD3<Float>(1, 1, 1)
        for _ in 0..<8 {
            axis = SIMD3(xx * axis.x + xy * axis.y + xz * axis.z, xy * axis.x + yy * axis.y + yz * axis.z, xz * axis.x + yz * axis.y + zz * axis.z)
            let m = max(abs(axis.x), abs(axis.y), abs(axis.z))
            if m < 1e-6 { axis = SIMD3(1, 1, 1); break }
            axis /= m
        }
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        for p in c { let t = dot(p - mean, axis); lo = min(lo, t); hi = max(hi, t) }
        let len2 = max(dot(axis, axis), 1e-6)
        var a = mean + axis * (hi / len2), b = mean + axis * (lo / len2)
        let inset = (a - b) / 16
        a -= inset; b += inset
        var c0 = pack(a), c1 = pack(b)
        if c0 < c1 { swap(&c0, &c1) }
        if c0 == c1 { return le(c0, 2) + le(c1, 2) + [0, 0, 0, 0] }
        let p0 = unpack(c0), p1 = unpack(c1)
        let palette = [p0, p1, (2 * p0 + p1) / 3, (p0 + 2 * p1) / 3]
        var idx = 0
        for (i, p) in c.enumerated() {
            var best = 0, bestErr = Float.greatestFiniteMagnitude
            for k in 0..<4 { let d = p - palette[k]; let e = dot(d, d); if e < bestErr { bestErr = e; best = k } }
            idx |= best << (2 * i)
        }
        return le(c0, 2) + le(c1, 2) + le(idx, 4)
    }

    private static func pack(_ v: SIMD3<Float>) -> Int {
        func q(_ x: Float, _ m: Float) -> Int { Int((min(max(x, 0), 255) * m / 255).rounded()) }
        return q(v.x, 31) << 11 | q(v.y, 63) << 5 | q(v.z, 31)
    }

    private static func unpack(_ c: Int) -> SIMD3<Float> {
        let r = (c >> 11) & 31, g = (c >> 5) & 63, b = c & 31
        return SIMD3(Float(r << 3 | r >> 2), Float(g << 2 | g >> 4), Float(b << 3 | b >> 2))
    }
}

// MARK: - Songs

struct Arrangement: Codable, Hashable {
    var name: String          // Lead, Rhythm, Combo, Bass, Vocals, JVocals
    var path: String          // lead | rhythm | bass | vocals
    var bonus: Bool           // alternate arrangement
}

struct Song: Codable, Identifiable, Hashable {
    // From the file's contents (cached)
    var key = ""
    var title = ""
    var artist = ""
    var album = ""
    var titleSort = ""
    var artistSort = ""
    var year: Int?
    var length: Double = 0
    var arrangements: [Arrangement] = []
    var official = false
    var art: String?          // PNG in the cache folder
    var pack = false          // many songs in one file (the Rocksmith 1 compatibility file): not listed
    var baseGame = false      // comes with the game (songs.psarc in the game folder)
    var unreadable = false

    // From the file itself (filled on every scan)
    var id = ""
    var file = ""             // path inside the dlc folder
    var platform = "mac"      // mac | pc | other
    var added = Date.distantPast
    var duplicateOf: [String]?   // the other files with this same song

    var paths: Set<String> { Set(arrangements.map(\.path)) }
    var kind: SongKind { baseGame ? .game : official ? .dlc : .custom }

    var problem: String? {
        if unreadable { return "Better Rocksmith couldn't read this file." }
        if let d = duplicateOf {
            return d.count == 1
                ? "Another file has this same song (\(d[0]))."
                : "\(d.count) other files have this same song (\(d.joined(separator: ", ")))."
        }
        return nil
    }
}

// MARK: - Reading a song file

enum SongReader {
    /// What we show about the songs in one .psarc (usually one song).
    /// `baseGame`: the game's own songs.psarc (many songs, plus Ubisoft's test songs, which are skipped).
    static func read(_ url: URL, base: String, artDir: URL, baseGame: Bool = false) -> [Song] {
        guard let ps = try? PsarcFile(url: url) else { return [unreadable(base)] }

        // Custom songs carry toolkit.version (written by the song tools); official DLC doesn't,
        // and its files have short lowercase names like "bobmthre_m".
        let stem = base.lowercased().replacingOccurrences(of: #"_[mp]$"#, with: "", options: .regularExpression)
        let official = !ps.names.contains("toolkit.version") && stem.range(of: #"^[a-z0-9]+$"#, options: .regularExpression) != nil

        // Many songs in one file (the Rocksmith 1 compatibility file): not a song of its own.
        if !baseGame, let hsan = ps.names.first(where: { $0.hasSuffix(".hsan") }), let d = ps.data(hsan),
           let entries = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["Entries"] as? [String: Any] {
            let keys = Set(entries.values.compactMap { (($0 as? [String: Any])?["Attributes"] as? [String: Any])?["SongKey"] as? String })
            if keys.count > 5 { return [Song(key: stem, title: base, official: official, pack: true)] }
        }

        var songs: [String: Song] = [:]
        var order: [String] = []
        for name in ps.names where name.hasPrefix("manifests/") && name.hasSuffix(".json") {
            guard let d = ps.data(name),
                  let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let entries = json["Entries"] as? [String: Any] else { continue }
            for case let entry as [String: Any] in entries.values {
                guard let a = entry["Attributes"] as? [String: Any] else { continue }
                if baseGame, int(a["Shipping"]) == 0 { continue }      // Ubisoft's test songs
                let key = (a["SongKey"] as? String) ?? (a["DLCKey"] as? String) ?? base
                var s = songs[key] ?? Song(key: key)
                if songs[key] == nil { order.append(key) }
                if s.title.isEmpty, let t = a["SongName"] as? String {
                    s.title = t
                    s.artist = a["ArtistName"] as? String ?? ""
                    s.album = a["AlbumName"] as? String ?? ""
                    s.titleSort = (a["SongNameSort"] as? String ?? t).lowercased()
                    s.artistSort = (a["ArtistNameSort"] as? String ?? s.artist).lowercased()
                    s.year = int(a["SongYear"])
                    s.length = double(a["SongLength"]) ?? 0
                }
                if s.art == nil, let urn = a["AlbumArt"] as? String {
                    s.art = saveArt(ps, urn: urn, to: artDir, name: baseGame ? base + "_" + key : base)
                }
                let arrName = a["ArrangementName"] as? String ?? ""
                let props = a["ArrangementProperties"] as? [String: Any] ?? [:]
                var path = "vocals"
                if !arrName.lowercased().contains("vocals") {
                    if int(props["pathBass"]) == 1 || arrName == "Bass" { path = "bass" }
                    else if int(props["pathRhythm"]) == 1 || arrName == "Rhythm" { path = "rhythm" }
                    else { path = "lead" }
                }
                // Alternate parts: marked bonus, or not the representative one of their path.
                let bonus = int(props["bonusArr"]) == 1 || int(props["represent"]) == 0
                s.arrangements.append(Arrangement(name: arrName, path: path, bonus: bonus))
                songs[key] = s
            }
        }
        let rank = ["lead": 0, "rhythm": 1, "bass": 2, "vocals": 3]
        var out: [Song] = order.compactMap { songs[$0] }.map { s in
            var s = s
            s.arrangements.sort { (rank[$0.path] ?? 9, $0.bonus ? 1 : 0, $0.name) < (rank[$1.path] ?? 9, $1.bonus ? 1 : 0, $1.name) }
            s.official = official || baseGame
            s.baseGame = baseGame
            if s.title.isEmpty { s.title = base }
            return s
        }
        if out.isEmpty { out = [unreadable(base)] }
        return out
    }

    /// A file we couldn't read: listed last, by its file name.
    private static func unreadable(_ base: String) -> Song {
        Song(title: base, titleSort: "~" + base.lowercased(), artistSort: "~", unreadable: true)
    }

    private static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) ?? Double(s).map { Int($0) } }
        return nil
    }
    private static func double(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    /// Album art: the 128 px DDS (else 256 or 64) converted to PNG in the cache.
    private static func saveArt(_ ps: PsarcFile, urn: String, to dir: URL, name: String) -> String? {
        guard let stem = urn.split(separator: ":").last.map(String.init) else { return nil }
        for size in [128, 256, 64] {
            let entry = "gfxassets/album_art/\(stem)_\(size).dds"
            guard let dds = ps.data(entry),
                  let src = CGImageSourceCreateWithData(dds as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
            // The name changes with the picture, so an edited cover shows right away.
            let tag = Insecure.MD5.hash(data: dds).prefix(4).map { String(format: "%02x", $0) }.joined()
            let file = name.replacingOccurrences(of: "/", with: "_") + "_" + tag + ".png"
            let url = dir.appendingPathComponent(file)
            guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dst, img, nil)
            return CGImageDestinationFinalize(dst) ? file : nil
        }
        return nil
    }
}

// MARK: - Scanning the dlc folder (with a cache)

enum SongScanner {
    struct CacheEntry: Codable { var size: Int; var mtime: Double; var songs: [Song] }
    struct CacheFile: Codable { var version: Int; var entries: [String: CacheEntry] }
    static let cacheVersion = 6

    static var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local.brs.app/Songs", isDirectory: true)
    }

    /// "Song_m.disabled.psarc" -> ("Song_m", disabled: true)
    static func parse(_ fileName: String) -> (base: String, disabled: Bool)? {
        let l = fileName.lowercased()
        if l.hasSuffix(".disabled.psarc") { return (String(fileName.dropLast(".disabled.psarc".count)), true) }
        if l.hasSuffix(".psarc") { return (String(fileName.dropLast(".psarc".count)), false) }
        return nil
    }

    /// "Song_v1_p" -> "Song_v1_m"
    static func macName(_ base: String) -> String {
        base.lowercased().hasSuffix("_p") ? String(base.dropLast(2)) + "_m" : base + "_m"
    }

    static func scan(dlc: URL) -> [Song] {
        let fm = FileManager.default
        let artDir = cacheDir.appendingPathComponent("art", isDirectory: true)
        try? fm.createDirectory(at: artDir, withIntermediateDirectories: true)
        let indexURL = cacheDir.appendingPathComponent("index.json")
        var cache = (try? JSONDecoder().decode(CacheFile.self, from: Data(contentsOf: indexURL))) ?? CacheFile(version: cacheVersion, entries: [:])
        if cache.version != cacheVersion { cache = CacheFile(version: cacheVersion, entries: [:]) }
        var seen: [String: CacheEntry] = [:]

        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey, .isRegularFileKey]
        let dlcPath = dlc.standardizedFileURL.path
        var all: [Song] = []
        let walker = fm.enumerator(at: dlc, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let url = walker?.nextObject() as? URL {
            // Files turned off by other tools (Song_m.disabled.psarc) aren't listed: the game skips them.
            guard let (base, disabled) = parse(url.lastPathComponent), !disabled,
                  let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(dlcPath.count + 1))
            let dir = (rel as NSString).deletingLastPathComponent
            let cacheKey = (dir.isEmpty ? "" : dir + "/") + base
            let size = v.fileSize ?? 0
            let mtime = v.contentModificationDate?.timeIntervalSince1970 ?? 0
            var songs: [Song]
            if let c = cache.entries[cacheKey], c.size == size, c.mtime == mtime { songs = c.songs }
            else { songs = SongReader.read(url, base: (dir.isEmpty ? "" : dir + "_") + base, artDir: artDir) }
            seen[cacheKey] = CacheEntry(size: size, mtime: mtime, songs: songs)

            let lb = base.lowercased()
            for var s in songs where !s.pack {
                s.file = rel
                s.id = cacheKey + "#" + s.key
                s.platform = lb.hasSuffix("_m") ? "mac" : lb.hasSuffix("_p") ? "pc" : "other"
                s.added = v.addedToDirectoryDate ?? v.contentModificationDate ?? .distantPast
                all.append(s)
            }
        }
        // The songs that come with the game: songs.psarc, next to the dlc folder.
        let game = dlc.deletingLastPathComponent().appendingPathComponent("songs.psarc")
        if let v = try? game.resourceValues(forKeys: Set(keys)), v.isRegularFile == true {
            let size = v.fileSize ?? 0, mtime = v.contentModificationDate?.timeIntervalSince1970 ?? 0
            let cacheKey = "@songs.psarc"
            var songs: [Song]
            if let c = cache.entries[cacheKey], c.size == size, c.mtime == mtime { songs = c.songs }
            else { songs = SongReader.read(game, base: "game_songs", artDir: artDir, baseGame: true) }
            seen[cacheKey] = CacheEntry(size: size, mtime: mtime, songs: songs)
            for var s in songs where !s.unreadable {
                s.id = cacheKey + "#" + s.key
                all.append(s)
            }
        }

        if let data = try? JSONEncoder().encode(CacheFile(version: cacheVersion, entries: seen)) {
            try? data.write(to: indexURL, options: .atomic)
        }
        // Pictures no song uses anymore (old covers of edited songs, removed files).
        let used = Set(seen.values.flatMap { $0.songs.compactMap(\.art) })
        for f in (try? fm.contentsOfDirectory(atPath: artDir.path)) ?? [] where f.hasSuffix(".png") && !used.contains(f) {
            try? fm.removeItem(at: artDir.appendingPathComponent(f))
        }

        // PC files (_p) aren't listed: the Mac game ignores them. (Steam also puts
        // a PC twin next to each official DLC.)
        all.removeAll { $0.platform == "pc" }

        // Same song in more than one file that the game loads.
        // Any number of copies: each one lists all the others.
        var byKey: [String: [Int]] = [:]
        for i in all.indices where !all[i].baseGame && !all[i].unreadable {
            byKey[all[i].key.lowercased(), default: []].append(i)
        }
        for group in byKey.values where group.count > 1 {
            for i in group {
                all[i].duplicateOf = group.filter { $0 != i }.map { (all[$0].file as NSString).lastPathComponent }
            }
        }
        return all
    }

}

// MARK: - Library (state + actions), shared by the Install and Songs tabs

/// The kinds of song; each one is shown or hidden in the Songs tab.
enum SongKind: String, CaseIterable {
    case custom = "Custom", dlc = "DLC", game = "Game"     // saved names: keep them as they are
    var label: String {
        switch self {
        case .custom: return "Custom DLC"
        case .dlc: return "Official DLC"
        case .game: return "Original songs"
        }
    }
    var help: String {
        switch self {
        case .custom: return "custom songs (CDLC)"
        case .dlc: return "official DLC"
        case .game: return "songs that come with the game"
        }
    }
}
enum SongSort: String, CaseIterable {
    case artist = "Artist", title = "Title", added = "Recent"
}

/// A question shown inside the window (see DialogView), instead of a system alert.
struct Dialog: Identifiable {
    enum Kind { case primary, cancel }
    struct Choice: Hashable { let title: String; let kind: Kind }

    let id = UUID()
    let symbol: String
    let title: String
    var files: [String] = []
    var fileTag: String?             // the same tag on every file ("PC")…
    var tags: [String] = []          // …or one per file (why it was skipped)
    var message: [String] = []       // paragraphs, no icon
    var steps: [String] = []         // a numbered list (inline markdown: `code`, **bold**)
    let choices: [Choice]

    static let ok = [Choice(title: "OK", kind: .primary)]
}

@MainActor
final class SongLibrary: ObservableObject {
    @Published var songs: [Song] = []
    @Published var scanned = false
    @Published var scanning = false
    @Published var working: String?          // e.g. "Converting Song_p.psarc…"
    @Published var banner: Banner?
    @Published private(set) var dialog: Dialog?
    @Published private(set) var editing: Song?   // the song in the edit form
    private var answer: CheckedContinuation<Int, Never>?
    private var pending = false

    /// Shows `d` in the window and waits for a choice (its index in `d.choices`).
    func ask(_ d: Dialog) async -> Int {
        if answer != nil { return d.choices.count - 1 }          // one at a time
        return await withCheckedContinuation { c in
            answer = c
            withAnimation(.easeOut(duration: 0.18)) { dialog = d }
        }
    }

    func choose(_ i: Int) {
        let c = answer
        answer = nil
        withAnimation(.easeIn(duration: 0.15)) { dialog = nil }
        c?.resume(returning: i)
    }

    func refresh(gamePath: String?) async {
        guard let g = gamePath else { songs = []; scanned = true; return }
        if scanning { pending = true; return }
        scanning = true
        let dlc = URL(fileURLWithPath: g + "/dlc", isDirectory: true)
        let result = await Task.detached(priority: .userInitiated) { SongScanner.scan(dlc: dlc) }.value
        songs = result
        scanned = true
        scanning = false
        if pending { pending = false; await refresh(gamePath: gamePath) }
    }

    func url(_ s: Song, gamePath: String) -> URL {
        URL(fileURLWithPath: gamePath + "/dlc/" + s.file)
    }

    func reveal(_ s: Song, gamePath: String) {
        NSWorkspace.shared.activateFileViewerSelecting([url(s, gamePath: gamePath)])
    }

    func trash(_ s: Song, gamePath: String, running: Bool) async {
        let d = Dialog(symbol: "trash", title: "Move \u{201C}\(s.title)\u{201D} to the Trash?",
                       files: [(s.file as NSString).lastPathComponent],
                       choices: [.init(title: "Move to Trash", kind: .primary), .init(title: "Cancel", kind: .cancel)])
        guard await ask(d) == 0 else { return }
        do {
            try FileManager.default.trashItem(at: url(s, gamePath: gamePath), resultingItemURL: nil)
            banner = Banner(text: "\u{201C}\(s.title)\u{201D} was moved to the Trash." + (running ? " Restart Rocksmith to see the change." : ""))
        } catch {
            _ = await ask(Dialog(symbol: "xmark.octagon", title: "Couldn't move it to the Trash",
                                 message: [error.localizedDescription], choices: Dialog.ok))
        }
        await refresh(gamePath: gamePath)
    }

    func edit(_ s: Song) { withAnimation(.easeOut(duration: 0.18)) { editing = s } }
    func cancelEdit() { withAnimation(.easeIn(duration: 0.15)) { editing = nil } }

    /// Writes the edited details into the song's file.
    func save(_ s: Song, _ new: SongDetails, gamePath: String, running: Bool) async {
        cancelEdit()
        let old = SongDetails(title: s.title, artist: s.artist, album: s.album, year: s.year)
        guard new != old else { return }
        let u = url(s, gamePath: gamePath)
        working = "Saving \u{201C}\(new.title)\u{201D}…"
        let err = await Task.detached(priority: .userInitiated) { () -> String? in
            do { try SongEditor.save(u, old: old, new: new); return nil } catch { return error.localizedDescription }
        }.value
        working = nil
        if let err {
            _ = await ask(Dialog(symbol: "xmark.octagon", title: "The changes weren't saved",
                                 message: ["Better Rocksmith couldn't save them: \(err). The song file was left as it was."],
                                 choices: Dialog.ok))
        }
        else if running { banner = Banner(text: "\u{201C}\(new.title)\u{201D} was saved. Restart Rocksmith to see the change in the game.") }
        await refresh(gamePath: gamePath)
    }

    /// Runs the conversion off the main thread; returns an error text or nil.
    private func convertFile(_ src: URL, to dst: URL) async -> String? {
        working = "Converting \(src.lastPathComponent)…"
        defer { working = nil }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            do { try SongConverter.pcToMac(src, to: dst); return nil } catch { return error.localizedDescription }
        }.value
    }

    /// Asks for songs to add. Returns false if the panel was cancelled.
    @discardableResult
    func chooseFiles(gamePath: String, running: Bool, onChosen: (() -> Void)? = nil) async -> Bool {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if let t = UTType(filenameExtension: "psarc") { panel.allowedContentTypes = [t] }
        panel.message = "Choose the songs to add."
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return false }
        onChosen?()
        await add(panel.urls, gamePath: gamePath, running: running)
        return true
    }

    func receive(_ providers: [NSItemProvider], gamePath: String, running: Bool) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.lock(); urls.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            Task { @MainActor in await self.add(urls, gamePath: gamePath, running: running) }
        }
    }

    /// Copies songs into the dlc folder. PC versions are converted, after asking.
    /// Nothing is turned away: a file with a name already in use is saved under a new one.
    func add(_ urls: [URL], gamePath: String, running: Bool) async {
        let fm = FileManager.default
        let dlc = URL(fileURLWithPath: gamePath + "/dlc", isDirectory: true)
        try? fm.createDirectory(at: dlc, withIntermediateDirectories: true)
        var added = 0, converted = 0
        var problems: [(file: String, why: String)] = []      // shown together at the end

        var songs: [(src: URL, base: String)] = []
        for src in urls {
            let name = src.lastPathComponent
            guard let (base, _) = SongScanner.parse(name) else { problems.append((name, "Not a song")); continue }
            guard (try? PsarcFile(url: src)) != nil else { problems.append((name, "Can't be read")); continue }
            songs.append((src, base))
        }

        // Nothing is ever turned away or replaced: a song that's already in the
        // library goes in next to it, and shows up in Needs revision as a duplicate.
        func freeName(_ base: String) -> URL {
            let first = dlc.appendingPathComponent(base + ".psarc")
            guard fm.fileExists(atPath: first.path) else { return first }
            let stem = base.lowercased().hasSuffix("_m") ? String(base.dropLast(2)) : base
            var n = 2
            while fm.fileExists(atPath: dlc.appendingPathComponent("\(stem)_\(n)_m.psarc").path) { n += 1 }
            return dlc.appendingPathComponent("\(stem)_\(n)_m.psarc")
        }

        // Mac songs go in right away.
        let pc = songs.filter { $0.base.lowercased().hasSuffix("_p") }
        let mac = songs.filter { !$0.base.lowercased().hasSuffix("_p") }
        for (src, base) in mac {
            if src.deletingLastPathComponent().standardizedFileURL == dlc.standardizedFileURL { continue }  // already in the dlc folder
            do { try fm.copyItem(at: src, to: freeName(base)); added += 1 }
            catch { problems.append((src.lastPathComponent, "Couldn't copy")) }
        }

        // PC songs: the Mac game ignores them. Ask before converting.
        if !pc.isEmpty {
            if added > 0 { await refresh(gamePath: gamePath) }      // the Mac songs show behind the question
            let one = pc.count == 1
            var message: [String] = []
            if added > 0 { message.append(added == 1 ? "The Mac song was added." : "The \(added) Mac songs were added.") }
            message.append("The Mac version of Rocksmith can't read PC song files, but Better Rocksmith can convert \(one ? "this song" : "these songs") to the Mac format.")
            let title = mac.isEmpty
                ? (one ? "This song is for PC" : "These \(pc.count) songs are for PC")
                : "\(pc.count) of \(songs.count) songs \(one ? "is" : "are") for PC"
            let d = Dialog(symbol: "desktopcomputer", title: title,
                           files: pc.map(\.src.lastPathComponent), fileTag: "PC", message: message,
                           choices: [.init(title: "Convert and add to library", kind: .primary), .init(title: "Cancel", kind: .cancel)])
            if await ask(d) == 0 {
                for (src, base) in pc {
                    if await convertFile(src, to: freeName(SongScanner.macName(base))) != nil { problems.append((src.lastPathComponent, "Conversion failed")) }
                    else { converted += 1 }
                }
            }
        }

        // What went in: counts only. What didn't: a list, in the window.
        var parts: [String] = []
        if added > 0 { parts.append("Added \(added) song\(added == 1 ? "" : "s").") }
        if converted > 0 { parts.append("Converted \(converted) PC song\(converted == 1 ? "" : "s") to the Mac version and added \(converted == 1 ? "it" : "them").") }
        if running && added + converted > 0 { parts.append("Restart Rocksmith to see \(added + converted == 1 ? "it" : "them").") }
        banner = parts.isEmpty ? nil : Banner(text: parts.joined(separator: " "))
        await refresh(gamePath: gamePath)

        if !problems.isEmpty {
            let n = problems.count
            _ = await ask(Dialog(symbol: "exclamationmark.triangle", title: n == 1 ? "1 file wasn't added" : "\(n) files weren't added",
                                 files: problems.map(\.file), tags: problems.map(\.why),
                                 choices: Dialog.ok))
        }
    }
}

// MARK: - Songs tab

struct SongsTab: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var lib: SongLibrary
    @Environment(\.tabVisible) private var visible
    @State private var query = ""
    // The filter and the order are saved, so the tab opens the way it was left.
    // At first: every kind of song, by artist.
    @AppStorage("songKinds") private var kindsSaved = SongKind.allCases.map(\.rawValue).joined(separator: ",")
    @AppStorage("songSort") private var sort: SongSort = .artist
    @State private var review = false        // "!": only the songs that need a look
    private var kinds: Set<SongKind> {
        get { Set(kindsSaved.split(separator: ",").compactMap { SongKind(rawValue: String($0)) }) }
        nonmutating set { kindsSaved = SongKind.allCases.filter(newValue.contains).map(\.rawValue).joined(separator: ",") }
    }
    @State private var expanded: String?
    @State private var dropping = false
    @State private var showOptions = false

    static let ignition = URL(string: "https://ignition4.customsforge.com")!

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if needsInstall { installHint }
            controls
            summary
            if let b = lib.banner { BannerView(banner: b) { lib.banner = nil } }
            content
        }
        .padding(.horizontal, 16).padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(dropOverlay)
        .onDrop(of: [UTType.fileURL], isTargeted: $dropping) { providers in
            guard let g = m.gamePath, lib.working == nil, lib.dialog == nil, lib.editing == nil else { return false }
            lib.receive(providers, gamePath: g, running: m.status.running)
            return true
        }
        .onChange(of: visible) { v in if v { reload() } }
        .onChange(of: m.gamePath) { _ in if visible { reload() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if visible { reload() }
        }
    }

    private func reload() { Task { await lib.refresh(gamePath: m.gamePath) } }

    // MARK: Top

    private var controls: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("Search songs or artists", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                            .buttonStyle(.plain)
                    }
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) { showOptions.toggle() }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(showOptions || filtered ? .brAccent : .secondary)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(showOptions ? Color.brAccent.opacity(0.16) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(showOptions ? "Hide filter and sort" : "Filter and sort")
                }
                .padding(.leading, 10).padding(.trailing, 4).frame(height: 32)

                if showOptions {
                    VStack(spacing: 8) {
                        Divider()
                        options
                    }
                    .padding(.horizontal, 10).padding(.bottom, 10)
                    .transition(.opacity)
                }
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.07)))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            IconButton(symbol: "plus", help: "Add songs (.psarc files)") {
                guard let g = m.gamePath else { return }
                Task { await lib.chooseFiles(gamePath: g, running: m.status.running) }
            }
            .disabled(m.gamePath == nil || lib.working != nil)
        }
    }

    private var filtered: Bool { review || kinds != Set(SongKind.allCases) || sort != .artist }

    /// One line: [Custom DLC] [Official DLC] [Original songs] [Needs revision]
    /// on the left (each kind turns on and off; off is struck through),
    /// "Sort by: [Artist] [Title] [Recent]" on the right.
    private var options: some View {
        HStack(spacing: 4) {
            ForEach(SongKind.allCases, id: \.self) { k in
                chip(k.label, on: kinds.contains(k), strike: true) {
                    if kinds.contains(k) { kinds.remove(k) } else { kinds.insert(k) }
                }
                .help((kinds.contains(k) ? "Hide " : "Show ") + k.help)
                .opacity(review ? 0.4 : 1)
                .disabled(review)
            }
            reviewChip.padding(.leading, 6)
            Spacer(minLength: 8)
            Text("Sort by:").font(.caption).foregroundColor(.secondary).padding(.trailing, 2)
            ForEach(SongSort.allCases, id: \.self) { o in
                chip(o.rawValue, on: sort == o, strike: false) { sort = o }
            }
        }
    }

    private var issues: Int { lib.songs.filter { $0.problem != nil }.count }

    /// "Needs revision" (with how many): only the songs to review, of every kind:
    /// the same song in two files, and files that couldn't be read.
    private var reviewChip: some View {
        Button { withAnimation(.easeInOut(duration: 0.2)) { review.toggle() } } label: {
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark").font(.system(size: 10, weight: .heavy))
                Text("Needs revision").font(.system(size: 11, weight: .medium))
                if issues > 0 { Text("\(issues)").font(.system(size: 11, weight: .bold)) }
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(review ? Color.brError.opacity(0.22) : Color.primary.opacity(0.06)))
            .foregroundColor(review || issues > 0 ? .brError : .primary.opacity(0.45))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(review ? "Show all songs again"
                     : issues == 0 ? "No songs to review" : "Show only the songs to review: duplicates and files that couldn't be read")
    }

    private func chip(_ title: String, on: Bool, strike: Bool, action: @escaping () -> Void) -> some View {
        Button { withAnimation(.easeInOut(duration: 0.2)) { action() } } label: {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .strikethrough(strike && !on)
                .lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Capsule().fill(on ? Color.brAccent.opacity(0.2) : Color.primary.opacity(0.06)))
                .foregroundColor(on ? .brAccent : .primary.opacity(strike ? 0.45 : 0.75))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var summary: some View {
        let custom = lib.songs.filter { $0.kind == .custom }.count
        let dlc = lib.songs.filter { $0.kind == .dlc }.count
        let game = lib.songs.filter { $0.kind == .game }.count
        return HStack(spacing: 4) {
            if let w = lib.working {
                ProgressView().controlSize(.mini)
                Text(w).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            } else if lib.scanned && !lib.songs.isEmpty {
                Text([custom > 0 ? "\(custom) custom" : "", dlc > 0 ? "\(dlc) official DLC" : "", game > 0 ? "\(game) original" : ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundColor(.secondary)
            }
            Spacer()
            LinkButton(title: "Get more songs", url: Self.ignition, symbol: "arrow.up.right.square")
        }
        .font(.caption)
    }

    private var needsInstall: Bool {
        m.status.loaded && m.status.game && !m.status.installed && lib.songs.contains { !$0.official }
    }

    private var installHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundColor(.brAccent)
            Text("Custom songs load only with Better Rocksmith installed.").font(.callout)
            Spacer(minLength: 4)
            Button("Go to Install") { withAnimation(.easeInOut(duration: 0.25)) { m.tab = .install } }
                .buttonStyle(SecondaryButtonStyle(compact: true))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.brAccent.opacity(0.5)))
    }

    // MARK: List

    private var shown: [Song] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var list = review ? lib.songs.filter { $0.problem != nil } : lib.songs.filter { kinds.contains($0.kind) }
        if !q.isEmpty {
            list = list.filter { s in [s.title, s.artist, s.album, s.file].contains { $0.lowercased().contains(q) } }
        }
        switch sort {
        case .artist: list.sort { ($0.artistSort, $0.titleSort) < ($1.artistSort, $1.titleSort) }
        case .title: list.sort { ($0.titleSort, $0.artistSort) < ($1.titleSort, $1.artistSort) }
        case .added: list.sort { $0.added > $1.added }
        }
        return list
    }

    @ViewBuilder private var content: some View {
        if m.gamePath == nil {
            emptyState("questionmark.folder", "Rocksmith 2014 wasn't found", "Choose the Rocksmith2014 folder in the Install tab.")
        } else if !lib.scanned {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading your songs…").font(.callout).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if lib.songs.isEmpty {
            emptyState("music.note.list", "No songs yet",
                        "Download custom songs from CustomsForge and drop them here.")
        } else if shown.isEmpty {
            // Filters, search or Needs revision leave nothing: one message for all of them.
            emptyState("music.note", "No songs to show", "")
        } else {
            PlainScroll {
                LazyVStack(spacing: 8) {
                    ForEach(shown) { s in
                        SongRow(song: s, expanded: expanded == s.id) {
                            withAnimation(.easeInOut(duration: 0.3)) { expanded = expanded == s.id ? nil : s.id }
                        }
                    }
                }
                .padding(.bottom, 16)
            }
        }
    }

    private func emptyState(_ symbol: String, _ title: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 28, weight: .semibold)).foregroundColor(.secondary)
            Text(title).font(.headline)
            if !text.isEmpty {
                Text(text).font(.callout).foregroundColor(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var dropOverlay: some View {
        if dropping {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.brAccent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.brAccent.opacity(0.08)))
                .overlay(Text("Drop .psarc files to add them").font(.headline).foregroundColor(.brAccent))
                .padding(8)
                .allowsHitTesting(false)
        }
    }
}

/// Accent text that behaves like a link (hand cursor).
struct LinkButton: View {
    let title: String
    let url: URL
    var symbol: String?
    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: {
            HStack(spacing: 3) {
                Text(title)
                if let symbol { Image(systemName: symbol) }
            }
        }
            .buttonStyle(.plain)
            .foregroundColor(.brAccent)
            .onHover { inside in if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    }
}

// MARK: - One song

struct SongRow: View {
    let song: Song
    let expanded: Bool
    let onToggle: () -> Void
    @EnvironmentObject var lib: SongLibrary
    @EnvironmentObject var m: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The whole top of the card (padding included) opens and closes it.
            header
                .padding(10)
                .contentShape(Rectangle())
                .onTapGesture(perform: onToggle)
            if expanded {
                Divider().padding(.horizontal, 10)
                details.padding(10).transition(.opacity)
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.07)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 10) {
            AlbumArt(file: song.art)
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title).font(.headline)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(song.title)
                HStack(spacing: 5) {
                    Text(song.artist).font(.callout).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                    if song.kind != .custom { Tag(text: song.baseGame ? "Original song" : "Official DLC", color: .secondary) }
                    if song.problem != nil { Tag(text: song.duplicateOf != nil ? "Duplicate" : "Error", color: .brError) }
                }
            }
            Spacer(minLength: 6)
            ArrangementBadges(paths: song.paths)
                .fixedSize()
        }
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !song.album.isEmpty || song.year != nil {
                info("Album", [song.album, song.year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
            }
            if song.length > 0 { info("Length", duration(song.length)) }
            info("Parts", partsText)
            if song.added != .distantPast { info("Added", Self.dateFormat.string(from: song.added)) }
            if let p = song.problem { note(p, .brError) }
            if !song.baseGame { actions.padding(.top, 4) }   // base game songs live inside songs.psarc: nothing to do with them
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Spacer()
            if song.kind == .custom && !song.unreadable {
                IconButton(symbol: "pencil", help: "Edit title, artist, album, year and cover") { lib.edit(song) }
                    .disabled(lib.working != nil)
            }
            IconButton(symbol: "folder", help: "Show in Finder") {
                if let g = m.gamePath { lib.reveal(song, gamePath: g) }
            }
            if !song.official {
                IconButton(symbol: "trash", help: "Move to Trash") {
                    guard let g = m.gamePath else { return }
                    Task { await lib.trash(song, gamePath: g, running: m.status.running) }
                }
            }
        }
    }

    static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateStyle = .medium
        return f
    }()

    private var partsText: String {
        var names = song.arrangements.filter { $0.path != "vocals" }.map { a -> String in
            let base = a.path.prefix(1).uppercased() + a.path.dropFirst()
            return a.bonus ? "\(base) (alt.)" : base
        }
        if song.paths.contains("vocals") { names.append("Lyrics") }
        return names.isEmpty ? "—" : names.joined(separator: ", ")
    }

    private func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    private func info(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.callout).foregroundColor(.secondary).frame(width: 60, alignment: .leading)
            Text(value).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text).font(.callout).foregroundColor(color).fixedSize(horizontal: false, vertical: true)
    }
}

/// L R B like on Ignition: lit when the song has that part.
struct ArrangementBadges: View {
    let paths: Set<String>
    var body: some View {
        HStack(spacing: 3) {
            badge("L", "lead", "Lead")
            badge("R", "rhythm", "Rhythm")
            badge("B", "bass", "Bass")
        }
    }
    private func badge(_ letter: String, _ path: String, _ name: String) -> some View {
        let on = paths.contains(path)
        return Text(letter)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .frame(width: 17, height: 17)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.primary.opacity(on ? 0.14 : 0.04)))
            .foregroundColor(.primary.opacity(on ? 0.9 : 0.25))
            .help(on ? "Has a \(name) part" : "No \(name) part")
    }
}

struct Tag: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundColor(color)
            .fixedSize()
    }
}

/// Album art from the cache (or a placeholder).
struct AlbumArt: View {
    let file: String?
    var size: CGFloat = 44

    private static var images: [String: NSImage] = [:]

    private var image: NSImage? {
        guard let f = file else { return nil }
        if let i = Self.images[f] { return i }
        let i = NSImage(contentsOf: SongScanner.cacheDir.appendingPathComponent("art/" + f))
        Self.images[f] = i
        return i
    }

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img).resizable().interpolation(.high)
            } else {
                IconTile(symbol: "music.note", size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}
