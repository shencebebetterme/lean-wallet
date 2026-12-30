# Lean Wallet Calls · 钱包批量调用

从 EIP-5792 钱包请求追到实际调用、日志与收据，核对指定链分支上的最终交付。

[English](README.md) · [交付证明](#重组后重新核对交付) · [钱包批次](#跟踪调用进入-evm) · [LeanFactory](https://github.com/shencebebetterme/LeanFactory/blob/main/README.zh-CN.md)

> **三笔交易均成功，总数也如期达到 13。原本属于条目 9 的 3 个单位却记到了条目 8。**

链重组后，替换交易可以沿用原发送方和 nonce，同时改变调用内容。应用将请求标为已交付前，应对照原请求检查替换交易的输入、事件和各条目的最终计数。

用 Elan 安装 [Lean 4.35.0](lean-toolchain)，准备 Python 3.10 及以上版本。在仓库根目录离线重放两份 Anvil 记录，只需 Python 标准库，无需连接钱包或节点。

```sh
lake build
python3 -S scripts/delivery.py examples/delivery/repriced.json

# 反例，预期退出码 1
python3 -S scripts/delivery.py examples/delivery/redirected.json
```

| Anvil 记录 | Viem 对 nonce 3 的判定 | 条目 7 | 条目 8 | 条目 9 | 退出码 |
| --- | --- | ---: | ---: | ---: | ---: |
| [提高 gas 上限](examples/delivery/repriced.json) | `repriced` | 10 | 0 | **3** | 0 |
| [改变调用内容](examples/delivery/redirected.json) | `replaced` | 10 | **3** | 0 | 1 |

两次均输出 `successful=3` 和 `after="13"`。在改写条目的记录中，第二次调用从 `deliver(9, 3)` 变为 `deliver(8, 3)`。[检查器](Wallet/Delivery.lean#L193)报 `reason=replacement_input`、`mismatch=1`（从 0 编号）。

以上命令只输出判定。[复验证书](#重组后重新核对交付)还可证明，实测的[逐条目计数](Wallet/DeliveryProof.lean#L304)与在本地计数合约模型中重放原请求的结果不同。

## 跟踪调用进入 EVM

对于 [EIP-5792](https://eips.ethereum.org/EIPS/eip-5792) 钱包批次，可将请求与 EVM 调用数据、回执和日志对照，核对哪些调用实际执行、哪些效果在回滚后保留，以及 Viem 的降级行为是否符合所选策略。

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

这三条 L5 路径的信任边界各不相同。普通钱包模式信任上链日志中的归属，缺少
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

[在 LeanFactory 复验证明](https://github.com/shencebebetterme/LeanFactory/blob/main/PROJECTS.md#lean-wallet-calls)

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

## 重组后重新核对交付

这条独立的 L5 路径跟踪对[本地计数合约](integration/evm/Delivery.sol)的三次逐笔调用。
共同锚点的总数为 2，在旧分支达到 13，回滚后退至 2，在新分支又回到 13。
原有 EIP-5792 轮询规则保持不变。

```sh
lake build
d=$(mktemp -d)
python3 -S scripts/delivery.py examples/delivery/reincluded.json --write "$d/Fresh.lean"
python3 -S scripts/delivery.py examples/delivery/reincluded.json --verify "$d/Fresh.lean"

# 以下两条命令对同一实测故障都返回 1
python3 -S scripts/delivery.py examples/delivery/redirected.json --write "$d/Fault.lean" || test "$?" -eq 1
python3 -S scripts/delivery.py examples/delivery/redirected.json --verify "$d/Fault.lean" || test "$?" -eq 1
```

| 本地观测 | Viem 对第 1 号位置的处理（从 0 起） | 结果 |
| --- | --- | --- |
| [重新上链](examples/delivery/reincluded.json) | 哈希相同，所在区块改变 | 三个回执位置全部刷新，确认数为 4、3、2 |
| [提高 gas 上限](examples/delivery/repriced.json) | `repriced`，调用数据不变，gas 单价仍为零 | 三次交付均符合请求，确认数为 5、4、3 |
| [改写条目](examples/delivery/redirected.json) | `replaced`，发送方与 nonce 不变，调用数据改变 | 退出码 1，`replacement_input`，`mismatch=1`，期望条目 9，实际条目 8 |

[采集器](integration/evm/delivery.mjs)在第 2 块读取共同锚点，其中已有 2 个单位。
旧分支达到确认数后，采集器恢复 Anvil 快照。此时逐一查询旧回执，三次都返回
`null`。新分支先产生一个空块，再执行交易。采集器重新查询原哈希，并携带原发送方、
nonce 和调用内容执行 `waitForTransactionReceipt`。在改写条目的样例中，
第二笔旧交易按哈希查询已无回执，但将**缓存的旧回执**传给
`getTransactionConfirmations` 仍得到 5。新交易实际有 4 次确认。仅按高度计算的
确认数无法确定哪笔交易进入了当前分支。

[Wallet.Delivery.sound](Wallet/DeliveryProof.lean#L277) 证明每个通过检查的请求位置都对应
自己的 nonce、完全匹配的调用字节、成功回执与事件，且能在选定分支的交易列表中找到
对应位置。刷新后的回执都不属于被移除的区块。从旧分支末态逐笔撤销，再重放新分支
的任意区块前缀，结果与实测计数器和原始请求相应前缀的结果一致。相同调用按各自位置
计入一次。结论包含最终 nonce、总数及逐条目增量。对实测拒绝样例，内核还根据条目
计数不相等，证明 `DeliveryReplay.notRecovered`。

[命令行](scripts/delivery.py)输出 JSON。退出码 0 表示通过，1 表示模型拒绝，
2 表示输入格式错误、证书错配或工具故障。发证和核验都保留这一判定。
`--write` 要求新建文件。核验器重建类型化证明并绑定原始文件的 SHA-256，
逐字节比对后，仅对在临时目录中重建的源码运行 `--trust=0`。证书保留发送方、
调用内容和计数器读数，须与原始输入同样保管。
[离线测试](tests/test_delivery.py)独立重放日志，检查六种证书交叉错配，
并将同一交易哈希的回执位置换回旧分支，在 Lean 中同时反证检查条件和恢复结论。
运行 `python3 -S tests/test_delivery.py --all-proofs`，可对另外 40 份拒绝样本逐一
发证和核验，其中一份仅旧回执满足确认数门槛。

### 复现两条分支

[锁文件](integration/evm/package-lock.json)固定 Anvil 1.7.1、Viem 2.58.15
和 solc 0.8.35。在支持的平台上使用 Node 22 以上版本。测试通过私有 IPC 访问
临时节点，仅使用零余额的开发账户，所有交易的转账金额均为零。

```sh
npm ci --prefix integration/evm --include=dev --include=optional --ignore-scripts --no-audit --no-fund
# 仅在 glibc 低于 2.35 的 x86-64 Linux 上，安装后执行下一行
# python3 integration/evm/prepare-libc.py
d=$(mktemp -d)
node integration/evm/delivery.mjs "$d"
diff -r examples/delivery "$d"
node integration/evm/delivery.mjs --sweep
```

可选扩展测试对 12 组新采集的分叉记录逐份发证、核验，两个分支共执行 156 笔交易，
其中 4 组交付被拒绝。单块最多测试 16 笔交易，单位数覆盖超过 2¹²⁸ 的整数。
其中一种布局跟踪了新分支上 32 个区块内的 16 个条目。
[解析器](Wallet/DeliveryWire.lean)支持不超过 512 KiB 的 `wallet-delivery/1`，
每条分支最多 32 块、16 笔交易，最多跟踪 16 个条目。区块只能为空，或全部由
同一发送方成功调用 `deliver(uint256,uint256)`，每次增加的单位数为正。
[模型](Wallet/Delivery.lean)核对两条分支的区块链接、完整交易列表和每个区块
观测到的 nonce 与计数器快照。

| 输入 | 含义 |
| --- | --- |
| `chainId`、`from`、`to`、`requests`、`minimum` | 单一发送方与合约、按顺序排列的条目及单位数、正整数确认门槛（包含交易所在块） |
| `anchor`、`rollback`、`probes` | 回滚前后的共同区块及其状态，随后逐笔查询原交易哈希 |
| `removed`、`adopted` | 从共同锚点之后开始的两段分支。每个区块记录头部信息和交易哈希列表、逐笔交易和回执的字段投影，以及块末 nonce 与计数器读数 |
| `waits` | 原交易哈希、回滚前确认数、新分支末端按旧回执计算的确认数、原哈希的新查询结果、Viem 替换原因、本次回执位置、状态及确认数 |

RPC 整数采用最短十六进制写法。合约读数与事件数据字占 32 字节。
计数器按精确自然数计算，不允许溢出回绕。

**信任边界**。调用方负责选定规范分支，确认 RPC 记录与合约真实，并提供完整窗口。
JSON 投影、字节绑定和采集在内核外完成。证明说明记录内部一致，不证明分叉选择、
终局性、签名有效性、EVM 正确性或真实支付。
[Lean Reorg](https://github.com/shencebebetterme/lean-reorg/blob/main/README.zh-CN.md)
另行处理给定规范窗口下的日志索引恢复。

### 核对范围扫描和钱包回执

可选的 `--windows` 模式保留三份原始记录，另存[六次范围扫描](examples/windows)。
采集器在每条分支结束前分别读取区块头、`eth_getBlockReceipts` 和 `eth_getLogs`。
沿用上面的环境运行。

```sh
out=$(mktemp -d)
node integration/evm/delivery.mjs --windows "$out"
for file in examples/delivery/*.json examples/windows/*.json; do
  cmp "$file" "$out/$(basename "$file")" || exit 1
done
```

[离线测试](tests/test_delivery.py)比较单独采集的整块回执、扫描日志和钱包逐笔查询结果。
对通过验收的记录，[`receipt_projection`](Wallet/DeliveryProof.lean) 证明两条分支的回执事件
都按顺序还原原请求。新分支事件与刷新后的等待位置一一对应，与旧分支事件没有共同区块哈希。
[范围检查器](https://github.com/shencebebetterme/lean-reorg)的 `scripts/receipts.py`
能验证每份扫描，包括把条目 9 的单位转记给条目 8 的那次执行。索引可以准确记录一笔
钱包必须拒绝的交付。三种 RPC 请求仍依赖同一个本地节点。
