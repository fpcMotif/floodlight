import CoreGraphics
import XCTest
@testable import NanospotHost

final class ShellToggleTests: XCTestCase {
    func testHiddenPanelShowsTheHotkeysMode() {
        XCTAssertEqual(PanelToggle.outcome(visible: false, key: false, showing: .board, hotkey: .search), .show(.search))
        XCTAssertEqual(PanelToggle.outcome(visible: false, key: false, showing: .search, hotkey: .board), .show(.board))
    }

    func testFocusedPanelShowingTheSameModeHides() {
        XCTAssertEqual(PanelToggle.outcome(visible: true, key: true, showing: .search, hotkey: .search), .hide)
        XCTAssertEqual(PanelToggle.outcome(visible: true, key: true, showing: .board, hotkey: .board), .hide)
    }

    func testFocusedBoardSwitchesToSearchInPlace() {
        XCTAssertEqual(PanelToggle.outcome(visible: true, key: true, showing: .board, hotkey: .search), .front(.search))
        XCTAssertEqual(PanelToggle.outcome(visible: true, key: true, showing: .search, hotkey: .board), .front(.board))
    }

    func testVisibleButNotKeyComesToFrontInsteadOfHiding() {
        XCTAssertEqual(PanelToggle.outcome(visible: true, key: false, showing: .search, hotkey: .search), .front(.search))
        XCTAssertEqual(PanelToggle.outcome(visible: true, key: false, showing: .board, hotkey: .board), .front(.board))
    }
}

final class ShellPlacementTests: XCTestCase {
    private let laptop = CGRect(x: 0, y: 0, width: 1440, height: 875)

    func testFieldCentreSitsAt68PercentOfTheVisibleHeight() {
        let collapsed = PanelPlacement.frame(visible: laptop, height: 60)
        XCTAssertEqual(collapsed.width, 760)
        XCTAssertEqual(collapsed.midX, laptop.midX)
        XCTAssertEqual(collapsed.maxY - 30, (875 * 0.68).rounded(), accuracy: 0.5)

        let expanded = PanelPlacement.frame(visible: laptop, height: 560)
        XCTAssertEqual(expanded.maxY, collapsed.maxY)
        XCTAssertEqual(expanded.height, 560)
    }

    func testFrameFollowsAnOffsetScreen() {
        let secondary = CGRect(x: 1440, y: -200, width: 1920, height: 1055)
        let frame = PanelPlacement.frame(visible: secondary, height: 60)
        XCTAssertEqual(frame.midX, secondary.midX)
        XCTAssertEqual(frame.maxY - 30, (-200 + 1055 * 0.68).rounded(), accuracy: 0.5)
    }

    func testExpandedPanelIsClampedOntoAShortScreen() {
        let short = CGRect(x: 0, y: 25, width: 800, height: 575)
        let frame = PanelPlacement.frame(visible: short, height: 560)
        XCTAssertGreaterThanOrEqual(frame.minY, short.minY)
        XCTAssertLessThanOrEqual(frame.maxY, short.maxY)
        XCTAssertEqual(frame.minX, 20)
    }

    func testResizeKeepsTopEdgeAndHorizontalCentre() {
        let collapsed = PanelPlacement.frame(visible: laptop, height: 60)
        let expanded = PanelPlacement.resized(collapsed, height: 560, visible: laptop)
        XCTAssertEqual(expanded.maxY, collapsed.maxY)
        XCTAssertEqual(expanded.midX, collapsed.midX)
        XCTAssertEqual(expanded.height, 560)

        let back = PanelPlacement.resized(expanded, height: 60, visible: laptop)
        XCTAssertEqual(back, collapsed)
    }

    func testResizeNearTheBottomStaysOnScreen() {
        let low = CGRect(x: 100, y: 50, width: 760, height: 60)
        let expanded = PanelPlacement.resized(low, height: 560, visible: laptop)
        XCTAssertEqual(expanded.minY, 0)
        XCTAssertEqual(expanded.midX, low.midX)
    }
}

final class ShellKeyRoutingTests: XCTestCase {
    private let search = FieldState(mode: .search, empty: false, completing: false)
    private let emptyBoard = FieldState(mode: .board, empty: true, completing: false)

    private func key(_ code: UInt16, _ modifiers: KeyRouting.Modifiers = [], _ field: FieldState? = nil) -> KeyEvent? {
        KeyRouting.event(keyCode: code, modifiers: modifiers, field: field ?? search)
    }

    private func event(_ key: String, command: Bool = false, option: Bool = false, shift: Bool = false) -> KeyEvent {
        KeyEvent(key: key, command: command, option: option, shift: shift)
    }

    func testNavigationKeysAreAlwaysForwarded() {
        XCTAssertEqual(key(126), event("up"))
        XCTAssertEqual(key(125), event("down"))
        XCTAssertEqual(key(36), event("return"))
        XCTAssertEqual(key(53), event("escape"))
        XCTAssertEqual(key(48), event("tab"))
        XCTAssertEqual(key(48, .shift), event("tab", shift: true))
    }

