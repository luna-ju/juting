import Foundation
import SwiftData
import SwiftUI

@MainActor
@Observable
final class AppContainer {
    private(set) var storageRecoveryMessage: String?
    let modelContainer: ModelContainer
    let apiClient: APIClient
    let playbackManager: PlaybackManager
    let albumRepository: AlbumRepository
    let sourceRouter: SourceRouter
    let importService: ImportService
    let themeStore: ThemeStore
    let appIconStore: AppIconStore
    let listeningTimeStore: ListeningTimeStore
    let skipSettingsStore: SkipSettingsStore
    let sourceEnabledStore: SourceEnabledStore
    let shelfLayoutStore: ShelfLayoutStore
    let shelfUpdates = ShelfUpdates()

    init() {
        let schema = Schema([
            FavoriteModel.self,
            HistoryModel.self,
            ImportedBookModel.self,
            ImportedChapterModel.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        // Open failure keeps the original database and both SQLite sidecars.
        let storage = Self.loadContainer(schema: schema, config: config)
        modelContainer = storage.container
        storageRecoveryMessage = storage.message

        apiClient = APIClient()

        let ctx = modelContainer.mainContext
        albumRepository = AlbumRepository(apiClient: apiClient, modelContext: ctx)
        // build 45 · 反馈 3：悦听有声书（ytysxs）全链摘除——
        // ytysxsCookieStore / YtysxsAdapter 装配删除（KeychainTokenStore
        // 专用链随源一并删除，唯一消费方即悦听验证闭环）。
        let biliAdapter = BiliAdapter()
        let biliSearchApi = BiliSearchApi(adapter: biliAdapter)
        sourceRouter = SourceRouter(
            apiClient: apiClient,
            albumRepository: albumRepository,
            biliAdapter: biliAdapter,
            biliSearchApi: biliSearchApi)
        // P0-1：PlaybackManager 通过 AVAssetResourceLoaderDelegate 接管
        // tingyou-chapter:// 占位 URI，播放时实时向 PlaybackRepository 解析真实直链。
        listeningTimeStore = ListeningTimeStore()
        playbackManager = PlaybackManager(playbackRepository: sourceRouter.playbackRepository,
                                          listeningTimeStore: listeningTimeStore)
        ChapterDownloadManager.shared.configure(repository: sourceRouter.playbackRepository)
        playbackManager.queueHistory = { book in
            let src = book.source
            let id = book.albumId
            var query = FetchDescriptor<HistoryModel>(
                predicate: #Predicate { $0.src == src && $0.albumId == id },
                sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
            query.fetchLimit = 1
            guard let item = try? ctx.fetch(query).first else { return nil }
            return HistorySnapshot(item)
        }
        playbackManager.queueLoader = { [sourceRouter] book in
            try await sourceRouter.chapters(src: book.source, albumId: book.albumId, detailPath: book.detailPath)
        }
        // Bug 2：播放历史落库出口接线（起播/切章/5s 节流/暂停 → HistoryModel upsert）
        playbackManager.historyRecorder = albumRepository
        importService = ImportService(modelContext: ctx)

        themeStore = ThemeStore()
        appIconStore = AppIconStore()
        skipSettingsStore = SkipSettingsStore()
        sourceEnabledStore = SourceEnabledStore()
        shelfLayoutStore = ShelfLayoutStore()
    }
}

extension EnvironmentValues {
    @Entry var appContainer: AppContainer? = nil
}

extension AppContainer {
    /// Non-destructive recovery: preserve the original files and show the recovery state.
    private static func loadContainer(
        schema: Schema, config: ModelConfiguration
    ) -> (container: ModelContainer, message: String?) {
        if let container = try? ModelContainer(for: schema, configurations: [config]) {
            return (container, nil)
        }
        let recoveryURL = config.url.deletingLastPathComponent().appendingPathComponent("juting-recovery.store")
        let recovery = ModelConfiguration(schema: schema, url: recoveryURL)
        if let container = try? ModelContainer(for: schema, configurations: [recovery]) {
            return (container, "书架数据库暂时无法打开。原数据库及日志已保留，未删除；当前使用独立恢复库。请保留 App 数据，勿卸载。可在设置中导入此前备份；原库恢复后，如需合并本次新增书籍，请先导出恢复库备份。")
        }
        let memoryConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return (try! ModelContainer(for: schema, configurations: [memoryConfig]),
                "当前无法写入数据库，原文件已保留。临时会话的数据在退出后不会保存，请先释放存储空间，并在退出前导出备份。")
    }
}

extension View {
    func environment(_ container: AppContainer) -> some View {
        self.environment(\.appContainer, container)
    }
}
