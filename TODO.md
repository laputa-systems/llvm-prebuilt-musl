Prefix: LLVM
Next: 4

# Open work

### LLVM-2 · P3 · Darwin package ships clang without compiler-rt builtins

- **Area:** Packaging
- **Where:** cmake/llvm-darwin-distribution.cmake; scripts/build-darwin.sh (branch zig-darwin-sdk)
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

