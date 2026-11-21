import XCTest

/// The mini player and the tab bar float over the bottom of scrolling content,
/// and `isHittable` still reports a row under them as hittable, so a tap at
/// the row's hit point lands on the bar instead. How far up they reach depends
/// on the screen height: bring a row clear of them before tapping it.
@MainActor
extension XCUIApplication {
    /// The top edge of the bars that float over the bottom of the screen.
    var bottomBarsMinY: CGFloat {
        var minY = windows.firstMatch.frame.maxY
        let miniPlayer = otherElements["MiniPlayer"]
        if miniPlayer.exists { minY = min(minY, miniPlayer.frame.minY) }
        let tabBar = tabBars.firstMatch
        if tabBar.exists { minY = min(minY, tabBar.frame.minY) }
        return minY
    }

    /// Scrolls `scrollView` up until `element` sits wholly above the bottom bars.
    func scrollAboveBottomBars(
        _ element: XCUIElement,
        in scrollView: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0 ..< 4 where element.frame.maxY > bottomBarsMinY {
            scrollView.swipeUp(velocity: .slow)
        }
        assertAboveBottomBars(element, file: file, line: line)
    }

    /// Fails when `element` reaches under the mini player or the tab bar.
    func assertAboveBottomBars(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.isHittable, "\(element) is not hittable", file: file, line: line)
        XCTAssertLessThanOrEqual(
            element.frame.maxY, bottomBarsMinY, "\(element) is under the mini player or the tab bar",
            file: file, line: line
        )
    }
}
