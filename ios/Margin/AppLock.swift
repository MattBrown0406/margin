import SwiftUI
import SwiftData
import Combine
import LocalAuthentication

/// The optional app lock: Face ID, Touch ID or Optic ID, with the device passcode as the fallback. Off until turned on, and
/// for this device only. When it can hide something and when it asks is decided in `AppLockPolicy`.
@MainActor final class AppLock: ObservableObject {
    static let shared = AppLock()
    nonisolated private static let enabledKey = "margin.appLock"
    nonisolated private static let showAmountsKey = "margin.appLockShowsAmounts"
    nonisolated static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// The widget and Siri give amounts without opening the app, so they stay quiet while the lock is on unless the person
    /// says otherwise.
    nonisolated static var hidesAmounts: Bool { isEnabled && !UserDefaults.standard.bool(forKey: showAmountsKey) }

    @Published private(set) var isLocked: Bool
    /// Hides the app's contents in the app switcher, without asking for anything.
    @Published private(set) var isCovered = false
    /// Keeps counting while the phone sleeps, and setting the phone's clock doesn't move it.
    private var leftAt: ContinuousClock.Instant?
    private var isAsking = false
    /// Asked once since the app was opened; after that the person taps Unlock (cancelling must not ask again in a loop).
    private var hasAsked = false
    private var observers: Set<AnyCancellable> = []

    private init() {
        isLocked = AppLockPolicy.shouldLock(enabled: Self.isEnabled, away: nil)
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.willResignActiveNotification).sink { [weak self] _ in MainActor.assumeIsolated { self?.willResignActive() } }.store(in: &observers)
        center.publisher(for: UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in MainActor.assumeIsolated { self?.didEnterBackground() } }.store(in: &observers)
        center.publisher(for: UIApplication.willEnterForegroundNotification).sink { [weak self] _ in MainActor.assumeIsolated { self?.willEnterForeground() } }.store(in: &observers)
        center.publisher(for: UIApplication.didBecomeActiveNotification).sink { [weak self] _ in MainActor.assumeIsolated { self?.didBecomeActive() } }.store(in: &observers)
        publishPrivacy()
    }

    private func willResignActive() { if Self.isEnabled, !isAsking { isCovered = true } }
    private func didEnterBackground() {
        if Self.isEnabled { isCovered = true }
        if !isLocked { leftAt = .now }
        hasAsked = false
    }
    /// Before the first frame is drawn, so nothing shows for a moment on the way back in.
    private func willEnterForeground() {
        if let leftAt, AppLockPolicy.shouldLock(enabled: Self.isEnabled, away: ContinuousClock.now - leftAt) { isLocked = true }
        leftAt = nil
    }
    private func didBecomeActive() {
        isCovered = false
        if isLocked, !hasAsked { Task { await unlock() } }
    }

    func unlock() async {
        guard isLocked, !isAsking else { return }
        hasAsked = true
        if await ask("Unlock Stabilis") { isLocked = false }
    }

    /// Turning the lock on or off asks too. Returns why it couldn't, if it couldn't.
    func setEnabled(_ on: Bool) async -> String? {
        guard on != Self.isEnabled else { return nil }
        if on, !Self.canLock { return "Set a passcode for this device in Settings first. Stabilis uses it when \(Self.methodName) isn’t available." }
        guard await ask(on ? "Turn on the app lock" : "Turn off the app lock") else { return on ? "The lock is still off." : "The lock is still on." }
        objectWillChange.send()
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if !on { isLocked = false; isCovered = false }
        publishPrivacy()
        return nil
    }
    var showsAmounts: Bool {
        get { UserDefaults.standard.bool(forKey: Self.showAmountsKey) }
        set { objectWillChange.send(); UserDefaults.standard.set(newValue, forKey: Self.showAmountsKey); publishPrivacy() }
    }
    /// Tells the widget, which can't see the app's own settings.
    private func publishPrivacy() {
        let shared = UserDefaults(suiteName: WidgetSnapshot.appGroup)
        guard shared?.bool(forKey: WidgetSnapshot.hiddenKey) != Self.hidesAmounts else { return }
        shared?.set(Self.hidesAmounts, forKey: WidgetSnapshot.hiddenKey)
        WidgetBridge.reload()
    }

    private func ask(_ reason: String) async -> Bool {
        isAsking = true; defer { isAsking = false }
        let context = LAContext(); var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            return AppLockPolicy.outcome(success: false, passcodeNotSet: problem?.code == LAError.passcodeNotSet.rawValue) == .noPasscode
        }
        do { return AppLockPolicy.outcome(success: try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason), passcodeNotSet: false) == .unlocked }
        catch { return AppLockPolicy.outcome(success: false, passcodeNotSet: (error as? LAError)?.code == .passcodeNotSet) == .noPasscode }
    }

    static var canLock: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }
    static var methodName: String {
        let context = LAContext(); _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType { case .faceID: return "Face ID"; case .touchID: return "Touch ID"; case .opticID: return "Optic ID"; default: return "the passcode" }
    }
}

