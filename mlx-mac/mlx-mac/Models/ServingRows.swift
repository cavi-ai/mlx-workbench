import Foundation

/// One served thing: a configured endpoint, a running engine server, or another local service.
enum ServingRow: Identifiable, Equatable {
    case endpoint(slot: EndpointSlot, server: ServerInfo?, service: ServingServiceObservation?)
    case server(ServerInfo, service: ServingServiceObservation?)
    case service(ServingServiceObservation)

    var id: String {
        switch self {
        case .endpoint(let slot, _, _): "endpoint-\(slot.id.uuidString)"
        case .server(let server, let service): "server-\(service?.id ?? server.id)"
        case .service(let service): "service-\(service.id)"
        }
    }
}

enum ServingRows {
    static func existingEndpoint(_ expected: ServerInfo, in rows: [ServingRow]) -> ServingRow? {
        guard let pid = expected.pid, pid > 0, pid <= Int(Int32.max),
              let port = expected.port, (1...65535).contains(port),
              let started = expected.processStartedAt, !started.isEmpty else { return nil }
        let candidates = rows.filter { row in
            let service: ServingServiceObservation?
            switch row {
            case .endpoint(_, _, let observation), .server(_, let observation): service = observation
            case .service(let observation): service = observation
            }
            guard let service, !service.stale, let current = service.server,
                  current.state?.lowercased() == "running" else { return false }
            return current.sameProcess(as: expected)
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    static func build(slots: [EndpointSlot], snapshot: ServingInventorySnapshot) -> [ServingRow] {
        let local = snapshot.services.filter(\.isLocal)
        var claimedServices = Set<String>()
        let endpoints: [ServingRow] = slots.map { slot in
            let service = ServingInventoryPresentation.service(for: slot, in: snapshot)
            if let service { claimedServices.insert(service.id) }
            return .endpoint(slot: slot, server: service?.stale == false ? service?.server : nil, service: service)
        }
        var servers: [ServingRow] = []
        var services: [ServingRow] = []
        for service in local where !claimedServices.contains(service.id) {
            if service.isWorkbenchManaged, !service.stale, let server = service.server, server.state == "running" {
                servers.append(.server(server, service: service))
            } else {
                services.append(.service(service))
            }
        }
        return endpoints + servers + services
    }
}
