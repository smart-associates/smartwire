# smartwire-pyida - Smart Associates fork of IBM nzpyida

A fork of **[IBM/nzpyida](https://github.com/IBM/nzpyida)**, the Python
interface to IBM Netezza in-database analytics (INZA) and to Analytic
Executables (custom Python code that runs inside the database).

## Why this fork exists

- Upstream requires the IBM `nzpy` driver. This fork uses `smartwire-python`,
  the Smart Associates build of that driver, through the same interface.
- Upstream has had no commit since 2023-11-10.

## State

| Item | State |
|---|---|
| Fork point | IBM/nzpyida commit `3d889d0` (2023-11-10, version 1.2) |
| Source | `driver-src/` |
| Driver | `smartwire-python`, imported as `import smartwire as nzpy` |
| Sample data | `nzpyida/ae/datasets/` (15 MB of CSV files) is not in this fork |
| Release | none yet: no wheel, no version of our own |

## Server requirements for Analytic Executables

The functions `NZFunApply`, `NZFunTApply`, `NZFunGroupedApply` and `NZInstall`
call server functions in a database named `nzpyida`: `py_udtf_any`,
`py_udtf_host` and `py_udtf_install`. Check that they exist before you use
this part of the package. The INZA model wrappers do not need them.

## Licence

BSD 3-clause, copyright IBM Corp. See `driver-src/LICENSE.txt` and the
repository `NOTICE` file.
