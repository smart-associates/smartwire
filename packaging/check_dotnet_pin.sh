#!/bin/sh
# Build the .NET assembly of the installers and compare it with its portable
# pin in packaging/native-outputs.json.
#
# Why: the dotnet installers (rpm, deb, msi, pkg) hold this assembly, and
# verify_installers.py compares them with the pin. A build that does not give
# the pinned bytes (for example, a commit id in InformationalVersion, or an
# other SDK) makes every dotnet installer fail the gate on a build host. This
# check finds that in CI, before an installer rebuild. It needs a POSIX sh and
# python3. Run it from any directory.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
sh "$root/packaging/build_dotnet.sh"
rel=smartwire-drivers/smartwire-dotnet/src/SmartAssociates.SmartWire/bin/Release/net8.0/SmartAssociates.SmartWire.dll
want=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["portable"][sys.argv[2]])' \
    "$root/packaging/native-outputs.json" "$rel")
have=$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' \
    "$root/$rel")
if [ "$have" != "$want" ]; then
    echo "error: the built $rel has SHA-256 $have," >&2
    echo "but its portable pin in packaging/native-outputs.json is $want." >&2
    echo "The assembly build is not reproducible, or the pin is old. Find the cause, then" >&2
    echo "rebuild the dotnet installers and the pin (packaging/RELEASE_CHECKLIST.md)." >&2
    exit 1
fi
echo "OK: $rel matches its portable pin ($have)"
