#!/usr/bin/env bash
# Validate a built package the way a downstream user meets it.
#
#   usage: validate.sh <clang+llvm-...-linux-musl.tar.xz>
#   environment: LLVM_VERSION, MUSL_VERSION, LLVM_ARCH; TESTS_DIR (default /tests)
#
# Runs in the validation container (docker/validate.Dockerfile): musl's headers
# and dynamic loader, and no compiler, linker, libstdc++, or libgcc. The startup
# objects and libc.a come from the package; musl-dev's GCC-built archives are
# present so the checks can prove they are not what gets linked. The package is
# extracted to a different absolute prefix than it was installed at, and every
# tool is invoked by its package path. Failures print the captured output of the
# failing command; the script exits nonzero if any check fails. Test programs
# really run: a failing executable is a failure.
set -uo pipefail

TARBALL="${1:?usage: validate.sh <package.tar.xz> <package-dev.tar.xz>}"
DEV_TARBALL="${2:?usage: validate.sh <package.tar.xz> <package-dev.tar.xz>}"
PURITY="${PURITY_SCRIPT:-/check-purity.sh}"
: "${LLVM_VERSION:?}" "${MUSL_VERSION:?}" "${LLVM_ARCH:?}"
TESTS="${TESTS_DIR:-/tests}"
MAJOR="${LLVM_VERSION%%.*}"
TRIPLE="${LLVM_ARCH}-linux-musl"

case "$LLVM_ARCH" in
    x86_64)  MACHINE="X86-64";   OTHER_ARCH="aarch64" ;;
    aarch64) MACHINE="AArch64";  OTHER_ARCH="x86_64" ;;
    *) echo "unsupported LLVM_ARCH ${LLVM_ARCH}" >&2; exit 2 ;;
esac
case "$OTHER_ARCH" in
    x86_64)  OTHER_MACHINE="X86-64" ;;
    aarch64) OTHER_MACHINE="AArch64" ;;
esac
OTHER_TRIPLE="${OTHER_ARCH}-linux-musl"
# The complete set of external dependencies a shipped ELF may have: musl's libc.
MUSL_SONAME="libc.musl-${LLVM_ARCH}.so.1"
MUSL_INTERP="/lib/ld-musl-${LLVM_ARCH}.so.1"

