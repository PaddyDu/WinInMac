import XCTest
@testable import WinInMac

final class RailWindowModelTests: XCTestCase {
    func testIncrementalUpdatesPreserveUnspecifiedFields() {
        var model = RailWindowModel(windowId: 101)
        model.apply(
            RailWindowUpdatePayload(
                windowId: 101,
                fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.title | RailWindowFieldFlags.wndOffset | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.show,
                style: RailWindowFieldFlags.wsVisible | RailWindowFieldFlags.wsCaption,
                showState: RailWindowFieldFlags.showNormal,
                title: "无标题 - 记事本",
                windowOffsetX: 120,
                windowOffsetY: 80,
                windowWidth: 800,
                windowHeight: 600,
                isNew: true
            )
        )
        XCTAssertTrue(model.isVisibleOnMac)
        XCTAssertEqual(model.title, "无标题 - 记事本")
        XCTAssertEqual(model.remoteRect, CGRect(x: 120, y: 80, width: 800, height: 600))

        // Position-only update should preserve existing title and visibility style
        model.apply(
            RailWindowUpdatePayload(
                windowId: 101,
                fieldFlags: RailWindowFieldFlags.wndOffset,
                style: 0,
                showState: 0,
                title: "",
                windowOffsetX: 300,
                windowOffsetY: 220,
                windowWidth: 0,
                windowHeight: 0,
                isNew: false
            )
        )
        XCTAssertTrue(model.isVisibleOnMac)
        XCTAssertEqual(model.title, "无标题 - 记事本")
        XCTAssertEqual(model.remoteRect, CGRect(x: 300, y: 220, width: 800, height: 600))
    }

    func testVisibilityMinimizedAndPopupClassification() {
        var model = RailWindowModel(windowId: 202)
        model.apply(
            RailWindowUpdatePayload(
                windowId: 202,
                ownerWindowId: 101,
                fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.extendedStyleFlagsPlaceholder | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.owner,
                style: RailWindowFieldFlags.wsVisible | RailWindowFieldFlags.wsPopup,
                extendedStyle: RailWindowFieldFlags.wsExToolWindow | RailWindowFieldFlags.wsExNoActivate,
                showState: RailWindowFieldFlags.showNormal,
                windowWidth: 240,
                windowHeight: 160,
                isNew: true
            )
        )
        XCTAssertTrue(model.isVisibleOnMac)
        XCTAssertTrue(model.isPopupOrToolWindow)
        XCTAssertTrue(model.isNonActivating)
        XCTAssertFalse(model.isMinimized)

        model.apply(
            RailWindowUpdatePayload(
                windowId: 202,
                fieldFlags: RailWindowFieldFlags.show,
                showState: RailWindowFieldFlags.showMinimized
            )
        )
        XCTAssertTrue(model.isMinimized)
        XCTAssertFalse(model.isVisibleOnMac)
    }

    func testWindowCreateWithoutShowOrStylePreservesVisibleDefaults() {
        var model = RailWindowModel(windowId: 303)
        model.apply(
            RailWindowUpdatePayload(
                windowId: 303,
                fieldFlags: RailWindowFieldFlags.wndOffset | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.title,
                style: 0,
                showState: 0,
                title: "记事本",
                windowOffsetX: 100,
                windowOffsetY: 100,
                windowWidth: 900,
                windowHeight: 700,
                isNew: true
            )
        )
        XCTAssertTrue(model.isVisibleOnMac)
        XCTAssertFalse(model.hasStyle)
        XCTAssertEqual(model.showState, RailWindowFieldFlags.showNormal)
    }

    func testOffscreenMinimizedSentinelIsHidden() {
        var model = RailWindowModel(windowId: 404)
        model.apply(
            RailWindowUpdatePayload(
                windowId: 404,
                fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.show | RailWindowFieldFlags.wndOffset | RailWindowFieldFlags.wndSize,
                style: RailWindowFieldFlags.wsVisible,
                showState: RailWindowFieldFlags.showNormal,
                windowOffsetX: -32000,
                windowOffsetY: -32000,
                windowWidth: 160,
                windowHeight: 28,
                isNew: true
            )
        )
        XCTAssertFalse(model.isVisibleOnMac)
    }

    func testRailExecErrorProducesAllowlistPowerShellGuidance() {
        let err = RailExecError(execResult: 0x0003, rawResult: 0x80070005, exeOrFile: "notepad.exe")
        XCTAssertNotNil(err.powershellFixCommand)
        XCTAssertTrue(err.powershellFixCommand?.contains("Start-Process reg -Verb RunAs") == true)
        XCTAssertTrue(err.powershellFixCommand?.contains("TSAppAllowList") == true)
    }

    func testConnectionProfileBackwardCompatibleDecodeWithoutRemoteApps() throws {
        let legacyJSON = #"""
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "云办公",
          "host": "10.0.0.5",
          "port": 3389,
          "username": "Administrator",
          "savePassword": true,
          "clipboardEnabled": true,
          "shortcutMappingEnabled": true,
          "retinaEnabled": true
        }
        """#
        let data = Data(legacyJSON.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let profile = try decoder.decode(ConnectionProfile.self, from: data)
        XCTAssertTrue(profile.savedRemoteApps.isEmpty)
        XCTAssertEqual(profile.name, "云办公")
    }

    func testHiddenWindowWithoutShowFieldIsNotVisibleOnMac() {
        var model = RailWindowModel(windowId: 505)
        model.apply(
            RailWindowUpdatePayload(
                windowId: 505,
                fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.wndOffset | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.title,
                style: RailWindowFieldFlags.wsCaption, // wsVisible == 0, no FIELD_SHOW
                title: "Hidden Helper",
                windowOffsetX: 100,
                windowOffsetY: 100,
                windowWidth: 400,
                windowHeight: 300,
                isNew: true
            )
        )
        XCTAssertFalse(model.isVisibleOnMac)
        XCTAssertFalse(model.isDockEligibleAppWindow)
    }

    func testMinimizedTopLevelAppWindowRemainsDockEligible() {
        var model = RailWindowModel(windowId: 606)
        model.apply(
            RailWindowUpdatePayload(
                windowId: 606,
                fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.show | RailWindowFieldFlags.wndOffset | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.title,
                style: RailWindowFieldFlags.wsVisible | RailWindowFieldFlags.wsCaption | RailWindowFieldFlags.wsMinimize,
                showState: RailWindowFieldFlags.showMinimized,
                title: "记事本",
                windowOffsetX: -32000,
                windowOffsetY: -32000,
                windowWidth: 160,
                windowHeight: 28,
                isNew: true
            )
        )
        XCTAssertTrue(model.isMinimized)
        XCTAssertFalse(model.isVisibleOnMac)
        XCTAssertTrue(model.isDockEligibleAppWindow)
    }
}

private extension RailWindowFieldFlags {
    static let extendedStyleFlagsPlaceholder: UInt32 = 0
}
