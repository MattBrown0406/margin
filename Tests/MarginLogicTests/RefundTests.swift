import Foundation
import Testing
@testable import MarginLogic

// Buying something and returning it later leaves every figure as if it never happened. Uses `PlanFacts` (MoneyHarness.swift).
//
// Every history below is "tidy": pay always arrives before it is spent, every bill is paid, every flexible
// line is spent to the penny in finished months, and the cash balance never goes below zero. So nothing was
// "paid some other way" and nothing is unrecorded. For such a history
//
//     carry.money + carry.unspent + everything held  ==  cash on the 1st of this month + this month's refunds
//
// which is the yardstick the owner asked for.

@Suite struct RefundTests {

    // MARK: This month's own spending on the same line

    /// Rent $1,000 due the 20th, groceries $500, a $150 car fund. Pay is $2,000 on the 1st.
    /// November's rent got paid twice by mistake; the landlord sent $1,000 back on December 10.
    ///
    /// Cash: October +$500, November −$500 (the duplicate), so $0 on December 1, then +$1,000 on the 10th.
    /// $1,000 is in the account on December 15 either way — paying December's own rent on the 12th comes out
    /// of December's own $2,000 pay and cannot spend the refund.
    private func duplicateRent(decemberRentPaid: Bool) -> [LedgerEntry] {
        var e: [LedgerEntry] = []
        for m in [10, 11] {
            e.append(rN(2000, rD(2026, m, 1, 9)))
            e.append(rS(1000, "Rent", rD(2026, m, 20)))
            e.append(rS(500, "Groceries", rD(2026, m, 18)))
        }
        e.append(rN(2000, rD(2026, 12, 1, 9)))
        e.append(rS(1000, "Rent", rD(2026, 11, 5)))       // paid twice in November
        e.append(rS(-1000, "Rent", rD(2026, 12, 10)))     // refunded on December 10
        if decemberRentPaid { e.append(rS(1000, "Rent", rD(2026, 12, 12))) }
        return e
    }

    @Test func aRefundSurvivesThisMonthsOwnBill() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 20),
                    PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 150, isFlexible: false, isFund: true)]
        let now = rD(2026, 12, 15)

        let notYet = PlanFacts(plan: plan, entries: duplicateRent(decemberRentPaid: false), now: now)
        let paid = PlanFacts(plan: plan, entries: duplicateRent(decemberRentPaid: true), now: now)

        // Both know the duplicate went $1,000 beyond November's plan, and that this money paid for it.
        #expect(abs((notYet.carry.over["Rent"] ?? 0) - 1000) < 0.01)
        #expect(abs((paid.carry.over["Rent"] ?? 0) - 1000) < 0.01)

        // While December's own rent is still to pay, the refund is correctly here.
        #expect(abs(notYet.totalCash - 1000) < 0.01)
        #expect(abs(notYet.leftToAssign - 3000) < 0.01)
        #expect(abs(paid.totalCash - 1000) < 0.01)
        #expect(abs(paid.carry.money - 1000) < 0.01)
        #expect(abs(paid.leftToAssign - 3000) < 0.01)
        #expect(abs(paid.coverage.needed - 300) < 0.01)
    }

    // MARK: This month's everyday budget

    /// README: "A refund of an earlier month's purchase ... doesn't make this month's everyday budget bigger."
    ///
    /// Rent $1,000 due the 5th, Groceries $400 and Clothes $200 flexible, a $150 car fund, a $100 tax line.
    /// Pay is $2,000 on the 1st. October and November are spent exactly to plan. In December she has paid rent
    /// and spent $250 on groceries, so her $600 everyday budget has $350 left.
    private func coatHistory(coat: Double?) -> [LedgerEntry] {
        var e: [LedgerEntry] = []
        for m in [10, 11] {
            e.append(rN(2000, rD(2026, m, 1)))
            e.append(rS(1000, "Rent", rD(2026, m, 5)))
            e.append(rS(400, "Groceries", rD(2026, m, 15)))
            e.append(rS(200, "Clothes", rD(2026, m, 20)))
        }
        e.append(rN(2000, rD(2026, 12, 1)))
        e.append(rS(1000, "Rent", rD(2026, 12, 5)))
        e.append(rS(250, "Groceries", rD(2026, 12, 8)))
        if let coat {
            e.append(rS(coat, "Clothes", rD(2026, 11, 22)))     // bought in November
            e.append(rS(-coat, "Clothes", rD(2026, 12, 2)))     // returned on December 2
        }
        return e
    }

    @Test func aReturnedCoatLeavesDecembersBudgetAlone() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5),
                    PlanLine(name: "Groceries", monthlyLimit: 400, isFlexible: true),
                    PlanLine(name: "Clothes", monthlyLimit: 200, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 150, isFlexible: false, isFund: true),
                    PlanLine(name: "Tax reserve", monthlyLimit: 100, isFlexible: false)]
        let now = rD(2026, 12, 12)

        let base = PlanFacts(plan: plan, entries: coatHistory(coat: nil), now: now)
        // Cash on December 1: two months of $2,000 in and $1,600 recorded out.
        #expect(abs(base.totalCash - 800) < 0.01)
        #expect(abs(base.safe.flexibleLeft - 350) < 0.01)
        #expect(abs(base.safe.safeToday - 17.50) < 0.01)

        for coat in [180.0, 400] {
            let f = PlanFacts(plan: plan, entries: coatHistory(coat: coat), now: now)
            // The coat is paid for and refunded, so the cash on hand is what it always was.
            #expect(abs(f.totalCash - 800) < 0.01)
            // December's everyday budget is December's: $600, of which $250 is spent.
            #expect(abs(f.safe.flexibleLeft - 350) < 0.01)
            #expect(abs(f.safe.flexibleHere - 350) < 0.01)
            #expect(abs(f.safe.safeToday - 17.50) < 0.01)
        }
    }

    // MARK: The fund that paid

    /// README: "A refund of an earlier month's purchase gives back what that purchase took beyond its month's
    /// plan, as far as this money paid for it, including what the funds went without because of it."
    ///
    /// Rent $1,000 due the 1st, Groceries $500, a $150 car fund. Pay is $2,000 on the 1st.
    /// By November the car fund has had two months' $150 put in it, so it holds $300. A $900 repair in November
    /// takes all $300 of it and $600 of Net. The garage refunds the whole $900 on December 9.
    @Test func aRefundedRepairRefillsTheFund() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1),
                    PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 150, isFlexible: false, isFund: true)]
        let now = rD(2026, 12, 20)
        var e: [LedgerEntry] = []
        for m in [10, 11, 12] {
            e.append(rN(2000, rD(2026, m, 1, 9)))
            e.append(rS(1000, "Rent", rD(2026, m, 1, 13)))
            e.append(rS(500, "Groceries", rD(2026, m, 18)))
        }
        let base = PlanFacts(plan: plan, entries: e, now: now)
        #expect(abs(base.totalCash - 1000) < 0.01)
        #expect(abs((base.carry.held["Car fund"] ?? 0) - 300) < 0.01)

        var v = e
        v.append(rS(900, "Car fund", rD(2026, 11, 20)))
        v.append(rS(-900, "Car fund", rD(2026, 12, 9)))
        let f = PlanFacts(plan: plan, entries: v, now: now)
        // The $600 that came out of Net is given back correctly.
        #expect(abs(f.carry.money - base.carry.money) < 0.01)
        #expect(abs((f.carry.held["Car fund"] ?? 0) - 300) < 0.01)
        #expect(abs(f.totalCash - 1000) < 0.01)
    }
}
