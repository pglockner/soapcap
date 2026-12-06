#!/usr/bin/env bash
# Checks that the de-identify helper's package list installs and works on an
# Apple silicon Mac: installs it into a throwaway environment the way
# tools/deidentify/install.sh does (uv, Python 3.12, --require-hashes), then
# fails unless `uv pip check` is clean and `import mlx.core` works. Packages
# only: no model download, no transcript. Catches a list resolved on another
# platform, which drops mlx-metal, which mlx needs on macOS. Run by CI when
# tools/deidentify/ changes; downloads several hundred MB.
#
#   test/deidentify-packages.sh                  tools/deidentify/requirements.txt
#   test/deidentify-packages.sh REQUIREMENTS     another list
set -u

here=$(cd "$(dirname "$0")/.." && pwd)
reqs="${1:-$here/tools/deidentify/requirements.txt}"

die() { echo "deidentify-packages: $*" >&2; exit 1; }

# Elsewhere the macOS-only packages are skipped, so a broken list would pass.
[ "$(uname -s)/$(uname -m)" = Darwin/arm64 ] || die "needs an Apple silicon Mac"
command -v uv >/dev/null 2>&1 || die "needs uv (brew install uv)"
[ -f "$reqs" ] || die "no such file: $reqs"

tmp=$(mktemp -d) || die "couldn't make a temporary folder"
trap 'rm -rf "$tmp"' EXIT
py="$tmp/venv/bin/python"

echo "== installing $reqs"
uv venv --quiet --python 3.12 "$tmp/venv" || die "couldn't create the Python environment"
uv pip sync --quiet --python "$py" --require-hashes "$reqs" || die "package install failed"

echo "== uv pip check"
uv pip check --python "$py" || die "installed packages are missing requirements"

echo "== import mlx.core"
"$py" -c 'import mlx.core as mx; print("mlx", mx.__version__, "metal:", mx.metal.is_available())' \
  || die "mlx doesn't load"

echo "ok: the de-identify packages install and load on this Mac"
