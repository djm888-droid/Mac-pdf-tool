import Compression
import Foundation

/// 零依赖纯 Swift 标准 ZIP 归档写入器（支持 STORE 无压缩与 DEFLATE 压缩，用于生成 .docx / .pptx / .odt）
struct ZipWriter {

    struct Entry {
        let path: String
        let data: Data
        let compress: Bool
    }

    private var entries: [Entry] = []

    mutating func addEntry(path: String, data: Data, compress: Bool = true) {
        entries.append(Entry(path: path, data: data, compress: compress))
    }

    mutating func addTextEntry(path: String, text: String, compress: Bool = true) {
        let data = Data(text.utf8)
        addEntry(path: path, data: data, compress: compress)
    }

    func buildData() -> Data {
        var archive = Data()
        var centralDirectory = Data()

        let (dosTime, dosDate) = currentDOSTimeAndDate()

        for entry in entries {
            let nameData = Data(entry.path.utf8)
            let uncompressedData = entry.data
            let crc = crc32(uncompressedData)

            var method: UInt16 = 0 // STORE
            var payload = uncompressedData

            if entry.compress && uncompressedData.count > 16 {
                if let compressed = deflateRaw(uncompressedData), compressed.count < uncompressedData.count {
                    method = 8 // DEFLATE
                    payload = compressed
                }
            }

            let localHeaderOffset = UInt32(archive.count)
            let compressedSize = UInt32(payload.count)
            let uncompressedSize = UInt32(uncompressedData.count)
            let nameLen = UInt16(nameData.count)
            // Bit 11 = UTF-8 filename encoding
            let flags: UInt16 = 0x0800

            // Local File Header
            archive.appendLE(UInt32(0x04034B50))
            archive.appendLE(UInt16(20)) // version needed to extract (2.0)
            archive.appendLE(flags)
            archive.appendLE(method)
            archive.appendLE(dosTime)
            archive.appendLE(dosDate)
            archive.appendLE(crc)
            archive.appendLE(compressedSize)
            archive.appendLE(uncompressedSize)
            archive.appendLE(nameLen)
            archive.appendLE(UInt16(0)) // extra field length
            archive.append(nameData)
            archive.append(payload)

            // Central Directory File Header
            centralDirectory.appendLE(UInt32(0x02014B50))
            centralDirectory.appendLE(UInt16(20)) // version made by
            centralDirectory.appendLE(UInt16(20)) // version needed
            centralDirectory.appendLE(flags)
            centralDirectory.appendLE(method)
            centralDirectory.appendLE(dosTime)
            centralDirectory.appendLE(dosDate)
            centralDirectory.appendLE(crc)
            centralDirectory.appendLE(compressedSize)
            centralDirectory.appendLE(uncompressedSize)
            centralDirectory.appendLE(nameLen)
            centralDirectory.appendLE(UInt16(0)) // extra len
            centralDirectory.appendLE(UInt16(0)) // comment len
            centralDirectory.appendLE(UInt16(0)) // disk number start
            centralDirectory.appendLE(UInt16(0)) // internal file attrs
            centralDirectory.appendLE(UInt32(0)) // external file attrs
            centralDirectory.appendLE(localHeaderOffset)
            centralDirectory.append(nameData)
        }

        let centralDirOffset = UInt32(archive.count)
        let centralDirSize = UInt32(centralDirectory.count)
        let entryCount = UInt16(entries.count)

        archive.append(centralDirectory)

        // End of Central Directory Record
        archive.appendLE(UInt32(0x06054B50))
        archive.appendLE(UInt16(0)) // disk number
        archive.appendLE(UInt16(0)) // central dir start disk
        archive.appendLE(entryCount)
        archive.appendLE(entryCount)
        archive.appendLE(centralDirSize)
        archive.appendLE(centralDirOffset)
        archive.appendLE(UInt16(0)) // comment length

        return archive
    }

    func write(to url: URL) throws {
        let data = buildData()
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Raw DEFLATE（COMPRESSION_ZLIB 即标准 RFC 1951 raw deflate）

    private func deflateRaw(_ input: Data) -> Data? {
        guard !input.isEmpty else { return Data() }
        let dstCapacity = max(64, input.count + 256)
        var dstBuffer = [UInt8](repeating: 0, count: dstCapacity)

        let encodedSize: Int = input.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                &dstBuffer,
                dstCapacity,
                srcBase,
                input.count,
                nil,
                COMPRESSION_ZLIB
            )
        }

        guard encodedSize > 0 else { return nil }
        return Data(bytes: dstBuffer, count: encodedSize)
    }

    // MARK: - 标准 IEEE 802.3 CRC32

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = Self.crcTable[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    private func currentDOSTimeAndDate() -> (UInt16, UInt16) {
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = max(1980, min(2107, comps.year ?? 2026))
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0))

        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
