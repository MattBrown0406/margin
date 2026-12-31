import Foundation
import Testing
@testable import MarginLogic

/// Net assigned to everyday spending can't be spent once a bill has taken it, whichever other rows were assigned.
@Suite struct AssignedEverydayTests {

    private let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1),
                        PlanLine(name: "Everyday", monthlyLimit: 600, isFlexible: true)]

    /// October and November balance exactly, so December starts at zero with nothing carried and nothing unspent.
    /// In December $1,600 of Net arrives and the rent, which has gone up to $1,600 without the plan being changed,
    /// takes all of it. On December 10 the account is empty.
    private var entries: [LedgerEntry] {
        var e: [LedgerEntry] = []
        for m in 10...11 { e += [rN(1600, rD(2026, m, 2)), rS(1000, "Rent", rD(2026, m, 1)), rS(600, "Everyday", rD(2026, m, 15))] }
        e += [rN(1600, rD(2026, 12, 2)), rS(1600, "Rent", rD(2026, 12, 3))]
        return e
    }
    private var cash: Double {
        entries.filter { $0.date < rD(2026, 12, 10, 23) }.reduce(0.0) { $0 + ($1.isNet ? $1.amount : -$1.amount) }
    }
    private func assigned(_ list: [(String, String, Double)]) -> [NetAssigned] {
        list.map { NetAssigned(month: "2026-12", target: $0.0, kind: $0.1, amount: $0.2, date: rD(2026, 12, 2)) }
    }

    @Test func theAccountIsEmpty() {
        #expect(abs(cash) < 0.005)
    }

    /// Assigning nothing: right.
    @Test func withNoAssignmentsNothingIsOffered() {
        let f = PlanFacts(plan: plan, entries: entries, now: rD(2026, 12, 10))
        #expect(abs(f.safe.flexibleHere) < 0.005)
        #expect(abs(f.safe.safeToday) < 0.005)
    }

    /// Assigning the whole plan, exactly as Assign Net suggests: also right.
    @Test func withTheWholePlanAssignedNothingIsOffered() {
        let f = PlanFacts(plan: plan, entries: entries,
                          assigned: assigned([("Rent", "bill", 1000), (NetAllocator.flexibleName, "flexible", 600)]),
                          now: rD(2026, 12, 10))
        #expect(abs(f.safe.flexibleHere) < 0.005)
        #expect(abs(f.safe.safeToday) < 0.005)
    }

    /// Assigning only the everyday line (the rent is on autopay, so its row was zeroed out): the same empty
    /// account now offers the whole $600 everyday budget.
    @Test func assigningOnlyEverydayOffersNothing() {
        let f = PlanFacts(plan: plan, entries: entries,
                          assigned: assigned([(NetAllocator.flexibleName, "flexible", 600)]),
                          now: rD(2026, 12, 10))
        #expect(abs(cash) < 0.005)
        #expect(f.spokenFor.now == 600)
        #expect((f.forecast.first?.stillNeeded ?? 0) == 600)
        #expect(abs(f.safe.flexibleHere) < 0.005, "offered \(f.safe.flexibleHere) with an empty account")
        #expect(abs(f.safe.safeToday) < 0.005, "safe to spend today \(f.safe.safeToday) with an empty account")
    }

    /// The same wrong number reaches the widget and "Can I afford it?".
    @Test func theWidgetAndAffordAgree() {
        let e = entries, a = assigned([(NetAllocator.flexibleName, "flexible", 600)])
        let f = PlanFacts(plan: plan, entries: e, assigned: a, now: rD(2026, 12, 10))
        let snapshot = WidgetSnapshot(entries: e, lines: plan, funding: f.funding, now: rD(2026, 12, 10), calendar: rc)
        let widget = snapshot.safeToSpend(at: rD(2026, 12, 10), calendar: rc)
        #expect(abs(widget?.safeToday ?? 0) < 0.005, "widget shows \(widget?.safeToday ?? -1)")
        let verdict = f.afford(500, rD(2026, 12, 1))
        #expect(verdict.level == .notYet, "afford $500 says \(verdict.level): \(verdict.headline)")
    }
}

