// SLOAD(1), CALLDATALOAD(0), GT. Jump to the revert block at pc 11
// only when the requested amount is greater than the allowance.
export const allowanceCode = '0x60015460003511600b57005b60006000fd'
export const allowanceSlot = { slot: '0x01', value: '0x28' }

export function amountWord(amount: 40 | 100): string {
	return '0x' + amount.toString(16).padStart(64, '0')
}
