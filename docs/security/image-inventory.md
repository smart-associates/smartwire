# Container image inventory

Step 1 of #16, against the shared design in smart-associates-infra#149.

| Image | Dockerfile | Base | Where it runs | Who builds it |
|---|---|---|---|---|
| smartwire-airbyte | `smartwire-drivers/smartwire-airbyte/Dockerfile` | `python:3.11-slim`, pinned by digest | In the customer's Airbyte deployment, as a custom connector | The customer, from this repository. We publish no image yet. |

No other file in this repository builds or runs a container image (checked on
2026-11-03: no other `Dockerfile`, `Containerfile` or compose file).

## What protects the image

- **Base pinned by digest.** Dependabot (`docker` ecosystem in
  `.github/dependabot.yml`) opens a pull request for each new digest.
- **No packaging tools.** The connector needs only the Python standard
  library. The image removes `pip`, `setuptools` and `wheel`. On 2026-11-03 the
  base image had two fixable High CVEs inside `setuptools/_vendor`
  (`jaraco.context` 5.3.0, `wheel` 0.45.1); the removal cleared them.
- **Weekly sweep.** The `image` job of `.github/workflows/cve-sweep.yml`
  builds the image, scans it with Grype (fail on a fixable High or Critical
  CVE), checks that the scan catalogued the Python binary, and runs a smoke
  test with no network (`spec`, no `pip`, both packages import). It also runs
  on each pull request that changes the image.

## Not done yet (waits for the shared design)

- Publishing, signing and an SBOM for each release: smart-associates-infra#149
  has the decision on signing open.
- Patching customer copies: the customer builds the image, so a fixed base
  reaches them only when they rebuild. The update agent of #149 decides this.

## Known findings below the gate

The Python 3.11 binary has Medium and lower findings whose fixes exist only in
newer Python minor lines. A move to a newer Python is a separate decision.
