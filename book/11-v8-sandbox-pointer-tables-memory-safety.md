# JS-11｜四级 JIT 编译器、去优化与沙箱｜V8 Sandbox 内存安全隔离：外部指针表、CodePointerTable 与 JIT 漏洞防御

> **一句话**：既然百万行级的动态 JIT 编译器不可能彻底消灭逻辑缺陷，V8 Sandbox 就干脆假设攻击者已经拿到了「堆内任意并发读写」原语——通过 1 TiB 虚拟地址隔离区配前后各 36 GiB 保护页、五大沙箱外句柄表（`ExternalPointerTable` / `CppHeapPointerTable` / `TrustedPointerTable` / `CodePointerTable` / `JSDispatchTable`）与 `TrustedSpace`，以实测 ≤1% 的纯软件开销将所有原生 C++ 指针和机器码入口彻底清出沙箱。
>
> 🎯 **这篇解决什么问题**：理解为什么单纯修补单个 JIT 漏洞永远赶不上新漏洞涌现，从而看懂 V8 Sandbox 的「假定堆已失守」威胁模型；吃透 1 TiB 沙箱地址空间、32 GiB `BoundedSize` 封顶、移位免边界检查索引与 7 位 `TypeTag` 位打包机制；看清 `JSDispatchTable`（Leaptiering）与硬件 PKU 如何构建前向控制流完整性（CFI）；并明确 Node.js `v26.15.1` 默认关闭 `v8_enable_sandbox` 的工程现实与服务端隔离底线。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中地址空间划分、五大句柄表容量与 100 万次/s 查表开销算例均可通过配套脚本 `calc/11.py` 复算。

## 导读 · 先给结论

过去十年里，Chrome 与 Electron 渲染进程中占比最高的一类高危零日漏洞，几乎都沿着同一条经典利用链展开：利用前几篇拆解过的 `Typer` 区间误算（`CVE-2021-21224`）、`LoadElimination` 别名遗漏（`CVE-2025-2135`）或 `Deoptimizer` 物化混淆（`CVE-2026-6307`），把 JavaScript 数组的长度改大获得堆内任意读写，紧接着篡改堆对象里直接嵌入的原生 C++ 指针或 JIT 机器码入口，一步完成任意原生代码执行（RCE） [[1]](https://v8.dev/blog/sandbox)。

V8 Sandbox 的核心洞察直截了当：传统内存安全语言（如把整个引擎重写为 Rust）无法解决 JIT 编译器自身推导逻辑错误（例如把 `0xFFFFFFFF` 算成 `-1`），而关掉 JIT 又会带来 1.5–10 倍性能滑坡 [[1]](https://v8.dev/blog/sandbox)。因此，V8 团队选择在进程内部筑起一道低开销软件隔离墙（辅以硬件 PKU 选项），其四条核心设计准则已在 Node.js `v26.15.1` 内置的 V8 14.6 源码中成型：

- 威胁模型先假定沙箱内部完全沦陷：按照 `deps/v8/src/sandbox/README.md:15-21` 的权威定义，沙箱假定攻击者能够任意且并发地篡改沙箱地址空间内的每一个字节，甚至可以借侧信道读取沙箱外内存；防御目标非常纯粹——绝不允许沙箱内的任何破坏溢出为对沙箱外进程内存的写入或控制流劫持 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md)。
- 1,096 GiB 虚拟地址空间配数学移位封死越界：64 位桌面端保留 1 TiB 沙箱（`kSandboxSize = 1ULL << 40`）加前后各 36 GiB 不可访问保护区（`kSandboxGuardRegionSize = 32 GB + 4 GB`）；所有沙箱内指针（`SandboxedPointer`）左移 24 位存储、使用前右移 24 位，所有缓冲区长度（`BoundedSize`）右移 29 位封顶于 32 GiB - 1 B，数学上保证任何越界访问都必撞上 36 GiB 保护页安全崩毁 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.cc) [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bounded-size.h)。
- 五大沙箱外句柄表替代全部原生指针：将宿主 C++ 指针、Oilpan 对象、`BytecodeArray`/`WasmTrustedInstanceData` 等可信对象、可执行机器码入口与函数派发信息全部移出沙箱，沙箱内仅保留左移编码后的 32 位句柄下标；移位编码保证了下标恒低于表容量，零分支校验即可安全查表，同时借 7 位 `TypeTag` 与 Intel PKU 写保护封杀伪造与跨类混淆 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/js-dispatch-table.h)。
- Node.js 服务端切勿产生虚假安全感：虽然 V8 Sandbox 在 Chrome/Electron 中已默认启用并纳入 Chrome VRP（纯软件开销 ≤1%），但查证 Node.js `v26.15.1` 根目录 `common.gypi:96, 130` 可见，标准 Node.js 构建默认设置 `v8_enable_sandbox = 0`（因服务端默认关闭指针压缩以突破 4 GiB 单堆上限） [[1]](https://v8.dev/blog/sandbox) [[20]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)。

![V8 内存安全防御三代演进：逐个修洞到 1 TiB 进程内沙箱](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-01.svg)

| 章节 | 核心机制 | 关键源码路径（Node.js `v26.15.1`） |
|---|---|---|
| 1. 威胁模型与 1,096 GiB 虚拟地址空间 | 假定沙箱沦陷、1 TiB 笼 + 前后 36 GiB 保护页、`SandboxedPointer` 与 `BoundedSize` | `include/v8-internal.h`、`sandbox/{sandbox.{h,cc},bounded-size.h,README.md}` |
| 2. 五大沙箱外句柄表与位级校验 | EPT/CppHeap/TPT/CPT/JDT 五表容量、移位免越界与 7 位 `TypeTag` 位打包 | `sandbox/{external,cppheap,trusted,code}-pointer-table.h`、`js-dispatch-table.h` |
| 3. `TrustedSpace`、前向 CFI 与硬件 PKU | `JSDispatchTable` 签名防错配、`SandboxHardwareSupport` PKEY 与 `BytecodeVerifier` | `sandbox/{js-dispatch-table.h,hardware-support.{h,cc},bytecode-verifier.{h,cc}}` |
| 4. 破壁测试与 Node.js 构建现实 | `v8_enable_memory_corruption_api`、`--sandbox-testing` 与 `common.gypi` 默认值 | `sandbox/README.md`、`common.gypi`、`common/globals.h` |
| 5. 公开事故与边缘沙箱成本算例 | `CVE-2023-2033`、V8 Sandbox 进 Chrome VRP、`CVE-2025-8880` 与 100 万次/s 算例 | v8.dev / Chrome Releases / Theori / NVD / `calc/11.py` |
| 6. 安全架构与排障 Runbook | 12 条面向不可信脚本隔离、原生扩展开发与沙箱回归测试的核查清单 | `sandbox/README.md`、`common.gypi` |

## 1. 威胁模型与 1,096 GiB 地址空间：如何用保护页和移位锁死沙箱

### 1.1 类比操作系统用户态/内核态的进程内边界

打开 `deps/v8/src/sandbox/README.md:10-21` 与 `GLOSSARY.md`，V8 团队把进程内沙箱直接类比为现代操作系统的用户态与内核态隔离（如同 Unix 用文件描述符整数表替代直接暴露内核 `struct file*` 指针） [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md) [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/GLOSSARY.md)：

- 沙箱内内存（V8 托管堆 + `ArrayBuffer` 后端缓冲区）视同不可信的「用户态」：攻击者可以借助任何类型混淆、越界写漏洞，甚至开启多个 Worker 线程并发改写其中任意字节；
- 沙箱外内存（进程 C++ 堆、操作系统线程栈、`TrustedSpace` 可信对象空间、JIT 可执行指令页以及五大句柄表）视同受保护的「内核态」：一旦攻击者借沙箱内数据破坏了沙箱外任何一个字节，或者跳转到非预期原生指令地址，就构成一次正式的沙箱违例（Sandbox Violation） [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md)。

### 1.2 1 TiB 沙箱 + 前后各 36 GiB 保护页的几何计算

为什么 64 位桌面端需要保留整整 1,096 GiB 的虚拟地址空间（`1 TiB + 2 × 36 GiB`）？查看 `deps/v8/include/v8-internal.h:220-293` 与 `deps/v8/src/sandbox/sandbox.cc:210-268` 即可看到严密的数学推导 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.cc)：

