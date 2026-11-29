Prefix: LLVM
Next: 3

# Open work

### LLVM-2 · P3 · Darwin package ships clang without compiler-rt builtins

- **Area:** Packaging
- **Where:** cmake/llvm-darwin-distribution.cmake; scripts/build-darwin.sh (branch zig-darwin-sdk)
- **Problem:** The aarch64-apple-darwin package builds clang, lld and the LLVM tools but no compiler-rt, so lib/clang/23/lib/darwin/libclang_rt.osx.a is absent. Programs whose links need builtins clang does not inline, such as __isPlatformVersionAtLeast for @available or some 128-bit and float conversion helpers, fail to link with the shipped clang. Zig is unaffected because it builds compiler-rt from its own sources for user programs.
- **Recommendation:** Build compiler-rt builtins for darwin arm64 with the shipped clang against the recorded SDK and deployment target, install them into the resource directory, and add a validate-darwin.sh link fixture that needs a builtin.
- **Fix with:** root-cause
- **Effort:** S

