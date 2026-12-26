import XCTest
@testable import Xipixiaojuchang

/// 生视频页单击分镜打开段落详情（2026-10-26）：先找这条分镜在哪一集第几段，不在任何一集里就是「其他分镜」
@MainActor
final class ShotSegmentDetailModalTests: XCTestCase {
    func testFindsTheEpisodeSegmentOrFallsBackToOthers() {
        let a = UUID(), b = UUID(), c = UUID(), free = UUID()
        var archive = ProjectPipelineArchive(wholeScript: "", episodes: [])
        archive.episodes = [Episode(title: "第1集", text: "", shotIDs: [a]),
                            Episode(title: "第2集", text: "", shotIDs: [b, c])]
        XCTAssertEqual(ShotSegmentDetailModal.spot(of: c, archive: archive, board: nil), .init(episode: 1, segment: 2))
        XCTAssertEqual(ShotSegmentDetailModal.spot(of: a, archive: archive, board: nil), .init(episode: 0, segment: 1))
        XCTAssertNil(ShotSegmentDetailModal.spot(of: free, archive: archive, board: nil), "不在集里、也没有看板：找不到")

        var board = WorkbenchStatus.Board()
        board.otherShotIDs = [UUID(), free]
        XCTAssertEqual(ShotSegmentDetailModal.spot(of: free, archive: archive, board: board),
                       .init(episode: WorkbenchSegmentGrid.otherEpisode, segment: 2), "不在任何一集里：「其他分镜」里的第几个")
    }

    func testInputCacheDoesNotFreezeWhenSegmentDetailModalIsOpenOnVideoPage() {
        let shotID = UUID()
        XCTAssertFalse(
            WorkbenchSegmentDetail.shouldFreezeInputCache(isScriptPageVisible: true, activeModal: nil),
            "工作台前台可见时不冻结"
        )
        XCTAssertFalse(
            WorkbenchSegmentDetail.shouldFreezeInputCache(isScriptPageVisible: false, activeModal: .segmentDetail(shotID: shotID)),
            "生视频页前台弹出段落详情浮层时绝不能冻结，否则匹配素材/提交后右栏不刷新"
        )
        XCTAssertTrue(
            WorkbenchSegmentDetail.shouldFreezeInputCache(isScriptPageVisible: false, activeModal: nil),
            "仅当工作台藏在后台且无段落详情浮层时才冻结缓存"
        )
    }

    func testAttachedCardIDFallsBackToImageGenItemIDWhenResultIDMissing() {
        let app = AppModel()
        let key = "attach-fallback-" + UUID().uuidString
        app.currentProjectKey = key
        var card = ImageGenItem(projectKey: key, type: .scene, name: "断云峰石台", prompt: "p")
        card.fromEpisode = 1
        card.results = [ImageGenResult(localPath: "/tmp/duanyun.png", createdAt: Date())]
        card.status = .success
        var lib = LibraryItem(kind: .image, localPath: "/tmp/duanyun.png", fileName: "场景-断云峰石台.png", name: "场景-断云峰石台", projectKey: key)
        lib.imageGenItemID = card.id
        lib.imageGenResultID = nil
        var shot = ShotDraft(projectKey: key, prompt: "[图1断云峰石台][][]\n镜头")
        shot.imageRefs = [MaterialRef(libraryItemID: lib.id)]
        app.imageItems = [card]
        app.library = [lib]
        app.shots = [shot]
        defer { app.imageItems = []; app.library = []; app.shots = [] }

        XCTAssertEqual(
            WorkbenchVersions.attachedCardID(kind: .scene, name: "断云峰石台", shot: shot, cards: [card], app: app),
            card.id
        )
    }
}
