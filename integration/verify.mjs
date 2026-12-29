// Optional live replay. Only a reconstruction made by scripts/verify.py
// reaches Lean. A blocked but faithfully executed Viem retry is certifiable.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const cli = fileURLToPath(new URL('../.lake/build/bin/wallet', import.meta.url))
const verifier = fileURLToPath(new URL('../scripts/verify.py', import.meta.url))

export function verifyCapture(mode, record, expected) {
  const dir = mkdtempSync(join(tmpdir(), 'wallet-live-'))
  const input = join(dir, 'Raw.json')
  const output = join(dir, 'Report.lean')
  try {
    writeFileSync(input, JSON.stringify(record, null, 2) + '\n')
    const flags = mode === 'wallet' ? [] : ['--' + mode]
    const issue = spawnSync(cli, [...flags, '--certificate', output, input], { encoding: 'utf8' })
    assert.equal(issue.status, expected.valid ? 0 : 1, issue.stderr)
    assert.deepEqual(JSON.parse(issue.stdout), expected)
    const check = spawnSync('python3', [verifier, '--' + mode, input, output], { encoding: 'utf8' })
    assert.equal(check.status, 0, check.stderr.slice(0, 900))
    assert(check.stdout.startsWith('verified mode=' + mode + ' phase=' + expected.phase + ' '))
  } finally {
    rmSync(dir, { recursive: true })
  }
}
