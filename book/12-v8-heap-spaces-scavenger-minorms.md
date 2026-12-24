# JS-12｜Orinoco 并发垃圾回收与堆治理｜V8 堆分区布局、新生代 Scavenger（Cheney）与 MinorMS 并发标记清除

> **一句话**：V8 14.6 将托管堆划分为 13 个职责分明的 `AllocationSpace`（每常规页 256 KiB、超 128 KiB 直入大对象空间），年轻代默认仍采用多线程工作窃取的 Parallel Scavenger（桌面默认单半空间上限已升至 32 MiB，而非旧文档中的 16 MiB），同时提供了非移动、90% 触发并发标记、单分页 72 MiB 上限的下一代年轻代收集器 MinorMS（`--minor-ms`）。
>
> 🎯 **这篇解决什么问题**：建立对 V8 14.6 十三分区堆与 256 KiB 页模型的精确直觉；看懂 Cheney 半空间拷贝、`AgeMark` 两轮晋升、Parallel Scavenger 无锁 CAS 转发指针以及 `PretenuringHandler` 分配点预晋升如何协同吃掉 90%+ 短命垃圾；掌握小内存容器里半空间动态缩容引发「早晋升 → 老生代 Major GC 风暴」的根因（`nodejs/node#55487`）；并搞清 `--minor-ms` 何时值得开启、何时反而不如 Scavenger。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中分页阈值、容器半空间缩放公式与 200 MiB/s SSR 服务算例均可通过配套脚本 `calc/12.py` 复算。

## 导读 · 先给结论

绝大多数 Node.js 线上性能抖动里，年轻代垃圾回收（Minor GC）往往是隐藏在 P99 背后的第一推手：单次 Scavenge 看似只有 0.4–2 ms，可一旦半空间配置不当导致短命请求对象提前晋升到老生代，就会把原本廉价的年轻代清理演变成几十毫秒的 Major GC 停顿。核对 Node.js `v26.15.1` 内置 V8 14.6 源码，可以提炼出四条修正不少旧资料的关键结论：

- 堆分区已演进为 13 个 `AllocationSpace`，早期 `MAP_SPACE` 早已并入 `OLD_SPACE`：除 `RO_SPACE`、`NEW_SPACE`、`OLD_SPACE`、`CODE_SPACE` 与对应 `*_LO_SPACE` 外，V8 14.6 新增了面向多 Isolate 共享堆的 `SHARED_*` 与面向沙箱隔离的 4 个 `TRUSTED_*` 分区；标准平台单常规页为 256 KiB（`kPageSizeBits = 18`），凡超过 128 KiB（`kMaxRegularHeapObjectSize`）的对象一律跳过常规页进入大对象空间且永不移动 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/base/build_config.h) [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/large-spaces.h)。
- Scavenger 默认上限已提至 32 MiB，但小容器会按堆上限动态缩容：在 `deps/v8/src/heap/heap.cc:4916-4963` 中，`kScavengerDefaultMaxCapacity = 32 * MB`、`DefaultMinSemiSpaceSize() = 512 * KB`、`HeapSizeToSemiSpaceRatio() = 32`；也就是说大内存机器上默认半空间可达 32 MiB（双半空间 64 MiB），而在 512 MiB–2 GiB 容器中会自动按比例缩小到 1–8 MiB，稍不留意就会诱发严重的早晋升（Premature Promotion） [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc) [[22]](https://github.com/nodejs/node/issues/55487)。
- Parallel Scavenger 用无锁 CAS 转发指针和局部 LAB 实现多核零锁疏散：回收时各辅助线程各自申请私有 To-Space LAB（Local Allocation Buffer），遇到并发争抢同一 From-Space 对象时，对对象头 `Map` 槽执行原子 CAS 安装转发地址，胜出者保留副本、落败者原地回退私有 LAB 指针并复用胜出地址，全程无全局锁 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.cc)。
- MinorMS（`--minor-ms`）用「原地并发标记清除 + 整页零拷贝晋升」换取大年轻代与 CSS 兼容：在 `flag-definitions.h:3585` 中 `minor_ms` 默认为 `false`；开启后年轻代从双半空间切换为单分页 `PagedNewSpace`（默认上限 72 MiB、比例 1/4，省掉 50% 空置拷贝半区），容量达 90% 时启动后台并发标记，存活率 ≥50% 或页龄 ≥4 的 256 KiB 页直接整页挂进 `OLD_SPACE` [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.h) [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc) [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。

![V8 年轻代回收三代演进：单核 Scavenger 到并行拷贝与 MinorMS](assets/12-v8-heap-spaces-scavenger-minorms/fig-01.svg)

| 章节 | 核心机制 | 关键源码路径（Node.js `v26.15.1`） |
|---|---|---|
| 1. 十三分区托管堆与 256 KiB 页模型 | 13 个 `AllocationSpace`、256 KiB `NormalPage`、128 KiB 大对象门槛 | `common/globals.h`、`base/build_config.h`、`heap/{spaces.h,normal-page.h,large-spaces.h}` |
| 2. Cheney 半空间与 Parallel Scavenger | `SemiSpaceNewSpace`、`AgeMark` 两轮晋升、LAB、CAS 转发指针与工作窃取 | `heap/{new-spaces.{h,cc},scavenger.{h,cc}}` |
| 3. 预晋升反馈与 MinorMS 并发标清 | `PretenuringHandler` `AllocationMemento`、`PagedNewSpace`、90% 并发标与整页晋升 | `heap/{pretenuring-handler.{h,cc},minor-mark-sweep.{h,cc}}` |
| 4. 容器半空间自适应缩容与早晋升机制 | `DefaultMaxSemiSpaceSize`、`HeapSizeToSemiSpaceRatio` 与 3x 半空间上限公式 | `heap/heap.cc`、`flags/flag-definitions.h` |
| 5. 公开事故与 200 MiB/s SSR 算例 | `nodejs/node#55487`（ztec K8s）、`nodejs/node#42511`、Orinoco 复盘与三方案算例 | GitHub / ztec / v8.dev / `calc/12.py` |
| 6. 年轻代排障与调优 Runbook | 12 条面向容器半空间、早晋升、`--minor-ms` 灰度与大对象治理的实操清单 | `flags/flag-definitions.h` |

## 1. V8 14.6 十三分区托管堆与 256 KiB 页模型

### 1.1 13 个 `AllocationSpace` 的职责边界

许多老教材仍把 V8 堆背诵为「New / Old / Map / Code / Large Object」五区。打开 Node.js `v26.15.1` 的 `deps/v8/src/common/globals.h` 核对 `enum AllocationSpace`，现代 V8 已经演进为 13 个明确分区的空间体系 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/spaces.h)：

