# shellcheck shell=sh
# macOS ships shasum, not GNU sha256sum; both print "<digest>  <path>".
if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$@"; }
else
    sha256() { shasum -a 256 "$@"; }
fi
