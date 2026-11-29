#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/Verifier.h>
#include <llvm/Support/raw_ostream.h>

int main() {
    llvm::LLVMContext context;
    llvm::Module module("sdk", context);
    llvm::IRBuilder<> builder(context);
    auto *type = llvm::FunctionType::get(builder.getInt32Ty(), false);
    auto *function = llvm::Function::Create(type, llvm::Function::ExternalLinkage, "answer", module);
    builder.SetInsertPoint(llvm::BasicBlock::Create(context, "entry", function));
    builder.CreateRet(builder.getInt32(42));
    if (llvm::verifyModule(module, &llvm::errs())) return 1;
    module.print(llvm::outs(), nullptr);
}
