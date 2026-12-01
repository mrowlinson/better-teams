// Shim: gives the COstMac target a C source so SPM builds its module.
#include "ostmac_core.h"

// NOTE (R12 ffi-move-now B0): anchor re-pointed at ostmac_free (a STAY
// export) after ostmac_version moved to Swift.
//
// Build anchor (lane review-abi1 B1): intentionally non-static with
// external linkage — referencing ostmac_free forces the link against the
// ostmac-core staticlib to resolve at least one STAY export. Nothing in
// the repo calls ostmac_shim_anchor today; it exists only to anchor the
// link (and give the COstMac target a C source so SPM builds its module).
// Prior prototype (same TU) silences -Wmissing-prototypes. Referencing
// this one symbol proves nothing about the remaining ostmac_core.h decls.
// Do NOT cast ostmac_free or change its signature to touch this.
typedef void (*ostmac_free_fn)(char *);
ostmac_free_fn ostmac_shim_anchor(void);
ostmac_free_fn ostmac_shim_anchor(void) { return ostmac_free; }