passed=0 failed=0
pass() { printf '  PASS: %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf '  FAIL: %s\n' "$1"; failed=$((failed + 1)); }
indent() { sed 's/^/      | /' | head -60; }
section() { printf '\n--- %s ---\n' "$1"; }

# verdict <description> <command...>: pass if the quiet test command succeeds.
verdict() {
    local desc="$1"
    shift
    if "$@"; then pass "$desc"; else fail "$desc"; fi
}

# check <description> <command...>: passes if the command succeeds; otherwise the
# captured output is shown.
check() {
    local desc="$1" out
    shift
    if out=$("$@" 2>&1); then pass "$desc"; else fail "$desc"; printf '%s\n' "$out" | indent; fi
}

# contains <description> <haystack> <fixed-string>
contains() {
    if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1 (missing: $3)"; printf '%s\n' "$2" | indent; fi
}
lacks() {
    if grep -qF -- "$3" <<<"$2"; then fail "$1 (found: $3)"; printf '%s\n' "$2" | indent; else pass "$1"; fi
}
# no_gcc <description> <file>: an object, archive, or executable whose .comment
# sections name no GCC build. Archives are dumped member by member.
no_gcc() {
    local comments
    comments=$("$READELF" -p .comment "$2" 2>&1)
    if grep -qF 'GCC:' <<<"$comments"; then fail "$1: .comment names GCC"; printf '%s\n' "$comments" | indent
    else pass "$1: no GCC in .comment"; fi
}

WORK=$(mktemp -d /tmp/validate.XXXXXX)
PREFIX_PARENT=$(mktemp -d /opt/relocated.XXXXXX)
trap 'rm -rf "$WORK" "$PREFIX_PARENT"' EXIT

# -- the environment really is clean --------------------------------------------
section "Clean environment"
verdict "container architecture is ${LLVM_ARCH}" test "$(uname -m)" = "$LLVM_ARCH"
stray=$(for tool in clang clang++ gcc g++ cc c++ ld ld.lld ld.bfd lld as cpp ar ranlib; do command -v "$tool"; done)
if [ -z "$stray" ]; then pass "no host compiler, linker, or binutils on PATH"; else fail "host toolchain present"; echo "$stray" | indent; fi
verdict "no GCC runtime or libstdc++ headers" test ! -e /usr/lib/gcc -a ! -e /usr/include/c++
verdict "musl sysroot present at /" test -f /usr/include/stdio.h -a -f /usr/lib/libc.a -a -f /usr/lib/Scrt1.o

# -- extract at a different prefix ----------------------------------------------
section "Package"
TC="${PREFIX_PARENT}/toolchain"
mkdir -p "$TC"
if out=$(tar -xf "$TARBALL" -C "$TC" --strip-components=1 2>&1); then pass "extracted to ${TC}"; else
    fail "extract package"; printf '%s\n' "$out" | indent; echo "Validation FAILED" >&2; exit 1; fi

CLANG="${TC}/bin/clang"
CLANGXX="${TC}/bin/clang++"
READELF="${TC}/bin/llvm-readelf"
RES="${TC}/lib/clang/${MAJOR}"
BUILTINS="${RES}/lib/linux/libclang_rt.builtins-${LLVM_ARCH}.a"
COMMON=(--target="$TRIPLE" --sysroot=/)
CXXFLAGS=(-std=c++20 -O2 -Wall -Wextra -Werror)

# Exact expected contents of the top-level directories. Anything missing or
# extra is a deliberate-change signal, not something to wave through.
declare -A expected_entries=(
    [bin]="${LLVM_ARCH}-unknown-linux-musl.cfg clang clang++ clang++.cfg clang-${MAJOR} clang-cl clang-cpp clang.cfg ld.lld ld64.lld lld lld-link
           llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-ranlib llvm-readelf llvm-readobj llvm-size llvm-strings
           llvm-strip llvm-symbolizer wasm-ld"
    [lib]="clang libLTO.so libLTO.so.${MAJOR}.1 libc++.a libc++abi.a libc++experimental.a libclang.so
           libclang.so.${MAJOR}.1 libclang.so.${LLVM_VERSION} libunwind.a musl"
    [include]="c++ clang-c llvm-c"
)

listing() { (cd "$1" && ls -A) | sort | tr '\n' ' '; }
sorted() { xargs -n1 <<<"$1" | sort | tr '\n' ' '; }  # split on whitespace, sort, one line

section "Package layout"
if [ "$(listing "$TC")" = "bin include lib " ]; then pass "top-level: bin include lib only"; else
    fail "unexpected top-level entries"; listing "$TC" | indent; fi
for dir in bin lib include; do
    if [ "$(listing "${TC}/${dir}")" = "$(sorted "${expected_entries[$dir]}")" ]; then pass "${dir}/ has exactly the expected entries"; else
        fail "${dir}/ entries differ from the expected set"
        diff <(sorted "${expected_entries[$dir]}" | xargs -n1) <(listing "${TC}/${dir}" | xargs -n1) | indent
    fi
done
musl_stubs="libm.a librt.a libpthread.a libcrypt.a libutil.a libxnet.a libresolv.a libdl.a"
musl_entries="libc.a libc.so crt1.o crti.o crtn.o rcrt1.o Scrt1.o ${musl_stubs}"
if [ "$(listing "${TC}/lib/musl")" = "$(sorted "$musl_entries")" ]; then pass "lib/musl/ has exactly the expected entries"; else
    fail "lib/musl/ entries differ from the expected set"
    diff <(sorted "$musl_entries" | xargs -n1) <(listing "${TC}/lib/musl" | xargs -n1) | indent
fi
contains "lib/musl/libc.so links the system's musl loader through the sysroot" \
    "$(cat "${TC}/lib/musl/libc.so")" "GROUP ( =/lib/ld-musl-${LLVM_ARCH}.so.1 )"
verdict "lib/musl/libc.a is musl ${MUSL_VERSION}" \
    grep -qxF -- "$MUSL_VERSION" <("${TC}/bin/llvm-strings" "${TC}/lib/musl/libc.a")
for stub in $musl_stubs; do
    verdict "lib/musl/${stub} is an empty archive" \
        test "$("${TC}/bin/llvm-ar" t "${TC}/lib/musl/${stub}" | wc -l)" -eq 0 -a -s "${TC}/lib/musl/${stub}"
done
unwind_variants="crtbegin.o crtbeginS.o crtbeginT.o crtend.o crtendS.o"
for required in include/c++/v1/__config_site include/c++/v1/iostream include/c++/v1/cxxabi.h include/clang-c/Index.h \
                include/llvm-c/lto.h "lib/clang/${MAJOR}/include/stddef.h" \
                "lib/clang/${MAJOR}/lib/linux/libclang_rt.builtins-${LLVM_ARCH}.a" \
                "lib/clang/${MAJOR}/lib/linux/clang_rt.crtbegin-${LLVM_ARCH}.o" \
                "lib/clang/${MAJOR}/lib/linux/clang_rt.crtend-${LLVM_ARCH}.o" \
                "lib/clang/${MAJOR}/lib/linux/clang_rt.crtbegin.o" \
                "lib/clang/${MAJOR}/lib/linux/clang_rt.crtend.o" \
                "lib/clang/${MAJOR}/lib/linux/libclang_rt.builtins-${OTHER_ARCH}.a" \
                "lib/clang/${MAJOR}/lib/linux/clang_rt.crtbegin-${OTHER_ARCH}.o" \
                "lib/clang/${MAJOR}/lib/linux/clang_rt.crtend-${OTHER_ARCH}.o" \
                lib/musl/libc.a lib/musl/libc.so lib/musl/crt1.o lib/musl/rcrt1.o lib/musl/Scrt1.o \
                lib/musl/crti.o lib/musl/crtn.o; do
    verdict "present: ${required}" test -e "${TC}/${required}"
done
for name in $unwind_variants; do
    verdict "present: lib/clang/${MAJOR}/lib/linux/${name}" test -e "${TC}/lib/clang/${MAJOR}/lib/linux/${name}"
done
unwanted=$(find "${TC}/lib" \( -name 'libclang_rt.*' ! -name 'libclang_rt.builtins-*' \) -o -name '*san*' -o -name '*i386*' \
    -o -name '*i686*' -o -name 'libc++.so*' -o -name 'libc++abi.so*' -o -name 'libunwind.so*' -o -name 'libLLVM*' \
    -o -name cmake
    find "$TC" \( -path '*/include/llvm' -o -path '*/include/clang' -o -path '*/share' \))
if [ -z "$unwanted" ]; then pass "no sanitizers, i386 runtimes, shared C++ runtimes, LLVM libraries, or dev exports"; else
    fail "unwanted files in package"; echo "$unwanted" | indent; fi
verdict "__config_site selects musl" grep -Eq '^#define _LIBCPP_HAS_MUSL_LIBC 1' "${TC}/include/c++/v1/__config_site"

# Symlinks must resolve inside the package (no dangling or escaping aliases).
bad_links=$(find "$TC" -type l | while read -r link; do
    target=$(readlink -f "$link") || target=""
    case "$target" in "$TC"/*) [ -e "$target" ] || echo "dangling: $link" ;; *) echo "escapes package: $link -> $target" ;; esac
done)
if [ -z "$bad_links" ]; then pass "all symlinks resolve inside the package"; else fail "bad symlinks"; echo "$bad_links" | indent; fi

# -- ELF contract -----------------------------------------------------------------
section "ELF files (architecture, interpreter, dependencies)"
elf_field() { sed -n "$2" <<<"$1" | head -1; }
elf_count=0 inspected=""
while IFS= read -r file; do
    [ "$(od -An -tx1 -N4 "$file" | tr -d ' \n')" = "7f454c46" ] || continue
    rel="${file#"${TC}"/}"
    elf_count=$((elf_count + 1))
    if ! info=$("$READELF" -h -l -d "$file" 2>&1); then fail "${rel}: cannot inspect"; printf '%s\n' "$info" | indent; continue; fi
    type=$(elf_field "$info" 's/^ *Type: *\([A-Z]*\).*/\1/p')
    machine=$(elf_field "$info" 's/^ *Machine: *//p')
    interp=$(elf_field "$info" 's/.*Requesting program interpreter: \(.*\)\]/\1/p')
    needed=$(sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' <<<"$info" | sort | tr '\n' ' ')
    soname=$(elf_field "$info" 's/.*Library soname: \[\(.*\)\]/\1/p')
    rpath=$(sed -n 's/.*(RPATH).*\[\(.*\)\]/\1/p' <<<"$info")
    runpath=$(sed -n 's/.*(RUNPATH).*\[\(.*\)\]/\1/p' <<<"$info")
    problems=""
    expected_machine=$MACHINE
    case "$rel" in "lib/clang/${MAJOR}/lib/linux/clang_rt."*"-${OTHER_ARCH}.o") expected_machine=$OTHER_MACHINE ;; esac
    case "$machine" in *"$expected_machine"*) ;; *) problems+=" machine='${machine}'" ;; esac
    if [ "$type" = REL ]; then
        [ -z "$interp$needed$rpath$runpath" ] || problems+=" relocatable file with dynamic info"
    else
        [ "$needed" = "${MUSL_SONAME} " ] || problems+=" NEEDED='${needed}' (expected only ${MUSL_SONAME})"
        # LLVM's install rules add the origin-relative $ORIGIN/../lib; anything else
        # (absolute paths, DT_RPATH) would leak build-machine locations.
        [ -z "$rpath" ] || problems+=" DT_RPATH='${rpath}'"
        # shellcheck disable=SC2016  # a literal $ORIGIN, not a variable
        [ -z "$runpath" ] || [ "$runpath" = '$ORIGIN/../lib' ] || problems+=" RUNPATH='${runpath}'"
        case "$rel" in
            bin/*) [ "$interp" = "$MUSL_INTERP" ] || problems+=" interpreter='${interp}'" ;;
            lib/*.so*)
                [ "$type" = DYN ] || problems+=" type=${type}, not a shared object"
                [ -z "$interp" ] || problems+=" shared library has an interpreter"
                [ -n "$soname" ] || problems+=" no SONAME" ;;
            *) problems+=" unexpected ELF executable/library location" ;;
        esac
    fi
    inspected+=" ${rel} "
    if [ -z "$problems" ]; then pass "${rel}: ${type} ${expected_machine} ${interp:+interp=$interp }${needed:+needs ${needed}}"; else fail "${rel}:${problems}"; fi
done < <(find "$TC" -type f | LC_ALL=C sort)
# Aliases are symlinks, so these are the real files behind every shipped tool.
for required in bin/clang-${MAJOR} bin/lld bin/llvm-ar bin/llvm-nm bin/llvm-objcopy bin/llvm-objdump bin/llvm-readobj \
                bin/llvm-size bin/llvm-strings bin/llvm-symbolizer lib/libclang.so.${LLVM_VERSION} lib/libLTO.so.${MAJOR}.1; do
    case "$inspected" in *" ${required} "*) ;; *) fail "ELF audit did not cover ${required}" ;; esac
done
pass "ELF audit covered ${elf_count} files"

# Runtime archives hold ELF objects too: every member must be for this architecture
# (an x86-64 package must not carry i386 builtins, for example).
section "Runtime archives"
for archive in "lib/clang/${MAJOR}/lib/linux/libclang_rt.builtins-${LLVM_ARCH}.a" lib/libc++.a lib/libc++abi.a \
               lib/libunwind.a lib/libc++experimental.a lib/musl/libc.a; do
    machines=$("$READELF" -h "${TC}/${archive}" 2>&1 | sed -n 's/^ *Machine: *//p' | sort -u)
    if [ -n "$machines" ] && [ "$(wc -l <<<"$machines")" -eq 1 ] && [[ "$machines" == *"$MACHINE"* ]]; then
        pass "${archive}: only ${MACHINE} objects"
    else
        fail "${archive}: machines found: ${machines:-none}"
    fi
