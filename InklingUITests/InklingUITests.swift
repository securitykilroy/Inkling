//
//  InklingUITests.swift
//  InklingUITests
//
//  Created by Ric Messier on 6/19/26.
//

import XCTest

final class InklingUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation
    }

    @MainActor
    func testDiscardingANewChapterClosesOnlyTheWindow() {
        let app = XCUIApplication()
        app.launch()

        let window = app.windows.firstMatch
        if !window.waitForExistence(timeout: 3) {
            app.typeKey("n", modifierFlags: .command)
        }

        let file = app.menuBars.menuBarItems["File"]
        file.click()
        file.menuItems["New Chapter"].click()
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 5))

        app.typeKey("w", modifierFlags: .command)
        let discard = app.buttons.matching(identifier: "DontSaveButton").firstMatch
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        discard.click()

        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.state == .runningForeground || app.state == .runningBackground)
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
