/* Cases for evmc_interop_test.c, which includes this file once.
 *
 * Gas is derived by hand from the fork's schedule (the sum is in the comment),
 * not copied from either VM. An outcome is {status, gas used, refund, output,
 * state}. State text: sNN[key]=value storage, tNN[..] transient storage,
 * bNN=balance if changed, dNN>MM selfdestruct, xNN scheduled deletion, lNN(topics)data log.
 */
#define GAS 100000
#define PUSH_INNER "737e570000000000000000000000000000000000c1"
#define PUSH_HEIR "737e570000000000000000000000000000000000be"
/* CALL(100000, INNER, 0, 0, 0, 0, 32), then return the result word and the success flag. */
#define CALL_INNER "60205f5f5f5f" PUSH_INNER "620186a0f160205260405ff3"
#define TRANSFER "5f5f5f5f6005" PUSH_INNER "620186a0f1"

/* The storage, log, refund and output comparisons are all live in this case. */
#define FAULT_CASE_NAME "storage-and-log"

static const Case CASES[] = {
    /* 3 + RET(2+6+3+2) */
    {.name = "return-word", .rev = EVMC_OSAKA, .gas = GAS, .code = "602a" RET, .want = {0, 16, 0, WORD_2A, ""}},
    /* 2 + 3 + 13 */
    {.name = "calldata", .rev = EVMC_OSAKA, .gas = GAS, .code = "5f35" RET, .input = WORD_2A, .want = {0, 18, 0, WORD_2A, ""}},
    /* CHAINID + NUMBER + BASEFEE + GASPRICE = 1 + 1000 + 5 + 7; 4*2 + 3*3 + 13 */
    {.name = "tx-context", .rev = EVMC_OSAKA, .gas = GAS, .code = "46430148013a01" RET,
     .want = {0, 30, 0, "00000000000000000000000000000000000000000000000000000000000003f5", ""}},
    /* SLOAD cold 2+2100, ADD 3+3, SSTORE 10->42 3+2+2900, MSTORE 2+6, LOG1 8+375+375+256, RETURN 3+2 */
    {.name = FAULT_CASE_NAME, .rev = EVMC_OSAKA, .gas = GAS, .setup = slot0_is_10,
     .code = "5f54602001805f555f52600760205fa160205ff3",
     .want = {0, 6040, 0, WORD_2A, "sc0[0]=2a;lc0(07)" WORD_2A ";"}},
    /* 2 + 2 + 2100 + 2900, EIP-3529 clearing refund */
    {.name = "storage-clear-refund", .rev = EVMC_OSAKA, .gas = GAS, .setup = slot0_is_10, .code = "5f5f5500",
     .want = {0, 5004, 4800, "", ""}},
    /* 17 + memory 3 + cold account 2600 + inner (3+3+22100+3+13) + 14 */
    {.name = "nested-call", .rev = EVMC_OSAKA, .gas = GAS, .nested = true, .code = CALL_INNER,
     .inner_code = "6007600155602a" RET, .want = {0, 24756, 0, WORD_2A WORD_1, "sc1[01]=07;"}},
    /* 17 + 3 + 2600 + inner (3+3+22100+2+2) + 14; the inner write is undone */
    {.name = "nested-revert", .rev = EVMC_OSAKA, .gas = GAS, .nested = true, .code = CALL_INNER,
     .inner_code = "60076001555f5ffd", .want = {0, 24744, 0, WORD_0 WORD_0, ""}},

    /* Failures. 3 + 2 + 22100 + 3 + 2 + 6 + 3 + 2; other failures consume all gas. */
    {.name = "revert-with-data", .rev = EVMC_OSAKA, .gas = GAS, .code = "60075f55602a5f5260205ffd",
     .want = {EVMC_REVERT, 22121, 0, WORD_2A, ""}},
    {.name = "out-of-gas", .rev = EVMC_OSAKA, .gas = 1000, .code = "5b5f56", .want = {EVMC_OUT_OF_GAS, 1000, 0, "", ""}},
    {.name = "bad-jump", .rev = EVMC_OSAKA, .gas = GAS, .code = "600356", .want = {EVMC_BAD_JUMP_DESTINATION, GAS, 0, "", ""}},
    {.name = "stack-underflow", .rev = EVMC_OSAKA, .gas = GAS, .code = "01", .want = {EVMC_STACK_UNDERFLOW, GAS, 0, "", ""}},
    {.name = "stack-overflow", .rev = EVMC_OSAKA, .gas = GAS, .code = "5b5f5f56", .want = {EVMC_STACK_OVERFLOW, GAS, 0, "", ""}},
    {.name = "static-sstore", .rev = EVMC_OSAKA, .flags = EVMC_STATIC, .gas = GAS, .code = "60015f55",
     .want = {EVMC_STATIC_MODE_VIOLATION, GAS, 0, "", ""}},
    {.name = "invalid-opcode", .rev = EVMC_OSAKA, .gas = GAS, .code = "fe", .want = {EVMC_INVALID_INSTRUCTION, GAS, 0, "", ""}},
    {.name = "returndata-out-of-bounds", .rev = EVMC_OSAKA, .gas = GAS, .code = "60015f5f3e",
     .want = {EVMC_INVALID_MEMORY_ACCESS, GAS, 0, "", ""}},

    /* Revision drift: the same bytes on either side of the fork that added the opcode. */
    /* 2 + 3+6 + 3+3 */
    {.name = "push0-shanghai", .rev = EVMC_SHANGHAI, .gas = GAS, .code = "5f60005260206000f3", .want = {0, 17, 0, WORD_0, ""}},
    {.name = "push0-paris", .rev = EVMC_PARIS, .gas = GAS, .code = "5f60005260206000f3",
     .want = {EVMC_UNDEFINED_INSTRUCTION, GAS, 0, "", ""}},
    /* 3 + 2+6 + 3+2+3 + MCOPY(3+3+3) + 3+3 */
    {.name = "mcopy-cancun", .rev = EVMC_CANCUN, .gas = GAS, .code = "602a5f5260205f60205e60206020f3",
     .want = {0, 34, 0, WORD_2A, ""}},
    {.name = "mcopy-shanghai", .rev = EVMC_SHANGHAI, .gas = GAS, .code = "602a5f5260205f60205e60206020f3",
     .want = {EVMC_UNDEFINED_INSTRUCTION, GAS, 0, "", ""}},
    /* 3 + 5 + 13 */
    {.name = "clz-osaka", .rev = EVMC_OSAKA, .gas = GAS, .code = "60011e" RET,
     .want = {0, 21, 0, "00000000000000000000000000000000000000000000000000000000000000ff", ""}},
    {.name = "clz-prague", .rev = EVMC_PRAGUE, .gas = GAS, .code = "60011e" RET,
     .want = {EVMC_UNDEFINED_INSTRUCTION, GAS, 0, "", ""}},
    {.name = "experimental-revision", .rev = EVMC_EXPERIMENTAL, .gas = GAS, .code = "602a" RET,
     .want = {EVMC_REJECTED, GAS, 0, "", ""}, .why = "policy, not a defect: A rejects EVMC_EXPERIMENTAL, B runs its newest fork",
     .b = {0, 16, 0, WORD_2A, ""}},

    /* Host-owned state: each of these needs a callback or a message field. */
    /* 3+2+6 + 3+2 + 200 code deposit; EVMC passes init code as `code`, not as input */
    {.name = "create-message", .rev = EVMC_OSAKA, .kind = EVMC_CREATE, .gas = GAS, .code = "60005f5360015ff3",
     .want = {0, 216, 0, "00", ""}},
    {.name = "create-empty", .rev = EVMC_OSAKA, .kind = EVMC_CREATE, .gas = GAS, .code = "",
     .want = {0, 0, 0, "", ""}},
    {.name = "create2-message", .rev = EVMC_OSAKA, .kind = EVMC_CREATE2, .gas = 216, .code = "60005f5360015ff3",
     .want = {0, 216, 0, "00", ""}},
    {.name = "create-deposit-out-of-gas", .rev = EVMC_OSAKA, .kind = EVMC_CREATE, .gas = 215, .code = "60005f5360015ff3",
     .want = {EVMC_OUT_OF_GAS, 215, 0, "", ""}},
    /* 8+3+3 + 2600 + inner (3+3+22100) + 13 */
    {.name = "nested-delegatecall", .rev = EVMC_OSAKA, .gas = GAS, .nested = true,
     .code = "5f5f5f5f" PUSH_INNER "620186a0f4" RET, .inner_code = "600760015500",
     .want = {0, 24733, 0, WORD_1, "sc0[01]=07;"}},
    /* LOG0 2+2+375 three times, CALL 10+3+3+2600, POP 2 */
    {.name = "logs-around-child", .rev = EVMC_OSAKA, .gas = GAS, .nested = true,
     .code = "5f5fa05f5f5f5f5f" PUSH_INNER "620186a0f1505f5fa000", .inner_code = "5f5fa000",
     .want = {0, 3755, 0, "", "lc0();lc1();lc0();"}},
    /* 0->1 3+2+22100, DELEGATECALL 8+3+3+2600, 1->2 in the child 3+2+100, POP 2 */
    {.name = "slot-written-by-child", .rev = EVMC_OSAKA, .gas = GAS, .nested = true,
     .code = "60015f555f5f5f5f" PUSH_INNER "620186a0f45000", .inner_code = "60025f5500",
     .want = {0, 24826, 0, "", "sc0[0]=02;"}},
    /* 10->0 2+2+5000 refunds 4800, DELEGATECALL 2614, 0->10 in the child 105 takes back 2000, POP 2 */
    {.name = "child-takes-back-refund", .rev = EVMC_OSAKA, .gas = GAS, .nested = true, .setup = slot0_is_10,
     .code = "5f5f555f5f5f5f" PUSH_INNER "620186a0f45000", .inner_code = "600a5f5500",
     .want = {0, 7725, 2800, "", "sc0[0]=0a;"}},
    /* 5 + 13; the host has moved the value before it runs the message */
    {.name = "value-already-moved", .rev = EVMC_OSAKA, .gas = GAS, .value = 100, .setup = outer_has_100, .code = "47" RET,
     .want = {0, 18, 0, "0000000000000000000000000000000000000000000000000000000000000064", ""}},
    /* 17 + 2600 + 9000 - returned stipend 2300 + 13 */
    {.name = "nested-value-call", .rev = EVMC_OSAKA, .gas = GAS, .nested = true, .setup = outer_has_100,
     .code = TRANSFER RET, .inner_code = "00", .want = {0, 9330, 0, WORD_1, "bc0=95;bc1=5;"}},
    {.name = "child-reverts-value", .rev = EVMC_OSAKA, .gas = GAS, .nested = true, .setup = outer_has_100,
     .code = TRANSFER RET, .inner_code = "5f5ffd", .want = {0, 9334, 0, WORD_0, ""}},
    {.name = "parent-reverts-value", .rev = EVMC_OSAKA, .gas = GAS, .nested = true, .setup = outer_has_100,
     .code = TRANSFER "5f5ffd", .inner_code = "00", .want = {EVMC_REVERT, 9321, 0, "", ""}},
    /* 2 + 100 + 13; an earlier message of the transaction warmed the slot */
    {.name = "warm-slot-from-host", .rev = EVMC_OSAKA, .gas = GAS, .setup = slot0_is_warm, .code = "5f54" RET,
     .want = {0, 115, 0, WORD_2A, "sc0[0]=2a;"}},
    /* Cold SLOAD, POP, then the same slot (now warm). */
    {.name = "slot-read-twice", .rev = EVMC_OSAKA, .gas = GAS, .code = "5f54505f54" RET,
     .want = {0, 2219, 0, WORD_0, ""}},
    /* 2 + 100 + 13; an earlier message of the transaction wrote the slot */
    {.name = "transient-from-host", .rev = EVMC_OSAKA, .gas = GAS, .setup = transient0_is_42, .code = "5f5c" RET,
     .want = {0, 115, 0, WORD_2A, "tc0[0]=2a;"}},
    {.name = "transient-to-host", .rev = EVMC_OSAKA, .gas = GAS, .code = "602a5f5d00",
     .want = {0, 105, 0, "", "tc0[0]=2a;"}},
    /* 3 + 20 + 13 */
    {.name = "blockhash", .rev = EVMC_OSAKA, .gas = GAS, .code = "6103e740" RET,
     .want = {0, 36, 0, "00000000000000000000000000000000000000000000000000000000b10c03e7", ""}},
    {.name = "blockhash-current", .rev = EVMC_OSAKA, .gas = GAS, .code = "6103e840" RET,
     .want = {0, 36, 0, WORD_0, ""}},
    {.name = "blockhash-oldest", .rev = EVMC_OSAKA, .gas = GAS, .code = "6102e840" RET,
     .want = {0, 36, 0, "00000000000000000000000000000000000000000000000000000000b10c02e8", ""}},
    {.name = "blockhash-too-old", .rev = EVMC_OSAKA, .gas = GAS, .code = "6102e740" RET,
     .want = {0, 36, 0, WORD_0, ""}},
    /* 2 + 3 + 13 */
    {.name = "blobhash", .rev = EVMC_OSAKA, .gas = GAS, .code = "5f49" RET,
     .want = {0, 18, 0, "010000000000000000000000000000000000000000000000000000000000b10b", ""}},
    /* 3 + 5000 + cold account 2600 + new account 25000 */
    {.name = "selfdestruct", .rev = EVMC_OSAKA, .gas = GAS, .setup = outer_has_100, .code = PUSH_HEIR "ff",
     .want = {0, 32603, 0, "", "bbe=100;bc0=0;dc0>be;"}},
    {.name = "selfdestruct-fresh", .rev = EVMC_OSAKA, .gas = GAS, .setup = fresh_outer_has_100,
     .code = PUSH_HEIR "ff", .want = {0, 32603, 0, "", "bbe=100;bc0=0;dc0>be;xc0;"}},
};
