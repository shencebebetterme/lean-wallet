// Reproducible process-local test chain. No RPC URL or wallet credentials.
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'
import solc from 'solc'
import { getIpcRpcClient } from 'viem/node'
import {
  createWalletClient, custom, encodeFunctionData, isAddress, isHex, numberToHex, parseAbi,
} from 'viem'

const modules = fileURLToPath(new URL('./node_modules/', import.meta.url))
const multicallAbi = parseAbi(['function multicall(bytes[] data) returns (bytes[])'])
const locals = new WeakMap()
const genesis = 1_700_000_000

function anvil() {
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch]
  const tool = join(modules, '@foundry-rs', 'anvil-' + process.platform + '-' + arch, 'bin/anvil')
  if (!existsSync(tool)) throw Error('Install the pinned Anvil package on Linux or macOS')
  const isolated = join(modules, '.anvil-runtime')
  const ld = join(isolated, 'ld-linux-x86-64.so.2')
  const cmd = existsSync(ld) ? [ld, '--library-path', isolated, tool] : [tool]
  const check = spawnSync(cmd[0], [...cmd.slice(1), '--version'], { encoding: 'utf8' })
  if (check.status !== 0)
    throw Error('Cannot run Anvil. On old glibc hosts see prepare-libc.py. ' + check.stderr)
  assert.match(check.stdout, /anvil Version: 1\.7\.1\b/)
  return cmd
}

export async function withAnvil({ chainId = 31337 } = {}, run) {
  assert(Number.isSafeInteger(chainId) && chainId > 0)
  const [cmd, ...args] = anvil()
  const dir = mkdtempSync('/tmp/lean-wallet-')
  const path = join(dir, 'rpc.sock')
  const child = spawn(cmd, [
    ...args, '--quiet', '--threads', '2', '--accounts', '4', '--balance', '0',
    '--chain-id', String(chainId), '--hardfork', 'cancun', '--timestamp', String(genesis),
    '--base-fee', '0', '--gas-price', '0', '--disable-min-priority-fee', '--order', 'fifo',
    '--host', '127.0.0.1', '--port', '0', '--no-cors', '--no-mining', '--ipc', path,
  ], {
    env: { PATH: process.env.PATH, HOME: dir, TMPDIR: dir }, cwd: dir, stdio: 'ignore',
  })
  let connected
  let startupError
  const exited = new Promise(resolve => {
    child.on('error', err => { startupError = err })
    child.once('close', resolve)
  })
  try {
    for (let i = 0; !existsSync(path); i++) {
      if (startupError) throw startupError
      if (child.exitCode !== null || i >= 200) throw Error('Anvil IPC startup failed')
      await delay(25)
    }
    connected = await getIpcRpcClient(path, { reconnect: false })
    async function call(method, params) {
      const { result, error } = await connected.requestAsync({ body: { method, params } })
      if (error) throw Object.assign(new Error(error.message), { code: error.code })
      return result
    }
    let timestamp = genesis
    async function mine() {
      await call('evm_setNextBlockTimestamp', [++timestamp])
      await call('evm_mine', [])
    }
    async function submit(tx) {
      assert.equal(BigInt(tx.value ?? 0), 0n, 'local tests use zero value only')
      assert(accounts.includes(tx.from.toLowerCase()), 'unrecognized test sender')
      return call('eth_sendTransaction', [{ ...tx, gasPrice: '0x0' }])
    }
    async function rpc(method, params = []) {
      if (method === 'eth_sendTransaction') {
        const hash = await submit(params[0])
        await mine()
        return hash
      }
      return call(method, params)
    }
    assert.equal(await call('eth_chainId', []), numberToHex(chainId))
    const accounts = await call('eth_accounts', [])
    const local = Object.freeze({ rpc, chainId, accounts: Object.freeze(accounts) })
    locals.set(local, { submit, mine })
    try { return await run(local) } finally { locals.delete(local) }
  } finally {
    connected?.close()
    child.kill('SIGTERM')
    const force = setTimeout(() => child.kill('SIGKILL'), 3000)
    await exited
    clearTimeout(force)
    rmSync(dir, { recursive: true, force: true })
  }
}

export function compileContract({ source, name }) {
  assert.match(solc.version(), /^0\.8\.35\+/)
  const input = {
    language: 'Solidity', sources: { 'Example.sol': { content: source } },
    settings: {
      evmVersion: 'cancun', optimizer: { enabled: true, runs: 200 },
      outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object', 'evm.deployedBytecode.object'] } },
    },
  }
  const out = JSON.parse(solc.compile(JSON.stringify(input), {
    import(path) {
      assert(/^@openzeppelin\/contracts\/[A-Za-z0-9_/]+\.sol$/.test(path), 'unexpected import')
      return { contents: readFileSync(join(modules, path), 'utf8') }
    },
  }))
  const errors = out.errors?.filter(e => e.severity === 'error') ?? []
  if (errors.length) throw Error(errors.map(e => e.formattedMessage).join('\n'))
  const { abi, evm } = out.contracts['Example.sol'][name]
  return { abi, bytecode: '0x' + evm.bytecode.object, deployed: '0x' + evm.deployedBytecode.object }
}

