// Observe both sides of a local reorg, including the SDK's replacement
// classification and the result of querying a cached receipt by height.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { join } from 'node:path'
import {
  createPublicClient, custom, decodeEventLog, encodeFunctionData, numberToHex,
} from 'viem'
import { compileContract, deploy, mineTogether, withAnvil } from './local.mjs'

const withWindows = process.argv[2] === '--windows'
assert.equal(process.argv.length, withWindows ? 4 : 3, 'node integration/evm/delivery.mjs [--windows] EMPTY_DIRECTORY | --sweep')
const viem = JSON.parse(readFileSync(new URL('node_modules/viem/package.json', import.meta.url), 'utf8'))
assert.equal(viem.version, '2.58.15')
const source = readFileSync(new URL('Delivery.sol', import.meta.url), 'utf8')
const { abi, bytecode, deployed } = compileContract({ source, name: 'Delivery' })
const hex = numberToHex
const encode = (functionName, ...args) => encodeFunctionData({ abi, functionName, args })
const pick = (obj, keys) => Object.fromEntries(keys.map(k => {
  assert(Object.hasOwn(obj, k), 'missing ' + k)
  return [k, obj[k]]
}))
const position = ['blockNumber', 'blockHash', 'transactionIndex', 'transactionHash']
function sdkPosition(r) {
  return { ...pick(r, position), blockNumber: hex(r.blockNumber), transactionIndex: hex(r.transactionIndex) }
}

const logFields = [...position, 'logIndex', 'removed', 'address', 'topics', 'data']

// Query a live branch before reverting or closing its node. Each endpoint
// supplies its own records, independent of the per-hash wallet receipt calls.
async function captureWindow(rpc, fromBlock, toBlock) {
  const query = { fromBlock, toBlock }
  const blocks = []
  for (let n = BigInt(fromBlock); n <= BigInt(toBlock); n++) {
    const block = await rpc('eth_getBlockByNumber', [hex(n), false])
    const receipts = await rpc('eth_getBlockReceipts', [hex(n)])
    blocks.push({
      ...pick(block, ['number', 'hash', 'parentHash', 'transactions']),
      receipts: receipts.map(r => ({
        ...pick(r, [...position, 'status']),
        logs: r.logs.map(l => pick(l, logFields)),
      })),
    })
  }
  const scan = await rpc('eth_getLogs', [query])
  return { chainId: await rpc('eth_chainId'), query, blocks, observed: scan.map(l => pick(l, logFields)) }
}

