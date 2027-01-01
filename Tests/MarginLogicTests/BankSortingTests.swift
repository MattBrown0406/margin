import Foundation
import Testing
@testable import MarginLogic

@Suite struct BankSortingTests {
    private func sorted(_ kind: String, _ category: String?, _ ledger: String) -> SortedTransaction { SortedTransaction(id: "t", ledger: ledger, kind: kind, category: category, sure: true) }

    @Test func aSuggestionCountsOnlyWhileItFits() {
        let lines = ["Groceries", "Fuel"]
        #expect(sorted("income", "Coaching", "business").fits(ledger: "business", incoming: true, options: []))
        #expect(!sorted("income", "Coaching", "business").fits(ledger: "personal", incoming: true, options: lines))   // the account changed ledgers
        #expect(!sorted("income", "Groceries", "business").fits(ledger: "business", incoming: true, options: lines))
        #expect(!sorted("income", "Coaching", "business").fits(ledger: "business", incoming: false, options: []))
        #expect(sorted("expense", "Fuel", "personal").fits(ledger: "personal", incoming: false, options: lines))
        #expect(!sorted("expense", "Gas", "personal").fits(ledger: "personal", incoming: false, options: lines))      // the line has a new name
        #expect(!sorted("expense", "Fuel", "personal").fits(ledger: "personal", incoming: true, options: lines))
        #expect(sorted("refund", "Fuel", "personal").fits(ledger: "personal", incoming: true, options: lines))
        #expect(sorted("pay", nil, "personal").fits(ledger: "personal", incoming: true, options: lines))
        #expect(!sorted("pay", nil, "business").fits(ledger: "business", incoming: true, options: lines))
        #expect(sorted("transfer", nil, "business").fits(ledger: "business", incoming: false, options: []))
        #expect(!sorted("gift", "Fuel", "personal").fits(ledger: "personal", incoming: true, options: lines))
    }

    @Test func eachCreditKindIsOneOfTheReviewChoices() {
        #expect(["income", "pay", "refund"].map { sorted($0, nil, "personal").creditKind } == ["gross", "net", "refund"])
        #expect(sorted("transfer", nil, "personal").creditKind == nil && sorted("expense", nil, "personal").creditKind == nil)
    }

    @Test func incomeAddsUpByType() {
        func gross(_ amount: Double, _ category: String) -> LedgerEntry { LedgerEntry(date: .now, amount: amount, category: category, isIncome: true, ledgerScope: "business", incomeKind: "gross") }
        let net = LedgerEntry(date: .now, amount: 700, category: "Coaching", isIncome: true, ledgerScope: "personal", incomeKind: "net")
        #expect(IncomeTypes.totals([gross(9000, "Intervention income"), gross(100, "Job income"), net]).isEmpty)
        let totals = IncomeTypes.totals([gross(9000, "Intervention income"), gross(250, "Coaching"), gross(8000, "Interventions"), gross(300, "Coaching"), net])
        #expect(totals.map(\.type) == ["Interventions", "Coaching", "Job income"])
        #expect(totals.map(\.amount) == [8000, 550, 9000])
    }

    @Test func onlyNamesTheServiceTakesAreSent() {
        #expect(BankSorting.names(["Fuel", " ", String(repeating: "x", count: 81), String(repeating: "🚗", count: 41)]) == ["Fuel"])
        #expect(BankSorting.names((0..<150).map { "Line \($0)" }).count == 100)
    }
}
