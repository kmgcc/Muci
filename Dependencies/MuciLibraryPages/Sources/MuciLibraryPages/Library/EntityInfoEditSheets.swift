//
//  EntityInfoEditSheets.swift
//  kmgccc_player
//
//  The artist and album information editors (design §5.3), on drafts read
//  from the library database. Saving a new name that another artist or album
//  already has merges the two.
//

import AppKit
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciMetadata
import MuciModels
import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI
import UniformTypeIdentifiers

public struct ArtistInfoEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryCacheServices.self) private var cacheServices
    @EnvironmentObject private var themeStore: ThemeStore

    let editor: StoreEntityEditor
    let artistID: String

    @State private var original: ArtistEditOriginal?
    @State private var draft = ArtistEditDraft()
    @State private var isImportingArtwork = false
    @State private var isMetadataLookupInFlight = false
    @State private var metadataMessage: String?
    @State private var isArtworkLookupInFlight = false
    @State private var isArtworkGenerationInFlight = false
    @State private var artworkMessage: String?
    @State private var artworkCandidates: [CoverCandidate] = []
    @State private var selectedArtworkCandidate: CoverCandidate?
    @State private var selectedTab: EntityEditorTab = .artworkAndBasics
    @State private var isSaving = false
    @State private var saveFailureMessage: String?

    public init(editor: StoreEntityEditor, artistID: String) {
        self.editor = editor
        self.artistID = artistID
    }

    public var body: some View {
        Group {
            if let original {
                sheet(original)
            } else {
                ProgressView()
                    .frame(width: 560, height: 720)
            }
        }
        .task { await load() }
    }

    private func sheet(_ original: ArtistEditOriginal) -> some View {
        metadataEntitySheet(
            title: "编辑艺人信息",
            systemImage: "person.crop.circle",
            canSave: StoreEntityEditor.hasChanges(draft, from: original) && !isSaving,
            message: saveFailureMessage,
            tabs: [.artworkAndBasics, .details],
            selection: $selectedTab,
            onCancel: { dismiss() },
            onSave: { save(over: original) }
        ) { tab in
            switch tab {
            case .artworkAndBasics:
                artworkEditor(
                    data: draft.artworkData,
                    isLoading: isArtworkLookupInFlight,
                    error: artworkMessage,
                    candidates: artworkCandidates,
                    selectedCandidate: selectedArtworkCandidate,
                    chooseImage: { isImportingArtwork = true },
                    searchArtwork: { searchArtwork(original) },
                    generateArtworkTitle: "生成封面",
                    isGeneratingArtwork: isArtworkGenerationInFlight,
                    generateArtwork: { generateArtwork(original) },
                    selectCandidate: { candidate in
                        selectedArtworkCandidate = candidate
                        draft.artworkData = candidate.imageData
                        artworkMessage = nil
                    }
                )
                SettingsSection("基础信息") {
                    labeledField("艺人名称", prompt: "艺人名称", text: $draft.name)
                }
                labeledEditor("介绍", prompt: "添加艺人介绍…", text: $draft.description)
            case .details:
                metadataLookupButton(
                    isLoading: isMetadataLookupInFlight, message: metadataMessage,
                    info: "联网查找这位艺人，补全介绍、标签与地区。"
                ) {
                    fetchMetadata(original)
                }

                SettingsSection("详细信息") {
                    VStack(alignment: .leading, spacing: TrackInfoEditorLayout.rowSpacing) {
                        labeledField("流派 / 标签", prompt: "用逗号分隔", text: $draft.genreTagsText)
                        labeledField("地区", prompt: "地区", text: $draft.region)
                        labeledField("外文名", prompt: "外文名", text: $draft.foreignName)
                    }
                }

                readonlyMetadataBlock(rows: [
                    ("QQ 音乐 Singer MID", draft.qqMusicSingerMid),
                    ("来源", draft.metadataSource),
                    ("获取时间", draft.metadataFetchedAt.map(formatMetadataDate) ?? ""),
                    ("置信度", draft.metadataConfidence.map { String(format: "%.2f", $0) } ?? ""),
                ])
            }
        }
        .tint(themeStore.accentColor)
        .fileImporter(
            isPresented: $isImportingArtwork,
            allowedContentTypes: [UTType.jpeg, UTType.png, UTType.heic, UTType.tiff],
            allowsMultipleSelection: false
        ) { result in
            guard let data = importedArtwork(result) else { return }
            draft.artworkData = data
            selectedArtworkCandidate = nil
            artworkMessage = nil
        }
    }

    private func load() async {
        guard original == nil else { return }
        do {
            guard let loaded = try await editor.loadArtist(artistID) else {
                dismiss()
                return
            }
            original = loaded
            draft = loaded.draft
        } catch {
            Log.warning("[LibraryStore] artist editor not loaded: \(error)", category: .library)
            dismiss()
        }
    }

    private var hasRecordedMetadataSource: Bool {
        !TrackEditValues.trimmed(draft.qqMusicSingerMid).isEmpty
            || !TrackEditValues.trimmed(draft.metadataSource).isEmpty
            || draft.metadataFetchedAt != nil
            || draft.metadataConfidence != nil
    }

    private func fetchMetadata(_ original: ArtistEditOriginal) {
        let name = original.draft.name
        guard !LibraryNormalization.isUnknownArtist(name) else {
            metadataMessage = "没有可补全字段"
            return
        }
        isMetadataLookupInFlight = true
        metadataMessage = nil
        let singerMid = TrackEditValues.trimmed(draft.qqMusicSingerMid)
        Task {
            defer { isMetadataLookupInFlight = false }
            let detail: ArtistMetadataDetail?
            do {
                detail = try await MetadataDetailCoordinator.shared.fetchArtistDetail(
                    name: name, singerMid: singerMid.isEmpty ? nil : singerMid)
            } catch {
                Log.warning("[MetadataDetail] artist draft failed artist=\(name) reason=\(error)", category: .library)
                detail = nil
            }
            guard let detail, draft.fillEmpty(from: detail) else {
                metadataMessage = hasRecordedMetadataSource ? "QQMusic 未返回介绍/标签等字段" : "没有可补全字段"
                return
            }
            metadataMessage = "已补全缺失字段"
        }
    }

    private func searchArtwork(_ original: ArtistEditOriginal) {
        let name = original.draft.name
        isArtworkLookupInFlight = true
        artworkMessage = nil
        artworkCandidates = []
        selectedArtworkCandidate = nil
        let coordinator = cacheServices.artistArtworkProviderCoordinator
        Task {
            defer { isArtworkLookupInFlight = false }
            var candidates: [CoverCandidate] = []
            if !LibraryNormalization.isUnknownArtist(name) {
                do {
                    candidates = try await coordinator.searchCandidates(artist: name)
                } catch {
                    Log.warning("[QQMusicCover] artist manual candidates failed artist=\(name) reason=\(error)", category: .import)
                }
            }
            artworkCandidates = candidates
            artworkMessage = candidates.isEmpty ? "没有找到可用封面" : nil
        }
    }

    private func generateArtwork(_ original: ArtistEditOriginal) {
        guard !isArtworkGenerationInFlight else { return }
        isArtworkGenerationInFlight = true
        artworkMessage = nil
        Task {
            defer { isArtworkGenerationInFlight = false }
            let sources = await editor.coverSources(ofArtist: original.id)
            let image = await ArtistArtworkGenerator.shared.generateArtwork(
                artistName: original.draft.name, trackSources: sources,
                pixelSide: ArtistArtworkGenerator.headerPixelSide)
            guard let pngData = image?.pngData() else {
                artworkMessage = "无法生成封面"
                return
            }
            draft.artworkData = pngData
            selectedArtworkCandidate = nil
        }
    }

    private func save(over original: ArtistEditOriginal) {
        guard !isSaving else { return }
        isSaving = true
        saveFailureMessage = nil
        let draft = draft
        Task {
            defer { isSaving = false }
            do {
                _ = try await editor.saveArtist(draft, over: original)
                dismiss()
            } catch {
                Log.warning("[LibraryStore] artist edit not saved: \(error)", category: .library)
                saveFailureMessage = "无法保存，请重试。"
            }
        }
    }
}

