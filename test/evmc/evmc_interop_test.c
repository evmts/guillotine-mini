/* Guillotine <-> guillotine-mini interoperability test over EVMC ABI v12.
 *
 * Both projects ship an EVMC v12 shared library, so one C host can load the two
 * VMs side by side without either project depending on the other:
 *
 *   A = libguillotine_evmc       evmc_create_guillotine()       evmts/guillotine
 *   B = libguillotine_mini_evmc  evmc_create_guillotine_mini()  evmts/guillotine-mini
 *
 * Every case pins an expected outcome derived from the EVM and EVMC v12 rules,
 * so two VMs that agree on a wrong answer still fail. A case with a `why` is a
 * known divergence: B's current behaviour is pinned separately, and the test
 * fails when B changes, so a fix or a new regression cannot pass unnoticed.
 *
 * Usage: evmc_interop_test LIB_A LIB_B [--rounds N] [--a-version V] [--b-version V]
 * Exit:  0 all pinned outcomes hold, 1 outcome mismatch or missed corruption,
 *        2 usage or load error, 3 ABI or version drift.
 *
 * The test is offline, reads no clock and no randomness, and prints no pointers
 * or paths, so its stdout is byte-for-byte reproducible.
 */
#define _POSIX_C_SOURCE 200809L
#include <dlfcn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Define EVMC_UPSTREAM_HEADER='"evmc/evmc.h"' to compile against the reference
 * header instead of the declarations bundled with Guillotine. */
#ifdef EVMC_UPSTREAM_HEADER
#include EVMC_UPSTREAM_HEADER
typedef struct evmc_host_context Ctx;
#else
#include "evmc_guillotine.h"

/* evmc_guillotine.h leaves the host side of the ABI to the embedder. */
#define EVMC_EXPERIMENTAL ((enum evmc_revision)15)
enum evmc_access_status { EVMC_ACCESS_COLD = 0, EVMC_ACCESS_WARM = 1 };
enum evmc_storage_status {
    EVMC_STORAGE_ASSIGNED = 0,
    EVMC_STORAGE_ADDED,
    EVMC_STORAGE_DELETED,
    EVMC_STORAGE_MODIFIED,
    EVMC_STORAGE_DELETED_ADDED,
    EVMC_STORAGE_MODIFIED_DELETED,
    EVMC_STORAGE_DELETED_RESTORED,
    EVMC_STORAGE_ADDED_DELETED,
    EVMC_STORAGE_MODIFIED_RESTORED
};

struct evmc_tx_context {
    evmc_uint256be tx_gas_price;
    evmc_address tx_origin, block_coinbase;
    int64_t block_number, block_timestamp, block_gas_limit;
    evmc_uint256be block_prev_randao, chain_id, block_base_fee, blob_base_fee;
    const evmc_bytes32 *blob_hashes;
    size_t blob_hashes_count;
    const void *initcodes;
    size_t initcodes_count;
};

typedef struct evmc_host_context Ctx;
struct evmc_host_interface {
    bool (*account_exists)(Ctx *, const evmc_address *);
    evmc_bytes32 (*get_storage)(Ctx *, const evmc_address *, const evmc_bytes32 *);
    enum evmc_storage_status (*set_storage)(Ctx *, const evmc_address *, const evmc_bytes32 *, const evmc_bytes32 *);
    evmc_uint256be (*get_balance)(Ctx *, const evmc_address *);
    size_t (*get_code_size)(Ctx *, const evmc_address *);
    evmc_bytes32 (*get_code_hash)(Ctx *, const evmc_address *);
    size_t (*copy_code)(Ctx *, const evmc_address *, size_t, uint8_t *, size_t);
    bool (*selfdestruct)(Ctx *, const evmc_address *, const evmc_address *);
    struct evmc_result (*call)(Ctx *, const struct evmc_message *);
    struct evmc_tx_context (*get_tx_context)(Ctx *);
    evmc_bytes32 (*get_block_hash)(Ctx *, int64_t);
    void (*emit_log)(Ctx *, const evmc_address *, const uint8_t *, size_t, const evmc_bytes32 *, size_t);
    enum evmc_access_status (*access_account)(Ctx *, const evmc_address *);
    enum evmc_access_status (*access_storage)(Ctx *, const evmc_address *, const evmc_bytes32 *);
    evmc_bytes32 (*get_transient_storage)(Ctx *, const evmc_address *, const evmc_bytes32 *);
    void (*set_transient_storage)(Ctx *, const evmc_address *, const evmc_bytes32 *, const evmc_bytes32 *);
};
#endif

