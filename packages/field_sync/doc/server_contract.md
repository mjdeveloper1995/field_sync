# The server contract

`field_sync` works with any server that does the three things below. The paths and the JSON are up to you, because your `SyncTransport` translates. If you have no reason to choose something else, use the `toJson` and `fromJson` methods of the protocol classes, as the examples here do.

[`InMemorySyncServer`](https://github.com/mjdeveloper1995/field_sync/blob/main/packages/field_sync/lib/src/testing/in_memory_server.dart) is a small, complete implementation to compare with.

## What to store

For each record:

- its collection, id and fields
- a **version**, which starts at 1 and goes up by 1 with every change
- a **position** in the list of all changes, used by the pull cursor
- whether it was **deleted**. Keep deleted records, or other devices never find out

You also need a table of **idempotency keys** with the answer that was given to each.

## 1. Push: save one change

```json
{
  "collection": "jobs",
  "id": "J1",
  "baseVersion": 3,
  "idempotencyKey": "5f0c…",
  "patch": {"set": {"status": "done"}, "unset": ["note"]}
}
```

A delete has `"delete": true` in place of `patch`. A new record has `baseVersion` 0.

Do all of this in **one database transaction**:

1. If you know the idempotency key, return the stored answer and stop.
2. Lock the record and compare its version with `baseVersion`. A record that never existed has version 0. A deleted record keeps its version.
3. If the record has a newer version, change nothing and answer `conflict` with your current copy. Don't store the key.
4. If `baseVersion` is higher than your version, refuse the request, for example with a 422. This happens when the server was restored from an old backup.
5. Otherwise apply the change, raise the version by 1, store the key with the answer, and answer `accepted` with the new copy.

```json
{
  "status": "accepted",
  "record": {
    "collection": "jobs", "id": "J1", "version": 4,
    "fields": {"title": "Lift", "status": "done"}
  }
}
```

A deleted record looks like `{"collection": "jobs", "id": "J1", "version": 5, "deleted": true}`. Writing to it again is allowed: apply the patch to an empty record.

The server may fill in or correct fields in step 5. The device takes them over from the answer.

### Why the keys matter

A response can get lost after the change was saved. The device can't tell, so it sends the same request with the same key again. Without step 1 it would get a conflict with its own change.

Keep keys for as long as a device may be offline between two attempts. A few weeks is a sensible start.

## 2. Pull: return changes after a cursor

The device sends the cursor from its last pull, or none the first time. Return the records that changed since then, oldest change first, each one once in its current state, deleted ones included.

```json
{"records": [], "cursor": "1842", "hasMore": false}
```

The cursor is a string that only your server reads. With `hasMore`, the device asks for the next page right away, so the cursor has to move on with every page.

### Don't skip changes

If positions come from a sequence, two transactions can commit in a different order than they got their numbers. A device that pulls in between sees 12, moves its cursor there, and never gets 11. Use one of these:

- Give out positions while holding a lock that lasts until the commit, such as a row with a counter.
- Only return changes that are older than the oldest open transaction.

A timestamp as a cursor has the same problem, and two changes can share one.

## 3. Upload: save a file

The device sends an id and bytes, before the record that needs the file. The same upload can arrive twice, so overwrite.

## Security

The engine sends what the app gives it. Check on the server who may read and change each record, both in push and in pull, and limit the size of uploads.

If a user loses access to a record, send it as deleted in their next pull.
