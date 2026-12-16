#ifndef SW_TRANSACTION_H
#define SW_TRANSACTION_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Value-based state machine: no global state, clock, allocation or locks.
 * The caller serializes updates and retains the returned state. Times are
 * monotonic uint64_t ticks in a caller-selected unit; timeout is nonzero.
 * IDs are opaque byte strings, copied into state (including embedded zeroes).
 * A request must carry the returned generation through every callback: an ID
 * alone cannot distinguish a late response from a later retry of the same ID.
 * Generation zero is reserved; exhaustion is reported instead of wrapping.
 */
#define SW_TX_CAPACITY 16u
#define SW_TX_ID_MAX 128u

typedef enum { SW_TX_FREE = 0, SW_TX_QUERYING, SW_TX_CLAIMING } SWTxPhase;
typedef enum {
    SW_TX_OK = 0, SW_TX_DUPLICATE, SW_TX_FULL, SW_TX_IGNORED,
    SW_TX_INVALID, SW_TX_TIME_REVERSED, SW_TX_GENERATION_EXHAUSTED
} SWTxStatus;
typedef struct {
    unsigned char id[SW_TX_ID_MAX];
    size_t id_len;
    uint64_t generation, since;
    SWTxPhase phase;
} SWTxEntry;
typedef struct {
    SWTxEntry entries[SW_TX_CAPACITY];
    uint64_t last_generation, last_time;
    int has_time;
} SWTxState;
typedef struct {
    SWTxState state;
    SWTxStatus status;
    uint64_t generation;
} SWTxResult;

static inline SWTxState sw_tx_init(void) {
    SWTxState s;
    memset(&s, 0, sizeof(s));
    return s;
}

/* All operations first expire entries at the exact timeout boundary. Each
 * phase gets its own timeout starting at its transition. Reversed time leaves
 * the input state unchanged. A nonzero timeout is required for all calls. */
static inline SWTxResult sw_tx_prepare(SWTxState s, uint64_t now, uint64_t timeout) {
    SWTxResult r;
    size_t i;
    r.state = s; r.status = SW_TX_OK; r.generation = 0;
    if (!timeout) { r.status = SW_TX_INVALID; return r; }
    if (s.has_time && now < s.last_time) { r.status = SW_TX_TIME_REVERSED; return r; }
    r.state.last_time = now; r.state.has_time = 1;
    for (i = 0; i < SW_TX_CAPACITY; ++i) {
        SWTxEntry *e = &r.state.entries[i];
        if (e->phase != SW_TX_FREE && now - e->since >= timeout)
            memset(e, 0, sizeof(*e));
    }
    return r;
}

static inline int sw_tx_valid_id(const void *id, size_t len) {
    return id != NULL && len > 0 && len <= SW_TX_ID_MAX;
}
static inline int sw_tx_matches(const SWTxEntry *e, const void *id, size_t len) {
    return e->phase != SW_TX_FREE && e->id_len == len && memcmp(e->id, id, len) == 0;
}

static inline SWTxResult sw_tx_begin(SWTxState s, const void *id, size_t len,
                                      uint64_t now, uint64_t timeout) {
    SWTxResult r;
    size_t i, free_index = SW_TX_CAPACITY;
    if (!sw_tx_valid_id(id, len)) {
        r.state = s; r.status = SW_TX_INVALID; r.generation = 0; return r;
    }
    r = sw_tx_prepare(s, now, timeout);
    if (r.status != SW_TX_OK) return r;
    for (i = 0; i < SW_TX_CAPACITY; ++i) {
        if (sw_tx_matches(&r.state.entries[i], id, len)) {
            r.status = SW_TX_DUPLICATE; return r;
        }
        if (r.state.entries[i].phase == SW_TX_FREE && free_index == SW_TX_CAPACITY)
            free_index = i;
    }
    if (free_index == SW_TX_CAPACITY) { r.status = SW_TX_FULL; return r; }
    if (r.state.last_generation == UINT64_MAX) {
        r.status = SW_TX_GENERATION_EXHAUSTED; return r;
    }
    {
        SWTxEntry *e = &r.state.entries[free_index];
        memcpy(e->id, id, len); e->id_len = len;
        e->generation = ++r.state.last_generation;
        e->since = now; e->phase = SW_TX_QUERYING;
        r.generation = e->generation;
    }
    return r;
}

/* A successful query yields OK exactly once and authorizes one claim action.
 * Failed query/claim and successful claim release the slot. Unknown, stale,
 * duplicated or wrong-phase callbacks return IGNORED and never transition. */
static inline SWTxResult sw_tx_callback(SWTxState s, const void *id, size_t len,
                                         uint64_t generation, uint64_t now,
                                         uint64_t timeout, SWTxPhase expected,
                                         int success) {
    SWTxResult r;
    size_t i;
    if (!sw_tx_valid_id(id, len) || !generation ||
        (expected != SW_TX_QUERYING && expected != SW_TX_CLAIMING)) {
        r.state = s; r.status = SW_TX_INVALID; r.generation = 0; return r;
    }
    r = sw_tx_prepare(s, now, timeout);
    if (r.status != SW_TX_OK) return r;
    for (i = 0; i < SW_TX_CAPACITY; ++i) {
        SWTxEntry *e = &r.state.entries[i];
        if (sw_tx_matches(e, id, len) && e->generation == generation && e->phase == expected) {
            if (expected == SW_TX_QUERYING && success) {
                e->phase = SW_TX_CLAIMING; e->since = now;
                r.generation = generation;
            } else {
                memset(e, 0, sizeof(*e));
            }
            return r;
        }
    }
    r.status = SW_TX_IGNORED;
    return r;
}
#endif
