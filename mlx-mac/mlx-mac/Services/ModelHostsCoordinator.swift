import Foundation

@MainActor
final class ModelHostsCoordinator: ObservableObject {
    @Published private(set) var hosts: [ModelHost] = []
    @Published private(set) var discoveredHosts: [ModelHost] = []
    private(set) var discoveredProcessIDs: [UUID: Int] = [:]
    private var discovering = false
    private var discoveryError: String?
    private var protectedDiscoveries: Set<UUID> = []
    private let startedAt = Date()
    private var failedReadTimes: [UUID: Date] = [:]
    var knownHosts: [ModelHost] { hosts + discoveredHosts.filter { discovered in !hosts.contains { $0.id == discovered.id } } }
    @Published private(set) var inventories: [UUID: HostInventory] = [:]
    @Published private(set) var refreshing: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]
    /// Saved hosts whose address refused the last read: no server runs there, so they serve no model.
    @Published private(set) var offline: Set<UUID> = []
    @Published private(set) var storageError: String?
    @Published private(set) var resourcePreview: HostResourcePreview?
    @Published private(set) var resourceBusy = false
    @Published private(set) var resourceApplying = false
    @Published private(set) var resourceMessage: String?
    @Published private(set) var resourceHostID: UUID?
    var resourceUseBlocked: () -> Bool = { false }
    private let store: JSONStore<ModelHost>
    private let discoverLocal: () async throws -> [LocalModelHost]
    private let fetch: @Sendable (ModelHost, String?) async throws -> HostInventory
    private let inspectModel: @Sendable (ModelHost, HostedModel, String?) async throws -> HostInventory
    private let readToken: (UUID) throws -> String?
    private let writeToken: (String?, UUID) throws -> Void
    private var generations: [UUID: UUID] = [:]
    private let inspectResource: @Sendable (ModelHost, HostResourceSelection, String?) async throws -> HostResourcePreview
    private let releaseResource: @Sendable (HostResourcePreview, String?) async throws -> Void
    private var resourceGeneration = UUID()

    init(store: JSONStore<ModelHost> = JSONStore(fileURL: JSONStore<ModelHost>.defaultFileURL("model-hosts.json")),
         discoverLocal: @escaping () async throws -> [LocalModelHost] = LocalModelHostDiscovery.discover,
         readToken: @escaping (UUID) throws -> String? = HostCredentialStore.token,
         writeToken: @escaping (String?, UUID) throws -> Void = HostCredentialStore.setToken,
         fetch: @escaping @Sendable (ModelHost, String?) async throws -> HostInventory = { host, token in
             try await ModelHostClient().inventory(host: host, token: token)
         },
         inspectModel: @escaping @Sendable (ModelHost, HostedModel, String?) async throws -> HostInventory = { host, model, token in
             try await ModelHostClient().inventoryInspecting(model, host: host, token: token)
         },
         inspectResource: @escaping @Sendable (ModelHost, HostResourceSelection, String?) async throws -> HostResourcePreview = { host, selection, token in
             try await HostResourceClient().preview(host: host, selection: selection, token: token)
         },
         releaseResource: @escaping @Sendable (HostResourcePreview, String?) async throws -> Void = { preview, token in
             try await HostResourceClient().release(preview: preview, token: token)
         }) {
        self.store = store; self.discoverLocal = discoverLocal
        self.fetch = fetch; self.inspectModel = inspectModel; self.readToken = readToken; self.writeToken = writeToken
        self.inspectResource = inspectResource; self.releaseResource = releaseResource
        do {
            let saved = try store.load()
            guard Set(saved.map(\.id)).count == saved.count else { throw HostedIntegrationError.invalid("Saved host identities are duplicated.") }
            for host in saved { _ = try host.validatedURL() }
            hosts = saved
        } catch { storageError = "Model hosts could not be read. Resolve the saved host file before editing it." }
    }

    func token(for id: UUID) throws -> String? {
        guard hosts.contains(where: { $0.id == id }) else { return nil }
        return try readToken(id)
    }

    func servingSnapshot(refreshLocal: Bool) async -> ServingHostSnapshot {
        if refreshLocal, discovering {
            return ServingHostSnapshot(errors: ["local-listeners": "A local server discovery is already in progress. Refresh Serving and retry."])
        }
        if refreshLocal, !discovering {
            discovering = true
            defer { discovering = false }
            do {
                let candidates = try await discoverLocal()
                discoveryError = nil
                var processIDs: [UUID: Int] = [:]
                var discovered: [ModelHost] = []
                for candidate in candidates {
                    let address = try? candidate.host.validatedURL()
                    let saved = hosts.first { (try? $0.validatedURL()) == address }
                    let host = saved ?? candidate.host
                    processIDs[host.id] = candidate.processID
                    if saved == nil { discovered.append(host) }
                }
                // A complete scan can retire an ephemeral host. On a failed scan,
                // retain the observations and refuse removal until ownership is known.
                let current = Set((hosts + discovered).map(\.id))
                for host in discoveredHosts where !current.contains(host.id) {
                    inventories[host.id] = nil
                    errors[host.id] = nil
                    protectedDiscoveries.remove(host.id)
                    offline.remove(host.id)
                    failedReadTimes[host.id] = nil
                    generations[host.id] = nil
                    refreshing.remove(host.id)
                }
                discoveredHosts = discovered
                discoveredProcessIDs = processIDs
                let targets = knownHosts.filter { host in
                    let local = (try? host.validatedURL()).flatMap(\.host).map { ["127.0.0.1", "localhost", "::1", "[::1]"].contains($0) } ?? false
                    return local && (hosts.contains(host) || processIDs[host.id] != nil)
                }
                await withTaskGroup(of: Void.self) { group in
                    for host in targets { group.addTask { [weak self] in _ = await self?.refresh(host.id) } }
                }
            } catch {
                discoveryError = "Local server listeners could not be read. The last observations are shown."
                protectedDiscoveries.removeAll()
                for host in discoveredHosts { errors[host.id] = "Local server discovery is unavailable. The last inventory is shown." }
            }
        }
        var sourceErrors: [String: String] = [:]
        if let discoveryError { sourceErrors["local-listeners"] = discoveryError }
        if let storageError { sourceErrors["host-settings"] = storageError }
        for (id, message) in errors { sourceErrors["host:" + id.uuidString] = message }
        var observed = Array(inventories.values)
        for host in knownHosts where offline.contains(host.id) {
            observed.append(HostInventory(host: host, models: [], capturedAt: failedReadTimes[host.id] ?? startedAt))
        }
        for host in knownHosts where inventories[host.id] == nil && !offline.contains(host.id) {
            observed.append(HostInventory(host: host, models: [], capturedAt: failedReadTimes[host.id] ?? startedAt))
            sourceErrors["host:" + host.id.uuidString] = errors[host.id] ?? "Model inventory has not been read. Refresh this source."
        }
        return ServingHostSnapshot(inventories: observed.sorted { $0.host.id.uuidString < $1.host.id.uuidString },
                                   errors: sourceErrors, processIDs: discoveredProcessIDs,
            protectedDiscoveries: Set(protectedDiscoveries.map { "host:" + $0.uuidString }))
    }

    /// Checks the unsaved connection through the same read-only adapter as Refresh.
    /// Neither host state, published inventory nor Keychain is modified.
    func checkConnection(_ host: ModelHost, token: String?, replaceToken: Bool) async throws -> HostInventory {
        _ = try host.validatedURL()
        if let message = host.validationMessage { throw HostedIntegrationError.invalid(message) }
        let credential = replaceToken ? (token?.isEmpty == true ? nil : token) : try self.token(for: host.id)
        let result = try await fetch(host, credential)
        try Task.checkCancellation()
        guard result.host == host, result.models.allSatisfy({ $0.hostID == host.id }),
              Set(result.models.map(\.id)).count == result.models.count else { throw HostHTTPError.invalidResponse }
        return result
    }

    func save(_ host: ModelHost, token: String?, replaceToken: Bool) throws {
        guard !resourceBusy else { throw HostedIntegrationError.invalid("Wait for the host memory operation to finish.") }
        guard storageError == nil else { throw HostedIntegrationError.invalid(storageError!) }
        _ = try host.validatedURL()
        guard !host.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, host.name.count <= 120 else {
            throw HostedIntegrationError.invalid("Enter a host name of 1–120 characters.")
        }
        let oldToken = replaceToken ? try self.token(for: host.id) : nil
        if replaceToken { try writeToken(token?.isEmpty == true ? nil : token, host.id) }
        do { try store.upsert(host, id: \.id) }
        catch {
            if replaceToken {
                do { try writeToken(oldToken, host.id) }
                catch { throw HostedIntegrationError.invalid("Host settings were not saved and the previous credential could not be restored. Review the credential before retrying.") }
            }
            throw HostedIntegrationError.invalid("Host settings could not be saved. The previous configuration is unchanged.")
        }
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            if hosts[index] != host { inventories[host.id] = nil }
            hosts[index] = host
        } else { hosts.append(host) }
        protectedDiscoveries.remove(host.id)
        failedReadTimes[host.id] = nil
        generations[host.id] = UUID(); refreshing.remove(host.id); errors[host.id] = nil; offline.remove(host.id)
        cancelResourcePreview()
    }

    func remove(_ id: UUID) throws {
        guard !resourceBusy else { throw HostedIntegrationError.invalid("Wait for the host memory operation to finish.") }
        guard storageError == nil else { throw HostedIntegrationError.invalid(storageError!) }
        guard try store.update(id: id, keyPath: \.id, transform: { _ in nil }) else {
            throw HostedIntegrationError.invalid("This host is no longer saved. Reopen the host list.")
        }
        hosts.removeAll { $0.id == id }; inventories[id] = nil; generations[id] = UUID()
        refreshing.remove(id); errors[id] = nil; offline.remove(id)
        failedReadTimes[id] = nil
        cancelResourcePreview()
        do { try writeToken(nil, id) }
        catch { throw HostedIntegrationError.invalid("The host was removed, but its Keychain credential could not be removed.") }
    }

    func prepareResource(hostID: UUID, selection: HostResourceSelection) async {
        guard !resourceBusy else { return }
        resourcePreview = nil; resourceMessage = nil
        resourceHostID = hostID
        guard storageError == nil else { resourceMessage = storageError; return }
        guard let host = knownHosts.first(where: { $0.id == hostID }) else { resourceMessage = "This host connection is no longer saved."; return }
        guard !resourceUseBlocked() else { resourceMessage = "Finish the active Workbench comparison before unloading models."; return }
        let generation = UUID(); resourceGeneration = generation; resourceBusy = true
        defer { if resourceGeneration == generation { resourceBusy = false } }
        do {
            let preview = try await inspectResource(host, selection, token(for: host.id))
            guard !Task.isCancelled, resourceGeneration == generation, knownHosts.contains(host) else { return }
            guard !resourceUseBlocked() else { throw HostedIntegrationError.invalid("Finish the active Workbench comparison before unloading models.") }
            guard preview.host == host, preview.selection == selection else { throw HostHTTPError.invalidResponse }
            resourcePreview = preview
        } catch { if resourceGeneration == generation { resourceMessage = AppHost.render(error) } }
    }

    func cancelResourcePreview() {
        guard !resourceApplying else { return }
        resourceGeneration = UUID(); resourcePreview = nil; resourceBusy = false; resourceMessage = nil
    }

    func confirmResource() async {
        guard !resourceBusy, let preview = resourcePreview else { return }
        guard storageError == nil, knownHosts.contains(preview.host), !resourceUseBlocked() else {
            resourcePreview = nil
            resourceMessage = storageError ?? "The connection changed or a Workbench comparison is active. Check again before unloading."; return
        }
        let generation = UUID(); resourceGeneration = generation; resourceBusy = true; resourceMessage = nil
        defer { if resourceGeneration == generation { resourceBusy = false; resourceApplying = false } }
        do {
            let token = try token(for: preview.host.id)
            let fresh = try await inspectResource(preview.host, preview.selection, token)
            guard !Task.isCancelled, resourceGeneration == generation, knownHosts.contains(preview.host) else { return }
            guard fresh.host == preview.host, fresh.selection == preview.selection, !resourceUseBlocked() else {
                throw HostedIntegrationError.invalid("The connection changed or a Workbench comparison is active. Check again before unloading.")
            }
            guard preview.matches(fresh) else {
                resourcePreview = fresh
                resourceMessage = "Activity or model details changed. Review the updated check and confirm again."; return
            }
            resourcePreview = nil; resourceApplying = true
            var outcome = "Request accepted."
            do { try await releaseResource(fresh, token) }
            catch {
                if case HostHTTPError.httpStatus(let status) = error { outcome = "Request rejected (HTTP \(status))." }
                else { outcome = "Request outcome unknown. The host may have accepted it. No automatic retry was made." }
            }
            let refreshed = await refresh(preview.host.id)
            guard resourceGeneration == generation else { return }
            resourceMessage = outcome + " " + resourceReadback(fresh, refreshed: refreshed)
        } catch {
            if resourceGeneration == generation { resourcePreview = nil; resourceMessage = AppHost.render(error) }
        }
    }

    private func resourceReadback(_ preview: HostResourcePreview, refreshed: Bool) -> String {
        guard refreshed, errors[preview.host.id] == nil, let inventory = inventories[preview.host.id] else {
            return "A fresh inventory could not be read; the previous inventory is retained. Memory release could not be verified."
        }
        return preview.host.provider.adapter.releaseReadback(preview, inventory: inventory)
    }

    @discardableResult
    func readModelDetails(_ id: UUID, modelID: String) async -> Bool {
        guard !resourceBusy, errors[id] == nil,
              let inventory = inventories[id], inventory.host.provider.adapter.identifiesWeightsByDigest,
              let model = inventory.models.first(where: { $0.modelID == modelID }),
              model.digest?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return false }
        return await readInventory(id, inspecting: model)
    }

    @discardableResult
    func refresh(_ id: UUID) async -> Bool {
        await readInventory(id)
    }

    private func readInventory(_ id: UUID, inspecting model: HostedModel? = nil) async -> Bool {
        guard let host = knownHosts.first(where: { $0.id == id }), !refreshing.contains(id) else { return false }
        let generation = UUID(); generations[id] = generation; refreshing.insert(id); errors[id] = nil
        defer { if generations[id] == generation { refreshing.remove(id) } }
        do {
            let token = try token(for: id)
            let result: HostInventory
            if let model { result = try await inspectModel(host, model, token) }
            else { result = try await fetch(host, token) }
            guard !Task.isCancelled, generations[id] == generation, knownHosts.contains(host) else { return false }
            guard result.host == host, result.models.allSatisfy({ $0.hostID == id }),
                  Set(result.models.map(\.id)).count == result.models.count else {
                throw HostedIntegrationError.invalid("The host returned inconsistent model identities.")
            }
            if let model {
                guard result.models.contains(where: { $0.id == model.id && $0.digest == model.digest && $0.detailsCapturedAt != nil }) else {
                    throw HostedIntegrationError.invalid("The installed model changed. Refresh and select it again before reading details.")
                }
            }
            inventories[id] = result
            failedReadTimes[id] = nil
            protectedDiscoveries.remove(id)
            offline.remove(id)
            return true
        } catch {
            guard generations[id] == generation, knownHosts.contains(host) else { return false }
            failedReadTimes[id] = Date()
            protectedDiscoveries.remove(id)
            if model == nil, case HostHTTPError.notListening = error {
                inventories[id] = nil
                offline.insert(id)
                return false
            }
            offline.remove(id)
            if model == nil, case HostHTTPError.httpStatus(401) = error, !hosts.contains(host) {
                protectedDiscoveries.insert(id)
                errors[id] = "Workbench needs this server’s API key to check which models it serves."
                return false
            }
            let retained = inventories[id] == nil ? "No inventory is available yet." : "Previous inventory retained."
            let action = model == nil ? "Refresh" : "Model details read"
            var guidance = ModelHostConnectionCheck.guidance(for: error)
            if model != nil {
                if error is HostedIntegrationError { guidance = error.localizedDescription }
                else if case HostHTTPError.httpStatus(404) = error {
                    guidance = "The model-details API or selected model was not found. Refresh the inventory and check this Ollama server's API support."
                }
            }
            errors[id] = error is CancellationError ? "\(action) cancelled. \(retained)"
                : "\(action) failed. \(guidance) \(retained)"
            return false
        }
    }
}