static void die(int code, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    exit(code);
}

/* --- Words and addresses ------------------------------------------------- */

static evmc_bytes32 word(uint64_t v) {
    evmc_bytes32 w;
    memset(&w, 0, sizeof w);
    for (int i = 31; i >= 24; i--, v >>= 8) w.bytes[i] = (uint8_t)v;
    return w;
}

/* The host only ever stores balances that fit in 64 bits. */
static uint64_t low64(const evmc_bytes32 *w) {
    uint64_t v = 0;
    for (int i = 24; i < 32; i++) v = v << 8 | w->bytes[i];
    return v;
}

static bool is_zero(const evmc_bytes32 *w) {
    evmc_bytes32 zero = word(0);
    return memcmp(w, &zero, sizeof zero) == 0;
}

/* All test accounts are 0x7e57...00NN and are printed as NN. */
static evmc_address account(uint8_t last) {
    evmc_address a;
    memset(&a, 0, sizeof a);
    a.bytes[0] = 0x7e;
    a.bytes[1] = 0x57;
    a.bytes[19] = last;
    return a;
}

enum { SENDER = 0x11, OUTER = 0xc0, INNER = 0xc1, HEIR = 0xbe };

/* --- In-memory host ------------------------------------------------------ */

enum { MAX_ACCOUNTS = 8, MAX_SLOTS = 16, MAX_LOGS = 4, MAX_CODE = 64, MAX_OUTPUT = 128 };

typedef struct {
    evmc_address addr;
    evmc_bytes32 key, original, value, transient;
    bool warm;
} Slot;

typedef struct {
    evmc_address addr, heir;
    uint64_t balance, initial;
    uint8_t code[MAX_CODE];
    size_t code_size;
    bool exists, warm, destroyed, created, delete_at_end;
} Account;

typedef struct {
    evmc_address addr;
    evmc_bytes32 topics[4];
    size_t topic_count, data_size;
    uint8_t data[64];
} Log;

/* Everything a failed nested call has to roll back. */
typedef struct {
    Account accounts[MAX_ACCOUNTS];
    Slot slots[MAX_SLOTS];
    Log logs[MAX_LOGS];
    size_t account_count, slot_count, log_count;
} World;

struct evmc_host_context {
    World world;
    struct evmc_vm *inner; /* VM that runs nested calls */
    enum evmc_revision rev;
    bool lose_storage, lose_logs; /* injected host faults */
};

static Account *get_account(Ctx *c, const evmc_address *addr, bool create) {
    World *w = &c->world;
    for (size_t i = 0; i < w->account_count; i++)
        if (memcmp(&w->accounts[i].addr, addr, sizeof *addr) == 0) return &w->accounts[i];
    if (!create) return NULL;
    if (w->account_count == MAX_ACCOUNTS) die(1, "host: too many accounts");
    Account *a = &w->accounts[w->account_count++];
    memset(a, 0, sizeof *a);
    a->addr = *addr;
    return a;
}

static Slot *get_slot(Ctx *c, const evmc_address *addr, const evmc_bytes32 *key) {
    World *w = &c->world;
    for (size_t i = 0; i < w->slot_count; i++) {
        Slot *s = &w->slots[i];
        if (memcmp(&s->addr, addr, sizeof *addr) == 0 && memcmp(&s->key, key, sizeof *key) == 0) return s;
    }
    if (w->slot_count == MAX_SLOTS) die(1, "host: too many slots");
    Slot *s = &w->slots[w->slot_count++];
    memset(s, 0, sizeof *s);
    s->addr = *addr;
    s->key = *key;
    return s;
}

static bool host_account_exists(Ctx *c, const evmc_address *a) {
    const Account *acc = get_account(c, a, false);
    return acc && (acc->exists || acc->balance > 0);
}

static evmc_bytes32 host_get_storage(Ctx *c, const evmc_address *a, const evmc_bytes32 *k) {
    return get_slot(c, a, k)->value;
}