public struct AlbumInfoEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryCacheServices.self) private var cacheServices
    @Environment(CoverDownloadService.self) private var coverDownloadService
    @Environment(NetEaseCoverService.self) private var netEaseCoverService
    @EnvironmentObject private var themeStore: ThemeStore

    let editor: StoreEntityEditor
    let albumID: String

    @State private var original: AlbumEditOriginal?
    @State private var draft = AlbumEditDraft()
    @State private var albumMotionQuery: MusicEnrichmentQuery?
    @State private var isImportingArtwork = false
    @State private var isMetadataLookupInFlight = false
    @State private var metadataMessage: String?
    @State private var isOrderingInFlight = false
    @State private var orderingMessage: String?
    @State private var orderSearchTitle = ""
    @State private var orderSearchArtist = ""
    @State private var orderCandidates: [CatalogAlbumCandidate] = []
    @State private var appliedOrderCandidateID: String?
    @State private var isOrderSearchInFlight = false
    @State private var orderSearchMessage: String?
    @State private var isArtworkGenerationInFlight = false
    @State private var artworkMessage: String?
    @State private var artworkMessageIsError = false
    @State private var coverCoordinator: CoverSearchCoordinator?
    @State private var selectedTab: EntityEditorTab = .artworkAndBasics
    @State private var pendingMotionCandidate: MusicEnrichmentResult?
    @State private var pendingMotionVideo: MotionVideoImportSelection?
    @State private var pendingMotionClear: AlbumMotionClear?
    @State private var isMotionImportValidating = false
    @State private var isSaving = false
    @State private var saveFailureMessage: String?

    public init(editor: StoreEntityEditor, albumID: String) {
        self.editor = editor
        self.albumID = albumID
    }

    public var body: some View {
        Group {
            if let original {
                sheet(original)
            } else {
                ProgressView()
                    .frame(width: 560, height: 720)
            }
        }
        .task { await load() }
        .onDisappear {
            coverCoordinator?.cancelSearch()
            pendingMotionVideo = nil
        }
    }

    private func sheet(_ original: AlbumEditOriginal) -> some View {
        metadataEntitySheet(
            title: "编辑专辑信息",
            systemImage: "rectangle.stack",
            canSave: (StoreEntityEditor.hasChanges(draft, from: original) || hasMotionChange)
                && !isSaving && !isMotionImportValidating,
            message: saveFailureMessage,
            tabs: EntityEditorTab.allCases,
            selection: $selectedTab,
            onCancel: { dismiss() },
            onSave: { save(over: original) }
        ) { tab in
            switch tab {
            case .artworkAndBasics:
                artworkEditor(
                    data: draft.artworkData,
                    fallbackURL: original.fallbackArtworkURL,
                    isLoading: coverCoordinator?.isLoading == true,
                    error: artworkMessageIsError ? (artworkMessage ?? coverCoordinator?.error) : coverCoordinator?.error,
                    status: artworkMessageIsError ? nil : artworkMessage,
                    candidates: coverCoordinator?.candidates ?? [],
                    selectedCandidate: coverCoordinator?.selectedForPreview,
                    chooseImage: { isImportingArtwork = true },
                    searchArtwork: { searchArtwork(original) },
                    generateArtworkTitle: "使用歌曲封面",
                    isGeneratingArtwork: isArtworkGenerationInFlight,
                    generateArtwork: { useTrackArtwork(original) },
                    selectCandidate: { candidate in
                        coverCoordinator?.selectForPreview(candidate)
                        draft.artworkData = candidate.imageData
                        artworkMessage = nil
                        artworkMessageIsError = false
                    }
                )
                AlbumMotionArtworkSection(
                    query: albumMotionQuery,
                    albumTitle: original.draft.title,
                    albumArtist: original.artist,
                    selection: $pendingMotionCandidate,
                    importedVideo: $pendingMotionVideo,
                    isValidatingImport: $isMotionImportValidating,
                    pendingClear: $pendingMotionClear
                )
                SettingsSection("基础信息") {
                    VStack(alignment: .leading, spacing: TrackInfoEditorLayout.rowSpacing) {
                        labeledField("专辑名称", prompt: "专辑名称", text: $draft.title)
                        labeledField("发行年份", prompt: "YYYY", text: $draft.releaseYearText)
                        labeledField("发行日期", prompt: "YYYY-MM-DD", text: $draft.releaseDateText)
                        labeledField("专辑类型", prompt: "专辑类型", text: $draft.albumType)
                    }
                }
                labeledEditor("介绍", prompt: "添加专辑介绍…", text: $draft.description)
            case .details:
                trackOrderSection(original)

                metadataLookupButton(
                    isLoading: isMetadataLookupInFlight, message: metadataMessage,
                    info: "联网查找这张专辑，补全介绍、类型与发行信息。"
                ) {
                    fetchMetadata(original)
                }

                SettingsSection("详细信息") {
                    VStack(alignment: .leading, spacing: TrackInfoEditorLayout.rowSpacing) {
                        labeledField("流派 / 标签", prompt: "用逗号分隔", text: $draft.genreTagsText)
                        labeledField("语言", prompt: "语言", text: $draft.language)
                        labeledField("厂牌 / 公司", prompt: "厂牌或公司", text: $draft.labelOrCompany)
                    }
                }

                readonlyMetadataBlock(rows: [
                    ("QQ 音乐 Album MID", draft.qqMusicAlbumMid),
                    ("来源", draft.metadataSource),
                    ("获取时间", draft.metadataFetchedAt.map(formatMetadataDate) ?? ""),
                    ("置信度", draft.metadataConfidence.map { String(format: "%.2f", $0) } ?? ""),
                ])

                SettingsSection("响度") {
                    SettingsSwitchRow(
                        title: "专辑内响度统一",
                        isOn: $draft.loudnessUnified
                    )
                }
            }
        }
        .tint(themeStore.accentColor)
        .fileImporter(
            isPresented: $isImportingArtwork,
            allowedContentTypes: [UTType.jpeg, UTType.png, UTType.heic, UTType.tiff],
            allowsMultipleSelection: false
        ) { result in
            guard let data = importedArtwork(result) else { return }
            draft.artworkData = data
            coverCoordinator?.clear()
            artworkMessage = nil
            artworkMessageIsError = false
        }
    }

    private func load() async {
        guard original == nil else { return }
        coverCoordinator = CoverSearchCoordinator(
            coverDownloadService: coverDownloadService,
            netEaseCoverService: netEaseCoverService,
            qqMusicCoverService: cacheServices.qqMusicCoverService
        )
        do {
            guard let loaded = try await editor.loadAlbum(albumID) else {
                dismiss()
                return
            }
            original = loaded
            draft = loaded.draft
            orderSearchTitle = loaded.draft.title
            orderSearchArtist = loaded.artist
            albumMotionQuery = await editor.motionQuery(ofAlbum: albumID)
        } catch {
            Log.warning("[LibraryStore] album editor not loaded: \(error)", category: .library)
            dismiss()
        }
    }

    private var hasMotionChange: Bool {
        pendingMotionCandidate != nil || pendingMotionVideo != nil || pendingMotionClear != nil
    }

    private func trackOrderSection(_ original: AlbumEditOriginal) -> some View {
        SettingsSection(
            "曲序",
            info: "按网络上的专辑曲序排列歌曲；联网整理后，歌曲前的数字会显示专辑内的实际轨号。"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Button {
                        organizeTrackOrder(original)
                    } label: {
                        Label("联网整理曲序", systemImage: "arrow.up.arrow.down")
                    }
                    .buttonStyle(AppPanelButtonStyle())
                    .font(.system(size: SettingsStyleTokens.rowFontSize, weight: .medium))
                    .disabled(isOrderingInFlight)

                    if isOrderingInFlight {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if let orderingMessage {
                        Text(orderingMessage)
                            .settingsDescriptionStyle()
                    }
                }

                HStack(spacing: 8) {
                    TextField("专辑名称", text: $orderSearchTitle)
                    TextField("艺人", text: $orderSearchArtist)
                    Button("搜索") { searchOrderCandidates() }
                        .buttonStyle(AppPanelButtonStyle())
                        .disabled(isOrderSearchInFlight || isOrderingInFlight || orderSearchIsEmpty)
                    if isOrderSearchInFlight {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .textFieldStyle(.roundedBorder)

                if let orderSearchMessage {
                    Text(orderSearchMessage)
                        .settingsDescriptionStyle()
                }

                ForEach(orderCandidates) { candidate in
                    orderCandidateRow(candidate, original: original)
                }
            }
        }
    }

    private var orderSearchIsEmpty: Bool {
        TrackEditValues.trimmed(orderSearchTitle).isEmpty && TrackEditValues.trimmed(orderSearchArtist).isEmpty
    }

    private func orderCandidateRow(_ candidate: CatalogAlbumCandidate, original: AlbumEditOriginal) -> some View {
        Button {
            organizeTrackOrder(original, using: candidate)
        } label: {
            HStack(spacing: 10) {
                AsyncImage(url: candidate.artworkURL) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } placeholder: {
                    themeStore.appForegroundPalette.primaryColor.opacity(0.08)
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.title)
                        .font(.subheadline)
                        .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                    Text(candidate.artist)
                        .font(.caption)
                        .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                }
                .lineLimit(1)

                Spacer(minLength: 0)
                if appliedOrderCandidateID == candidate.id {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(themeStore.accentColor)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .appPopupContentBackground()
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOrderingInFlight)
        .accessibilityLabel("按此专辑整理曲序：\(candidate.title)，\(candidate.artist)")
        .accessibilityAddTraits(appliedOrderCandidateID == candidate.id ? .isSelected : [])
    }

    private func searchOrderCandidates() {
        guard !isOrderSearchInFlight, !orderSearchIsEmpty else { return }
        isOrderSearchInFlight = true
        orderSearchMessage = nil
        orderCandidates = []
        appliedOrderCandidateID = nil
        let title = TrackEditValues.trimmed(orderSearchTitle)
        let artist = TrackEditValues.trimmed(orderSearchArtist)
        Task {
            defer { isOrderSearchInFlight = false }
            do {
                orderCandidates = try await editor.searchCatalogAlbums(title: title, artist: artist)
                if orderCandidates.isEmpty { orderSearchMessage = "未在网络上找到相关专辑" }
            } catch {
                orderSearchMessage = AlbumCatalogOrderResolver.requestFailedDetail
            }
        }
    }

    private func organizeTrackOrder(_ original: AlbumEditOriginal, using candidate: CatalogAlbumCandidate? = nil) {
        guard !isOrderingInFlight else { return }
        guard candidate != nil || TrackEditValues.trimmed(draft.title) == original.draft.title else {
            orderingMessage = "请先保存专辑名称"
            return
        }
        isOrderingInFlight = true
        orderingMessage = nil
        appliedOrderCandidateID = nil
        Task {
            let outcome = await editor.organizeTrackOrder(original.id, catalogAlbumID: candidate?.id)
            isOrderingInFlight = false
            if let candidate, !outcome.updatedAlbumIDs.isEmpty {
                appliedOrderCandidateID = candidate.id
                // The metadata lookup and later ordering follow the same album.
                draft.qqMusicAlbumMid = candidate.id
            }
            if outcome.updatedAlbumCount > 0 {
                orderingMessage = "已按专辑曲序排列"
            } else if let failure = outcome.failures.first {
                orderingMessage = failure.detail
            } else {
                orderingMessage = "曲序已是最新"
            }
        }
    }

    private func fetchMetadata(_ original: AlbumEditOriginal) {
        let title = original.draft.title
        guard !LibraryNormalization.isUnknownAlbum(title) else {
            metadataMessage = "没有可补全字段"
            return
        }
        isMetadataLookupInFlight = true
        metadataMessage = nil
        let albumMid = TrackEditValues.trimmed(draft.qqMusicAlbumMid)
        Task {
            defer { isMetadataLookupInFlight = false }
            let detail: AlbumMetadataDetail?
            do {
                detail = try await MetadataDetailCoordinator.shared.fetchAlbumDetail(
                    album: title, artist: original.artist, albumMid: albumMid.isEmpty ? nil : albumMid)
            } catch {
                Log.warning("[MetadataDetail] album draft failed album=\(title) reason=\(error)", category: .library)
                detail = nil
            }
            guard let detail, draft.fillEmpty(from: detail) else {
                metadataMessage = "没有可补全字段"
                return
            }
            metadataMessage = "已补全缺失字段"
        }
    }

    private func searchArtwork(_ original: AlbumEditOriginal) {
        guard !LibraryNormalization.isUnknownAlbum(original.draft.title) else {
            artworkMessage = "未知专辑不支持在线查找封面"
            artworkMessageIsError = true
            return
        }
        artworkMessage = nil
        artworkMessageIsError = false
        Task {
            await coverCoordinator?.search(
                artist: original.artist,
                album: original.draft.title,
                title: nil,
                duration: nil
            )
        }
    }

    private func useTrackArtwork(_ original: AlbumEditOriginal) {
        guard !isArtworkGenerationInFlight else { return }
        isArtworkGenerationInFlight = true
        artworkMessage = nil
        artworkMessageIsError = false
        Task {
            defer { isArtworkGenerationInFlight = false }
            guard let data = await editor.firstTrackArtwork(of: original), !data.isEmpty else {
                artworkMessage = "没有可用的歌曲封面"
                artworkMessageIsError = true
                return
            }
            draft.artworkData = data
            coverCoordinator?.clear()
            artworkMessage = "已使用歌曲封面，保存后生效"
            artworkMessageIsError = false
        }
    }

    private func save(over original: AlbumEditOriginal) {
        guard !isSaving else { return }
        let draft = draft
        let motionQuery = albumMotionQuery
        let candidate = pendingMotionCandidate
        let video = pendingMotionVideo
        let clear = pendingMotionClear
        isSaving = true
        saveFailureMessage = nil
        Task {
            defer { isSaving = false }
            // The album's motion artwork is keyed by its current name, so it
            // is stored before a rename takes effect.
            if let motionQuery {
                let service = cacheServices.musicEnrichmentService
                do {
                    if let video {
                        try await service.importAlbumMotionVideo(from: video.url, for: motionQuery)
                    } else if let candidate {
                        try await service.setAlbumMotion(candidate, for: motionQuery)
                    } else if let clear {
                        try await service.clearAlbumMotion(for: motionQuery, resumeAutomatic: clear == .automatic)
                    }
                } catch {
                    Log.warning("[MusicEnrichment] event=album-motion-save-failed errorType=\(String(describing: type(of: error)))", category: .library)
                    saveFailureMessage = (error as? MotionVideoImportError)?.errorDescription ?? "动态封面保存失败，请重试。"
                    return
                }
            }
            do {
                _ = try await editor.saveAlbum(draft, over: original)
                dismiss()
            } catch {
                Log.warning("[LibraryStore] album edit not saved: \(error)", category: .library)
                saveFailureMessage = "无法保存，请重试。"
            }
        }
    }
}

