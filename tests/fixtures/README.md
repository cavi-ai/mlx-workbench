# Shared contract fixtures

Fixtures read by the Python suite (`tests/test_contract_fixtures.py`) and the
native app's XCTest suite (`mlx-mac/mlx-macTests`). When a contract changes,
change the fixture and keep every listed consumer passing.

| Fixture | Contract | Consumers |
| --- | --- | --- |
| `convert-scan-valid.json` | Unwrapped `convert scan` data payload, including per-item `task` labels | `ScanContractTests` and `WorkbenchAPISubprocessTests` (Swift) |
| `convert-scan-missing-bytes.json` | Scan payload missing a required per-model byte count; decoding must reject it | `ScanContractTests` (Swift) |
| `task-capabilities.json` | Engine task capabilities; native contracts remain compatible as the producer adds kinds | `TaskCapabilityContractFixtureTests` (Python), `ContractFixtureTests` and `InferenceTaskTests` (Swift) |
| `config-premium-keys.json` | `config.json` containing keys written by the native app's premium toggles; a load/save cycle must preserve them. The config key universe is closed: keys outside `config._ALLOWED_KEYS` are rejected on load and save | `ConfigContractFixtureTests` (Python), `ContractFixtureTests` (Swift) |
| `quarantine-ledger.jsonl` | Quarantine ledger lines (`moved_at`/`from`/`to`/`bytes`, newest last); optional `kind: "mlxDirectory"` for native model folders, optional `deleted_at` after Trash | `ContractFixtureTests` (Swift) |

Rules:

- Fixtures are data payloads, not transport envelopes (no `status`/`error`
  wrapper), because consumers validate the unwrapped data.
- Keep values distinctive (non-default) so preservation is observable.
