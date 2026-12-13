# smartwire-speedups

An optional native accelerator for the `smartwire` Python driver. It decodes
the rows of a result set (`Res_read_dbos_tuple` in `smartwire/core.py`) in
Rust. The decoder follows the row decoder of `smartwire-drivers/smartwire-rust`.

The pure-Python wheel stays the default and the fallback.

- `import smartwire` works with no extension installed.
- When `smartwire_speedups` imports, the driver uses it.
- `SMARTWIRE_NO_NATIVE=1` forces the pure-Python decoder.
- `smartwire.core.native_decoder_active()` tells which one runs.

## How the two paths stay identical

The extension returns a row only when it is sure that the Python decoder gives
the same row. For an error (bad bytes for the encoding, a BC date, a malformed
record) and for a rare type (INTERVAL, TIMETZ, MONEY), it returns `None`, and
the driver decodes the same frame in Python. So every error text and every
rare value comes from one place. DEBUG logging and `text_values=True` also use
the Python path.

`test/native_decode_diff_test.py` runs generated frames of every type through
both paths and fails on any difference in value, type or error.

## Build (Linux, local)

    pip install maturin
    cd smartwire-drivers/smartwire-python/speedups
    maturin build --release        # one abi3 wheel: Python 3.9 and later
    pip install target/wheels/smartwire_speedups-*.whl

## Test

    SMARTWIRE_REQUIRE_NATIVE=1 python3 test/native_decode_diff_test.py