static enum evmc_storage_status host_set_storage(Ctx *c, const evmc_address *a, const evmc_bytes32 *k,
                                                 const evmc_bytes32 *v) {
    Slot *s = get_slot(c, a, k);
    const evmc_bytes32 cur = s->value;
    const bool to_original = memcmp(&s->original, v, sizeof *v) == 0;
    const bool clean = memcmp(&s->original, &cur, sizeof cur) == 0;
    if (!c->lose_storage) s->value = *v;
    if (memcmp(&cur, v, sizeof cur) == 0) return EVMC_STORAGE_ASSIGNED;
    if (clean) {
        if (is_zero(&cur)) return EVMC_STORAGE_ADDED;
        return is_zero(v) ? EVMC_STORAGE_DELETED : EVMC_STORAGE_MODIFIED;
    }
    if (is_zero(&s->original)) return is_zero(v) ? EVMC_STORAGE_ADDED_DELETED : EVMC_STORAGE_ASSIGNED;
    if (is_zero(&cur)) return to_original ? EVMC_STORAGE_DELETED_RESTORED : EVMC_STORAGE_DELETED_ADDED;
    if (is_zero(v)) return EVMC_STORAGE_MODIFIED_DELETED;
    return to_original ? EVMC_STORAGE_MODIFIED_RESTORED : EVMC_STORAGE_ASSIGNED;
}

static evmc_uint256be host_get_balance(Ctx *c, const evmc_address *a) {
    const Account *acc = get_account(c, a, false);
    return word(acc ? acc->balance : 0);
}

static size_t host_get_code_size(Ctx *c, const evmc_address *a) {
    const Account *acc = get_account(c, a, false);
    return acc ? acc->code_size : 0;
}

/* No case reads EXTCODEHASH; zero means "no such account". */
static evmc_bytes32 host_get_code_hash(Ctx *c, const evmc_address *a) {
    (void)c;
    (void)a;
    return word(0);
}

static size_t host_copy_code(Ctx *c, const evmc_address *a, size_t offset, uint8_t *dst, size_t size) {
    const Account *acc = get_account(c, a, false);
    if (!acc || offset >= acc->code_size) return 0;
    const size_t rest = acc->code_size - offset;
    const size_t n = rest < size ? rest : size;
    memcpy(dst, acc->code + offset, n);
    return n;
}

static bool host_selfdestruct(Ctx *c, const evmc_address *a, const evmc_address *heir) {
    Account *dead = get_account(c, a, true);
    Account *to = get_account(c, heir, true);
    const bool first = !dead->destroyed;
    const uint64_t moved = dead->balance;
    dead->balance = 0;
    to->balance += moved;
    dead->destroyed = true;
    dead->delete_at_end = c->rev < EVMC_CANCUN || dead->created;
    dead->heir = *heir;
    return first;
}

/* Runs a nested message the way an EVMC client does: move the value, run the
 * code of `code_address`, and undo everything if the message fails. */
static struct evmc_result host_call(Ctx *c, const struct evmc_message *msg) {
    if (msg->kind == EVMC_CREATE || msg->kind == EVMC_CREATE2) die(1, "host: nested CREATE is not modelled");
    World *saved = malloc(sizeof *saved);
    if (!saved) die(1, "host: out of memory");
    *saved = c->world;
    if (msg->kind == EVMC_CALL && !is_zero(&msg->value)) {
        get_account(c, &msg->sender, true)->balance -= low64(&msg->value);
        get_account(c, &msg->recipient, true)->balance += low64(&msg->value);
    }
    uint8_t code[MAX_CODE];
    const size_t size = host_copy_code(c, &msg->code_address, 0, code, sizeof code);
    extern const struct evmc_host_interface HOST;
    struct evmc_result r = c->inner->execute(c->inner, &HOST, c, c->rev, msg, code, size);
    if (r.status_code != EVMC_SUCCESS) c->world = *saved;
    free(saved);
    return r;
}

static const uint8_t BLOB_HASH_TAG = 0x01;

static struct evmc_tx_context host_get_tx_context(Ctx *c) {
    static evmc_bytes32 blobs[1];
    (void)c;
    blobs[0] = word(0xb10b);
    blobs[0].bytes[0] = BLOB_HASH_TAG;
    struct evmc_tx_context tx;
    memset(&tx, 0, sizeof tx);
    tx.tx_gas_price = word(7);
    tx.tx_origin = account(SENDER);
    tx.block_number = 1000;
    tx.block_timestamp = 1700000000;
    tx.block_gas_limit = 30000000;
    tx.chain_id = word(1);
    tx.block_base_fee = word(5);
    tx.blob_base_fee = word(1);
    tx.blob_hashes = blobs;
    tx.blob_hashes_count = 1;
    return tx;
}

