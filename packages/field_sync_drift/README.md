# field_sync_drift

Saves [`field_sync`](https://pub.dev/packages/field_sync) data on the device in SQLite, using [Drift](https://pub.dev/packages/drift). Unsent changes, open conflicts and the sync position survive a restart.

## Install

```sh
flutter pub add field_sync field_sync_drift drift_flutter
```

## Use

```dart
import 'package:drift_flutter/drift_flutter.dart';
import 'package:field_sync/field_sync.dart';
import 'package:field_sync_drift/field_sync_drift.dart';

final sync = FieldSync(
  store: DriftSyncStore(driftDatabase(name: 'sync')),
  transport: MyTransport(),
);
```

Without Flutter, pass any other Drift executor, such as `NativeDatabase(File('sync.sqlite'))`.

There is no code to generate. Everything else is described in the [`field_sync` README](https://pub.dev/packages/field_sync).

## Good to know

- Give the store a database file of its own. It creates its own tables and has its own schema version.
- Open the file only once at a time. A second store on the same file doesn't notice the changes of the first.
- The file is not encrypted. If you need that, pass an executor for an encrypted database.
- Fields are saved as JSON, so you can't query single fields with SQL.

## Author

Built by **[Mayur Jain](https://github.com/mjdeveloper1995)**, a mobile developer with 10+ years in Android and Flutter.

[Website](https://mayur-bio.web.app) · [LinkedIn](https://www.linkedin.com/in/mayurjain-mobile) · [GitHub](https://github.com/mjdeveloper1995)