```cpp
// deps/v8/include/v8-internal.h:234-292 (Node.js v26.15.1 / V8 14.6.202.34)
constexpr size_t kSandboxSizeLog2 = 40;  // 1 TB (Android 128 GB, iOS 16 GB)
constexpr size_t kSandboxSize = 1ULL << kSandboxSizeLog2;
constexpr uint64_t kSandboxedPointerShift = 64 - kSandboxSizeLog2;  // 24
constexpr size_t kSandboxGuardRegionSize = 32ULL * GB + 4ULL * GB; // 36 GB
constexpr size_t kMaxSafeBufferSizeForSandbox = 32ULL * GB - 1;
constexpr size_t kBoundedSizeShift = 29; // 1ULL << (64 - 29) == 32 GB
```

这里有两层相扣的硬件与算术巧思：

1. 零分支约束 `SandboxedPointer`：存放在沙箱内的 `ArrayBuffer` 后端指针并不是完整 64 位原生地址，而是「相对 `sandbox_base` 的 40 位偏移量再左移 24 位」（`kSandboxedPointerShift = 24`） [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。每次读取时，CPU 仅执行一条逻辑右移 24 位加基址指令 `base + (raw >> 24)`——无论攻击者把沙箱里这 8 个字节篡改成 `0xFFFFFFFFFFFFFFFF` 还是任何魔数，右移 24 位后结果恒严格小于 $`2^{40}`$（1 TiB），物理上绝不可能指向沙箱范围之外 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。
2. 36 GiB 保护带兜住最坏索引算术：访问 `TypedArray` 时，JIT 生成的寻址表达式形如 `base + offset + index * element_size`。在最坏情况下，攻击者篡改一个 32 位无符号索引（上限 $`2^{32}`$）访问 64 位元素（8 B），最大跨度为 $`2^{32} \times 8\text{ B} = 32\text{ GiB}`$，再加上 4 GiB 压缩偏移，总溢出距离恰好是 36 GiB [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。同时，所有缓冲区字节长度经 `BoundedSize` 左移 29 位存放、使用时右移 29 位，硬封顶在 32 GiB - 1 B（`kMaxSafeBufferSizeForSandbox`）以内 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bounded-size.h)。因此，即便 `base` 紧贴沙箱最末端，任何篡改长度或索引引发的越界访问都会一头撞进前后各 36 GiB 的 `PROT_NONE` 保护页，立刻触发无害的段错误崩溃，而绝不会跨过去碰触沙箱外的相邻映射 [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.cc)。

顺带一提，虚拟地址空间保留并不消耗物理内存（在 Linux/macOS/Windows 64 位系统上未提交页不占 RSS）；而在虚拟地址位数受限的移动平台上，V8 自动将沙箱收窄为 Android 128 GiB（$`2^{37}`$）与 iOS 16 GiB（$`2^{34}`$），遇到早期 Windows 预留受限时则退化为最小 8 GiB 的部分保留模式（`kSandboxMinimumReservationSize = 8ULL * GB`） [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。

![1,096 GiB 虚拟地址空间布局：前后端 36 GiB 保护带与 1 TiB 沙箱](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-02.svg)

## 2. 五大沙箱外句柄表：移位免边界检查与 7 位 `TypeTag` 防伪造

### 2.1 一网打尽五张沙箱外表的容量与分工

仅有地址笼还不够：JavaScript 对象不可避免要引用宿主环境（如 DOM 节点、Node.js C++ 句柄）、内部可信元数据（如 `BytecodeArray`）以及可执行机器码。如果这些 64 位原生地址直接躺在沙箱内的 `JSObject` 里，攻击者只需覆写其中 8 字节就能任意跳转。

V8 14.6 将所有跨界引用拆装进五张位于沙箱外部的连续虚拟地址表（`include/v8-internal.h:304-868`、`common/globals.h:592-608`，完整核对见 `calc/11.py`） [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)：

| 沙箱外句柄表 | 桌面虚拟保留 | 单表项大小 | 左移位数 | 最大句柄数 | 核心防护对象 |
|---|---:|---:|---:|---:|---|
| `ExternalPointerTable`（EPT） | 512 MiB | 8 B | 6 | 67,108,864（64M） | 宿主 C++ 外部原生指针 [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h) |
| `CppHeapPointerTable` | 512 MiB | 8 B | 6 | 67,108,864（64M） | Oilpan（`CppHeap`）托管 C++ 对象 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/cppheap-pointer-table.h) |
| `TrustedPointerTable`（TPT） | 64 MiB | 8 B | 9 | 8,388,608（8M） | `TrustedSpace` 内的 `BytecodeArray` / `WasmTrustedInstanceData` [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/trusted-pointer-table.h) |
| `CodePointerTable`（CPT） | 128 MiB | 16 B | 9 | 8,388,608（8M） | `InstructionStream` 入口点（+0）与 `Code` 对象（+8） [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/code-pointer-table.h) |
| `JSDispatchTable`（JDT） | 256 MiB | 16 B | 8 | 16,777,216（16M） | `JSFunction` 入口点 + `parameter_count` 签名与分层切换 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/js-dispatch-table.h) |

