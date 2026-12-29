// Rebuild each example with the pinned source and compare it byte for byte.
// Additional executions cover every failure mask through three operations.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { readFileSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import {
  decodeEventLog, decodeFunctionResult, encodeFunctionData, numberToHex,
} from 'viem'
import { verifyCapture } from '../verify.mjs'
import { capture, captureFallback, compileContract, deploy, withAnvil } from './local.mjs'

assert(process.argv.length === 2 || (process.argv.length === 3 &&
  ['--write', '--certificates'].includes(process.argv[2])))
const certify = process.argv[2] === '--certificates'
const write = process.argv[2] === '--write'
const cli = fileURLToPath(new URL('../../.lake/build/bin/wallet', import.meta.url))

function check(record, mode = '--evm', expectedExit = 0) {
  const checked = spawnSync(cli, mode ? [mode] : [], {
    input: JSON.stringify(record) + '\n', encoding: 'utf8', timeout: 20_000,
  })
  assert.equal(checked.stderr, '')
  assert.equal(checked.status, expectedExit, checked.stdout)
  return JSON.parse(checked.stdout)
}

function golden(name, record, group = 'evm') {
  const path = new URL('../../examples/' + group + '/' + name + '.json', import.meta.url)
  const text = JSON.stringify(record, null, 2) + '\n'
  if (write) writeFileSync(path, text)
  assert.equal(text, readFileSync(path, 'utf8'), 'capture drift in ' + name)
}

const source = readFileSync(new URL('Probe.sol', import.meta.url), 'utf8')
const probe = compileContract({ source, name: 'Probe' })
const meter = compileContract({ source, name: 'Meter' })

const record = (amount, fail = false) => ({ functionName: 'record', args: [BigInt(amount), fail] })
const bracket = (amount, fail = false) => ({ functionName: 'bracket', args: [BigInt(amount), fail] })
const quiet = amount => ({ functionName: 'quiet', args: [BigInt(amount)] })
const tag = length => ({ functionName: 'tag', args: ['0x' + 'ab'.repeat(length)] })
const encode = step => encodeFunctionData({ abi: probe.abi, ...step })

await withAnvil({ chainId: 31337 }, async local => {
  const { rpc, accounts } = local
  const from = accounts[0]
  const target = await deploy(local, { from, bytecode: probe.bytecode })
  async function read(abi, to, functionName) {
    const data = encodeFunctionData({ abi, functionName })
    const result = await rpc('eth_call', [{ to, data }, 'latest'])
    return decodeFunctionResult({ abi, functionName, data: result })
  }
  const observer = (await read(probe.abi, target, 'meter')).toLowerCase()
  assert.equal(await rpc('eth_getCode', [target, 'latest']), probe.deployed)
  assert.equal(await rpc('eth_getCode', [observer, 'latest']), meter.deployed)
  assert.equal(await rpc('eth_getBalance', [from, 'latest']), '0x0')
  const state = () => Promise.all([
    read(probe.abi, target, 'total'), read(meter.abi, observer, 'sum'),
  ])
  assert.deepEqual(await state(), [0n, 0n])

  // Independent state/event oracle, computed from the original JS request.
  // Neither the wallet response nor the trace supplies the expected outcomes.
  let batches = 0
  let transactionCount = 0
  let calls = 0
  async function run(atomic, steps, name) {
    const id = numberToHex(++batches, { size: 4 })
    const prior = await state()
    const payloads = steps.map(encode)
    const result = await capture(local, { from, target, calls: payloads, atomic, id })
    const observed = check(result)
    const slots = steps.map((_, i) => i)
    const fail = i => steps[i].args[1] === true
    const firstFailure = slots.findIndex(fail)
    const rollback = atomic && firstFailure !== -1
    const attempted = rollback ? slots.slice(0, firstFailure + 1) : slots
    const committed = rollback ? [] : slots.filter(i => !fail(i))
    const phase = committed.length === 0 ? 'reverted' :
      committed.length === slots.length ? 'confirmed' : 'partial_revert'
    assert.equal(observed.valid, true)
    assert.equal(observed.phase, phase)
    assert.equal(observed.confirmed, phase === 'confirmed')
    assert.deepEqual(observed.attempted, attempted)
    assert.deepEqual(observed.committed, committed)
    assert.deepEqual(observed.skipped, slots.slice(attempted.length))
    assert.equal(observed.receipts, atomic ? 1 : slots.length)
    const expected = []
    const next = [...prior]
    for (const index of committed) {
      const { functionName, args: [amount] } = steps[index]
      if (functionName === 'tag') {
        expected.push([index, target, 'Tag', { payload: amount }])
        continue
      }
      next[0] += amount
      if (functionName === 'quiet') continue
      next[1] += amount
      const pulse = [index, target, 'Pulse', { sender: from, amount }]
      if (functionName === 'bracket') expected.push(pulse)
      expected.push([index, observer, 'Observed', { amount }], pulse)
    }
    const txs = result.execution.transactions
    const actual = txs.flatMap(t => t.receipt.logs).map(({ data, address, topics }, k) => {
      const abi = address === target ? probe.abi : meter.abi
      const { eventName, args } = decodeEventLog({ abi, data, topics, strict: true })
      if (args.sender) args.sender = args.sender.toLowerCase()
      return [observed.logOwners[k], address, eventName, args]
    })
    assert.deepEqual(actual, expected)
    assert.deepEqual(observed.logOwners, expected.map(row => row[0]))
    const txFor = i => txs[atomic ? 0 : i].transaction.hash
    assert.deepEqual(observed.transactionByCall, observed.confirmed ? slots.map(txFor) : [])
    assert.deepEqual(await state(), next)
    const ordinary = check(result.trace, false)
    assert.equal(ordinary.phase, phase)
    if (certify) {
      verifyCapture('wallet', result.trace, ordinary)
      verifyCapture('evm', result, observed)
      console.log('Verified wallet and EVM certificates for native batch', batches)
    }
    transactionCount += txs.length
    calls += slots.length
    if (name) {
      golden(name, result)
      if (name === 'atomic') golden(name, result.trace, 'sdk')
      console.log(name, phase, 'state', prior.join('/'), '->', next.join('/'),
        'committed', JSON.stringify(observed.committed))
    }
    return result
  }

  const success = await run(true, [record(3), record(3), quiet(4)], 'atomic')
  const withFailure = [record(3), record(7, true), record(5)]
  await run(true, withFailure, 'reverted')
  await run(false, withFailure, 'partial')

  // A silent call changed after the recording. The supplied status and
  // journal still agree with each other and produce an old-style confirmation.
  const mismatch = structuredClone(success)
  mismatch.trace.send.request.params[0].calls[2].data = encode(quiet(5))
  assert.equal(check(mismatch.trace, false).confirmed, true)
  assert.equal(check(mismatch, '--evm', 1).reason, 'calldata')
  golden('mismatch', mismatch)

  for (const atomic of [true, false]) {
    for (let n = 1; n <= 3; n++)
      for (let mask = 0; mask < 2 ** n; mask++)
        await run(atomic, Array.from({ length: n }, (_, i) => record(2, Boolean(mask & (1 << i)))))
    await run(atomic, [bracket(4), quiet(2), bracket(1)])
    await run(atomic, [bracket(1), bracket(2, true), bracket(3)])
    await run(atomic, [0, 1, 31, 32, 33, 63, 64, 65].map(tag))
  }
  assert.equal(await rpc('eth_getBalance', [from, 'latest']), '0x0')
  console.log('Local EVM passed', batches, 'batches,', transactionCount,
    'batch transactions and', calls, 'requested calls')
})

