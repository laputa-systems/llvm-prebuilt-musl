// Installed-SDK fixture: compile and link against Clang's internal C++ API and
// the LLD libraries, which the C API and the lld executable do not replace.
#include "clang/Basic/DiagnosticOptions.h"
#include "clang/Frontend/ASTUnit.h"
#include "lld/Common/Driver.h"
#include "llvm/Support/raw_ostream.h"

int main() {
    clang::DiagnosticOptions options;
    clang::ShowColorsKind colors = options.getShowColors();
    lld::Result (*driver)(llvm::ArrayRef<const char *>, llvm::raw_ostream &,
                          llvm::raw_ostream &, llvm::ArrayRef<lld::DriverDef>) = &lld::lldMain;
    lld::Flavor flavor = lld::Gnu;
    (void)options;
    (void)colors;
    (void)driver;
    (void)flavor;
    llvm::outs() << "clang and lld C++ interfaces available\n";
    return 0;
}
