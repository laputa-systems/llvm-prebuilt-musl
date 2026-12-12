#!/usr/bin/env bash
# Build, install, and package the musl LLVM toolchain for one architecture.
#
# Runs inside the build container started by `make build`, which is also what CI
# runs. The container mounts fix the paths below. Phases:
#
#   configure    patch the pinned source; configure only if the inputs changed
#   compiler     build clang + lld with Alpine's toolchain, once
#   regressions  run the optimizer regressions with the new opt
#   stage 1      install the stage-1 tools and runtimes (built by the new clang)
#                and build musl with them
#   stage 2      rebuild the shipped tools and the LLVM development libraries
#                with stage 1's clang against libc++, libunwind, compiler-rt,
#                and the clang-built musl, so nothing shipped carries GNU runtime
#   musl         rebuild the bundled static musl libc with the shipped clang
#   package      add driver config files and crt aliases, check purity, and
#                write the compiler and development tarballs
set -euo pipefail

: "${LLVM_VERSION:?}" "${MUSL_VERSION:?}" "${ZLIB_VERSION:?}" "${MIMALLOC_VERSION:?}" "${LLVM_ARCH:?x86_64 or aarch64}"
LLVM_PARALLEL_LINK_JOBS="${LLVM_PARALLEL_LINK_JOBS:-2}"
LLVM_USE_KACHE="${LLVM_USE_KACHE:-0}"

REPO=/work/repo
SRC=/work/src
MUSL_SRC=/work/musl-src
ZLIB_SRC=/work/zlib-src
MIMALLOC_SRC=/work/mimalloc-src
STATE=/work/state
BUILD="${STATE}/build"
NAME="clang+llvm-${LLVM_VERSION}-${LLVM_ARCH}-linux-musl"
PREFIX="${STATE}/install/${NAME}"
TOOL_THREAD_STACK_BYTES=8388608
STAGE1="${STATE}/stage1/${NAME}"
DIST="${STATE}/dist"
TARGET_TRIPLE="${LLVM_ARCH}-linux-musl"
case "$LLVM_ARCH" in
    x86_64) CROSS_ARCH=aarch64 ;;
    *) CROSS_ARCH=x86_64 ;;
esac
# The fleet CPU floor for code that runs on the package's own architecture: the
# shipped tools, their zlib and mimalloc, the runtimes, and the bundled musl. The
# other architecture's compiler-rt (build_cross_runtimes) keeps its target
# default, since the floor flags of this architecture do not apply to it.
case "$LLVM_ARCH" in
    x86_64) CPU_FLAGS="-march=x86-64-v3 -madx -maes -mpclmul" ;;
    *) CPU_FLAGS="-march=armv8-a+crypto" ;;
esac

die() { echo "ERROR: $*" >&2; exit 1; }

phase_start=$SECONDS
phase() { echo; echo "=== $* (previous phase: $((SECONDS - phase_start))s) ==="; phase_start=$SECONDS; }

case "$LLVM_ARCH" in
    x86_64|aarch64) ;;
    *) die "LLVM_ARCH must be x86_64 or aarch64, got '${LLVM_ARCH}'" ;;
esac
[ "$(uname -m)" = "$LLVM_ARCH" ] ||
    die "container architecture $(uname -m) does not match LLVM_ARCH=${LLVM_ARCH}; run on a matching --platform"

mkdir -p "$STATE/logs" "$DIST"
exec > >(tee -a "${STATE}/logs/build.log") 2>&1
on_exit() {
    local status=$?
    if [ "$LLVM_USE_KACHE" = 1 ]; then kache stats --since "${SECONDS}s" || true; fi
    exit "$status"
}
trap on_exit EXIT

echo "LLVM ${LLVM_VERSION} for ${TARGET_TRIPLE}: $(date -u +%FT%TZ), $(getconf _NPROCESSORS_ONLN) cores"

