#!/bin/sh
# Check that a prefix carries the Clang and LLD C++ development interfaces Zig
# discovers. The list is shared with tests/dev-sdk.sh through --list.
set -eu

required="
include/clang/Frontend/ASTUnit.h
include/lld/Common/Driver.h
include/llvm/IR/IRBuilder.h
bin/llvm-config
lib/cmake/llvm/LLVMConfig.cmake
lib/libLLVMCore.a
lib/libclangFrontend.a
lib/libclangBasic.a
lib/liblldELF.a
lib/liblldCommon.a
"

abi_settings="
LLVM_ENABLE_EH:BOOL=OFF
LLVM_ENABLE_RTTI:BOOL=OFF
LLVM_STATIC_LINK_CXX_STDLIB:BOOL=ON
LIBCXX_HAS_MUSL_LIBC:BOOL=ON
LIBCXX_ENABLE_SHARED:BOOL=OFF
LIBCXXABI_ENABLE_SHARED:BOOL=OFF
LIBUNWIND_ENABLE_SHARED:BOOL=OFF
COMPILER_RT_DEFAULT_TARGET_ONLY:BOOL=ON
LLVM_ENABLE_ZLIB:BOOL=ON
ZLIB_USE_STATIC_LIBS:BOOL=ON
CLANG_DEFAULT_CXX_STDLIB:STRING=libc++
CLANG_DEFAULT_RTLIB:STRING=compiler-rt
CLANG_DEFAULT_UNWINDLIB:STRING=libunwind
"

case "${1:-}" in
    --list) printf '%s\n' $required; exit 0 ;;
    --list-abi) printf '%s\n' $abi_settings; exit 0 ;;
esac

prefix=${1:?usage: check-dev-sdk.sh <prefix> [CMakeCache.txt]}
[ -d "$prefix" ] || { echo "dev SDK prefix is not a directory: $prefix" >&2; exit 1; }

missing=0
for rel in $required; do
    if [ ! -f "$prefix/$rel" ]; then
        echo "dev SDK is missing $rel" >&2
        missing=1
    fi
done

# The build cache pins the ABI the bridge and final linkage must agree on.
cache=${2:-}
if [ -n "$cache" ]; then
    [ -f "$cache" ] || { echo "dev SDK CMake cache is missing: $cache" >&2; exit 1; }
    for setting in $abi_settings; do
        key=${setting%%=*}
        want=${setting#*=}
        actual=$(sed -n "s/^${key}=//p" "$cache")
        if [ "$actual" != "$want" ]; then
            echo "dev SDK ABI ${key} is ${actual:-unset}, expected ${want}" >&2
            missing=1
        fi
    done
    linker_flags=$(sed -n 's/^CMAKE_EXE_LINKER_FLAGS:STRING=//p' "$cache")
    case "$linker_flags" in
        *-static-libgcc*) ;;
        *) echo 'dev SDK ABI linker flags omit -static-libgcc' >&2; missing=1 ;;
    esac
    case "$linker_flags" in
        *mimalloc*) ;;
        *) echo 'dev SDK ABI linker flags omit the mimalloc allocator' >&2; missing=1 ;;
    esac
fi

[ "$missing" -eq 0 ] || exit 1