static evmc_bytes32 host_get_block_hash(Ctx *c, int64_t number) {
    (void)c;
    return word(0xb10c0000u + (uint64_t)number);
}

static void host_emit_log(Ctx *c, const evmc_address *a, const uint8_t *data, size_t size, const evmc_bytes32 *topics,
                          size_t count) {
    if (c->lose_logs) return;
    if (c->world.log_count == MAX_LOGS || size > 64 || count > 4) die(1, "host: log too large");
    Log *l = &c->world.logs[c->world.log_count++];
    memset(l, 0, sizeof *l);
    l->addr = *a;
    l->topic_count = count;
    l->data_size = size;
    if (size) memcpy(l->data, data, size);
    if (count) memcpy(l->topics, topics, count * sizeof *topics);
}

static enum evmc_access_status host_access_account(Ctx *c, const evmc_address *a) {
    Account *acc = get_account(c, a, true);
    const bool warm = acc->warm;
    acc->warm = true;
    return warm ? EVMC_ACCESS_WARM : EVMC_ACCESS_COLD;
}

static enum evmc_access_status host_access_storage(Ctx *c, const evmc_address *a, const evmc_bytes32 *k) {
    Slot *s = get_slot(c, a, k);
    const bool warm = s->warm;
    s->warm = true;
    return warm ? EVMC_ACCESS_WARM : EVMC_ACCESS_COLD;
}

static evmc_bytes32 host_get_transient(Ctx *c, const evmc_address *a, const evmc_bytes32 *k) {
    return get_slot(c, a, k)->transient;
}

static void host_set_transient(Ctx *c, const evmc_address *a, const evmc_bytes32 *k, const evmc_bytes32 *v) {
    get_slot(c, a, k)->transient = *v;
}

const struct evmc_host_interface HOST = {
    host_account_exists, host_get_storage,    host_set_storage,    host_get_balance,
    host_get_code_size,  host_get_code_hash,  host_copy_code,      host_selfdestruct,
    host_call,           host_get_tx_context, host_get_block_hash, host_emit_log,
    host_access_account, host_access_storage, host_get_transient,  host_set_transient,
};

/* --- Outcomes ------------------------------------------------------------ */

typedef struct {
    int status;
    int64_t gas_used, refund;
    char output[2 * MAX_OUTPUT + 1];
    char state[512];
} Outcome;

static void append(char *dst, size_t cap, const char *fmt, ...) {
    const size_t len = strlen(dst);
    va_list ap;
    va_start(ap, fmt);
    const int n = vsnprintf(dst + len, cap - len, fmt, ap);
    va_end(ap);
    if (n < 0 || (size_t)n >= cap - len) die(1, "outcome text too long");
}

static void append_hex(char *dst, size_t cap, const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i++) append(dst, cap, "%02x", p[i]);
}

/* Hex without leading zero bytes; zero is "0". */
static void append_word(char *dst, size_t cap, const evmc_bytes32 *w) {
    size_t i = 0;
    while (i < 32 && w->bytes[i] == 0) i++;
    if (i == 32) append(dst, cap, "0");
    append_hex(dst, cap, w->bytes + i, 32 - i);
}

static int slot_order(const void *x, const void *y) {
    const Slot *a = x, *b = y;
    const int by_addr = memcmp(&a->addr, &b->addr, sizeof a->addr);
    return by_addr ? by_addr : memcmp(&a->key, &b->key, sizeof a->key);
}

static int account_order(const void *x, const void *y) {
    return memcmp(&((const Account *)x)->addr, &((const Account *)y)->addr, sizeof(evmc_address));
}

/* Canonical text of what the client can observe: sorted non-zero storage and
 * transient storage, changed balances, selfdestructs, and logs in order. */
