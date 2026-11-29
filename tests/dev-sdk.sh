#!/bin/sh
set -eu
unset CDPATH

repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$repo"
mkdir -p .work/tmp
scratch=$(mktemp -d "$repo/.work/tmp/dev-sdk.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

required=$(sh scripts/check-dev-sdk.sh --list)
prefix=$scratch/prefix
for rel in $required; do
    mkdir -p "$prefix/$(dirname -- "$rel")"
    : > "$prefix/$rel"
done
sh scripts/check-dev-sdk.sh "$prefix"

for rel in $required; do
    rm "$prefix/$rel"
    if message=$(sh scripts/check-dev-sdk.sh "$prefix" 2>&1); then
        printf 'check-dev-sdk accepted a prefix missing %s\n' "$rel" >&2
        exit 1
    fi
    case "$message" in
        *"dev SDK is missing $rel"*) ;;
        *) printf '%s\n' "$message" >&2; exit 1 ;;
    esac
    : > "$prefix/$rel"
done

cache=$scratch/CMakeCache.txt
sh scripts/check-dev-sdk.sh --list-abi > "$cache"
printf '%s\n' 'CMAKE_EXE_LINKER_FLAGS:STRING=-Wl,--whole-archive /work/mimalloc.a -Wl,--no-whole-archive' >> "$cache"
sh scripts/check-dev-sdk.sh "$prefix" "$cache"

sed 's/^LLVM_ENABLE_RTTI:BOOL=OFF/LLVM_ENABLE_RTTI:BOOL=ON/' "$cache" > "$scratch/bad-rtti.txt"
if message=$(sh scripts/check-dev-sdk.sh "$prefix" "$scratch/bad-rtti.txt" 2>&1); then
    printf 'check-dev-sdk accepted an ABI cache with RTTI enabled\n' >&2
    exit 1
fi
case "$message" in
    *'LLVM_ENABLE_RTTI:BOOL is ON, expected OFF'*) ;;
    *) printf '%s\n' "$message" >&2; exit 1 ;;
esac

sed 's/^LLVM_ENABLE_LIBCXX:BOOL=ON/LLVM_ENABLE_LIBCXX:BOOL=OFF/' "$cache" > "$scratch/bad-libcxx.txt"
if message=$(sh scripts/check-dev-sdk.sh "$prefix" "$scratch/bad-libcxx.txt" 2>&1); then
    printf 'check-dev-sdk accepted an ABI cache without libc++ enabled\n' >&2
    exit 1
fi
case "$message" in
    *'LLVM_ENABLE_LIBCXX:BOOL is OFF, expected ON'*) ;;
    *) printf '%s\n' "$message" >&2; exit 1 ;;
esac

sed 's| /work/mimalloc[.]a||' "$cache" > "$scratch/no-mimalloc.txt"
if message=$(sh scripts/check-dev-sdk.sh "$prefix" "$scratch/no-mimalloc.txt" 2>&1); then
    printf 'check-dev-sdk accepted linker flags without mimalloc\n' >&2
    exit 1
fi
case "$message" in
    *'linker flags omit the mimalloc allocator'*) ;;
    *) printf '%s\n' "$message" >&2; exit 1 ;;
esac

# The compile/link fixture must name both interfaces it claims to exercise.
grep -qF 'clang/Frontend/ASTUnit.h' tests/sdk/clang-lld-api.cpp
grep -qF 'lld/Common/Driver.h' tests/sdk/clang-lld-api.cpp
grep -qF 'lld::lldMain' tests/sdk/clang-lld-api.cpp

echo 'dev SDK shape checks passed'
