<?php
/*
 * The PHP driver is an FFI binding: it must load smartwire from the SYSTEM
 * location the libnz package installs to, never from a binary vendored in
 * this repo. A vendored .so is Linux-only and would be shipped inside the
 * macOS .pkg and Windows .msi.
 *
 * This asserts the RESOLUTION BEHAVIOUR directly (via reflection, since
 * libraryPath() is intentionally private) rather than pattern-matching the
 * source text — a text-substring check can't tell a legitimate system path
 * like /usr/local/lib/libsmartwire.so from the old vendored
 * ../lib/libsmartwire.so reference, and would pass on either wording of the
 * same bug.
 */
require __DIR__ . '/../src/SmartWire.php';

use SmartAssociates\SmartWire\SmartWireException;

$fail = false;

function check(bool $ok, string $msg): void
{
    global $fail;
    if ($ok) {
        echo "ok $msg\n";
    } else {
        fwrite(STDERR, "FAIL: $msg\n");
        $fail = true;
    }
}

// 1. The vendored binary must not exist on disk — this is the one sound
//    assertion from the original test; a resolver can only be trusted to
//    reach for the system package if there's nothing local to fall back to.
check(
    !file_exists(__DIR__ . '/../lib/libsmartwire.so'),
    'vendored lib/libsmartwire.so is not present in the repo'
);

$method = new ReflectionMethod(\SmartAssociates\SmartWire\SmartWire::class, 'libraryPath');
$method->setAccessible(true);

// 2. SMARTWIRE_LIB must be honoured verbatim as the escape hatch for
//    non-standard prefixes (e.g. a local `make` build, or a customer install
//    outside /usr/local). Point it at a real temp file so file_exists() in
//    libraryPath() isn't even reached — the override must short-circuit the
//    candidate search entirely.
$tmp = tempnam(sys_get_temp_dir(), 'libsmartwire_test_');
putenv("SMARTWIRE_LIB=$tmp");
try {
    $resolved = $method->invoke(null);
    check($resolved === $tmp, "SMARTWIRE_LIB override is honoured verbatim (got [$resolved])");
} finally {
    putenv('SMARTWIRE_LIB');
    @unlink($tmp);
}

// 3. When nothing is found (no override, no candidate path exists — true in
//    this sandbox unless libsmartwire happens to be installed at a candidate
//    path), the thrown exception must name the package AND list all three
//    documented candidate paths, so an operator can act on it without
//    reading the driver source.
putenv('SMARTWIRE_LIB'); // ensure no stale override from a prior run
$anyCandidateExists = file_exists('/usr/local/lib/libsmartwire.so')
    || file_exists('/usr/local/lib/libsmartwire.dylib')
    || file_exists('C:\\Program Files\\Smart Associates\\Netezza\\bin\\smartwire.dll');
if ($anyCandidateExists) {
    // Can't force the "not found" path if libsmartwire is genuinely installed
    // on this box — skip rather than assert something we can't control.
    echo "skip: a candidate path exists on this host, cannot exercise the not-found message\n";
} else {
    try {
        $method->invoke(null);
        check(false, 'libraryPath() should throw when no candidate exists');
    } catch (SmartWireException $e) {
        $msg = $e->getMessage();
        check(str_contains($msg, 'smartassociates-libnz'), 'exception names the smartassociates-libnz package');
        check(str_contains($msg, '/usr/local/lib/libsmartwire.so'), 'exception lists the Linux candidate path');
        check(str_contains($msg, '/usr/local/lib/libsmartwire.dylib'), 'exception lists the macOS candidate path');
        check(
            str_contains($msg, 'Program Files\\Smart Associates\\Netezza\\bin\\smartwire.dll'),
            'exception lists the Windows candidate path'
        );
    }
}

exit($fail ? 1 : 0);