# The source must be the pinned release, whether fetched by `make source` or
# supplied through LLVM_DIR.
version_file="${SRC}/cmake/Modules/LLVMVersion.cmake"
[ -f "$version_file" ] || die "${SRC} is not an llvm-project checkout"
src_version=$(sed -nE 's/^ *set\(LLVM_VERSION_(MAJOR|MINOR|PATCH)[[:space:]]+([0-9]*)\)/\2/p' "$version_file" | paste -sd. -)
[ "$src_version" = "${LLVM_VERSION}" ] ||
    die "source tree is LLVM ${src_version}, expected ${LLVM_VERSION}"
musl_version_file="${MUSL_SRC}/VERSION"
[ -f "$musl_version_file" ] || die "${MUSL_SRC} is not a musl checkout"
[ "$(cat "$musl_version_file")" = "${MUSL_VERSION}" ] ||
    die "musl source tree is $(cat "$musl_version_file"), expected ${MUSL_VERSION}"
grep -q "^#define ZLIB_VERSION \"${ZLIB_VERSION}\"" "${ZLIB_SRC}/zlib.h" 2>/dev/null ||
    die "${ZLIB_SRC} is not the zlib ${ZLIB_VERSION} source"
IFS=. read -r mimalloc_major mimalloc_minor mimalloc_patch <<EOF
${MIMALLOC_VERSION}
EOF
mimalloc_version_define=$(printf '%d%02d%02d' "$mimalloc_major" "$mimalloc_minor" "$mimalloc_patch")
grep -q "^#define MI_MALLOC_VERSION ${mimalloc_version_define} " "${MIMALLOC_SRC}/include/mimalloc.h" 2>/dev/null ||
    die "${MIMALLOC_SRC} is not the mimalloc ${MIMALLOC_VERSION} source"

runtime_dir="lib/clang/${LLVM_VERSION%%.*}/lib/linux"

CMAKE_ARGS=(
    -DLLVM_MUSL_CPU_FLAGS="${CPU_FLAGS}"
    -C "${REPO}/cmake/llvm-musl-distribution.cmake"
    -DCMAKE_C_COMPILER=clang
    -DCMAKE_CXX_COMPILER=clang++
    -DCMAKE_INSTALL_PREFIX="${STAGE1}"
    -DLLVM_DEFAULT_TARGET_TRIPLE="${TARGET_TRIPLE}"
    -DLLVM_PARALLEL_LINK_JOBS="${LLVM_PARALLEL_LINK_JOBS}"
)
if [ "$LLVM_USE_KACHE" = 1 ]; then
    CMAKE_ARGS+=(-DCMAKE_C_COMPILER_LAUNCHER=kache -DCMAKE_CXX_COMPILER_LAUNCHER=kache)
fi

# -- configure -------------------------------------------------------------------
phase "configure"
"${REPO}/scripts/apply-patches.sh" "$SRC"

# Reconfigure from scratch whenever a configuration input changed; -C only
# seeds the cache of an empty build tree.
config_id=$({
    cat "${REPO}/cmake/llvm-musl-distribution.cmake"
    printf '%s\n' "${CMAKE_ARGS[@]}"
    clang --version
} | sha256sum | cut -d' ' -f1)
if [ "$(cat "${BUILD}/.config-id" 2>/dev/null)" != "$config_id" ]; then
    echo "Configuring a fresh build tree"
    mkdir -p "$BUILD"
    find "$BUILD" -mindepth 1 -delete
    cmake -G Ninja -S "${SRC}/llvm" -B "$BUILD" "${CMAKE_ARGS[@]}" -Wno-dev
    echo "$config_id" > "${BUILD}/.config-id"
else
    echo "Build tree is up to date with its configuration"
fi

# -- compiler ---------------------------------------------------------------------
# The runtimes are configured with the just-built clang and its ld.lld (a
# post-build symlink of the lld target). Building both first guarantees the
# runtimes see LLVM ${LLVM_VERSION}'s linker, not Alpine's.
phase "compiler: clang and lld"
cmake --build "$BUILD" --target clang lld
for tool in clang clang++ ld.lld; do
    [ -e "${BUILD}/bin/${tool}" ] || die "${BUILD}/bin/${tool} was not built"