static void describe(const World *world, char *out, size_t cap) {
    World w = *world;
    qsort(w.slots, w.slot_count, sizeof w.slots[0], slot_order);
    qsort(w.accounts, w.account_count, sizeof w.accounts[0], account_order);
    out[0] = 0;
    for (size_t i = 0; i < w.slot_count; i++) {
        const Slot *s = &w.slots[i];
        for (int t = 0; t < 2; t++) {
            const evmc_bytes32 *v = t ? &s->transient : &s->value;
            if (is_zero(v)) continue;
            append(out, cap, "%s%02x[", t ? "t" : "s", s->addr.bytes[19]);
            append_word(out, cap, &s->key);
            append(out, cap, "]=");
            append_word(out, cap, v);
            append(out, cap, ";");
        }
    }
    for (size_t i = 0; i < w.account_count; i++) {
        const Account *a = &w.accounts[i];
        if (a->balance != a->initial)
            append(out, cap, "b%02x=%llu;", a->addr.bytes[19], (unsigned long long)a->balance);
        if (a->destroyed) append(out, cap, "d%02x>%02x;", a->addr.bytes[19], a->heir.bytes[19]);
        if (a->delete_at_end) append(out, cap, "x%02x;", a->addr.bytes[19]);
    }
    for (size_t i = 0; i < w.log_count; i++) {
        append(out, cap, "l%02x(", w.logs[i].addr.bytes[19]);
        for (size_t t = 0; t < w.logs[i].topic_count; t++) {
            if (t) append(out, cap, ",");
            append_word(out, cap, &w.logs[i].topics[t]);
        }
        append(out, cap, ")");
        append_hex(out, cap, w.logs[i].data, w.logs[i].data_size);
        append(out, cap, ";");
    }
}

/* First differing field, or NULL. */
static const char *difference(const Outcome *want, const Outcome *got) {
    if (want->status != got->status) return "status";
    if (want->gas_used != got->gas_used) return "gas";
    if (want->refund != got->refund) return "refund";
    if (strcmp(want->output, got->output) != 0) return "output";
    if (strcmp(want->state, got->state) != 0) return "state";
    return NULL;
}

static void show(const char *label, const Outcome *o) {
    printf("    %-9s status=%d gas=%lld refund=%lld output=%s state=%s\n", label, o->status, (long long)o->gas_used,
           (long long)o->refund, o->output[0] ? o->output : "-", o->state[0] ? o->state : "-");
}

/* --- Cases --------------------------------------------------------------- */

typedef struct {
    const char *name;
    enum evmc_revision rev;
    enum evmc_call_kind kind;
    uint32_t flags;
    int64_t gas;
    uint64_t value;
    const char *code, *inner_code, *input; /* hex */
    void (*setup)(Ctx *);
    bool nested; /* also run with A outside and B inside */
    Outcome want;
    const char *why; /* set for a known divergence of B */
    Outcome b;
    Outcome ab; /* A outside, B inside; used when `why` and `nested` */
} Case;

#define WORD_2A "000000000000000000000000000000000000000000000000000000000000002a"
#define WORD_0 "0000000000000000000000000000000000000000000000000000000000000000"
#define WORD_1 "0000000000000000000000000000000000000000000000000000000000000001"
/* PUSH0 MSTORE PUSH1 32 PUSH0 RETURN: return the top of the stack. */
#define RET "5f5260205ff3"

static void set_slot(Ctx *c, uint8_t who, uint64_t key, uint64_t value) {
    const evmc_address a = account(who);
    const evmc_bytes32 k = word(key);
    Slot *s = get_slot(c, &a, &k);
    s->original = s->value = word(value);
}

static void slot0_is_10(Ctx *c) { set_slot(c, OUTER, 0, 10); }

static void slot0_is_warm(Ctx *c) {
    const evmc_address a = account(OUTER);
    const evmc_bytes32 k = word(0);
    set_slot(c, OUTER, 0, 42);
    get_slot(c, &a, &k)->warm = true;
}

static void transient0_is_42(Ctx *c) {
    const evmc_address a = account(OUTER);
    const evmc_bytes32 k = word(0);
    get_slot(c, &a, &k)->transient = word(42);
}

static void set_balance(Ctx *c, uint8_t who, uint64_t balance) {
    const evmc_address a = account(who);
    Account *acc = get_account(c, &a, true);
    acc->balance = acc->initial = balance;
}

static void outer_has_100(Ctx *c) { set_balance(c, OUTER, 100); }