这五张表共用同一套令人拍案叫绝的零分支越界设计：在沙箱内存储的 32 位句柄都提前左移了 `shift` 位（例如 EPT 左移 6 位、TPT/CPT 左移 9 位、JDT 左移 8 位）。运行时查表前先无符号右移 `shift` 位，结果必然满足 $`0 \le \text{idx} < 2^{32 - \text{shift}} = \text{kMaxCapacity}`$。既然整张表的虚拟地址空间在初始化时就已经按 `kMaxCapacity × entry_size` 全部预留好（五表合计仅 1,472 MiB ≈ 1.44 GiB 虚拟地址），任何篡改后的 32 位句柄都绝对不可能读穿表尾，从而彻底省去了热路径上的边界比较与条件跳转分支 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h)。

![V8 14.6 五大沙箱外句柄表：容量、表项布局与零越界检查移位编码](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-03.svg)

### 2.2 7 位 `TypeTag` 与 1 位 GC 标记：杜绝「移花接木」式跨类伪造

把原生指针挪进外部表后，攻击者马上会想到第二招：既然我能读写沙箱，那我把对象 A（比如一个 `Date` 或 `HTMLDivElement`）里的 32 位句柄，抄写并覆盖到对象 B（比如一个底层网络流句柄）里，岂不就能诱骗 C++ 代码拿错误类型去解引用外部对象，再次制造沙箱外类型混淆？

`ExternalPointerTable` 在 64 位表项的高位空闲位（现行 64 位 CPU 仅使用低 48 位虚拟地址）里嵌入了类型安全锁（`v8-internal.h:339-347`、`external-pointer-table.{h,cc}`） [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h) [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.cc)：

- 位 `0..47`：真实 48 位原生 C++ 对象地址；
- 位 `48`（`kExternalPointerMarkBit = 1ULL << 48`）：GC 存活标记位，配合外部表扫除（Sweep）与紧缩（Compaction），防止沙箱外槽位被提前复用引发 UAF；
- 位 `49..55`（`kExternalPointerTagMask = 0x00fe000000000000ULL`）：7 位类型标签（最多表达 128 种互不相容的外部指针类型）。

