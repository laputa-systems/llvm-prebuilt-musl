#!/bin/sh
set -eu
repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
check() {
    path=$1
    dylib=$2
    dependency=$3
    printf '%s\n' "$path:" "    $dependency (compatibility version 1.0.0, current version 1.0.0)" |
        awk -v path="$path" -v dylib="$dylib" -f "$repo/scripts/check-darwin-dependencies.awk"
}
framework=/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation
check bin/dsymutil 0 "$framework"
check bin/clang 0 /usr/lib/libSystem.B.dylib
check bin/clang 0 /usr/lib/libc++.1.dylib
check lib/libLTO.dylib 1 /opt/llvm/lib/libLTO.dylib
for path in bin/clang bin/other lib/libLTO.dylib bin/nested/dsymutil; do
    if check "$path" 0 "$framework" >/dev/null; then
        echo "unexpected framework accepted for $path" >&2; exit 1
    fi
done
for dependency in /tmp/CoreFoundation /System/Library/Frameworks/CoreFoundation.framework/Versions/B/CoreFoundation /usr/local/lib/libunexpected.dylib; do
    if check bin/dsymutil 0 "$dependency" >/dev/null; then
        echo "unexpected dependency accepted: $dependency" >&2; exit 1
    fi
done
if printf '%s\n' 'lib/libLTO.dylib:' '    /opt/llvm/lib/libLTO.dylib (identity)' "    $framework (dependency)" |
    awk -v path=lib/libLTO.dylib -v dylib=1 -f "$repo/scripts/check-darwin-dependencies.awk" >/dev/null; then
    echo 'unexpected framework accepted for a shared library' >&2; exit 1
fi
printf '%s\n' 'Darwin dependency checks passed'
