# SmartWire packaging release checklist

Run through this in order before publishing ANY rpm/deb/msi/pkg artifact to a
customer. Every item exists because skipping it once already caused a real
problem (linked below). This file lives under `packaging/` — the same
ownership boundary as `build.py`/`publish.py`.

## 1. Version and build number

- [ ] If this release changes driver behaviour, bump `version` in
      `packaging/manifest.yaml` for the affected driver(s).
- [ ] If libnz changes, set `SMARTWIRE_VERSION` in
      `smartwire-drivers/smartwire-c/include/smartwire.h` to the libnz
      `version` of the manifest. `smartwire_libversion()` returns it, and
      callers check it before they use a new field (GH #1046). Set
      `SmartWire::VERSION` in `smartwire-drivers/smartwire-php/src/SmartWire.php`
      to the php `version`. The packaging gate
      `tests/test_c_header_version_1046.py` fails when they differ.
- [ ] Set `SMARTWIRE_BUILD_NUMBER` to something that has never been used
      before and will never repeat (CI run number, or `git rev-list --count
      HEAD`). **Never leave it unset for anything that leaves this machine**
      — unset defaults to `0`, which is correct only for local iteration.
      See GH #11 and `packaging/proof/transcripts/operational-audit.log`.
- [ ] Keep that number in **0..65535**. Windows Installer caps
      ProductVersion's build field there; WiX only warns (WIX1148) and still
      emits an `.msi` whose upgrade behaviour it documents as undefined — which
      silently restores the GH #11 no-op-over-install bug the build number
      exists to prevent. `release_build()` now refuses out-of-range values
      rather than letting an undefined installer ship. A date stamp
      (`date +%y%m%d` = 260730) is already over the cap, so do NOT use one;
      `git rev-list --count HEAD` and CI run numbers are fine until they
      approach 65535, at which point bump `version` in the manifest and let
      the counter restart against the new comparison base.

## 2. Build

- [ ] `python3 build.py --driver <d> --format <f>` for every (driver,
      format) pair you intend to ship. Use `--list` to see the full matrix,
      including which pairs are `UNSUPPORTED` (and why — that's a documented
      decision, not a gap to chase).
- [ ] rpm/deb/msi are buildable from this repo directly (msi needs a Windows
      host — see below). **`.pkg` needs a real Mac**; this project has none
      reachable as of this checklist's authoring — treat any `.pkg` release
      claim as unverified until someone runs it on real hardware.

## 3. Payload hash verification (MANDATORY — this is the GH #11 gate)

- [ ] Regenerate the build-output pins at EVERY installer rebuild (#92).
      CI has no untracked build output, so it compares each one with its
      pin in `packaging/native-outputs.json`. A missing or old pin fails CI.
      1. On the Linux build host, after build.py, run
         `python3 packaging/update_native_pins.py`. It writes the `linux`
         section (rpm, deb and the Linux-built msi payloads, which include
         `smartwire-sso-helper.exe`) and the
         `portable` section (the .NET assembly).
      2. On the Mac build host, after build.py, run
         `python3 packaging/update_native_pins.py` with the Linux result
         in place. It writes the `darwin` section.
      3. Update the `_note` in the JSON with the build number and the hosts
         (`--note "..."`).
      4. Commit `native-outputs.json` together with the installers.
      5. Run `python3 packaging/verify_installers.py` on a host without
         build outputs (or let CI run it). It must report 0 failures.

- [ ] `verify_artifact.py` is strict by default (#69): a check that the local
      tools cannot run fails. Do not pass `--allow-unverified` for a release.
      On the repository, run `python3 packaging/verify_installers.py --strict`
      on a build host that holds every build output: it must report
      0 failures and 0 unverified. The gate needs `rpm`, `python3-rpm`,
      `rpm2cpio`, `cpio`, `dpkg-deb` and `msitools`.

- [ ] `python3 verify_artifact.py --driver <d> --format <f> --artifact
      <path>` for every artifact from step 2. Every payload's SHA-256 inside
      the artifact MUST match the source file it was built from.
      **A stale installer is invisible without this check** — msiexec/rpm/
      dpkg all report "success" whether or not the payload you think you
      shipped is actually inside the file. Confirmed live: the committed
      `installers/windows-smartwire-jdbc-0.1.0.msi` in this repo FAILS this
      check right now (its jar predates the current source) — that is
      exactly the failure mode this step exists to catch before a customer
      hits it, not after.
- [ ] `.pkg` cannot be verified by this script (no reachable Mac). Run
      `pkgutil --expand-full <pkg> <dir>` by hand on a Mac and diff by hand
      before calling a `.pkg` release verified.

## 4. Upgrade path (only matters if a previous version is already out there)

- [ ] rpm: confirm the NEW `Release` (build number) is higher than whatever
      is already installed on any reference machine. `rpm -U` on an
      unchanged Name-Version-Release silently no-ops — see GH #11.
- [ ] deb: the Version is `<version>-<build number>` (the Debian revision is
      `SMARTWIRE_BUILD_NUMBER`). `dpkg -i` always overwrites, but `apt`
      upgrades only to a higher Version: confirm with
      `dpkg --compare-versions <new> gt <installed>`.
- [ ] msi: confirm `msi_version` (manifest major.minor + build number) is
      higher than the currently-installed ProductVersion. If testing an
      upgrade for real, **close DBeaver (or any Java process that has
      loaded the jar) first** — a locked target file defers the actual file
      replacement to the next reboot (`msiexec` still reports success /
      3010), which looks identical to a real upgrade from the Programs-and-
      Features version number alone. Verify with a POST-INSTALL hash check
      (step 3's tool works equally well against files already on disk), not
      just the registry version.

## 5. No internal identifiers

- [ ] `python3 -m pytest tests/test_no_internal_identifiers_in_repo.py -v`
      (also runs as part of the full suite and in CI). Catches the lab
      realm, appliance FQDN/address, and Kerberos test principal outside
      `installers/`. This is the SAME class of mistake as leaving a real
      hostname in a proof transcript — happened once during this very audit
      (a Windows base-station realm leaked into a transcript; caught by
      this exact test before it reached a commit).

## 6. Proof, not assertion

- [ ] Every claimed-supported platform needs a proof transcript under
      `packaging/proof/transcripts/`, not just "should work." A rendered-
      but-uncompiled `.wxs`/`.pkg` distribution XML (what you get on a
      non-Windows/non-Mac build host) is NOT proof it installs — it only
      proves the manifest renders.

## 7. Exactly one `packaging/` tree

- [ ] `find . -maxdepth 2 -iname packaging -type d` from the repo root
      should print exactly ONE path. Multiple parallel `packaging/` trees
      have been accidentally created before (five agents working on this
      programme in parallel) — a second tree silently forks the manifest
      and nobody notices which one CI or a release actually used.

## 8. `install/uninstall` reversibility

- [ ] rpm/deb: `rpm -e` / `dpkg -r`, then confirm every file listed in the
      manifest's payloads for that format is gone, AND that the Kerberos
      config it wrote (`/etc/krb5.conf` or the MIT Kerberos config) is
      **deliberately left behind** — removing it on uninstall risks
      breaking other software that came to depend on it since. This is an
      intentional asymmetry, not a bug.
- [ ] msi: `msiexec /x`, confirm the install directory and the registry
      Programs-and-Features entry are both gone. Confirmed live on a real
      Windows 11 host as of this checklist's authoring.
