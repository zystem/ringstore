# Roadmap

Kind: explanation. What the project intends to do, and not to do, in the
year to 2027-12 (written 2026-12-11; dates are targets, not promises).

## To do

1. **Done 2026-12-11: the first release `0.1.0`, and `0.1.1` the same day**, with the image and the chart
   in ghcr.io, signed keyless, with an SBOM, a VEX document and provenance
   ([releasing.md](releasing.md), [verifying-releases.md](verifying-releases.md)).
2. **Verification of the code**: done on 2026-12-11: strict warnings and
   style as errors, fuzz tests, a sanitizer run and a measured statement
   coverage of 83.7% in CI ([security.md](security.md)). Still to do: a fuzz
   test of the HTTP request reader and coverage-guided fuzzing; a static
   analyser for `rstls.c` or for the Nim code, if one is found that has a low
   noise; more tests for the scrape loop of `src/ringstore.nim` (13% covered).
   Target: 2027-03.
3. **Documents**: a troubleshooting page, an FAQ, a production checklist
   (rotation of certificates, volumes, upgrades). Target: 2027-02.
4. **A terminal UI** for reading the data (another session of the owner
   works on it).
5. **Done 2026-12-11: a reproducible build check** (`tools/repro_check.py`):
   the static binary built twice gives the same bytes.
6. **An organisation** with two owners for the repository, to remove the
   single owner ([GOVERNANCE.md](../GOVERNANCE.md)). Target: 2027-06.

## Not to do

- Other metrics than CPU and memory of nodes and containers; a query
  language; alerts; dashboards. Use a metrics system for them.
- A leader, a consensus protocol or a database. Replicas are equal and fill
  each other's gaps ([repair.md](repair.md)).
- Support for IPv6 or for a cluster without the kubelet's resource endpoint.
- A long-term support line of releases.