done
for archive in "lib/clang/${MAJOR}/lib/linux/libclang_rt.builtins-${OTHER_ARCH}.a" \
               "lib/clang/${MAJOR}/lib/linux/clang_rt.crtbegin-${OTHER_ARCH}.o" \
               "lib/clang/${MAJOR}/lib/linux/clang_rt.crtend-${OTHER_ARCH}.o"; do
    machines=$("$READELF" -h "${TC}/${archive}" 2>&1 | sed -n 's/^ *Machine: *//p' | sort -u)
    if [ -n "$machines" ] && [ "$(wc -l <<<"$machines")" -eq 1 ] && [[ "$machines" == *"$OTHER_MACHINE"* ]]; then
        pass "${archive}: only ${OTHER_MACHINE} objects"
    else
        fail "${archive}: machines found: ${machines:-none}"
    fi
done
# libc++.a carries the libc++abi objects so that the driver's default -lc++ links.
verdict "libc++.a contains the libc++abi objects" grep -q '__cxa_throw' <("${TC}/bin/llvm-nm" --defined-only "${TC}/lib/libc++.a" 2>&1)

# The package must be a GCC-free toolchain input: every object in the bundled
# libc, the unwinder, and the compiler-rt builtins was compiled by the shipped
# clang, not by GCC (Alpine's musl-dev archives are GCC-built).
section "Bundled runtimes are GCC-free"
no_gcc lib/musl/libc.a "${TC}/lib/musl/libc.a"
for obj in crt1.o rcrt1.o Scrt1.o crti.o crtn.o; do
    no_gcc "lib/musl/${obj}" "${TC}/lib/musl/${obj}"
done
no_gcc lib/libunwind.a "${TC}/lib/libunwind.a"
no_gcc "libclang_rt.builtins-${LLVM_ARCH}.a" "${TC}/lib/clang/${MAJOR}/lib/linux/libclang_rt.builtins-${LLVM_ARCH}.a"
no_gcc "libclang_rt.builtins-${OTHER_ARCH}.a" "${TC}/lib/clang/${MAJOR}/lib/linux/libclang_rt.builtins-${OTHER_ARCH}.a"

section "Runtime paths and frame-registration imports"
if found=$(cd "$TC" && find lib/musl "lib/clang/${MAJOR}/lib/linux" -type f \( -name '*.a' -o -name '*.o' \)); then
    sorted=$(LC_ALL=C sort <<<"$found")
    for rel in lib/libc++.a lib/libc++abi.a lib/libc++experimental.a lib/libunwind.a $sorted; do
        if out=$("${TC}/bin/llvm-strings" -a "${TC}/${rel}" 2>&1); then
            paths=$(grep -F '/work/' <<<"$out"); rc=$?
            case "$rc" in
                0) fail "${rel} records build paths"; LC_ALL=C sort -u <<<"$paths" | head -5 | indent ;;
                1) pass "${rel} records no build paths" ;;
                *) fail "could not search ${rel} strings (grep exit ${rc})" ;;
            esac
        else
            fail "could not inspect ${rel} strings: $out"
        fi
    done
