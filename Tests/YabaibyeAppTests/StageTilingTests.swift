import XCTest
import YabaibyeCore
@testable import Yabaibye

final class StageTilingTests: XCTestCase {
    func testStripThumbnailAndRealSmallWindowWithSameRenderedSize() {
        let preview = CGRect(x: 15, y: 546, width: 121, height: 124)
        XCTAssertTrue(StageTiling.isThumbnail(rendered: preview,
            actual: CGRect(x: 244, y: 31, width: 1676, height: 1049)))
        XCTAssertFalse(StageTiling.isThumbnail(rendered: preview, actual: preview))
    }

    func testSingleWindowReservesLeftStripBeforePaddingOnSecondaryDisplay() {
        let screen = CGRect(x: -1600, y: 31, width: 1600, height: 900)
        let bounds = StageTiling.bounds(screen, windowCount: 1)
        let frames = TileLayout(ids: ["a"]).frames(in: bounds, padding: 10)
        XCTAssertEqual(frames["a"], CGRect(x: -1390, y: 41, width: 1380, height: 880))
        XCTAssertEqual(StageTiling.bounds(screen, windowCount: 2), screen)
        XCTAssertEqual(StageTiling.bounds(screen, windowCount: 3), screen)
    }

    func testThreeSeparateStagesDoNotReserveOtherWindowsOrReplaceNormalTree() {
        var normal = TileLayout(ids: ["a", "b", "c"])
        normal.drop("c", onto: "a", zone: .left)
        var stages = StageLayouts()
        for id in ["a", "b", "c", "a"] {
            let layout = stages.layout(space: 1, ids: [id], fallback: normal)
            XCTAssertEqual(layout.ids, [id])
            stages.save(layout, space: 1)
        }
        XCTAssertEqual(normal.ids, ["c", "a", "b"])
    }

    func testStagePartitionSurvivesSwitchAndToggleWithoutLeakingAcrossSpaces() {
        var stages = StageLayouts()
        var pair = TileLayout(ids: ["a", "b"])
        pair.drop("b", onto: "a", zone: .top)
        stages.save(pair, space: 1)
        stages.save(TileLayout(ids: ["c", "d"]), space: 1)
        let solo = stages.layout(space: 1, ids: ["a"], fallback: nil)
        XCTAssertEqual(solo.ids, ["a"])
        stages.save(solo, space: 1)
        XCTAssertEqual(stages.layout(space: 1, ids: ["a", "b"], fallback: nil), pair)
        XCTAssertEqual(stages.layout(space: 2, ids: ["a", "b"], fallback: nil), TileLayout(ids: ["a", "b"]))
    }
}
