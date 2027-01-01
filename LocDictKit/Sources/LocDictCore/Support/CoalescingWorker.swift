import Foundation

/// Does a piece of work whenever it is asked to, one run at a time. Requests that arrive during
/// a run lead to exactly one more run afterwards, however many there were.
///
/// For work that always uses the state as it is now, such as "store the settings". An older
/// request can then never overwrite the result of a newer one, and nothing runs twice at once.
@MainActor
public final class CoalescingWorker {
    private let work: @MainActor () async -> Void
    private var requested = false
    private var running = false

    public init(_ work: @escaping @MainActor () async -> Void) {
        self.work = work
    }

    /// Asks for a run. Returns at once.
    public func request() {
        requested = true
        guard !running else { return }
        running = true
        Task {
            while requested {
                requested = false
                await work()
            }
            running = false
        }
    }

    /// `true` while a run is under way or asked for.
    public var isBusy: Bool { running || requested }

    /// Returns when no run is under way and none is asked for. For tests and before quitting.
    public func settle() async {
        while isBusy {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}