done

# -- regressions ------------------------------------------------------------------
phase "optimizer regressions"
"${REPO}/scripts/run-optimizer-regressions.sh" "$BUILD"

# -- stage 1 --------------------------------------------------------------------
# Stage 1 installs beside the final package. Its tools still carry the host's GNU
# C++ runtime; it exists only to build stage 2, and its runtimes and musl are
# what stage 2 compiles and links against.
phase "stage 1: tools, runtimes, install"
rm -rf "$STAGE1"
cmake --build "$BUILD" --target install-distribution
[ -x "${STAGE1}/bin/clang" ] || die "stage 1 did not install into ${STAGE1}"

# -- musl -------------------------------------------------------------------------
# The bundled libc is built by clang and compiler-rt, with no GCC-built object in
# it, and out of tree so the pinned source stays pristine. Only libc.a, the
# startup objects, and musl's empty stub archives are shipped: target headers stay
# the consumer's.
build_musl() {
    local prefix=$1 build="${STATE}/musl-build"
    rm -rf "$build"
    mkdir -p "$build"
    (
        cd "$build"
        CC="${prefix}/bin/clang" \
        CFLAGS="${CPU_FLAGS}" \
        AR="${prefix}/bin/llvm-ar" \
        RANLIB="${prefix}/bin/llvm-ranlib" \
        LIBCC="${prefix}/${runtime_dir}/libclang_rt.builtins-${LLVM_ARCH}.a" \
            "${MUSL_SRC}/configure" --disable-shared --target="${LLVM_ARCH}"
        make -j"$(getconf _NPROCESSORS_ONLN)"
    )
    mkdir -p "${prefix}/lib/musl"
    install -m 644 "${build}/lib/libc.a" "${prefix}/lib/musl/libc.a"
    for obj in crt1.o rcrt1.o Scrt1.o crti.o crtn.o; do
        install -m 644 "${build}/lib/${obj}" "${prefix}/lib/musl/${obj}"
    done
    "${REPO}/scripts/install-musl-stubs.sh" "${prefix}/bin/llvm-ar" "${prefix}/lib/musl"
    # A directory holding only libc.a would win -lc for ordinary links too,
    # turning every default link into a static-libc one. The script keeps -lc
    # dynamic, and '=' makes lld resolve the loader inside --sysroot; -static and
    # -static-pie skip libc.so and take the archive.
    printf 'GROUP ( =/lib/ld-musl-%s.so.1 )\n' "${LLVM_ARCH}" > "${prefix}/lib/musl/libc.so"
    chmod 644 "${prefix}/lib/musl/libc.so"
}