存入表项时将期望标签打进 `bits 49..55`；取出解包时按调用点期望的标签清零对应高位（同时清掉 MarkBit）。如果攻击者把「类型 A 的句柄」塞进了「类型 B 的字段」，解包后 `bits 49..55` 中必然残留非零比特，形成一个非规范（Non-canonical）64 位地址——CPU 只要尝试解引用就会瞬间触发硬件异常终止进程，全程不需要加一条慢速条件分支 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h)。

![ExternalPointerTable 64 位表项位排布：7 位类型标签阻断跨类伪造](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-04.svg)

## 3. `TrustedSpace`、`JSDispatchTable` 前向 CFI 与硬件 PKU 加固

### 3.1 为什么 `BytecodeArray` 与 `Code` 必须搬进 `TrustedSpace`

在沙箱推进中期，安全研究员接连发现：即使删光了原生 C++ 指针，只要 Ignition 解释器执行的 `BytecodeArray` 或 Wasm 的元数据仍留在沙箱堆内，攻击者就能直接在内存里改写字节码操作数（例如把寄存器下标改成超大的负数，让解释器直接读写原生 C++ 栈上的返回地址），照样一击破壁。

V8 14.6 对此的根治方案是开辟独立于 1 TiB 沙箱之外的托管堆分区 **`TRUSTED_SPACE`**（以及 `CODE_SPACE`），并规定所有可影响机器安全性的内部元数据——`BytecodeArray`、`InterpreterData`、`RegExpData`、运行时生成的 `Code` 对象（`kRuntimeGeneratedCodeObjectsLiveInTrustedSpace = true`，`v8-internal.h:871`）以及 `WasmTrustedInstanceData`——全部只在 `TRUSTED_SPACE` 分配，沙箱内对象只能借 `TrustedPointerTable`（TPT）或 `CodePointerTable`（CPT）句柄间接访问 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/trusted-pointer-table.h) [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/code-pointer-table.h)。为了防止联合字段把 TPT 与 CPT 句柄混用，CPT 句柄在最低位额外置入 `kCodePointerHandleMarker = 0x1` 以实现零歧义区分（`v8-internal.h:853`） [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。

### 3.2 `JSDispatchTable`（Leaptiering）：用一张表同时解决前向 CFI 与快速分层

传统的 `JSFunction` 直接持有代码指针，存在两处隐患：一是若攻击者用某种方式把期望 1 个参数的函数句柄替换成期望 10 个参数的函数代码，会瞬间打乱原生调用栈帧引发栈溢出（Signature Mismatch）；二是每当多个共享同一 `SharedFunctionInfo` 的闭包升级分层（如 Ignition → Maglev → TurboFan），旧入口需要额外检查分层状态。

翻看 `deps/v8/src/sandbox/js-dispatch-table.h:172-230`，V8 14.6 引入 **`JSDispatchTable`（JDT）** 一箭双雕 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/js-dispatch-table.h) [[2]](https://v8.dev/blog/control-flow-integrity)：

1. 沙箱内的 `JSFunction` 只保留一个 32 位 `JSDispatchHandle`；沙箱外每个 16 B 的 `JSDispatchEntry` 同时绑定该函数的机器码入口 `entrypoint`、`Code` 对象指针与精确的形参个数 `parameter_count`。
2. 任何函数调用都必须经 JDT 解析入口并核对参数个数，保证每一次间接调用都（a）只能落入合法的 JS 函数入口点，（b）严格匹配调用约定与栈帧参数数量，构成细粒度前向控制流完整性（Forward-edge CFI） [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/js-dispatch-table.h) [[2]](https://v8.dev/blog/control-flow-integrity)。
3. 更进一步，在支持 Intel MPK（Memory Protection Keys / PKEYs）的 CPU 上，JDT 所在内存页会被硬件写保护，使得即便进程其他模块存在任意内存写漏洞也无法篡改 JS 函数派发表；而同一函数组升级到 Maglev/TurboFan 时，只需原子更新这一个 JDT 表项，所有闭包立即可见，免去了热路径每次调用查分层标志的开销 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/js-dispatch-table.h)。

![JSDispatchTable 前向 CFI 调用路径与签名防错配机制](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-05.svg)

### 3.3 硬件 PKU 隔离与 `BytecodeVerifier` 纵深加固

在软件句柄表之上，V8 14.6 还通过 `deps/v8/src/sandbox/hardware-support.{h,cc}` 与 `bytecode-verifier.{h,cc}` 推进两道纵深防线 [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.h) [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.cc) [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.h) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.cc)：

- `SandboxHardwareSupport`（`hardware-support.h:183-192`）：在支持硬件内存保护键（Intel PKEYs）的 Linux/x64 平台上，利用线程级 `EnterSandboxedExecutionModeForCurrentThread()` / `ExitSandboxedExecutionModeForCurrentThread()` 切换 CPU `PKRU` 寄存器权限，使沙箱内执行态从硬件层面丧失对沙箱外可信区（如 JDT、TrustedSpace）的写权限，把软件假设转化为 CPU 硬件强制执行 [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.h) [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.cc)。
- `BytecodeVerifier`（`bytecode-verifier.cc`）：针对从磁盘 Code Cache 反序列化或外部传入的字节码，在将其发布进可信空间执行前逐指令验证寄存器索引合法性、跳转目标对齐与栈平衡，堵住伪造缓存文件直接绕过沙箱的后门 [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.h) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.cc)。

