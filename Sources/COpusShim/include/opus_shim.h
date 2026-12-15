#ifndef CASTTAP_OPUS_SHIM_H
#define CASTTAP_OPUS_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// ABI-safe variadic wrapper for `opus_encoder_ctl(st, request, int_value)` on arm64 & x86_64.
int cb_opus_encoder_ctl_int(void *ctl_fn, void *encoder, int request, int value);

#ifdef __cplusplus
}
#endif

#endif
