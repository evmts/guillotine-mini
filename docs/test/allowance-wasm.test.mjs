// Run with Node 24+ after building the playground reactor with zig build wasm.
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { WASI } from 'node:wasi'
import { allowanceCode, allowanceSlot, amountWord } from '../src/components/allowancePreset.ts'
import { nestedCaller, nestedVault } from '../src/components/nestedPreset.ts'
import { explainFailure } from '../src/components/explainFailure.ts'

// PLAYGROUND_WASM lets the deployment check exercise the exact bytes served.
const wasm = process.env.PLAYGROUND_WASM ?? new URL('../../zig-out/bin/guillotine_mini.wasm', import.meta.url)

async function execute(amount, bytecode = allowanceCode, childCode) {
	const wasi = new WASI({ version: 'preview1' })
	const { instance } = await WebAssembly.instantiate(await readFile(wasm), {
		wasi_snapshot_preview1: wasi.wasiImport,
		env: { js_opcode_callback: () => 0, js_precompile_callback: () => 0 },
	})
	wasi.initialize(instance)
	const api = instance.exports
	const buffers = []
	function alloc(buf) {
		const ptr = api.evm_alloc(buf.length)
		assert.ok(ptr)
		new Uint8Array(api.memory.buffer, ptr, buf.length).set(buf)
		buffers.push([ptr, buf.length])
		return ptr
	}
	const word = value => alloc(Buffer.from(value.slice(2).padStart(64, '0'), 'hex'))
	const handle = api.evm_create(alloc(Buffer.from('osaka')), 5, 0)
	assert.ok(handle)
	try {
		const target = alloc(Buffer.from('0200'.padStart(40, '0'), 'hex'))
		const caller = alloc(Buffer.from('aa'.padStart(40, '0'), 'hex'))
		if (childCode) {
			const vault = alloc(Buffer.from('0202'.padStart(40, '0'), 'hex'))
			const child = Buffer.from(childCode.slice(2), 'hex')
			assert.ok(api.evm_set_code(handle, vault, alloc(child), child.length))
		}
		const code = Buffer.from(bytecode.slice(2), 'hex')
		assert.ok(api.evm_set_storage(handle, target, word(allowanceSlot.slot), word(allowanceSlot.value)))
		assert.ok(api.evm_set_bytecode(handle, alloc(code), code.length))
		assert.ok(api.evm_set_execution_context(handle, 100000n, caller, target, word('0x0'), word(amountWord(amount)), 32))
		api.evm_enable_tracing(handle, 1, 0, 0, 1)
		const success = api.evm_execute(handle) === 1
		const size = api.evm_get_trace_json_len(handle)
		const ptr = alloc(Buffer.alloc(size))
		assert.equal(api.evm_get_trace_json(handle, ptr, size), size)
		const steps = Buffer.from(api.memory.buffer, ptr, size).toString().trim().split('\n').map(line => JSON.parse(line))
		assert.equal(steps.pop().pass, success)
		return { success, steps }
	} finally {
		api.evm_destroy(handle)
		for (const [ptr, len] of buffers.reverse()) api.evm_free(ptr, len)
	}
}

test('real payroll trace shows the two input reads, comparison, jump and failure', async () => {
	const result = await execute(100)
	assert.equal(result.success, false)
	const explanation = explainFailure(result)
	assert.equal(explanation.confidence, 'observed')
	assert.deepEqual(explanation.evidence.map(({ step }) => result.steps[step].opName),
		['SLOAD', 'CALLDATALOAD', 'GT', 'JUMPI'])
	assert.deepEqual(explanation.evidence.slice(0, 2).map(item => item.value), ['40', '100'])
	assert.equal(result.steps[explanation.failureStep].opName, 'REVERT')
})

test('a payment at the allowance succeeds without a failure explanation', async () => {
	const result = await execute(40)
	assert.equal(result.success, true)
	assert.equal(explainFailure(result), null)
})

test('a real nested failure links the vault error to the caller that forwards it', async () => {
	const result = await execute(0, nestedCaller, nestedVault)
	assert.equal(result.success, false)
	const explanation = explainFailure(result)
	assert.equal(explanation.confidence, 'observed')
	assert.deepEqual(explanation.evidence.map(({ step }) => {
		const { opName, depth } = result.steps[step]
		return [opName, depth]
	}), [['CALL', 1], ['REVERT', 2], ['JUMPI', 1], ['RETURNDATACOPY', 1]])
	assert.match(explanation.summary, /100 bytes/)
	assert.equal(result.steps[explanation.failureStep].depth, 1)
	assert.equal(result.steps[explanation.failureStep].opName, 'REVERT')
})

test('a successful vault call takes the other branch and a caught error stays caught', async () => {
	const success = await execute(0, nestedCaller, '0x00')
	assert.equal(success.success, true)
	assert.equal(explainFailure(success), null)
	const ignore = nestedCaller.slice(0, 2 + 18 * 2) + '5000' // POP, STOP
	const caught = await execute(0, ignore, nestedVault)
	assert.ok(caught.steps.some(row => row.depth === 2 && row.opName === 'REVERT'))
	assert.equal(caught.success, true)
	assert.equal(explainFailure(caught), null)
})
