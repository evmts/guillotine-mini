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
