import Foundation
import Testing
@testable import MarginLogic

private struct Rng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

/// How a month began, kept when the plan is edited in it (`NetCarry.Checkpoint`).
@Suite struct CheckpointTests {
    /// Edits that change nothing leave every later month as it would have been without them, whatever is recorded late for earlier months.
    @Test func aCheckpointAloneChangesNothing() {
        var notes: [String] = []
        for round in 0..<300 {
            var r = Rng(s: UInt64(round) &* 0x9E3779B97F4A7C15 &+ 0xBEEF | 1)
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
            func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &r) < p }
            let rent = roll(600...2200), food = roll(300...1100), car = roll(0...500), tax = roll(0...700)
            let plan = [PlanLine(name: "Rent", monthlyLimit: rent, isFlexible: false, dueDay: Int(roll(1...28))), PlanLine(name: "Food", monthlyLimit: food, isFlexible: true),
                        PlanLine(name: "Car", monthlyLimit: car, isFlexible: false, isFund: true), PlanLine(name: "Trip", monthlyLimit: roll(0...200), isFlexible: false, isFund: true), PlanLine(name: "Tax reserve", monthlyLimit: tax, isFlexible: false)]
            let planned = plan.reduce(0) { $0 + $1.monthlyLimit }, months = Int(roll(3...8)), end = rD(2026, 12, 1, 0)
            var facts = NetCarry.Records(nets: [], entries: [], lines: plan, assigned: [], taxLineName: "Tax reserve"), added = 0.0
            for back in stride(from: months, through: 0, by: -1) {
                let start = rc.date(byAdding: .month, value: -back, to: end)!, key = rc.monthKey(for: start)
                func day(_ n: Double) -> Date { start.addingTimeInterval((n - 1) * 86_400 + 43_200) }
                for _ in 0..<Int(roll(0...2)) { let date = day(roll(1...28)), amount = roll(200...Int(planned * 1.3)); facts.nets.append((date, amount)); facts.entries.append(rN(amount, date)) }
                if chance(85) { facts.entries.append(rS(rent, "Rent", day(roll(1...28)))) }
                facts.entries.append(rS(roll(0...Int(food * 1.4)), "Food", day(roll(1...28))))
                if chance(25) { facts.entries.append(rS(roll(10...900), "Car", day(roll(1...28)))) }
                if chance(15) { facts.entries.append(rS(-roll(10...300), chance(50) ? "Food" : "Car", day(roll(1...28)))) }
                if chance(30) { let amount = roll(10...400); added += amount; facts.assigned.append(NetAssigned(month: key, target: "Car", kind: chance(70) ? "fund" : "extra", amount: amount, date: day(10))) }
                if chance(20) { facts.assigned.append(NetAssigned(month: key, target: "Tax reserve", kind: "tax", amount: roll(10...300), date: day(10))) }
                if chance(15) { facts.setAside[key] = roll(10...400) }
                if chance(15) { let amount = roll(10...200); added += amount; facts.moved.append(NetAssigned(month: key, target: "Car", kind: "rollover", amount: amount, date: day(3))) }
                if chance(10) { facts.taxPaid.append((date: day(15), amount: roll(100...500), fromReserve: roll(0...100))) }
            }
            facts.balances = ["Car": added + (chance(50) ? roll(0...900) : 0), "Trip": chance(30) ? roll(0...900) : 0, "Tax reserve": facts.recorded("Tax reserve") + (chance(30) ? roll(0...900) : 0)]
            // What was there at a time: records of that day, and balances without what was put in since.
            func known(_ now: Date) -> NetCarry.Records {
                var then = facts; let key = rc.monthKey(for: now)
                then.assigned = facts.assigned.filter { $0.month <= key }; then.moved = facts.moved.filter { $0.month <= key }; then.setAside = facts.setAside.filter { $0.key <= key }
                then.balances = Dictionary(uniqueKeysWithValues: facts.balances.map { ($0.key, $0.value - facts.recorded($0.key) + then.recorded($0.key)) })
                return then
            }
            let now = end.addingTimeInterval(roll(0...27) * 86_400 + 43_200), late = Int.random(in: 0..<facts.entries.count, using: &r), hidden = chance(40) ? facts.entries[late] : nil
            func without(_ records: NetCarry.Records) -> NetCarry.Records {
                guard let hidden else { return records }
                var records = records; records.entries.removeAll { $0 == hidden }; if hidden.isNet { records.nets.removeAll { $0.date == hidden.date && $0.amount == hidden.amount } }
                return records
            }
            var points: [NetCarry.Checkpoint] = []
            for back in stride(from: months - 1, through: 0, by: -1) where chance(45) {
                let then = min(now, rc.date(byAdding: .month, value: -back, to: end)!.addingTimeInterval(roll(0...27) * 86_400 + 50_000)), records = without(known(then))
                points = NetCarry.keeping(NetCarry.start(records, checkpoints: points, ended: { _ in .free }, now: then, calendar: rc), in: points, records, ended: { _ in .free }, now: then, calendar: rc)
            }
            if let data = try? JSONEncoder().encode(points), let back = try? JSONDecoder().decode([NetCarry.Checkpoint].self, from: data) { #expect(back == points); points = back }
            let plain = NetCarry.carry(facts, checkpoints: [], ended: { _ in .free }, now: now, calendar: rc), kept = NetCarry.carry(facts, checkpoints: points, ended: { _ in .free }, now: now, calendar: rc)
            func far(_ a: Double, _ b: Double) -> Bool { abs(a - b) > 0.02 }
            if far(plain.money, kept.money) || far(plain.unspent, kept.unspent) || Set(plain.held.keys).union(kept.held.keys).contains(where: { far(plain.held[$0] ?? 0, kept.held[$0] ?? 0) }), notes.count < 8 {
                notes.append("round \(round), late \(hidden.map { "\($0.category) \($0.amount) \(rc.dayKey(for: $0.date))" } ?? "none"), months \(points.map(\.month)): \(plain.money) \(plain.unspent) \(plain.held) became \(kept.money) \(kept.unspent) \(kept.held)")
            }
        }
        #expect(notes.isEmpty, "\(notes.joined(separator: "\n"))")
    }
}
