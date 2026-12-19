import Foundation
import XCTest

@testable import mlx_workbench

final class ServingRowsTests: XCTestCase {
    private let managed = "/receipts/workbench"
    private let capturedAt = Date(timeIntervalSince1970: 1_000)

    private func server(_ path: String, port: Int, pid: Int, state: String = "running", managed isManaged: Bool = true) -> ServerInfo {
        ServerInfo(path: path, port: port, pid: pid, state: state, modelState: "loaded",
                   receiptsDirectory: isManaged ? managed : "/receipts/other")
    }

    private func snapshot(_ engine: [ServerInfo]) -> ServingInventorySnapshot {
        ServingInventorySnapshot.make(engine: engine, hosts: [], managedReceipts: managed, capturedAt: capturedAt)
    }

    func testSlotWithItsRunningServerAndServiceGivesOneEndpointRow() throws {
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/owned")
        let owned = server(slot.modelPath, port: slot.port, pid: 10)
        let rows = ServingRows.build(slots: [slot], snapshot: snapshot([owned]))
        XCTAssertEqual(rows.count, 1)
        guard case .endpoint(let rowSlot, let rowServer, let service) = try XCTUnwrap(rows.first) else {
            return XCTFail("expected an endpoint row")
        }
        XCTAssertEqual(rowSlot, slot)
        XCTAssertEqual(rowServer, owned)
        XCTAssertEqual(service?.modelID, slot.modelPath)
        XCTAssertEqual(rows.first?.id, "endpoint-\(slot.id.uuidString)")
    }

    func testThirdPartyServiceGivesOneServiceRow() throws {
        let other = server("/models/ollama", port: 11434, pid: 30, managed: false)
        let rows = ServingRows.build(slots: [], snapshot: snapshot([other]))
        XCTAssertEqual(rows.count, 1)
        guard case .service(let service) = try XCTUnwrap(rows.first) else { return XCTFail("expected a service row") }
        XCTAssertEqual(service.modelID, "/models/ollama")
        XCTAssertTrue(rows[0].id.hasPrefix("service-"))
    }

    func testManagedServiceAndItsRunningServerGiveOneServerRowWithTheServiceAttached() throws {
        let launched = server("/models/launched", port: 9002, pid: 50)
        let rows = ServingRows.build(slots: [], snapshot: snapshot([launched]))
        XCTAssertEqual(rows.count, 1)
        guard case .server(let rowServer, let service) = try XCTUnwrap(rows.first) else { return XCTFail("expected a server row") }
        XCTAssertEqual(rowServer, launched)
        XCTAssertEqual(service?.modelID, launched.modelIdentity)
        XCTAssertEqual(rows[0].id, "server-\(try XCTUnwrap(service).id)")
    }

    func testStoppedServerGivesNoServerRowAndExactlyOneServiceRow() throws {
        let stopped = server("/models/stopped", port: 9003, pid: 60, state: "stopped")
        let rows = ServingRows.build(slots: [], snapshot: snapshot([stopped]))
        XCTAssertEqual(rows.count, 1)
        guard case .service(let service) = try XCTUnwrap(rows.first) else { return XCTFail("expected a service row") }
        XCTAssertEqual(service.server?.state, "stopped")
        XCTAssertFalse(ServingWorkspacePresentation.isRunning(rows[0]))
    }

    func testSlotPortHeldByAnotherModelLeavesThatServerItsOwnRow() throws {
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/owned")
        let squatter = server(slot.modelPath, port: slot.port, pid: 70, managed: false)
        let rows = ServingRows.build(slots: [slot], snapshot: snapshot([squatter]))
        XCTAssertEqual(rows.count, 2)
        guard case .endpoint(_, let claimed, let service) = rows[0] else { return XCTFail("expected an endpoint row first") }
        XCTAssertNil(claimed)
        XCTAssertNil(service)
        guard case .service(let external) = rows[1] else { return XCTFail("expected the squatting server second") }
        XCTAssertEqual(external.server, squatter)
    }

