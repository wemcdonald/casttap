#include "opus_shim.h"

typedef int (*cb_opus_ctl_variadic_fn)(void *, int, ...);

int cb_opus_encoder_ctl_int(void *ctl_fn, void *encoder, int request, int value) {
    if (!ctl_fn || !encoder) {
        return -1;
    }
    cb_opus_ctl_variadic_fn fn = (cb_opus_ctl_variadic_fn)ctl_fn;
    return fn(encoder, request, value);
}