- 只读与年轻代（3 个）：`RO_SPACE`（只读、永不移动、跨 Isolate 共享内置 `Map` 与根对象）、`NEW_SPACE`（常规年轻代对象，运行时按 `--minor-ms` 实例化为 `SemiSpaceNewSpace` 或 `PagedNewSpace` [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.h) [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)）以及 `NEW_LO_SPACE`（超过 128 KiB 的年轻大对象，避免在半空间之间拷贝巨块内存）。
- 老生代与可执行代码区（4 个）：`OLD_SPACE`（晋升后的普通对象，包含早期独立的 `MAP_SPACE`）、`CODE_SPACE`（带可执行权限的机器码页）、`LO_SPACE`（老生代大对象）与 `CODE_LO_SPACE`（巨型函数或 Wasm 模块的大代码对象） [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/paged-spaces.h)。
- 多 Isolate 共享堆（2 个）：`SHARED_SPACE` 与 `SHARED_LO_SPACE`，允许同进程多个 Worker 线程共享不可变字符串与共享结构体，避免每线程重复拷贝一份数据。
- 沙箱外可信区（4 个）：`TRUSTED_SPACE`、`TRUSTED_LO_SPACE`、`SHARED_TRUSTED_SPACE` 与 `SHARED_TRUSTED_LO_SPACE`——当开启 V8 Sandbox 时，它们整体驻留在 1 TiB 沙箱之外，隔离 `BytecodeArray` 与 `WasmTrustedInstanceData` 等核心元数据（见 JS-11） [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)。

![V8 14.6 十三分区托管堆全景：常规空间、大对象与沙箱外可信区](assets/12-v8-heap-spaces-scavenger-minorms/fig-02.svg)

### 1.2 256 KiB 对齐页与 128 KiB 大对象分界线

在 `deps/v8/src/base/build_config.h:80-83` 与 `deps/v8/src/heap/normal-page.h:18-35` 中，标准 x64/arm64 平台的常规内存页 `NormalPage::kPageSize` 严格对齐到 $`2^{18} = 262{,}144\text{ B} = 256\text{ KiB}`$ [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/base/build_config.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/normal-page.h)。按 256 KiB 幂次对齐的最大红利在于：对任意堆指针做一次低 18 位清零（`addr & ~(256 KiB - 1)`），O(1) 单条位运算就能定位所属页头元数据（空间标签、标记位图、Remembered Set 入口与 `AgeMark` 标志） [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/memory-chunk-layout.h)。

