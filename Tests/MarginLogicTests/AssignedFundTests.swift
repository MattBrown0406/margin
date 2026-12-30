import Foundation
import Testing
@testable import MarginLogic

/// Assigning Net moves no money: what was assigned to a fund is gone if it was spent on something else. Hand-computed histories whose account
/// never goes below zero.

@Suite struct AssignedFundTests {

    /// Net assigned to a fund, then eaten by everyday overspending is gone.
    ///
    /// Plan: Rent 1,000 (due 1st) · Food 500 (flexible) · Car fund 200 (fund)  →  1,700 a month.
    ///
    ///   1 Nov   Net 1,700         bank 1,700
    ///   1 Nov   Rent 1,000        bank   700
    ///           Assign Net, exactly as the screen suggests: Rent 1,000 · Car fund 200 · Everyday 500
    ///  20 Nov   Food   700        bank     0     ← 200 past the 500 everyday pot
    ///   1 Dec   Net 1,700         bank 1,700
    ///   1 Dec   Rent 1,000        bank   700
    ///   5 Dec   Car fund 400      bank   300     ← new tyres
    ///
    /// The account is empty on 1 December: November's everyday overspend ate the 200 the car fund was
    /// assigned (assigning moves no money — the app says so itself). So on 6 December the car fund holds
    /// nothing of its own and can pay only with December's planned 200. 200 of the 400 tyres went past the
    /// plan, so only 300 of the 500 food budget is really here — exactly the 300 in the bank.
    @Test func assignedFundMoneySpentElsewhereIsGone() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1),
                    PlanLine(name: "Food", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 200, isFlexible: false, isFund: true)]
        let e = [rN(1700, rD(2026, 11, 1)), rS(1000, "Rent", rD(2026, 11, 1)), rS(700, "Food", rD(2026, 11, 20)),
                 rN(1700, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 1)), rS(400, "Car fund", rD(2026, 12, 5))]
        let assigned = [NetAssigned(month: "2026-11", target: "Rent", kind: "bill", amount: 1000, date: rD(2026, 11, 1)),
                        NetAssigned(month: "2026-11", target: "Car fund", kind: "fund", amount: 200, date: rD(2026, 11, 1)),
                        NetAssigned(month: "2026-11", target: NetAllocator.flexibleName, kind: "flexible", amount: 500, date: rD(2026, 11, 1))]
        // The app raises the fund's balance when Assign Net puts money in it (`addToFundOrGoal`).
        let f = PlanFacts(plan: plan, entries: e, assigned: assigned, balances: ["Car fund": 200], now: rD(2026, 12, 6))

        // The bank: 0 on 1 December, 300 on 6 December.
        #expect(aStartCash(e, now: rD(2026, 12, 6)) == 0)
        #expect(aCash(e, through: rD(2026, 12, 6)) == 300)
        #expect(aLowest(e) == 0)

        // Right: nothing carried, and nothing in the fund.
        #expect(abs(f.totalCash - 0) < 0.05, "carry claims \(f.totalCash) of cash; the account held 0 on 1 December")
        // Right: 200 of the tyres went past the plan.
        #expect(abs((f.spokenFor.over["Car fund"] ?? 0) - 200) < 0.05, "over the plan on Car fund is \(f.spokenFor.over["Car fund"] ?? 0), should be 200")
        #expect(abs(f.spokenFor.overspent - 200) < 0.05, "overspent is \(f.spokenFor.overspent), should be 200")
        // Right: Safe to Spend offers the 300 that is there, not the whole 500 food budget.
        #expect(abs(f.safe.flexibleHere - 300) < 0.05, "Safe to Spend offers \(f.safe.flexibleHere); only 300 is in the account")
        #expect(abs(f.safe.beyondPlan - 200) < 0.05, "beyondPlan is \(f.safe.beyondPlan), should be 200")
        #expect(f.safe.reason("December’s plan") == "\(200.money) has gone past December’s plan",
                "reason is \"\(f.safe.reason("December’s plan"))\"")
    }

    /// CONTROL for the identical cash history, with the fund fed by the plan alone (no Assign Net record).
    @Test func controlTheSameHistoryWithoutAssignNetIsRight() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1),
                    PlanLine(name: "Food", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 200, isFlexible: false, isFund: true)]
        let e = [rN(1700, rD(2026, 11, 1)), rS(1000, "Rent", rD(2026, 11, 1)), rS(700, "Food", rD(2026, 11, 20)),
                 rN(1700, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 1)), rS(400, "Car fund", rD(2026, 12, 5))]
        let f = PlanFacts(plan: plan, entries: e, now: rD(2026, 12, 6))
        #expect(abs(f.totalCash - 0) < 0.05)
        #expect(abs((f.spokenFor.over["Car fund"] ?? 0) - 200) < 0.05)
        #expect(abs(f.safe.flexibleHere - 300) < 0.05)
        #expect(f.safe.reason("December’s plan") == "\(200.money) has gone past December’s plan")
    }

    /// A fund purchase that eats the fund's own monthly plan amount is not taken off the everyday
    /// money that Net was assigned to, so Safe to Spend offers money the purchase already spent.
    ///
    /// Plan: Rent 1,000 (due 10th) · Food 600 (flexible) · Car fund 300 (fund)  →  1,900 a month.
    /// December is her first month, so nothing is carried and the car fund starts empty.
    ///
    ///   1 Dec   Net 1,900        bank 1,900
    ///           Assign Net: Rent 1,000 · Everyday 600 (the car-fund row left at 0 — she'll do it later)
    ///  10 Dec   Rent    1,000    bank   900
    ///  12 Dec   Car fund 900     bank     0     ← a car repair
    ///
    /// On 15 December the account is empty and no food has been bought, so none of the 600 food budget is
    /// here. The repair took the 300 the plan puts in the car fund plus 600 past it.
    @Test func aFundPurchaseTakesTheFundsPlanAmountToo() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 10),
                    PlanLine(name: "Food", monthlyLimit: 600, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 300, isFlexible: false, isFund: true)]
        let e = [rN(1900, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 10)), rS(900, "Car fund", rD(2026, 12, 12))]
        let assigned = [NetAssigned(month: "2026-12", target: "Rent", kind: "bill", amount: 1000, date: rD(2026, 12, 1)),
                        NetAssigned(month: "2026-12", target: NetAllocator.flexibleName, kind: "flexible", amount: 600, date: rD(2026, 12, 1))]
        let f = PlanFacts(plan: plan, entries: e, assigned: assigned, now: rD(2026, 12, 15))
        #expect(aCash(e, through: rD(2026, 12, 15)) == 0)
        #expect(aLowest(e) == 0)
        #expect(abs((f.spokenFor.over["Car fund"] ?? 0) - 600) < 0.05)
        // The account is empty, so no food money is here.
        #expect(abs(f.safe.flexibleHere - 0) < 0.05, "Safe to Spend offers \(f.safe.flexibleHere); the account is empty")
        #expect(abs((f.funding?.limit ?? -1) - 0) < 0.05, "funded flexible limit is \(f.funding?.limit ?? -1), should be 0")
    }

    /// The same history with no Assign Net at all is right: the `kept` branch is what lets it through.
    @Test func controlBug2WithoutAssignNetIsRight() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 10),
                    PlanLine(name: "Food", monthlyLimit: 600, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 300, isFlexible: false, isFund: true)]
        let e = [rN(1900, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 10)), rS(900, "Car fund", rD(2026, 12, 12))]
        let f = PlanFacts(plan: plan, entries: e, now: rD(2026, 12, 15))
        #expect(abs(f.safe.flexibleHere - 0) < 0.05)
    }

    /// The same with the tax reserve instead of a sinking fund.
    ///
    ///   1 Nov  Net 1,700 · Rent 1,000; Assign Net: Rent 1,000 · Tax reserve 200 · Everyday 500
    ///  20 Nov  Food 700  → bank 0
    ///   1 Dec  Net 1,700 · Rent 1,000 → bank 700
    ///   5 Dec  Tax reserve 400 (a quarterly payment) → bank 300
    @Test func assignedTaxMoneySpentElsewhereIsGone() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1),
                    PlanLine(name: "Food", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Tax reserve", monthlyLimit: 200, isFlexible: false)]
        let e = [rN(1700, rD(2026, 11, 1)), rS(1000, "Rent", rD(2026, 11, 1)), rS(700, "Food", rD(2026, 11, 20)),
                 rN(1700, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 1)), rS(400, "Tax reserve", rD(2026, 12, 5))]
        let assigned = [NetAssigned(month: "2026-11", target: "Rent", kind: "bill", amount: 1000, date: rD(2026, 11, 1)),
                        NetAssigned(month: "2026-11", target: "Tax reserve", kind: "tax", amount: 200, date: rD(2026, 11, 1)),
                        NetAssigned(month: "2026-11", target: NetAllocator.flexibleName, kind: "flexible", amount: 500, date: rD(2026, 11, 1))]
        let f = PlanFacts(plan: plan, entries: e, assigned: assigned, now: rD(2026, 12, 6))
        #expect(aStartCash(e, now: rD(2026, 12, 6)) == 0)
        #expect(aCash(e, through: rD(2026, 12, 6)) == 300)
        #expect(abs(f.totalCash - 0) < 0.05, "carry claims \(f.totalCash) of cash; the account held 0 on 1 December")
        #expect(abs(f.safe.flexibleHere - 300) < 0.05, "Safe to Spend offers \(f.safe.flexibleHere); only 300 is in the account")
    }
}