    func testExistingEndpointRequiresCurrentProcessIdentity() throws {
        let expected = ServerInfo(path: "/models/owned", runtime: "mlx_lm", port: 8766, pid: 10, state: "running",
                                  receiptsDirectory: "/receipts/other", processStartedAt: "start")
        let current = ServingRows.build(slots: [], snapshot: snapshot([expected]))
        XCTAssertEqual(ServingRows.existingEndpoint(expected, in: current)?.id, current.first?.id)
        let replacement = ServerInfo(path: "/models/owned", runtime: "mlx_lm", port: 8766, pid: 11, state: "running",
                                     receiptsDirectory: "/receipts/other", processStartedAt: "later")
        let changed = ServingRows.build(slots: [], snapshot: snapshot([replacement]))
        XCTAssertNil(ServingRows.existingEndpoint(expected, in: changed))
        let incomplete = ServerInfo(path: "/models/owned", port: 8766, state: "running")
        XCTAssertNil(ServingRows.existingEndpoint(incomplete, in: ServingRows.build(slots: [], snapshot: snapshot([incomplete]))))
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/owned")
        let slotted = ServingRows.build(slots: [slot], snapshot: snapshot([expected]))
        XCTAssertTrue(ServingRows.existingEndpoint(expected, in: slotted)?.id.hasPrefix("service-") == true)
        let managedServer = ServerInfo(path: "/models/owned", runtime: "mlx_lm", port: 8766, pid: 12, state: "running",
                                       receiptsDirectory: managed, processStartedAt: "start")
        let managedRows = ServingRows.build(slots: [slot], snapshot: snapshot([managedServer]))
        XCTAssertEqual(ServingRows.existingEndpoint(managedServer, in: managedRows)?.id, "endpoint-\(slot.id.uuidString)")
    }

    func testRowsAreEndpointsThenServersThenServices() {
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/owned")
        let owned = server(slot.modelPath, port: slot.port, pid: 10)
        let bare = server("/models/bare", port: 9001, pid: 40)
        let thirdParty = server("/models/ollama", port: 11434, pid: 30, managed: false)
        let rows = ServingRows.build(slots: [slot], snapshot: snapshot([thirdParty, owned, bare]))
        XCTAssertEqual(rows.map(\.id).map { $0.split(separator: "-").first.map(String.init) ?? "" }, ["endpoint", "server", "service"])
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
    }

    func testLastSeenEndpointDoesNotAdvertiseAnActionOrCountAsLive() throws {
        let slot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/owned")
        let prior = server(slot.modelPath, port: slot.port, pid: 10)
        var captured = snapshot([prior])
        captured.services[0].stale = true
        let row = try XCTUnwrap(ServingRows.build(slots: [slot], snapshot: captured).first)
        XCTAssertNil(ServingWorkspacePresentation.server(row))
        XCTAssertFalse(ServingWorkspacePresentation.isRunning(row))
        XCTAssertFalse(try XCTUnwrap(ServingWorkspacePresentation.service(row)).canStop)
        XCTAssertEqual(ServingWorkspacePresentation.tally([row]), ServingTally())
        XCTAssertEqual(ServingWorkspacePresentation.status(row, states: [
            slot.id: .running(modelPath: slot.modelPath, port: slot.port)
        ]), "Last seen · loaded")
    }
}

extension ServingRowsTests {
    func testInventoryKeepsObservedServersDistinctThroughFiltering() {
        typealias Inventory = ServingRolesPresentation.Inventory
        let slot = EndpointSlot(enabled: false, port: 8766, modelPath: "/models/owned")
        let other = server("/models/observed", port: 11434, pid: 30, managed: false)
        let observed = ServingRows.build(slots: [], snapshot: snapshot([other]))
        let owned = ServingRows.build(slots: [slot], snapshot: snapshot([]))
        let mixed = owned + observed
        XCTAssertTrue(Inventory(rows: [], models: [], query: "").message?.contains("Load") == true)
        XCTAssertNil(Inventory(rows: owned, models: [], query: "").message)
        XCTAssertTrue(Inventory(rows: observed, models: [], query: "").message?.contains("address") == true)
        let none = Inventory(rows: mixed, models: [], query: "nonsense")
        XCTAssertEqual(none.total, 2)
        XCTAssertEqual(none.message, "No servers match the filter.")
        let reset = Inventory(rows: mixed, models: [], query: " ")
        XCTAssertEqual(reset.endpoints.map(\.id), owned.map(\.id))
        XCTAssertEqual(reset.others.map(\.id), observed.map(\.id))
        XCTAssertEqual(reset.rows.map(\.id), mixed.map(\.id))
    }
}