// This time no EIP-5792 provider answers the wallet request. Viem itself
// decides whether to try serial sends and how to interpret the results.
await withAnvil({ chainId: 31337 }, async local => {
  const { rpc, accounts } = local
  const from = accounts[0]
  const target = await deploy(local, { from, bytecode: probe.bytecode })
  assert.equal(await rpc('eth_getCode', [target, 'latest']), probe.deployed)
  const params = { from, target, calls: [record(3), record(3)].map(encode), id: '0x1234' }
  const nonce = () => rpc('eth_getTransactionCount', [from, 'pending'])
  const first = await nonce()
  await assert.rejects(captureFallback(local, { ...params, forceAtomic: true }), { code: 5760 })
  await assert.rejects(captureFallback(local, { ...params, mandatory: true }), { code: 5700 })
  await assert.rejects(captureFallback(local, { ...params, optIn: false }),
    err => err.name === 'TransactionExecutionError' && err.cause?.code === -32602)
  assert.equal(await nonce(), first)

  let batches = 0
  let txCount = 0
  let counter = 0n
  const query = encodeFunctionData({ abi: probe.abi, functionName: 'total' })
  for (const control of [false, true]) {
    for (let n = 1; n <= 3; n++) {
      for (let mask = 0; mask < 2 ** n; mask++) {
        const slots = Array.from({ length: n }, (_, i) => i)
        const committed = slots.filter(i => !(mask & (1 << i)))
        const calls = slots.map(i => encode(record(3, !committed.includes(i))))
        const record_ = await captureFallback(local, {
          from, target, calls, id: numberToHex(++batches, { size: 4 }), control,
        })
        const observed = check(record_, '--viem', control ? 0 : 1)
        const status = committed.length === n ? 200 : committed.length === 0 ? 500 : 600
        assert.equal(observed.executionMatches, true)
        assert.equal(observed.valid, control)
        assert.equal(observed.rpcError, control ? -32601 : -32602)
        assert.equal(observed.sdkStatus, status)
        assert.equal(observed.confirmed, false)
        assert.equal(observed.phase, control ? 'serial_submitted' : 'fallback_blocked')
        assert.deepEqual(observed.transactionByCall, [])
        assert.deepEqual(observed.observedCommitted, committed)
        counter += 3n * BigInt(committed.length)
        const total = await rpc('eth_call', [{ to: target, data: query }, 'latest'])
        assert.equal(BigInt(total), counter)
        if (certify) {
          verifyCapture('viem', record_, observed)
          console.log('Verified Viem certificate for retry batch', batches)
        }
        txCount += n
        if (n === 3 && mask === 2)
          golden(control ? 'method-not-found' : 'anvil', record_, 'viem')
      }
    }
  }
  assert.equal(BigInt(await nonce()) - BigInt(first), BigInt(txCount))
  assert.equal(await rpc('eth_getBalance', [from, 'latest']), '0x0')
  console.log('Viem experimental fallback passed', batches, 'batches,', txCount,
    'transactions and 3 no-send cases')
})
