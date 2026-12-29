# 从钱包批量调用追到本地 EVM 证据

[English](README.md) · [返回 Lean Wallet Calls](../../README.zh-CN.md)

前两次调用一模一样，发出的事件也相同。第三次调用改变状态却不发事件。
钱包只确认了一笔交易。怎样核对哪些调用实际执行过，哪些最终保留了效果？

## 回放四份记录

在仓库根目录运行以下命令。使用 Lean 4.35.0 和 Python 3.10 以上版本即可。
读取保存的记录无需安装 JavaScript 包或启动节点。

```sh
lake build
.lake/build/bin/wallet --evm examples/evm/atomic.json
.lake/build/bin/wallet --evm examples/evm/reverted.json
.lake/build/bin/wallet --evm examples/evm/partial.json
python3 tests/test_evm.py
```

| 记录 | 尝试执行 | 保留效果 | 跳过 | 结果 |
| --- | --- | --- | --- | --- |
| [原子成功](../../examples/evm/atomic.json) | 0, 1, 2 | 0, 1, 2 | — | 200，四条事件依次归属 0、0、1、1 |
| [原子回滚](../../examples/evm/reverted.json) | 0, 1 | — | 2 | 500，两个合约的计数器都保持原值 |
| [部分回滚](../../examples/evm/partial.json) | 0, 1, 2 | 0, 2 | — | 600，第二笔交易回滚 |
| [请求被改写](../../examples/evm/mismatch.json) | — | — | — | 证据不一致，不输出归属 |

下标从 0 开始。省略文件名时，`wallet --evm` 接受每行一个 JSON 对象。
[解码器](../../Wallet/EvmWire.lean)读取两个字段。`trace` 沿用原有 CLI
的输入格式。`execution.transactions` 将每笔上链交易、回执和顶层调用帧的投影
配在一起。退出码 0 表示记录自洽，1 表示证据不一致，2 表示输入格式错误。
完整回滚也可以是一份自洽的记录。

试试反例。响应和上链日志保持原样，仅把请求中不产生事件的 `quiet(4)` 改成
`quiet(5)`。原有投影不含实际执行的字节，仍会返回确认成功。

```sh
python3 -c 'import json; print(json.dumps(json.load(open("examples/evm/mismatch.json"))["trace"]))' \
  | .lake/build/bin/wallet
.lake/build/bin/wallet --evm examples/evm/mismatch.json
# 预期退出码 1，原因为 calldata
```

## 实际执行

