import os

/// A callback guarded by a lock. Holding a closure directly as `OSAllocatedUnfairLock`
/// state re-wraps it in a reabstraction thunk pair on every `withLock { $0 }` read,
/// so a callback read once per audio block nested 6,646 pairs deep and overflowed a
/// dispatch thread's stack. Wrapping it in a struct keeps the stored closure as set.
final class LockedCallback<Callback>: @unchecked Sendable {
    private struct Held { var callback: Callback }
    private let lock: OSAllocatedUnfairLock<Held>

    init(_ callback: Callback) {
        lock = OSAllocatedUnfairLock(uncheckedState: Held(callback: callback))
    }

    var value: Callback {
        get { lock.withLockUnchecked { $0.callback } }
        set { lock.withLockUnchecked { $0.callback = newValue } }
    }
}