常规对象最大尺寸被硬性限制在半页，即 `kMaxRegularHeapObjectSize = 1 << (18 - 1) = 131,072 B = 128 KiB`（`common/globals.h:711`） [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)。任何体积大于 128 KiB 的长字符串、大数组或大 `TypedArray` 包装对象都会直接进入 `NEW_LO_SPACE` 或 `LO_SPACE`，独占独立映射页且生命周期内永不搬迁 [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/large-spaces.h)。

## 2. Cheney 半空间拷贝与 Parallel Scavenger 并行疏散

### 2.1 弱分代假说、线性分配与 `AgeMark` 两轮晋升

年轻代回收的核心物理学前提是弱分代假说（Generational Hypothesis）：在真实 JS/Node.js 负载中，绝大多数临时对象（请求上下文、JSON 中间字段、短拼接串、闭包参数）都在诞生后极短时间内失去引用变成垃圾 [[1]](https://v8.dev/blog/trash-talk) [[3]](https://v8.dev/blog/free-garbage-collection)。

默认 `SemiSpaceNewSpace`（`deps/v8/src/heap/new-spaces.{h,cc}`）把年轻代均分为两片大小相等的半空间：From-Space（活跃分配区）与 To-Space（空闲承接区） [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.h) [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.cc)：

- 正常分配走最快的线性指针碰撞（Bump-Pointer）：比较 `top + size <= limit` 后直接 `top += size`，几条机器指令即可分配完毕，天然紧凑无碎片。
- 当 From-Space 填满触发 Scavenge 时，收集器只触碰活对象（根本不扫描死对象），采用 Cheney 广度优先拷贝算法把存活对象从 From-Space 搬进 To-Space 或晋升至 `OLD_SPACE`，随后直接互换两片半空间的角色并整片重置旧 From-Space。
- 晋升判定（Promotion）不给每个对象单独存年龄计数器，而是巧用一根全局水位线 `AgeMark`（`new-spaces.h:336, 416`）：每次 Scavenge 结束时把 `AgeMark` 设在当前新 From-Space 存活对象末尾；下一次 Scavenge 扫描时，只要一个存活对象的地址落在 `AgeMark` 之下（说明它已熬过至少一轮回收），或者此时 To-Space 占用比例已经超过 25%，就直接晋升到 `OLD_SPACE`；否则作为「首次幸存者」拷进 To-Space [[2]](https://v8.dev/blog/orinoco-parallel-scavenger) [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.h)。

![Scavenger 双半空间 Cheney 拷贝与 AgeMark 两轮晋升机制](assets/12-v8-heap-spaces-scavenger-minorms/fig-03.svg)

### 2.2 Parallel Scavenger：工作窃取与无锁 CAS 转发指针

单线程 Scavenger 在多核服务器上浪费了大量并行算力。Orinoco 引入的 Parallel Scavenger（`--parallel-scavenge`，默认开启，`scavenger.cc`）将疏散工作拆成可并行的根集分片、老生代指向新生代的 `OLD_TO_NEW` 记忆集（Remembered Set）页分片以及广度优先扫描工作列表，由主线程与后台 Worker 线程并行执行 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger) [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.h) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.cc)：

1. 私有 LAB 零争用分配：每个 Worker 线程从 To-Space 与 `OLD_SPACE` 批量领走小块局部内存（Local Allocation Buffer），拷贝对象时只在私有 LAB 上递增指针，避免多线程抢全局 `top`。
2. 无锁 CAS 解决并发重复拷贝：由于对象图存在汇聚引用，线程 #1 与线程 #2 可能同时沿不同父对象发现同一个 From-Space 存活对象 `O`。两条线程各自先在私有 LAB 里把 `O` 拷贝一份，然后对 `O` 头部第一个字段（原本存放 `Map` 指针）执行原子 Compare-And-Swap（CAS），尝试将之替换为带有低位转发标记的目标新地址。CAS 成功的线程胜出，把 `O` 推入本地扫描队列继续追踪子字段；CAS 失败的线程直接把私有 LAB 指针往回退一个对象大小（撤销多余拷贝），并采用头字段里胜出者留下的转发地址更新自身父引用 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.cc)。
3. 工作窃取均衡负载：先做完本地队列的线程会自动从其他仍在忙的线程窃取待扫描对象块，把多核利用拉满，大幅压低大年轻代下的 STW 疏散停顿 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger)。

![Orinoco Parallel Scavenger 并行疏散与 CAS 转发指针协议](assets/12-v8-heap-spaces-scavenger-minorms/fig-04.svg)

## 3. 预晋升反馈（Pretenuring）与 MinorMS 并发年轻代收集器