使用 Node 22 以上版本和 npm，适用于 x86-64 或 arm64 的 Linux 与 macOS。
独立依赖锁固定了 [Anvil 1.7.1](https://github.com/foundry-rs/foundry/releases/tag/v1.7.1)、
[OpenZeppelin Contracts 5.6.1](https://github.com/OpenZeppelin/openzeppelin-contracts/blob/v5.6.1/contracts/utils/Multicall.sol)、
[Solidity 0.8.35](https://docs.soliditylang.org/en/v0.8.35/abi-spec.html) 和
[Viem 2.58.15](https://www.npmjs.com/package/viem/v/2.58.15)。安装时需要访问包仓库。

```sh
npm ci --prefix integration/evm --include=dev --include=optional --ignore-scripts --no-audit --no-fund
node integration/evm/replay.mjs
```

官方 Linux x86-64 Anvil 二进制依赖 glibc 2.35 以上版本。
旧版主机请在安装依赖后执行 `python3 integration/evm/prepare-libc.py`，
再运行 Node 命令。这个可选脚本依赖 `ar` 和 Python，核对固定的 SHA-256 后从
[Debian 的 libc6 包](https://deb.debian.org/debian/pool/main/g/glibc/libc6_2.36-9+deb12u14_amd64.deb)
提取三个文件。也可把本地包路径作为第一个参数。加载器位于
`node_modules` 中，仅用于 Anvil 子进程。

[测试程序](replay.mjs)编译 [Probe.sol](Probe.sol)，逐个核对两个已部署合约
的运行时代码和编译器输出，并逐字节复现保存的 JSON。37 个批次包含 70 笔
批次交易、105 次请求调用，逐项检查合约状态、解码后的事件、SDK 状态与
Lean 判定。两种执行方式都覆盖一至三次操作的全部失败组合，另测动态参数的
字长边界。前三批把两个计数器从 0/0 改为 10/6，整批回滚后保持 10/6，
最后变为 18/14。只有显式运行 `node integration/evm/replay.mjs --write`
才会刷新记录文件。

运行 `node integration/evm/replay.mjs --certificates` 可以对实时采集的记录
生成并核验 102 份证明。37 批原生调用各生成一份普通钱包证书和一份 EVM 证书，
28 批完成逐笔提交的降级调用各生成一份 Viem 证书，其中 14 批被策略拒绝。
测试也核对包含 8 个动态输入、长度为 3,466 个字符的 Multicall 字节串。
额外的内核复验需要更长时间。

[普通钱包记录](../../examples/sdk/atomic.json)直接取自第一批原生调用，
[降级对照](../../examples/viem/method-not-found.json)保留了它自己的真实上链交易。
参见[离线决策核验](../../README.zh-CN.md#核验普通钱包与-viem-决策)。

## Viem 自行决定降级时会发生什么

测试程序会另起一条临时链，把 `wallet_sendCalls` 直接发给 Anvil。
节点返回 −32602。启用 `experimental_fallback` 时，这个版本的
[Viem sendCalls](https://github.com/wevm/viem/blob/viem@2.58.15/src/actions/wallet/sendCalls.ts#L172-L272)
会识别错误消息，逐笔提交交易，再按顺序拼接交易哈希、链编号和 32 字节标记，
生成一个合成 ID。
[Viem getCallsStatus](https://github.com/wevm/viem/blob/viem@2.58.15/src/actions/wallet/getCallsStatus.ts#L68-L108)
按这些哈希调用 `eth_getTransactionReceipt`。这条路径不含能力查询、钱包接受批次
或钱包返回批次状态的证据。

```sh
.lake/build/bin/wallet --viem examples/viem/anvil.json
# 预期退出码 1
python3 tests/test_viem_evm.py
```

在[这份记录](../../examples/viem/anvil.json)里，调用 0 和 2 的字节完全相同，
对应的交易哈希却不同。`executionMatches=true` 和 `observedCommitted=[0,2]`
说明实际执行情况，SDK 状态从 100 变成 600。`valid=false` 和
`fallback=blocked` 表示项目原有策略会拒绝在 −32602 之后重试。
这项策略要求明确的方法不可用错误。即便 SDK 报告 200，合成 ID 也无法取得
`confirmed=true`。

一至三次调用的全部失败组合产生 14 个直连案例和 14 个对照案例，共 68 笔上链交易。
对照组仅将最初的钱包错误换成 −32601，此后的所有操作照常在 Anvil 执行。
另有三项测试确认未发出交易，分别为关闭降级、要求必选能力（5700）、
要求两次调用原子执行（5760）。后两项错误由 SDK 在本地返回。

[FallbackRun](../../Wallet/Viem.lean)检查上述两种错误、稳定的链、完整的逐笔提交、
SDK 合成 ID、待处理与最终状态，并复用直接交易的 EVM 证据核验。
此处假设明确允许降级、没有升级、历史 ID 或扩展能力。`mined_slot`
逐个关联请求、提交、上链交易和 SDK 回执。`observed_committed`刻画哪些位置
保留了效果。`policy_iff` 证明符合这两类执行证据的记录中只有 −32601 对照组
通过项目原有策略。缺失交易哈希、其他钱包的错误匹配规则和只提交部分调用
都超出本模型范围。

## 原生适配器的证据采集和检查

[local.mjs](local.mjs) 启动临时 Anvil 链，使用 Cancun 规则，账户余额、
Gas 价格和转账金额均为零。客户端经私有 Unix 套接字与自己的节点通信。
HTTP 仅监听回环地址的临时端口。测试仅使用已解锁的开发账户，不提供密钥，
不分叉外部链，不访问外部 RPC，不记录签名。

1. Viem 在项目内的 EIP-1193 适配器上实际调用 `getCapabilities`、
   `sendCalls` 和 `getCallsStatus`。适配器实现有限的
   [EIP-5792](https://eips.ethereum.org/EIPS/eip-5792) 操作。
   所有交易依次进入待处理池，先查询一次，再生成一个区块并重新查询，
   响应取自真实的本地交易回执。
2. 原子模式向同一目标提交一笔 OpenZeppelin `multicall(bytes[])`。
   在标准的发送方上下文中，自委托调用保留 `msg.sender`，首个失败子调用
   使整笔交易回滚。顺序模式为每次操作提交一笔独立交易。这是本项目钱包
   适配器的实现选择，EIP-5792 也允许其他策略。
3. 独立采集器查询交易、交易回执以及开启
   [callTracer 和 withLog](https://geth.ethereum.org/docs/developers/evm-tracing/built-in-tracers#call-tracer)
   的 `debug_traceTransaction`。保留帧层级、数据、失败标志和日志位置，
   舍弃签名、返回字节、日志布隆过滤器和 Gas 预算。按观察到的调用帧数量
   分配调用下标，即便两份输入完全相同也不必按内容查找。
4. Lean 投影核对链、发送方、目标、nonce、区块和交易位置、回执身份、
   状态与耗气。它按请求重建完整 ABI 字节，包含失败后跳过的部分，并要求
   重新计算出的上链日志与输入一致。它检查回执日志的发出方、数据、主题、
   移除标记，按日志顺序给出 `logOwners`，每个元素都是原始调用下标。

这里有两个容易混淆的细节。这个版本的
[Anvil 跟踪器](https://github.com/foundry-rs/foundry/blob/4072e48705af9d93e3c0f6e29e93b5e9a40caed8/crates/anvil/src/eth/backend/mem/mod.rs#L3567-L3583)
为顶层帧填入**块内累计耗气**。顺序模式的第二笔交易耗气 `0x9b1e`，
其帧记录 `0x13611`，包括第一笔的 `0x9af3`。此外，回滚后的跟踪帧仍可
包含临时事件，对应回执没有日志。只有最终保留的事件才会输出归属。

在这里的独立 Anvil 配置中，每笔交易还必须消耗至少 21,000 Gas。
[变异测试](../../tests/test_evm.py)同时改写所有副本和累计值。这一下限可以
发现明显偏低的耗气记录，完整的 Gas 计费规则仍在模型范围之外。

## 证明与边界

* [Multicall.lean](../../Wallet/Multicall.lean) 证明动态参数偏移公式、
  相邻参数的尾部边界、事件来源和回执投影。
* [Evm.lean](../../Wallet/Evm.lean) 中的 `Capture.trace_confirmed`、
  `Capture.confirmed_atomic`、`Capture.attempt_partition` 和
  `Capture.tracer_gas` 连接新增证据与原始确认判定，核对尝试执行的前缀
  和累计耗气。偏移定理针对这里的编码器，实际执行时与 Viem 产生的字节对照。
* [Attribution.lean](../../Wallet/Attribution.lean) 证明原子回滚停在
  第一个失败项且不保留任何日志。`Capture.partial_commit` 证明部分回滚中
  既有成功保留的调用，也有失败的调用。`Capture.indexed_log` 证明每条输出
  日志归属于一个确实保留效果的请求位置，并有匹配的输入和调用帧事件。
* [Evidence.lean](../../Wallet/Evidence.lean) 将上述定理接入
  [离线证书](../../README.zh-CN.md#离线核验原生-evm-证书)。
  [篡改测试](../../tests/test_certificates.py) 分别修改输入字节、类型化执行记录、
  跳过的调用数据及输出的日志归属。

模型允许每项操作额外执行零次或一次普通的叶子 CALL，父级可在调用前后发出事件。
它假设区块稳定且只含该批次，发送方与目标各一个，使用标准发送方上下文，
无转账金额、无扩展能力，采集器提供真实记录。RPC 来源、合约身份、
嵌套调用内部参数和状态变化需要独立验证。若所有输入一起伪造，仍有可能彼此一致。
证明不涵盖字节码正确性、上链包含证明、终局性或生产钱包保证。
合约状态由实际执行测试另行对照。
