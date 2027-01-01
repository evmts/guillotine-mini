import assert from 'node:assert/strict'
import test from 'node:test'
import { explainFailure } from '../src/components/explainFailure.ts'

type Step = { pc: number; op: number; depth: number; stack: string[] }
type Source = { step: number; label: string; value: number }
const hex = (n: number) => '0x' + n.toString(16)

type Shuffle = { op: number; name: string; apply<T>(stack: T[]): void }

const shuffles: Shuffle[] = [
	{ op: 0x50, name: 'POP', apply: s => s.shift() },
	...Array.from({ length: 16 }, (_, i) => ({
		op: 0x80 + i,
		name: 'DUP' + (i + 1),
		apply: <T>(s: T[]) => s.unshift(s[i]),
	})),
	...Array.from({ length: 16 }, (_, i) => ({
		op: 0x90 + i,
		name: 'SWAP' + (i + 1),
		apply<T>(s: T[]) {
			;[s[0], s[i + 1]] = [s[i + 1], s[0]]
		},
	})),
]
const comparisons = [
	{ op: 0x10, name: 'LT', compare: (a: number, b: number) => a < b },
	{ op: 0x11, name: 'GT', compare: (a: number, b: number) => a > b },
	{ op: 0x14, name: 'EQ', compare: (a: number, b: number) => a === b },
]

// Run forward with source identities, top first. Only untagged, bottom-first
// snapshots go to the debugger. DUP preserves identity even if all reads agree.
function checkGuard(equal: boolean, first: Shuffle, second: Shuffle, comparison?: (typeof comparisons)[number]) {
	const steps: Step[] = []
	const stack: Source[] = []
	let pc = 0
	function record(op: number, ...extra: number[]) {
		const words = stack.map(s => hex(s.value)).reverse()
		steps.push({ pc, op, depth: 1, stack: words.concat(extra.map(hex)) })
		pc += op === 0x60 ? 2 : 1
		return steps.length - 1
	}

	// Eighteen initial words keep even POP followed by SWAP16 in bounds.
	for (let slot = 0; slot < 17; slot++) {
		record(0x60)
		stack.unshift({ step: record(0x54, slot), label: 'Storage slot ' + slot, value: equal ? 0 : slot + 1 })
	}
	stack.unshift({ step: record(0x60), label: 'Constant', value: equal ? 0 : 18 })
	for (const shuffle of [first, second]) {
		record(shuffle.op)
		shuffle.apply(stack)
	}

	const operands = stack.slice(0, comparison ? 2 : 1)
	const expected = [...new Set(operands)]
		.sort((a, b) => a.step - b.step)
		.map(({ step, label, value }) => ({ step, label, value: String(value) }))
	let condition = operands[0].value
	if (comparison) {
		const result = comparison.compare(condition, operands[1].value)
		expected.push({ step: record(comparison.op), label: comparison.name, value: String(result) })
		condition = Number(result)
	}
	stack.splice(0, operands.length)
	// Taken paths skip a STOP. Untaken paths fall through to the revert
	// with a jump target just beyond it.
	const target = pc + (condition ? 4 : 6)
	record(0x60, condition)
	const branch = record(0x57, condition, target)
	if (condition) {
		pc = target
		record(0x5b)
	}
	record(0x5f)
	record(0x5f, 0)
	const halt = record(0xfd, 0, 0)
	expected.push({ step: branch, label: 'JUMPI', value: condition ? 'Jumped to PC ' + target : 'Did not jump' })

	const context = [equal ? 'zeros' : 'distinct', first.name, second.name, comparison?.name ?? 'direct'].join(' ')
	const answer = explainFailure({ success: false, steps })
	assert.ok(answer, context)
	assert.equal(answer.branchStep, branch, context)
	assert.equal(answer.failureStep, halt, context)
	const hasRead = operands.some(source => source.label !== 'Constant')
	assert.equal(answer.confidence, hasRead ? 'observed' : 'limited', context)
	assert.deepEqual(answer.evidence, hasRead ? expected : [], context)
}