### 3.1 `PretenuringHandler`：把注定长命的分配点直接跳过年轻代

如果某行代码（比如向进程级 LRU 缓存构造节点）生成的对象 90% 都会熬过两轮 Scavenge 进入老生代，让它们先在年轻代被白白拷贝两次纯属浪费 CPU。V8 通过 `AllocationSite` 与 `PretenuringHandler`（`deps/v8/src/heap/pretenuring-handler.{h,cc}`，默认受 `--allocation-site-pretenuring` 开启）实现自适应预晋升 [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.h) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.cc)：

- 某些高频字面量/构造函数在年轻代分配对象时，会在对象尾部紧贴附着一个微小的 `AllocationMemento` 标记指向来源 `AllocationSite`；
- 每次 Scavenge 疏散该存活对象时，顺手检测尾部是否存在 `AllocationMemento` 并累加本地计数表，在 GC 收尾经 `MergeAllocationSitePretenuringFeedback` 与 `ProcessPretenuringFeedback` 汇总存活率 [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.h)；
- 一旦某个 `AllocationSite` 存活比例跨过阈值，V8 直接将其切换为 `OLD` 预晋升模式（并经 `DependentCode` 通知依赖该分配点的优化代码重编，见 JS-10），此后该处新建对象一步直达 `OLD_SPACE`，彻底省去两次年轻代拷贝 [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.cc)。

### 3.2 MinorMS（`--minor-ms`）：非移动并发标记清除与整页零拷贝晋升

尽管 Parallel Scavenger 在高死亡率短命场景下极快，但它有两个难以绕开的天花板：一是双半空间天生浪费 50% 物理内存，想把年轻代做到 64 MiB 就得吃掉 128 MiB RSS；二是 Cheney 算法强制搬迁所有幸存对象，与 V8 正在推进的保守栈扫描（Conservative Stack Scanning，无法安全改写原始 C++ 栈上的潜在指针）存在冲突。

为此，V8 打造了全新的年轻代收集器 MinorMS（Minor Mark-Sweep）（`deps/v8/src/heap/minor-mark-sweep.{h,cc}`、`new-spaces.h:572` `PagedNewSpace`） [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.h) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.h) [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc)。核对 `flag-definitions.h` 与 `heap.cc` 可见其完整工作流：

