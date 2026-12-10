import Foundation

/// Keeps track of which saved PCs are switched on, by asking each one every 15 seconds.
final class PCStatusMonitor: ObservableObject {
    enum Status { case unknown, online, offline }
    @Published private(set) var statuses: [UUID: Status] = [:]

    private let store: PCStore
    private var timer: Timer?
    private var checking = false

    init(store: PCStore) {
        self.store = store
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    func status(_ id: UUID) -> Status { statuses[id] ?? .unknown }

    /// Checks all PCs at once (each check takes at most ~1 s).
    func refresh() {
        guard !checking else { return }
        checking = true
        let pcs = store.pcs
        DispatchQueue.global(qos: .utility).async {
            var results: [UUID: Status] = [:]
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: pcs.count) { i in
                let pc = pcs[i]
                let up = PCDiscovery.probe(host: pc.address) != nil
                    || (pc.lastIP.map { $0 != pc.address && PCDiscovery.probe(host: $0) != nil } ?? false)
                lock.lock(); results[pc.id] = up ? .online : .offline; lock.unlock()
            }
            DispatchQueue.main.async {
                self.statuses = results
                self.checking = false
            }
        }
    }

    /// A live connection proves the PC is on, whatever the last check said.
    func markOnline(_ id: UUID) { statuses[id] = .online }
}