else
    fail "could not list runtime archives and objects: $found"
fi
for arch in "$LLVM_ARCH" "$OTHER_ARCH"; do
    for name in crtbegin crtend; do
        crt="${TC}/lib/clang/${MAJOR}/lib/linux/clang_rt.${name}-${arch}.o"
        if out=$("${TC}/bin/llvm-nm" --undefined-only "$crt" 2>&1); then
            lacks "${name}-${arch} does not import __register_frame_info" "$out" '__register_frame_info'
            lacks "${name}-${arch} does not import __deregister_frame_info" "$out" '__deregister_frame_info'
        else
            fail "could not inspect ${name}-${arch} symbols: $out"
        fi
    done
done

# -- tools start and identify themselves -------------------------------------------
section "Tools"
check "clang primary help footer and output streams" env TMPDIR="$WORK" bash "${TESTS}/clang-help.sh" "$CLANG"
check "clang++ primary help footer and output streams" env TMPDIR="$WORK" bash "${TESTS}/clang-help.sh" "${TC}/bin/clang++"
out=$("$CLANG" --version 2>&1)
contains "clang reports version ${LLVM_VERSION}" "$out" "clang version ${LLVM_VERSION}"
contains "clang defaults to a musl target" "$out" "Target: ${LLVM_ARCH}-unknown-linux-musl"
contains "clang runs from the relocated prefix" "$out" "InstalledDir: ${TC}/bin"
contains "clang picks up its config file" "$out" "Configuration file: ${TC}/bin/clang.cfg"
contains "clang picks up the package target's config file" "$out" "Configuration file: ${TC}/bin/${LLVM_ARCH}-unknown-linux-musl.cfg"
out=$("${TC}/bin/ld.lld" --version 2>&1)
contains "ld.lld reports version ${LLVM_VERSION}" "$out" "LLD ${LLVM_VERSION}"
for tool in clang ld.lld; do
    stack=$("$READELF" -lW "${TC}/bin/${tool}" | awk '$1 == "GNU_STACK" { print $6 }')
    if [ "$((stack))" -ge 8388608 ]; then pass "${tool} asks musl for an 8 MiB thread stack"
    else fail "${tool} thread stack is ${stack:-unset}; musl's 128 KiB default overflows lld's ThinLTO backends"; fi
done
for tool in clang ld.lld; do
    out=$(MIMALLOC_VERBOSE=1 "${TC}/bin/${tool}" --version 2>&1)
    contains "${tool} allocates through mimalloc, not musl's malloc" "$out" "mimalloc: process init"
done
for tool in llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-ranlib llvm-readelf llvm-readobj llvm-size llvm-strings \
            llvm-strip llvm-symbolizer; do
    if out=$("${TC}/bin/${tool}" --version 2>&1); then contains "${tool} reports LLVM ${LLVM_VERSION}" "$out" "${LLVM_VERSION}"
    else fail "${tool} --version"; printf '%s\n' "$out" | indent; fi
done
# Both compiled-in musl backends, without a non-native sysroot, and the BPF
# backend for freestanding eBPF objects.
for pair in "${TRIPLE}:${MACHINE}" "${OTHER_TRIPLE}:${OTHER_MACHINE}"; do
    triple="${pair%%:*}" machine="${pair##*:}"
    obj="${WORK}/backend-${triple}.o"
    if out=$("$CLANG" --target="$triple" -ffreestanding -nostdinc -O2 -c "${TESTS}/probe/backend.c" -o "$obj" 2>&1); then
        contains "compile for ${triple}" "$("$READELF" -h "$obj" 2>&1)" "$machine"
    else fail "compile for ${triple}"; printf '%s\n' "$out" | indent; fi
done
bpf_obj="${WORK}/backend-bpf.o"
if out=$("$CLANG" --target=bpf -ffreestanding -nostdinc -O2 -c "${TESTS}/probe/backend.c" -o "$bpf_obj" 2>&1); then
    contains "compile for bpf" "$("$READELF" -h "$bpf_obj" 2>&1)" "BPF"
    check "llvm-objdump disassembles the BPF object" "${TC}/bin/llvm-objdump" -d "$bpf_obj"
else fail "compile for bpf"; printf '%s\n' "$out" | indent; fi

