// The playground records EIP-3155 snapshots *before* each opcode, top of stack last.
// Read only this run's trace. Form fields may have changed since execution.
interface Step {
	pc: number
	op: number
	depth: number
	stack: readonly string[]
	error?: string
}

interface Evidence {
	step: number
	label: string
	value: string
}

export interface FailureExplanation {
	confidence: 'observed' | 'limited'
	summary: string
	failureStep: number | null
	branchStep: number | null
	evidence: Evidence[]
}

function word(raw: unknown): bigint | null {
	return typeof raw === 'string' && raw.length <= 66 && /^0x[0-9a-f]{1,64}$/i.test(raw) ? BigInt(raw) : null
}

function show(value: bigint): string {
	return value <= 999_999_999n ? String(value) : '0x' + value.toString(16)
}

function valid(row: Step, depth: number): boolean {
	return !!row && row.depth === depth && Number.isSafeInteger(depth) && depth >= 0 &&
		Number.isSafeInteger(row.pc) && row.pc >= 0 && Number.isInteger(row.op) &&
		Array.isArray(row.stack) && row.stack.length <= 1024
}

function nextPc({ pc, op }: Step): number {
	return pc + 1 + (op >= 0x60 && op <= 0x7f ? op - 0x5f : 0)
}

interface Producer {
	step: number
	op: number
	value: bigint
	key: bigint | null
}

// Follow a stack position, never a matching numeric value. Equal words can come
// from different sources. Stop at unsupported operations and frame boundaries.
function producer(steps: readonly Step[], end: number, fromTop: number): Producer | null {
	let slot = steps[end].stack.length - 1 - fromTop
	const value = word(steps[end].stack[slot])
	if (value === null) return null
	for (let i = end - 1; i >= Math.max(0, end - 96); i--) {
		const row = steps[i]
		const after = steps[i + 1]
		if (!valid(row, after.depth) || row.error || nextPc(row) !== after.pc) return null
		const { op, stack } = row
		const n = stack.length
		if (word(after.stack[slot]) !== value) return null
		if (op >= 0x80 && op <= 0x8f) {
			const source = n - (op - 0x7f)
			if (source < 0 || after.stack.length !== n + 1) return null
			if (slot === n) slot = source
		} else if (op >= 0x90 && op <= 0x9f) {
			const source = n - 1 - (op - 0x8f)
			if (source < 0 || after.stack.length !== n) return null
			if (slot === n - 1) slot = source
			else if (slot === source) slot = n - 1
		} else if (op === 0x50) {
			if (after.stack.length !== n - 1) return null
		} else {
			const push = op >= 0x5f && op <= 0x7f
			let consumed: number
			if (push || op === 0x34 || op === 0x36) consumed = 0
			else if (op === 0x35 || op === 0x54 || op === 0x15) consumed = 1
			else if (op === 0x10 || op === 0x11 || op === 0x14) consumed = 2
			else return null
			if (n < consumed || after.stack.length !== n - consumed + 1) return null
			if (slot === n - consumed) {
				if (push && (value >> BigInt(8 * (op - 0x5f))) !== 0n) return null
				return { step: i, op, value, key: word(stack[n - 1]) }
			}
		}
	}
	return null
}

function input(p: Producer | null): Evidence | null {
	if (!p) return null
	const { step, op, key } = p
	const value = show(p.value)
	if (op === 0x34) return { step, label: 'Call value', value: value + ' wei' }
	if (op === 0x36) return { step, label: 'Calldata size', value: value + ' bytes' }
	if (op === 0x35 && key !== null) return { step, label: 'Calldata word at byte ' + show(key), value }
	if (op === 0x54 && key !== null) return { step, label: 'Storage slot ' + show(key), value }
	if (op >= 0x5f && op <= 0x7f) return { step, label: 'Constant', value }
	return null
}

function describe(steps: readonly Step[], branch: number) {
	const evidence: Evidence[] = []
	let p = producer(steps, branch, 1)
	// Compilers commonly negate a comparison before jumping to the success path.
	for (let depth = 0; p?.op === 0x15 && depth < 4; depth++) {
		if (p.key === null || p.value !== BigInt(p.key === 0n)) return null
		evidence.unshift({ step: p.step, label: 'ISZERO', value: String(p.value === 1n) })
		p = producer(steps, p.step, 0)
	}
	if (!p) return null
	const direct = input(p)
	if (direct) {
		if (p.op >= 0x5f) return null
		return { evidence: [direct, ...evidence], fact: direct.label + ' was ' + direct.value }
	}
	if (![0x10, 0x11, 0x14].includes(p.op)) return null
	const a = producer(steps, p.step, 0)
	const b = producer(steps, p.step, 1)
	const left = input(a)
	const right = input(b)
	if (!a || !b || !left || !right || (a.op >= 0x5f && b.op >= 0x5f)) return null
	const gt = p.op === 0x11
	const eq = p.op === 0x14
	const result = eq ? a.value === b.value : gt ? a.value > b.value : a.value < b.value
	if (p.value !== BigInt(result)) return null
	const relation = eq ? (result ? 'equaled' : 'differed from')
		: gt ? (result ? 'exceeded' : 'did not exceed') : (result ? 'was below' : 'was at least')
	const predicate = eq ? 'EQ' : gt ? 'GT' : 'LT'
	const reads = left.step === right.step ? [left] : [left, right].sort((x, y) => x.step - y.step)
	const fact = left.label + ' (' + left.value + ') ' + relation + ' ' + right.label.toLowerCase() + ' (' + right.value + ')'
	return { evidence: [...reads, { step: p.step, label: predicate, value: String(result) }, ...evidence], fact }
}

