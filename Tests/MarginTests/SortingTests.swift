import Foundation
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import Margin

/// Answers for the bank service, so nothing leaves the simulator.
private final class FakeService: URLProtocol {
    nonisolated(unsafe) static var reply: (String, [String: Any]) -> (Int, [String: Any]) = { _, _ in (500, [:]) }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == MarginService.baseURL?.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { data.append(contentsOf: buffer[0..<n]) }
        }
        let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let (status, answer) = Self.reply(request.url!.path, body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer)); client?.urlProtocolDidFinishLoading(self)
    }
}

/// The whole way round: the screen asks the service, and its answers reach the cards, without asking again and again.
@MainActor @Suite(.serialized) struct SortingTests {
    @Test func theScreenSortsWhatIsWaitingOnce() async throws {
        SessionTokenStore.testing = [:]
        let tokens = SessionTokenStore(), payload = Data(#"{"sub":"tester","exp":99999999999}"#.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        tokens.save("h.\(payload).s")
        try #require(tokens.validToken() != nil)
        URLProtocol.registerClass(FakeService.self)
        let model = BankSyncViewModel.shared
        defer { URLProtocol.unregisterClass(FakeService.self); tokens.delete(); model.signedOut(); SessionTokenStore.testing = nil }

        let date = ISO8601DateFormatter.marginDate.string(from: .now)
        let waiting = (0..<120).map { (n: Int) -> [String: Any] in
            ["id": "t\(n)", "accountId": "a", "name": "Shop number \(n)", "amount": n == 0 ? -250.0 : 10.0, "currency": "USD", "date": date, "pending": n == 1, "category": "GENERAL_MERCHANDISE"]
        }
        let bank: [String: Any] = ["itemId": "i", "institutionName": "Test Bank", "linkedAt": date, "requiresAttention": false,
                                   "accounts": [["id": "a", "name": "Checking", "type": "depository", "subtype": "checking", "mask": "", "currency": "USD"]]]
        nonisolated(unsafe) var asked: [[String]] = [], fail = true
        FakeService.reply = { path, body in
            switch path {
            case "/v1/plaid/accounts": return (200, ["connections": [bank]])
            case "/v1/plaid/sync": return (200, ["added": 120, "modified": 0, "removed": 0, "hasMore": false, "transactions": waiting])
            case "/v1/sort":
                if fail { fail = false; return (502, ["error": "Stabilis could not sort these right now"]) }
                let list = body["transactions"] as! [[String: String]]
                asked.append(list.map { $0["id"]! })
                // One gets no answer: it isn't asked about again.
                return (200, ["sorted": list.filter { $0["id"] != "t5" }.map { $0["id"] == "t0" ? ["id": "t0", "ledger": $0["ledger"]!, "kind": "pay", "sure": true] : ["id": $0["id"]!, "ledger": $0["ledger"]!, "kind": "expense", "category": "Fuel", "sure": false] as [String: Any] }])
            default: return (404, [:])
            }
        }
        await model.load()
        await model.sync(try #require(model.connections.first))
        #expect(model.reviewTransactions.count == 120)
        UserDefaults.standard.set(true, forKey: BankSyncViewModel.sortingKey)

        let container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        StarterBudget.insert(into: container.mainContext); try container.mainContext.save()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: NavigationStack { BankAccountsView() }.modelContainer(container))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<50 where model.sortProblem == nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(model.sortProblem == "Stabilis could not sort these right now")
        try await Task.sleep(for: .milliseconds(500))
        #expect(asked.isEmpty)                       // it waits for the person, rather than trying over and over
        model.retrySorting()
        for _ in 0..<50 where model.sorted.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .seconds(1))
        #expect(asked.count == 1 && asked.first?.count == 50 && asked.first?.contains("t1") == false)
        #expect(model.sorted.count == 49 && model.sorted["t0"]?.kind == "pay" && model.sorted["t5"] == nil)

        // The bank corrects one and takes the rest back: only suggestions that still hold stay.
        FakeService.reply = { path, _ in
            path == "/v1/plaid/sync" ? (200, ["added": 0, "modified": 1, "removed": 0, "hasMore": false, "transactions": [waiting[0], waiting[2].merging(["amount": 11.0]) { _, new in new }]])
                : path == "/v1/plaid/accounts" ? (200, ["connections": [bank]]) : (502, ["error": "no"])
        }
        await model.sync(try #require(model.connections.first))
        #expect(Array(model.sorted.keys) == ["t0"])
        model.signedOut()
        #expect(model.sorted.isEmpty && !UserDefaults.standard.bool(forKey: BankSyncViewModel.sortingKey))
    }
}
