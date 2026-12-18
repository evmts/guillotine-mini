import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'

export function packFilename(output) {
  // npm 11 returns an array. npm 12 keys the same records by package name.
  const records = Object.values(JSON.parse(output))
  assert.equal(records.length, 1, 'Expected exactly one packed npm archive')
  const filename = records[0]?.filename
  const { version } = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'))
  assert.equal(filename, 'tevm-guillotine-mini-' + version + '.tgz', 'Unexpected npm archive filename')
  assert.match(filename, /^[A-Za-z0-9._+-]+\.tgz$/)
  return filename
}

if (import.meta.main) console.log(packFilename(readFileSync(0, 'utf8')))