export async function deploy(local, { from, bytecode }) {
  assert(locals.has(local))
  const hash = await local.rpc('eth_sendTransaction', [{ from, data: bytecode, gas: '0x700000' }])
  const receipt = await local.rpc('eth_getTransactionReceipt', [hash])
  assert.equal(receipt.status, '0x1')
  return receipt.contractAddress
}

function pick(source, keys) {
  return Object.fromEntries(keys.map(key => {
    assert(key in source, 'missing ' + key)
    return [key, source[key]]
  }))
}

const receiptKeys = ['status', 'blockHash', 'blockNumber', 'gasUsed', 'transactionHash']
const eventKeys = ['address', 'topics', 'data']
function walletReceipt(receipt) {
  return {
    ...pick(receipt, receiptKeys),
    logs: receipt.logs.map(log => pick(log, eventKeys)),
  }
}

// A narrow EIP-1193 provider. It queues actual transactions, polls actual
// receipts and knows nothing about debug traces or the checker's journal.
function provider(local, from, target, atomic) {
  const chainId = numberToHex(local.chainId)
  const { submit } = locals.get(local)
  const packets = []
  const hashes = []
  let batchId
  async function handle(method, params) {
    if (method === 'wallet_getCapabilities') {
      assert.deepEqual(params, [from, [chainId]])
      return { [chainId]: { atomic: { status: atomic ? 'supported' : 'unsupported' } } }
    }
    if (method === 'wallet_sendCalls') {
      const [b] = params
      assert.equal(batchId, undefined)
      assert.equal(b.from, from)
      assert.equal(b.chainId, chainId)
      assert.equal(b.version, '2.0.0')
      assert.equal(b.atomicRequired, atomic)
      assert(b.calls.every(c => c.to === target && !c.value && !c.capabilities))
      assert(!b.capabilities)
      const inputs = b.calls.map(c => c.data)
      const txData = atomic ? [encodeFunctionData({
        abi: multicallAbi, functionName: 'multicall', args: [inputs],
      })] : inputs
      let nonce = Number(await local.rpc('eth_getTransactionCount', [from, 'pending']))
      for (const data of txData) {
        const hash = await submit({ from, to: target, data, gas: '0x200000', nonce: numberToHex(nonce++) })
        hashes.push(hash)
      }
      batchId = b.id
      return { id: batchId }
    }
    assert.equal(method, 'wallet_getCallsStatus')
    assert.equal(params[0], batchId)
    const results = await Promise.all(hashes.map(hash => local.rpc('eth_getTransactionReceipt', [hash])))
    const receipts = results.filter(Boolean).map(walletReceipt)
    const successes = receipts.filter(receipt => receipt.status === '0x1').length
    const status = receipts.length < hashes.length ? 100
      : successes === hashes.length ? 200 : successes === 0 ? 500 : 600
    return { version: '2.0.0', id: batchId, chainId, status, atomic, receipts }
  }
  async function request({ method, params }) {
    const envelope = { jsonrpc: '2.0', id: packets.length + 1 }
    const args = JSON.parse(JSON.stringify(params))
    const result = await handle(method, args)
    packets.push({ request: { ...envelope, method, params: args }, response: { ...envelope, result } })
    return structuredClone(result)
  }
  return { packets, hashes, request }
}

// Keep the inputs, statuses, frame hierarchy and log locations. Omit signature
// material, bloom, return values and gas budgets, which are outside the model.
function frameEvidence(frame, top = true) {
  return {
    ...pick(frame, ['type', 'from', 'to', 'input', 'value']),
    ...(top ? { gasUsed: frame.gasUsed } : {}),
    ...(frame.error !== undefined ? { error: frame.error } : {}),
    logs: (frame.logs ?? []).map(log => pick(log, [...eventKeys, 'index', 'position'])),
    calls: (frame.calls ?? []).map(child => frameEvidence(child, false)),
  }
}

async function evidence(rpc, hash) {
  const [tx, raw, call] = await Promise.all([
    rpc('eth_getTransactionByHash', [hash]),
    rpc('eth_getTransactionReceipt', [hash]),
    rpc('debug_traceTransaction', [hash, { tracer: 'callTracer', tracerConfig: { withLog: true } }]),
  ])
  const position = ['blockHash', 'blockNumber', 'transactionIndex']
  const transaction = pick(tx, [
    'hash', ...position, 'chainId', 'from', 'to', 'input', 'value', 'nonce', 'gasPrice',
  ])
  const receipt = {
    ...pick(raw, [...receiptKeys, 'transactionIndex', 'from', 'to', 'effectiveGasPrice', 'cumulativeGasUsed']),
    logs: raw.logs.map(log => pick(log, [...eventKeys, ...position, 'transactionHash', 'logIndex', 'removed'])),
  }
  return { transaction, receipt, frame: frameEvidence(call) }
}