async function run(local, variant, scenario = {}, windows = null) {
  const { rpc, accounts } = local
  const from = accounts[0]
  const to = await deploy(local, { from, bytecode })
  assert.equal(await rpc('eth_getCode', [to, 'latest']), deployed)
  assert.equal(await rpc('eth_getBalance', [from, 'latest']), '0x0')
  const chainId = await rpc('eth_chainId')
  const client = createPublicClient({
    cacheTime: 0,
    transport: custom({ request: ({ method, params }) => rpc(method, params) }, { retryCount: 0 }),
  })
  const minimum = scenario.minimum ?? (variant === 'reincluded' ? 2 : 3)
  const amounts = scenario.amounts ?? [4n, 3n, 4n]
  const calls = amounts.map((units, i) => [i % 2 ? 9n : 7n, units])
  const requests = calls.map(([item, units]) => ({ item: hex(item), units: hex(units) }))
  const tracked = scenario.tracked ?? [7n, 8n, 9n]
  const latest = () => rpc('eth_getBlockByNumber', ['latest', false])
  const counter = (name, ...args) => rpc('eth_call', [{ to, data: encode(name, ...args) }, 'latest'])
  const receipt = hash => rpc('eth_getTransactionReceipt', [hash])
  async function state() {
    const credits = []
    for (const id of tracked)
      credits.push({ item: hex(id), units: await counter('delivered', id) })
    return {
      nonce: await rpc('eth_getTransactionCount', [from, 'latest']),
      total: await counter('total'), credits,
    }
  }
  async function point() {
    return { ...pick(await latest(), ['number', 'hash']), state: await state() }
  }
  function transaction([item, units], changedGas = false) {
    return {
      from, to, value: '0x0', data: encode('deliver', item, units),
      gas: changedGas ? '0x40000' : '0x30000',
    }
  }
  async function block(hashes = []) {
    if (!hashes.length) {
      await rpc('evm_setNextBlockTimestamp', [Number((await latest()).timestamp) + 1])
      await rpc('evm_mine')
    }
    const header = await latest()
    assert.deepEqual(header.transactions, hashes)
    const rows = []
    for (const txHash of header.transactions) {
      const tx = await rpc('eth_getTransactionByHash', [txHash])
      const mined = await receipt(txHash)
      assert.equal(mined.status, '0x1')
      assert.equal(mined.logs.length, 1)
      const { eventName, args } = decodeEventLog({ abi, ...mined.logs[0], strict: true })
      assert.equal(eventName, 'Delivered')
      assert.equal(args.sender.toLowerCase(), from)
      assert.equal(encode('deliver', args.item, args.units), tx.input)
      rows.push({
        transaction: pick(tx, [
          'hash', 'blockNumber', 'blockHash', 'transactionIndex', 'chainId', 'from', 'to',
          'nonce', 'gas', 'gasPrice', 'value', 'input',
        ]),
        receipt: {
          ...pick(mined, [...position, 'from', 'to', 'status']),
          logs: mined.logs.map(l => pick(l, logFields)),
        },
      })
    }
    return { ...pick(header, ['number', 'hash', 'parentHash', 'transactions']), rows, state: await state() }
  }
  async function branch(replay) {
    const blocks = []
    if (replay) blocks.push(await block())
    const txs = calls.map((call, i) => {
      const replace = replay && i === 1 && variant !== 'reincluded'
      const payload = replace && variant === 'redirected' ? [8n, call[1]] : call
      return { ...transaction(payload, replace), nonce: hex(BigInt(anchor.state.nonce) + BigInt(i)) }
    })
    const groups = (replay ? scenario.live : scenario.old) ?? calls.map(() => 1)
    for (const size of groups) blocks.push(await block(await mineTogether(local, txs.splice(0, size))))
    assert.equal(txs.length, 0)
    for (let i = 1; i < minimum; i++) blocks.push(await block())
    return blocks
  }

  // Leave a pre-existing credit in the common prefix. A later rollback
  // must remove precisely the old suffix and preserve this credit.
  await rpc('eth_sendTransaction', [transaction([7n, 2n])])
  const anchor = await point()
  assert.equal(BigInt(anchor.state.total), 2n)
  const snapshot = await rpc('evm_snapshot')
  const removed = await branch(false)
  if (windows) windows.removed = await captureWindow(rpc, removed[0].number, removed.at(-1).number)
  const originalRows = removed.flatMap(b => b.rows)
  const old = originalRows.map(r => r.transaction)
  const depth = async r => hex(await client.getTransactionConfirmations({ transactionReceipt: r }))
  const wait = { confirmations: minimum, retryCount: 0, pollingInterval: 50, timeout: 5000 }
  const cached = []
  for (const [i, { hash }] of old.entries()) {
    const r = await client.waitForTransactionReceipt({ ...wait, hash })
    assert.equal(r.status, 'success')
    assert.deepEqual(sdkPosition(r), pick(originalRows[i].receipt, position))
    cached.push({ r, oldDepth: await depth(r) })
  }
  assert.equal(await rpc('evm_revert', [snapshot]), true)
  const rollback = await point()
  assert.deepEqual(rollback, anchor)
  const probes = []
  for (const { hash } of old) {
    const result = await receipt(hash)
    assert.equal(result, null)
    probes.push({ hash, result })
  }
  const adopted = await branch(true)
  if (windows) windows.adopted = await captureWindow(rpc, adopted[0].number, adopted.at(-1).number)
  const live = adopted.flatMap(b => b.rows)
  const waits = []
  for (const [i, { hash, nonce, input }] of old.entries()) {
    const { r, oldDepth } = cached[i]
    const lookedUp = await receipt(hash)
    let reason = null
    const current = await client.waitForTransactionReceipt({
      ...wait, hash, replacement: { from, to, nonce: Number(nonce), input, value: 0n },
      onReplaced(response) {
        assert.equal(response.replacedTransaction.hash, hash)
        assert.equal(response.transaction.hash, live[i].transaction.hash)
        assert.equal(response.transactionReceipt.transactionHash, response.transaction.hash)
        reason = response.reason
      },
    })
    assert.equal(current.status, 'success')
    assert.notEqual(current.blockHash, r.blockHash)
    assert.deepEqual(sdkPosition(current), pick(live[i].receipt, position))
    assert.equal(reason, i === 1 && variant !== 'reincluded'
      ? (variant === 'repriced' ? 'repriced' : 'replaced') : null)
    waits.push({
      requested: hash, oldDepth, cachedDepth: await depth(r),
      lookup: lookedUp && pick(lookedUp, position), reason,
      resolved: sdkPosition(current), status: current.status, depth: await depth(current),
    })
  }
  const expected = new Map([[7n, 2n], [8n, 0n], [9n, 0n]])
  for (const [i, [item, units]] of calls.entries()) {
    const id = variant === 'redirected' && i === 1 ? 8n : item
    expected.set(id, expected.get(id) + units)
  }
  assert.equal(BigInt(await counter('total')), amounts.reduce((a, b) => a + b, 2n))
  for (const [id, units] of expected)
    assert.equal(BigInt(await counter('delivered', id)), units)
  assert.equal(await rpc('eth_getBalance', [from, 'latest']), '0x0')
  return {
    profile: 'wallet-delivery/1', chainId, from, to, minimum, requests, anchor, removed,
    rollback, probes, adopted, waits,
  }
}