# A package links its own architecture against the bundled musl, and consumers
# also link the other architecture against a sysroot of their own (a glibc one
# for Rust host tools, for example). The driver takes compiler-rt's builtins and
# crtbegin/crtend from the resource directory for every target, so they are built
# for the other architecture too. That architecture's musl headers are only a
# build input: target headers and libc stay the consumer's.
build_cross_runtimes() {
    local prefix=$1 headers="${STATE}/cross-headers" musl_build="${STATE}/cross-musl-build"
    local build="${STATE}/cross-runtimes" triple="${CROSS_ARCH}-unknown-linux-musl" name file
    rm -rf "$headers" "$musl_build" "$build"
    mkdir -p "$musl_build"
    (
        cd "$musl_build"
        CC="${prefix}/bin/clang --target=${triple}" LIBCC=" " \
            "${MUSL_SRC}/configure" --target="${CROSS_ARCH}" --prefix=/usr
        make DESTDIR="$headers" install-headers
    )
    cmake -G Ninja -S "${SRC}/runtimes" -B "$build" -Wno-dev \
        -DLLVM_ENABLE_RUNTIMES=compiler-rt \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=Linux \
        -DCMAKE_C_COMPILER="${prefix}/bin/clang" \
        -DCMAKE_CXX_COMPILER="${prefix}/bin/clang++" \
        -DCMAKE_ASM_COMPILER="${prefix}/bin/clang" \
        -DCMAKE_C_COMPILER_TARGET="$triple" \
        -DCMAKE_CXX_COMPILER_TARGET="$triple" \
        -DCMAKE_ASM_COMPILER_TARGET="$triple" \
        -DCMAKE_C_FLAGS_INIT=-ffile-prefix-map=/work=. \
        -DCMAKE_AR="${prefix}/bin/llvm-ar" \
        -DCMAKE_NM="${prefix}/bin/llvm-nm" \
        -DCMAKE_RANLIB="${prefix}/bin/llvm-ranlib" \
        -DCMAKE_SYSROOT="$headers" \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DLLVM_ENABLE_PER_TARGET_RUNTIME_DIR=OFF \
        -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
        -DCOMPILER_RT_BUILD_BUILTINS=ON \
        -DCOMPILER_RT_BUILD_CRT=ON \
        -DCOMPILER_RT_CRT_USE_EH_FRAME_REGISTRY=OFF \
        -DCOMPILER_RT_BUILD_SANITIZERS=OFF \
        -DCOMPILER_RT_BUILD_XRAY=OFF \
        -DCOMPILER_RT_BUILD_LIBFUZZER=OFF \
        -DCOMPILER_RT_BUILD_PROFILE=OFF \
        -DCOMPILER_RT_BUILD_MEMPROF=OFF \
        -DCOMPILER_RT_BUILD_ORC=OFF \
        -DCOMPILER_RT_BUILD_GWP_ASAN=OFF \
        -DCOMPILER_RT_BUILD_CTX_PROFILE=OFF
    cmake --build "$build" --target builtins crt
    for name in "libclang_rt.builtins-${CROSS_ARCH}.a" "clang_rt.crtbegin-${CROSS_ARCH}.o" "clang_rt.crtend-${CROSS_ARCH}.o"; do
        file=$(find "$build" -name "$name" -type f)
        [ "$(printf '%s\n' "$file" | grep -c .)" = 1 ] || die "cross runtimes: expected one ${name}, found: ${file:-none}"
        install -m 644 "$file" "${prefix}/${runtime_dir}/${name}"
    done
}