export async function capture(local, { from, target, calls, atomic, id }) {
  assert(locals.has(local))
  assert(isAddress(from) && isAddress(target))
  assert(local.accounts.includes(from.toLowerCase()))
  assert(calls.length > 0 && calls.every(d => isHex(d) && d.length % 2 === 0))
  assert(typeof atomic === 'boolean')
  assert(/^0x(?:[a-f0-9]{2}){1,4096}$/.test(id))
  assert.notEqual(await local.rpc('eth_getCode', [target, 'latest']), '0x')
  const wallet = provider(local, from, target, atomic)
  const client = createWalletClient({
    chain: { id: local.chainId }, account: from, transport: custom(wallet, { retryCount: 0 }),
  })
  await client.getCapabilities({ chainId: local.chainId })
  const sent = await client.sendCalls({
    id, forceAtomic: atomic, calls: calls.map(data => ({ to: target, data })),
  })
  assert.equal(sent.id, id)
  const pending = await client.getCallsStatus(sent)
  assert.equal(pending.statusCode, 100)
  await locals.get(local).mine()
  const done = await client.getCallsStatus(sent)
  assert([200, 500, 600].includes(done.statusCode))
  const [capabilities, send, ...polls] = wallet.packets
  const transactions = await Promise.all(wallet.hashes.map(hash => evidence(local.rpc, hash)))
  let index = 0
  const journal = transactions.map(({ receipt, frame }) => {
    const count = atomic ? frame.calls.length : 1
    const callIndices = Array.from({ length: count }, () => index++)
    return { transactionIndex: receipt.transactionIndex, callIndices, receipt: walletReceipt(receipt) }
  })
  const trace = { capabilities, send, evidence: { upgrade: 'idle', priorIds: [], journal }, polls }
  return { trace, execution: { transactions } }
}

// Exercise Viem's own experimental serial path. The first RPC goes straight
// to Anvil. The optional control substitutes just the missing-method error.
export async function captureFallback(local, {
  from, target, calls, id, control = false, forceAtomic = false, mandatory = false, optIn = true,
}) {
  const { submit, mine } = locals.get(local)
  const { rpc, chainId } = local
  assert(local.accounts.includes(from))
  assert(isAddress(target) && calls.length > 0)
  let nonce = Number(await rpc('eth_getTransactionCount', [from, 'pending']))
  let send
  let network
  const sent = []
  const queried = []
  let nextId = 1
  const transport = custom({
    async request({ method, params = [] }) {
      // Deterministic envelope IDs at the EIP-1193 boundary, as above.
      const header = { jsonrpc: '2.0', id: nextId++ }
      const request = { ...header, method, params: JSON.parse(JSON.stringify(params)) }
      if (method === 'wallet_sendCalls') {
        assert.equal(send, undefined)
        try {
          if (control)
            throw Object.assign(new Error('Method not found'), { code: -32601 })
          return await rpc(method, params)
        } catch (e) {
          const error = { code: e.code, message: e.message }
          send = { request, response: { ...header, error } }
          throw e
        }
      }
      assert(send)
      if (method === 'eth_chainId') {
        const result = await rpc(method, params)
        assert.equal(result, numberToHex(chainId))
        network ??= { request, response: { ...header, result } }
        return result
      }
      if (method === 'eth_sendTransaction') {
        assert(network)
        assert.equal(params[0].from, from)
        assert.equal(params[0].to, target)
        const result = await submit({ ...params[0], gas: '0x200000', nonce: numberToHex(nonce++) })
        sent.push({ request, response: { ...header, result } })
        return result
      }
      assert.equal(method, 'eth_getTransactionReceipt')
      queried.push(params[0])
      return rpc(method, params)
    },
  }, { retryCount: 0 })
  const client = createWalletClient({ chain: { id: chainId }, account: from, transport })
  let result
  try {
    result = await client.sendCalls({
      id, calls: calls.map(data => ({ to: target, data })), forceAtomic,
      capabilities: mandatory ? { probe: { optional: false } } : undefined,
      experimental_fallback: optIn, experimental_fallbackDelay: 0,
    })
  } catch (e) {
    assert.equal(sent.length, 0)
    assert.equal(send.response.error.code, -32602)
    throw e
  }
  assert.equal(sent.length, calls.length)
  const hashes = sent.map(pair => pair.response.result)
  async function status() {
    const report = await client.getCallsStatus(result)
    assert.deepEqual(queried.splice(0), hashes)
    return {
      ...pick(report, ['version', 'atomic', 'chainId', 'status', 'statusCode']),
      receipts: report.receipts.map(r => pick(r, ['transactionHash', 'status'])),
    }
  }
  const pending = await status()
  await mine()
  const final = await status()
  const transactions = await Promise.all(hashes.map(hash => evidence(rpc, hash)))
  return {
    send, allowFallback: optIn, fallback: { network, transactions: sent },
    sdk: { id: result.id, pending, final }, execution: { transactions },
  }
}

// Queue a single block on our private chain, retaining the zero-value and
// unlocked-development-account checks used by the original adapter.
export async function mineTogether(local, txs) {
  assert(locals.has(local) && txs.length > 0)
  const { submit, mine } = locals.get(local)
  const hashes = []
  for (const tx of txs) hashes.push(await submit(tx))
  await mine()
  return hashes
}
