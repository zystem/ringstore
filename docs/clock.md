# Time: which clock places a sample

Kind: explanation, with the setting and the counters as a reference at the
end.

## Which time a sample gets

A sample is put into the slot of the **scrape round**, taken from the clock
of the replica when the round starts. It does not get the timestamp that the
kubelet prints on the line. Two reasons:

- the kubelet's statistics can be older than one step (a cgroup is read
  every few seconds), and a slot holds the latest value known;
- a node whose clock is wrong cannot put its series in the wrong files. Only
  the clock of the replica counts.

So there is no "accept samples up to N seconds old or in the future" window
as in databases that take the client's timestamp. The remaining risk is the
replica's **own** clock.

## What a wrong clock of ours would do

- A clock that is **ahead** (a wrong date after a boot, a step by NTP)
  puts data in files of the future, and the retention, which counts back
  from our "now", deletes good data.
- A clock that is **behind** makes every sample of the head window late, and
  it is dropped until the clock catches up.

## The check

Every response of the API server has a `Date` header, the cluster's time to
the second. The replica remembers the last one and when it arrived (on the
monotonic clock). The cluster's time now is that date plus the monotonic
time since. The monotonic clock does not follow a step of the wall clock,
and it does follow a pause of the process (a stop of an hour is not an
error). The difference to our wall clock is the error of our clock.

When the error is more than `--max-clock-skew` seconds (default 60, in
either direction):

1. the round is still scraped, which keeps the cluster's time fresh, but
   **nothing is stored** (no sample, no flush, no deletion by retention);
2. `/readyz` answers 503 `not ready: our clock differs from the cluster's,
   nothing is stored`, and the log says it once;
3. when the error is within the limit again, storing goes on, and the log
   says so once. The slots of the rounds that were not stored are empty;
   replica repair fills them from a peer.

The date has a resolution of one second and a response takes some time, so
the error shows 0 to 1 s even when the clocks agree. A limit of a few
seconds would trip by itself; do not set one below 5.

If the API server's own clock is the wrong one, the check stops all storing.
`--max-clock-skew=0` turns the check off.

**Skipped windows.** After a pause the head window moves to the window of
the new time at once, and the windows in between (empty) are not flushed
one by one (a pause of an hour would flush 60 of them, and every flush also
seals and checks files).

## Settings and counters

| Flag | Default | Meaning |
|---|---|---|
| `--max-clock-skew=SECONDS` | 60 | the largest error of our clock that is accepted; 0 = no check; a change needs a restart |

| Counter in the stats line | Meaning |
|---|---|
| `clock_err_ms` | the error of our clock at the start of the last round (positive: ours is ahead) |
| `clock_off_rounds` | rounds that were not stored because of it |

## What was run

**Tests (2026-12-09).** `tests/t_clock.nim` (8 cases), `advanceTo` in
`tests/t_core.nim`, a case in `tests/t_ready.nim` and one in
`tests/t_server.nim`, all passed through `tools/ci.py`:

- an HTTP date of the standard form read, anything else (the old forms, an
  impossible day) refused;
- the error is the resolution of the date when the clocks agree; a step of
  an hour forward and of a day back are seen; a pause of an hour is not an
  error;
- the limit works in both directions, and 0 means no check;
- a gap of five days is one flush, the spans that ended are sealed, and the
  data of before and after is read back;
- the state "wrong clock" beats every other, and `/readyz` shows its text.

**Home cluster (2026-12-09).** One replica, 45 s:

| What | Result |
|---|---|
| `clock_err_ms`, limit 60 s | 286 to 604 ms (the resolution of the date and the round trip); 0 rounds not stored; ready |
| `--max-clock-skew=0.1` (a limit below what is normal, to make the check trip) | the log said "ours differs from the cluster's by 0.9 s: not storing"; `clock_off_rounds` 3 after 29 s, `ready=false`, no sample stored after the first round |

A fractional limit works only for this test; use whole seconds, 5 or more.

**Not run:** a real step of the wall clock (changing the system time needs
root, which was not used; the error is tested as a value), a wrong clock at
boot, and a replica whose API server clock is wrong.
