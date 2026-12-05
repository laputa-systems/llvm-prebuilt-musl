#!/bin/sh
set -eu
unset CDPATH
repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
script_dir=$repo/scripts
. "$script_dir/sha256.sh"
. "$script_dir/lock.sh"
[ "$(uname -sm)" = 'Darwin arm64' ] || { echo 'Darwin arm64 host required' >&2; exit 1; }
: "${STATE_DIR:?}" "${LLVM_DIR:?}" "${ZLIB_DIR:?}"
mkdir -p "$STATE_DIR/tools" "$STATE_DIR/dist" "$STATE_DIR/install"
for tool in cmake ninja; do
    url=$(jaq -r --arg tool "$tool" '.darwin_tools[$tool].url' "$repo/sources.lock.json")
    digest=$(jaq -r --arg tool "$tool" '.darwin_tools[$tool].sha256' "$repo/sources.lock.json")
    archive=$STATE_DIR/tools/$tool.tar.xz
    if [ ! -f "$archive" ] || [ "$(sha256 "$archive" | awk '{print $1}')" != "$digest" ]; then
        curl -fsSL --retry 3 -o "$archive.part" "$url"
        [ "$(sha256 "$archive.part" | awk '{print $1}')" = "$digest" ] || { echo "$tool checksum mismatch" >&2; exit 1; }
        mv "$archive.part" "$archive"
    fi
    mkdir -p "$STATE_DIR/tools/$tool"
    tar -xf "$archive" -C "$STATE_DIR/tools/$tool"
done
cmake=$STATE_DIR/tools/cmake/usr/bin/cmake
ninja=$STATE_DIR/tools/ninja/ninja
sdk=$(xcrun --show-sdk-path)
sdk_version=$(xcrun --show-sdk-version)
export MACOSX_DEPLOYMENT_TARGET=13.0
printf '%s\n' "$sdk_version" > "$STATE_DIR/sdk-version"
printf '%s\n' "$MACOSX_DEPLOYMENT_TARGET" > "$STATE_DIR/deployment-target"
export PATH="$STATE_DIR/tools/ninja:$PATH"
for patch in "$repo"/patches/*.patch; do
    if (cd "$LLVM_DIR" && git apply --check "$patch"); then
        (cd "$LLVM_DIR" && git apply "$patch")
    elif (cd "$LLVM_DIR" && git apply --reverse --check "$patch"); then
        :
    else
        echo "cannot apply $patch" >&2
        exit 1
    fi
done
zprefix=$STATE_DIR/zlib
"$cmake" -G Ninja -S "$ZLIB_DIR" -B "$STATE_DIR/zlib-build" \
    -DCMAKE_MAKE_PROGRAM="$ninja" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_SYSROOT="$sdk" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" -DCMAKE_INSTALL_PREFIX="$zprefix" \
    -DCMAKE_C_COMPILER="$(xcrun --find clang)" -DCMAKE_C_FLAGS=-mcpu=apple-m1 -DZLIB_BUILD_SHARED=OFF -DZLIB_BUILD_TESTING=OFF
"$cmake" --build "$STATE_DIR/zlib-build" --target install
version=$(lock_field llvm-project version)
name=llvm-$version-aarch64-apple-darwin
prefix=$STATE_DIR/install/$name
build=$STATE_DIR/build
"$cmake" -G Ninja -S "$LLVM_DIR/llvm" -B "$build" -C "$repo/cmake/llvm-darwin-distribution.cmake" \
    -DCMAKE_MAKE_PROGRAM="$ninja" -DCMAKE_C_COMPILER="$(xcrun --find clang)" \
    -DCMAKE_CXX_COMPILER="$(xcrun --find clang++)" -DCMAKE_OSX_SYSROOT="$sdk" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_SUPPRESS_REGENERATION=ON \
    -DLLVM_DEFAULT_TARGET_TRIPLE=arm64-apple-darwin -DLLVM_PARALLEL_LINK_JOBS="${LLVM_PARALLEL_LINK_JOBS:-2}" \
    -DLLVM_ENABLE_LIBEDIT=OFF \
    -DCMAKE_C_FLAGS="-mcpu=apple-m1 -ffile-prefix-map=$WORK_DIR=." -DCMAKE_CXX_FLAGS="-mcpu=apple-m1 -ffile-prefix-map=$WORK_DIR=." \
    -DZLIB_LIBRARY="$zprefix/lib/libz.a" -DZLIB_INCLUDE_DIR="$zprefix/include"
vars=$build/tools/llvm-config/BuildVariables.inc
awk -v zlib="$zprefix/lib/libz.a" '
    /^#define LLVM_(SRC|OBJ)_ROOT / { sub(/".*"/, "\"/nonexistent/llvm-build\"") }
    /^#define LLVM_SYSTEM_LIBS / { sub(zlib, "-lz") }
    { print }
' "$vars" > "$vars.tmp"
mv "$vars.tmp" "$vars"
rm -rf "$prefix"
"$cmake" --build "$build" --target install-distribution
(cd "$prefix" && find . -mindepth 1 | LC_ALL=C sort) > "$STATE_DIR/base.files"
"$cmake" --build "$build" --target install-llvm-libraries install-llvm-headers install-llvm-config install-cmake-exports
"$cmake" --build "$build" --target install-clang-libraries install-clang-headers install-lld-libraries install-lld-headers
"$cmake" --build "$build" --target install-distribution
llvm_config=$prefix/lib/cmake/llvm/LLVMConfig.cmake
awk '/^set\(LLVM_DEFAULT_EXTERNAL_LIT / { print "set(LLVM_DEFAULT_EXTERNAL_LIT \"\")"; next } { print }' "$llvm_config" > "$llvm_config.tmp"
mv "$llvm_config.tmp" "$llvm_config"
cp "$zprefix/lib/libz.a" "$prefix/lib/libz.a"
cp "$zprefix/include/zlib.h" "$zprefix/include/zconf.h" "$prefix/include/"
(cd "$prefix" && find . -mindepth 1 | LC_ALL=C sort) > "$STATE_DIR/all.files"
LC_ALL=C comm -13 "$STATE_DIR/base.files" "$STATE_DIR/all.files" > "$STATE_DIR/dev.files"
awk '$0 !~ /^\.\/lib\/libclang-cpp(\.[[:alnum:]._-]*)?\.dylib$/' "$STATE_DIR/dev.files" > "$STATE_DIR/dev.files.tmp"
mv "$STATE_DIR/dev.files.tmp" "$STATE_DIR/dev.files"
sh "$repo/scripts/check-dev-sdk.sh" "$prefix"
for kind in base dev; do
    list=$STATE_DIR/$kind.files
    suffix=
    [ "$kind" = base ] || suffix=-dev
    awk -v name="$name" '{sub(/^\.\//, name "/"); print}' "$list" > "$STATE_DIR/$kind.tar-files"
    (cd "$STATE_DIR/install" && tar --no-recursion -cJf "$STATE_DIR/dist/$name$suffix.tar.xz.tmp" -T "$STATE_DIR/$kind.tar-files")
    mv "$STATE_DIR/dist/$name$suffix.tar.xz.tmp" "$STATE_DIR/dist/$name$suffix.tar.xz"
done
