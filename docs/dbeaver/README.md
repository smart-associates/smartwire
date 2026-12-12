# DBeaver driver entry: draft files (Issue #222)

These files are drafts for owner review. Nothing here goes to DBeaver yet.

| File | Content |
|---|---|
| `issue-draft.md` | Text for the DBeaver feature request |
| `plugin.xml.fragment` | `dataSourceType` and driver entry with `maven:/biz.smart-associates:smartwire-jdbc:RELEASE`, checked against DBeaver 26.3.0 |

## Icons

The icons are in `icons/`. They are made from the Smart Associates mark
(`smart-associates-brand/assets/mark/mark.svg` in the team-skills
repository). The lines of the mark are thicker in the small sizes, so the
mark stays readable at 16x16:

- `smartwire_icon.png`, 16x16
- `smartwire_icon@2x.png`, 32x32 (the HiDPI variant of the 16x16 icon)
- `smartwire_icon_big.png`, 64x64

Do not use the IBM or Netezza logo. Put the files in the DBeaver plugin
`icons/` folder. Check the exact names and sizes against the icons of the
neighbouring drivers in that plugin.

## How to submit (only after the first Central release)

1. Check that `https://repo1.maven.org/maven2/biz/smart-associates/smartwire-jdbc/` lists the release.
2. Open a DBeaver issue with the text of `issue-draft.md`. Note its number, `<N>`.
3. Fork `dbeaver/dbeaver`. Create a branch.
4. Apply the fragment to the plugin.xml of the target plugin. Add the icons.
5. Start each commit message with `#<N>`, for example `#<N> Add SmartWire Netezza driver`.
6. Put the Apache-2.0 header on each new source file. Keep the existing header on edited files.
7. Read CONTRIBUTING.md of DBeaver. State the AI use in the pull request, as that file requires.
8. Test in a DBeaver build: the driver must download from Central and connect to a lab appliance.
9. Open the pull request, and link the issue.

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