1. 单分页大年轻代：废除 To-Space 空转半区，所有 256 KiB 页组成 `PagedNewSpace`，100% 用于对象分配，默认容量上限一步拉到 72 MiB（`kMinorMsMaxCapacity = 72 * MB`，堆比 `1/4`） [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)。
2. 90% 触发后台并发标记：默认开启 `--concurrent-minor-ms-marking`，当年轻代已用容量达到 `minor_ms_concurrent_marking_trigger = 90`（90%）时，后台标记线程便趁 JS 主线程仍在运行时并发标记存活对象（配合写屏障），将真正的 STW 停顿压缩为极短的栈根扫描与收尾标记 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc) [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
3. 零拷贝整页晋升与按需并发清扫：收尾结束后，对于单页存活字节占比超过 `minor_ms_page_promotion_threshold = 50`（%）且剩余 LAB 低于 `minor_ms_page_promotion_max_lab_threshold = 30`（%）、或页龄达到 `minor_ms_max_page_age = 4` 的整块 256 KiB 页，直接改指针整页挂入 `OLD_SPACE`（零字节拷贝）；其余低存活页留在年轻代，交由后台线程按需清扫（Sweeping）重建空闲链表 `FreeList` 供下一轮分配 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc) [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。

![MinorMS（--minor-ms）分页年轻代生命周期：并发标记与整页晋升](assets/12-v8-heap-spaces-scavenger-minorms/fig-05.svg)

在 Node.js `v26.15.1` 中，MinorMS 仍保持默认关闭（`DEFINE_BOOL(minor_ms, false, ...)`） [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)——因为对于极短命小对象占比 >95% 的常见请求负载，Scavenger 纯线性分配与零碎片紧致布局依然略胜一筹；但在中寿命对象偏多、或开启 `--cppgc-young-generation` / 需要更大年轻代且严控 RSS 与 STW 尾延迟的服务中，`--minor-ms` 是非常值得灰度对比的利器。

![Scavenger 对比 MinorMS：空间利用率、停顿模型与适用负载对照](assets/12-v8-heap-spaces-scavenger-minorms/fig-06.svg)

## 4. 小容器里的隐形杀手：半空间自适应缩容与早晋升

理解 `deps/v8/src/heap/heap.cc:4916-5015` 里的默认容量推导，是避免 Kubernetes 容器里莫名出现 P99 飙升的必修课 [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)：

```cpp
// deps/v8/src/heap/heap.cc:4916-4963 (Node.js v26.15.1 / V8 14.6.202.34)
size_t Heap::DefaultMaxSemiSpaceSize(uint64_t physical_memory) {
  if (v8_flags.minor_ms) {
    static constexpr size_t kMinorMsMaxCapacity = 72 * MB;
    return RoundUp(kMinorMsMaxCapacity, NormalPage::kPageSize);
  }
  static constexpr size_t kScavengerDefaultMaxCapacity = 32 * MB;
  ...
}
size_t Heap::HeapSizeToSemiSpaceRatio(uint64_t physical_memory) {
  if (v8_flags.minor_ms) return 4;
  return 32; // DefaultMaxSemiSpaceSize() = 32MB
}
```

这段逻辑意味着：V8 会根据探测到的容器 cgroup 内存上限（或 `--max-old-space-size`）按 `HeapSizeToSemiSpaceRatio` 动态缩放年轻代半空间上限 [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)。当服务部署在 512 MiB–2 GiB 的典型微服务 Pod 里时，如果没有显式指定 `--max-semi-space-size`，半空间可能被自动压窄到 1–8 MiB。

一旦半空间过小，哪怕每个 HTTP 请求只在 100 ms 内分配 1 MiB 短命对象，高并发下整个 From-Space 仅需 10 ms 就会被填满——结果正在等待数据库返回、尚未结束的在途请求对象连续熬过两次 Scavenge，全部被误判为「长命对象」提前晋升进 `OLD_SPACE`（Premature Promotion）。随后老生代被大量几百毫秒后就彻底死亡的短命垃圾迅速填满，触发昂贵的 Major GC（Mark-Sweep-Compact），把原本几百微秒的回收放大成数十毫秒的全局尾延迟尖峰。

## 5. 典型故障与公开事故：容器半空间缩容、默认上限争论与并行演进

### 5.1 【公开事故】Node.js Core & Kubernetes 升级踩坑（`nodejs/node#55487` / ztec 复盘，2024）：Node 20+ 动态缩容半空间引发意外堆与延迟回归

2024 年 10 月，社区向 Node.js 官方提交了 `nodejs/node#55487`（`--max-semi-space-size doc is wrong after Node 18`），并关联了 ztec 团队在 Kubernetes 上升级 Node.js 20 遭遇意外堆行为变化的生产复盘 [[22]](https://github.com/nodejs/node/issues/55487) [[23]](https://blog.ztec.fr/en/2024/post/node.js-20-upgrade-journey-though-unexpected-heap-issues-with-kubernetes/)。

- 可复现证据：在限制 `-m 2g` 且配置 `--max-old-space-size=1536` 的完全相同 Docker 容器中读取 `v8.getHeapStatistics().heap_size_limit` [[22]](https://github.com/nodejs/node/issues/55487)：
  - Node.js 18 返回 1,584 MiB（`1584 - 1536 = 48 MiB = 3 × 16 MiB`，即单半空间固定 16 MiB）；
  - Node.js 20（V8 11.3+）在未传 `--max-semi-space-size` 时仅返回 1,560 MiB（`1560 - 1536 = 24 MiB = 3 × 8 MiB`，单半空间被悄悄腰斩至 8 MiB；更小的 512 MiB 容器甚至会缩至 1–2 MiB）。
- 修复方案：在容器启动参数 `NODE_OPTIONS` 中显式指定 `--max-semi-space-size=16`（或按压测设 32/64）后，`heap_size_limit` 立刻恢复 1,584 MiB，早晋升与 P99 抖动随即消除 [[22]](https://github.com/nodejs/node/issues/55487) [[23]](https://blog.ztec.fr/en/2024/post/node.js-20-upgrade-journey-though-unexpected-heap-issues-with-kubernetes/)。

![nodejs/node#55487 复盘：小容器半空间动态缩水引发早晋升链条](assets/12-v8-heap-spaces-scavenger-minorms/fig-07.svg)

### 5.2 【公开事故】Node.js Core 默认半空间吞吐权衡评估（`nodejs/node#42511`，2022）

2022 年 3 月，社区在 `nodejs/node#42511`（`Increase default 'max_semi_space_size' value to reduce GC overhead in V8`）中针对高频对象分配型 JavaScript 工具链进行了系统实测与上游讨论 [[24]](https://github.com/nodejs/node/issues/42511)。

- 实测现象：运行 V8 官方 `web-tooling-benchmark`（涵盖 Babel、TypeScript、Acorn、PostCSS 等真实 AST 密集分配负载）时，仅仅将 `--max-semi-space-size` 调整为 `128`，整体吞吐量便直接跃升约 18% [[24]](https://github.com/nodejs/node/issues/42511)。
- 架构权衡：讨论同时揭示了为什么 Node.js 不能无脑把全局默认半空间调至 128 MiB——双半空间会令每个空载或微型 CLI/Serverless 进程额外锁住数百 MiB 物理内存；上游 V8 后续选择折中推进，在 V8 14.6 中将桌面/大内存默认上限稳步抬升至 32 MiB（`heap.cc:4923`），并辅以容器比例缩容机制，把 64/128 MiB 留给高分配型后端显式调优 [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc) [[24]](https://github.com/nodejs/node/issues/42511)。

### 5.3 【公开事故】Orinoco 并行 Mark-Evacuate 路线试错与 Parallel Scavenger 胜出（V8 官方工程复盘，2018）

在 V8 官方复盘《Orinoco: young generation garbage collection》中，V8 团队坦诚披露了年轻代并行化改造中的一次关键架构试错 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger)。

- 试错根因：V8 最初曾尝试用三阶段锁步的「Parallel Mark-Evacuate」替代经典 Cheney Scavenger，寄望借精确存活率信息避免拷贝高存活页。然而真实网页与应用测试显示，大多数真实年轻代绝大部分对象都是死对象；三阶段同步屏障（标记 → 计算撤离 → 更新指针）的固定协调开销反而拖慢了真实负载，只在人工合成基准里占优 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger)。
- 最终收敛：V8 放弃了同步 Mark-Evacuate，转向单遍工作窃取 + CAS 转发指针的 Parallel Scavenger 作为默认引擎 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger) [[1]](https://v8.dev/blog/trash-talk)；而当年「按页存活率零拷贝整页晋升」的思想，则在五年后演化成彻底并发化的 MinorMS（`--minor-ms`），与 Scavenger 形成清晰互补 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc)。

### 5.4 【示意】200 MiB/s 高分配 SSR 服务：2 MiB、32 MiB 半空间与 MinorMS 算例对比

以下为按 V8 14.6 年轻代模型构造的可复算示意算例，数字为算例（完整公式见 `calc/12.py`）：

假设某 Node.js SSR API 单实例每秒分配 200 MiB 短命对象（JSON 序列化、React/Vue VNode、中间件上下文），平均请求耗时 120 ms，96% 的对象在 150 ms 内随请求结束死亡，拷贝有效带宽按 4 GiB/s 加 0.30 ms 固定根扫描开销计：

- 缩容 2 MiB 半空间（小容器误配）：每 10.0 ms 即填满触发一次 Scavenge（100.00 次/s）；因大量 120 ms 在途请求尚未完成，瞬时存活率高达 22%（0.44 MiB），单次停顿 0.41 ms，单核 Minor GC CPU 占 4.07%，更致命的是每秒把约 22.0 MiB/s 临时对象提前挤进老生代触发 Major GC。
- 默认 32 MiB 半空间（V8 14.6 大内存默认）：填满周期拉长至 160.0 ms（仅 6.25 次/s），此时 96% 的请求早已结束，存活率骤降至 4%（1.28 MiB），单次停顿 0.61 ms，单核 GC CPU 仅 0.38%（下降超 10 倍），老生代早晋升流量压降至 4.0 MiB/s（降低 5.5 倍）。
- MinorMS 72 MiB 分页空间（`--minor-ms`）：回收周期延展至 360.0 ms（2.78 次/s），在 64.8 MiB（90%）即启动后台并发标记，无需 2 倍双半空间预留，主线程 STW 收尾约 0.65 ms（仅占单核 0.18% CPU），高存活页直接 256 KiB 整页零拷贝晋升。

![【示意】200 MiB/s 高分配 SSR 服务：2 MiB、32 MiB 半空间与 MinorMS 对比](assets/12-v8-heap-spaces-scavenger-minorms/fig-08.svg)

## 6. 年轻代排障与调优 Runbook

在容器化部署 Node.js 服务或排查高频 Scavenge / 早晋升引发的 P99 毛刺时，可按以下 12 项逐一落实：

![线上 Node.js 服务年轻代 GC 频繁或早晋升时的排障决策树](assets/12-v8-heap-spaces-scavenger-minorms/fig-09.svg)

- [ ] 启动后第一时间核实容器内真实年轻代容量：调用 `v8.getHeapSpaceStatistics()` 查看 `new_space` 的 `space_size`，确认未在 512 MiB–2 GiB Pod 里被动态缩容至 1–8 MiB [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc) [[22]](https://github.com/nodejs/node/issues/55487)。
- [ ] 用 `node:perf_hooks` `PerformanceObserver` 采集线上 Minor GC 频次与耗时：订阅 `entryTypes: ['gc']` 区分 `NODE_PERFORMANCE_GC_MINOR`（Scavenge/MinorMS）与 `NODE_PERFORMANCE_GC_MAJOR`，将其与 HTTP P99 延迟曲线叠图对照。
- [ ] 预发环境开启 `--trace-gc --trace-gc-nvp` 量化年轻代存活率与早晋升量：重点观察每次 `Scavenge` 前后 `new_space` 减少量与 `old_space` 增量；若单次 Scavenge 后 `old_space` 频繁攀升，基本坐实早晋升。
- [ ] 按「1–2 个平均请求周期的短命分配量」显式设置 `--max-semi-space-size`：高分配 API/SSR 容器建议从 `32` 或 `64` 起步做压测（例如 `NODE_OPTIONS="--max-semi-space-size=64"`），确保请求级对象在被晋升前已随响应结束死亡 [[22]](https://github.com/nodejs/node/issues/55487) [[24]](https://github.com/nodejs/node/issues/42511)。
- [ ] 核算双半空间物理内存开销，严防容器 OOMKill：Scavenger 实际消耗约 `2–3 × max_semi_space_size` 的额外内存（From + To + 缓冲）；切忌在 512 MiB 容器中盲配 `--max-semi-space-size=128` 导致直接触顶 cgroup 限额。
- [ ] 治理跨 `await` 长耗时挂起的临时对象引用：若请求入口解析完巨型 JSON 后，跨三次远程 RPC 一直持有整棵未裁剪对象树，即便把半空间调到 64 MiB 也会反复被拷贝甚至晋升；应在第一个 `await` 前只提取必要字段并释放原始载荷。
- [ ] 用 `--trace-pretenuring` 观察高频分配点是否异常预晋升：若日志显示本应短命的工厂函数被 `PretenuringHandler` 切为老生代分配，排查是否误将部分实例塞进了全局数组或未设上限的 `Map` [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.h) [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 监控 `new_lo_space` 与 `lo_space` 拦截超过 128 KiB 的大对象分配：由于 `kMaxRegularHeapObjectSize = 128 KiB` [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)，高频拼接超大字符串或一次性 `JSON.stringify` 数百 KiB 响应会绕过常规半空间直接推高大对象区并提前诱发 Major GC，优先改为流式分块输出。
- [ ] 对中寿命、大年轻代、对 STW 敏感的服务做 `--minor-ms` A/B 压测：重点对比 P99 延迟、总 CPU 占比（含并发标记线程）与常驻 RSS，结合 `--minor-ms-trace-fragmentation` 检查页内碎片是否可控 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc) [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 确保容器 CPU 配额留出后台并行 GC 线程余量：Parallel Scavenger 与 MinorMS 并发标记依赖 V8 线程池；若 Kubernetes Pod 的 `cpu.limits` 被死锁在 `0.5`–`1.0` 核，多线程竞争反而加剧 CFS 节流，需结合实际核数评估并行收益 [[2]](https://v8.dev/blog/orinoco-parallel-scavenger)。
- [ ] 切勿在生产服务端误加 `--optimize-for-size`：查阅 `flag-definitions.h:1845` 可见该标志会强制把 `max_semi_space_size` 压到 1 MiB，极易令高吞吐服务立刻陷入高频 Scavenge 与早晋升风暴 [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 将年轻代容量与 GC 指标写入 Node.js 大版本升级检查表：Node 18 → 20 → 22 → 26 的 V8 堆启发式策略持续演进，升级前务必在同规格容器镜像里对比 `v8.getHeapStatistics()` 与压测 GC 分布后再放量 [[22]](https://github.com/nodejs/node/issues/55487)。

## 延伸阅读

- [JS-11｜V8 Sandbox 内存安全隔离：外部指针表、CodePointerTable 与 JIT 漏洞防御](./11-v8-sandbox-pointer-tables-memory-safety.md)：对照本文 13 分区中的 4 个 `TRUSTED_*` 空间如何驻留在 1 TiB 沙箱之外保护字节码与代码元数据。
- [JS-13｜Orinoco 并发三色标记、Remembered Set、老生代压缩与容器 OOM 治理](./13-major-gc-orinoco-concurrent-marking-compaction.md)：接续追踪早晋升进入 `OLD_SPACE` 的对象如何经由并发三色标记、写屏障与疏散压缩完成 Major GC，以及为何会撞上 `Ineffective mark-compacts near heap limit`。
- [JS-14｜Oilpan（CppHeap）跨 JS/C++ 统一回收与 Node.js 内存泄漏根因图谱](./14-oilpan-cppheap-external-memory-leaks.md)：理解 `--cppgc-young-generation` 为何强制联动 `--minor-ms`，以及宿主外部内存如何触发 GC 压力。
- [Java 源码长卷 · JVM-10 G1 GC 分区并发标记与混合回收](https://zyaochen.github.io/java-source-scroll/10-g1-gc-regions-concurrent-marking/)：横向对照 V8 256 KiB 页与 HotSpot G1 Region 的分区回收理念。

## 参考文献

[1] V8 Team. Trash talk: the Orinoco garbage collector (2019) [https://v8.dev/blog/trash-talk](https://v8.dev/blog/trash-talk)

[2] V8 Team. Orinoco: young generation garbage collection (2018) [https://v8.dev/blog/orinoco-parallel-scavenger](https://v8.dev/blog/orinoco-parallel-scavenger)

[3] V8 Team. Getting garbage collection for free (2015) [https://v8.dev/blog/free-garbage-collection](https://v8.dev/blog/free-garbage-collection)

[4] Node.js / V8 Contributors. deps/v8/src/common/globals.h (Node.js v26.15.1, AllocationSpace & kMaxRegularHeapObjectSize) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)

[5] Node.js / V8 Contributors. deps/v8/src/base/build_config.h (Node.js v26.15.1, kPageSizeBits=18) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/base/build_config.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/base/build_config.h)

[6] Node.js / V8 Contributors. deps/v8/src/heap/spaces.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/spaces.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/spaces.h)

[7] Node.js / V8 Contributors. deps/v8/src/heap/normal-page.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/normal-page.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/normal-page.h)

[8] Node.js / V8 Contributors. deps/v8/src/heap/memory-chunk-layout.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/memory-chunk-layout.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/memory-chunk-layout.h)

[9] Node.js / V8 Contributors. deps/v8/src/heap/new-spaces.h (Node.js v26.15.1, SemiSpaceNewSpace & PagedNewSpace) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.h)

[10] Node.js / V8 Contributors. deps/v8/src/heap/new-spaces.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/new-spaces.cc)

[11] Node.js / V8 Contributors. deps/v8/src/heap/scavenger.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.h)

[12] Node.js / V8 Contributors. deps/v8/src/heap/scavenger.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/scavenger.cc)

[13] Node.js / V8 Contributors. deps/v8/src/heap/paged-spaces.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/paged-spaces.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/paged-spaces.h)

[14] Node.js / V8 Contributors. deps/v8/src/heap/minor-mark-sweep.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.h)

[15] Node.js / V8 Contributors. deps/v8/src/heap/minor-mark-sweep.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/minor-mark-sweep.cc)

[16] Node.js / V8 Contributors. deps/v8/src/heap/pretenuring-handler.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.h)

[17] Node.js / V8 Contributors. deps/v8/src/heap/pretenuring-handler.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/pretenuring-handler.cc)

[18] Node.js / V8 Contributors. deps/v8/src/heap/large-spaces.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/large-spaces.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/large-spaces.h)

[19] Node.js / V8 Contributors. deps/v8/src/heap/heap.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.h)