![沙箱硬件加固与纵深防线：软件表隔离、PKU 硬件权限域与字节码验证](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-06.svg)

## 4. 可测试的安全边界与 Node.js 构建的工程现实

### 4.1 `--sandbox-testing` 与 Memory Corruption API：主动放开「手铐」做红队回归

传统安全防御的一大痛点是「很难在找到新 0-day 前验证防线有没有漏水」。V8 Sandbox 专门内建了一套面向模糊测试与安全研究的破壁自检模式（`deps/v8/src/sandbox/README.md:30-86`） [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md)：

- 构建时开启 `v8_enable_memory_corruption_api = true`，运行时传入 `--sandbox-testing` 或 `--sandbox-fuzzing`；
- V8 会直接向 JS 全局暴露一个 `Sandbox` 对象（提供 `Sandbox.MemoryView` 与 `Sandbox.getAddressOf(obj)`），人为赋予测试脚本「沙箱内任意读写」的超能力，同时挂载 Linux 沙箱崩溃过滤器；
- 如果破坏沙箱内对象后触发的是沙箱内部访问违例或安全 `SBXCHECK` 退出，过滤器判为无害（`--sandbox-testing` 甚至以退出码 0 放行）；但只要出现哪怕一次试图读写沙箱地址空间之外的越界行为，过滤器立刻拉响警报上报为真正的 Sandbox Violation [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md)。

### 4.2 Node.js `v26.15.1` 为什么默认 `v8_enable_sandbox = 0`

核对 Node.js `v26.15.1` 仓库根目录的 `common.gypi`（第 96、130、558 行）可以看到明确配置：`'v8_enable_sandbox%': 0` [[20]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)。这并非遗忘，而是两项架构权衡的直接结果：

1. V8 Sandbox 硬依赖指针压缩（`V8_COMPRESS_POINTERS`），而指针压缩会把单个堆笼限制在 4 GiB 以内；大量 Node.js 后端构建工具（如巨型打包器、SSR 集群、数据聚合服务）经常需要单进程配置 8–32 GiB 的 `--max-old-space-size`，因此官方标准二进制发行版继续默认关闭指针压缩与 V8 Sandbox [[20]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)。
2. Node.js 服务端模型本身允许调用 `fs`、`child_process`、原生 N-API 插件与 `process.binding`，进程内安全隔离并非 Node.js 核心威胁模型（多租户不受信代码在服务端应交由操作系统进程、容器 `seccomp` 或 microVM 隔离）。

## 5. 典型故障与公开事故：从 Wasm 裸指针破壁到并发 TOCTOU 攻防

### 5.1 【公开事故】Google Chrome / V8（`CVE-2023-2033`，2023–2024）：在野零日借早期 `WasmIndirectFunctionTable` 裸指针逃逸沙箱