# -- driver defaults --------------------------------------------------------------
section "Driver defaults (no options besides the target)"
cat > "${WORK}/probe.cpp" <<'EOF'
int main() {}
EOF
plan=$("$CLANGXX" "${COMMON[@]}" -### "${WORK}/probe.cpp" -o "${WORK}/probe" 2>&1)
contains "resource directory is inside the package" "$("$CLANG" -print-resource-dir)" "$RES"
contains "libc++ headers come from the package" "$plan" "\"${TC}/bin/../include/c++/v1\""
contains "linker is the package's ld.lld" "$plan" "\"${TC}/bin/ld.lld\""
contains "libc++ is the default C++ library" "$plan" '"-lc++"'
contains "clang++ links the bundled unwinder by default" "$plan" '"-lunwind"'
contains "compiler-rt builtins are the default runtime" "$plan" "\"${BUILTINS}\""
contains "compiler-rt startup files are used" "$plan" "\"${RES}/lib/linux/clang_rt.crtbegin-${LLVM_ARCH}.o\""
contains "startup files end with compiler-rt's" "$plan" "\"${RES}/lib/linux/clang_rt.crtend-${LLVM_ARCH}.o\""
contains "musl startup object comes from the package" "$plan" "\"${TC}/bin/../lib/musl/Scrt1.o\""
contains "crti.o comes from the package" "$plan" "\"${TC}/bin/../lib/musl/crti.o\""
contains "crtn.o comes from the package" "$plan" "\"${TC}/bin/../lib/musl/crtn.o\""
contains "package lib/ is on the library path" "$plan" "\"-L${TC}/bin/../lib\""
contains "package lib/musl/ is on the library path" "$plan" "\"-L${TC}/bin/../lib/musl\""
lacks "no libstdc++" "$plan" "stdc++"
lacks "no libgcc" "$plan" "-lgcc"
lacks "no GCC installation" "$plan" "/usr/lib/gcc"
printf 'int main(void) { return 0; }\n' > "${WORK}/probe.c"
c_plan=$("$CLANG" "${COMMON[@]}" -### "${WORK}/probe.c" -o "${WORK}/probe" 2>&1)
lacks "clang links no unwinder by default" "$c_plan" '"-lunwind"'

# -- programs that compile, link, and run ------------------------------------------
# build_run <name> <expected-file> <compiler> <args...>: build, run natively, and
# compare stdout. Output of failing steps is shown; nothing is discarded.
build_run() {
    local name="$1" expected="$2" driver="$3" out actual rc
    shift 3
    local exe="${WORK}/${name}"
    if ! out=$("$driver" "$@" -o "$exe" 2>&1); then fail "${name}: build"; printf '%s\n' "$out" | indent; return 1; fi
    [ -z "$out" ] || printf '  note: %s build output:\n%s\n' "$name" "$(printf '%s\n' "$out" | indent)"
    actual=$("$exe" 2>"${exe}.stderr"); rc=$?
    if [ "$rc" -ne 0 ]; then fail "${name}: run exited ${rc}"; { printf '%s\n' "$actual"; cat "${exe}.stderr"; } | indent; return 1; fi
    if diff -u "$expected" <(printf '%s\n' "$actual") >"${exe}.diff"; then pass "${name}: builds, runs, output matches"; else
        fail "${name}: unexpected output"; indent < "${exe}.diff"; return 1; fi
}

# expect_linkage <name> dynamic|static: the produced executable's ELF shape.
expect_linkage() {
    local exe="${WORK}/$1" info interp needed
    info=$("$READELF" -h -l -d "$exe" 2>&1)
    interp=$(elf_field "$info" 's/.*Requesting program interpreter: \(.*\)\]/\1/p')
    needed=$(sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' <<<"$info" | sort | tr '\n' ' ')
    if [ "$2" = dynamic ]; then
        if [ "$interp" = "$MUSL_INTERP" ] && [ "$needed" = "${MUSL_SONAME} " ]; then pass "$1: dynamic, musl only"; else
            fail "$1: expected dynamic musl; interpreter='${interp}' needed='${needed}'"; fi
    else
        if [ -z "$interp" ] && [ -z "$needed" ]; then pass "$1: fully static"; else
            fail "$1: expected static; interpreter='${interp}' needed='${needed}'"; fi
    fi
}

# The explicit invocation documented in the README.
DOCUMENTED=(-stdlib=libc++ --unwindlib=libunwind -cxx-isystem "${TC}/include/c++/v1" -L "${TC}/lib" -lc++abi -lunwind)
# Every default spelled out.
EXPLICIT=(-stdlib=libc++ --rtlib=compiler-rt --unwindlib=libunwind -fuse-ld=lld)

section "C programs"
build_run c-default "${TESTS}/c/hello.expected" "$CLANG" "${COMMON[@]}" -O2 "${TESTS}/c/hello.c" && expect_linkage c-default dynamic
build_run c-static "${TESTS}/c/hello.expected" "$CLANG" "${COMMON[@]}" -O2 -static "${TESTS}/c/hello.c" && expect_linkage c-static static
build_run c-static-pie "${TESTS}/c/hello.expected" "$CLANG" "${COMMON[@]}" -O2 -static-pie "${TESTS}/c/hello.c" && expect_linkage c-static-pie static
build_run c-explicit "${TESTS}/c/hello.expected" "$CLANG" "${COMMON[@]}" -O2 --rtlib=compiler-rt -fuse-ld=lld "${TESTS}/c/hello.c"
# No options at all: the compiler's own target and sysroot search.
build_run c-bare "${TESTS}/c/hello.expected" "$CLANG" -O2 "${TESTS}/c/hello.c"
# hello.c divides unsigned __int128, so these links pulled compiler-rt builtins
# and the bundled libc; the container's musl-dev archives are GCC-built.
for exe in c-default c-static c-static-pie c-explicit c-bare; do
    no_gcc "$exe" "${WORK}/${exe}"
done

section "C++ programs (libc++, libc++abi, libunwind, compiler-rt)"
# A C++ program that needs no unwinding links with the default config alone.
printf 'plain C++\n' > "${WORK}/plain.expected"
cat > "${WORK}/plain.cpp" <<'EOF'
#include <cstdio>
int main() { std::printf("plain C++\n"); return 0; }
EOF
build_run cxx-plain "${WORK}/plain.expected" "$CLANGXX" "${WORK}/plain.cpp" && expect_linkage cxx-plain dynamic
no_gcc cxx-plain "${WORK}/cxx-plain"
build_run cxx-default "${TESTS}/cxx/features.expected" "$CLANGXX" "${COMMON[@]}" "${CXXFLAGS[@]}" "${TESTS}/cxx/features.cpp" &&
    expect_linkage cxx-default dynamic
build_run cxx-static "${TESTS}/cxx/features.expected" "$CLANGXX" "${COMMON[@]}" "${CXXFLAGS[@]}" -static "${TESTS}/cxx/features.cpp" &&
    expect_linkage cxx-static static
build_run cxx-explicit "${TESTS}/cxx/features.expected" "$CLANGXX" "${COMMON[@]}" "${CXXFLAGS[@]}" "${EXPLICIT[@]}" "${TESTS}/cxx/features.cpp"
build_run cxx-documented "${TESTS}/cxx/features.expected" "$CLANGXX" "${COMMON[@]}" "${CXXFLAGS[@]}" "${DOCUMENTED[@]}" "${TESTS}/cxx/features.cpp"
build_run cxx-documented-static "${TESTS}/cxx/features.expected" "$CLANGXX" "${COMMON[@]}" "${CXXFLAGS[@]}" -static "${DOCUMENTED[@]}" "${TESTS}/cxx/features.cpp"
build_run cxx-bare "${TESTS}/cxx/features.expected" "$CLANGXX" "${CXXFLAGS[@]}" "${TESTS}/cxx/features.cpp"
build_run cxx-O0 "${TESTS}/cxx/features.expected" "$CLANGXX" "${COMMON[@]}" -std=c++20 -O0 -g "${TESTS}/cxx/features.cpp"
# Found through PATH, the way users invoke it.
build_run cxx-path "${TESTS}/cxx/features.expected" env PATH="${TC}/bin:${PATH}" clang++ "${COMMON[@]}" "${CXXFLAGS[@]}" "${TESTS}/cxx/features.cpp"

section "Static links against a headers-only sysroot"
HEADERS_ONLY="${WORK}/headers-only"
mkdir -p "${HEADERS_ONLY}/usr"
ln -s /usr/include "${HEADERS_ONLY}/usr/include"
ISOLATED=(--target="$TRIPLE" --sysroot="$HEADERS_ONLY")
build_run cxx-static-headers-only "${TESTS}/cxx/features.expected" "$CLANGXX" "${ISOLATED[@]}" "${CXXFLAGS[@]}" -static "${TESTS}/cxx/features.cpp" &&
    expect_linkage cxx-static-headers-only static
printf 'unwound\n' > "${WORK}/unwind.expected"
cat > "${WORK}/unwind.c" <<'EOF'
#include <stdio.h>
#include <unwind.h>
static _Unwind_Reason_Code visit(struct _Unwind_Context *context, void *count) {
    (void)context;
    ++*(int *)count;
    return _URC_NO_REASON;
}
int main(void) {
    int frames = 0;
    _Unwind_Backtrace(visit, &frames);
    puts(frames > 0 ? "unwound" : "no frames");
    return 0;
}
EOF
build_run c-static-unwind-headers-only "${WORK}/unwind.expected" "$CLANG" "${ISOLATED[@]}" -O2 -static --unwindlib=libunwind "${WORK}/unwind.c" &&
    expect_linkage c-static-unwind-headers-only static

section "Links for other targets against a consumer sysroot"
# A consumer linking the other architecture, or a glibc triple, supplies its own
# sysroot; the package supplies the linker and compiler-rt. The stand-in sysroot
# holds only startup objects and an empty libc, so the links cannot run here, but
# every object the driver adds is visible in the plan and the result. cross.c
# divides unsigned __int128, which needs compiler-rt's builtins on both targets.
cat > "${WORK}/cross.c" <<'EOF'
unsigned long long quotient(unsigned __int128 n, unsigned __int128 d) { return (unsigned long long)(n / d); }
int main(void) { return (int)quotient((unsigned __int128)1 << 100, 3); }
EOF
cat > "${WORK}/cross-start.c" <<'EOF'
int main(void);
void _start(void) { main(); for (;;) {} }
EOF
for triple in "${OTHER_ARCH}-unknown-linux-musl" "${OTHER_ARCH}-unknown-linux-gnu" "${LLVM_ARCH}-unknown-linux-gnu"; do
    case "$triple" in "${OTHER_ARCH}"-*) machine=$OTHER_MACHINE arch=$OTHER_ARCH ;; *) machine=$MACHINE arch=$LLVM_ARCH ;; esac
    sysroot="${WORK}/sysroot-${triple}"
    mkdir -p "${sysroot}/usr/lib"
    if ! out=$("$CLANG" --target="$triple" -ffreestanding -nostdinc -O2 -c "${WORK}/cross-start.c" -o "${sysroot}/usr/lib/crt1.o" 2>&1 &&
        printf '' | "$CLANG" --target="$triple" -x c -c - -o "${sysroot}/usr/lib/crti.o" 2>&1 &&
        cp "${sysroot}/usr/lib/crti.o" "${sysroot}/usr/lib/crtn.o" &&
        "${TC}/bin/llvm-ar" rc "${sysroot}/usr/lib/libc.a" 2>&1); then
        fail "${triple}: stand-in sysroot"; printf '%s\n' "$out" | indent; continue
    fi
    flags=(--target="$triple" --sysroot="$sysroot" -ffreestanding -nostdinc -O2 -static)
    plan=$("$CLANG" "${flags[@]}" -### "${WORK}/cross.c" -o "${WORK}/cross-${triple}" 2>&1)
    lacks "${triple}: no package musl paths in the link" "$plan" "/lib/musl"
    contains "${triple}: crt1.o comes from the consumer sysroot" "$plan" "\"${sysroot}/usr/lib/crt1.o\""
    contains "${triple}: compiler-rt builtins for ${arch}" "$plan" "\"${RES}/lib/linux/libclang_rt.builtins-${arch}.a\""
    contains "${triple}: compiler-rt crtbegin for ${arch}" "$plan" "\"${RES}/lib/linux/clang_rt.crtbegin-${arch}.o\""
    lacks "${triple}: no libgcc" "$plan" "-lgcc"
    if out=$("$CLANG" "${flags[@]}" "${WORK}/cross.c" -o "${WORK}/cross-${triple}" 2>&1); then
        contains "${triple}: links a ${machine} executable" "$("$READELF" -h "${WORK}/cross-${triple}" 2>&1)" "$machine"
    else fail "${triple}: link"; printf '%s\n' "$out" | indent; fi
done

# -- ThinLTO ----------------------------------------------------------------------
section "ThinLTO (multi-translation-unit)"
lto_sources=(lto_main.cpp lto_math.cpp lto_text.cpp)
lto_compile() {  # <dir> <extra flags...>: compile the three TUs
    local dir="$1"
    shift
    mkdir -p "$dir"
    for src in "${lto_sources[@]}"; do
        "$CLANGXX" "${COMMON[@]}" -std=c++20 -O2 "$@" -c "${TESTS}/lto/${src}" -o "${dir}/${src%.cpp}.o" || return 1
    done
}
main_calls_math() {  # does main's disassembly mention scale_and_offset? (exe)
    local text
    text=$("${TC}/bin/llvm-objdump" -d --no-show-raw-insn --disassemble-symbols=main "$1") || return 2
    grep -q scale_and_offset <<<"$text"
}
for mode in dynamic static; do
    dir="${WORK}/lto-${mode}"
    flags=(-flto=thin)
    linkflags=(-flto=thin -Rpass=inline)
    [ "$mode" = static ] && linkflags+=(-static)
    if ! out=$(lto_compile "$dir" "${flags[@]}" 2>&1); then fail "lto-${mode}: compile"; printf '%s\n' "$out" | indent; continue; fi
    magic=$(od -An -tx1 -N4 "${dir}/lto_math.o" | tr -d ' \n')
    verdict "lto-${mode}: objects are bitcode (magic ${magic})" test "$magic" = "4243c0de"
    if ! out=$("$CLANGXX" "${COMMON[@]}" "${linkflags[@]}" "${dir}"/*.o -o "${dir}/app" 2>&1); then
        fail "lto-${mode}: link"; printf '%s\n' "$out" | indent; continue; fi
    contains "lto-${mode}: ThinLTO inlined across translation units" "$out" "scale_and_offset"
    actual=$("${dir}/app" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && [ "$actual" = "$(cat "${TESTS}/lto/lto.expected")" ]; then pass "lto-${mode}: runs, output matches"; else
        fail "lto-${mode}: run exited ${rc}: ${actual}"; fi
    main_calls_math "${dir}/app"; rc=$?
    case "$rc" in
        0) fail "lto-${mode}: main still refers to scale_and_offset" ;;
        1) pass "lto-${mode}: main no longer refers to scale_and_offset" ;;
        *) fail "lto-${mode}: could not disassemble main" ;;
    esac
done
# Control: without LTO the call survives, so the check above can fail.
if lto_compile "${WORK}/nolto" && "$CLANGXX" "${COMMON[@]}" "${WORK}"/nolto/*.o -o "${WORK}/nolto/app" 2>&1 &&
   main_calls_math "${WORK}/nolto/app"; then pass "control: without LTO main calls scale_and_offset"; else fail "control build without LTO"; fi

# -- LLVM utilities and zlib ------------------------------------------------------
section "LLVM utilities"
u="${WORK}/util"
mkdir -p "$u"
if out=$("$CLANG" "${COMMON[@]}" -g -O0 -c "${TESTS}/c/hello.c" -o "${u}/hello.o" 2>&1); then pass "compile with debug info"; else
    fail "compile with debug info"; printf '%s\n' "$out" | indent; fi
contains "llvm-nm lists main" "$("${TC}/bin/llvm-nm" "${u}/hello.o" 2>&1)" " T main"
contains "llvm-objdump disassembles main" "$("${TC}/bin/llvm-objdump" -d "${u}/hello.o" 2>&1)" "<main>:"
contains "llvm-readobj reads the object" "$("${TC}/bin/llvm-readobj" --file-headers "${u}/hello.o" 2>&1)" "Format: elf64"
check "llvm-objcopy copies an object" "${TC}/bin/llvm-objcopy" "${u}/hello.o" "${u}/copy.o"

# zlib: compress with objcopy, then make lld and llvm-symbolizer actually read it.
check "llvm-objcopy compresses debug sections (zlib)" "${TC}/bin/llvm-objcopy" --compress-debug-sections=zlib "${u}/hello.o" "${u}/hello.gz.o"
debug_info_flags() { "$READELF" -SW "$1" | grep -E '\] \.debug_info '; }  # section header line
compressed() { [[ "$(debug_info_flags "$1")" =~ [[:space:]]C[[:space:]] ]]; }
verdict ".debug_info is stored compressed" compressed "${u}/hello.gz.o"
check "llvm-objcopy decompresses debug sections" "${TC}/bin/llvm-objcopy" --decompress-debug-sections "${u}/hello.gz.o" "${u}/hello.plain.o"
if [ -n "$(debug_info_flags "${u}/hello.plain.o")" ] && ! compressed "${u}/hello.plain.o"; then pass "decompressed object is plain"; else
    fail "decompressed object is missing .debug_info or still compressed"; fi
symbolize() {  # <exe>: file:line of main
    local addr
    addr=$("${TC}/bin/llvm-nm" "$1" | awk '$3 == "main" { print "0x" $1 }')
    "${TC}/bin/llvm-symbolizer" --obj="$1" "$addr"
}
if out=$("$CLANG" "${COMMON[@]}" "${u}/hello.gz.o" -o "${u}/from-compressed" 2>&1); then
    contains "lld links compressed debug input; symbolizer resolves main to hello.c" "$(symbolize "${u}/from-compressed")" "hello.c"
else fail "lld link of a compressed-debug object"; printf '%s\n' "$out" | indent; fi
if out=$("$CLANG" "${COMMON[@]}" -g -gz=zlib "${TESTS}/c/hello.c" -Wl,--compress-debug-sections=zlib -o "${u}/gz-output" 2>&1); then
    verdict "lld wrote compressed debug sections" compressed "${u}/gz-output"
    contains "llvm-symbolizer reads zlib-compressed debug info" "$(symbolize "${u}/gz-output")" "hello.c"
else fail "-gz=zlib compile and link"; printf '%s\n' "$out" | indent; fi

# strip, strings, size on a linked executable
"$CLANG" "${COMMON[@]}" -g "${TESTS}/c/hello.c" -o "${u}/hello" 2>&1 | indent
contains "llvm-strings finds text in the executable" "$("${TC}/bin/llvm-strings" "${u}/hello")" "hello from C"
contains "llvm-size reports sections" "$("${TC}/bin/llvm-size" "${u}/hello")" "text"
check "llvm-strip strips an executable" "${TC}/bin/llvm-strip" --strip-all "${u}/hello" -o "${u}/hello.stripped"
verdict "stripped executable is smaller" test "$(wc -c < "${u}/hello.stripped" | tr -d ' ')" -lt "$(wc -c < "${u}/hello" | tr -d ' ')"
if out=$("${u}/hello.stripped" 2>&1); then pass "stripped executable still runs"; else fail "stripped executable failed"; printf '%s\n' "$out" | indent; fi

# archives: create, index, and link against one
cat > "${u}/lib.c" <<'EOF'
int from_archive(void) { return 42; }
EOF
cat > "${u}/use.c" <<'EOF'
int from_archive(void);
int main(void) { return from_archive() == 42 ? 0 : 1; }
EOF
"$CLANG" "${COMMON[@]}" -c "${u}/lib.c" -o "${u}/lib.o" && "$CLANG" "${COMMON[@]}" -c "${u}/use.c" -o "${u}/use.o"
check "llvm-ar creates an archive" "${TC}/bin/llvm-ar" rc "${u}/libfoo.a" "${u}/lib.o"
check "llvm-ranlib indexes it" "${TC}/bin/llvm-ranlib" "${u}/libfoo.a"
contains "archive has a symbol index" "$("${TC}/bin/llvm-nm" --print-armap "${u}/libfoo.a" 2>&1)" "from_archive in lib.o"
if out=$("$CLANG" "${COMMON[@]}" "${u}/use.o" -L"$u" -lfoo -o "${u}/use" 2>&1) && "${u}/use"; then pass "link against the archive and run"; else
    fail "link against the archive"; printf '%s\n' "$out" | indent; fi

# -- libclang ---------------------------------------------------------------------
section "libclang"
if out=$("$CLANG" "${COMMON[@]}" -I"${TC}/include" "${TESTS}/libclang/parse.c" -L"${TC}/lib" -lclang \
        -Wl,-rpath,"${TC}/lib" -o "${WORK}/parse-client" 2>&1); then
    actual=$("${WORK}/parse-client" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && [ "$actual" = "$(cat "${TESTS}/libclang/parse.expected")" ]; then pass "libclang client parses a translation unit with a resource header"; else
        fail "libclang client (exit ${rc})"; printf '%s\n' "$actual" | indent; fi
else fail "build libclang client"; printf '%s\n' "$out" | indent; fi

# -- purity -----------------------------------------------------------------------
section "Development package extraction"
if out=$(tar -xf "$DEV_TARBALL" -C "$TC" --strip-components=1 2>&1); then pass "extracted the development package over it"; else
    fail "extract development package"; printf '%s\n' "$out" | indent; echo "Validation FAILED" >&2; exit 1; fi
section "purity: no glibc or GNU runtime anywhere in either package"
check "every ELF file and archive is musl-only and GCC-free" bash "$PURITY" "$TC" "$LLVM_ARCH"

# -- development package ----------------------------------------------------------
section "development package"
LLVM_CONFIG="${TC}/bin/llvm-config"
if out=$("$LLVM_CONFIG" --version 2>&1) && [ "$out" = "${LLVM_VERSION}" ]; then pass "llvm-config reports ${LLVM_VERSION}"; else
    fail "llvm-config --version"; printf '%s\n' "$out" | indent; fi
contains "llvm-config reports the relocated prefix" "$("$LLVM_CONFIG" --prefix 2>&1)" "$TC"
if out=$("$LLVM_CONFIG" --targets-built 2>&1) &&
        inventory=$(printf '%s\n' "$out" | tr ' ' '\n' | LC_ALL=C sort | xargs) &&
        [ "$inventory" = 'AArch64 BPF WebAssembly X86' ]; then
    pass "llvm-config reports the required backend inventory"
else
    fail "unexpected LLVM backend inventory: $out"
fi
if out=$(printf 'int answer(void) { return 42; }\n' |
        "$CLANG" --target=riscv64-unknown-linux-musl -x c -c - -o "${WORK}/excluded.o" 2>&1); then
    fail "Clang compiled an object for excluded backend RISCV"
elif [ -e "${WORK}/excluded.o" ]; then
    fail "Clang left an object after rejecting excluded backend RISCV"
else
    contains "Clang rejects excluded backend RISCV at code generation" "$out" 'No available targets are compatible with triple "riscv64'
fi
d="${WORK}/llvm-client"
mkdir -p "$d"
cat > "${d}/main.cpp" <<'CPP'
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/Verifier.h>
#include <llvm/Support/raw_ostream.h>

int main() {
    llvm::LLVMContext context;
    llvm::Module module("purity", context);
    llvm::IRBuilder<> builder(context);
    auto *type = llvm::FunctionType::get(builder.getInt32Ty(), false);
    auto *function = llvm::Function::Create(type, llvm::Function::ExternalLinkage, "answer", module);
    builder.SetInsertPoint(llvm::BasicBlock::Create(context, "entry", function));
    builder.CreateRet(builder.getInt32(42));
    if (llvm::verifyModule(module, &llvm::errs())) return 1;
    module.print(llvm::outs(), nullptr);
    return 0;
}
CPP
# shellcheck disable=SC2046
if out=$("$CLANGXX" "${COMMON[@]}" $("$LLVM_CONFIG" --cxxflags) "${d}/main.cpp" \
        $("$LLVM_CONFIG" --ldflags --libs core support --system-libs) -o "${d}/llvm-client" 2>&1); then
    actual=$("${d}/llvm-client" 2>&1); rc=$?
    if [ "$rc" -eq 0 ] && grep -qF 'ret i32 42' <<<"$actual"; then pass "a libc++ program links the LLVM libraries and builds IR"; else
        fail "LLVM client (exit ${rc})"; printf '%s\n' "$actual" | indent; fi
    check "the LLVM client is musl-only and GCC-free" bash "$PURITY" "$d" "$LLVM_ARCH" "${TC}/bin"
else fail "build LLVM client"; printf '%s\n' "$out" | indent; fi

# -- development SDK: Clang and LLD C++ interfaces ------------------------------
section "development SDK: Clang and LLD C++ interfaces"
sdk_src="${TESTS}/sdk/clang-lld-api.cpp"
if [ ! -f "$sdk_src" ]; then
    fail "installed SDK fixture is absent"
else
    sdk_archives=$(cd "${TC}/lib" && printf '%s\n' libclang*.a liblld*.a |
        sed "s|^|${TC}/lib/|" | LC_ALL=C sort | tr '\n' ' ')
    # shellcheck disable=SC2046
    if out=$("$CLANGXX" "${COMMON[@]}" $("$LLVM_CONFIG" --cxxflags) "$sdk_src" \
            -Wl,--start-group $sdk_archives $("$LLVM_CONFIG" --libs --link-static) -Wl,--end-group \
            $("$LLVM_CONFIG" --system-libs --link-static) -o "${d}/sdk-client" 2>&1); then
        actual=$("${d}/sdk-client" 2>&1); rc=$?
        if [ "$rc" -eq 0 ] && [ "$actual" = "clang and lld C++ interfaces available" ]; then
            pass "a client compiles and links against Clang's C++ API and LLD libraries"
        else
            fail "Clang/LLD SDK client (exit ${rc})"; printf '%s\n' "$actual" | indent
        fi
        check "the SDK client is musl-only and GCC-free" bash "$PURITY" "$d" "$LLVM_ARCH" "${TC}/bin"
    else fail "build Clang/LLD SDK client"; printf '%s\n' "$out" | indent; fi
fi

echo
echo "=== Validation of ${LLVM_VERSION} ${LLVM_ARCH}: ${passed} passed, ${failed} failed ==="
[ "$failed" -eq 0 ] || { echo "Validation FAILED" >&2; exit 1; }
