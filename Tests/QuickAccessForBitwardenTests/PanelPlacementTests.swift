import XCTest

@testable import QuickAccessForBitwarden

final class PanelPlacementTests: XCTestCase {
    func test_frame__centersThePanelWithItsTopEdgeInTheUpperThirdOfTheScreen() {
        // A second display to the right of the main one and lower than it.
        let visibleFrame = CGRect(x: 1440, y: -200, width: 1920, height: 1000)

        let panelFrame = PanelPlacement.frame(forPanelOfSize: CGSize(width: 640, height: 420), in: visibleFrame)

        XCTAssertEqual(panelFrame, CGRect(x: 2080, y: 100, width: 640, height: 420))
    }

    func test_frame__restsAPanelTooTallForTheUpperThirdOnTheBottomOfTheScreen() {
        let visibleFrame = CGRect(x: 0, y: 25, width: 1000, height: 1000)

        let panelFrame = PanelPlacement.frame(forPanelOfSize: CGSize(width: 640, height: 800), in: visibleFrame)

        XCTAssertEqual(panelFrame, CGRect(x: 180, y: 25, width: 640, height: 800))
    }

    func test_frame__shrinksAPanelThatIsLargerThanTheScreen() {
        let visibleFrame = CGRect(x: 0, y: 70, width: 1280, height: 775)

        let panelFrame = PanelPlacement.frame(forPanelOfSize: CGSize(width: 1600, height: 900), in: visibleFrame)

        XCTAssertEqual(panelFrame, visibleFrame)
    }
}