[20] Node.js / V8 Contributors. deps/v8/src/heap/heap.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)

[21] Node.js / V8 Contributors. deps/v8/src/flags/flag-definitions.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)

[22] Node.js Core. --max-semi-space-size doc is wrong after Node 18 (nodejs/node#55487) (2024) [https://github.com/nodejs/node/issues/55487](https://github.com/nodejs/node/issues/55487)

[23] ztec Engineering. Node.js 20 upgrade journey through unexpected heap issues with Kubernetes (2024) [https://blog.ztec.fr/en/2024/post/node.js-20-upgrade-journey-though-unexpected-heap-issues-with-kubernetes/](https://blog.ztec.fr/en/2024/post/node.js-20-upgrade-journey-though-unexpected-heap-issues-with-kubernetes/)

[24] Node.js Core. Increase default max_semi_space_size value to reduce GC overhead (nodejs/node#42511) (2022) [https://github.com/nodejs/node/issues/42511](https://github.com/nodejs/node/issues/42511)

---

上一篇：[JS-11｜四级 JIT 编译器、去优化与沙箱｜V8 Sandbox 内存安全隔离：外部指针表、CodePointerTable 与 JIT 漏洞防御](./11-v8-sandbox-pointer-tables-memory-safety.md) · [目录](./README.md) · 下一篇：[JS-13｜Orinoco 并发垃圾回收与堆治理｜Orinoco 并发三色标记、Remembered Set、老生代压缩与容器 OOM 治理](./13-major-gc-orinoco-concurrent-marking-compaction.md)