2023 年 4 月 14 日，Google Chrome 发布紧急安全更新修复了由威胁分析小组（TAG）捕获的在野零日类型混淆漏洞 `CVE-2023-2033` [[21]](https://chromereleases.googleblog.com/2023/04/stable-channel-update-for-desktop_14.html) [[22]](https://nvd.nist.gov/vuln/detail/CVE-2023-2033)；安全团队 Theori 随后公开剖析了同类漏洞如何突破当时尚未完工的 V8 Sandbox [[23]](https://blog.theori.io/research/v8-sandbox-escape-via-wasm/)。

- 根因与逃逸路径：漏洞本身提供的是 V8 堆内的类型混淆与任意读写原语；但在 2023 年的 V8 版本中，WebAssembly 的 `WasmIndirectFunctionTable` 等关键结构仍直接驻留在沙箱地址空间之内，且表项中存放着指向可执行机器码的 64 位原生跳板指针 [[23]](https://blog.theori.io/research/v8-sandbox-escape-via-wasm/)。攻击者在取得沙箱内读写后，只需定位 Wasm 间接函数表并篡改其中的裸指针或 RWX Wasm 跳转目标，就能瞬间跨出沙箱边界实现原生代码执行。
- 架构演进：这起在野实战直接加速了 V8 团队将 `WasmTrustedInstanceData`、`WasmCodePointerTable` 及全部代码入口迁入 `TRUSTED_SPACE` 与外部表体系的进程，彻底铲除了沙箱内残留的 Wasm 裸代码指针 [[1]](https://v8.dev/blog/sandbox) [[23]](https://blog.theori.io/research/v8-sandbox-escape-via-wasm/)。

### 5.2 【公开事故】V8 Sandbox 正式纳入 Chrome VRP（V8 官方里程碑复盘，2024-04）

2024 年 4 月，V8 团队发布官方博客《The V8 Sandbox》，宣布自 Chrome 123 起 V8 Sandbox 从实验特性毕业，正式纳入 Google Chrome 漏洞悬赏计划（VRP）接受全球安全研究员针对「沙箱内任意读写 → 沙箱外内存破坏」边界的专项悬赏冲击 [[1]](https://v8.dev/blog/sandbox)。

- 实测性能与工程价值：V8 团队在 Speedometer 与 JetStream 两套代表性基准套件上披露，全量启用 1 TiB 沙箱、移位编码与外部指针表解引用后的综合性能开销仅为约 1% 或更低（因为绝大多数 `SandboxedPointer` 与句柄解析只需极廉价的移位加基址指令，而非条件分支） [[1]](https://v8.dev/blog/sandbox)。
- 长期安全效应：过去发现一个 V8 漏洞即可直通渲染进程 RCE；纳入 VRP 独立设防后，攻击者被迫串接「JIT 堆破坏漏洞 + 独立 V8 Sandbox 逃逸漏洞」两道关卡，大幅拉高了实战利用链的研发成本与脆弱性 [[1]](https://v8.dev/blog/sandbox)。

### 5.3 【公开事故】Google Chrome / V8（`CVE-2025-8880`，2025-08）：并发竞态直击沙箱 In-Sandbox TOCTOU 威胁面

随着静态裸指针被基本清空，2025 年起 V8 Sandbox 的主战场全面转向「并发线程竞态（In-Sandbox TOCTOU）」——2025 年 8 月 12 日 Chrome 稳定版修复的高危漏洞 `CVE-2025-8880`（`Race in V8`，由安全研究员 Seunghyun Lee `@0x10n` 于 2025-07-23 报告）便是代表案例，同类威胁模型讨论亦贯穿 `CVE-2025-4609` 等报告 [[24]](https://chromereleases.googleblog.com/2025/08/stable-channel-update-for-desktop_12.html) [[25]](https://nvd.nist.gov/vuln/detail/CVE-2025-8880) [[26]](https://nvd.nist.gov/vuln/detail/CVE-2025-4609)。

- 根因模式：按照 V8 Sandbox 威胁模型，攻击者可以一边在主线程触发 C++ 内建函数，一边在另一个 Worker 线程里以死循环并发疯狂覆写沙箱内共享对象的长度、标志或偏移字段。如果 C++ 运行时在第一次读取该字段校验通过（Time-of-Check）后，使用前（Time-of-Use）又第二次从沙箱堆内存重新读取了该字段，就可能读到已被并发篡改的非法值，进而越界写入沙箱外缓冲区 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md) [[25]](https://nvd.nist.gov/vuln/detail/CVE-2025-8880)。
- 工程铁律：所有跨越沙箱边界读取字段的 C++ 代码，必须先把沙箱内字段一次性原子读入本地栈/寄存器变量，仅针对这份沙箱外私有副本做校验（`SBXCHECK`）与后续内存操作，绝不允许二次回读不可信沙箱内存。

![CVE-2023-2033 逃逸链与 CVE-2025-8880 并发 TOCTOU 破壁模型](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-07.svg)

### 5.4 【示意】多租户边缘运行时：开启 V8 Sandbox 的查表与内存成本算例

以下为对照 V8 官方 ≤1% 实测结论与源码表布局构造的可复算示意算例（完整计算见 `calc/11.py`）：

假设某基于 V8 14.6 构建的多租户边缘 FaaS 节点开启 `v8_enable_sandbox = 1`，单核每秒执行 1,000,000 次跨边界句柄解析（涵盖 `ExternalPointerTable` 宿主对象解引用与 `JSDispatchTable` 函数派发），常驻 200,000 个活跃句柄（10 万 EPT × 8 B + 5 万 TPT × 8 B + 5 万 JDT × 16 B）：

- 物理内存开销：五张表虽然预留了 1,472 MiB（1.44 GiB）连续虚拟地址空间以换取零分支越界保护，但实际提交的活跃物理内存仅：

$$
M_{\text{live}} = 100{,}000 \times 8\text{ B} + 50{,}000 \times 8\text{ B} + 50{,}000 \times 16\text{ B} = 2{,}000{,}000\text{ B} \approx 1.91\text{ MiB}
$$

- CPU 查表开销：热表项常驻 L1D/L2 缓存，单次移位加查表多出约 1.5 ns 延迟；100 万次/s 仅折合 1.50 ms/s，即单核 0.15% CPU（叠加 `SandboxedPointer` 移位与少量边界检查后，整体落在 V8 官方实测的 ≤1% 区间内） [[1]](https://v8.dev/blog/sandbox)。

![【示意】多租户边缘运行时：开启 V8 Sandbox 的表解引用与内存成本](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-08.svg)

## 6. 安全架构与排障 Runbook

在服务端评估多租户隔离、开发 V8 嵌入式宿主/原生扩展或排查沙箱违例崩溃时，按以下 12 项逐一落地核查：

![服务端运行不可信 JS 或排查沙箱违例崩溃时的架构决策树](assets/11-v8-sandbox-pointer-tables-memory-safety/fig-09.svg)

- [ ] 先核查当前 Node.js 发行版是否关闭了 V8 Sandbox：通过 `node -p "process.config.variables.v8_enable_sandbox"` 确认（标准 Node.js `v26.15.1` 返回 `0`），杜绝将标准 Node.js 进程误判为具备进程内 V8 沙箱 [[20]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)。
- [ ] 执行不可信第三方 JS 必须采用操作系统级强隔离：在 Node.js 服务端运行插件、用户表达式或低代码脚本时，绝不可仅靠 `vm.runInNewContext` 或同进程 `worker_threads` 当安全边界，必须套用独立 OS 进程 + `seccomp`/容器或 Firecracker/microVM。
- [ ] 浏览器、Electron 与自编译多租户边缘运行时务必保持 `v8_enable_sandbox = true`：不要为了节省虚拟地址空间在 64 位桌面或边缘沙箱构建中随意关闭 V8 Sandbox；纯软件成本仅 ≤1%，换来的是阻断绝大多数单洞 RCE 的防线 [[1]](https://v8.dev/blog/sandbox)。
- [ ] 为容器与 Linux 宿主检查虚拟地址空间限额（`ulimit -v` / `RLIMIT_AS`）：开启 V8 Sandbox 的进程（如 Chromium、Electron 或自定义沙箱构建）会一次性 `mmap` 保留约 1,096 GiB 虚拟地址（不占物理 RAM）；若容器或监控脚本错误设置了低 `RLIMIT_AS` 或按 `VSZ` 告警，会直接导致启动崩溃或误报，应改按 `RSS` / cgroup `memory.current` 监控 [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.cc)。
- [ ] 自研 V8 嵌入式宿主绝不在沙箱内 JS 对象直接保存裸 C++ 指针：所有绑定到 `JSObject` 内部槽的原生 C++ 资源必须通过带独立 `ExternalPointerTag` 的 `ExternalPointerTable` 或 `CppHeapPointerTable` 句柄封装，并严格区分每类宿主对象的标签 [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h) [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/cppheap-pointer-table.h)。
- [ ] 审查跨边界 C++ 代码杜绝 Double-Fetch（TOCTOU）漏洞：凡是从沙箱内 `JSObject`/`TypedArray` 读取长度、索引或标志位的 C++ 扩展代码，必须先拷贝到本地局部变量后再做范围检查与内存访问，防止并发 Worker 线程在校验后篡改 [[25]](https://nvd.nist.gov/vuln/detail/CVE-2025-8880)。
- [ ] 在自定义 V8 宿主 CI 中接入 `--sandbox-testing` 回归测试：使用 `v8_enable_memory_corruption_api = true` 构建测试版本，针对新增的自定义绑定与内置函数构造内存破坏用例，在发布前捕获沙箱外越界写入 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md)。
- [ ] 核查 32 GiB `BoundedSize` 与 `ArrayBuffer` 最大分配契约：在开启沙箱的运行时里，单块 `ArrayBuffer` 受 `kMaxSafeBufferSizeForSandbox`（32 GiB - 1 B）与前后 36 GiB 保护带双重约束，设计大二进制数据处理流水线时应采用分片流式处理而非单片超大缓冲区 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h) [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bounded-size.h)。
- [ ] 在支持 Intel MPK 的 Linux 服务器上评估硬件 PKU 沙箱保护：对运行自编译多租户 V8 引擎的边缘集群，确认内核版本与信号派发支持 `SandboxHardwareSupport::KernelSupportsSignalDeliveryInSandbox()`，开启硬件级 PKEY 写保护强化 `JSDispatchTable` CFI [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.h)。
- [ ] 切勿在生产环境开启 `--sandbox-testing` 或编译进 `v8_enable_memory_corruption_api`：该 API 等价于主动向任何脚本赠送沙箱内任意读写权限，仅限受控测试与 Fuzzing 环境使用 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md)。
- [ ] 对反序列化 V8 Code Cache / 启动快照来源做完整性签名校验：即使 V8 14.6 引入了 `BytecodeVerifier` 对齐校验，仍应确保磁盘缓存目录权限受控、不被不可信用户篡改，构成双层防线 [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.cc)。
- [ ] 监控 Electron / Chromium / Node.js 安全公告并建立 72 小时紧急修补通道：历史在野漏洞（`CVE-2023-2033`、`CVE-2025-8880` 等）在披露后往往数日内出现公开利用链，保持小版本跟进是阻断单洞与组合逃逸的最直接防线 [[21]](https://chromereleases.googleblog.com/2023/04/stable-channel-update-for-desktop_14.html) [[24]](https://chromereleases.googleblog.com/2025/08/stable-channel-update-for-desktop_12.html)。

## 延伸阅读

- [JS-01｜Tagged Pointer、Smi 与指针压缩：4 GiB 笼与 Node.js 默认配置](./01-tagged-pointers-smi-pointer-compression.md)：回顾 4 GiB 指针压缩笼如何嵌套在 1 TiB V8 沙箱起始位置，以及 Node.js `v26.15.1` 的多笼实验标志。
- [JS-09｜TurboFan 到 Turboshaft：从 Sea-of-Nodes 转向 CFG IR、逃逸分析与范围推导](./09-turbofan-turboshaft-sea-of-nodes-cfg.md)：回头对照 `CVE-2021-21224` 与 `CVE-2025-2135` 这类 JIT 类型混淆如何作为沙箱的第一环触发面。
- [JS-19｜Isolates、Contexts、`worker_threads`、`SharedArrayBuffer` 与多租户边界](./19-isolates-contexts-worker-threads-sab.md)：深入拆解为什么 `vm.runInNewContext` 不是安全沙箱，以及多租户边缘运行时如何将 `IsolateGroup` 与 OS 沙箱配合部署。
- [JS-21｜WebAssembly 双层编译（Liftoff + Turboshaft）、Trap Handler 10 GiB 保护页与 WasmGC](./21-wasm-liftoff-turbofan-memory-sandboxing.md)：对比 Wasm 线性内存 10 GiB 硬件保护页与本文 36 GiB 沙箱保护带的异曲同工。

## 参考文献

[1] V8 Team. The V8 Sandbox (2024) [https://v8.dev/blog/sandbox](https://v8.dev/blog/sandbox)

[2] V8 Team. Control-flow Integrity in V8 (2023) [https://v8.dev/blog/control-flow-integrity](https://v8.dev/blog/control-flow-integrity)

[3] Node.js / V8 Contributors. deps/v8/src/sandbox/README.md (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/README.md)

[4] Node.js / V8 Contributors. deps/v8/src/sandbox/GLOSSARY.md (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/GLOSSARY.md](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/GLOSSARY.md)

[5] Node.js / V8 Contributors. deps/v8/include/v8-internal.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)

[6] Node.js / V8 Contributors. deps/v8/src/sandbox/sandbox.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.h)

[7] Node.js / V8 Contributors. deps/v8/src/sandbox/sandbox.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/sandbox.cc)

[8] Node.js / V8 Contributors. deps/v8/src/sandbox/external-pointer-table.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.h)

[9] Node.js / V8 Contributors. deps/v8/src/sandbox/external-pointer-table.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/external-pointer-table.cc)

[10] Node.js / V8 Contributors. deps/v8/src/sandbox/trusted-pointer-table.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/trusted-pointer-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/trusted-pointer-table.h)

[11] Node.js / V8 Contributors. deps/v8/src/sandbox/code-pointer-table.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/code-pointer-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/code-pointer-table.h)

[12] Node.js / V8 Contributors. deps/v8/src/sandbox/js-dispatch-table.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/js-dispatch-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/js-dispatch-table.h)

[13] Node.js / V8 Contributors. deps/v8/src/sandbox/cppheap-pointer-table.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/cppheap-pointer-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/cppheap-pointer-table.h)

[14] Node.js / V8 Contributors. deps/v8/src/sandbox/hardware-support.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.h)

