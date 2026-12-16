#!/bin/sh
# Build the net8.0 assembly that the installers ship.
#
# Why a script: the project has three target frameworks, and only an SDK 10 or
# later can build net10.0 and net11.0. The host default SDK may be older. This
# script picks the SDK in /opt/dotnet when DOTNET_ROOT is not set, checks that
# the SDK in global.json is there, and builds with -f net8.0 so that only the
# assembly of the installers is written.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root/smartwire-drivers/smartwire-dotnet"
if [ -z "${DOTNET_ROOT:-}" ] && [ -x /opt/dotnet/dotnet ]; then
    DOTNET_ROOT=/opt/dotnet
    PATH="$DOTNET_ROOT:$PATH"
    export DOTNET_ROOT PATH
fi
want=$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' global.json)
if ! dotnet --list-sdks 2>/dev/null | grep -q "^$want "; then
    echo "error: .NET SDK $want (from smartwire-drivers/smartwire-dotnet/global.json) is not installed." >&2
    echo "Install it, for example: dotnet-install.sh --version $want --install-dir /opt/dotnet" >&2
    echo "The runtimes 8.0 and 10.0 are also needed to run the tests." >&2
    exit 1
fi
exec dotnet build -c Release -f net8.0 src/SmartAssociates.SmartWire/SmartAssociates.SmartWire.csproj
