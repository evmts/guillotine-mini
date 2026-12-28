// Optional integration check. Build docs with the WASM binary, then run
// node docs/test/playground-browser.cjs with Playwright and Chromium available.
// All requests are intercepted. The transaction lookup uses a delayed fixture.
const { chromium } = require('playwright')
const assert = require('node:assert/strict')
const { existsSync } = require('node:fs')
const { join } = require('node:path')

async function check(browser, width) {
	const page = await browser.newPage({ viewport: { width, height: 850 } })
	const errors = []
	page.on('pageerror', error => errors.push(error.message))
	await page.route('**/*', async route => {
		const url = new URL(route.request().url())
		if (url.origin !== 'https://mini.tevm.sh') return route.abort()
		const path = join(__dirname, '../dist/public', url.pathname, url.pathname.endsWith('/') ? 'index.html' : '')
		return existsSync(path) ? route.fulfill({ path }) : route.abort()
	})
	await page.goto('https://mini.tevm.sh/play/')
	page.setDefaultTimeout(10000)
	const linkedExample = () => page.evaluate(() => new URL(location.href).searchParams.get('example'))
	const preset = page.locator('.wp-root select').first()
	const panel = page.getByRole('region', { name: 'Failure analysis' })
	const success = page.locator('.wp-badge--ok')
	const click = name => page.getByRole('button', { name }).first().click()
	await success.waitFor()
	await click('Check a payment')
	assert.equal(await linkedExample(), 'allowance')
	await panel.waitFor()
	assert.match(await panel.innerText(), /100.*40/)
	assert.equal(await panel.locator('button').count(), 5)
	const slider = page.getByRole('slider', { name: 'Trace step' })
	await click(/^Gas Flamegraph/)
	for (const step of [2, 4, 5, 7, 11]) {
		await panel.locator('button').filter({ hasText: 'Step ' + step + ' ·' }).click()
		assert.equal(await slider.inputValue(), String(step - 1))
		assert.equal(await page.locator('.wp-step-row[data-current=true] .wp-step-idx').innerText(), String(step))
	}
	assert.ok(await panel.evaluate(e => e.scrollWidth <= e.clientWidth + 1))
	if (process.env.SCREENSHOT_DIR) {
		await panel.evaluate(e => e.scrollIntoView({block: 'center', behavior: 'instant'}))
		await panel.screenshot({ path: join(process.env.SCREENSHOT_DIR, 'panel-' + width + '.png') })
	}

	await click('RPC Tx Replay')
	assert.equal(await linkedExample(), null)
	assert.equal(await panel.count(), 0)
	const target = '0x0000000000000000000000000000000000001234'
	await page.getByLabel('Target Contract').fill(target)
	await page.getByLabel('JSON-RPC URL').fill('https://mini.tevm.sh/mock')
	const callHash = '0x' + '1'.repeat(64)
	const creationHash = '0x' + '2'.repeat(64)
	const hash = page.getByLabel('Optional Tx Hash')
	await hash.fill(callHash)
	const rpcMethods = []
	let deliver
	const delayed = new Promise(resolve => { deliver = resolve })
	await page.route('**/mock', async route => {
		const { method, params } = route.request().postDataJSON()
		rpcMethods.push(method)
		if (method !== 'eth_getTransactionByHash') return route.abort()
		await delayed
		const result = params[0] === creationHash
			? { to: null, input: '0x60006000f3', gas: '0x10000' }
			: { to: target, input: '0xbeef', gas: '0x1' }
		await route.fulfill({ json: { result } })
	})
	const request = page.waitForRequest('**/mock')
	await click('Fetch Tx')
	await request
	await click('Local Bytecode Sandbox')
	assert.equal(await linkedExample(), 'allowance')
	await click('Run with 40 tokens')
	await success.waitFor()
	await page.getByText(/check passed and no funds moved/).waitFor()
	deliver()
	assert.equal(await panel.count(), 0)
	await click('Run with 100 tokens')
	await panel.waitFor()
	const data = page.getByLabel('Calldata (hex)')
	const original = await data.inputValue()
	await click('RPC Tx Replay')
	assert.equal(await linkedExample(), null)
	assert.equal(await panel.count(), 0)
	await click('Fetch Tx')
	await page.locator('.wp-hops').waitFor()
	assert.equal(await data.inputValue(), '0xbeef')
	const to = page.getByLabel('Target Contract')
	const replay = page.getByRole('button', { name: 'Replay via Async FFI' })
	assert.equal(await to.inputValue(), target)
	assert.ok(await replay.isEnabled())
	await hash.fill(creationHash)
	await click('Fetch Tx')
	await page.getByRole('alert').filter({ hasText: /deploys a contract/ }).waitFor()
	assert.equal(await to.inputValue(), '')
	assert.equal(await data.inputValue(), '0x')
	assert.ok(await replay.isDisabled())
	await replay.evaluate(button => button.click())
	assert.ok(rpcMethods.every(method => method === 'eth_getTransactionByHash'))
	await hash.fill(callHash)
	await click('Fetch Tx')
	await page.locator('.wp-hops').waitFor()
	assert.equal(await to.inputValue(), target)
	assert.ok(await replay.isEnabled())
	await click('Local Bytecode Sandbox')
	assert.equal(await linkedExample(), 'allowance')
	assert.equal(await data.inputValue(), original)
	await click('Execute in WASM')
	await panel.waitFor()
	await data.fill('0x')
	assert.match(await panel.innerText(), /100.*40/)
	await click('Execute in WASM')
	await success.waitFor()
	assert.equal(await page.locator('.wp-passed').count(), 0)
	// Replace the payroll code with SLOAD(1) and return the word.
	await page.getByLabel('Bytecode (hex)').fill('0x60015460005260206000f3')
	await click('Execute in WASM')
	await success.waitFor()
	await click(/^Output & Access List/)
	assert.equal(await page.locator('.wp-output-stack pre').first().innerText(), '0x' + '0'.repeat(64))
	await click('Trace a vault error')
	assert.equal(await linkedExample(), 'nested-call-revert')
	await panel.waitFor()
	assert.match(await panel.innerText(), /100 bytes/)
	assert.equal(await panel.locator('button').count(), 5)
	assert.match(await panel.innerText(), /Copy error data/)
	assert.equal(await panel.locator('b[title]').getAttribute('title'), '0x' + '0202'.padStart(40, '0'))
	for (const step of [8, 28, 30, 34, 37]) {
		await panel.locator('button').filter({ hasText: 'Step ' + step + ' ·' }).click()
		assert.equal(await slider.inputValue(), String(step - 1))
		assert.equal(await page.locator('.wp-step-row[data-current=true] .wp-step-idx').innerText(), String(step))
	}
	assert.ok(await panel.evaluate(e => e.scrollWidth <= e.clientWidth + 1))
	if (process.env.SCREENSHOT_DIR) {
		await panel.evaluate(e => e.scrollIntoView({block: 'center', behavior: 'instant'}))
		await panel.screenshot({ path: join(process.env.SCREENSHOT_DIR, 'nested-' + width + '.png') })
	}
	assert.match(await page.locator('.wp-revert-box').innerText(), /Insufficient vault balance/)
	// Edited settings must keep the actual trace explanation, even if the run still reverts.
	await panel.filter({ hasText: /vault rejected/ }).waitFor()
	await page.getByLabel('Gas Limit').fill('245000')
	await click('Execute in WASM')
	await panel.filter({ hasText: /inner call reverted/i }).waitFor()
	assert.doesNotMatch(await panel.innerText(), /vault rejected/)
	await page.getByLabel('Gas Limit').fill('3000')
	await click('Execute in WASM')
	await panel.filter({ hasText: /out of gas/i }).waitFor()
	assert.doesNotMatch(await panel.innerText(), /vault rejected|inner call reverted/i)
	await preset.selectOption('allowance')
	await panel.filter({ hasText: /Payroll requested/ }).waitFor()
	await page.getByLabel('Hardfork').selectOption('cancun')
	await click('Execute in WASM')
	await panel.filter({ hasText: /Calldata word at byte 0/ }).waitFor()
	assert.doesNotMatch(await panel.innerText(), /Payroll requested/)
	assert.match(await panel.innerText(), /100.*40/)
	await preset.selectOption('fibonacci')
	assert.equal(await linkedExample(), null)
	await success.waitFor()
	assert.equal(await panel.count(), 0)
	await page.emulateMedia({ colorScheme: 'dark' })
	for (const id of ['allowance', 'nested-call-revert', 'unknown']) {
		const url = new URL(page.url())
		url.searchParams.set('example', id)
		url.searchParams.set('bytecode', '0xdeadbeef')
		await page.goto(url.href, { waitUntil: 'domcontentloaded' })
		if (id === 'unknown') {
			await success.waitFor()
			assert.equal(await preset.inputValue(), 'fibonacci')
		} else {
			await panel.waitFor()
			assert.equal(await preset.inputValue(), id)
			assert.match(await panel.innerText(), id === 'allowance' ? /Payroll requested 100/ : /vault rejected/)
			await panel.locator('button').first().press('Enter')
			assert.equal(await slider.inputValue(), id === 'allowance' ? '1' : '7')
			assert.ok(await panel.evaluate(e => e.scrollWidth <= e.clientWidth + 1))
			if (process.env.SCREENSHOT_DIR) {
				await panel.evaluate(e => e.scrollIntoView({block: 'center', behavior: 'instant'}))
				await panel.screenshot({ path: join(process.env.SCREENSHOT_DIR, id + '-dark-' + width + '.png') })
			}
		}
		assert.notEqual(await page.getByLabel('Bytecode (hex)').inputValue(), '0xdeadbeef')
	}
	assert.deepEqual(errors, [])
	console.log(width, 'passed')
	await page.close()
}

async function run() {
	const browser = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH })
	try {
		for (const width of [1280, 390]) await check(browser, width)
	} finally {
		await browser.close()
	}
}

run().catch(error => {
	console.error(error)
	process.exitCode = 1
})