/// The same fault reached the way a person is most likely to reach it: Assign Net shows an already-paid bill with
/// the reason "Paid this month; this covers it", and they zero that row rather than label money that has already
/// gone. Everything else is assigned exactly as suggested.
@Suite struct ZeroedBillRowTests {

    private let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1),
                        PlanLine(name: "Power", monthlyLimit: 200, isFlexible: false, dueDay: 18),
                        PlanLine(name: "Everyday", monthlyLimit: 600, isFlexible: true)]

    /// October and November each leave $1,000 over, so December carries $2,000 in. Rent goes out on the 1st, $1,000
    /// of Net arrives on the 5th, and a catch-up power bill of $2,000 lands on the 18th. By the 20th the account is
    /// empty.
    private var entries: [LedgerEntry] {
        var e: [LedgerEntry] = []
        for m in 10...11 { e += [rN(2800, rD(2026, m, 2)), rS(1000, "Rent", rD(2026, m, 1)), rS(200, "Power", rD(2026, m, 18)), rS(600, "Everyday", rD(2026, m, 15))] }
        e += [rS(1000, "Rent", rD(2026, 12, 1)), rN(1000, rD(2026, 12, 5)), rS(2000, "Power", rD(2026, 12, 18))]
        return e
    }
    private var cash: Double { entries.filter { $0.date < rD(2026, 12, 20, 23) }.reduce(0.0) { $0 + ($1.isNet ? $1.amount : -$1.amount) } }
    private func assigned(_ list: [(String, String, Double)]) -> [NetAssigned] {
        list.map { NetAssigned(month: "2026-12", target: $0.0, kind: $0.1, amount: $0.2, date: rD(2026, 12, 5)) }
    }

    @Test func assigningEveryRowAsSuggestedIsRight() {
        #expect(abs(cash) < 0.005)
        let f = PlanFacts(plan: plan, entries: entries,
                          assigned: assigned([("Rent", "bill", 1000), ("Power", "bill", 200), (NetAllocator.flexibleName, "flexible", 600)]),
                          now: rD(2026, 12, 20))
        #expect(abs(f.safe.flexibleHere) < 0.005)
    }

    @Test func zeroingThePaidRentRowOffersNothing() {
        let f = PlanFacts(plan: plan, entries: entries,
                          assigned: assigned([("Power", "bill", 200), (NetAllocator.flexibleName, "flexible", 600)]),
                          now: rD(2026, 12, 20))
        #expect(abs(cash) < 0.005)
        #expect(abs(f.safe.flexibleHere) < 0.005, "offered \(f.safe.flexibleHere) with an empty account")
    }

    /// Assigning money to everyday spending doesn't spend it: what's left of it can still move to a fund next month.
    @Test(arguments: [0.0, 400, 600], [0.0, 250, 600, 800]) func whatWasAssignedAndNotSpentIsLeft(given: Double, spent: Double) {
        let lines = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 2), PlanLine(name: "Food", monthlyLimit: 600, isFlexible: true, dueDay: nil)]
        for rent in [1000.0, 1200] {
            var entries = [rN(1600, rD(2026, 11, 2)), rS(rent, "Rent", rD(2026, 11, 2))]; if spent > 0 { entries.append(rS(spent, "Food", rD(2026, 11, 10))) }
            let assigned = given > 0 ? [NetAssigned(month: "2026-11", target: NetAllocator.flexibleName, kind: "flexible", amount: given, date: rD(2026, 11, 2))] : []
            let carry = NetCarry.carry(nets: [(rD(2026, 11, 2), 1600)], entries: entries, lines: lines, assigned: assigned, taxLineName: "Tax reserve", now: rD(2026, 12, 1), calendar: rc)
            #expect(carry.money == 0 && abs(carry.unspent - max(0, 1600 - rent - spent)) < 0.005, "given \(given), spent \(spent), rent \(rent): \(carry)")
        }
    }
}