/// Pages of the album and artist editors.
nonisolated enum EntityEditorTab: Int, CaseIterable, Identifiable, InfoEditorTab {
    case artworkAndBasics
    case details

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .artworkAndBasics: "封面与基础"
        case .details: "更多信息"
        }
    }
}

// MARK: - Shared pieces

private func metadataEntitySheet<Tab: InfoEditorTab, Page: View>(
    title: String,
    systemImage: String,
    canSave: Bool,
    message: String? = nil,
    tabs: [Tab],
    selection: Binding<Tab>,
    onCancel: @escaping () -> Void,
    onSave: @escaping () -> Void,
    @ViewBuilder page: @escaping (Tab) -> Page
) -> some View {
    AppPopupFrame(title: title, systemImage: systemImage, onClose: onCancel) {
        VStack(alignment: .leading, spacing: 12) {
            TrackInfoEditorTabBar(tabs: tabs, selection: selection)
            TrackInfoEditorTabPages(tabs: tabs, selection: selection.wrappedValue) { tab in
                AppPopupScrollRegion {
                    VStack(alignment: .leading, spacing: SettingsStyleTokens.sectionSpacing) { page(tab) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, TrackInfoEditorLayout.pageBottomRoom)
                }
            }
            if let message {
                Text(message)
                    .font(.system(size: SettingsStyleTokens.descriptionFontSize))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .trackInfoEditorSettingsStyle()
    } footer: {
        AppPopupActionGroup {
            Button("取消", action: onCancel)
                .buttonStyle(AppDialogGlassButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button("保存", action: onSave)
                .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }
    }
    .frame(width: 560, height: 720)
    .dismissTextEditingOnOutsideClick()
}

private func artworkEditor(
    data: Data?,
    fallbackURL: URL? = nil,
    isLoading: Bool,
    error: String?,
    status: String? = nil,
    candidates: [CoverCandidate],
    selectedCandidate: CoverCandidate?,
    chooseImage: @escaping () -> Void,
    searchArtwork: @escaping () -> Void,
    generateArtworkTitle: String?,
    isGeneratingArtwork: Bool,
    generateArtwork: (() -> Void)?,
    selectCandidate: @escaping (CoverCandidate) -> Void
) -> some View {
    SettingsSection("封面") {
        HStack(spacing: 16) {
            ZStack {
                Group {
                    if let data, let image = NSImage(data: data) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else if data == nil, let fallbackURL, let image = NSImage(contentsOf: fallbackURL) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "photo")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 100, height: 100)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 10))

                if isLoading || isGeneratingArtwork {
                    ProgressView()
                        .controlSize(.small)
                        .padding(8)
                        .background(.regularMaterial)
                        .clipShape(Circle())
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Button("选择图片", action: chooseImage)
                    .buttonStyle(AppPanelButtonStyle())
                    .font(.system(size: SettingsStyleTokens.rowFontSize, weight: .medium))

                Button("查找封面", action: searchArtwork)
                    .buttonStyle(AppPanelButtonStyle())
                    .font(.system(size: SettingsStyleTokens.rowFontSize, weight: .medium))
                    .disabled(isLoading)

                if let generateArtworkTitle, let generateArtwork {
                    Button(generateArtworkTitle, action: generateArtwork)
                        .buttonStyle(AppPanelButtonStyle())
                        .font(.system(size: SettingsStyleTokens.rowFontSize, weight: .medium))
                        .disabled(isGeneratingArtwork)
                }

                if let error {
                    Text(error)
                        .font(.system(size: SettingsStyleTokens.descriptionFontSize))
                        .foregroundStyle(.red)
                } else if let status {
                    Text(status)
                        .settingsDescriptionStyle()
                }
            }

            if !candidates.isEmpty {
                CoverCandidateStripView(
                    candidates: candidates,
                    selectedCandidate: selectedCandidate,
                    onSelect: selectCandidate
                )
            }
        }
    }
}

private func metadataLookupButton(
    isLoading: Bool,
    message: String?,
    info: String,
    action: @escaping () -> Void
) -> some View {
    SettingsSection("在线匹配", info: info) {
        HStack(spacing: 8) {
            Button {
                action()
            } label: {
                Label("查找元数据", systemImage: "sparkle.magnifyingglass")
            }
            .buttonStyle(AppPanelButtonStyle())
            .font(.system(size: SettingsStyleTokens.rowFontSize, weight: .medium))
            .disabled(isLoading)

            if isLoading {
                ProgressView()
                    .controlSize(.small)
            }

            if let message {
                Text(message)
                    .settingsDescriptionStyle()
            }
        }
    }
}

private func labeledField(_ label: String, prompt: String, text: Binding<String>) -> some View {
    TrackInfoFieldRow(LocalizedStringKey(label), prompt: LocalizedStringKey(prompt), text: text)
}

private func labeledEditor(_ label: String, prompt: String, text: Binding<String>) -> some View {
    SettingsSection(LocalizedStringKey(label)) {
        TrackInfoTextEditorBox(prompt: LocalizedStringKey(prompt), text: text, height: 148)
    }
}

private func readonlyMetadataBlock(rows: [(String, String)]) -> some View {
    SettingsSection("元数据来源") {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(rows, id: \.0) { label, value in
                TrackInfoValueRow(LocalizedStringKey(label), value: value)
            }
        }
    }
}

/// A picked image, cropped to a centered 512-point square PNG.
func importedArtwork(_ result: Result<[URL], Error>) -> Data? {
    guard case .success(let urls) = result, let url = urls.first else { return nil }
    let didStartAccess = url.startAccessingSecurityScopedResource()
    defer { if didStartAccess { url.stopAccessingSecurityScopedResource() } }
    guard let originalImage = NSImage(contentsOf: url) else { return nil }
    let size: CGFloat = 512
    let originalSize = originalImage.size
    let minDimension = min(originalSize.width, originalSize.height)
    let cropRect = NSRect(
        x: (originalSize.width - minDimension) / 2,
        y: (originalSize.height - minDimension) / 2,
        width: minDimension,
        height: minDimension
    )

    let cropped = NSImage(size: NSSize(width: size, height: size))
    cropped.lockFocus()
    originalImage.draw(
        in: NSRect(origin: .zero, size: NSSize(width: size, height: size)),
        from: cropRect,
        operation: .copy,
        fraction: 1.0
    )
    cropped.unlockFocus()

    guard let tiff = cropped.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff)
    else { return nil }
    return rep.representation(using: .png, properties: [:])
}

private func formatMetadataDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}
