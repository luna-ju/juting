import Foundation
import CryptoKit
import ImageIO

// Shared verbatim with the legacy exporter. Logical DTOs never serialize SQLite identities.
struct MigrationEnvelope: Codable {
    struct Part: Codable, Equatable { var path: String; var bytes: Int; var sha256: String; var kind: String }
    struct Manifest: Codable {
        var format: String = "org.juting.migration"
        var version: Int = 1
        var sourceVersion: String
        var archiveID: String
        var counts: [String: Int]
        var parts: [Part]
        var warnings: [String]
    }
    var manifest: Manifest
    var payload: Data
    var attachments: [String: Data]
    static let maximumBytes = 96 * 1024 * 1024
    static func validateJSONShape(_ data: Data) throws {
        var depth = 0, quoted = false, escaped = false
        for b in data {
            if quoted {
                if escaped { escaped = false }
                else if b == 92 { escaped = true }
                else if b == 34 { quoted = false }
            } else if b == 34 { quoted = true }
            else if b == 91 || b == 123 { depth += 1; if depth > 32 { throw MigrationError.invalid("JSON 嵌套超限") } }
            else if b == 93 || b == 125 { depth -= 1 }
        }
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func encode(_ payload: MigrationPayload, attachments: [String: Data], sourceVersion: String,
                       warnings: [String] = []) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(payload)
        var parts = [Part(path: "payload.json", bytes: bytes.count, sha256: hash(bytes), kind: "payload")]
        for path in attachments.keys.sorted() {
            let value = attachments[path]!
            parts.append(Part(path: path, bytes: value.count, sha256: hash(value), kind: path.components(separatedBy: "/")[0]))
        }
        let manifest = Manifest(sourceVersion: sourceVersion, archiveID: UUID().uuidString,
                                counts: payload.counts, parts: parts, warnings: warnings)
        let data = try encoder.encode(Self(manifest: manifest, payload: bytes, attachments: attachments))
        _ = try validate(data)
        return data
    }
    static func validate(_ data: Data) throws -> (Self, MigrationPayload) {
        guard data.count <= maximumBytes else { throw MigrationError.invalid("包超过 96MiB") }
        try validateJSONShape(data)
        let envelope = try JSONDecoder().decode(Self.self, from: data)
        let m = envelope.manifest
        guard m.format == "org.juting.migration", m.version == 1, UUID(uuidString: m.archiveID) != nil,
              m.parts.count <= 10001, m.warnings.count <= 1000 else { throw MigrationError.invalid("manifest 不支持") }
        let paths = m.parts.map(\.path)
        guard Set(paths).count == paths.count,
              Set(paths) == Set(envelope.attachments.keys).union(["payload.json"]),
              envelope.payload.count <= 24 * 1024 * 1024 else { throw MigrationError.invalid("条目集合不一致") }
        var total = 0
        for part in m.parts {
            let components = part.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty, components.count <= 2,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  part.path.utf8.count < 240,
                  part.path.range(of: #"^[A-Za-z0-9._/|\-]+$"#, options: .regularExpression) != nil,
                  part.path == "payload.json" || (components.count == 2 && ["Transcripts", "ChapterSummaries", "ProfileAvatar"].contains(String(components[0]))),
                  part.bytes >= 0, part.bytes <= 24 * 1024 * 1024 else { throw MigrationError.invalid("非法附件路径或大小") }
            let value = part.path == "payload.json" ? envelope.payload : envelope.attachments[part.path]!
            total += value.count
            guard total <= 64 * 1024 * 1024, value.count == part.bytes,
                  hash(value) == part.sha256,
                  part.kind == (part.path == "payload.json" ? "payload" : String(components[0])) else {
                throw MigrationError.invalid("附件校验失败")
            }
            if part.kind == "Transcripts" || part.kind == "ChapterSummaries" {
                try validateJSONShape(value)
                guard let object = try JSONSerialization.jsonObject(with: value) as? [String: Any] else {
                    throw MigrationError.invalid("文稿/小结附件不是 JSON 对象")
                }
                if part.kind == "Transcripts" {
                    _ = try JSONDecoder().decode(TranscriptDocument.self, from: value)
                    guard let version = object["version"] as? Int, version == 1,
                          object["source"] is String, object["albumId"] is NSNumber,
                          object["chapterIndex"] is NSNumber, object["chapterId"] is NSNumber,
                          object["chapterTitle"] is String, object["engine"] is String,
                          object["createdAt"] is NSNumber, let duration = object["durationMs"] as? NSNumber,
                          duration.int64Value >= 0, let sentences = object["sentences"] as? [[String: Any]],
                          sentences.count <= 100000 else { throw MigrationError.invalid("文稿结构错误") }
                    var seen = Set<Int>()
                    for row in sentences {
                        guard let id = row["id"] as? Int, seen.insert(id).inserted,
                              let start = row["startMs"] as? Int64, let end = row["endMs"] as? Int64,
                              start >= 0, end >= start, row["text"] is String else { throw MigrationError.invalid("文稿句子错误") }
                        if let timings = row["characterTimings"], !(timings is NSNull) {
                            guard let list = timings as? [[String: Any]], list.count <= 100000 else { throw MigrationError.invalid("文稿字时间错误") }
                            for timing in list {
                                guard let a = timing["startMs"] as? Int64, let b = timing["endMs"] as? Int64,
                                      a >= 0, b >= a else { throw MigrationError.invalid("文稿字时间错误") }
                            }
                        }
                    }
                } else {
                    _ = try JSONDecoder().decode(ChapterSummaryStore.CachedSummary.self, from: value)
                    guard object["text"] is String, let p = object["positionMs"] as? Int64, p >= 0,
                          let time = object["generatedAt"] as? Double, time.isFinite, time >= 0 else { throw MigrationError.invalid("小结结构错误") }
                }
            } else if part.kind == "ProfileAvatar" {
                guard part.path == "ProfileAvatar/profile-avatar.jpg", value.count <= 8 * 1024 * 1024,
                      let source = CGImageSourceCreateWithData(value as CFData, nil), CGImageSourceGetCount(source) == 1,
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
                      width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 16 * 1024 * 1024,
                      CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) != nil else { throw MigrationError.invalid("头像格式或像素超限") }
            }
        }
        try validateJSONShape(envelope.payload)
        let payload = try JSONDecoder().decode(MigrationPayload.self, from: envelope.payload)
        try payload.validate()
        guard payload.counts == m.counts else { throw MigrationError.invalid("记录数不一致") }
        return (envelope, payload)
    }
}

