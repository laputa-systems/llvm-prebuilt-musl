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
    file -L "$prefix/bin/$tool" > "$scratch/file-$tool"
    cat "$scratch/file-$tool"
    grep -q 'Mach-O 64-bit executable arm64' "$scratch/file-$tool"
    otool -L "$prefix/bin/$tool" > "$scratch/otool-$tool"
    cat "$scratch/otool-$tool"
    awk 'NR > 1 && $1 != "/usr/lib/libSystem.B.dylib" && $1 != "/usr/lib/libc++.1.dylib" { exit 1 }' "$scratch/otool-$tool"
done
find "$prefix" -type f > "$scratch/files"
while IFS= read -r path; do
    if grep -a -l -F -e "$repo" -e "$STATE_DIR" "$path" > "$scratch/path-match"; then
        echo "checkout or build state path in $path" >&2; exit 1
    else
        result=$?
        [ "$result" -eq 1 ] || exit "$result"
    fi
    case $(file -b "$path") in
        *Mach-O*)
            strings "$path" > "$scratch/strings"
            if grep -F "$WORK_DIR" "$scratch/strings" >/dev/null; then
                echo "build path in $path" >&2; exit 1
            fi
            kind=$(file -b "$path")
            case $kind in *dynamically\ linked\ shared\ library*) dylib=1 ;; *) dylib=0 ;; esac
            otool -L "$path" > "$scratch/deps"
            awk -v dylib="$dylib" 'NR > 1 && !(NR == 2 && dylib) && $1 != "/usr/lib/libSystem.B.dylib" && $1 != "/usr/lib/libc++.1.dylib" { print; exit 1 }' "$scratch/deps"
            ;;
        *archive*)
            strings "$path" > "$scratch/strings"
            if grep -F "$WORK_DIR" "$scratch/strings" >/dev/null; then
                echo "build path in $path" >&2; exit 1
            fi
            ;;
    esac
done < "$scratch/files"
version_output=$("$prefix/bin/clang" --version)
installed_line="InstalledDir: $prefix/bin"
case $version_output in
    *"
$installed_line") version_metadata=${version_output%"
$installed_line"} ;;
    *) echo 'clang version has an unexpected installed directory' >&2; exit 1 ;;
esac
case $version_metadata in
    *"$repo"*|*https://*|*http://*) echo 'clang version contains a checkout path or repository URL' >&2; exit 1 ;;
esac
find "$prefix" \( -name '*linux*cfg' -o -name '*musl*' -o -name 'crt1.o' \) > "$scratch/linux-files"
if [ -s "$scratch/linux-files" ]; then
    cat "$scratch/linux-files" >&2
    echo 'Linux runtime files in Darwin package' >&2; exit 1
fi
printf '%s\n' '#include <stdio.h>' 'int main(void) { return puts("darwin C") < 0; }' > "$scratch/main.c"
printf '%s\n' '#include <iostream>' 'int main() { std::cout << "darwin C++\\n"; }' > "$scratch/main.cpp"
"$prefix/bin/clang" -isysroot "$sdk" "$scratch/main.c" -o "$scratch/c"
"$prefix/bin/clang++" -isysroot "$sdk" "$scratch/main.cpp" -o "$scratch/cxx"
"$scratch/c"
"$scratch/cxx"
"$prefix/bin/clang" -isysroot "$sdk" -g -c "$scratch/main.c" -o "$scratch/debug.o"
"$prefix/bin/clang" -isysroot "$sdk" "$scratch/debug.o" -o "$scratch/debug"
"$prefix/bin/dsymutil" --verify-dwarf=output "$scratch/debug" -o "$scratch/debug.dSYM"
"$prefix/bin/llvm-objdump" --section-headers "$scratch/debug.dSYM/Contents/Resources/DWARF/debug" | grep -q '__debug_info'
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
    $("$prefix/bin/llvm-config" --system-libs --link-static) -framework CoreServices -framework CoreFoundation -o "$scratch/sdk-client"
[ "$("$scratch/sdk-client")" = 'clang and lld C++ interfaces available' ]
echo 'Darwin compiler and dev SDK validation passed'