// The path after the branch may build a revert payload, but must be
// straight-line. Check the transitions as well as the program counters.
function follows(row: Step, next: Step): boolean {
	const { op, stack } = row
	const n = stack.length
	if (op !== 0x57 && nextPc(row) !== next.pc) return false
	const after = next.stack
	if (op === 0x50 || op === 0x52 || op === 0x53 || op === 0x57) {
		if (after.length !== n - (op === 0x50 ? 1 : 2)) return false
		return after.every((value, slot) => value === stack[slot])
	}
	if (op === 0x5b) return after.length === n && stack.every((value, slot) => value === after[slot])
	if (op >= 0x90 && op <= 0x9f) {
		const other = n - 1 - (op - 0x8f)
		return other >= 0 && after.length === n && after.every((value, slot) =>
			value === stack[slot === n - 1 ? other : slot === other ? n - 1 : slot])
	}
	if (after.length !== n + 1 || !stack.every((value, slot) => value === after[slot])) return false
	if (op >= 0x80 && op <= 0x8f) return n >= op - 0x7f && after[n] === stack[n - (op - 0x7f)]
	const value = word(after[n])
	return op >= 0x5f && op <= 0x7f && value !== null && (value >> BigInt(8 * (op - 0x5f))) === 0n
}

/** Explain a directly observed branch into REVERT without predicting alternate runs. */
export function explainFailure({ success, steps }: { success: boolean; steps: readonly Step[] }): FailureExplanation | null {
	if (success) return null
	const last = steps.length - 1
	const halt = steps[last]
	function limited(summary: string, branchStep: number | null = null): FailureExplanation {
		return { confidence: 'limited', summary, failureStep: halt ? last : null, branchStep, evidence: [] }
	}
	if (!halt) return limited('No opcode trace was recorded for this failure.')
	if (halt.depth !== steps[0]?.depth) return limited('The trace ends inside a nested call. The outer failure is unclear.')
	if (halt.error && halt.error !== 'execution reverted') return limited('Execution stopped at PC ' + halt.pc + ' with ' + halt.error + '.')
	if (halt.op === 0xfe) return limited('The EVM encountered INVALID at PC ' + halt.pc + '.')
	if (halt.op !== 0xfd) return limited('The trace does not show which input caused the failure.')
	const unknown = 'The contract reverted. The trace does not establish which input led to it.'
	if (!valid(halt, halt.depth) || word(halt.stack.at(-1)) === null || word(halt.stack.at(-2)) === null) return limited(unknown)

	// Only cross simple revert setup. Do not attach a previous guard to a
	// separate control-flow block, a call, or an unrelated later operation.
	for (let i = last - 1; i >= Math.max(0, last - 48); i--) {
		const row = steps[i]
		const next = steps[i + 1]
		if (!valid(row, halt.depth) || row.error || !follows(row, next)) break
		const { op, stack } = row
		if (op === 0x57) {
			const dest = word(stack.at(-1))
			const condition = word(stack.at(-2))
			if (dest === null || condition === null) break
			const taken = condition !== 0n
			if (taken ? next.op !== 0x5b || dest !== BigInt(next.pc) : next.pc !== row.pc + 1) break
			// If both paths reach the same instruction the condition cannot explain it.
			if (next.op === 0x5b && dest === BigInt(row.pc + 1)) break
			const check = describe(steps, i)
			if (!check) return limited('The last branch led to REVERT, but its input could not be traced.', i)
			const action = taken ? 'The jump led to REVERT.' : 'Execution continued without jumping and reached REVERT.'
			return {
				confidence: 'observed', failureStep: last, branchStep: i,
				summary: check.fact + '. ' + action,
				evidence: [...check.evidence, { step: i, label: 'JUMPI', value: taken ? 'Jumped to PC ' + next.pc : 'Did not jump' }],
			}
		}
		if (op === 0x5b && steps[i - 1]?.op !== 0x57) break
	}
	return limited(unknown)
}