enum MigrationError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let s) = self { return s }; return "迁移失败" }
}

/// Codable property-list value: explicit tags retain Data vs text and integers vs booleans.
indirect enum MigrationValue: Codable {
    case string(String), integer(Int64), real(Double), bool(Bool), data(Data)
    case array([MigrationValue]), dictionary([String: MigrationValue])
    init(_ value: Any, depth: Int = 0) throws {
        guard depth < 12 else { throw MigrationError.invalid("偏好嵌套过深") }
        switch value {
        case let v as Data: self = .data(v)
        case let v as String: self = .string(v)
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() { self = .bool(v.boolValue) }
            else if String(cString: v.objCType).contains("f") || String(cString: v.objCType).contains("d") { self = .real(v.doubleValue) }
            else { self = .integer(v.int64Value) }
        case let v as [String: Any]: self = .dictionary(try v.mapValues { try MigrationValue($0, depth: depth + 1) })
        case let v as [Any]: self = .array(try v.map { try MigrationValue($0, depth: depth + 1) })
        default: throw MigrationError.invalid("不支持的偏好类型")
        }
    }
    var propertyList: Any {
        switch self {
        case .string(let v): return v
        case .integer(let v): return NSNumber(value: v)
        case .real(let v): return NSNumber(value: v)
        case .bool(let v): return v
        case .data(let v): return v
        case .array(let v): return v.map(\.propertyList)
        case .dictionary(let v): return v.mapValues(\.propertyList)
        }
    }
}
import CoreFoundation

