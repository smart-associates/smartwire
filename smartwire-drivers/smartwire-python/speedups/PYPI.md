# smartwire-speedups

`smartwire-speedups` is an optional native accelerator for `smartwire`, the
Python DB-API 2.0 driver for IBM Netezza Performance Server (NPS) and IBM
PureData System for Analytics, from Smart Associates. It decodes the rows of
a result set in Rust. The result is the same as the pure-Python decoder, and
it is faster.

## Install

```
pip install smartwire smartwire-speedups
```

The wheel is abi3: one wheel for each platform works for Python 3.9 and
later. Wheels exist for Linux (x86_64 and aarch64, manylinux), macOS
(Intel and Apple silicon) and Windows (x86_64). On any other platform, pip
finds no wheel and builds the source package: this needs a Rust toolchain.
You can skip it. `smartwire` works without this package.

## The fallback rule

`smartwire` stays pure Python by default.

- `import smartwire` works when this package is not installed.
- When `smartwire_speedups` imports, `smartwire` uses it.
- `SMARTWIRE_NO_NATIVE=1` forces the pure-Python decoder.
- `smartwire.core.native_decoder_active()` tells which decoder runs.

The extension gives a row only when it is sure that the Python decoder gives
the same row. For an error, a rare type (INTERVAL, TIMETZ, MONEY), DEBUG
logging or `text_values=True`, the driver decodes the frame in Python. So
every error text and every rare value comes from one place.

## Links

- Source: https://github.com/smart-associates/smartwire
- Python driver guide: https://github.com/smart-associates/smartwire/blob/main/smartwire-drivers/smartwire-python/README.md

IBM, Netezza and PureData are trademarks or registered trademarks of International Business Machines Corporation. The names are used only to describe compatibility. Not affiliated with or endorsed by IBM.