private struct LockScreen: View {
    @ObservedObject var lock: AppLock
    var body: some View {
        ZStack {
            Color.marginCream.ignoresSafeArea()
            VStack(spacing: 18) {
                Image("MarginLogo").resizable().scaledToFill().frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous)).accessibilityHidden(true)
                Text("STABILIS").font(.headline).tracking(3)
                if lock.isLocked {
                    Text("Locked").foregroundStyle(.secondary)
                    Button { Task { await lock.unlock() } } label: { Text("Unlock").frame(minWidth: 160).padding(4) }.buttonStyle(.borderedProminent).tint(.marginInk).accessibilityIdentifier("unlock")
                }
            }.foregroundStyle(Color.marginInk).padding()
        }
    }
}

/// Puts the lock in its own window above everything, sheets and alerts included. One per scene, for iPad windows.
struct LockWindow: UIViewRepresentable {
    final class Anchor: UIView {
        private var lockWindow: UIWindow?
        private var watching: AnyCancellable?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, let scene = window.windowScene, lockWindow == nil else { return }
            let cover = UIWindow(windowScene: scene)
            cover.windowLevel = .alert + 1; cover.overrideUserInterfaceStyle = .light
            let host = UIHostingController(rootView: LockScreen(lock: .shared))
            host.view.accessibilityViewIsModal = true
            cover.rootViewController = host; cover.isHidden = true
            lockWindow = cover
            // Published values arrive before they're stored, so use the ones delivered here.
            watching = AppLock.shared.$isLocked.combineLatest(AppLock.shared.$isCovered).sink { [weak self] locked, covered in MainActor.assumeIsolated { self?.show(locked: locked, covered: covered) } }
        }
        private func show(locked: Bool, covered: Bool) {
            guard let lockWindow else { return }
            if locked {
                window?.endEditing(true)
                if !lockWindow.isKeyWindow || lockWindow.isHidden { lockWindow.makeKeyAndVisible() }
            } else {
                let hadFocus = lockWindow.isKeyWindow
                lockWindow.isHidden = !covered
                if hadFocus { window?.makeKey() }
            }
            window?.accessibilityElementsHidden = locked     // the whole window: sheets aren't inside the root view
            lockWindow.layoutIfNeeded()
        }
    }
    func makeUIView(context: Context) -> Anchor { let view = Anchor(); view.isUserInteractionEnabled = false; view.isAccessibilityElement = false; return view }
    func updateUIView(_ view: Anchor, context: Context) {}
}

/// Settings › App lock.
struct AppLockSection: View {
    @Environment(\.modelContext) private var context
    @ObservedObject private var lock = AppLock.shared
    @State private var message: String?
    var body: some View {
        let method = AppLock.methodName
        Section {
            Toggle("Require \(method)", isOn: Binding(get: { AppLock.isEnabled }, set: { on in
                Task {
                    message = await lock.setEnabled(on)
                    // Ones already in Notification Center were written with names and amounts.
                    if AppLock.isEnabled { UNUserNotificationCenter.current().removeAllDeliveredNotifications() }
                    await Reminders.reschedule(context: context)
                }
            })).accessibilityIdentifier("appLock")
            if AppLock.isEnabled { Toggle("Show Safe to Spend in the widget and Siri", isOn: Binding(get: { lock.showsAmounts }, set: { lock.showsAmounts = $0 })) }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        } header: { Text("App lock") } footer: {
            Text("Asks for \(method)\(method == "the passcode" ? "" : ", or your device passcode,") when you open Stabilis or come back after a minute. It applies to this device only. While it’s on, reminders leave out names and amounts, and so do the widget and Siri unless you allow them here.")
        }
    }
}
