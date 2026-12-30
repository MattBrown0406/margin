import Foundation

/// When the optional app lock asks for Face ID, Touch ID or the device passcode.
enum AppLockPolicy {
    /// Coming back within this long doesn't ask again.
    static let grace: TimeInterval = 60

    /// - Parameter leftAt: when the app went to the background; nil when it's just been opened, which always asks.
    static func shouldLock(enabled: Bool, leftAt: Date?, now: Date) -> Bool {
        guard enabled else { return false }
        guard let leftAt else { return true }
        let away = now.timeIntervalSince(leftAt)
        return away < 0 || away >= grace   // a clock set back isn't a way in
    }

    enum Outcome: Equatable { case unlocked, stayLocked, noPasscode }
    /// The device owner check falls back to the passcode by itself. With no passcode on the device there's nothing to
    /// check, so the app opens rather than locking its owner out; anyone who could remove the passcode already knew it.
    static func outcome(success: Bool, passcodeNotSet: Bool) -> Outcome { success ? .unlocked : passcodeNotSet ? .noPasscode : .stayLocked }
}
