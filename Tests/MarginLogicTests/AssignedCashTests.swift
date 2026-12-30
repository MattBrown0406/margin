import Foundation
import Testing
@testable import MarginLogic

private struct Dice: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

/// Whatever is assigned, in any rows and amounts, Safe to Spend never offers more than the account holds once funds and taxes are out of it.
@Suite struct AssignedCashTests {
    @Test func nothingAssignedCanBeSpentAfterItsGone() {
        var worst = 0.0, example = "", offered = 0, checked = 0
        for round in 0..<6000 {
            var r = Dice(s: 0xA551 &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
            func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &r) < p }
            let rent = roll(600...2000), power = roll(50...300), food = roll(200...900), fun = roll(0...300), car = roll(0...300)
            let plan = [PlanLine(name: "Rent", monthlyLimit: rent, isFlexible: false, dueDay: 1), PlanLine(name: "Power", monthlyLimit: power, isFlexible: false, dueDay: 12),
                        PlanLine(name: "Food", monthlyLimit: food, isFlexible: true), PlanLine(name: "Fun", monthlyLimit: fun, isFlexible: true), PlanLine(name: "Car fund", monthlyLimit: car, isFlexible: false, isFund: true)]
            var entries: [LedgerEntry] = [], cash = 0.0
            // One or two earlier months that spend the plan to the dollar, with some left to carry.
            for month in (chance(50) ? [10, 11] : [11]) {
                let more = roll(0...800); cash += more
                entries += [rN(rent + power + food + fun + car + more, rD(2026, month, 1)), rS(rent, "Rent", rD(2026, month, 1, 13)), rS(power, "Power", rD(2026, month, 12)), rS(food, "Food", rD(2026, month, 20)), rS(fun, "Fun", rD(2026, month, 20))]
            }
            // December: pay that may not cover it, bills that may be higher than planned, some everyday spending; never more than there is.
            let now = rD(2026, 12, Int(roll(6...31))), day = rc.component(.day, from: now)
            for _ in 0..<Int(roll(1...3)) { let pay = roll(200...2500); cash += pay; entries.append(rN(pay, rD(2026, 12, 1))) }
            func buy(_ amount: Double, _ name: String, _ on: Int) { if on <= day, amount <= cash, amount > 0 { cash -= amount; entries.append(rS(amount, name, rD(2026, 12, on, 14))) } }
            if chance(85) { buy(chance(30) ? rent + roll(1...900) : rent, "Rent", 1) }
            if chance(70) { buy(power * (chance(50) ? 1 : roll(50...500) / 100), "Power", 12) }
            for on in 2...31 where chance(12) { buy(roll(5...250), ["Food", "Fun", "Gone"].randomElement(using: &r)!, on) }
            if day >= 28, chance(20) { buy(rent, "Rent", 28) }
            // Any rows, any amounts, up to what's there to assign.
            var left = entries.filter { $0.isNet && $0.date >= rD(2026, 12, 1, 0) }.total, assigned: [NetAssigned] = [], moved = 0.0
            for (name, kind, amount) in [("Rent", "bill", rent), ("Power", "bill", power), (NetAllocator.flexibleName, "flexible", food + fun), ("Car fund", "fund", car), ("Peace", "extra", roll(0...400))].shuffled(using: &r) where chance(50) {
                let value = min(left, chance(70) ? amount : roll(0...1500)); guard value > 0 else { continue }
                left -= value; if ["fund", "extra"].contains(kind) { moved += value }
                assigned.append(NetAssigned(month: "2026-12", target: name, kind: kind, amount: value, date: rD(2026, 12, 2)))
            }
            // Money moved to savings has left the account; if that overdraws it, the history isn't a real one.
            guard cash - moved >= 0 else { continue }
            let facts = PlanFacts(plan: plan, entries: entries, assigned: assigned, now: now), here = facts.safe.flexibleHere
            checked += 1; if here > 0.005 { offered += 1 }
            if here - (cash - moved) > worst { worst = here - (cash - moved); example = "round \(round): \(here) of \(cash - moved), assigned \(assigned.map { "\($0.target) \($0.amount)" }), over \(facts.spokenFor.over), needs \(facts.forecast[0].stillNeeded)" }
            #expect(facts.safe.awaitingPay + facts.safe.beyondPlan <= facts.forecast[0].stillNeeded + 0.01)
        }
        #expect(worst < 0.01, "\(example)")
        #expect(checked > 4000 && offered > 1000, "checked \(checked), offered \(offered)")
    }
}
