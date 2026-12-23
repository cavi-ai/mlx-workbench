import Foundation
import Observation

// MARK: - ManagedModelRecordsCoordinator
//
// Publishes the managed-model install ledger for Library, Discover, and Scout.
// AppHost.startLiveServices remains the launch entry that asks for the first refresh.

@MainActor
@Observable
final class ManagedModelRecordsCoordinator {
    private(set) var records: [ManagedModelInstall] = []
    private let store: ManagedModelInstallStore

    init(store: ManagedModelInstallStore) {
        self.store = store
    }

    func refresh() async {
        if let records = try? await store.records() {
            self.records = records
        }
    }
}
