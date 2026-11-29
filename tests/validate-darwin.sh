#!/bin/sh
set -eu
unset CDPATH
repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
script_dir=$repo/scripts
. "$script_dir/lock.sh"
: "${STATE_DIR:?}" "${WORK_DIR:?}"
version=$(lock_field llvm-project version)
name=llvm-$version-aarch64-apple-darwin
mkdir -p "$WORK_DIR/tmp"
scratch=$(mktemp -d "$WORK_DIR/tmp/darwin validation.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
tar -xf "$STATE_DIR/dist/$name.tar.xz" -C "$scratch"
tar -xf "$STATE_DIR/dist/$name-dev.tar.xz" -C "$scratch"
prefix=$scratch/$name
sdk=$(xcrun --show-sdk-path)
export MACOSX_DEPLOYMENT_TARGET=13.0
sh "$repo/scripts/check-dev-sdk.sh" "$prefix"
sh "$repo/tests/dev-sdk.sh"
for tool in clang ld64.lld llvm-config; do
    file "$prefix/bin/$tool" | tee "$scratch/file-$tool"
    grep -q 'Mach-O 64-bit executable arm64' "$scratch/file-$tool"
    otool -L "$prefix/bin/$tool" | tee "$scratch/otool-$tool"
    awk 'NR > 1 && $1 != "/usr/lib/libSystem.B.dylib" && $1 != "/usr/lib/libc++.1.dylib" { exit 1 }' "$scratch/otool-$tool"
done
find "$prefix" -type f | while IFS= read -r path; do
    case $(file -b "$path") in
        *Mach-O*)
            if strings "$path" | grep -F "$WORK_DIR" >/dev/null; then
                echo "build path in $path" >&2; exit 1
            fi
            otool -L "$path" | awk -v path="$path" 'NR > 1 && $1 != "/usr/lib/libSystem.B.dylib" && $1 != "/usr/lib/libc++.1.dylib" && $1 != path && $1 !~ /^@rpath\// { print; exit 1 }'
            ;;
    esac
done
if find "$prefix" \( -name '*linux*cfg' -o -name '*musl*' -o -name 'crt1.o' \) | grep .; then
    echo 'Linux runtime files in Darwin package' >&2; exit 1
fi
printf '%s\n' '#include <stdio.h>' 'int main(void) { return puts("darwin C") < 0; }' > "$scratch/main.c"
printf '%s\n' '#include <iostream>' 'int main() { std::cout << "darwin C++\\n"; }' > "$scratch/main.cpp"
"$prefix/bin/clang" -isysroot "$sdk" "$scratch/main.c" -o "$scratch/c"
"$prefix/bin/clang++" -isysroot "$sdk" "$scratch/main.cpp" -o "$scratch/cxx"
"$scratch/c"
"$scratch/cxx"
[ "$("$prefix/bin/llvm-config" --targets-built)" = 'X86 AArch64 BPF WebAssembly' ]
[ "$("$prefix/bin/llvm-config" --prefix)" = "$prefix" ]
# shellcheck disable=SC2046
"$prefix/bin/clang++" -isysroot "$sdk" -I"$prefix/include" -L"$prefix/lib" -std=c++17 -fno-exceptions -fno-rtti \
    "$repo/tests/sdk/llvm-api.cpp" $("$prefix/bin/llvm-config" --libs core support --link-static) \
    $("$prefix/bin/llvm-config" --system-libs --link-static) -o "$scratch/llvm-client"
"$scratch/llvm-client" > "$scratch/llvm-client.out"
grep -q 'ret i32 42' "$scratch/llvm-client.out"
set --
for archive in "$prefix"/lib/libclang*.a "$prefix"/lib/liblld*.a; do
    set -- "$@" "-Wl,-force_load,$archive"
done
# shellcheck disable=SC2046
"$prefix/bin/clang++" -isysroot "$sdk" -I"$prefix/include" -L"$prefix/lib" -std=c++17 -fno-exceptions -fno-rtti \
    "$repo/tests/sdk/clang-lld-api.cpp" "$@" $("$prefix/bin/llvm-config" --libs --link-static) \
    $("$prefix/bin/llvm-config" --system-libs --link-static) -o "$scratch/sdk-client"
[ "$("$scratch/sdk-client")" = 'clang and lld C++ interfaces available' ]
echo 'Darwin compiler and dev SDK validation passed'
