# Roadmap

Kind: explanation. What the project intends to do, and not to do, in the
year to 2027-12 (written 2026-12-11; dates are targets, not promises).

## To do

1. **A first release `0.1.0`**, with the image and the chart in ghcr.io,
   signed keyless, with an SBOM, a VEX document and provenance
   ([releasing.md](releasing.md), [verifying-releases.md](verifying-releases.md)):
   written, not run yet. Target: 2027-01.
2. **Verification of the code**: a measured statement coverage of at least
   80%; fuzz tests of the HTTP and the text parsers; runs under the
   AddressSanitizer and the LeakSanitizer in CI; a static analyser for the
   generated C or the Nim code, if one is found that has a low noise.
   Target: 2027-03. Until then [security.md](security.md) says they are not
   done.
3. **Documents**: a troubleshooting page, an FAQ, a production checklist
   (rotation of certificates, volumes, upgrades). Target: 2027-02.
4. **A terminal UI** for reading the data (another session of the owner
   works on it).
5. **A reproducible build check**: the static binary built twice gives the
   same bytes; a test for it. Target: 2027-03.
6. **An organisation** with two owners for the repository, to remove the
   single owner ([GOVERNANCE.md](../GOVERNANCE.md)). Target: 2027-06.

## Not to do

- Other metrics than CPU and memory of nodes and containers; a query
  language; alerts; dashboards. Use a metrics system for them.
- A leader, a consensus protocol or a database. Replicas are equal and fill
  each other's gaps ([repair.md](repair.md)).
- Support for IPv6 or for a cluster without the kubelet's resource endpoint.
- A long-term support line of releases.