    func testCommandAndOptionReturn() {
        XCTAssertEqual(key(36, .command), event("return", command: true))
        XCTAssertEqual(key(36, .option), event("return", option: true))
    }

    func testCommandDigitsAndLetters() {
        XCTAssertEqual(key(18, .command), event("1", command: true))
        XCTAssertEqual(key(22, .command), event("6", command: true))
        XCTAssertEqual(key(29, .command), event("0", command: true))
        for (code, letter) in [(8, "c"), (15, "r"), (31, "o"), (40, "k"), (2, "d"), (16, "y"), (47, "."), (43, ",")] {
            XCTAssertEqual(key(UInt16(code), .command), event(letter, command: true), letter)
        }
    }

    func testEditingShortcutsReachTheField() {
        XCTAssertNil(key(0, .command))
        XCTAssertNil(key(9, .command))
        XCTAssertNil(key(7, .command))
        XCTAssertNil(key(6, .command))
        XCTAssertNil(key(18))
        XCTAssertNil(key(8))
        XCTAssertNil(key(8, [.command, .shift]))
    }

    func testCommandShiftAndCommandOptionDelete() {
        XCTAssertEqual(key(51, [.command, .shift]), event("delete", command: true, shift: true))
        XCTAssertEqual(key(51, [.command, .option]), event("delete", command: true, option: true))
        XCTAssertNil(key(51, .command))
    }

    func testRightArrowOnlyWhileCompleting() {
        let completing = FieldState(mode: .search, empty: false, completing: true)
        XCTAssertNil(key(124))
        XCTAssertNil(key(124, .option))
        XCTAssertEqual(key(124, [], completing), event("right"))
        XCTAssertEqual(key(124, .option, completing), event("right", option: true))
    }

    func testDeleteAndSpaceOnlyOnAnEmptyBoardField() {
        XCTAssertEqual(key(51, [], emptyBoard), event("delete"))
        XCTAssertEqual(key(49, [], emptyBoard), event("space"))
        XCTAssertNil(key(51))
        XCTAssertNil(key(49))
        XCTAssertNil(key(51, [], FieldState(mode: .board, empty: false, completing: false)))
        XCTAssertNil(key(49, [], FieldState(mode: .search, empty: true, completing: false)))
    }

    func testControlChordsPassThrough() {
        XCTAssertNil(key(126, .control))
    }
}

final class ShellViewRulesTests: XCTestCase {
    func testRowKeysShowReturnOnSelectionAndCommandDigitsOnRowsTwoToSix() {
        XCTAssertEqual(resultRowKey(index: 0, selected: 0, shortcuts: true), "↩")
        XCTAssertEqual(resultRowKey(index: 1, selected: 0, shortcuts: true), "⌘2")
        XCTAssertEqual(resultRowKey(index: 5, selected: 0, shortcuts: true), "⌘6")
        XCTAssertNil(resultRowKey(index: 6, selected: 0, shortcuts: true))
        XCTAssertNil(resultRowKey(index: 0, selected: 2, shortcuts: true))
        XCTAssertEqual(resultRowKey(index: 2, selected: 2, shortcuts: true), "↩")
        XCTAssertNil(resultRowKey(index: 1, selected: 0, shortcuts: false))
    }

    func testResultListEventsEncodeAsSingleKeyObjects() throws {
        let select = String(decoding: try JSONEncoder().encode(ResultListEvent.select(3)), as: UTF8.self)
        let open = String(decoding: try JSONEncoder().encode(ResultListEvent.open(0)), as: UTF8.self)
        XCTAssertEqual(select, #"{"select":3}"#)
        XCTAssertEqual(open, #"{"open":0}"#)
    }

    func testOpenAtLoginTurnsOnOnlyOnFirstLaunchFromApplications() {
        let installed = "/Applications/Nanospot.app"
        XCTAssertTrue(Settings.registersAtLaunch(storedChoice: nil, status: .notRegistered, bundlePath: installed))
        XCTAssertFalse(Settings.registersAtLaunch(storedChoice: false, status: .notRegistered, bundlePath: installed))
        XCTAssertFalse(Settings.registersAtLaunch(storedChoice: nil, status: .enabled, bundlePath: installed))
        XCTAssertFalse(Settings.registersAtLaunch(storedChoice: nil, status: .notRegistered, bundlePath: "/Users/me/Nanospot.app"))
    }

    func testFullDiskAccessPollsFastForAMinuteThenSlowly() {
        XCTAssertEqual(FullDiskAccess.pollInterval(afterPolls: 0), 0.5)
        XCTAssertEqual(FullDiskAccess.pollInterval(afterPolls: 119), 0.5)
        XCTAssertEqual(FullDiskAccess.pollInterval(afterPolls: 120), 5)
    }
}
