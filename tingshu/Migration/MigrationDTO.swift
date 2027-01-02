import Foundation
import SwiftData

struct FavoriteDTO: Codable {
    var src: String
    var albumId: Int64
    var title: String
    var author: String?
    var teller: String?
    var coverUrl: String?
    var chapterCount: Int?
    var status: Int?
    var lastChapterIdx: Int?
    var detailPath: String?
    var createdAt: Int64
    init(_ model: FavoriteModel) {
        src = model.src
        albumId = model.albumId
        title = model.title
        author = model.author
        teller = model.teller
        coverUrl = model.coverUrl
        chapterCount = model.chapterCount
        status = model.status
        lastChapterIdx = model.lastChapterIdx
        detailPath = model.detailPath
        createdAt = model.createdAt
    }
    func model() -> FavoriteModel {
        let row = FavoriteModel(src: src, albumId: albumId, title: title, author: author, teller: teller, coverUrl: coverUrl, chapterCount: chapterCount, status: status, lastChapterIdx: lastChapterIdx, detailPath: detailPath, createdAt: createdAt)
        return row
    }
}

struct HistoryDTO: Codable {
    var src: String
    var albumId: Int64
    var albumTitle: String
    var coverUrl: String?
    var chapterIdx: Int
    var chapterTitle: String
    var positionMs: Int64
    var durationMs: Int64
    var detailPath: String?
    var updatedAt: Int64
    var hiddenFromHistory: Bool?
    init(_ model: HistoryModel) {
        src = model.src
        albumId = model.albumId
        albumTitle = model.albumTitle
        coverUrl = model.coverUrl
        chapterIdx = model.chapterIdx
        chapterTitle = model.chapterTitle
        positionMs = model.positionMs
        durationMs = model.durationMs
        detailPath = model.detailPath
        updatedAt = model.updatedAt
        hiddenFromHistory = model.hiddenFromHistory
    }
    func model() -> HistoryModel {
        let row = HistoryModel(src: src, albumId: albumId, albumTitle: albumTitle, coverUrl: coverUrl, chapterIdx: chapterIdx, chapterTitle: chapterTitle, positionMs: positionMs, durationMs: durationMs, detailPath: detailPath, updatedAt: updatedAt)
        row.hiddenFromHistory = hiddenFromHistory
        return row
    }
}

struct ImportedBookDTO: Codable {
    var id: Int64
    var title: String
    var kind: String
    var meta: String?
    var createdAt: Int64
    init(_ model: ImportedBookModel) {
        id = model.id
        title = model.title
        kind = model.kind
        meta = model.meta
        createdAt = model.createdAt
    }
    func model() -> ImportedBookModel {
        let row = ImportedBookModel(id: id, title: title, kind: kind, meta: meta, createdAt: createdAt)
        return row
    }
}

struct ImportedChapterDTO: Codable {
    var bookId: Int64
    var chapterIdx: Int
    var title: String
    var uri: String
    init(_ model: ImportedChapterModel) {
        bookId = model.bookId
        chapterIdx = model.chapterIdx
        title = model.title
        uri = model.uri
    }
    func model() -> ImportedChapterModel {
        let row = ImportedChapterModel(bookId: bookId, chapterIdx: chapterIdx, title: title, uri: uri)
        return row
    }
}
