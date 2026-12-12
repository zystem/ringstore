# Ringstore audit for resource recommendations

Kind: explanation (a dated review). **Status on 2026-12-11:** finding 1 is fixed on `main` (`series?level=&from=&to=`, after 0.1.1, [read-api.md](read-api.md)); findings 2 to 4 are planned ([roadmap.md](roadmap.md)) and not done.

Reviewed on 2026-12-11 against working tree HEAD `1c2bded`. The review follows resource samples from kubelet ingestion through compaction, retention and the read API. It covers historical data correctness for kubik. Deployment security, failover under load and production resource consumption were outside this review.

## Existing capability

Coarse windows already store last, minimum, maximum and average. Compaction propagates the minimum of minima and maximum of maxima. A client with a known series key can request a retained working-set peak with `level=1&agg=max`. The timestamp identifies the bucket. The default configuration retains roughly seven days of raw data and thirty days of coarse data. Adding another pair of memory extrema would duplicate existing storage. See [compaction and default levels](../src/ringstore/store.nim), [read API](read-api.md) and [the existing aggregate tests](../tests/t_core.nim).

## Findings in priority order

1. **High — coarse-only series disappear from discovery.** In [serveSeries](../src/ringstore/server.nim), the HTTP listing always calls `seriesKeys(dir, 0)`. After the raw files for a terminated pod expire, a client enumerating keys cannot discover its remaining coarse samples through this endpoint. The underlying [seriesKeys](../src/ringstore/store.nim) already accepts a level and time bounds. Expose those arguments with backward-compatible defaults. Acceptance check: expire the raw history for a deleted pod, list the coarse interval and retrieve its old peak by the returned key.
2. **High for CPU sizing — counter extrema describe cumulative CPU seconds.** The [ingestion path](../src/ringstore.nim) stores kubelet CPU counters and the generic compactor aggregates their values. A maximum counter value cannot answer a question about peak cores. Recent raw observations permit rate calculation. After raw expiry, rates between coarse last values hide short bursts. If historical CPU peaks are required, compute rates before compaction across valid intervals of one container instance. Keep gaps and resets visible. If historical p95 is required, define its sampling interval and retain a suitable distribution.
3. **Medium — sparse windows lose their weight at a second compaction.** The [aggregation loop](../src/ringstore/store.nim) records the mean but discards its contributing count. At a third storage level, averaging two occupied child buckets weights them equally. For child values [0] and [9, 9, 9], it returns 4.5 where the raw-sample mean is 6.75. The default two-level configuration avoids this second averaging step. Preserve counts or sums and counts if the intended quantity is a raw-sample mean. Test with unequal occupancy and an empty bucket.
4. **Medium — timestamps and coverage limit what a peak proves.** Disk history uses the scrape round's slot even when kubelet supplies an older sample timestamp. Successive slots can repeat one observation. Coarse blocks preserve neither the original peak time nor the number of distinct source observations. For confidence calculations, specify whether coverage counts occupied scrape slots or fresh observations. For OOM correlation, record event time and the effective limit separately. Test a repeated kubelet timestamp and a gap spanning the peak.

## Retention and aggregation policy

Keep the general defaults of seven days at 10-second resolution and thirty days at 30-second resolution. Both horizons run from the present and expiry operates on whole segments. The existing coarse maximum preserves the largest observed working set across complete buckets. Keep the codec's numeric precision and round values for display. A coarser timestamp already limits how precisely a peak can be correlated with an OOM.

For installations promising a 14-day CPU p95 from 10-second rates, set `--raw-retention=1209600` (seconds) and keep the coarse horizon at thirty days. Retaining raw intervals allows clients to calculate rates across valid adjacent samples. Extrema of cumulative CPU seconds cannot reconstruct the rate distribution. Keep OOM events, the effective limit and floor changes beyond the 30-day decision window so a later review can explain the active floor.

For workloads with monthly runs, benchmark an additional 90-day tier with five-minute buckets. Carry observed memory maxima and sample counts so means can be weighted through successive compactions. Compare disk usage and the resulting CPU and memory recommendations on the same workload before adopting this tier. It is an experiment. The [published measurements](measurements/2026-12-08-prototype.md) did not cover a full week at the default scrape and aggregation steps.

## Verification

Recompiled and ran the core, lanes and read API suites with local dependencies. JUnit recorded 44 cases and zero failures or errors. The read API suite required a local listener. The sparse three-level and retention scenarios above are proposed regression cases derived from code inspection. No production cluster or storage benchmark was used.