static void fresh_outer_has_100(Ctx *c) {
    outer_has_100(c);
    const evmc_address a = account(OUTER);
    get_account(c, &a, true)->created = true;
}

#include "evmc_interop_cases.h"

static size_t unhex(const char *hex, uint8_t *dst, size_t cap) {
    const size_t n = hex ? strlen(hex) / 2 : 0;
    if (n > cap) die(1, "case bytes too long");
    for (size_t i = 0; i < n; i++) {
        unsigned byte;
        if (sscanf(hex + 2 * i, "%2x", &byte) != 1) die(1, "bad hex in case");
        dst[i] = (uint8_t)byte;
    }
    return n;
}

static void init_context(Ctx *c, const Case *k, struct evmc_vm *inner) {
    memset(c, 0, sizeof *c);
    c->inner = inner;
    c->rev = k->rev;
    const uint8_t who[3] = {SENDER, OUTER, INNER};
    const char *code[3] = {NULL, k->code, k->inner_code};
    for (int i = 0; i < 3; i++) {
        const evmc_address a = account(who[i]);
        Account *acc = get_account(c, &a, true);
        /* A CREATE recipient is a fresh address: it must not hold code yet. */
        const bool creating = k->kind == EVMC_CREATE || k->kind == EVMC_CREATE2;
        if (!creating) acc->code_size = unhex(code[i], acc->code, MAX_CODE);
        acc->exists = who[i] != OUTER || !creating;
        acc->warm = who[i] != INNER; /* sender and recipient start warm (EIP-2929) */
    }
    if (k->setup) k->setup(c);
}

static struct evmc_message message_for(const Case *k, const uint8_t *input, size_t input_size) {
    struct evmc_message m;
    memset(&m, 0, sizeof m);
    m.kind = k->kind;
    m.flags = k->flags;
    m.gas = k->gas;
    m.sender = account(SENDER);
    m.recipient = account(OUTER);
    m.code_address = account(OUTER);
    m.input_data = input_size ? input : NULL;
    m.input_size = input_size;
    m.value = word(k->value);
    return m;
}

static void run_in(Ctx *c, struct evmc_vm *vm, const Case *k, Outcome *o) {
    uint8_t code[MAX_CODE], input[MAX_CODE];
    const size_t code_size = unhex(k->code, code, sizeof code);
    const struct evmc_message m = message_for(k, input, unhex(k->input, input, sizeof input));
    /* As a client does, undo host writes when the message does not succeed. */
    World *before = malloc(sizeof *before);
    if (!before) die(1, "out of memory");
    *before = c->world;
    const struct evmc_result r = vm->execute(vm, &HOST, c, k->rev, &m, code, code_size);
    if (r.status_code != EVMC_SUCCESS) c->world = *before;
    free(before);

    memset(o, 0, sizeof *o);
    o->status = (int)r.status_code;
    o->gas_used = k->gas - r.gas_left;
    o->refund = r.gas_refund;
    if (r.output_size > MAX_OUTPUT) die(1, "%s: output too large", k->name);
    if (r.output_size) append_hex(o->output, sizeof o->output, r.output_data, r.output_size);
    describe(&c->world, o->state, sizeof o->state);
    if (r.release) r.release(&r);
}

static void run_case(struct evmc_vm *outer, struct evmc_vm *inner, const Case *k, Outcome *o) {
    static Ctx c;
    init_context(&c, k, inner);
    run_in(&c, outer, k, o);
}

/* --- Loading and drift --------------------------------------------------- */

typedef struct {
    const char *symbol, *name, *version;
    struct evmc_vm *(*create)(void);
} Vm;

/* What a host must check before it calls anything else through the handle. */
static const char *drift(const struct evmc_vm *vm, const char *name, const char *version) {
    if (vm->abi_version != EVMC_ABI_VERSION) return "abi_version";
    if (strcmp(vm->name, name) != 0) return "name";
    if (strcmp(vm->version, version) != 0) return "version";
    if (!(vm->get_capabilities((struct evmc_vm *)vm) & EVMC_CAPABILITY_EVM1)) return "capabilities";
    return NULL;
}

static void load(Vm *v, const char *path) {
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) die(2, "cannot load %s: %s", path, dlerror());
    void *sym = dlsym(lib, v->symbol);
    if (!sym) die(2, "%s does not export %s", path, v->symbol);
    memcpy(&v->create, &sym, sizeof v->create);
}

