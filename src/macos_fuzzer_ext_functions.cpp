// libFuzzer's Darwin implementation normally finds application hooks with
// dlsym, which needs a linker export-dynamic flag Roc does not provide. Keep
// the upstream interceptor support and bind the standalone runner hooks
// directly instead.
#include "FuzzerExtFunctions.h"

extern "C" {
int LLVMFuzzerInitialize(int *argc, char ***argv);
int __sanitizer_acquire_crash_state();
void __sanitizer_print_stack_trace();
void __sanitizer_set_death_callback(void (*callback)());

// Optional hooks. Mach-O cannot leave a weak function undefined in a static
// link, so these are weak pointers: a host that defines them replaces the null,
// and libFuzzer treats a null hook as absent.
__attribute__((weak, visibility("hidden")))
size_t (*star_fuzzer_custom_mutator)(uint8_t *data, size_t size,
                                     size_t max_size, unsigned int seed) =
    nullptr;
__attribute__((weak, visibility("hidden")))
size_t (*star_fuzzer_custom_crossover)(const uint8_t *data1, size_t size1,
                                       const uint8_t *data2, size_t size2,
                                       uint8_t *out, size_t max_out_size,
                                       unsigned int seed) = nullptr;
}

namespace fuzzer {

ExternalFunctions::ExternalFunctions() {
  LLVMFuzzerInitialize = ::LLVMFuzzerInitialize;
  LLVMFuzzerCustomMutator = star_fuzzer_custom_mutator;
  LLVMFuzzerCustomCrossOver = star_fuzzer_custom_crossover;
  __sanitizer_acquire_crash_state = ::__sanitizer_acquire_crash_state;
  __sanitizer_print_stack_trace = ::__sanitizer_print_stack_trace;
  __sanitizer_set_death_callback = ::__sanitizer_set_death_callback;
}

}  // namespace fuzzer
