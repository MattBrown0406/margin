import SwiftUI
import SwiftData
import BackgroundTasks

@main
struct MarginApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    var body: some Scene {
        WindowGroup { RootView() }
            .modelContainer(MarginStore.shared)
            .backgroundTask(.appRefresh(BankSyncViewModel.refreshTaskID)) {
                await BankRefresh.schedule()
                await BankSyncViewModel.shared.autoSync()
            }
    }
}

/// Asks iOS for a moment in the background, later on, to look for new bank transactions. iOS decides if and when.
@MainActor enum BankRefresh {
    static func schedule() {
        guard UserDefaults.standard.object(forKey: BankSyncViewModel.autoSyncKey) as? Bool ?? true, MarginService.lastKnownConnected == true, MarginAPI.signedIn() != nil else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BankSyncViewModel.refreshTaskID); return
        }
        let request = BGAppRefreshTaskRequest(identifier: BankSyncViewModel.refreshTaskID)
        request.earliestBeginDate = .now.addingTimeInterval(BankReview.interval)
        try? BGTaskScheduler.shared.submit(request)     // not available in the simulator
    }
}

enum MarginStore {
    static let schema = Schema([Transaction.self, BudgetCategory.self, SavingsGoal.self, PauseItem.self, Paycheck.self, BookedJob.self,
                                FinanceSettings.self, Debt.self, Asset.self, NetWorthSnapshot.self, NetAllocation.self, EstimatedTaxPayment.self,
                                MerchantRule.self, ClosedMonth.self, MileageTrip.self, LineChange.self, OpeningBalance.self])
    /// User preference, read at launch. Both modes use the same on-device store, so switching keeps data.
    static let iCloudSyncKey = "margin.iCloudSync"
    private(set) static var isUsingCloudKit = false

    /// One container for the app and its App Intents, so Siri entries land in the same store.
    @MainActor static let shared: ModelContainer = make()

    @MainActor private static func make() -> ModelContainer {
        #if DEBUG && targetEnvironment(simulator)
        if UITestSupport.isActive, let container = try? UITestSupport.container(schema) { return container }
        #endif
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        }
        // `.automatic` syncs through the iCloud container in the app's entitlements and quietly stays
        // local when the device isn't signed in to iCloud.
        if UserDefaults.standard.object(forKey: iCloudSyncKey) as? Bool ?? true,
           let container = try? ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, cloudKitDatabase: .automatic)]) {
            isUsingCloudKit = true
            return container
        }
        do { return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, cloudKitDatabase: .none)]) }
        catch { fatalError("Could not create Stabilis data store: \(error)") }
    }
}