# Clang reads <bin>/<mode>.cfg and then <bin>/<triple>.cfg for the normalized
# target triple. The mode files hold the target-neutral defaults: the bundled lld
# and compiler-rt. libc++abi's exception support references the unwinder, so
# clang++ links the bundled libunwind; clang leaves unwinding to the caller, which
# keeps C and foreign-runtime links (Rust brings its own unwinder) free of it.
# The package architecture's musl file adds the flat lib/ (libc++.a, libc++abi.a,
# libunwind.a) and lib/musl/ (startup objects, libc.a). -B is a driver option: it
# makes the startup objects resolve inside the package, so no GCC-built crt1.o or
# crti.o from the host is linked; on its own the driver searches only per-target
# subdirectories. Any other target, such as the other architecture or a glibc
# triple, gets none of these paths and links against its own --sysroot. <CFGDIR>
# keeps the package relocatable, and the bracketed arguments are not reported as
# unused when only compiling.
write_driver_config() {
    local prefix=$1 cfg
    for cfg in clang:none clang++:libunwind; do
        cat > "${prefix}/bin/${cfg%%:*}.cfg" <<CFG
-fuse-ld=lld
--rtlib=compiler-rt
--unwindlib=${cfg#*:}
CFG
    done
    cat > "${prefix}/bin/${LLVM_ARCH}-unknown-linux-musl.cfg" <<'CFG'
--start-no-unused-arguments
-B<CFGDIR>/../lib/musl
-L<CFGDIR>/../lib/musl
-L<CFGDIR>/../lib
--end-no-unused-arguments
CFG
}

# compiler-rt's crtbegin/crtend are the real objects: they define __dso_handle and
# run C++ static destructors, which an empty stub would break. The GCC names and
# the non-arch compiler-rt names are aliases, so a driver that falls back to
# GetFilePath never needs a GCC crt file.
alias_crt_objects() {
    local rt="${1}/${runtime_dir}" name
    ln -sf "clang_rt.crtbegin-${LLVM_ARCH}.o" "${rt}/clang_rt.crtbegin.o"
    ln -sf "clang_rt.crtend-${LLVM_ARCH}.o" "${rt}/clang_rt.crtend.o"
    for name in crtbegin crtbeginS crtbeginT; do
        ln -sf "clang_rt.crtbegin-${LLVM_ARCH}.o" "${rt}/${name}.o"
    done
    for name in crtend crtendS; do
        ln -sf "clang_rt.crtend-${LLVM_ARCH}.o" "${rt}/${name}.o"
    done
}

phase "stage 1: musl libc ${MUSL_VERSION}"
build_musl "$STAGE1"
write_driver_config "$STAGE1"
alias_crt_objects "$STAGE1"

# lld and the LLVM libraries keep zlib so linkers can read compressed debug
# sections (Rust's musl objects carry them). The host's static zlib is built by
# GCC, so stage 1's clang builds the one stage 2 links, static and PIC.
phase "stage 1: zlib ${ZLIB_VERSION}"
ZLIB_PREFIX="${STATE}/zlib"
rm -rf "${STATE}/zlib-build" "$ZLIB_PREFIX"
cp -a "$ZLIB_SRC" "${STATE}/zlib-build"
(
    cd "${STATE}/zlib-build"
    CC="${STAGE1}/bin/clang" AR="${STAGE1}/bin/llvm-ar" RANLIB="${STAGE1}/bin/llvm-ranlib" \
    CFLAGS="-O2 -fPIC ${CPU_FLAGS}" ./configure --static --prefix="$ZLIB_PREFIX"
    make -j"$(getconf _NPROCESSORS_ONLN)" libz.a
    make install
)
[ -f "${ZLIB_PREFIX}/lib/libz.a" ] || die "zlib did not install"

# musl's malloc maps each large allocation group separately, and a ThinLTO link of
# a browser-sized program then exceeds the kernel's default vm.max_map_count of
# 65530 and fails with "LLVM ERROR: out of memory" while memory is free. mimalloc
# reserves large segments instead. Stage 2's executables take its static archive
# whole, so it replaces musl's malloc for the process. MI_NO_OPT_ARCH drops
# mimalloc's default -march=armv8.1-a on arm64, which is above the CPU floor.
phase "stage 1: mimalloc ${MIMALLOC_VERSION}"
MIMALLOC_PREFIX="${STATE}/mimalloc"
MIMALLOC_BUILD="${STATE}/mimalloc-build"
rm -rf "$MIMALLOC_BUILD" "$MIMALLOC_PREFIX"
cmake -G Ninja -S "$MIMALLOC_SRC" -B "$MIMALLOC_BUILD" -Wno-dev \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="${STAGE1}/bin/clang" \
    -DCMAKE_C_FLAGS="${CPU_FLAGS}" \
    -DCMAKE_AR="${STAGE1}/bin/llvm-ar" \
    -DCMAKE_RANLIB="${STAGE1}/bin/llvm-ranlib" \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_INSTALL_PREFIX="$MIMALLOC_PREFIX" \
    -DMI_LIBC_MUSL=ON \
    -DMI_OVERRIDE=ON \
    -DMI_NO_OPT_ARCH=ON \
    -DMI_BUILD_SHARED=OFF \
    -DMI_BUILD_OBJECT=OFF \
    -DMI_BUILD_TESTS=OFF \
    -DMI_INSTALL_TOPLEVEL=ON
cmake --build "$MIMALLOC_BUILD" --target install
MIMALLOC_ARCHIVE="${MIMALLOC_PREFIX}/lib/libmimalloc.a"
[ -f "$MIMALLOC_ARCHIVE" ] || die "mimalloc did not install"

# -- stage 2 ----------------------------------------------------------------------
# The shipped tools and the development libraries are rebuilt by stage 1's clang
# against libc++, libc++abi, libunwind, compiler-rt, and the clang-built musl
# startup objects, all linked statically except musl itself, so nothing shipped
# contains GNU runtime code.
phase "stage 2: configure"
BUILD2="${STATE}/build2"
CMAKE_ARGS2=(
    -DLLVM_MUSL_CPU_FLAGS="${CPU_FLAGS}"
    -C "${REPO}/cmake/llvm-musl-distribution.cmake"
    -DCMAKE_C_COMPILER="${STAGE1}/bin/clang"
    -DCMAKE_CXX_COMPILER="${STAGE1}/bin/clang++"
    -DCMAKE_INSTALL_PREFIX="${PREFIX}"
    -DLLVM_DEFAULT_TARGET_TRIPLE="${TARGET_TRIPLE}"
    -DLLVM_PARALLEL_LINK_JOBS="${LLVM_PARALLEL_LINK_JOBS}"
    -DLLVM_ENABLE_LIBCXX=ON
    -DZLIB_LIBRARY="${ZLIB_PREFIX}/lib/libz.a"
    -DZLIB_LIBRARY_RELEASE="${ZLIB_PREFIX}/lib/libz.a"
    -DZLIB_LIBRARY_DEBUG="${ZLIB_PREFIX}/lib/libz.a"
    -DZLIB_INCLUDE_DIR="${ZLIB_PREFIX}/include"
    "-DCMAKE_EXE_LINKER_FLAGS=-Wl,-z,stack-size=${TOOL_THREAD_STACK_BYTES} -Wl,--whole-archive ${MIMALLOC_ARCHIVE} -Wl,--no-whole-archive"
    -DCMAKE_SHARED_LINKER_FLAGS=
    -DCMAKE_MODULE_LINKER_FLAGS=
)
if [ "$LLVM_USE_KACHE" = 1 ]; then
    CMAKE_ARGS2+=(-DCMAKE_C_COMPILER_LAUNCHER=kache -DCMAKE_CXX_COMPILER_LAUNCHER=kache)
fi
config2_id=$({
    cat "${REPO}/cmake/llvm-musl-distribution.cmake"
    printf '%s\n' "${CMAKE_ARGS2[@]}"
    "${STAGE1}/bin/clang" --version
    sha256sum "${STAGE1}/lib/libc++.a" "${STAGE1}/lib/musl/libc.a" "${ZLIB_PREFIX}/lib/libz.a" "$MIMALLOC_ARCHIVE"
} | sha256sum | cut -d' ' -f1)
if [ "$(cat "${BUILD2}/.config-id" 2>/dev/null)" != "$config2_id" ]; then
    echo "Configuring a fresh stage 2 build tree"
    mkdir -p "$BUILD2"
    find "$BUILD2" -mindepth 1 -delete
    cmake -G Ninja -S "${SRC}/llvm" -B "$BUILD2" "${CMAKE_ARGS2[@]}" -Wno-dev
    echo "$config2_id" > "${BUILD2}/.config-id"
fi

phase "stage 2: tools, runtimes, development libraries"
[ "${PREFIX#"${STATE}"/install/}" != "$PREFIX" ] || die "unexpected install prefix ${PREFIX}"
rm -rf "$PREFIX"
cmake --build "$BUILD2" --target install-distribution
(cd "$PREFIX" && find . -mindepth 1 | LC_ALL=C sort) > "${STATE}/base.files"
cmake --build "$BUILD2" --target llvm-libraries llvm-config
cmake --build "$BUILD2" --target install-llvm-libraries install-llvm-headers install-llvm-config install-cmake-exports
# Zig consumes Clang's internal C++ API and the LLD libraries directly: neither
# libclang's C API nor the lld executable provides those interfaces.
cmake --build "$BUILD2" --target clang-libraries lld-libraries
cmake --build "$BUILD2" --target install-clang-libraries install-clang-headers install-lld-libraries install-lld-headers
install -m 644 "${ZLIB_PREFIX}/lib/libz.a" "${PREFIX}/lib/libz.a"
install -m 644 "${ZLIB_PREFIX}/include/zlib.h" "${ZLIB_PREFIX}/include/zconf.h" "${PREFIX}/include/"
(cd "$PREFIX" && find . -mindepth 1 | LC_ALL=C sort) > "${STATE}/all.files"
LC_ALL=C comm -13 "${STATE}/base.files" "${STATE}/all.files" > "${STATE}/dev.files"
[ -s "${STATE}/dev.files" ] || die "stage 2 installed no development files"

phase "musl libc ${MUSL_VERSION}"
build_musl "$PREFIX"

phase "compiler-rt for ${CROSS_ARCH}"
build_cross_runtimes "$PREFIX"

# -- package ----------------------------------------------------------------------
phase "package"
write_driver_config "$PREFIX"
alias_crt_objects "$PREFIX"

for required in bin/clang bin/clang++ bin/ld.lld bin/llvm-ar lib/libclang.so lib/libLTO.so \
                include/clang-c/Index.h include/c++/v1/__config_site include/c++/v1/iostream \
                lib/libc++.a lib/libc++abi.a lib/libunwind.a \
                "${runtime_dir}/libclang_rt.builtins-${LLVM_ARCH}.a" \
                "${runtime_dir}/clang_rt.crtbegin-${LLVM_ARCH}.o" "${runtime_dir}/clang_rt.crtend-${LLVM_ARCH}.o" \
                "${runtime_dir}/libclang_rt.builtins-${CROSS_ARCH}.a" \
                "${runtime_dir}/clang_rt.crtbegin-${CROSS_ARCH}.o" "${runtime_dir}/clang_rt.crtend-${CROSS_ARCH}.o" \
                "bin/${LLVM_ARCH}-unknown-linux-musl.cfg" \
                lib/musl/libc.a lib/musl/crt1.o lib/musl/rcrt1.o lib/musl/Scrt1.o \
                lib/musl/crti.o lib/musl/crtn.o lib/musl/libc.so \
                bin/llvm-config include/llvm/IR/Module.h include/llvm-c/Core.h \
                lib/libLLVMCore.a lib/cmake/llvm/LLVMConfig.cmake lib/libz.a \
                include/clang/Frontend/ASTUnit.h include/lld/Common/Driver.h \
                lib/libclangFrontend.a lib/libclangBasic.a lib/liblldELF.a lib/liblldCommon.a; do
    [ -e "${PREFIX}/${required}" ] || die "install is missing ${required}"
done
"${PREFIX}/bin/clang" --version
"${REPO}/scripts/check-purity.sh" "${PREFIX}" "${LLVM_ARCH}"
sh "${REPO}/scripts/check-dev-sdk.sh" "${PREFIX}" "${BUILD2}/CMakeCache.txt"

(cd "$PREFIX" && find . -mindepth 1 | LC_ALL=C sort) > "${STATE}/package.files"
LC_ALL=C comm -23 "${STATE}/package.files" "${STATE}/dev.files" > "${DIST}/${NAME}.manifest"
cp "${STATE}/dev.files" "${DIST}/${NAME}-dev.manifest"
pack() {
    local tarball=$1 list=$2
    (cd "${STATE}/install" && sed "s|^\./|${NAME}/|" "$list" |
        tar --sort=name --owner=0 --group=0 --numeric-owner --no-recursion -cf - -T -) |
        xz -T0 -6 > "${tarball}.tmp"
    mv "${tarball}.tmp" "$tarball"
    ls -l "$tarball"
}
pack "${DIST}/${NAME}.tar.xz" "${DIST}/${NAME}.manifest"
pack "${DIST}/${NAME}-dev.tar.xz" "${DIST}/${NAME}-dev.manifest"
phase "done"
