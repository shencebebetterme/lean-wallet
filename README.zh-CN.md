# Lean Wallet Calls · 钱包批量调用

[English](README.md) · [LeanFactory](https://github.com/shencebebetterme/LeanFactory/blob/main/README.zh-CN.md) · [EIP-5792](https://eips.ethereum.org/EIPS/eip-5792)

重放 EIP-5792 钱包批次，将请求与 EVM 调用数据、回执和日志对照。Lean 4 核对实际执行的调用、回滚后保留的效果，以及 viem 的降级行为是否符合所选策略。

[复验命令与证明](https://github.com/shencebebetterme/LeanFactory/blob/main/PROJECTS.md#lean-wallet-calls)

## 跟踪调用进入 EVM

```sh
lake build
lake exe wallet --evm examples/evm/atomic.json
lake exe wallet --evm examples/evm/reverted.json
lake exe wallet --evm examples/evm/partial.json
```

[本地执行指南](integration/evm/README.zh-CN.md)使用 Viem 调用项目内的
EIP-5792 适配器，在临时 Anvil 链部署 OpenZeppelin Multicall 并复现样例。
离线检查器将实际执行帧与回执日志一一核对。部分回滚时，调用 0 和 2 保留效果，
调用 1 回滚。原子执行时，相同的失败导致调用 0 一同回滚，调用 2 被跳过。
可从[归属证明](Wallet/Attribution.lean)和[变异测试](tests/test_evm.py)开始阅读。
全程无需钱包凭据或外部链。

第二条路径把 `wallet_sendCalls` 直接交给 Anvil。启用实验性降级的 Viem
2.58.15 收到 −32602 后逐笔提交了三笔交易，其中两笔成功。
[执行记录](examples/viem/anvil.json)与实际链上执行一致，
[项目的客户端策略](Wallet/Viem.lean)仍拒绝这次重试。运行
`.lake/build/bin/wallet --viem examples/viem/anvil.json` 可同时看到两项判定，
预期退出码 1，`executionMatches=true`。

## 确认成功但调用不符

钱包已经确认，记录中的请求仍可能和实际调用不符吗？
[改写静默操作的反例](examples/evm/mismatch.json)中，响应与上链日志依旧相互
匹配。按请求重建链上交易的调用字节，就能发现差异。

## 离线核验原生 EVM 证书

运行 `lake build` 后，只需固定版本的 Lean 工具链和 Python 3.10 以上版本的
标准库。请为证书选择尚不存在的输出路径。

```sh
d=$(mktemp -d)
.lake/build/bin/wallet --evm --certificate "$d/Wallet.lean" examples/evm/atomic.json
python3 scripts/verify.py examples/evm/atomic.json "$d/Wallet.lean"
.lake/build/bin/wallet --evm examples/evm/mismatch.json
# 预期退出码 1，原因 "calldata"
```

[证书](Wallet/Certificate.lean)证明一份具体的类型化执行记录通过了检查。
[Capture.evidence](Wallet/Evidence.lean)推导出已尝试与跳过的调用如何覆盖
整个请求，事件如何对应回执日志，每条日志来自哪个已提交的调用，以及确认
与全部交易成功之间的充要关系。内核核对完整 Multicall 输入，包括发生回滚
后跳过的调用，还核对程序输出的执行下标、日志归属和每个调用的交易哈希。
一致的部分执行或回滚记录也能获得证书，此时 `confirmed=false`。

[核验器](scripts/verify.py)将提交的证书与 Lean 和 Python 分别重新生成的
内容逐字节比对。Python 独立编码 ABI 并计算执行结果。只有核验器在私有目录
中重建的文件会交给 Lean。请勿直接运行来历不明的证书。成功时输出
`verified` 并返回 0，内容错配或证明失败返回 1，输入格式或调用错误返回 2。
仅在有效 JSON 末尾追加一个换行，再配上旧证书，核验器也会以 1 退出并向
标准错误输出 `certificate_mismatch`。

## 核验普通钱包与 Viem 决策

[普通钱包记录](examples/sdk/atomic.json)从上面第一批 Viem 与 Anvil
实际执行中直接提取，包含请求、两次轮询和上链日志。

```sh
d=$(mktemp -d)
.lake/build/bin/wallet --certificate "$d/Ordinary.lean" examples/sdk/atomic.json
python3 scripts/verify.py --wallet examples/sdk/atomic.json "$d/Ordinary.lean"
.lake/build/bin/wallet --viem --certificate "$d/Control.lean" examples/viem/method-not-found.json
python3 scripts/verify.py --viem examples/viem/method-not-found.json "$d/Control.lean"
```

[Recording.evidence](Wallet/Recording.lean)证明后续轮询保留已观察到的回执，
终态报告不能再改写。要求原子性的批次必须有连续的上链位置，不能部分回滚。
确认后，每个调用恰好对应一行成功的上链记录。逐笔降级
要求方法明确不可用、客户端显式允许且没有必选能力。记录中的逐笔交易哈希
对应提交位置，不能证明交易已上链。[交换回执顺序](examples/swapped-receipts.json)
会导致 `status_or_receipts` 错误，无法生成证书。

Viem 的[对照组](examples/viem/method-not-found.json)仅在第一次调用钱包方法时
注入 −32601，后续交易仍由 Viem 提交给 Anvil。
[直连记录](examples/viem/anvil.json)实际收到 −32602，调用 0 和 2 成功，
调用 1 回滚。

```sh
d=$(mktemp -d)
.lake/build/bin/wallet --viem --certificate "$d/Blocked.lean" examples/viem/anvil.json || test "$?" -eq 1
python3 scripts/verify.py --viem examples/viem/anvil.json "$d/Blocked.lean"
```

**这份直连记录生成证书时返回 1。** 证书证明执行记录一致，重试策略拒绝
这次提交，即 `executionMatches=true`、`valid=false`。核验正确的拒绝证明
时返回 0。若在 CI 中强制执行重试策略，须检查生成命令的退出码。执行证据
本身不一致时不会生成证书。

[FallbackRun.evidence](Wallet/Retry.lean)把位于不同位置的相同请求与它们各自
的上链交易和 SDK 回执相连，证明哪些位置确实提交成功、状态 600 同时具备
成功和回滚回执、在这两类错误中只有 −32601 能通过策略。两种情况都不会产生
原生确认。此 SDK 模型要求完成全部逐笔提交、链保持稳定、显式允许降级，
且没有升级或扩展能力。

三条 L5 路径的信任边界各不相同。普通钱包模式信任上链日志中的归属，缺少
执行帧时无法发现静默调用被改写。两条 Anvil 路径都依赖完整真实的本地采集、
合约身份和指定跟踪器的约定。证书不能证明交易的链上包含性、终局性或实际
状态改变。JSON 解码和逐字节比对在内核外执行。证书以十六进制保留完整输入，
请按原始记录的敏感程度保管。核验器默认使用 `--evm`。长输入采用较高的
递归深度，旧模板仍须在原深度下通过内核复验。超大记录可能超出内核资源。
[篡改回归](tests/test_decisions.py)覆盖替换决策、修改输入、注入代码和伪造
已提交位置。

## 检查钱包记录

安装 Elan、Lean 4.35.0 和 Python 3.10 以上版本。核心测试无额外 Lean 或
Python 依赖，装好工具链后可完全离线运行。

```sh
lake build
lake exe wallet examples/atomic.json
lake exe wallet examples/partial.json
./scripts/check.sh
```

[原子批次示例](examples/atomic.json)中的钱包起初为 `ready`，完成升级后，
两轮查询依次得到 100 和 200。输出的 `transactionByCall` 数组中，前两个元素
是第一笔交易的哈希，第三个元素是第二笔交易的哈希。调用 0 和 1 共用一张回执，
调用 2 单独占一张。这个对应关系取自调用方提供的上链日志。

| 示例 | 可以观察到什么 |
| --- | --- |
| [原子批次](examples/atomic.json) | 三次调用落在两笔相邻的交易中，`confirmed=true` |
| [回执对调](examples/swapped-receipts.json) | 哈希集合相同，顺序不同，检查失败 |
| [部分回滚](examples/partial.json) | 前面的调用已成功，后续交易回滚，状态为 600 |
| [必需能力](examples/required-capability.json) | 批次级可选的能力在某次调用中成为必需项，错误码 5700 |
| [拒绝升级](examples/rejected-upgrade.json) | 就绪的钱包返回 5750，未提交 |
| [未知批次](examples/unknown-bundle.json) | 提交后查询返回 5730，结果仍未确定 |
| [允许回退](examples/fallback.json) | 方法不可用，客户端明确允许回退，逐笔提交的两条记录匹配 |
| [禁止回退](examples/unsafe-fallback.json) | 相同的逐笔提交违反 `atomicRequired=true`，检查失败 |

```sh
.lake/build/bin/wallet examples/unsafe-fallback.json
# 预期退出码 1，reason 为 "serial_fallback"
```

传文件时读取一份 JSON，省略文件时从标准输入逐行读取 JSON。退出码 0 表示
记录与模型一致，1 表示模型检查失败，2 表示格式错误或输入超出支持范围。
多行输入返回最大的退出码。用户拒绝、超时或部分回滚都可能是自洽的记录。
只有 `confirmed=true` 时 `transactionByCall` 才会列出哈希。
逐笔提交在本模型中没有原生批次的确认回执。

## 标准要求与本项目的约定

依据 [Final 版钱包调用 API](https://eips.ethereum.org/EIPS/eip-5792) 和
[锁定的规范源码](https://github.com/ethereum/EIPs/blob/5b0c8dce4bc67d34082eff7950d44be928641207/EIPS/eip-5792.md)。
示例使用 `2.0.0`。假设扩展能力不会改写基本执行规则。

* **能力查询**。EIP 要求按链解释 `atomic`。缺失表示这条链不支持批量提交。
  明确返回 `unsupported` 仍可按顺序执行批次。要求原子执行时，
  `ready` 需先升级，`supported` 可直接提交。本项目使用一次实时查询，
  只合并当前链和全局键 `0x0` 中明确标示 `supported` 布尔值的扩展。
  全局和本链同名的扩展会因歧义被拒绝。查询方法不可用时没有原生能力证据。
* **请求**。EIP 要求钱包支持每项必需能力，包括单次调用上的要求。
  只有 `optional: true` 表示可选。应用提供的批次 ID 必须原样返回，
  重复 ID 必须被拒绝。这里每份记录固定一个应用、显式发送方和一条链。
  调用列表非空，批次 ID 为 1 至 4096 字节的小写十六进制串，链 ID
  为不带前导零的非零值。规范正文的最短编码要求优先于示例的 `0x01`。
  地址与数据按字节比较。数值按 [EIP-1474](https://eips.ethereum.org/EIPS/eip-1474#quantity)
  编码，另设 256 位上限。未提供金额与显式零保留区别。
* **执行**。要求原子执行时，调用必须连续，不能留下部分实质效果。
  按发送接口对 `atomicRequired=false` 的许可，具备原子能力的钱包也可选择
  按顺序执行。若回报原子执行，则必须具备相应能力或已完成升级。对于原子批次，
  项目额外要求所有交易位于同一块且交易索引连续，暂不覆盖跨块的原子批次。
* **回退**。EIP 允许在方法不可用时尝试逐笔提交。本项目的客户端另要求
  明确授权、未尝试升级、应用 ID 未被使用、两个层级都没有必需能力、
  原请求不要求原子执行，且 `wallet_sendCalls` 明确返回
  [−32601](https://www.jsonrpc.org/specification#error_object) 或
  [4200](https://eips.ethereum.org/EIPS/eip-1193#provider-errors)。
  超时、用户拒绝、查询结果失败或仅缺少某条链的能力条目都不能触发重发。
  逐笔提交的发送方、目标、数据、金额、顺序和观察到的链须与原请求一致。
* **错误码**。检查器核对发送错误 5700、5710、5720、5750 和 5760 对应的证据，
  并将 5730 限用于查询。用户选择、授权、钱包的大小限制和提供方故障依赖外部事实。
  记录中的 −32602 不会绕过输入检查。多个错误条件同时成立时不指定优先级。

## 记录格式

[输入适配器](Wallet/Wire.lean)接受一组普通的
[JSON-RPC 2.0](https://www.jsonrpc.org/specification) 请求与响应对。
下表中的外层结构、上链日志和回退策略由项目定义。

| 字段 | 含义 |
| --- | --- |
| `capabilities` | 针对发送方的 `wallet_getCapabilities`，可带链列表 |
| `send` | 一次 `wallet_sendCalls`，未收到响应时在请求对中标记 `timeout: true` |
| `evidence.priorIds` | 同一应用、发送方已使用的完整批次 ID 集合 |
| `evidence.upgrade` | 提交前的可信升级记录，值为 `idle`、`completed` 或 `declined` |
| `evidence.journal` | 截至最后一次成功查询观察到的上链项，含 `transactionIndex`、从 0 开始的 `callIndices` 和只保留相关事件的 `receipt` |
| `polls` | 有序的 `wallet_getCallsStatus` 记录。未出现终态时可用一次查询错误结束记录 |
| `allowFallback` | 客户端的明确授权，默认关闭 |
| `fallback` | 可选的 `eth_chainId` 观察结果和 `transactions` 下完整的 `eth_sendTransaction` 成功提交记录 |

[解析器](Wallet/Json.lean)拒绝重复键，数值仅接受整数字面量，并限制嵌套深度。
[RPC 映射](Wallet/Rpc.lean)检查外层请求 ID 和响应 ID 一致，并拒绝扩展元数据
之外的未知字段。多项检查会逐对比较，适用于较小的记录。

只建模 EIP 的五个具体状态码。上链日志为每一笔交易分配一组非空的调用，
各组依次拼接后必须是原调用顺序的前缀。回执状态代表组内所有调用的结果。

| 状态 | 本项目对回执的要求 |
| --- | --- |
| 100 等待中 | 有序前缀，若为原子批次则为空 |
| 200 已确认 | 所有调用都已覆盖，全部回执成功 |
| 400 链下失败 | 没有上链交易 |
| 500 全部回滚 | 至少一张回执，所有上链交易均回滚 |
| 600 部分回滚 | 非原子执行，同时存在成功和回滚的回执 |

终态报告需要完整匹配上链日志的回执投影，包含回滚记录和事件日志。
多轮查询须保留已报告的回执前缀，原子标记保持稳定。进入终态后只能重复相同
的投影字段。这里假设没有链重组。暂不覆盖仅部分逐笔提交成功、自定义状态码、
外层与内层执行结果不同的智能账户语义和 `wallet_showCallsStatus`。

每条日志最多有四个主题。回滚交易的回执不得出现日志，即使钱包和上链日志
中同时记载了同一条虚假事件也会拒绝。[Trace.reverted_no_logs](Wallet/Audit.lean)
对每个通过检查的上链记录证明了这条性质。调试帧中仍允许出现临时事件。

## 证明和测试

1. [Batch.lean](Wallet/Batch.lean) 证明能力的来源、批次 ID 未被使用、
   必需能力检查和允许回退的充要条件。
2. [Receipts.lean](Wallet/Receipts.lean) 证明上链记录有序、不同记录中的
   调用互不重叠、跨轮查询保留已有信息及部分回滚必须具备的证据。
3. [Audit.lean](Wallet/Audit.lean) 将这些结论连接到 CLI 使用的
   `Trace.valid` 和 `Trace.confirmed`。建议先读 `serial_safety`、
   `atomic_safety`、`confirmed_exactly_once` 和 `confirmed_attribution`。
   最后一个定理保证每次调用输出的哈希来自唯一对应且成功的上链记录。
4. [本地测试](scripts/check.sh) 运行 Lean 示例、公理依赖审计、`leanchecker`
   和 [Python 独立对照](tests/test_cli.py)。除八份示例外，还覆盖能力协商、
   回退条件、三次调用各前缀的全部连续分组及成败组合、多轮查询和格式错误。

运行 `python3 tests/test_issuance.py` 可做更全面的离线检查。程序对 2,519 份
生成记录逐一检查文件创建和退出码，独立重建每份已生成的证明，并按阶段、
降级决策、能力模式与 RPC 错误分组，每组取一个样本交给内核复验。
[实际 SDK 回放](integration/evm/README.zh-CN.md)另行检查执行记录一致的
Viem 调用，其中包括被策略拒绝的重试。

可选的 SDK 回放使用 Node 22 以上版本和锁定版本的
[Viem](https://www.npmjs.com/package/viem/v/2.58.15)，只有安装依赖时需要访问包仓库。

```sh
npm ci --ignore-scripts --no-audit --no-fund
node tests/viem.mjs
# 可选，逐份复验 14 组 SDK 记录
node tests/viem.mjs --certificates
```

[内存模拟提供方](tests/viem.mjs)使用八条原生记录核对 SDK 请求参数、
解析出的状态与回执顺序，另测六组双调用回退条件。多次相同的链查询合为
一份快照。对照范围限于测试中使用的 [Viem 接口](https://viem.sh/docs/actions/wallet/sendCalls)。

**原有记录的信任边界**。证明从类型化的数据投影开始。调用方须独立核实通信记录和网络稳定性，
提供完整的上链日志，标注调用与事件的归属，确认升级发生在提交前。
记录匹配本身无法证明真实链上执行、交易内部调用的连续性、实质效果、终局性、
ID 不可预测性或钱包隐私。检查器不签名，也不向外发送交易。
