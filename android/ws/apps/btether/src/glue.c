// C handle-token table for the Blood JNI bridge.
//
// `std.hot` handles carry a random image tag in their high bits, so the raw u64 handle can
// be negative when Java stores it in a signed jlong. This table maps small positive tokens
// (1..64) to Blood hot handles so Java always sees a handle > 0. Thread-safety is not
// required by the bridge contract (Java uses one handle with sequential calls).

#include <stdint.h>

#define BTETHER_MAX_HANDLES 64u

static uint64_t btether_hot_handles[BTETHER_MAX_HANDLES];

int64_t btether_handle_wrap(uint64_t hot) {
    if (hot == 0u) {
        return 0;
    }
    for (uint32_t i = 0u; i < BTETHER_MAX_HANDLES; i++) {
        if (btether_hot_handles[i] == 0u) {
            btether_hot_handles[i] = hot;
            return (int64_t)(i + 1u);
        }
    }
    return 0;
}

uint64_t btether_handle_unwrap(int64_t token) {
    if (token <= 0) {
        return 0u;
    }
    uint64_t index = (uint64_t)(token - 1);
    if (index >= (uint64_t)BTETHER_MAX_HANDLES) {
        return 0u;
    }
    return btether_hot_handles[index];
}

void btether_handle_free(int64_t token) {
    if (token <= 0) {
        return;
    }
    uint64_t index = (uint64_t)(token - 1);
    if (index < (uint64_t)BTETHER_MAX_HANDLES) {
        btether_hot_handles[index] = 0u;
    }
}
