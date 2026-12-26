// CALL 0x0202. Jump to STOP on success. On failure copy the entire child
// return buffer into memory and revert with exactly those bytes.
export const nestedCaller = '0x60006000600060006000610202620186a0f1601f573d600060003e3d6000fd5b00'

// Read slot 1, discard it, then revert with Error("Insufficient vault balance").
// The message is hardcoded. It does not prove a particular balance was too low.
export const nestedVault =
	'0x600154506308c379a06000526020602052601a604052' +
	'79496e73756666696369656e74207661756c742062616c616e636560301b6060526064601cfd'
