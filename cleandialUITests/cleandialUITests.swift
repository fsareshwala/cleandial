import XCTest

final class cleandialUITests: XCTestCase {
  override func setUpWithError() throws {
    continueAfterFailure = false
  }

  @MainActor
  func testLaunchDisplaysRootPermissionOrDashboardScreen() throws {
    let app = XCUIApplication()
    app.launch()

    let dashboardTitle = app.navigationBars["Clean Dial"]
    let onboardingButton = app.buttons["Continue"]
    let openSettingsButton = app.buttons["Open Settings"]
    let restrictedText = app.staticTexts.containing(
      NSPredicate(format: "label CONTAINS[c] %@", "not authorized")
    ).firstMatch

    let didRenderRootScreen: Bool
    if dashboardTitle.waitForExistence(timeout: 5) {
      didRenderRootScreen = true
    } else if onboardingButton.exists || openSettingsButton.exists || restrictedText.exists {
      didRenderRootScreen = true
    } else {
      didRenderRootScreen = false
    }

    XCTAssertTrue(didRenderRootScreen, "Expected Clean Dial root screen to appear after launch.")
  }
}