static struct evmc_vm *open_vm(const Vm *v) {
    struct evmc_vm *vm = v->create();
    if (!vm) die(2, "%s returned NULL", v->symbol);
    const char *what = drift(vm, v->name, v->version);
    if (what)
        die(3, "drift in %s: %s (got abi=%d name=%s version=%s; pinned abi=%d name=%s version=%s)", v->symbol, what,
            vm->abi_version, vm->name, vm->version, EVMC_ABI_VERSION, v->name, v->version);
    return vm;
}

/* --- Corruption self-test ------------------------------------------------ */

enum fault { F_STATUS, F_GAS, F_REFUND, F_OUTPUT_BIT, F_OUTPUT_LENGTH, F_LOST_STORAGE, F_LOST_LOG, FAULTS };

/* A VM that forwards to a real one and damages the result on the way back. */
typedef struct {
    struct evmc_vm vm;
    struct evmc_vm *real;
    enum fault fault;
} Tamper;

static void tamper_release(const struct evmc_result *r) { free((void *)r->output_data); }

static struct evmc_result tamper_execute(struct evmc_vm *vm, const struct evmc_host_interface *host, Ctx *c,
                                         enum evmc_revision rev, const struct evmc_message *msg, const uint8_t *code,
                                         size_t size) {
    const Tamper *t = (const Tamper *)vm;
    const struct evmc_result real = t->real->execute(t->real, host, c, rev, msg, code, size);
    struct evmc_result r = real;
    uint8_t *copy = malloc(real.output_size + 1);
    if (!copy) die(1, "out of memory");
    if (real.output_size) memcpy(copy, real.output_data, real.output_size);
    r.output_data = copy;
    r.release = tamper_release;
    if (real.release) real.release(&real);
    if (t->fault == F_STATUS) r.status_code = EVMC_FAILURE;
    if (t->fault == F_GAS) r.gas_left -= 1;
    if (t->fault == F_REFUND) r.gas_refund += 1;
    if (t->fault == F_OUTPUT_BIT && r.output_size) copy[r.output_size - 1] ^= 1;
    if (t->fault == F_OUTPUT_LENGTH && r.output_size) r.output_size -= 1;
    return r;
}

/* Returns the number of injected faults the comparison missed. */
static int self_test(struct evmc_vm *real, const Case *k) {
    static const char *const names[FAULTS] = {"status", "gas", "refund", "output-bit", "output-length", "lost-storage", "lost-log"};
    static const char *const fields[FAULTS] = {"status", "gas", "refund", "output", "output", "state", "state"};
    int missed = 0;
    for (int f = 0; f < FAULTS; f++) {
        Tamper t = {{EVMC_ABI_VERSION, "tamper", "0", NULL, tamper_execute, NULL, NULL}, real, (enum fault)f};
        static Ctx c;
        Outcome got;
        init_context(&c, k, &t.vm);
        c.lose_storage = f == F_LOST_STORAGE;
        c.lose_logs = f == F_LOST_LOG;
        run_in(&c, &t.vm, k, &got);
        const char *field = difference(&k->want, &got);
        const bool caught = field && strcmp(field, fields[f]) == 0;
        printf("fault %-14s %s (%s)\n", names[f], caught ? "caught" : "MISSED", field ? field : "no difference");
        missed += !caught;
    }
    /* `abi_version` is const, so drifted handles are built, not modified. */
    const int abis[2] = {EVMC_ABI_VERSION - 1, EVMC_ABI_VERSION + 1};
    for (int i = 0; i < 2; i++) {
        const struct evmc_vm old = {abis[i], real->name, real->version, NULL, NULL, real->get_capabilities, NULL};
        const char *field = drift(&old, real->name, real->version);
        const bool caught = field && strcmp(field, "abi_version") == 0;
        printf("fault abi-%-10d %s (%s)\n", abis[i], caught ? "caught" : "MISSED", field ? field : "no difference");
        missed += !caught;
    }
    const char *field = drift(real, real->name, "0.0.0");
    printf("fault %-14s %s (%s)\n", "other-version", field ? "caught" : "MISSED", field ? field : "no difference");
    return missed + !field;
}

