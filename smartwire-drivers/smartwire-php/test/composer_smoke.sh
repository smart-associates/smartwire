#!/usr/bin/env bash
# Install the PHP driver with Composer from the split history of the mirror,
# as a Composer user gets it from Packagist, and use it from a folder outside
# the repository. No network: packagist.org is switched off.
#
#   bash smartwire-drivers/smartwire-php/test/composer_smoke.sh BUNDLE VERSION LIB
#
# BUNDLE: a git bundle with the branch php-mirror (the output of
#   "git subtree split --prefix=smartwire-drivers/smartwire-php").
# VERSION: X.Y.Z. The script tags the split commit vX.Y.Z in a scratch clone,
#   because Composer reads the version from the tag (as Packagist does).
# LIB: the path of a built libsmartwire.
#
# The check fails when composer.json of the split fails "composer validate
# --strict", when Composer cannot install the tag, when vendor/autoload.php
# cannot load a class of the driver as the first use (a PSR-4 map finds only
# the class SmartWire), when a class loads from the repository in place of
# vendor/, when the version differs, or when a connect to a closed port does
# not throw SmartWireException. packagist-publish.yml runs it.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 BUNDLE VERSION LIB" >&2
  exit 2
fi
bundle=$(realpath "$1")
version=$2
lib=$(realpath "$3")
case "$version" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "FAIL: the version $version is not X.Y.Z" >&2; exit 1 ;;
esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# An empty repository verifies the bundle: it must hold the whole history,
# with no prerequisite commit.
git init -q "$work/verify"
git -C "$work/verify" bundle verify -q "$bundle"
git clone -q --branch php-mirror "$bundle" "$work/mirror"
git -C "$work/mirror" tag "v$version"

# The dist archive: the files that a "composer install --prefer-dist" user
# gets from GitHub.
mkdir "$work/dist"
git -C "$work/mirror" archive "v$version" | tar -x -C "$work/dist"
export COMPOSER_HOME="$work/composer-home" COMPOSER_NO_INTERACTION=1 COMPOSER_ALLOW_SUPERUSER=1
COMPOSER_ROOT_VERSION="$version" composer validate --strict --working-dir="$work/dist"

mkdir "$work/app"
cat > "$work/app/composer.json" <<EOF
{
  "repositories": [{"packagist.org": false}, {"type": "vcs", "url": "$work/mirror"}],
  "require": {"smart-associates/smartwire": "$version"}
}
EOF
composer install --no-progress --working-dir="$work/app"

cd "$work/app"
# One PHP process for each class: each class must load through
# vendor/autoload.php as the first use.
for class in SmartWire SmartWireCatalog SmartWireException SmartWirePDO; do
  # shellcheck disable=SC2016 # PHP code: the shell must not expand it
  php -d ffi.enable=1 -r '
    [$version, $vendor, $class] = array_slice($argv, 1);
    require "vendor/autoload.php";
    if (!class_exists(\PDO::class) && $class === "SmartWirePDO") { echo "no ext-pdo: skip SmartWirePDO\n"; exit(0); }
    $name = "SmartAssociates\\SmartWire\\" . $class;
    if (!class_exists($name) && !interface_exists($name)) { fwrite(STDERR, "FAIL: autoload does not find $name\n"); exit(1); }
    $file = (new ReflectionClass($name))->getFileName();
    if (strpos($file, $vendor . "/smart-associates/smartwire/src/") !== 0) { fwrite(STDERR, "FAIL: $name loaded from $file\n"); exit(1); }
    $got = \Composer\InstalledVersions::getVersion("smart-associates/smartwire");
    if ($got !== $version . ".0") { fwrite(STDERR, "FAIL: Composer installed $got, not $version\n"); exit(1); }
    if (\SmartAssociates\SmartWire\SmartWire::VERSION !== $version) { fwrite(STDERR, "FAIL: SmartWire::VERSION differs\n"); exit(1); }
    echo "OK: $name from $file\n";
  ' "$version" "$(realpath vendor)" "$class"
done

# A connect to a closed local port through the library must throw.
# shellcheck disable=SC2016 # PHP code: the shell must not expand it
SMARTWIRE_LIB="$lib" php -d ffi.enable=1 -r '
  require "vendor/autoload.php";
  $s = stream_socket_server("tcp://127.0.0.1:0");
  $port = (int) substr(strrchr(stream_socket_get_name($s, false), ":"), 1);
  fclose($s);
  try {
    \SmartAssociates\SmartWire\SmartWire::connect("127.0.0.1", "X", "U", "P", $port);
  } catch (\SmartAssociates\SmartWire\SmartWireException $e) {
    echo "OK: connect to a closed port: ", $e->getMessage(), "\n";
    echo "OK: libsmartwire ", \SmartAssociates\SmartWire\SmartWire::libraryVersion(), "\n";
    exit(0);
  }
  fwrite(STDERR, "FAIL: connect to a closed port did not throw\n");
  exit(1);
'
echo "OK: smart-associates/smartwire $version installs with Composer and loads through vendor/autoload.php"
