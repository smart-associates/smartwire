# Contributing to smartwire

Thank you for your help. Read [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md) first. Report a security problem as [`SECURITY.md`](SECURITY.md) says, not in a public issue.

## Layout

Each driver has its own folder in [`smartwire-drivers/`](smartwire-drivers/), named `smartwire-<name>`. Packaging and the installers are in `packaging/`.

## Run the offline tests

The offline tests need no appliance. The step of each driver in [`.github/workflows/ci.yml`](.github/workflows/ci.yml) is the source of truth for its test command. To run the tests of one driver:

1. Find the job of the driver in `ci.yml`, for example `python`, `go` or `jdbc`.
2. Install the toolchain that the job installs.
3. Run the commands of the test steps from the folder of the driver.

For JDBC, delete `target/` before `mvn -o package`. For the packaging gates, run `python3 -m pytest packaging/tests -q -p no:cacheprovider`.

## Make a change

1. Fork the repository and branch from `main`.
2. Write the test first. The test must fail without your change.
3. Change one driver in one pull request. A change that more than one driver reads (`.github/`, `smartwire-drivers/session-settings.json`) gets its own pull request.
4. Run the offline tests of that driver and the packaging gates.
5. Fill in the pull request template.

## Rules

- Write docs, commit messages, issues and pull requests in ASD-STE100 Simplified Technical English: short active sentences, one term for one thing.
- Never commit credentials, `.env` files, keys, or host names and addresses of a private network.
- Never name other Netezza driver projects or their authors in tracked text.
- Do not edit a committed binary (wheel, jar, installer) by hand. The maintainers rebuild them.

## Live tests

A feature is done only after a live run on NPS 7.2 and NPS 11.x. The maintainers run the live tests on their lab appliances. Say in the pull request when your change needs a live proof.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
