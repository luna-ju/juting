import Foundation
import SwiftData
import SwiftUI

@MainActor enum MigrationExporter {
    static func export(_ context: ModelContext) throws -> URL {
        // Existing progress writer/checkpoint gets flushed by the screen before snapshot.
        let favorites = try context.fetch(FetchDescriptor<FavoriteModel>()).map(FavoriteDTO.init)
        let histories = try context.fetch(FetchDescriptor<HistoryModel>()).map(HistoryDTO.init)
        let imported = try context.fetch(FetchDescriptor<ImportedBookModel>()).map(ImportedBookDTO.init)
        var chapters = try context.fetch(FetchDescriptor<ImportedChapterModel>()).map(ImportedChapterDTO.init)
        let defaults = UserDefaults.standard
        let library = ListeningLibrary.shared
        var keys = Set(favorites.map { MigrationPayload.key($0.src, $0.albumId) })
            .union(histories.map { MigrationPayload.key($0.src, $0.albumId) })
            .union(imported.map { "import:\($0.id)" }).union(library.keys)
        // Include settings for books removed from shelf/history as well.
        for key in defaults.dictionaryRepresentation().keys {
            for prefix in ["group_", "pin_", "speed_"] where key.hasPrefix(prefix) {
                let suffix = String(key.dropFirst(prefix.count))
                if suffix.range(of: #"^[A-Za-z0-9_.-]+:-?[0-9]+$"#, options: .regularExpression) != nil { keys.insert(suffix) }
            }
            for prefix in ["skip_intro_", "skip_outro_"] where key.hasPrefix(prefix) {
                let suffix = String(key.dropFirst(prefix.count))
                if let separator = suffix.lastIndex(of: "_"), Int64(suffix[suffix.index(after: separator)...]) != nil {
                    keys.insert(String(suffix[..<separator]) + ":" + String(suffix[suffix.index(after: separator)...]))
                }
            }
        }
        let states = keys.sorted().map { key in
            let skipKey = key.replacingOccurrences(of: ":", with: "_")
            let rate = defaults.object(forKey: "speed_" + key) as? NSNumber
            return MigrationBookState(key: key, group: defaults.string(forKey: "group_" + key) ?? "",
                pinned: defaults.bool(forKey: "pin_" + key), rate: rate?.floatValue ?? 1,
                introSeconds: defaults.integer(forKey: "skip_intro_" + skipKey),
                outroSeconds: defaults.integer(forKey: "skip_outro_" + skipKey),
                done: library.completed(key).sorted(), marks: library.bookmarks(key).map {
                    MigrationMark(chapter: $0.chapter, title: $0.title, position: $0.position)
                })
        }
        var selected: [String: MigrationValue] = [:]
        for (key, value) in defaults.dictionaryRepresentation() where MigrationDefaults.allowed(key) {
            selected[key] = try MigrationValue(value)
        }
        var files: [MigrationLocalFile] = []
        for index in chapters.indices {
            let uri = chapters[index].uri
            if URL(string: uri)?.isFileURL == true || uri.hasPrefix("/") {
                let row = chapters[index]
                let reference = "needs-relink:\(row.bookId):\(row.chapterIdx)"
                let name = URL(string: uri)?.lastPathComponent ?? URL(fileURLWithPath: uri).lastPathComponent
                files.append(MigrationLocalFile(bookId: row.bookId, chapterIdx: row.chapterIdx,
                    originalName: name.isEmpty ? "audio" : name, reference: reference))
                chapters[index].uri = reference
            }
        }
        var attachments: [String: Data] = [:]
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for directory in ["Transcripts", "ChapterSummaries", "ProfileAvatar"] {
            let folder = support.appendingPathComponent(directory)
            guard FileManager.default.fileExists(atPath: folder.path) else { continue }
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw MigrationError.invalid("附件目录有非普通文件") }
                guard (values.fileSize ?? Int.max) <= 24 * 1024 * 1024 else { throw MigrationError.invalid("单附件超限") }
                attachments[directory + "/" + file.lastPathComponent] = try Data(contentsOf: file)
            }
        }
        let payload = MigrationPayload(favorites: favorites, histories: histories, importedBooks: imported,
            importedChapters: chapters, books: states, defaults: selected, localFiles: files)
        let data = try MigrationEnvelope.encode(payload, attachments: attachments, sourceVersion: "juting-1.3.3-build31",
            warnings: ["不含可重下载音频和任何钥匙串密钥", "本地原件请另存副本，导入后重选映射"])
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("橘听完整迁移-" + UUID().uuidString + ".jtmigration")
        try data.write(to: output, options: .atomic)
        guard try Data(contentsOf: output) == data else { throw MigrationError.invalid("写后校验失败") }
        return output
    }
}

struct MigrationExportScreen: View {
    @Environment(\.modelContext) private var context
    @Environment(\.appContainer) private var container
    @State private var output: URL?
    @State private var showShare = false
    @State private var busy = false
    @State private var status = "导出前暂停并保存最新进度；不迁移原数据库结构"
    var body: some View {
        List {
            Text("包含本地书逻辑记录、统计、文稿、小结。音频原件另行保存；AI 密钥不导出。")
            Button("生成完整迁移档案") {
                busy = true
                Task { @MainActor in
                defer { busy = false }
                do {
                    container?.playbackManager.pause()
                    container?.playbackManager.saveProgress()
                    let deadline = Date().addingTimeInterval(15)
                    while container?.playbackManager.isHistoryWriteIdle == false {
                        guard Date() < deadline else { throw MigrationError.invalid("历史写入未排空，请重试") }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    try PlaybackCheckpoint.restore(into: context)
                    try context.save()
                    output = try MigrationExporter.export(context)
                    status = "导出完成，保存到 LiveContainer 外，再交新 App 导入"
                    showShare = true
                } catch { output = nil; status = "未导出：" + error.localizedDescription }
            }
            }.disabled(busy)
            Text(status)
        }.navigationTitle("完整迁移")
        .sheet(isPresented: $showShare) { if let output { IPAShareSheet(fileURL: output) } }
    }
}

