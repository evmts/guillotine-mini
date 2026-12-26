import assert from 'node:assert/strict'
import test from 'node:test'
import { explainFailure } from '../src/components/explainFailure.ts'

function step(pc: number, op: number, ...stack: string[]) {
	return { pc, op, depth: 1, stack }
}

// Observed pre-op snapshots for 60015460003511600b57005b60006000fd.
// The trace also includes gas, memory, etc. None is necessary for this check.
function limitTrace() {
	return [
		step(0, 0x60),
		step(2, 0x54, '0x1'),
		step(3, 0x60, '0x28'),
		step(5, 0x35, '0x28', '0x0'),
		step(6, 0x11, '0x28', '0x64'),
		step(7, 0x60, '0x1'),
		step(9, 0x57, '0x1', '0xb'),
		step(11, 0x5b),
		step(12, 0x60),
		step(14, 0x60, '0x0'),
		{ ...step(16, 0xfd, '0x0', '0x0'), error: 'execution reverted' },
	]
}

function fail(steps: ReturnType<typeof step>[]) {
	const explanation = explainFailure({ success: false, steps })
	assert.ok(explanation)
	return explanation
}

test('WASM guard links both observed reads, comparison and taken branch to the correct steps', () => {
	const steps = limitTrace()
	const before = structuredClone(steps)
	const answer = fail(steps)
	assert.equal(answer.confidence, 'observed')
	assert.equal(answer.failureStep, 10)
	assert.equal(answer.branchStep, 6)
	assert.equal(answer.summary, 'Calldata word at byte 0 (100) exceeded storage slot 1 (40). The jump led to REVERT.')
	assert.deepEqual(answer.evidence, [
		{ step: 1, label: 'Storage slot 1', value: '40' },
		{ step: 3, label: 'Calldata word at byte 0', value: '100' },
		{ step: 4, label: 'GT', value: 'true' },
		{ step: 6, label: 'JUMPI', value: 'Jumped to PC 11' },
	])
	assert.deepEqual(steps, before)
})

test('equal words stay attached to separate reads and a nonzero calldata offset', () => {
	const steps = limitTrace()
	steps[3].stack[1] = '0x24'
	steps[4] = step(6, 0x14, '0x28', '0x28')
	const answer = fail(steps)
	assert.match(answer.summary, /byte 36 \(40\) equaled storage slot 1 \(40\)/)
	assert.deepEqual(answer.evidence.map(e => e.step), [1, 3, 4, 6])
})

test('nonpayable-style check preserves call value through DUP1 and a false ISZERO', () => {
	const answer = fail([
		step(0, 0x34),
		step(1, 0x80, '0x9'),
		step(2, 0x15, '0x9', '0x9'),
		step(3, 0x60, '0x9', '0x0'),
		step(5, 0x57, '0x9', '0x0', '0x9'),
		step(6, 0x5f, '0x9'),
		step(7, 0x80, '0x9', '0x0'),
		step(8, 0xfd, '0x9', '0x0', '0x0'),
	])
	assert.equal(answer.confidence, 'observed')
	assert.match(answer.summary, /Call value was 9 wei.*without jumping/)
	assert.deepEqual(answer.evidence.map(e => e.value), ['9 wei', 'false', 'Did not jump'])
})

test('SWAP1 and LT compare in EVM pop order without rounding 256-bit words', () => {
	const high = '0x' + 'ff'.repeat(32)
	const answer = fail([
		step(0, 0x34), step(1, 0x60, '0x1'), step(3, 0x54, '0x1', '0x5'),
		step(4, 0x90, '0x1', high), step(5, 0x10, high, '0x1'),
		...limitTrace().slice(5).map(s => ({ ...s, pc: s.pc - 1 })),
	].map(s => s.op === 0x57 ? step(8, 0x57, '0x1', '0xa') : s))
	assert.match(answer.summary, /Call value \(1 wei\) was below storage slot 5/)
	assert.equal(answer.evidence[1].value, high)
})

test('a successful outer transaction can include a handled revert', () => {
	assert.equal(explainFailure({ success: true, steps: limitTrace() }), null)
	assert.equal(fail([]).failureStep, null)
	assert.equal(fail([step(0, 0xfd, '0x0', '0x0')]).confidence, 'limited')
	assert.match(fail([step(0, 0xfe)]).summary, /INVALID/)
	const outOfGas = { ...step(0, 0xfd, '0x0', '0x0'), error: 'out of gas' }
	assert.match(fail([outOfGas]).summary, /out of gas/)
})