test('guard evidence follows source identities through every ordered pair of POP, DUP1–16 and SWAP1–16', () => {
	for (const equal of [true, false]) {
		for (const first of shuffles) {
			for (const second of shuffles) {
				checkGuard(equal, first, second)
				for (const comparison of comparisons) checkGuard(equal, first, second, comparison)
			}
		}
	}
})

// Start after 17 PUSH1s. The call value selects a revert block containing
// one stack operation. Carry any changed word through the entire suffix so
// only the transition under test disagrees with EVM semantics.
function revertSetup(operation: Shuffle, changed?: number) {
	const stack = Array.from({ length: 17 }, (_, i) => 17 - i)
	const steps: Step[] = []
	function record(pc: number, op: number, ...extra: number[]) {
		steps.push({ pc, op, depth: 1, stack: [...stack].reverse().concat(extra).map(hex) })
	}
	record(34, 0x34)
	record(35, 0x60, 1)
	record(37, 0x57, 1, 39)
	record(39, 0x5b)
	record(40, operation.op)
	operation.apply(stack)
	if (changed !== undefined) stack[changed] = 255
	record(41, 0x5f)
	record(42, 0x5f, 0)
	record(43, 0xfd, 0, 0)
	return explainFailure({ success: false, steps })
}

test('revert setup preserves every surviving stack word, including both sides of a SWAP', () => {
	const store = (stack: unknown[]) => stack.splice(0, 2)
	for (const operation of [
		...shuffles,
		{ op: 0x52, name: 'MSTORE', apply: store },
		{ op: 0x53, name: 'MSTORE8', apply: store },
	]) {
		const valid = revertSetup(operation)
		assert.equal(valid?.confidence, 'observed', operation.name)
		assert.deepEqual(valid.evidence, [
			{ step: 0, label: 'Call value', value: '1 wei' },
			{ step: 2, label: 'JUMPI', value: 'Jumped to PC 39' },
		])

		const slots = Array.from({ length: 17 }, (_, i) => i)
		operation.apply(slots)
		for (let i = 0; i < slots.length; i++) {
			const context = operation.name + ' changed slot ' + i + ' from top'
			const inconsistent = revertSetup(operation, i)
			assert.equal(inconsistent?.confidence, 'limited', context)
			assert.equal(inconsistent.branchStep, null, context)
			assert.deepEqual(inconsistent.evidence, [], context)
		}
	}
})

// Repeated DUP1 keeps the original zero as the branch condition's sole
// producer. PUSH0s after the branch build an empty revert payload.
function distantGuard(duplicates: number, pushes: number) {
	const steps: Step[] = []
	const stack: string[] = []
	function record(op: number) {
		steps.push({ pc: steps.length, op, depth: 1, stack: [...stack] })
	}
	record(0x36) // CALLDATASIZE
	stack.push('0x0')
	for (let i = 0; i < duplicates; i++) {
		record(0x80)
		stack.push('0x0')
	}
	record(0x5f) // Destination zero is never taken.
	stack.push('0x0')
	record(0x57)
	stack.splice(-2)
	for (let i = 0; i < pushes; i++) {
		record(0x5f)
		stack.push('0x0')
	}
	record(0xfd)
	return explainFailure({ success: false, steps })
}

test('the 96-step input and 48-step branch lookbacks are inclusive and independent', () => {
	const atBothLimits = distantGuard(94, 47)
	assert.equal(atBothLimits?.confidence, 'observed')
	assert.equal(atBothLimits.failureStep, 144)
	assert.deepEqual(atBothLimits.evidence, [
		{ step: 0, label: 'Calldata size', value: '0 bytes' },
		{ step: 96, label: 'JUMPI', value: 'Did not jump' },
	])

	const beyondInput = distantGuard(95, 47)
	assert.equal(beyondInput?.confidence, 'limited')
	assert.equal(beyondInput.branchStep, 97)
	assert.deepEqual(beyondInput.evidence, [])

	const beyondBranch = distantGuard(94, 48)
	assert.equal(beyondBranch?.confidence, 'limited')
	assert.equal(beyondBranch.branchStep, null)
	assert.deepEqual(beyondBranch.evidence, [])
})
