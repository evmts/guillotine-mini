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
	child?: { halt: number; bytes: bigint }
}

// Cross exactly one complete child frame, and only for CALL's own result.
// A zero elsewhere on the caller's stack says nothing about this child.
function revertedCall(steps: readonly Step[], halt: number, slot: number): Producer | null {
	const end = steps[halt]
	const resume = steps[halt + 1]
	if (!valid(end, resume.depth + 1) || end.op !== 0xfd || end.error !== 'execution reverted' ||
		slot !== resume.stack.length - 1 || word(resume.stack[slot]) !== 0n) return null
	const bytes = word(end.stack.at(-2))
	if (bytes === null || word(end.stack.at(-1)) === null) return null
	for (let i = halt - 1; i >= Math.max(0, halt - 1024); i--) {
		const row = steps[i]
		const next = steps[i + 1]
		if (row?.error) return null
		if (valid(row, resume.depth)) {
			if (row.op !== 0xf1 || next.pc !== 0 || next.stack.length !== 0 || resume.pc !== row.pc + 1 ||
				row.stack.length !== slot + 7 || row.stack.some((v, j) =>
					word(v) === null || (j < slot && v !== resume.stack[j]))) return null
			return { step: i, op: row.op, value: 0n, key: word(row.stack.at(-2)), child: { halt, bytes } }
		}
		if (!valid(row, end.depth) || [0x00, 0xf3, 0xfd, 0xfe, 0xff].includes(row.op)) return null
		if (row.op === 0x56 || row.op === 0x57) {
			const condition = row.op === 0x56 ? 1n : word(row.stack.at(-2))
			if (condition === null || (condition === 0n ? next.pc !== row.pc + 1 :
				next.op !== 0x5b || word(row.stack.at(-1)) !== BigInt(next.pc))) return null
		} else if (nextPc(row) !== next.pc) return null
	}
	return null
}

// Follow a stack position, never a matching numeric value. Equal words can come
// from different sources. Stop at unsupported operations and unmatched frames.
function producer(steps: readonly Step[], end: number, fromTop: number): Producer | null {
	let slot = steps[end].stack.length - 1 - fromTop
	const value = word(steps[end].stack[slot])
	if (value === null) return null
	for (let i = end - 1; i >= Math.max(0, end - 96); i--) {
		const row = steps[i]
		const after = steps[i + 1]
		if (row?.depth === after.depth + 1 && value === 0n) return revertedCall(steps, i, slot)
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
	if (p.child && p.key !== null) {
		const address = '0x' + BigInt.asUintN(160, p.key).toString(16).padStart(40, '0')
		evidence.unshift(
			{ step: p.step, label: 'CALL (depth ' + steps[p.step].depth + ')', value: address },
			{ step: p.child.halt, label: 'REVERT (depth ' + steps[p.child.halt].depth + ')', value: 'CALL returned 0' },
		)
		return { evidence, fact: 'The inner call reverted. The caller tested its zero result', childBytes: p.child.bytes }
	}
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

// Recognize a complete return-data copy into memory at offset zero, immediately
// reverted from that same range. Never infer forwarding from equal sizes alone.
function forwardedBytes(steps: readonly Step[], last: number): bigint | null {
	if (last < 7) return null
	const halt = steps[last]
	const bytes = word(halt.stack.at(-2))
	if (bytes === null || word(halt.stack.at(-1)) !== 0n) return null
	const tail = steps.slice(last - 6)
	for (const [i, row] of tail.entries()) {
		if (!valid(row, halt.depth) || (i < 6 && (row.error || nextPc(row) !== tail[i + 1]?.pc))) return null
	}
	const [size, source, destination, copy, again, offset] = tail
	const base = halt.stack.slice(0, -2)
	function readsSize(row: Step, next: Step) {
		return row.op === 0x3d && row.stack.length === base.length && next.stack.length === base.length + 1 &&
			base.every((v, j) => v === row.stack[j] && v === next.stack[j]) && word(next.stack.at(-1)) === bytes
	}
	function pushesZero(row: Step, next: Step) {
		return row.op >= 0x5f && row.op <= 0x7f && word(next.stack.at(-1)) === 0n && follows(row, next)
	}
	if (!readsSize(size, source) || !pushesZero(source, destination) || !pushesZero(destination, copy) ||
		copy.op !== 0x3e || !readsSize(again, offset) || !pushesZero(offset, halt)) return null
	return bytes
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
	const forwarded = forwardedBytes(steps, last)
	for (let i = last - (forwarded === null ? 1 : 7); i >= Math.max(0, last - 48); i--) {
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
			if (!check || (forwarded !== null && check.childBytes !== forwarded)) {
				return limited('The last branch led to REVERT, but its input could not be traced.', i)
			}
			const evidence = [...check.evidence, { step: i, label: 'JUMPI', value: taken ? 'Jumped to PC ' + next.pc : 'Did not jump' }]
			let action = taken ? '. The jump led to REVERT.' : '. Execution continued without jumping and reached REVERT.'
			if (forwarded !== null) {
				const size = show(forwarded) + (forwarded === 1n ? ' byte' : ' bytes')
				evidence.push({ step: last - 3, label: 'RETURNDATACOPY', value: size })
				const payload = forwarded === 0n ? 'no data' : 'the same ' + size
				action = (taken ? ', jumped' : ', did not jump') + ' and reverted with ' + payload + '.'
			}
			return {
				confidence: 'observed', failureStep: last, branchStep: i,
				summary: check.fact + action, evidence,
			}
		}
		if (op === 0x5b && steps[i - 1]?.op !== 0x57) break
	}
	return limited(unknown)
}
