// Optional interoperability suite. The transport is a closed in-memory stub.
// No injected providers, HTTP endpoints, accounts with private keys or signing.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { createWalletClient, custom } from 'viem'
import { base } from 'viem/chains'
import { verifyCapture } from '../integration/verify.mjs'

assert(process.argv.length === 2 || (process.argv.length === 3 && process.argv[2] === '--certificates'))
const certify = process.argv[2] === '--certificates'

const cli = fileURLToPath(new URL('../.lake/build/bin/wallet', import.meta.url))
function fixture(name) {
  return JSON.parse(readFileSync(new URL('../examples/' + name + '.json', import.meta.url)))
}
function lean(record) {
  const out = spawnSync(cli, { input: JSON.stringify(record) + '\n', encoding: 'utf8' })
  assert.equal(out.stderr, '')
  assert.equal(out.status, 0, out.stdout)
  const verdict = JSON.parse(out.stdout)
  if (certify) verifyCapture('wallet', record, verdict)
  return verdict
}
function rpcError({ code, message }) {
  return Object.assign(new Error(message), { code })
}
function clientFor(body, request) {
  return createWalletClient({
    chain: base, account: body.from,
    transport: custom({ request }, { retryCount: 0 }),
  })
}
function options(body) {
  return {
    id: body.id, forceAtomic: body.atomicRequired, capabilities: body.capabilities,
    calls: body.calls.map(call => ({ ...call, value: BigInt(call.value) })),
  }
}
function wire({ method, params = [] }) {
  // As on the wire, drop SDK object fields whose value is undefined.
  return JSON.parse(JSON.stringify({ method, params }))
}

async function native(t) {
  const pairs = [t.capabilities, t.send, ...t.polls]
  const body = t.send.request.params[0]
  let i = 0
  const client = clientFor(body, async req => {
    const pair = pairs[i++]
    assert.deepEqual(wire(req), wire(pair.request))
    if (pair.response.error) throw rpcError(pair.response.error)
    return structuredClone(pair.response.result)
  })
  const caps = await client.getCapabilities({ chainId: base.id })
  assert.deepEqual(caps, t.capabilities.response.result[body.chainId])
  const verdict = lean(t)
  if (t.send.response.error) {
    await assert.rejects(client.sendCalls(options(body)), err => err.cause?.code === verdict.rpcError)
  } else {
    const { id } = await client.sendCalls(options(body))
    assert.equal(id, t.send.response.result.id)
    for (const pair of t.polls) {
      if (pair.response.error) {
        await assert.rejects(client.getCallsStatus({ id }), { code: verdict.rpcError })
        continue
      }
      const raw = pair.response.result
      const result = await client.getCallsStatus({ id })
      assert.equal(result.id, id)
      assert.equal(result.chainId, base.id)
      assert.equal(result.atomic, raw.atomic)
      assert.equal(result.statusCode, raw.status)
      assert.deepEqual(result.receipts.map(r => r.transactionHash),
        (raw.receipts ?? []).map(r => r.transactionHash))
      assert.deepEqual(result.receipts.map(r => r.status),
        (raw.receipts ?? []).map(r => r.status === '0x1' ? 'success' : 'reverted'))
      const expected = ({ 100: 'pending', 200: 'success', 400: 'failure',
                          500: 'failure', 600: 'failure' })[raw.status]
      assert.equal(result.status, expected)
      if (pair === t.polls.at(-1)) assert.equal(verdict.confirmed, result.status === 'success')
    }
  }
  assert.equal(i, pairs.length)
}

for (const name of ['atomic', 'unknown-bundle', 'rejected-upgrade']) await native(fixture(name))
for (const code of [100, 200, 400, 500, 600]) {
  const t = fixture('atomic')
  t.polls.shift()
  const report = t.polls[0].response.result
  report.status = code
  if (code === 100 || code === 400) {
    t.evidence.journal = []
    delete report.receipts
  }
  if (code === 500 || code === 600) {
    for (const i of code === 500 ? [0, 1] : [1]) {
      const receipt = report.receipts[i]
      receipt.logs = []
      receipt.status = '0x0'
      t.evidence.journal[i].receipt = structuredClone(receipt)
    }
  }
  if (code === 600) {
    t.send.request.params[0].atomicRequired = false
    report.atomic = false
    t.evidence.upgrade = 'idle'
  }
  await native(t)
}

for (const force of [false, true]) {
  for (const flag of [true, false, undefined]) {
    const t = fixture('fallback')
    const body = t.send.request.params[0]
    body.atomicRequired = force
    body.capabilities.hint = flag === undefined ? {} : { optional: flag }
    const seen = []
    const txs = t.fallback.transactions
    let txCount = 0
    const client = clientFor(body, async req => {
      const { method, params } = wire(req)
      seen.push(method)
      if (method === 'wallet_getCapabilities' || method === 'wallet_sendCalls') {
        const pair = method === 'wallet_sendCalls' ? t.send : t.capabilities
        assert.deepEqual(params, pair.request.params)
        throw rpcError(pair.response.error)
      }
      if (method === 'eth_chainId') return t.fallback.network.response.result
      assert.equal(method, 'eth_sendTransaction')
      const pair = txs[txCount++]
      pair.request.params = params
      return pair.response.result
    })
    await assert.rejects(client.getCapabilities({ chainId: base.id }), { code: -32601 })
    const operation = client.sendCalls({
      ...options(body), experimental_fallback: true, experimental_fallbackDelay: 0,
    })
    const expected = ['wallet_getCapabilities', 'wallet_sendCalls']
    if (flag === true && !force) {
      await operation
      expected.push('eth_chainId', 'eth_sendTransaction', 'eth_chainId', 'eth_sendTransaction')
      assert.equal(txCount, txs.length)
    } else {
      await assert.rejects(operation, { code: flag === true ? 5760 : 5700 })
      delete t.fallback
    }
    assert.deepEqual(seen, expected)
    assert.equal(lean(t).fallback, txCount > 0 ? 'observed' : 'blocked')
  }
}
console.log('Viem stub passed 8 native traces and 6 two-call fallback combinations')
