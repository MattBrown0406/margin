import Foundation

/// When the optional app lock asks for Face ID, Touch ID or the device passcode.
enum AppLockPolicy {
    /// Coming back within this long doesn't ask again.
    static let grace: Duration = .seconds(60)

    /// - Parameter away: how long the app was in the background, on a clock that setting the time doesn't change; nil when
    ///   it's just been opened, which always asks.
    static func shouldLock(enabled: Bool, away: Duration?) -> Bool {
        guard enabled else { return false }
        return away.map { $0 < .zero || $0 >= grace } ?? true
    }

    enum Outcome: Equatable { case unlocked, stayLocked, noPasscode }
    /// The device owner check falls back to the passcode by itself. With no passcode on the device there's nothing to
    /// check, so the app opens rather than locking its owner out; anyone who could remove the passcode already knew it.
    static func outcome(success: Bool, passcodeNotSet: Bool) -> Outcome { success ? .unlocked : passcodeNotSet ? .noPasscode : .stayLocked }
}
