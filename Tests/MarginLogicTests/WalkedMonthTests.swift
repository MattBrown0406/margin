import Foundation
import Testing
@testable import MarginLogic

/// People's months walked by hand, checked to the cent against what's really in the account.
@Suite struct WalkedMonthTests {
    /// Priya pays herself a steady $1,600 on the 1st out of her income buffer. Her plan needs $2,600:
    /// rent $1,600 and groceries $1,000.
    ///
    /// - Nov 20: a job pays her $1,800 Net. Every transfer goes into the buffer, so the buffer holds $1,800
    ///   and her spending account holds nothing. Nothing is recorded as spent in November.
    /// - Dec 1: she moves her $1,600 paycheck out of the buffer into spending. Buffer $200, account $1,600.
    /// - Dec 10: rent $1,600 leaves. Account $0.
    /// - Dec 15: she opens Today.
    ///
    /// Everything she has is $200, in the buffer. Last month's unspent grocery budget is part of what the
    /// paycheck was made of, so it can't be offered on top of it.
    @Test func aSteadyPaycheckIsntCountedAgainAsLastMonthsLeftover() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1600, isFlexible: false, dueDay: 10),
                    PlanLine(name: "Groceries", monthlyLimit: 1000, isFlexible: true)]
        let entries = [rN(1800, rD(2026, 11, 20)), rS(1600, "Rent", rD(2026, 12, 10))]
        let now = rD(2026, 12, 15)
        let f = PlanFacts(plan: plan, entries: entries, paycheck: 1600, now: now)

        // The account, followed to the cent: $1,800 in, $1,600 of rent out, so $200 is left in all.
        let cash = 1800.0 - 1600.0
        #expect(cash == 200)
        #expect(f.carry.unspent == 1000)        // last month's grocery budget, counted as still here
        #expect(f.safe.flexibleHere <= cash + 0.005,
                "Today offers \(f.safe.flexibleHere) of grocery money; she has \(cash)")
    }

    /// The same month without the income buffer: the $1,800 really is in the spending account, with
    /// the same answer.
    @Test func theSameMonthWithoutAPaycheckIsRight() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1600, isFlexible: false, dueDay: 10),
                    PlanLine(name: "Groceries", monthlyLimit: 1000, isFlexible: true)]
        let entries = [rN(1800, rD(2026, 11, 20)), rS(1600, "Rent", rD(2026, 12, 10))]
        let f = PlanFacts(plan: plan, entries: entries, now: rD(2026, 12, 15))
        #expect(f.safe.flexibleHere <= 200 + 0.005, "offers \(f.safe.flexibleHere) of 200")
    }

    /// Priya's steady paycheck again, this time asked whether she can afford a $600 present.
    @Test func aSteadyPaycheckDoesntMakeAffordSayYes() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1600, isFlexible: false, dueDay: 10),
                    PlanLine(name: "Groceries", monthlyLimit: 1000, isFlexible: true)]
        let entries = [rN(1800, rD(2026, 11, 20)), rS(1600, "Rent", rD(2026, 12, 10))]
        let f = PlanFacts(plan: plan, entries: entries, paycheck: 1600, now: rD(2026, 12, 15))
        let verdict = f.afford(600, rD(2026, 12, 15))
        #expect(verdict.level == .notYet, "Afford says \(verdict.level): \(verdict.headline) \(verdict.details). She has $200.")
    }

    /// Elena's plan is rent $1,000 (due the 5th), groceries $800 and $100 a month into a car fund: $1,900 in all.
    /// She assigns every month's Net as Assign Net suggests, so the app's stored fund balance is $100 a month.
    ///
    /// - Nov 3: Net $1,900. Rent $1,000 on the 5th, $800 of groceries through the month. The $100 left is her
    ///   November car-fund money, so the fund holds $100 and the account holds $100 on 1 December.
    /// - Dec 2: Net $1,900. Account $2,000.
    /// - Dec 5: rent $1,000. Account $1,000.
    /// - Dec 8: a $900 car repair. The fund holds $200 (November's $100 and December's $100), so $700 of it
    ///   came out of this month's Net — money gone past the plan.
    /// - Dec 12: $100 of groceries. Account $0.
    /// - Dec 20: she checks her savings account and types the car fund's balance: $0.
    /// - Dec 22: she opens Today.
    ///
    /// She has nothing left: a balance of $0 after the repair doesn't mean the fund paid for all of it.
    @Test func aBalanceTypedAfterARepairStillShowsWhatItTookFromNet() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5),
                    PlanLine(name: "Groceries", monthlyLimit: 800, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 100, isFlexible: false, isFund: true)]
        let entries = [rN(1900, rD(2026, 11, 3)), rS(1000, "Rent", rD(2026, 11, 5)),
                       rS(400, "Groceries", rD(2026, 11, 10)), rS(400, "Groceries", rD(2026, 11, 20)),
                       rN(1900, rD(2026, 12, 2)), rS(1000, "Rent", rD(2026, 12, 5)),
                       rS(900, "Car fund", rD(2026, 12, 8)), rS(100, "Groceries", rD(2026, 12, 12))]
        let assigned = ["2026-11", "2026-12"].flatMap { month in
            [NetAssigned(month: month, target: "Rent", kind: "bill", amount: 1000, date: nil),
             NetAssigned(month: month, target: NetAllocator.flexibleName, kind: "flexible", amount: 800, date: nil),
             NetAssigned(month: month, target: "Car fund", kind: "fund", amount: 100, date: nil)]
        }
        let now = rD(2026, 12, 22)
        // Typing $0 over the app's stored $200 records that the fund paid $200 of the repair.
        let typed = PlanFacts(plan: plan, entries: entries, assigned: assigned, balances: ["Car fund": 0],
                              balancesAt: ["Car fund": rc.startOfDay(for: rD(2026, 12, 20))],
                              fundPaid: ["Car fund": ["2026-12": 200]], now: now)
        // The account, followed to the cent: 1900 + 1900 in, 1000 + 800 + 1000 + 900 + 100 out.
        let cash = 3800.0 - 3800.0
        #expect(cash == 0)
        #expect(typed.safe.flexibleHere <= cash + 0.005,
                "Today offers \(typed.safe.flexibleHere) of grocery money; she has \(cash)")
    }

    /// The same month, with the balance typed the day *before* the repair instead. Then the app knows the fund
    /// held only $100, charges $700 of the repair to Net, and Today offers nothing — which is right.
    @Test func theSameRepairWithTheBalanceTypedBeforeIt() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5),
                    PlanLine(name: "Groceries", monthlyLimit: 800, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 100, isFlexible: false, isFund: true)]
        let entries = [rN(1900, rD(2026, 11, 3)), rS(1000, "Rent", rD(2026, 11, 5)),
                       rS(400, "Groceries", rD(2026, 11, 10)), rS(400, "Groceries", rD(2026, 11, 20)),
                       rN(1900, rD(2026, 12, 2)), rS(1000, "Rent", rD(2026, 12, 5)),
                       rS(900, "Car fund", rD(2026, 12, 8)), rS(100, "Groceries", rD(2026, 12, 12))]
        let assigned = ["2026-11", "2026-12"].flatMap { month in
            [NetAssigned(month: month, target: "Rent", kind: "bill", amount: 1000, date: nil),
             NetAssigned(month: month, target: NetAllocator.flexibleName, kind: "flexible", amount: 800, date: nil),
             NetAssigned(month: month, target: "Car fund", kind: "fund", amount: 100, date: nil)]
        }
        let f = PlanFacts(plan: plan, entries: entries, assigned: assigned, balances: ["Car fund": 200],
                          balancesAt: ["Car fund": rc.startOfDay(for: rD(2026, 12, 7))], now: rD(2026, 12, 22))
        #expect(f.safe.flexibleHere <= 0.005, "offers \(f.safe.flexibleHere)")
    }

    /// Marcus gets $200 of groceries refunded and puts it in his car fund. He answers "yes, this came from Net recorded here" when he raises the balance, so the app records
    /// it as an assignment of $200 to the fund.
    @Test func aRefundMovedIntoAFundIsntAlsoLeftToAssign() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5), PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 200, isFlexible: false, isFund: true)]
        let entries = [rN(1500, rD(2026, 11, 2)), rS(1000, "Rent", rD(2026, 11, 5)), rS(300, "Groceries", rD(2026, 11, 10)), rS(200, "Groceries", rD(2026, 11, 20)),
                       rS(-200, "Groceries", rD(2026, 12, 3))]
        let f = PlanFacts(plan: plan, entries: entries,
                          assigned: [NetAssigned(month: "2026-12", target: "Car fund", kind: "fund", amount: 200, date: rD(2026, 12, 4))],
                          balances: ["Car fund": 200], balancesAt: ["Car fund": rc.startOfDay(for: rD(2026, 12, 4))],
                          now: rD(2026, 12, 10))
        #expect(f.totalCash <= 200 + 0.005, "claims \(f.totalCash) of cash; he has 200")
        #expect(f.leftToAssign <= 0.005, "Assign Net offers \(f.leftToAssign)")
    }

    /// Ruth: rent $1,000 (due the 5th), groceries $500, and a Peace Number goal with no budget line of its own.
    /// She assigns $500 extra to the goal. Nothing moves, but it is spoken for.
    @Test func extraSentToAGoalWithoutAFundLine() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5),
                    PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true)]
        let entries = [rN(2000, rD(2026, 12, 1))]
        let assigned = [NetAssigned(month: "2026-12", target: "Peace Number", kind: "extra", amount: 500, date: rD(2026, 12, 2))]
        let f = PlanFacts(plan: plan, entries: entries, assigned: assigned, now: rD(2026, 12, 10))
        #expect(f.leftToAssign == 1500)
        #expect(f.spokenFor.saved == 500)
        // $2,000 received, $500 promised to the goal, $1,000 of rent still to pay: $500 of groceries is here.
        #expect(f.safe.flexibleHere == 500)
    }

    /// Nadia splits one $600 card charge: $400 to the car fund (a new tyre) and $200 to groceries.
    /// Her car fund holds $400, so the fund pays its part in full and nothing goes past the plan.
    @Test func aSplitPurchaseDrawsOnTheFundForItsOwnPart() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5),
                    PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 200, isFlexible: false, isFund: true)]
        // November fills the fund with its $200, December's plan adds another $200.
        let entries = [rN(1700, rD(2026, 11, 2)), rS(1000, "Rent", rD(2026, 11, 5)), rS(500, "Groceries", rD(2026, 11, 15)),
                       rN(1700, rD(2026, 12, 2)), rS(1000, "Rent", rD(2026, 12, 5)),
                       rS(400, "Car fund", rD(2026, 12, 9)), rS(200, "Groceries", rD(2026, 12, 9))]
        let f = PlanFacts(plan: plan, entries: entries, now: rD(2026, 12, 12))
        #expect(f.spokenFor.over.isEmpty, "nothing should be past the plan: \(f.spokenFor.over)")
        // Groceries: $500 planned, $200 spent, and the month's pay covers the plan.
        #expect(f.safe.flexibleHere == 300)
    }

    /// Omar has no fund and no tax line. His plan is $2,000 a month and he has received $5,000 so far, with
    /// $1,000 of it spent past the plan on a high power bill. None of the screens may count that $1,000.
    @Test func affordForALaterMonthLeavesOutMoneyThatWentPastThePlan() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1200, isFlexible: false, dueDay: 5),
                    PlanLine(name: "Power", monthlyLimit: 200, isFlexible: false, dueDay: 12),
                    PlanLine(name: "Groceries", monthlyLimit: 600, isFlexible: true)]
        let entries = [rN(5000, rD(2026, 12, 2)), rS(1200, "Rent", rD(2026, 12, 5)), rS(1200, "Power", rD(2026, 12, 12))]
        let f = PlanFacts(plan: plan, entries: entries, now: rD(2026, 12, 15))
        #expect(f.spokenFor.over["Power"] == 1000)
        // Received 5000, plan 2000, 1000 gone past it, so 2000 is left over — not 3000.
        #expect(f.forecast[0].cumulative == 2000, "this month carries \(f.forecast[0].cumulative) on")
        #expect(f.forecast[1].cumulative == 0, "January ends at \(f.forecast[1].cumulative)")
        // This month: 600 of groceries, none spent, and the plan is covered.
        #expect(f.safe.flexibleHere == 600)
        // $2,500 now is more than the groceries left plus what this month's plan doesn't need.
        let verdict = f.afford(2500, rD(2026, 12, 15))
        #expect(verdict.level == .notYet, "\(verdict.headline) \(verdict.details)")
        // $500 fits inside the groceries that are here.
        let fits = f.afford(500, rD(2026, 12, 15))
        #expect(fits.level != .notYet, "\(fits.headline) \(fits.details)")
    }

    /// Sam sets $300 a month aside for tax from his jobs' Gross. In November he pays $300 of state estimated
    /// tax through the tax planner, out of the reserve. In December he pays $300 of federal tax and records
    /// that one as an expense on the tax line. Two different payments, eight days apart, of the same size.
    ///
    /// The reserve is empty afterwards. (Only a planner payment within a week of the expense is taken for the same one.)
    @Test func twoTaxPaymentsOfTheSameSizeAreTwo() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5),
                    PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Tax reserve", monthlyLimit: 300, isFlexible: false)]
        let entries = [rN(1500, rD(2026, 10, 2)), rS(1000, "Rent", rD(2026, 10, 5)), rS(500, "Groceries", rD(2026, 10, 20)),
                       rN(1500, rD(2026, 11, 2)), rS(1000, "Rent", rD(2026, 11, 5)), rS(500, "Groceries", rD(2026, 11, 20)),
                       rS(300, "Tax reserve", rD(2026, 12, 5))]
        let f = PlanFacts(plan: plan, entries: entries,
                          setAside: ["2026-10": 300, "2026-11": 300],
                          taxPaid: [(date: rD(2026, 11, 27), amount: 300, fromReserve: 300)],
                          now: rD(2026, 12, 10))
        // Set aside 600 from Gross, paid 300 in November and 300 in December: the reserve is empty.
        // $600 was set aside and $300 paid in November, so $300 was in the reserve when December began.
        #expect((f.carry.held["Tax reserve"] ?? 0) <= 300.005,
                "the reserve is said to have held \(f.carry.held["Tax reserve"] ?? 0) on 1 December; it held 300")
    }

    /// What was bought cost more than the balance showed, and a refund the balance didn't show yet paid the rest: all of both is in it now.
    @Test func aBiggerPurchaseAfterARefund() {
        let entries = [rS(66, "Car", rD(2026, 10, 19)), rS(-66, "Car", rD(2026, 10, 28)), rS(400, "Car", rD(2026, 11, 6))]
        let typed = FundBalance.typed(17, was: 351, entries: entries.matchingRefunds(calendar: rc), paid: ["2026-10": 266], asOf: rD(2026, 10, 20), now: rD(2026, 11, 25), calendar: rc)
        #expect(typed?.paid == ["2026-10": 200, "2026-11": 400])
    }

    /// A balance lowered by mistake and put back, and a refund that came later on the day it was typed, aren't more that the fund paid.
    @Test func aBalancePutBack() {
        let low = FundBalance.typed(120, was: 1200, entries: [], paid: [:], asOf: nil, now: rD(2026, 12, 3), calendar: rc)
        #expect(low?.paid == ["2026-12": 1080])
        for (balance, paid) in [(1200.0, 0.0), (1400, 1080)] { #expect(FundBalance.typed(balance, was: 120, entries: [], paid: low?.paid ?? [:], asOf: low?.asOf, now: rD(2026, 12, 5), calendar: rc)?.paid == ["2026-12": paid]) }
        let bought = rS(126, "Trip", rD(2026, 12, 1)), back = rS(-126, "Trip", rD(2026, 12, 3)), off = FundBalance.typed(474, was: 600, entries: [bought], paid: [:], asOf: nil, now: rD(2026, 12, 3), calendar: rc)
        #expect(off?.paid == ["2026-12": 126])
        // Mistyped and put right the day of the purchase: the fund paid for just that.
        let wrong = FundBalance.typed(60, was: 700, entries: [bought], paid: [:], asOf: nil, now: rD(2026, 12, 1), calendar: rc)
        #expect(wrong?.paid == ["2026-12": 640]); #expect(FundBalance.typed(574, was: 60, entries: [bought], paid: wrong?.paid ?? [:], asOf: wrong?.asOf, now: rD(2026, 12, 1), calendar: rc)?.paid == ["2026-12": 126])
        // The same when another purchase, and its refund, were typed in between.
        let lens = rS(78, "Trip", rD(2026, 12, 5)), again = rS(-78, "Trip", rD(2026, 12, 7)), less = FundBalance.typed(396, was: 474, entries: [bought, back, lens], paid: off?.paid ?? [:], asOf: off?.asOf, now: rD(2026, 12, 5), calendar: rc)
        let up = FundBalance.typed(474, was: 396, entries: [bought, back, lens, again], paid: less?.paid ?? [:], asOf: less?.asOf, now: rD(2026, 12, 7), calendar: rc)
        #expect(FundBalance.typed(871, was: 474, entries: [bought, back, lens, again], paid: up?.paid ?? [:], asOf: up?.asOf, now: rD(2026, 12, 13), calendar: rc)?.paid == ["2026-12": 0])
        for day in [3, 13] { #expect(FundBalance.typed(871, was: 474, entries: [bought, back], paid: off?.paid ?? [:], asOf: off?.asOf, now: rD(2026, 12, day), calendar: rc)?.paid == ["2026-12": 0]) }
    }
    /// What a balance typed by hand says about the purchases and refunds since the last time.
    @Test func aTypedBalanceTellsPurchasesAndRefundsApart() {
        func typed(_ balance: Double, was old: Double, _ entries: [LedgerEntry], asOf: Date? = nil) -> [String: Double] {
            FundBalance.typed(balance, was: old, entries: entries, paid: [:], asOf: asOf, now: rD(2026, 12, 23), calendar: rc)?.paid ?? [:]
        }
        let tyres = rS(1500, "Car fund", rD(2026, 11, 28)), back = rS(-200, "Car fund", rD(2026, 12, 8))
        // $875 went on the tyres and the $200 went into the fund, though the balance only came down by $675.
        #expect(typed(200, was: 875, [tyres, back]) == ["2026-11": 875, "2026-12": -200])
        // It came down by all of a smaller purchase, so its refund went somewhere else.
        #expect(typed(475, was: 875, [rS(400, "Car fund", rD(2026, 11, 28)), back]).filter { $0.value != 0 } == ["2026-11": 400])
        // The fund ran out on the first purchase; the second was paid with something else.
        #expect(typed(0, was: 1000, [tyres, rS(800, "Car fund", rD(2026, 12, 10))]).filter { $0.value != 0 } == ["2026-11": 1000])
        #expect(FundBalance.typed(300, was: 300, entries: [tyres], paid: [:], asOf: nil, now: rD(2026, 12, 23), calendar: rc) == nil)
    }

    /// A refund this month of last month's purchase, with the balance typed after it went back in: it's in the balance, once.
    @Test func aRefundInATypedBalanceCountsOnce() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 5), PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 200, isFlexible: false, isFund: true)]
        let entries = [rN(1700, rD(2026, 11, 2)), rS(1000, "Rent", rD(2026, 11, 5)), rS(500, "Groceries", rD(2026, 11, 20)), rS(200, "Car fund", rD(2026, 11, 25)),
                       rS(-200, "Car fund", rD(2026, 12, 3))]
        let given = [NetAssigned(month: "2026-11", target: "Car fund", kind: "fund", amount: 200, date: rD(2026, 11, 3))]
        // $200 assigned, spent, and refunded: the balance never needed changing until it was typed again on the 4th.
        let f = PlanFacts(plan: plan, entries: entries, assigned: given, balances: ["Car fund": 200], balancesAt: ["Car fund": rD(2026, 12, 4, 0)], now: rD(2026, 12, 10))
        #expect(f.totalCash <= 200.005, "claims \(f.totalCash); there's 200")
    }

    /// A tax payment recorded in the planner as coming from the reserve, when the reserve only had $100: the other $500 came out of this month's
    /// pay, so it can't be spent on groceries too.
    @Test func aPlannerTaxPaymentPastTheReserveTakesFromThisMonth() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 2), PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Tax reserve", monthlyLimit: 100, isFlexible: false)]
        let entries = [rN(1600, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 2))]
        let f = PlanFacts(plan: plan, entries: entries, taxPaid: [(date: rD(2026, 12, 5), amount: 600, fromReserve: 600)], now: rD(2026, 12, 10))
        #expect(f.safe.flexibleHere <= 0.005, "offers \(f.safe.flexibleHere); the account is empty")
        #expect(f.spokenFor.over["Tax reserve"] == 500)
        // Nor with Net assigned to groceries.
        let given = [NetAssigned(month: "2026-12", target: NetAllocator.flexibleName, kind: "flexible", amount: 500, date: rD(2026, 12, 1))]
        #expect(PlanFacts(plan: plan, entries: entries, assigned: given, taxPaid: [(date: rD(2026, 12, 5), amount: 600, fromReserve: 600)], now: rD(2026, 12, 10)).safe.flexibleHere <= 0.005)
    }

    /// Jo has $100 of her food budget left, and $400 of December's plan is still waiting for pay. A $150 coat is $50 too much, not $150, and
    /// she's told about the pay as well.
    @Test func affordMeasuresAgainstTheBudgetLeftAndSaysWhatsWaiting() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1), PlanLine(name: "Food", monthlyLimit: 600, isFlexible: true)]
        let entries = [rN(1600, rD(2026, 11, 2)), rS(1000, "Rent", rD(2026, 11, 1)), rS(600, "Food", rD(2026, 11, 10)),
                       rN(1200, rD(2026, 12, 2)), rS(1000, "Rent", rD(2026, 12, 1)), rS(500, "Food", rD(2026, 12, 10))]
        let f = PlanFacts(plan: plan, entries: entries, now: rD(2026, 12, 20)), coat = f.afford(150, rD(2026, 12, 20))
        #expect(f.safe.flexibleLeft == 100 && f.safe.flexibleHere == 0 && f.safe.awaitingPay == 400)
        #expect(coat.level == .notYet)
        #expect(coat.details == ["It’s \(50.0.money) more than your flexible budget has left.", "Also, \(400.0.money) of December’s plan is still waiting for pay."])
    }

    /// Pay is expected on the 20th: only a bill due earlier than that is due before it.
    @Test func assignNetSaysWhichBillsComeBeforeTheNextPay() {
        for (due, before) in [(10, true), (19, true), (20, false), (25, false), (31, false)] {
            let plan = [PlanLine(name: "Phone", monthlyLimit: 90, isFlexible: false, dueDay: due), PlanLine(name: "Food", monthlyLimit: 500, isFlexible: true)]
            let lines = NetAllocator.suggest(amount: 590, targets: NetAllocator.targets(lines: plan, taxLineName: "Tax reserve", assigned: [:]), now: rD(2026, 12, 5),
                                             nextIncome: rD(2026, 12, 20), surplusTarget: nil, calendar: rc)
            let reason = lines.first { $0.name == "Phone" }?.reason ?? ""
            #expect(reason.hasPrefix("Due the \(due.ordinalString)") && reason.contains("before your next expected job pays") == before, "\(due): \(reason)")
        }
    }

    /// $100 of the plan waits for pay, but a $400 repair took the rest: more pay wouldn't make $450 of the $600 left fit, though it would $150.
    @Test func affordBlamesPayOnlyWhenPayWouldHelp() {
        let safe = SafeToSpend(safeToday: 0, dailyAllowance: 0, spentToday: 0, flexibleLeft: 600, flexibleLimit: 600, daysLeft: 10, fundedLeft: 100, awaitingPay: 100, beyondPlan: 400)
        func headline(_ amount: Double) -> String { Affordability.evaluate(amount: amount, in: rD(2026, 12, 10), now: rD(2026, 12, 10), safe: safe, forecast: [], calendar: rc).headline }
        #expect(headline(150) == "Not yet. The pay for it hasn’t arrived.")
        #expect(headline(450) == "Not this month. That money has gone elsewhere.")
    }

    /// Rosa moves $120 a month into a boiler fund at her bank and never assigns it, so the app shows $0 while counting the plan's amount.
    /// In December she adds $200 more and types what's there, $560: only this month's $320 came from this month's Net.
    @Test func aTypedBalanceDoesntTakeEarlierMonthsFromThisOne() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 900, isFlexible: false, dueDay: 5), PlanLine(name: "Food", monthlyLimit: 700, isFlexible: true),
                    PlanLine(name: "Boiler fund", monthlyLimit: 120, isFlexible: false, isFund: true)]
        var entries: [LedgerEntry] = []
        for m in 10...12 { entries += [rN(1720, rD(2026, m, 2)), rS(900, "Rent", rD(2026, m, 5)), rS(m == 12 ? 300 : 700, "Food", rD(2026, m, 15))] }
        let now = rD(2026, 12, 21), before = PlanFacts(plan: plan, entries: entries, now: now)
        #expect(before.carry.held["Boiler fund"] == 240)
        #expect(FundBalance.unshown(0, held: 240, given: 0, entries: [], now: now, calendar: rc) == 240)
        let given = [NetAssigned(month: "2026-12", target: "Boiler fund", kind: "fund", amount: 120, date: now), NetAssigned(month: "2026-12", target: "Boiler fund", kind: "extra", amount: 200, date: now)]
        let after = PlanFacts(plan: plan, entries: entries, assigned: given, balances: ["Boiler fund": 560], balancesAt: ["Boiler fund": rc.startOfDay(for: now)], now: now)
        #expect(after.totalCash == before.totalCash && after.carry.held["Boiler fund"] == 240 && after.spokenFor.saved == 200)
    }

    /// Neither a refund the fund got back nor a purchase it paid for this month changes what was moved there.
    @Test func whatAFundsShownBalanceLeavesOut() {
        let now = rD(2026, 12, 11), lens = rS(900, "Gear fund", rD(2026, 11, 20)), back = rS(-900, "Gear fund", rD(2026, 12, 9))
        // $100 was left after the lens, and its refund makes $1,000: typing that moved nothing.
        #expect(FundBalance.unshown(100, held: 1000, given: 0, entries: [lens, back], now: now, calendar: rc) == 900)
        // $500 on the 1st, $300 spent and typed as $200, $50 assigned and shown: nothing is missing.
        #expect(FundBalance.unshown(250, held: 500, given: 50, entries: [rS(300, "Gear fund", rD(2026, 12, 3))], now: now, calendar: rc) == 0)
        #expect(FundBalance.unshown(700, held: 500, given: 0, entries: [], now: now, calendar: rc) == 0)
    }

    /// Money assigned to a fund, then spent on rent before a tax payment from the reserve later that month: the payment doesn't hide it.
    @Test func aTaxPaymentDoesntHideAssignedMoneyThatWasSpent() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 2), PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 200, isFlexible: false, isFund: true), PlanLine(name: "Tax reserve", monthlyLimit: 300, isFlexible: false)]
        let entries = [rN(2000, rD(2026, 10, 2)), rS(1000, "Rent", rD(2026, 10, 3)), rS(1000, "Rent", rD(2026, 11, 2)), rS(-300, "Rent", rD(2026, 11, 6))]
        let given = [NetAssigned(month: "2026-10", target: "Car fund", kind: "fund", amount: 200, date: rD(2026, 10, 3))]
        let f = PlanFacts(plan: plan, entries: entries, assigned: given, balances: ["Car fund": 200], taxPaid: [(date: rD(2026, 11, 23), amount: 300, fromReserve: 300)], now: rD(2026, 12, 1))
        #expect(f.totalCash <= 0.005, "claims \(f.totalCash); there's nothing")
    }
}