test('gaps, frame changes and inconsistent traces never produce input attribution', () => {
	for (const change of [
		(s: ReturnType<typeof limitTrace>) => { s.splice(3, 1) },
		(s: ReturnType<typeof limitTrace>) => { s[3].depth = 2 },
		(s: ReturnType<typeof limitTrace>) => { s[10].depth = 2 },
		(s: ReturnType<typeof limitTrace>) => { s[4].stack[1] = '0x1' }, // GT would be false
		(s: ReturnType<typeof limitTrace>) => { s[4].stack[0] = '0x2' }, // Unexplained stack change
		(s: ReturnType<typeof limitTrace>) => { s[6].stack[1] = '0x2a' }, // Wrong jump destination
		(s: ReturnType<typeof limitTrace>) => { s[6].stack[0] = '0x' + 'f'.repeat(65) },
		(s: ReturnType<typeof limitTrace>) => { s[1].stack = [] },
		(s: ReturnType<typeof limitTrace>) => { s[1].stack = ['xyz'] },
		(s: ReturnType<typeof limitTrace>) => { s[3].op = 0x51 }, // MLOAD needs a memory history
		(s: ReturnType<typeof limitTrace>) => { s[8].op = 0xf1 }, // Another call after the jump
		(s: ReturnType<typeof limitTrace>) => { s[9].pc = 15 },
	]) {
		const steps = limitTrace()
		change(steps)
		const answer = fail(steps)
		assert.equal(answer.confidence, 'limited', String(change))
		assert.deepEqual(answer.evidence, [])
	}
})

test('a fifth ISZERO never becomes a spurious comparison against an unrelated lower word', () => {
	const steps = [
		step(0, 0x36), step(1, 0x34, '0x4'),
		...['0x0', '0x1', '0x0', '0x1', '0x0'].map((v, i) => step(2 + i, 0x15, '0x4', v)),
		step(7, 0x60, '0x4', '0x1'),
		step(9, 0x57, '0x4', '0x1', '0xb'),
		step(11, 0x5b, '0x4'), step(12, 0x5f, '0x4'),
		step(13, 0x5f, '0x4', '0x0'), step(14, 0xfd, '0x4', '0x0', '0x0'),
	]
	const answer = fail(steps)
	assert.equal(answer.confidence, 'limited')
	assert.deepEqual(answer.evidence, [])
})

test('malformed revert setup and jumps into an unrelated block cannot explain a failure', () => {
	for (const change of [
		(s: ReturnType<typeof limitTrace>) => { s[8] = step(12, 0x80) }, // DUP1 on an empty stack
		(s: ReturnType<typeof limitTrace>) => { s[9].stack[0] = '0x1' }, // Bottom changed during PUSH1
		(s: ReturnType<typeof limitTrace>) => { s[10].stack[1] = '0x100' }, // Value wider than PUSH1
		(s: ReturnType<typeof limitTrace>) => { s[10].stack.pop() },
		(s: ReturnType<typeof limitTrace>) => { s[7].op = 0x5f },
		(s: ReturnType<typeof limitTrace>) => { s[8].depth = 2 },
	]) {
		const steps = limitTrace()
		change(steps)
		assert.equal(fail(steps).confidence, 'limited', String(change))
	}
})

test('fallthrough into a JUMPDEST only explains a branch with a different target', () => {
	const steps = [
		step(0, 0x34), step(1, 0x60, '0x0'), step(3, 0x57, '0x0', '0x8'),
		step(4, 0x5b), step(5, 0x5f), step(6, 0x5f, '0x0'), step(7, 0xfd, '0x0', '0x0'),
	]
	assert.match(fail(steps).summary, /Call value was 0 wei.*without jumping/)
	steps[2].stack[1] = '0x4'
	assert.equal(fail(steps).confidence, 'limited')
})

// The caller tests CALL's success bit, then forwards the entire child payload.
// Use a short child that reverts with 32 bytes of zero-initialized memory.
function nestedTrace() {
	return [
		step(17, 0xf1, '0x0', '0x0', '0x0', '0x0', '0x0', '0x202', '0x186a0'),
		{ ...step(0, 0x60), depth: 2 },
		{ ...step(2, 0x5f, '0x20'), depth: 2 },
		{ ...step(3, 0xfd, '0x20', '0x0'), depth: 2, error: 'execution reverted' },
		step(18, 0x60, '0x0'),
		step(20, 0x57, '0x0', '0x1f'),
		step(21, 0x3d),
		step(22, 0x60, '0x20'),
		step(24, 0x60, '0x20', '0x0'),
		step(26, 0x3e, '0x20', '0x0', '0x0'),
		step(27, 0x3d),
		step(28, 0x60, '0x20'),
		{ ...step(30, 0xfd, '0x20', '0x0'), error: 'execution reverted' },
	]
}

