import XCTest

/// Fills in and saves the app's forms the way a person would, on a throwaway in-memory budget (UITestSupport).
final class FeatureUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() { continueAfterFailure = false }

    private func launch(_ extra: [String] = []) {
        app = XCUIApplication()
        // TEST_RUNNER_LARGE_TEXT=1 runs any of these at a large accessibility text size.
        let large = ProcessInfo.processInfo.environment["LARGE_TEXT"] == "1"
        app.launchArguments = ["-marginUITest"] + extra + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] : [])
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
            if element.exists, element.isHittable, !isBehindTabBar(element) { return element }
            if up == (step < 14) { app.swipeDown(velocity: .slow) } else { app.swipeUp(velocity: .slow) }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 3) && element.isHittable, "can’t reach \(element)", file: file, line: line)
        return element
    }
    /// The tab bar is see-through, and what's behind it still counts as tappable.
    private func isBehindTabBar(_ element: XCUIElement) -> Bool {
        let bar = app.tabBars.firstMatch
        return bar.exists && bar.isHittable && element.frame.midY > bar.frame.minY - 12
    }
    /// At large text sizes a field sits under its label, and both count as the field here: tap its lower right.
    private func focus(_ field: XCUIElement) {
        reach(field)
        // Behind the keyboard, or the Done button floating above it, it still counts as tappable.
        if app.keyboards.firstMatch.exists, field.frame.maxY > app.keyboards.firstMatch.frame.minY - 130 { hideKeyboard(); reach(field) }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.78)).tap()
    }
    private func enter(_ text: String, in field: XCUIElement) { focus(field); field.typeText(text) }
    private func replace(_ field: XCUIElement, with text: String) {
        focus(field)
        if let old = field.value as? String, !old.isEmpty, old != field.placeholderValue { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count + 1)) }
        field.typeText(text)
    }
    private func text(containing part: String) -> XCUIElement { app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }
    private func button(containing part: String) -> XCUIElement { app.buttons.containing(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }
    /// On screen, or a little further down (large text pushes things there).
    private func see(_ part: String, file: StaticString = #filePath, line: UInt = #line) {
        var found = text(containing: part).waitForExistence(timeout: 5) || button(containing: part).exists
        for _ in 0..<4 where !found { app.swipeUp(velocity: .slow); found = text(containing: part).exists || button(containing: part).exists }
        XCTAssertTrue(found, "“\(part)” isn’t on screen", file: file, line: line)
    }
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
    /// The Done just above the keyboard, not one in the navigation bar.
    private func hideKeyboard() {
        guard app.keyboards.firstMatch.exists else { return }
        app.buttons.matching(identifier: "Done").allElementsBoundByIndex.max { $0.frame.minY < $1.frame.minY }?.tap()
        _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
    }
    private func openAdd() { tab("Add"); XCTAssertTrue(app.textFields["Merchant or description"].waitForExistence(timeout: 5)) }

    func testAddASplitPurchaseThenEditAndDeleteIt() {
        launch()
        openAdd()
        enter("Costco", in: app.textFields["Merchant or description"])
        enter("100", in: app.textFields["Amount"]); hideKeyboard()
        reach(app.buttons["splitPurchase"]).tap()
        let part = app.textFields["splitAmount"].firstMatch
        enter("100", in: part)
        see("Leave some for")
        XCTAssertFalse(app.buttons["Save entry"].exists && app.buttons["Save entry"].isEnabled); shot("split-too-much")
        // The field being typed in stays in view above the keyboard.
        _ = part.waitForExistence(timeout: 1)
        XCTAssertLessThanOrEqual(part.frame.maxY, app.keyboards.firstMatch.frame.minY)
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
        enter("groceries", in: name)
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
        openAdd(); enter("Safeway", in: app.textFields["Merchant or description"])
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

    func testRenameABudgetGroup() {
        launch()
        tab("Plan"); reach(app.buttons["editBudget"]).tap()
        let more = app.buttons.matching(NSPredicate(format: "label ENDSWITH ' group options'")).firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5)); reach(more).tap()
        let rename = app.buttons["Rename group"]; XCTAssertTrue(rename.waitForExistence(timeout: 5)); rename.tap()
        let field = app.alerts.textFields.firstMatch; XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 40) + "Day to day"); app.alerts.buttons["Rename"].tap()
        let renamed = app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] 'Day to day'")).firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: 5)); shot("group-renamed")
    }

    func testAddEditAndDeleteAGoal() {
        launch()
        reach(app.buttons["goals"]).tap()
        reach(app.buttons["addGoal"]).tap()
        let name = app.textFields["goalName"]; XCTAssertTrue(name.waitForExistence(timeout: 5))
        enter("Italy", in: name); replace(app.textFields["goalTarget"], with: "4000"); shot("goal-add"); app.buttons["Save"].tap()
        reach(app.buttons["Update or edit Italy"]).tap()
        let add = app.textFields["goalAdd"]; XCTAssertTrue(add.waitForExistence(timeout: 5)); enter("250", in: add)
        hideKeyboard(); reach(app.switches["movedFromNet"].firstMatch); shot("goal-from-net"); app.buttons["Save"].tap()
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
        enter("Espresso machine", in: title); enter("240", in: app.textFields["pauseAmount"]); shot("pause-add")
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
        enter("50", in: miles); app.switches["roundTrip"].firstMatch.switches.firstMatch.tap()
        see("100 miles at")
        let purpose = app.textFields["tripPurpose"]; enter("Client visit", in: purpose)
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
        let line = button(containing: "Fun money ·")
        // A long menu scrolls at large text sizes.
        for _ in 0..<5 where !line.waitForExistence(timeout: 2) || !line.isHittable { app.collectionViews.element(boundBy: app.collectionViews.count - 1).swipeUp() }
        XCTAssertTrue(line.exists); line.tap()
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
        let amount = app.textFields["Amount"]; XCTAssertTrue(amount.waitForExistence(timeout: 5)); enter("150", in: amount); hideKeyboard()
        see("Not yet. The pay for it hasn’t arrived."); see("Booked, not received yet"); app.swipeUp(velocity: .slow); shot("afford-not-yet")
    }

    func testWeeklyCheckInChangesAnAnswer() {
        launch()
        reach(app.buttons["Week in review"]).tap()
        see("nice to have"); shot("check-in")
        reach(app.buttons["Safeway: necessary"]).tap()
        XCTAssertTrue(app.buttons["Safeway: nice to have"].waitForExistence(timeout: 5))
    }

    /// Every main screen, for looking at.
    func testScreens() {
        launch(["-readyPause"])
        shot("today"); app.swipeUp(); shot("today-2"); app.swipeUp(); shot("today-3"); app.swipeUp(); shot("today-4")
        for _ in 0..<4 { app.swipeDown() }
        app.buttons["Settings"].tap(); XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5)); app.swipeUp(); shot("settings"); app.swipeUp(); shot("settings-2")
        tab("Plan"); shot("plan"); app.swipeUp(); shot("plan-2")
        tab("Reports"); shot("reports"); app.swipeUp(); shot("reports-2")
        tab("Today")
    }

    /// A month with no entries, two months back so nothing seeded falls in it: zero balances reconcile it.
    func testCloseAMonth() {
        launch(); tab("Reports")
        reach(button(containing: "Month-end close")).tap()
        XCTAssertTrue(app.buttons["Previous month"].waitForExistence(timeout: 5)); app.buttons["Previous month"].tap()
        for ledger in ["Personal", "Business"] {
            reach(app.buttons[ledger].firstMatch, up: true).tap()
            for field in ["Opening statement balance", "Ending statement balance"] { enter("0", in: app.textFields[field]) }
            hideKeyboard()
        }
        reach(app.buttons["Close month and save copy"]).tap()
        confirm("Save accountant copy")
        let copies = text(containing: "Saved accountant copies")
        for _ in 0..<6 where !copies.exists { app.swipeDown() }
        XCTAssertTrue(copies.exists, "no saved copy"); shot("month closed")
    }

    /// Claude's answers fill in the cards, can be changed, and the income type follows the payment into the reports.
    func testImportTransactionsSortedByAI() {
        launch(["-bankSorted"])
        reach(app.staticTexts["Bank accounts"].firstMatch).tap()
        XCTAssertTrue(app.staticTexts["reviewCount"].waitForExistence(timeout: 20))
        let types = app.buttons.matching(identifier: "incomeType")
        XCTAssertTrue(types.firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(types.firstMatch.label.contains("Coaching") || (types.firstMatch.value as? String ?? "").contains("Coaching"), types.firstMatch.debugDescription)
        XCTAssertEqual(app.staticTexts.matching(identifier: "aiNote").firstMatch.label, "Sorted by AI")
        shot("sorted by AI")
        reach(app.buttons["Import"].firstMatch).tap()
        XCTAssertTrue(app.staticTexts["ZELLE FROM PAT JONES"].waitForNonExistence(timeout: 10))
        // The one it wasn't sure about: the person knows better.
        XCTAssertTrue(app.staticTexts["AI’s best guess. Please check it."].waitForExistence(timeout: 10))
        reach(types.firstMatch).tap()
        app.buttons["Interventions"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["AI’s best guess. Please check it."].waitForNonExistence(timeout: 10))
        reach(app.buttons["Import"].firstMatch).tap()
        XCTAssertTrue(app.staticTexts["LAKESIDE RECOVERY LLC"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["CORNER PHARMACY"].waitForExistence(timeout: 10))
        reach(app.buttons["Import"].firstMatch).tap()
        XCTAssertTrue(app.staticTexts["CORNER PHARMACY"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(text(containing: "Looks like a transfer or card payment").waitForExistence(timeout: 10))
        shot("transfer to skip")
        app.navigationBars.buttons.firstMatch.tap()
        app.tabBars.buttons["Reports"].tap()
        reach(text(containing: "Income by type"))
        XCTAssertTrue(text(containing: "Coaching").exists); XCTAssertTrue(text(containing: "Interventions").exists)
        shot("income by type")
    }

    /// Last year's transactions stay out of the list, and the money there was on January 1 pays for January once it's chosen.
    func testStartingBalances() {
        launch(["-startingBalances"])
        reach(app.staticTexts["Bank accounts"].firstMatch).tap()
        XCTAssertTrue(app.buttons["startingBalances"].waitForExistence(timeout: 20)); shot("tracking card")
        XCTAssertTrue(app.staticTexts["$2,871.25 available"].exists); XCTAssertFalse(app.staticTexts["$4,360.00 available"].exists, "a card's unused credit isn't money")
        reach(app.staticTexts["NEW YEAR DINER"]); XCTAssertFalse(app.staticTexts["LAST YEAR CAFE"].exists)
        for _ in 0..<8 where !app.buttons["startingBalances"].isHittable { app.swipeDown() }
        app.buttons["startingBalances"].tap()
        XCTAssertTrue(app.staticTexts["$3,000.00"].waitForExistence(timeout: 10), "checking, with January 1's purchase put back")
        XCTAssertTrue(app.staticTexts["$600.00"].exists, "the card, without January 1's purchase")
        func toggle(_ name: String) -> XCUIElement { app.switches["count \(name)"].firstMatch }
        func flip(_ name: String) { reach(toggle(name)).coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        XCTAssertTrue(toggle("Savings").exists); XCTAssertFalse(toggle("Business Checking").exists)
        flip("Everyday Checking"); flip("Visa")
        for _ in 0..<4 where !text(containing: "Ready for").isHittable { app.swipeDown() }
        XCTAssertTrue(text(containing: "$2,400.00").waitForExistence(timeout: 10)); shot("starting balances")
        app.navigationBars.buttons.firstMatch.tap(); XCTAssertTrue(text(containing: "See what each account started with").waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap(); shot("today with starting money")
        app.tabBars.buttons["Activity"].tap()
        XCTAssertTrue(app.staticTexts["Safeway"].waitForExistence(timeout: 10)); XCTAssertFalse(app.staticTexts["Starting money"].exists)
        app.tabBars.buttons["Reports"].tap()
        reach(text(containing: "so far")); shot("year so far")
    }

    /// Nothing goes to Claude until the person allows it, and turning it off takes one tap.
    func testSortingAsksFirst() {
        launch(["-bankReview"])
        reach(app.staticTexts["Bank accounts"].firstMatch).tap()
        let toggle = app.switches["aiSorting"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 20)); XCTAssertEqual(toggle.value as? String, "0")
        func flip() { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        flip()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 10)); shot("permission to sort")
        app.alerts.buttons["Not now"].tap()
        XCTAssertEqual(toggle.value as? String, "0")
        flip(); app.alerts.buttons["Allow"].tap()
        expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: toggle); waitForExpectations(timeout: 10)
        flip()
        expectation(for: NSPredicate(format: "value == '0'"), evaluatedWith: toggle); waitForExpectations(timeout: 10)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// A first sync brings in hundreds of transactions: the list opens, and splitting, importing, skipping and showing more all work.
    func testReviewABigFirstBankSync() {
        launch(["-bankReview"])
        reach(app.staticTexts["Bank accounts"].firstMatch).tap()
        let count = app.staticTexts["reviewCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 20))
        XCTAssertTrue(count.label.hasPrefix("600 transactions"), count.label)
        XCTAssertTrue(app.staticTexts["Bank shop 1"].waitForExistence(timeout: 10))

        reach(app.buttons["splitPurchase"].firstMatch).tap()
        enter("5", in: app.textFields["splitAmount"].firstMatch)
        XCTAssertEqual(app.textFields["splitAmount"].firstMatch.value as? String, "5")
        hideKeyboard()
        shot("Bank review")
        reach(app.buttons["Import"].firstMatch).tap()
        XCTAssertTrue(app.staticTexts["Bank shop 1"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Bank shop 2"].waitForExistence(timeout: 10))
        reach(app.buttons["Skip"].firstMatch).tap()
        XCTAssertTrue(app.staticTexts["Bank shop 2"].waitForNonExistence(timeout: 10))

        let more = app.buttons["showMoreReview"]
        for _ in 0..<40 where !(more.exists && more.isHittable && !isBehindTabBar(more)) { app.swipeUp(velocity: .fast) }
        XCTAssertFalse(app.staticTexts["Bank shop 29"].exists)
        reach(more).tap()
        for _ in 0..<6 where !app.staticTexts["Bank shop 29"].exists { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["Bank shop 29"].exists)
        for _ in 0..<60 where !count.exists || !count.isHittable { app.swipeDown(velocity: .fast) }
        XCTAssertTrue(count.label.hasPrefix("598 transactions"), count.label)
    }
}
