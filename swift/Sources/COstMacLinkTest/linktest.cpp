// linktest.cpp — msg-b07 build check 4: the same C header must also
// compile (and link) as C++. Relies on the header's own
// `#ifdef __cplusplus / extern "C"` guards.
#include <cstddef>
#include <ostmac_core.h>

namespace {
bool cpp_anchor() { return &ostmac_free != nullptr; }
} // namespace

// Referenced from linktest.c's TU only by the link: keeps the C++
// object live so its header inclusion is validated at build time.
bool ostmac_linktest_cpp_anchor();
bool ostmac_linktest_cpp_anchor() { return cpp_anchor(); }
