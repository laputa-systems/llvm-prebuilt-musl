Prefix: LLVM
Next: 6

# Open work

### LLVM-4 · P2 · Package ships no musl headers, so clang needs a host musl-dev

- **Area:** Packaging
- **Where:** scripts/build.sh (build_musl, write_driver_config); docs/design.md
- **Problem:** The package bundles musl 1.2.6's libc.a and startup objects but no headers, so the owned clang compiles C only where the host supplies musl headers. On Debian and Ubuntu the only source is musl-dev, which depends on gcc-<arch>-linux-gnu, so a glibc host cannot use the owned clang without installing GCC. Reproduced in debian:13 with release-074de1d2: `clang hello.c` fails with 'stdio.h' file not found; consumers (stuff scripts/setup-dev, joshuarli/ctrs, joshuarli/img; fleet ticket STUF-126) work around it by running musl's `make install-headers` from the pinned tarball and wrapping cc with -isystem.
- **Recommendation:** Install the bundled musl's headers (make install-headers from the same source) into the package, e.g. lib/musl/include, and add -isystem <CFGDIR>/../lib/musl/include to <arch>-unknown-linux-musl.cfg so the headers always match the linked libc.a; validate by compiling and running a C program in a debian:13 container with only the `musl` package installed. Consider also shipping a musl-linked shared libunwind under the libgcc_s.so.1 soname, which musl-hosted rustc needs on non-Alpine hosts.
- **Fix with:** none
- **Effort:** M

### LLVM-2 · P3 · Darwin package ships clang without compiler-rt builtins

- **Area:** Packaging
- **Where:** cmake/llvm-darwin-distribution.cmake; scripts/build-darwin.sh
- **Problem:** The aarch64-apple-darwin package builds clang, lld and the LLVM tools but no compiler-rt, so lib/clang/23/lib/darwin/libclang_rt.osx.a is absent. Programs whose links need builtins clang does not inline, such as __isPlatformVersionAtLeast for @available or some 128-bit and float conversion helpers, fail to link with the shipped clang. Zig is unaffected because it builds compiler-rt from its own sources for user programs.
- **Recommendation:** Build compiler-rt builtins for darwin arm64 with the shipped clang against the recorded SDK and deployment target, install them into the resource directory, and add a validate-darwin.sh link fixture that needs a builtin.
- **Fix with:** root-cause
- **Effort:** S

### LLVM-3 · P3 · Linux packages ship no static libomp for OpenMP consumers

- **Area:** Packaging
- **Where:** scripts/build.sh (runtimes, LLVM_ENABLE_RUNTIMES); scripts/check-purity.sh
- **Problem:** The musl packages build compiler-rt, libc++, libc++abi and libunwind but not the openmp runtime, so the shipped clang accepts -fopenmp yet no libomp.a exists to link. A consumer that wants OpenMP must link GCC's libgomp, which the fleet's binary contracts reject, or build without OpenMP. python-build's wheel lane hit this with sentencepiece 0.2.3, whose setup.py links -lgomp -fopenmp on Linux: it now builds without OpenMP (wheels/patches/sentencepiece-0.2.3-without-openmp.patch), so its unigram trainer's libsais suffix-array construction runs single-threaded.
- **Recommendation:** Build the openmp runtime with the shipped runtimes and LIBOMP_ENABLE_SHARED=OFF, install libomp.a and omp.h into the package, extend check-purity to cover it, and add a validation fixture that compiles a -fopenmp program statically against musl and runs it on several threads. Then python-build can drop the sentencepiece patch and link libomp.
- **Fix with:** root-cause
- **Effort:** M

### LLVM-5 · P3 · Terminal version output omits the maintainer footer

- **Area:** Owned-tool CLI
- **Where:** `patches/0002-clang-primary-help-footer.patch`; `tests/clang-help.sh`; https://github.com/joshuarli/usr/blob/728d4a2b/dotfiles/base/.agents/standards/design-cli.md#owned-tools
- **Problem:** `clang --version` prints its version without the maintainer footer that the owned-tool contract asks for on a terminal. Compiler wrappers and build systems parse this output, so only a terminal may see the footer.
- **Recommendation:** On a terminal, end the version output with the maintainer footer once. Keep the redirected output as it is, because scripts read it. Test both on a PTY and redirected.
- **Acceptance:** A PTY test and a redirected test cover the version output, and the next release prints it.
- **Fix with:** none
- **Effort:** S

