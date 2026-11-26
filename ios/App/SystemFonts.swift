import UIKit
import CoreText
import CoreGraphics

/// Exposes iPadOS/iOS system fonts and user-picked `UIFontPickerViewController` fonts
/// as standard `.ttf` / `.otf` files that PDFCraft's font catalog can scan directly.
enum SystemFonts {
    static var folder: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SystemFonts", isDirectory: true)
    }

    static var pickedFolder: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Fonts", isDirectory: true)
    }

    static func prepare(budget: TimeInterval = 4.0) {
        guard let folder else { return }
        let started = Date()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var names: [String] = []
        var seen = Set<String>()
        for family in UIFont.familyNames {
            for n in UIFont.fontNames(forFamilyName: family) where seen.insert(n).inserted {
                names.append(n)
            }
        }
        if let all = CTFontManagerCopyAvailablePostScriptNames() as? [String] {
            for n in all where seen.insert(n).inserted {
                names.append(n)
            }
        }

        var wanted = Set<String>()
        var exported = 0, cached = 0
        var finished = true
        for postScript in names {
            if Date().timeIntervalSince(started) > budget {
                finished = false
                break
            }
            let ct = CTFontCreateWithName(postScript as CFString, 12, nil)
            guard let fileName = fileName(for: postScript, font: ct) else { continue }
            wanted.insert(fileName)
            let target = folder.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: target.path) {
                cached += 1
            } else if write(ct, to: target) {
                exported += 1
            }
        }
        if finished, let existing = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
            for name in existing where !wanted.contains(name) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        pdfcraftLog("system fonts: \(exported) exported, \(cached) cached, complete: \(finished)")
    }

    static func addPicked(_ descriptor: UIFontDescriptor) -> [String] {
        guard let folder = pickedFolder else { return [] }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var descriptors: [CTFontDescriptor] = [descriptor as CTFontDescriptor]
        if let family = descriptor.object(forKey: .family) as? String {
            let query = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
            if let all = CTFontDescriptorCreateMatchingFontDescriptors(query, nil) as? [CTFontDescriptor], !all.isEmpty {
                descriptors = all
            }
        }

        var stored: [String] = []
        for d in descriptors {
            let ct = CTFontCreateWithFontDescriptor(d, 12, nil)
            let postScript = CTFontCopyPostScriptName(ct) as String
            guard let fileName = fileName(for: postScript, font: ct) else { continue }
            if write(ct, to: folder.appendingPathComponent(fileName)) {
                stored.append(postScript)
            }
        }
        pdfcraftLog("font picker stored: \(stored)")
        return stored
    }

    private static func fileName(for postScript: String, font: CTFont) -> String? {
        let cg: CGFont = CTFontCopyGraphicsFont(font, nil)
        guard let tags = tableTags(of: cg) else { return nil }
        let isCFF = tags.contains(0x43464620) || tags.contains(0x43464632)
        let safe = postScript.replacingOccurrences(of: "/", with: "_")
        return safe + (isCFF ? ".otf" : ".ttf")
    }

    private static func write(_ font: CTFont, to url: URL) -> Bool {
        let cg: CGFont = CTFontCopyGraphicsFont(font, nil)
        guard let tags = tableTags(of: cg),
              let data = sfnt(from: cg, tags: tags, isCFF: tags.contains(0x43464620) || tags.contains(0x43464632)) else {
            return false
        }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    private static func tableTags(of font: CGFont) -> [UInt32]? {
        guard let raw = font.tableTags else { return nil }
        var tags: [UInt32] = []
        for i in 0..<CFArrayGetCount(raw) {
            tags.append(UInt32(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(raw, i))))
        }
        return tags.isEmpty ? nil : tags.sorted()
    }

    private static func sfnt(from font: CGFont, tags: [UInt32], isCFF: Bool) -> Data? {
        var tables: [(tag: UInt32, data: Data)] = []
        for tag in tags {
            if let d = font.table(for: tag) {
                tables.append((tag, d as Data))
            }
        }
        guard !tables.isEmpty else { return nil }

        let n = tables.count
        var power = 1
        var log = 0
        while power * 2 <= n { power *= 2; log += 1 }
        let searchRange = power * 16
        let rangeShift = n * 16 - searchRange

        var out = Data()
        func u32(_ v: UInt32) {
            out.append(contentsOf: [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
        func u16(_ v: Int) {
            out.append(contentsOf: [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }

        u32(isCFF ? 0x4F54544F : 0x00010000)
        u16(n); u16(searchRange); u16(log); u16(rangeShift)

        var offset = 12 + 16 * n
        var offsets: [Int] = []
        for t in tables {
            offsets.append(offset)
            offset += (t.data.count + 3) & ~3
        }
        for (i, t) in tables.enumerated() {
            u32(t.tag)
            u32(checksum(t.data))
            u32(UInt32(offsets[i]))
            u32(UInt32(t.data.count))
        }
        for t in tables {
            out.append(t.data)
            let pad = ((t.data.count + 3) & ~3) - t.data.count
            if pad > 0 { out.append(Data(count: pad)) }
        }
        return out
    }

    private static func checksum(_ data: Data) -> UInt32 {
        let bytes = [UInt8](data)
        var sum: UInt32 = 0
        var i = 0
        while i < bytes.count {
            var word: UInt32 = 0
            for k in 0..<4 {
                word = (word << 8) | (i + k < bytes.count ? UInt32(bytes[i + k]) : 0)
            }
            sum = sum &+ word
            i += 4
        }
        return sum
    }
}
