# smartwire: rules for Claude Code

smartwire is the Smart Associates family of IBM Netezza (NPS) drivers: one directory per driver in `smartwire-drivers/`, plus packaging and installers. The team rules in `~/.claude/CLAUDE.md` also apply.

## Roles (orchestrator method)

We work with one coordinator session and background agents. The method is in the `smart-associates/smartstyle` repository, folder `claude-code/`. The agent definitions are in `.claude/agents/`.

- Only the coordinator merges, closes issues, builds installers and releases.
- One fixer agent per driver module at one time.
- Audit and finder results become GitHub issues first. A fix starts only after the owner approves it.
- Every issue gets `bug` or `enhancement`, one `module:*`, one `sev:*` and one `effort:*` label when it is created.
- Fixer PRs use `Refs #N`. The coordinator closes the issue after the merge and adds `needs-live-proof` when a live proof is owed.
- Ask the owner with the AskUserQuestion pop-up. Write owner actions in the untracked `OWNER-TODO.md`.

## Modules

`module:<name>` matches the directory `smartwire-drivers/smartwire-<name>` (python, python-async, go, rust, c, dotnet, ruby, perl, php, julia, elixir, r, jdbc, pyida, sqlalchemy, airbyte, singer, arrow, node). `module:packaging` is `packaging/` and the installers. `module:shared` is `.github/`, `smartwire-drivers/session-settings.json` and anything that more than one driver reads.

## Tests

- The offline test command of each driver is its step in `.github/workflows/ci.yml`. That file is the source of truth.
- JDBC: delete `target/` before `mvn -o package` (the clean plugin is not cached offline). The committed `dist/smartwirejdbc.jar` must pass `python3 packaging/check_jdbc_jar.py --jar smartwire-drivers/smartwire-jdbc/dist/smartwirejdbc.jar`.
- Python: the shipped wheels must match a rebuild from `driver-src` (CI step "shipped wheels must match").
- A change of a committed driver binary needs an installer rebuild on Linux, Windows and macOS before it can reach `main` (`verify_installers.py`). The coordinator bundles such changes into one release.
- A feature is done only after a live run on BOTH appliances.

## The lab

- NPS 7.2 and NPS 11.2: the host names are `NPS72_HOST` and `NPS112_HOST` in the local file `/root/.smf-trial-hosts` (mode 0600, never tracked). Port 5480. Test database: the value of `NPS_TEST_DB` in the same file. Never write a lab host name, address, realm or principal in a tracked file, an issue or a PR: the packaging gate `test_no_internal_identifiers_in_repo.py` fails, and the names are internal. In tests, read them from `SMARTWIRE_TEST_HOSTS`.
- Kerberos: user `adam`, ticket cache `FILE:/tmp/krb5cc_smartwire`. Run Kerberos tools with `env -u LD_LIBRARY_PATH`.
- Password login: user `NPS_SWPW_USER`, password `NPS_SWPW_PASS` in `/root/.smf-trial-hosts` (mode 0600). Never print, log or commit it.
- Create test objects only in the `NPS_TEST_DB` database, named after the issue, and drop them at the end. Never scan a large system table.

## Risk classes (opus fixer and reviewer)

Authentication (Kerberos, GSS, passwords), TLS and certificates, SQL built from bound values (client-side literal interpolation), transaction and commit semantics, external-table file access, cancel and timeout concurrency, committed binaries, installers and release tooling.

## Never

- Never commit credentials, `.env` files or keys.
- Never push to `main` directly or bypass the CI gate.
- Never merge a Dependabot PR whose PR Checks failed.
- Never let a failure read as success: a failed read is an error, never an empty result or a zero.

## Style

Write replies, issues, PRs, commit messages and comments in ASD-STE100 (see the team rules). Commit author is the human owner; add no AI co-author trailer.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
