# field_sync

[![CI](https://github.com/mjdeveloper1995/field_sync/actions/workflows/ci.yml/badge.svg)](https://github.com/mjdeveloper1995/field_sync/actions/workflows/ci.yml)

An offline-first sync engine for Dart and Flutter. Edits are saved on the device, sent when the network allows, and merged field by field. When two people change the same field, a person decides.

| Package | What it is |
| --- | --- |
| [`field_sync`](packages/field_sync) | The engine. Pure Dart, no dependencies. **Start with its README.** |
| [`field_sync_drift`](packages/field_sync_drift) | Saves the data in SQLite, using Drift |

Your server needs to follow the [server contract](packages/field_sync/doc/server_contract.md).

## Work on it

```sh
dart pub get
dart analyze
(cd packages/field_sync && dart test)
(cd packages/field_sync_drift && dart test)
```

Bug reports are welcome, best with a test that uses `InMemorySyncServer` and `SimulatedNetwork`. The scope is syncing only: ready-made backends, encryption and UI are left to other packages.

## License

MIT