test('links the child revert to the caller’s result check and full return-data copy', () => {
	const steps = nestedTrace()
	const answer = fail(steps)
	assert.equal(answer.confidence, 'observed')
	assert.equal(answer.branchStep, 5)
	assert.equal(answer.failureStep, 12)
	assert.match(answer.summary, /inner call reverted.*same 32 bytes/)
	assert.deepEqual(answer.evidence, [
		{ step: 0, label: 'CALL (depth 1)', value: '0x' + '202'.padStart(40, '0') },
		{ step: 3, label: 'REVERT (depth 2)', value: 'CALL returned 0' },
		{ step: 5, label: 'JUMPI', value: 'Did not jump' },
		{ step: 9, label: 'RETURNDATACOPY', value: '32 bytes' },
	])
	assert.equal(explainFailure({ success: true, steps }), null)
})

test('a caller can test a duplicated and inverted result without forwarding data', () => {
	const steps = [
		...nestedTrace().slice(0, 4),
		step(18, 0x80, '0x0'), step(19, 0x15, '0x0', '0x0'),
		step(20, 0x60, '0x0', '0x1'), step(22, 0x57, '0x0', '0x1', '0x18'),
		step(24, 0x5b, '0x0'), step(25, 0x5f, '0x0'),
		step(26, 0x5f, '0x0', '0x0'), step(27, 0xfd, '0x0', '0x0', '0x0'),
	]
	const answer = fail(steps)
	assert.deepEqual(answer.evidence.map(e => e.step), [0, 3, 5, 7])
	assert.match(answer.summary, /inner call reverted.*jump led to REVERT/)
	assert.doesNotMatch(answer.summary, /bytes/)
})

test('ignoring the child failure and testing an unrelated zero cannot implicate the child', () => {
	const call = nestedTrace().slice(0, 4)
	const answer = fail([
		...call, step(18, 0x50, '0x0'), step(19, 0x34),
		step(20, 0x60, '0x0'), step(22, 0x57, '0x0', '0x1a'),
		step(23, 0x5f), step(24, 0x5f, '0x0'), step(25, 0xfd, '0x0', '0x0'),
	])
	assert.match(answer.summary, /Call value was 0 wei/)
	assert.deepEqual(answer.evidence.map(e => e.step), [5, 7])
	const ignored = fail([...call, step(18, 0x50, '0x0'), ...nestedTrace().slice(6).map(s => ({ ...s, pc: s.pc - 2 }))])
	assert.equal(ignored.confidence, 'limited')
	assert.deepEqual(ignored.evidence, [])
})

test('mismatched frames, exceptional exits and partial payloads remain unexplained', () => {
	for (const change of [
		(s: ReturnType<typeof nestedTrace>) => { s[0].op = 0xf4 }, // DELEGATECALL
		(s: ReturnType<typeof nestedTrace>) => { s[0].stack.shift() },
		(s: ReturnType<typeof nestedTrace>) => { s[1].stack.push('0x0') },
		(s: ReturnType<typeof nestedTrace>) => { s[2].depth = 3 },
		(s: ReturnType<typeof nestedTrace>) => { s.splice(2, 1) },
		(s: ReturnType<typeof nestedTrace>) => { s[3].op = 0xf3 },
		(s: ReturnType<typeof nestedTrace>) => { Object.assign(s[3], { error: 'out of gas' }) },
		(s: ReturnType<typeof nestedTrace>) => { s[3].stack[0] = '0x24' },
		(s: ReturnType<typeof nestedTrace>) => { s[4].pc++ },
		(s: ReturnType<typeof nestedTrace>) => { s[4].stack[0] = '0x1' },
		(s: ReturnType<typeof nestedTrace>) => { s[6].depth = 2 },
		(s: ReturnType<typeof nestedTrace>) => { s[7].stack[0] = '0x10' },
		(s: ReturnType<typeof nestedTrace>) => { s[9].stack[1] = '0x1' },
		(s: ReturnType<typeof nestedTrace>) => { s[9].stack[2] = '0x1' },
		(s: ReturnType<typeof nestedTrace>) => { s[9].op = 0x37 }, // CALLDATACOPY
		(s: ReturnType<typeof nestedTrace>) => { s[12].stack[1] = '0x1' },
	]) {
		const steps = nestedTrace()
		change(steps)
		const answer = fail(steps)
		assert.equal(answer.confidence, 'limited', String(change))
		assert.deepEqual(answer.evidence, [])
	}
})

test('the CALL flag must occupy the traced slot and preserve the caller’s lower words', () => {
	const steps = nestedTrace()
	for (const row of steps) {
		if (row.depth === 1) row.stack.unshift('0x0')
	}
	assert.equal(fail(steps).confidence, 'observed')
	steps[0].stack[0] = '0x1'
	assert.equal(fail(steps).confidence, 'limited')
	steps[0].stack[0] = '0x0'
	// Swap two equal zeros. The branch now tests the word from before CALL.
	steps.splice(4, 0, step(18, 0x90, '0x0', '0x0'))
	for (const row of steps.slice(5)) row.pc++
	assert.equal(fail(steps).confidence, 'limited')
})