struct MigrationMark: Codable { var chapter: Int64; var title: String; var position: Int64 }
struct MigrationBookState: Codable {
    var key: String; var group: String; var pinned: Bool; var rate: Float
    var introSeconds: Int; var outroSeconds: Int; var done: [Int64]; var marks: [MigrationMark]
}
struct MigrationLocalFile: Codable {
    var bookId: Int64; var chapterIdx: Int; var originalName: String
    var reference: String // Never an old absolute path or bookmark.
}
struct MigrationPayload: Codable {
    var favorites: [FavoriteDTO]
    var histories: [HistoryDTO]
    var importedBooks: [ImportedBookDTO]
    var importedChapters: [ImportedChapterDTO]
    var books: [MigrationBookState]
    var defaults: [String: MigrationValue]
    var localFiles: [MigrationLocalFile]
    var counts: [String: Int] {
        ["favorites": favorites.count, "histories": histories.count, "importedBooks": importedBooks.count,
         "importedChapters": importedChapters.count, "books": books.count,
         "marks": books.reduce(0) { $0 + $1.marks.count }, "done": books.reduce(0) { $0 + $1.done.count },
         "defaults": defaults.count, "localFiles": localFiles.count]
    }
    static func key(_ src: String, _ id: Int64) -> String { "\(src):\(id)" }
    func validate() throws {
        func check(_ b: Bool, _ message: String) throws { if !b { throw MigrationError.invalid(message) } }
        func unique<T: Hashable>(_ a: [T]) -> Bool { Set(a).count == a.count }
        func validKey(_ value: String) -> Bool { value.range(of: #"^[A-Za-z0-9_.-]+:-?[0-9]+$"#, options: .regularExpression) != nil }
        for count in counts.values { try check((0...100000).contains(count), "记录过多") }
        try check(unique(favorites.map { Self.key($0.src, $0.albumId) }), "重复书架身份")
        try check(unique(histories.map { Self.key($0.src, $0.albumId) }), "重复历史身份")
        try check(unique(importedBooks.map(\.id)) && unique(importedChapters.map { "\($0.bookId):\($0.chapterIdx)" }), "重复本地书/章节")
        try check(unique(books.map(\.key)), "重复书籍设置")
        let ids = Set(importedBooks.map(\.id))
        for r in favorites { try check(validKey(Self.key(r.src, r.albumId)) && !r.title.isEmpty && r.title.count <= 10000 && r.createdAt >= 0, "书架字段无效") }
        for r in histories {
            try check(validKey(Self.key(r.src, r.albumId)) && !r.albumTitle.isEmpty && r.chapterIdx >= 0 &&
                      (0...31536000000).contains(r.positionMs) && (0...31536000000).contains(r.durationMs) && r.updatedAt >= 0, "历史字段无效")
        }
        for r in importedBooks { try check(r.id >= 0 && !r.title.isEmpty && r.title.count <= 10000 && !r.kind.isEmpty && r.createdAt >= 0, "本地书字段无效") }
        for r in importedChapters {
            try check(ids.contains(r.bookId) && r.chapterIdx >= 0 && !r.title.isEmpty && r.uri.count <= 10000, "本地章节外键/字段无效")
            let url = URL(string: r.uri)
            try check(r.uri.hasPrefix("needs-relink:") || ["https", "http", "tingyou-chapter", "bili"].contains(url?.scheme ?? ""), "本地 URI 必须重选或为支持的远程 URI")
        }
        for b in books {
            try check(validKey(b.key) && b.rate.isFinite && (0.5...4).contains(b.rate) &&
                      (0...600).contains(b.introSeconds) && (0...600).contains(b.outroSeconds) && unique(b.done), "书籍设置无效")
            try check(unique(b.marks.map { "\($0.chapter):\($0.position / 1000)" }), "书签重复")
            for m in b.marks { try check((0...31536000000).contains(m.position) && m.title.count <= 10000, "书签字段无效") }
        }
        try check(unique(localFiles.map(\.reference)), "本地映射重复")
        let needed = Set(importedChapters.filter { $0.uri.hasPrefix("needs-relink:") }.map(\.uri))
        try check(needed == Set(localFiles.map(\.reference)), "待重选章节与原件映射不全")
        for file in localFiles {
            try check(ids.contains(file.bookId) && !file.originalName.isEmpty && !file.originalName.contains("/") && !file.originalName.contains("\\") && file.originalName.utf8.count <= 1024 &&
                      file.reference == "needs-relink:\(file.bookId):\(file.chapterIdx)" &&
                      importedChapters.contains(where: { $0.bookId == file.bookId && $0.chapterIdx == file.chapterIdx && $0.uri == file.reference }), "本地映射无效")
        }
        for (key, value) in defaults {
            try check(MigrationDefaults.allowed(key), "偏好未列白名单：\(key)")
            try MigrationDefaults.validate(value, key: key)
            let blob = try PropertyListSerialization.data(fromPropertyList: ["value": value.propertyList], format: .binary, options: 0)
            try check(blob.count <= 8 * 1024 * 1024, "单项偏好超限")
            if key.hasPrefix("listening_") && key != "listening_last_day" && key != "listening_day" && key != "listening_queue" {
                func nonnegative(_ value: Any) -> Bool {
                    if let n = value as? NSNumber { return n.doubleValue.isFinite && n.doubleValue >= 0 && n.doubleValue <= 31536000000000 }
                    if let d = value as? [String: Any] { return d.values.allSatisfy(nonnegative) }
                    return true // title/hidden/date keys retain strings/arrays.
                }
                try check(nonnegative(value.propertyList), "统计存在负值/溢出")
            }
        }
    }
}

enum MigrationDefaults {
    static func validate(_ value: MigrationValue, key: String) throws {
        func invalid() throws { throw MigrationError.invalid("偏好字段类型或范围错误：" + key) }
        func number(_ value: MigrationValue) -> Double? {
            switch value { case .integer(let v): return Double(v); case .real(let v): return v; default: return nil }
        }
        let strings: Set<String> = ["profile_name", "profile_signature", "summary_base_url", "summary_model", "listening_day", "listening_last_day"]
        let bools: Set<String> = ["shelf_grid", "shelf_by_name", "auto_rewind", "auto_download_next", "discover_grid", "live_subtitles_enabled", "level_cached_audio", "trim_cached_silence"]
        let dictionaries: Set<String> = ["listening_daily_ms", "listening_hourly_ms", "listening_book_ms", "listening_book_daily_ms", "listening_book_hourly_ms"]
        if strings.contains(key) {
            guard case .string(let v) = value, v.utf8.count <= 65536 else { try invalid(); return }
        } else if bools.contains(key) || key.hasPrefix("source_enabled_") {
            guard case .bool = value else { try invalid(); return }
        } else if dictionaries.contains(key) {
            guard case .dictionary(let rows) = value, rows.count <= 200000 else { try invalid(); return }
            for (name, v) in rows {
                guard name.utf8.count <= 512, let n = number(v), n.isFinite, n >= 0, n <= 31536000000000 else { try invalid(); return }
            }
        } else if key == "listening_book_title" {
            guard case .dictionary(let rows) = value else { try invalid(); return }
            for (name, v) in rows { guard name.utf8.count <= 512, case .string(let text) = v, text.utf8.count <= 65536 else { try invalid(); return } }
        } else if key == "search_history" || key == "listening_book_hidden" {
            guard case .array(let rows) = value else { try invalid(); return }
            for v in rows { guard case .string(let text) = v, text.utf8.count <= 65536 else { try invalid(); return } }
        } else if key == "listening_queue" {
            guard case .data(let data) = value else { try invalid(); return }
            try MigrationEnvelope.validateJSONShape(data)
            let rows = try JSONDecoder().decode([Album].self, from: data)
            guard rows.count <= 100000 else { try invalid(); return }
        } else {
            guard let n = number(value), n.isFinite, n >= 0, n <= 31536000000000 else { try invalid(); return }
            if key == "playback_speed", !(0.5...4).contains(n) { try invalid() }
        }
    }
    static let exact: Set<String> = ["play_mode", "listening_queue", "theme_mode", "shelf_grid", "shelf_by_name", "shelf_layout", "auto_rewind", "rewind_seconds", "seek_step", "playback_speed", "auto_download_next", "auto_download_count", "search_history", "discover_grid", "profile_name", "profile_signature", "summary_base_url", "summary_model", "live_subtitles_enabled", "level_cached_audio", "trim_cached_silence", "shelf_updates_last_check", "listening_total_ms", "listening_today_ms", "listening_day", "listening_streak_days", "listening_last_day", "listening_daily_ms", "listening_hourly_ms", "listening_book_ms", "listening_book_daily_ms", "listening_book_hourly_ms", "listening_book_title", "listening_book_hidden"]
    static func allowed(_ key: String) -> Bool {
        if exact.contains(key) { return true }
        return ["total_", "new_", "source_enabled_"].contains { prefix in
            guard key.hasPrefix(prefix) else { return false }
            return key.dropFirst(prefix.count).range(of: #"^[A-Za-z0-9_.:-]{1,200}$"#, options: .regularExpression) != nil
        }
    }
}

