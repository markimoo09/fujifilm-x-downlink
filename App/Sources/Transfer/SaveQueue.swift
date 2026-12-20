import Foundation

/// Saves finished downloads one at a time, in the order they were queued, while the camera
/// carries on with the next file. Saving to Photos takes a few tenths of a second a photo; done
/// in line, the camera sat idle for all of it.
@MainActor
final class SaveQueue {
    /// Every save queued and not yet known to be finished, oldest first. Each one waits for the
    /// one before it, so they finish in this order.
    private var chain: [Task<Void, Never>] = []
    /// How many at the front of `chain` have finished.
    private var finished = 0

    /// Saves queued or running.
    var pending: Int { chain.count - finished }

    /// Queues `save` after everything queued before it. It runs even if the transfer is stopped
    /// meanwhile: a photo that made it across is kept.
    func enqueue(_ save: @escaping @MainActor () async -> Void) {
        let previous = chain.last
        chain.append(Task { @MainActor [weak self] in
            await previous?.value
            await save()
            self?.didFinishOne()
        })
    }

    /// Returns once no more than `limit` saves are queued or running.
    func wait(untilAtMost limit: Int) async {
        while pending > max(0, limit) {
            // They finish in order: once this one is done, `limit` are left at most.
            await chain[chain.count - max(0, limit) - 1].value
        }
    }

    /// Returns once every queued save has finished.
    func finish() async { await wait(untilAtMost: 0) }

    private func didFinishOne() {
        finished += 1
        if finished == chain.count {
            chain.removeAll()
            finished = 0
        }
    }
}