const variants = ['reincluded', 'repriced', 'redirected']

// Independent local runs vary block boundaries, request count and integer
// widths. Every result, including each refusal, must round-trip the CLI.
async function sweep(directory) {
  const scenarios = [
    { old: [2, 1], live: [1, 2], minimum: 1 },
    { old: [3], live: [3], minimum: 2, amounts: [2n ** 80n + 9n, 2n ** 128n + 3n, 17n] },
    { old: [1, 1, 2], live: [4], minimum: 3, amounts: [1n, 5n, 1n, 5n] },
    // 1 empty + 3 nonempty + 28 empty blocks exhaust the adopted suffix bound.
    { old: [16], live: [3, 7, 6], minimum: 29, amounts: Array(16).fill(2n),
      tracked: Array.from({ length: 16 }, (_, index) => BigInt(index)) },
  ]
  let transactions = 0
  for (const [i, s] of scenarios.entries()) {
    for (const variant of variants) {
      const trace = await withAnvil({}, local => run(local, variant, s))
      const input = join(directory, i + '-' + variant + '.json')
      const script = fileURLToPath(new URL('../../scripts/delivery.py', import.meta.url))
      const rejected = variant === 'redirected'
      writeFileSync(input, JSON.stringify(trace), { flag: 'wx' })
      const invoke = mode => {
        const result = spawnSync('python3', ['-S', script, input, mode, input + '.lean'],
          { encoding: 'utf8', timeout: 160_000 })
        assert.equal(result.status, Number(rejected), result.stdout + result.stderr)
        return JSON.parse(result.stdout)
      }
      const check = invoke('--write')
      assert.deepEqual(invoke('--verify'), check)
      assert.equal(check.valid, !rejected)
      assert.equal(check.reason, rejected ? 'replacement_input' : null)
      assert.equal(check.mismatch, rejected ? 1 : null)
      assert.equal(check.successful, trace.requests.length)
      assert.equal(BigInt(check.after), BigInt(trace.adopted.at(-1).state.total))
      transactions += 2 * trace.requests.length
    }
  }
  console.log('Checked', variants.length * scenarios.length, 'forks and', transactions,
    'branch transactions, including', scenarios.length, 'rejected deliveries')
}

if (process.argv[2] === '--sweep') {
  const directory = mkdtempSync('/tmp/lean-wallet-delivery-')
  try { await sweep(directory) } finally { rmSync(directory, { recursive: true, force: true }) }
} else {
  const out = process.argv[withWindows ? 3 : 2]
  mkdirSync(out, { recursive: true })
  assert.equal(readdirSync(out).length, 0, 'use a fresh output directory')
  for (const variant of variants) {
    const windows = withWindows ? {} : null
    const trace = await withAnvil({}, local => run(local, variant, {}, windows))
    for (const [branch, window] of Object.entries(windows ?? {})) {
      const file = join(out, variant + '-' + branch + '.json')
      writeFileSync(file, JSON.stringify(window, null, 2) + '\n', { flag: 'wx' })
    }
    writeFileSync(join(out, variant + '.json'), JSON.stringify(trace, null, 2) + '\n', { flag: 'wx' })
    console.log(variant, trace.waits.map(w => w.reason ?? 'same hash'),
      'total', BigInt(trace.adopted.at(-1).state.total))
  }
}
