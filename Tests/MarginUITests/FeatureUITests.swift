import XCTest

/// Fills in and saves the app's forms the way a person would, on a throwaway in-memory budget (UITestSupport).
final class FeatureUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() { continueAfterFailure = false }

    private func launch(_ extra: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = ["-marginUITest"] + extra
        addUIInterruptionMonitor(withDescription: "Notifications") { alert in
            for label in ["Allow", "Don’t Allow"] where alert.buttons[label].exists { alert.buttons[label].tap(); return true }
            return false
        }
        app.launch()
        XCTAssertTrue(app.staticTexts["SAFE TO SPEND TODAY"].waitForExistence(timeout: 30))
    }
    private func shot(_ name: String) {
        let picture = XCTAttachment(screenshot: app.screenshot()); picture.name = name; picture.lifetime = .keepAlways; add(picture)
    }
    private func tab(_ name: String) { app.tabBars.buttons[name].firstMatch.tap() }
    /// Scrolls until the element can be tapped: first the way asked, then back the other way in case it was passed.
    @discardableResult private func reach(_ element: XCUIElement, up: Bool = false, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        for step in 0..<28 {
            if element.exists, element.isHittable { return element }
            if up == (step < 14) { app.swipeDown(velocity: .slow) } else { app.swipeUp(velocity: .slow) }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 3) && element.isHittable, "can’t reach \(element)", file: file, line: line)
        return element
    }
    private func replace(_ field: XCUIElement, with text: String) {
        reach(field)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        if let old = field.value as? String, !old.isEmpty, old != field.placeholderValue { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count + 1)) }
        field.typeText(text)
    }
    private func text(containing part: String) -> XCUIElement { app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }
    private func button(containing part: String) -> XCUIElement { app.buttons.containing(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }
    private func see(_ part: String, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(text(containing: part).waitForExistence(timeout: 5) || button(containing: part).exists, "“\(part)” isn’t on screen", file: file, line: line) }
    private func pick(_ picker: XCUIElement, _ choice: String) {
        reach(picker).tap()
        let option = app.buttons[choice].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5)); option.tap()
    }
    /// The confirming button of a dialog, not the one that opened it.
    private func confirm(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier == ''", label)).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), "no “\(label)” to confirm", file: file, line: line); button.tap()
    }
    private func hideKeyboard() { if app.keyboards.firstMatch.exists { app.buttons["Done"].firstMatch.tap() } }
    private func openAdd() { tab("Add"); XCTAssertTrue(app.textFields["Merchant or description"].waitForExistence(timeout: 5)) }

    func testAddASplitPurchaseThenEditAndDeleteIt() {
        launch()
        openAdd()
        app.textFields["Merchant or description"].tap(); app.textFields["Merchant or description"].typeText("Costco")
        app.textFields["Amount"].tap(); app.textFields["Amount"].typeText("100"); hideKeyboard()
        reach(app.buttons["splitPurchase"]).tap()
        let part = app.textFields["splitAmount"].firstMatch
        reach(part).tap(); part.typeText("100")
        see("Leave some for")
        XCTAssertFalse(app.buttons["Save entry"].isEnabled); shot("split-too-much")
        hideKeyboard()
        replace(part, with: "39.99")
        see("$60.01")
        shot("split-add")
        hideKeyboard()
        reach(app.buttons["Save entry"]).tap()

        tab("Activity")
        reach(button(containing: "Costco")).tap()
        XCTAssertTrue(app.navigationBars["Edit entry"].waitForExistence(timeout: 5))
        see("$60.01")
        reach(app.buttons["Don’t split"]).tap()
        app.buttons["Save"].tap()
        XCTAssertTrue(button(containing: "Costco").waitForExistence(timeout: 5))
        XCTAssertFalse(button(containing: "Costco").label.contains(" + "))
        button(containing: "Costco").swipeLeft(); app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(button(containing: "Costco").waitForNonExistence(timeout: 5))
    }

    func testAddRenameAndDeleteBudgetLines() {
        launch()
        tab("Plan"); reach(app.buttons["editBudget"]).tap()
        XCTAssertTrue(app.navigationBars["Edit budget"].waitForExistence(timeout: 5)); shot("budget-editor")
        app.buttons["addLine"].tap()
        let name = app.textFields["lineName"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap(); name.typeText("groceries")
        see("You already have"); XCTAssertFalse(app.buttons["Save"].isEnabled)
        replace(name, with: "Kids camp"); replace(app.textFields["lineAmount"], with: "125")
        shot("line-add"); app.buttons["Save"].tap()
        XCTAssertTrue(reach(app.buttons["line-Kids camp"]).exists)

        // A rename carries through to what's already recorded.
        reach(app.buttons["line-Groceries"], up: true).tap()
        XCTAssertTrue(name.waitForExistence(timeout: 5)); shot("line-edit")
        replace(name, with: "Food at home"); app.buttons["Save"].tap()
        XCTAssertTrue(app.buttons["line-Food at home"].waitForExistence(timeout: 5))
        tab("Activity"); see("Food at home")
        openAdd(); app.textFields["Merchant or description"].tap(); app.textFields["Merchant or description"].typeText("Safeway")
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label CONTAINS 'Food at home'")).firstMatch.waitForExistence(timeout: 5), "the remembered merchant follows the rename")
        app.buttons["Cancel"].tap()

        // Deleting asks where the entries go.
        tab("Plan"); reach(app.buttons["line-Fun money"]).tap()
        reach(app.buttons["deleteLine"]).tap()
        XCTAssertTrue(app.buttons["confirmDelete"].waitForExistence(timeout: 5)); see("entry is recorded under Fun money")
        pick(app.buttons["moveTo"].firstMatch, "Personal"); shot("line-delete")
        app.buttons["confirmDelete"].tap()
        confirm("Delete Fun money")
        XCTAssertTrue(app.buttons["line-Fun money"].waitForNonExistence(timeout: 5))
        tab("Activity"); XCTAssertTrue(button(containing: "Movie night").waitForExistence(timeout: 5)); see("Personal · Personal")

        // The line Taxes depends on can't be deleted.
        tab("Plan"); reach(app.buttons["line-Tax reserve"]).tap()
        reach(text(containing: "Taxes uses this line")); XCTAssertFalse(app.buttons["deleteLine"].exists)
    }

    func testAddEditAndDeleteAGoal() {
        launch()
        reach(app.buttons["goals"]).tap()
        reach(app.buttons["addGoal"]).tap()
        let name = app.textFields["goalName"]; XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap(); name.typeText("Italy"); replace(app.textFields["goalTarget"], with: "4000"); shot("goal-add"); app.buttons["Save"].tap()
        reach(app.buttons["Update or edit Italy"]).tap()
        let add = app.textFields["goalAdd"]; XCTAssertTrue(add.waitForExistence(timeout: 5)); add.tap(); add.typeText("250"); app.buttons["Save"].tap()
        see("$250 saved of $4,000"); shot("goals")
        reach(app.buttons["Update or edit Italy"]).tap(); reach(app.buttons["deleteGoal"]).tap()
        confirm("Delete goal")
        XCTAssertTrue(app.staticTexts["Italy"].waitForNonExistence(timeout: 5))
    }

    func testPauseSomethingLetItGoAndBuyWhatIsReady() {
        launch(["-readyPause"])
        reach(app.buttons["pauseCard"]).tap()
        app.buttons["parkSomething"].tap()
        let title = app.textFields["pauseTitle"]; XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap(); title.typeText("Espresso machine"); app.textFields["pauseAmount"].tap(); app.textFields["pauseAmount"].typeText("240"); shot("pause-add")
        app.buttons["Park it"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.buttons["Allow"].waitForExistence(timeout: 5) { springboard.buttons["Allow"].tap() }
        see("About 24 hours left"); see("The 24 hours are up"); shot("pause-list")
        reach(app.buttons["Let Espresso machine go"]).tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '$240'")).firstMatch.waitForExistence(timeout: 5) || app.otherElements["moneyKept"].label.contains("$240"))
        reach(app.buttons["Still want Headphones"], up: true).tap()
        let record = app.buttons["Record it as an expense"]; XCTAssertTrue(record.waitForExistence(timeout: 5)); record.tap()
        XCTAssertTrue(app.textFields["Amount"].waitForExistence(timeout: 5)); XCTAssertEqual(app.textFields["Amount"].value as? String, "180.00")
        reach(app.buttons["Save entry"]).tap()
        XCTAssertTrue(app.buttons["Still want Headphones"].waitForNonExistence(timeout: 5)); see("Bought")
        tab("Activity"); see("Headphones")
    }

    func testRescheduleABooking() {
        launch()
        tab("Plan"); app.buttons["Forecast"].tap()
        reach(app.buttons["Edit or reschedule Harbor family"]).tap()
        let title = app.textFields["bookingTitle"]; XCTAssertTrue(title.waitForExistence(timeout: 5))
        replace(title, with: "Harbor and sons"); replace(app.textFields["bookingGross"], with: "9500"); replace(app.textFields["bookingNet"], with: "6000"); shot("booking-edit")
        app.buttons["Save"].tap()
        see("Harbor and sons"); see("$9,500"); see("$6,000 Net"); shot("forecast")
    }

    func testLogMileage() {
        launch()
        tab("Reports"); reach(app.buttons["mileage"]).tap()
        XCTAssertTrue(app.buttons["logDrive"].waitForExistence(timeout: 5)); app.buttons["logDrive"].tap()
        let miles = app.textFields["tripMiles"]; XCTAssertTrue(miles.waitForExistence(timeout: 5))
        miles.tap(); miles.typeText("50"); app.switches["roundTrip"].firstMatch.switches.firstMatch.tap()
        see("100 miles at")
        let purpose = app.textFields["tripPurpose"]; reach(purpose).tap(); purpose.typeText("Client visit")
        shot("trip-add"); app.buttons["Save"].tap()
        see("Client visit"); see("100 business miles"); shot("mileage")
        button(containing: "Client visit").tap(); XCTAssertTrue(miles.waitForExistence(timeout: 5)); XCTAssertEqual(miles.value as? String, "50.00")
        replace(miles, with: "25"); app.buttons["Save"].tap(); see("50 business miles")
    }

    func testLeanMonthPlanSuggestsAppliesAndRestores() {
        launch()
        tab("Plan"); app.buttons["Forecast"].tap()
        reach(app.buttons["leanPlan"]).tap()
        see("more. If work is slow, here’s what could wait.")
        reach(app.buttons["addWaiting"]).tap()
        let line = button(containing: "Fun money ·"); XCTAssertTrue(line.waitForExistence(timeout: 5)); line.tap()
        see("Nothing changes until"); shot("lean-plan")
        reach(app.buttons["applyLean"], up: true).tap()
        confirm("Use these amounts")
        reach(app.buttons["restoreLean"]); shot("lean-trimmed"); app.buttons["restoreLean"].tap()
        XCTAssertTrue(app.buttons["Put them back"].waitForExistence(timeout: 5)); app.buttons["Put them back"].tap()
        XCTAssertTrue(app.buttons["restoreLean"].waitForNonExistence(timeout: 5))
    }

    /// $5,200 of Net has arrived against an $8,000 plan, and a $4,800 job is booked: only the $5,200 counts.
    func testBookedWorkIsShownButNeverCounted() {
        launch()
        XCTAssertTrue(app.staticTexts["awaitingPay"].waitForExistence(timeout: 5)); shot("today-waiting-for-pay")
        tab("Plan"); app.buttons["Forecast"].tap()
        let coverage = app.descendants(matching: .any)["coverage"].firstMatch, booked = app.descendants(matching: .any)["booked"].firstMatch
        XCTAssertTrue(coverage.waitForExistence(timeout: 5))
        XCTAssertFalse(coverage.label.contains("4,800")); XCTAssertTrue(booked.label.contains("Booked, not received yet")); XCTAssertTrue(booked.label.contains("$4,800"))
        shot("forecast-received-only"); app.swipeUp(); shot("forecast-months")
        tab("Today"); app.buttons.containing(NSPredicate(format: "label CONTAINS 'Can I afford it?'")).firstMatch.tap()
        let amount = app.textFields["Amount"]; XCTAssertTrue(amount.waitForExistence(timeout: 5)); amount.tap(); amount.typeText("150")
        see("Not yet. The pay for it hasn’t arrived."); see("Booked, not received yet"); hideKeyboard(); shot("afford-not-yet")
    }

    func testWeeklyCheckInChangesAnAnswer() {
        launch()
        reach(app.buttons["Week in review"]).tap()
        see("nice to have"); shot("check-in")
        reach(app.buttons["Safeway: necessary"]).tap()
        XCTAssertTrue(app.buttons["Safeway: nice to have"].waitForExistence(timeout: 5))
    }

    /// Every main screen, for looking at (light, dark and large text are chosen by the launch arguments and simulator).
    func testScreens() {
        let environment = ProcessInfo.processInfo.environment
        launch(["-readyPause"] + (environment["LARGE_TEXT"] == "1" ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] : []))
        shot("today"); app.swipeUp(); shot("today-2"); app.swipeUp(); shot("today-3"); app.swipeUp(); shot("today-4")
        for _ in 0..<4 { app.swipeDown() }
        app.buttons["Settings"].tap(); XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5)); app.swipeUp(); shot("settings"); app.swipeUp(); shot("settings-2")
        tab("Plan"); shot("plan"); app.swipeUp(); shot("plan-2")
        tab("Reports"); shot("reports"); app.swipeUp(); shot("reports-2")
        tab("Today")
    }
}