static const Case *fault_case(void) {
    for (size_t i = 0; i < sizeof CASES / sizeof CASES[0]; i++)
        if (strcmp(CASES[i].name, FAULT_CASE_NAME) == 0) return &CASES[i];
    die(1, "no case named %s", FAULT_CASE_NAME);
    return NULL;
}

/* --- Driver -------------------------------------------------------------- */

static int check(const char *label, const Outcome *want, const Outcome *got) {
    const char *field = difference(want, got);
    if (!field) return 0;
    printf("  FAIL %s differs in %s\n", label, field);
    show("expected", want);
    show("got", got);
    return 1;
}

int main(int argc, char **argv) {
    Vm va = {"evmc_create_guillotine", "guillotine", "0.1.1", NULL};
    Vm vb = {"evmc_create_guillotine_mini", "guillotine-mini", "0.3.0", NULL};
    long rounds = 20;
    if (argc < 3 || argc % 2 == 0) die(2, "usage: %s LIB_A LIB_B [--rounds N] [--a-version V] [--b-version V]", argv[0]);
    for (int i = 3; i < argc; i += 2) {
        if (strcmp(argv[i], "--rounds") == 0) rounds = strtol(argv[i + 1], NULL, 10);
        else if (strcmp(argv[i], "--a-version") == 0) va.version = argv[i + 1];
        else if (strcmp(argv[i], "--b-version") == 0) vb.version = argv[i + 1];
        else die(2, "unknown option %s", argv[i]);
    }
    if (rounds < 1 || rounds > 100000) die(2, "--rounds must be 1..100000");
    load(&va, argv[1]);
    load(&vb, argv[2]);
    struct evmc_vm *a = open_vm(&va), *b = open_vm(&vb);
    printf("A %s %s abi=%d capabilities=%u\n", a->name, a->version, a->abi_version, (unsigned)a->get_capabilities(a));
    printf("B %s %s abi=%d capabilities=%u\n", b->name, b->version, b->abi_version, (unsigned)b->get_capabilities(b));

    int failures = 0, agree = 0, diverge = 0;
    long runs = 0;
    const size_t count = sizeof CASES / sizeof CASES[0];
    for (size_t i = 0; i < count; i++) {
        const Case *k = &CASES[i];
        const Outcome *want_b = k->why ? &k->b : &k->want;
        const Outcome *want_ab = k->why ? &k->ab : &k->want;
        Outcome got;
        int bad = 0;
        /* A pinned divergence that no longer differs is a stale pin. */
        if (k->why && !difference(&k->want, &k->b) && (!k->nested || !difference(&k->want, &k->ab))) bad++;
        for (long r = 0; r < rounds && !bad; r++) {
            /* The long-lived VMs carry caches between cases; fresh ones do not. */
            struct evmc_vm *fresh_a = open_vm(&va), *fresh_b = open_vm(&vb);
            struct evmc_vm *as[2] = {a, fresh_a}, *bs[2] = {b, fresh_b};
            for (int v = 0; v < 2 && !bad; v++) {
                run_case(as[v], as[v], k, &got);
                bad += check("A", &k->want, &got);
                run_case(bs[v], bs[v], k, &got);
                bad += check(k->why ? "B (pinned divergence)" : "B", want_b, &got);
                runs += 2;
                if (!k->nested) continue;
                run_case(as[v], bs[v], k, &got);
                bad += check("A calling B", want_ab, &got);
                runs++;
            }
            fresh_a->destroy(fresh_a);
            fresh_b->destroy(fresh_b);
        }
        printf("%s %s\n", bad ? "FAIL   " : k->why ? "diverge" : "agree  ", k->name);
        show(k->why ? "A" : k->nested ? "A,B,A>B" : "A,B", &k->want);
        if (k->why) {
            show("B", &k->b);
            if (k->nested) show("A>B", &k->ab);
            printf("    why       %s\n", k->why);
        }
        failures += bad != 0;
        agree += !bad && !k->why;
        diverge += !bad && k->why != NULL;
    }
    const int missed = self_test(b, fault_case());
    printf("cases=%zu agree=%d diverge=%d failed=%d rounds=%ld runs=%ld faults_missed=%d\n", count, agree, diverge,
           failures, rounds, runs, missed);
    a->destroy(a);
    b->destroy(b);
    return failures || missed ? 1 : 0;
}
