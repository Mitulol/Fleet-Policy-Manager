# Policy rollout specification (TLA+ / PlusCal)

`PolicyRollout.tla` models how a policy travels from the Policy Service to the
Compliance replicas over a Redis Streams consumer group, then checks it with TLC.

## What is modelled

| Model | Code |
|---|---|
| `Publisher` | publish, update (version + 1) and delete in the Policy Service |
| `Take` | `XREADGROUP` for new events, `XAUTOCLAIM` for abandoned ones |
| `Apply` | the database write in `_handle_event` |
| `Ack` | `XACK` |
| `goto Take`, unacknowledged `Ack` | a replica failing before or after the write |

## Properties

- `DeletedStaysDeleted` (safety): once all events are handled, a deleted policy is inactive.
- `LatestSettings` (safety): once all events are handled, the newest version and settings are stored.
- `AllAcked` (liveness): every published event is eventually acknowledged. Assumes fair scheduling.

## What it found

The original handler (`Guarded = FALSE`) breaks both safety properties, even with no crashes,
because two replicas can apply events out of order:

1. **Stale settings.** v2 is applied, then v1. The row kept version 2 but took v1's settings.
2. **Revived policy.** The delete is applied before the publish. The delete updated no row,
   and the publish then inserted an active one.

The fixed handler (`Guarded = TRUE`) ignores older versions, never reactivates a deleted
policy, and writes a tombstone when a delete arrives first. `tests/test_rollout_ordering.py`
replays these cases against the real handler: all 4 tests fail before the fix and pass after it.

## Run it

Needs Java and `tla2tools.jar` from the TLA+ releases page. From this directory:

    java -cp tla2tools.jar pcal.trans -nocfg PolicyRollout.tla    # only after editing the algorithm
    java -cp tla2tools.jar tlc2.TLC -config Original.cfg PolicyRollout.tla   # prints a counterexample
    java -cp tla2tools.jar tlc2.TLC -config Fixed.cfg PolicyRollout.tla      # no errors

`Fixed.cfg` covers 3 replicas, 4 events and 2 failures (132,517 distinct states, about 25 s on 2 cores).
`Original.cfg` uses 2 replicas and 3 events, which is enough to show the bugs.

## Not covered

- One policy only, with each database write treated as atomic.
- An event published while Redis is down is lost: the Policy Service logs it and does not retry.
  An outbox would close this gap.
- Stream trimming (`MAXLEN` about 10,000) and concurrent edits inside the Policy Service.