[15] Node.js / V8 Contributors. deps/v8/src/sandbox/hardware-support.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/hardware-support.cc)

[16] Node.js / V8 Contributors. deps/v8/src/sandbox/bytecode-verifier.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.h)

[17] Node.js / V8 Contributors. deps/v8/src/sandbox/bytecode-verifier.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bytecode-verifier.cc)

[18] Node.js / V8 Contributors. deps/v8/src/sandbox/bounded-size.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bounded-size.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/sandbox/bounded-size.h)

[19] Node.js / V8 Contributors. deps/v8/src/common/globals.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)

[20] Node.js Contributors. common.gypi (Node.js v26.15.1, v8_enable_sandbox=0 default) (2026) [https://github.com/nodejs/node/blob/v26.15.1/common.gypi](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)

[21] Google Chrome Releases. Stable Channel Update for Desktop (CVE-2023-2033) (2023) [https://chromereleases.googleblog.com/2023/04/stable-channel-update-for-desktop_14.html](https://chromereleases.googleblog.com/2023/04/stable-channel-update-for-desktop_14.html)

[22] NIST NVD. CVE-2023-2033 Detail (V8 Type Confusion) (2023) [https://nvd.nist.gov/vuln/detail/CVE-2023-2033](https://nvd.nist.gov/vuln/detail/CVE-2023-2033)

[23] Theori Research. Analysis of a V8 Sandbox Escape via WebAssembly (2024) [https://blog.theori.io/research/v8-sandbox-escape-via-wasm/](https://blog.theori.io/research/v8-sandbox-escape-via-wasm/)

[24] Google Chrome Releases. Stable Channel Update for Desktop (CVE-2025-8880) (2025) [https://chromereleases.googleblog.com/2025/08/stable-channel-update-for-desktop_12.html](https://chromereleases.googleblog.com/2025/08/stable-channel-update-for-desktop_12.html)

[25] NIST NVD. CVE-2025-8880 Detail (Race in V8) (2025) [https://nvd.nist.gov/vuln/detail/CVE-2025-8880](https://nvd.nist.gov/vuln/detail/CVE-2025-8880)

[26] NIST NVD. CVE-2025-4609 Detail (V8 Sandbox Threat Model) (2025) [https://nvd.nist.gov/vuln/detail/CVE-2025-4609](https://nvd.nist.gov/vuln/detail/CVE-2025-4609)

---

上一篇：[JS-10｜四级 JIT 编译器、去优化与沙箱｜推测性优化与 Deoptimization（Eager/Lazy）、OSR 与逆优化风暴治理](./10-deoptimization-osr-bailouts-speculation.md) · [目录](./README.md) · 下一篇：[JS-12｜Orinoco 并发垃圾回收与堆治理｜V8 堆空间分区、Scavenger 半空间拷贝与 MinorMS 并发年轻代回收](./12-v8-heap-spaces-scavenger-minorms.md)
