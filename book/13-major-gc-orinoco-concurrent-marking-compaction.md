# JS-13｜Orinoco 并发垃圾回收与堆治理｜老生代 Orinoco：并发三色标记、写屏障、增量整理与老生代 OOM 边界

> **一句话**：V8 14.6 老生代 Major GC 依托 Orinoco 全并发/并行引擎——最多 7 条后台线程执行并发三色标记（配合 Dijkstra 写屏障与松弛原子写将主线程标记耗时削减 60%–70%），结合 `OLD_TO_NEW`/`OLD_TO_OLD` 记忆集并行疏散碎片页与后台并发清扫；当老生代逼近上限 95% 且 Mutator 利用率跌破 40% 连续 4 次时主动熔断抛出 `Ineffective mark-compacts near heap limit`，而 Node.js `v26.15.1` 原生引入 `--max-old-space-size-percentage` 读取 cgroup 限额，从源头避免老生代与堆外内存共争导致 Linux OOMKiller 静默击杀。
>
> 🎯 **这篇解决什么问题**：吃透并发三色标记如何在 JS 线程持续改写指针的同时绝不漏标活对象；看清 `RememberedSet` 槽位表如何避免每次 GC 扫描数 GiB 完整老生代；拆解 `HeapController` 动态扩容因子（1.1x–4.0x、目标 97% MU）与「连续 4 次低效 Mark-Compact」熔断逻辑；掌握 Kubernetes 容器下 `--max-old-space-size-percentage`（Node.js v26 原生 cgroup 感知）如何设定安全水位，消除静默 Exit 137。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中动态扩容因子、4 GiB 容器 100% 对比 70% 水位与并发标记降幅算例均可通过配套脚本 `calc/13.py` 复算。

## 导读 · 先给结论

年轻代 Scavenger 之所以能保持亚毫秒至数毫秒的短停顿，是因为它只关心 32 MiB 级别的活跃半空间；一旦对象晋升进数百 MiB 乃至数十 GiB 的 `OLD_SPACE`，全堆扫描与碎片压缩就会直接威胁线上 P99 尾延迟与服务存活。核对 Node.js `v26.15.1` 内的 V8 14.6 与 Node.js 选项源码，四条最关键的硬核事实如下：

- 并发三色标记 + 写屏障把主线程标记耗时打下 60%–70%：V8 14.6 默认开启 `--incremental-marking` 与 `--concurrent-marking`（最多派发 `concurrent_marking_max_worker_num = 7` 条后台标记线程）；JS 主线程改写对象字段时改用 `atomic_relaxed_write` 并经过 `MarkingBarrier`（若黑对象指向白对象则原子将白对象染灰推回队列），同时对并发标记期间新分配的对象直接标黑（Black Allocation），V8 官方实测将主线程标记时间在移动端降低约 65%、桌面端降低约 70% [[1]](https://v8.dev/blog/concurrent-marking) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/concurrent-marking.cc) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- 并行疏散与并发清扫拆分收尾停顿：终标 STW 阶段仅筛选高碎片页作为 Evacuation Candidate 执行多线程并行拷贝，借每张 256 KiB 页头挂载的 `RememberedSet<OLD_TO_OLD>`（含普通槽与机器码 `RelocInfo` 类型槽）批量修正跨页引用；其余绝大多数低碎片页直接交给后台 `Sweeper` 并发按需清扫重建 `FreeList`，主线程立即可恢复服务 [[2]](https://v8.dev/blog/trash-talk) [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc) [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/sweeper.h)。
- `Ineffective mark-compacts near heap limit` 是刻意的四连熔断保护：在 `deps/v8/src/heap/heap.cc:3655-3691` 中，只要老生代占用达到上限的 95%（`ineffective_gc_size_threshold = 0.95`）且业务线程利用率（Mutator Utilization）跌破 40%（`ineffective_gc_mutator_utilization_threshold = 0.4`），连续触发 4 次（`kMaxConsecutiveIneffectiveMarkCompacts = 4`）且 `NearHeapLimitCallback` 未扩容，V8 即主动触发 `FatalProcessOutOfMemory`（可选配合 `--heap-snapshot-on-oom` 落盘现场），宁可清晰崩溃也绝不让进程永久陷入 100% CPU 的 GC 假死 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- Node.js `v26.15.1` 原生支持 cgroup 感知的 `--max-old-space-size-percentage`：查证 `src/node_options.cc:236-284`，Node.js 启动时调用 `uv_get_constrained_memory()` 读取容器 cgroup 内存上限（并过滤无硬限额时可能返回的 `UINT64_MAX`），按指定百分比折算出 `--max-old-space-size` [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc) [[19]](https://github.com/nodejs/node/issues/59227)。但切忌设为 100%——因堆外 `Buffer`/C++ 扩展与双半空间不在老生代计数内，设在 65%–75% 才能让 V8 OOM 早于 Linux OOMKiller（Exit 137）干净落盘退出 [[21]](https://github.com/nodejs/node/issues/24225)。

![V8 老生代 Major GC 三代演进：全停顿标清到 Orinoco 并发化与容器感知](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-01.svg)

| 章节 | 核心机制 | 关键源码路径（Node.js `v26.15.1`） |
|---|---|---|
| 1. 并发三色标记与写屏障不变式 | 白/灰/黑三色、7 线程并发标记、`MarkingBarrier` 与 Black Allocation | `heap/{concurrent-marking.{h,cc},incremental-marking.h,heap-write-barrier.h}` |
| 2. 记忆集、并行疏散与并发清扫 | `OLD_TO_NEW` / `OLD_TO_OLD` 槽位表、碎片页筛选与 `Sweeper` 异步清扫 | `heap/{mark-compact.{h,cc},remembered-set.h,sweeper.h}` |
| 3. `HeapController` 扩容与 4 次低效 GC 熔断 | 1.1x–4.0x 因子、97% MU、95% + <40% MU 连续 4 次触发 OOM | `heap/{heap-controller.{h,cc},heap.cc}`、`flags/flag-definitions.h` |
| 4. 容器 cgroup 感知与 `--max-old-space-size-percentage` | `uv_get_constrained_memory()`、`UINT64_MAX` 边界与堆外内存安全垫 | `src/{node_options.cc,node.cc,node_process_methods.cc,node_report.cc}` |
| 5. 公开事故与 4 GiB 容器水位算例 | Concurrent Marking 实测、cgroup `UINT64_MAX`、`#24225`/`#37150` 与 100% vs 70% 算例 | v8.dev / GitHub / Node.js CLI Docs / `calc/13.py` |
| 6. 老生代与容器 OOM 排障 Runbook | 12 条面向 Major GC 长停顿、V8 OOM、Exit 137 与 cgroup 水位治理清单 | `flags/flag-definitions.h`、`src/node_options.cc` |

## 1. 并发三色标记与写屏障：边跑业务边扫数 GiB 堆的正确性契约

### 1.1 三色抽象与「黑指白」漏标危机

任何追踪式垃圾回收器（Tracing GC）都需要回答一个问题：从全局根集合（调用栈、全局对象、`HandleScope`、活跃闭包）出发，哪些对象仍可达？如果把整个老生代冻住单线程深度遍历，一个 1.5 GiB 的活跃堆往往需要 100 ms 以上才能标完，这在高并发 API 网关或浏览器主线程上是不可接受的。

Orinoco（`deps/v8/src/heap/concurrent-marking.{h,cc}`、`incremental-marking.h`）以经典的 Dijkstra 三色抽象把标记拆解为可中断、可并发的原子推进过程 [[1]](https://v8.dev/blog/concurrent-marking) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/concurrent-marking.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/incremental-marking.h)：

- 白色（White，标记位图两比特 `00`）：尚未被 GC 发现的对象；标记终结后仍为白色者即判定为不可达垃圾。
- 灰色（Grey，标记位图 `10`）：已被发现存活、推入 `MarkingWorklist`，但其内部指针字段尚未扫描完毕。
- 黑色（Black，标记位图 `11`）：自身已存活且所有直接子引用均已扫描完毕，标记线程不会再回头重扫。

在主线程与多达 7 条后台标记线程并发执行期间，唯一可能引发致命漏标（把活对象误杀回收）的场景只有一条：主线程先向一个已经变黑的对象 `B` 写入指向白色对象 `W` 的新引用（`B.field = W`），随后又把原本指向 `W` 的唯一灰色路径断开。因为后台线程不会再重扫黑对象 `B`，`W` 会永远保持白色并惨遭错杀 [[1]](https://v8.dev/blog/concurrent-marking)。

### 1.2 Dijkstra 写屏障、松弛原子写与 Black Allocation

为彻底封死「黑指白」漏洞，V8 14.6 在 `deps/v8/src/heap/heap-write-barrier.h` 与 `concurrent-marking.cc` 中建立三道协同防线 [[1]](https://v8.dev/blog/concurrent-marking) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/concurrent-marking.cc) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-write-barrier.h)：

1. 按需开启的插入写屏障（`MarkingBarrier`）：平时稳态无并发标记时写屏障直接走极简快速跳过；一旦进入增量/并发标记窗口，主线程通过 `atomic_relaxed_write` 修改对象槽后即刻触发 `MarkingBarrier`——只要检测到被写入的值 `value` 仍是白色，立即执行原子 CAS 将其从白染灰并压入主线程本地标记队列，在 `MarkCompactCollector` 终标前经 `MarkingBarrier::PublishAll(heap_)` 统一汇入全局队列（`mark-compact.cc:2564, 2635`） [[1]](https://v8.dev/blog/concurrent-marking) [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)。
2. 并发数据竞争防护：由于主线程可能在后台线程读取对象布局的同时触发对象从 Fast Properties 转为字典模式或改变元素类型，主线程在结构性就地变更对象大小/布局前必须获取对象锁或走同步通道，而普通字段读写只需零锁的松弛原子操作 [[1]](https://v8.dev/blog/concurrent-marking)。
3. 新生页直接标黑（Black Allocation）：在并发标记活跃期间，老生代新分配的页直接整页标记为黑色（`ResetAndRelinkBlackAllocatedPage`，`mark-compact.cc:6108`），确保新诞生对象天然免遭错杀，代价仅是极少数在标记窗口内立刻死亡的新对象留待下一轮清理 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)。

![三色标记抽象与并发 Dijkstra 写屏障：阻断「黑指白」漏标漏洞](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-02.svg)

## 2. 记忆集、并行疏散压缩与并发清扫

### 2.1 Orinoco Major GC 四段式流水线

当后台并发标记线程把绝大部分对象图标记完毕、工作队列接近排空时，Orinoco 才短暂暂停 JS 主线程，走完完整 Major GC 的后三段收尾工作（`deps/v8/src/heap/mark-compact.{h,cc}`） [[2]](https://v8.dev/blog/trash-talk) [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.h) [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)：

1. 原子终标（Atomic Marking Pause）：扫描调用栈等易变根集、排空写屏障补录的残余灰色队列、处理 `WeakMap` 临时对象表（Ephemeron）与 `WeakRef`/`FinalizationRegistry` 弱引用，最后由 `MarkingBarrier::DeactivateAll` 关闭写屏障。
2. 碎片筛选与并行疏散（Parallel Evacuation / Compaction）：Mark-Compact 绝不会傻傻压缩整个老生代——`MarkCompactCollector` 只挑选碎片率极高（存活字节稀疏、空闲洞零散）的少数 256 KiB 页作为 Evacuation Candidate，派发多线程把这些页上的存活对象紧凑拷贝到目标页，同时按记忆集批量更新指向被搬迁对象的全部指针 [[2]](https://v8.dev/blog/trash-talk) [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)。
3. 后台并发清扫（Concurrent Sweeping）：对未被选作疏散目标的绝大多数普通页，收集器直接放行主线程恢复业务执行，交由后台 `Sweeper` 线程（`deps/v8/src/heap/sweeper.h`）并发遍历页内标记位图，把连续白色死内存串成按大小分桶的 `FreeList`；若主线程分配时恰巧碰上某页尚未清完，再由主线程就地按需帮扫一页即可 [[2]](https://v8.dev/blog/trash-talk) [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/sweeper.h)。

![Orinoco Major GC 完整周期：并发标记、短 STW 终标、并行疏散与并发清扫](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-03.svg)

### 2.2 `RememberedSet`：`OLD_TO_NEW` 与 `OLD_TO_OLD` 精准槽位表

搬迁一个对象最昂贵的步骤从来不是拷贝那几十个字节本身，而是「找出堆里所有指向它旧地址的指针并全部改成新地址」。如果每次压缩几张页就要重扫 4 GiB 老生代，压缩将慢到不可用。

V8 在 `deps/v8/src/heap/remembered-set.h` 与 `mark-compact.cc:5430-5669` 中以 256 KiB 页为粒度挂载了精细分桶的位图记忆集 `RememberedSet` [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc) [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/remembered-set.h)：

- `OLD_TO_NEW`（及并发期使用的 `OLD_TO_NEW_BACKGROUND`）：分代写屏障实时记录所有「老生代槽位指向年轻代对象」的精确字节偏移，让 Scavenger 无需触碰老生代其他 99% 区域；Full GC 清空年轻代后会直接 `ReleaseSlotSet(OLD_TO_NEW)` 释放整个位图 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)。
- `OLD_TO_OLD`（分为普通对象槽 `SlotSet` 与机器码内嵌指针 `TypedSlotSet`）：在并发标记阶段，凡是遇到跨页指向 Evacuation Candidate 候选页的引用，标记线程顺手将其精确槽偏移写入来源页的 `OLD_TO_OLD` 记忆集；待并行疏散完成、转发指针写就，更新阶段只需并行遍历各页的 `OLD_TO_OLD` 槽位表，就能 O(跨页引用数) 一步把全部旧指针刷成新地址，随后立即释放表内存 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc) [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/remembered-set.h)。

![Remembered Set 精确槽位表：OLD_TO_NEW 与 OLD_TO_OLD 页级分桶结构](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-04.svg)

## 3. `HeapController` 动态扩容与「连续 4 次低效 GC」熔断机制

### 3.1 `HeapController`：在 97% 业务利用率与内存占用之间找平衡

Major GC 什么时候该触发？触发太勤快会拖垮 CPU，触发太晚又会令 RSS 失控飙升。打开 `deps/v8/src/heap/heap-controller.{h,cc}`，V8 用一套基于实测分配速度（`mutator_speed`）与标记速度（`gc_speed`）的反馈控制器 `MemoryController` 动态计算下一轮老生代分配阈值 [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.h) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.cc)：

```cpp
// deps/v8/src/heap/heap-controller.h:19-24 (Node.js v26.15.1 / V8 14.6.202.34)
struct BaseControllerTrait {
  static constexpr double kMinGrowingFactor = 1.1;
  static constexpr double kMaxGrowingFactor = 4.0;
  static constexpr double kConservativeGrowingFactor = 1.3;
  static constexpr double kTargetMutatorUtilization = 0.97;
};
```

每次 Major GC 结束得到老生代真实存活大小 `live_bytes` 后，控制器按目标业务线程利用率 `kTargetMutatorUtilization = 0.97`（即希望 GC 总耗时控制在约 3% 左右）推算扩容因子 `factor`，并将其钳位在 `[1.1, 4.0]`（高内存压力保守模式下收敛至 `1.3`） [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.h)。按 `calc/13.py` 换算，对一个 512 MiB 存活堆，最小因子 1.1x 会把下轮 GC 线定在 563.2 MiB（仅留 51.2 MiB 缓冲），保守模式 1.3x 定在 665.6 MiB，而高吞吐充裕内存下最大 4.0x 可放宽至 2,048.0 MiB，显著拉长 Major GC 间隔。

### 3.2 `Ineffective mark-compacts near heap limit` 的精确源码条件

Node.js 开发者对报错 `FATAL ERROR: Ineffective mark-compacts near heap limit Allocation failed - JavaScript heap out of memory` 绝不陌生，但它并不是「最后一次 `malloc` 返回 `nullptr`」才抛出的。查阅 `deps/v8/src/heap/heap.cc:3655-3691` 与 `flag-definitions.h:2486-2495`，可以还原出精确到小数点后两位的触发公式 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)：

```cpp
// deps/v8/src/heap/heap.cc:3667-3690 (Node.js v26.15.1)
static constexpr int kMaxConsecutiveIneffectiveMarkCompacts = 4;
void Heap::CheckIneffectiveMarkCompact(size_t old_generation_size,
                                       size_t global_size,
                                       double mutator_utilization) {
  if (!v8_flags.detect_ineffective_gcs_near_heap_limit) return;
  if (!IsIneffectiveMarkCompact(old_generation_size, global_size,
                                mutator_utilization)) {
    consecutive_ineffective_mark_compacts_ = 0;
    return;
  }
  if (++consecutive_ineffective_mark_compacts_ ==
      kMaxConsecutiveIneffectiveMarkCompacts) {
    if (InvokeNearHeapLimitCallback()) { ... return; }
    if (v8_flags.heap_snapshot_on_oom) {
      heap_profiler()->WriteSnapshotToDiskAfterGC();
    }
    FatalProcessOutOfMemory("Ineffective mark-compacts near heap limit");
  }
}
```

一次 Major GC 同时满足以下两条即被记为「低效 GC」：

1. 老生代存活体积已占到 `max_old_generation_size` 的 95% 及以上（`ineffective_gc_size_threshold = 0.95`）；
2. 当前 Mutator 业务利用率跌破 40%（`ineffective_gc_mutator_utilization_threshold = 0.4`，意味着超过 60% 的墙钟时间都在白忙活做 GC） [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。

只要上述低效状态连续发生 4 次，且注册的 `NearHeapLimitCallback` 没有临时拔高堆限，V8 便在可选导出 `--heap-snapshot-on-oom` 快照后毅然自杀退出 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)。这一熔断设计非常务实：在堆满且几乎全是泄漏活对象时，进程已经丧失对外吞吐能力，主动崩溃才能让健康探针与容器编排器第一时间摘除故障实例并重启恢复。

![HeapController 动态扩容因子与 4 次低效 GC 熔断门限](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-05.svg)

## 4. 容器 cgroup 感知与 `--max-old-space-size-percentage`

在传统容器化运维里，每个微服务镜像的启动脚本都要手写 `--max-old-space-size=3072`；一旦运维在 Kubernetes YAML 里把 Pod 内存从 4 GiB 扩到 8 GiB 或缩到 2 GiB，硬编码参数立刻失配——扩了容用不上，缩了容立刻遭 Linux OOMKiller 静默发 `SIGKILL`（Exit Code 137）。

Node.js `v26.15.1` 已正式合入原生容器感知参数 `--max-old-space-size-percentage`（`src/node_options.cc:236-284`、`src/node.cc:790-795`、`src/node_process_methods.cc:253`） [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc) [[16]](https://github.com/nodejs/node/blob/v26.15.1/src/node.cc) [[17]](https://github.com/nodejs/node/blob/v26.15.1/src/node_process_methods.cc) [[23]](https://nodejs.org/api/cli.html)：

- 参数接受 `(0, 100]` 之间的浮点数，优先级高于旧的 `--max-old-space-size`；
- 底层先通过 libuv 调用 `uv_get_constrained_memory()` 读取容器 cgroup v1/v2 内存上限（`memory.max`）；源码第 269 行特意写下了 `(constrained_memory > 0 && constrained_memory != UINT64_MAX) ? constrained_memory : total_memory`，专门规避未设硬上限的 cgroup 返回 `UINT64_MAX` 的陷阱 [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc) [[19]](https://github.com/nodejs/node/issues/59227)；
- 取有效可用内存后乘以百分比折算出整数 MB 传给 V8（若启用指针压缩还会额外与 4 GiB 笼限取最小值） [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc)，并在 `process.report` 诊断报告中同步记录 `constrained_memory` 字段便于事后复盘 [[18]](https://github.com/nodejs/node/blob/v26.15.1/src/node_report.cc)。

需要牢记的一条红线是：V8 `OLD_SPACE` 绝不是容器 RSS 的全部。双半空间（32–128 MiB）、可执行 `CODE_SPACE`、V8 内部 C++ 结构、libuv 线程池栈、glibc 碎片以及不计入 V8 老生代的堆外 `Buffer` / `ArrayBuffer` / 原生插件内存，都在共享同一张容器 cgroup 内存限额。因此 `--max-old-space-size-percentage` 切忌设为 90%–100%，一般应压在 65%–75% 之间，确保发生异常泄漏时 V8 的 4 连低效 GC 熔断总能抢在 Linux OOMKiller 静默杀进程之前触发并留下诊断现场。

![容器内真实内存全景：为何 100% 老生代上限必然先遭 Linux OOMKiller 击杀](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-06.svg)

## 5. 典型故障与公开事故：并发标记减停顿、cgroup 边界与容器 OOM 错位

### 5.1 【公开事故】V8 并发标记攻克主线程长停顿（V8 官方实测复盘，2018）

2018 年 6 月，V8 团队在《Concurrent marking in V8》中公布了 Orinoco 老生代并发标记上线前后的跨平台真实基准复盘 [[1]](https://v8.dev/blog/concurrent-marking)。

- 根因与瓶颈：早年增量标记虽把一次 100+ ms 的老生代全停顿切成了多个小步片，但全部标记工作依然挤在 JS 主线程上执行，持续抢占动画帧预算与服务器事件循环时间片。
- 实测收益：上线基于松弛原子写 + Dijkstra 写屏障的多线程并发标记后，绝大部分老生代对象图遍历卸载至后台 Worker 线程；在真实基准框架下，单次 Major GC 落在主线程上的标记耗时在移动端下降约 65%、在桌面端下降约 70%（综合降低 60%–70%），直接补齐了 Orinoco 并发收集器的最后一块拼图 [[1]](https://v8.dev/blog/concurrent-marking) [[2]](https://v8.dev/blog/trash-talk)。

### 5.2 【公开事故】Node.js 容器 cgroup 感知陷阱与百分比治理演进（`nodejs/node#59227` / `#59639`，2025）

2025 年 7–8 月，围绕 Node.js 容器内存感知的边界缺陷与新特性落地，社区在 `nodejs/node#59227` 与 `#59639` 记录了关键细节 [[19]](https://github.com/nodejs/node/issues/59227) [[20]](https://github.com/nodejs/node/issues/59639)：

- 边界缺陷（`#59227`）：在挂载了 cgroup 控制器但未显式设置硬内存限额的 Linux 宿主机/容器环境里，libuv 的 `uv_get_constrained_memory()`（对应 `process.constrainedMemory()`）直接返回了 `UINT64_MAX`（`18446744073709552000`）而非文档预期的 `0`；若业务脚本或运维包装器直接拿它乘以 0.75 计算 `--max-old-space-size`，会瞬间产出荒谬的天文数字限额 [[19]](https://github.com/nodejs/node/issues/59227)。
- 工程收口：Node.js 官方在 `src/node_options.cc:269` 的 `--max-old-space-size-percentage` 实现里内置了 `(constrained_memory > 0 && constrained_memory != UINT64_MAX)` 安全判别，直接回退 `uv_get_total_memory()` [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc)，并在 CI（`#59639` 跟踪验证）中覆盖了多平台 50% vs 100% 比例约束测试 [[20]](https://github.com/nodejs/node/issues/59639)。需要留意的是，该百分比只在进程启动时计算一次，若 Kubernetes 启用了原地垂直扩容（In-Place Pod Vertical Scaling），当前版本不会自动刷新已启动 V8 Isolate 的老生代上限。

### 5.3 【公开事故】Node.js 容器堆外 `Buffer` 引发 OOMKill 与低效 Mark-Compact 崩溃（`nodejs/node#24225` / `#37150`，2018–2021）

Node.js 仓库的长期高频议题 `nodejs/node#24225` 与 `#37150` 勾勒出了生产环境中最常见的两类内存崩溃现场 [[21]](https://github.com/nodejs/node/issues/24225) [[22]](https://github.com/nodejs/node/issues/37150)：

- 场景一（`#24225`）：即使运维已将 `--max-old-space-size` 设置得低于容器 cgroup 内存限额，只要业务并发持有的堆外 `Buffer` / `ArrayBuffer` 外部内存快速叠加，总 RSS 依然会先一步撞穿 cgroup 限额，被 Linux 内核直接 `SIGKILL`（Exit 137），V8 连打印错误堆栈或执行 `NearHeapLimitCallback` 的机会都没有 [[21]](https://github.com/nodejs/node/issues/24225)。
- 场景二（`#37150`）：相反，当 JS 对象本身发生泄漏（或大型构建/打包任务活对象突破默认约 4 GiB 上限）时，日志会在 `Mark-sweep (reduce)` 阶段反复卡顿后，精准打印 `FATAL ERROR: Ineffective mark-compacts near heap limit Allocation failed - JavaScript heap out of memory` 退出 [[22]](https://github.com/nodejs/node/issues/37150)——这正是第 3.2 节中「95% 水位 + <40% MU 连续 4 次」熔断器被拉响的直接证据。

![经典 OOM 死亡螺旋：95% 高水位连续 4 次低效 Mark-Compact 崩溃链](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-07.svg)

### 5.4 【示意】4 GiB Kubernetes 容器：100% 对比 70% 老生代上限的生死算例

以下为按 Node.js `v26.15.1` 选项换算与 V8 95% 熔断阈值构造的可复算示意算例，数字为算例（完整计算见 `calc/13.py`）：

假设某服务运行在 4 GiB（4,096 MiB）限额的 Kubernetes Pod 中，稳定运行期的非老生代内存占用合计 1,094 MiB（含双 32 MiB 半空间 64 MiB、Code/Trusted/V8 内部元数据 180 MiB、堆外 `Buffer`/C++/glibc 碎片 500 MiB 及内核缓冲安全垫 350 MiB）：

- 危险配置（`--max-old-space-size-percentage=100`）：老生代上限被设为 4,096 MiB，V8 要等到老生代飙至 95% 即 3,891.2 MiB 才开始判定低效 GC；叠加 1,094 MiB 非老生代后总峰值需求达 4,985.2 MiB（超限 889.2 MiB）。结果远在 V8 感知内存吃紧前，Pod 就已被 Linux OOMKiller 静默发 `SIGKILL` 干掉，既无诊断报告也无堆快照。
- 稳健配置（`--max-old-space-size-percentage=70`）：老生代上限自动折算为 2,867 MiB，95% V8 低效熔断线落在 2,723.7 MiB；叠加 1,094 MiB 非老生代后峰值 RSS 为 3,817.7 MiB，仍对 4,096 MiB 容器天花板保有 +278.3 MiB 安全余量。一旦突发泄漏，V8 必然先于内核触发清晰可控的 OOM 退出（并可触发 `--report-on-fatalerror` 或 `--heap-snapshot-on-oom` 留存案发现场）。

![【示意】4 GiB Kubernetes 容器：100% 对比 70% 老生代上限的生死分界](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-08.svg)

## 6. 老生代与容器 OOM 排障 Runbook

遇到线上 Major GC 长停顿、V8 OOM 或 Kubernetes Pod 莫名 Exit 137 时，按以下 12 项清单逐条排查：

![线上遭遇 Major GC 长停顿、V8 OOM 或容器 Exit 137 时的排障决策树](assets/13-major-gc-orinoco-concurrent-marking-compaction/fig-09.svg)

- [ ] 先分清崩溃主谋是 V8 主动 OOM 还是 Linux OOMKiller（Exit 137）：查看容器退出码、`kubectl describe pod` 的 `OOMKilled` 原因与进程 stderr；有 `Ineffective mark-compacts` 走 V8 堆泄漏排查，静默 137 优先查老生代占比过高或堆外 `Buffer`/C++ 泄漏 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc) [[21]](https://github.com/nodejs/node/issues/24225)。
- [ ] 容器镜像统一用 Node.js v26 原生 `--max-old-space-size-percentage=65~75` 替代硬编码 MB：随 Pod 规格自动缩放，同时为双半空间、JIT 代码页与堆外 `Buffer` 预留 25%–35% 安全垫 [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc) [[23]](https://nodejs.org/api/cli.html)。
- [ ] 核查脚本自读 `process.constrainedMemory()` 是否误把 `UINT64_MAX` 当真实容量：在无硬内存限额的 cgroup 宿主上必须同时过滤 `0` 与 `UINT64_MAX`（`>= Number.MAX_SAFE_INTEGER`），回退 `os.totalmem()` [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc) [[19]](https://github.com/nodejs/node/issues/59227)。
- [ ] 开启 `--report-on-fatalerror` 留存崩溃诊断报告：比全堆快照轻量得多，可在 `Ineffective mark-compacts` 触发瞬间记录 `constrained_memory`、各堆空间占用、活跃 libuv 句柄与 JS 栈，几乎零额外内存负担 [[18]](https://github.com/nodejs/node/blob/v26.15.1/src/node_report.cc)。
- [ ] 谨慎在生产容器使用 `--heap-snapshot-on-oom`：虽然 `heap.cc:3686` 支持在 4 连低效 GC 熔断前自动落盘快照 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)，但生成全堆快照本身需要额外数百 MiB 临时内存与数秒磁盘写入，须确保容器预留了充足余量与可写挂载卷，否则会在落盘中途先撞 Exit 137。
- [ ] 监控 `process.memoryUsage()` 四项指标分离增长源：`heapUsed` 持续锯齿攀升指向 JS 对象泄漏；`heapTotal` 远大于 `heapUsed` 反映页碎片；`external` + `arrayBuffers` 上涨指向堆外缓冲或原生插件；`rss` 独自飙升多为 glibc 堆碎片或 C++ 扩展泄漏。
- [ ] 预发开启 `--trace-gc --trace-gc-nvp` 定位 Major GC 耗时大头：拆分观察 `mark`、`evacuate`、`update_pointers` 与 `sweep` 四项毫秒数；若 `mark` 占比反常偏高，核查是否被单核 CPU 配额或 `--single-threaded-gc` 禁用了并发标记线程 [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 确保容器 CPU limit 不扼杀并发标记线程：Orinoco 并发标记默认最多调度 7 条后台线程（`concurrent_marking_max_worker_num = 7`） [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)；若容器被强限 `<= 1` 核，后台线程与主线程互抢配额会令并发标记降级为近似主线程停顿。
- [ ] 绝不在生产误开 `--compact-on-every-full-gc` 或关闭 `--concurrent-marking`：强制每轮全堆压缩会把原本数毫秒的清扫放大成数十至数百毫秒的疏散停顿 [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 排查老生代内存泄漏坚持「三点快照差值法」：在预热完成（T0）、稳定跑量 10 分钟（T1）与再跑 10 分钟（T2）各采一次快照，重点查看「在 T0–T1 分配且到 T2 仍存活」的对象的 Retainer 保持链，切忌只盯着单次快照里的最大静态缓存看。
- [ ] 为进程内缓存、事件队列与指标桶全部设置硬上限（LRU / TTL）：V8 `HeapController` 只会在存活对象确实失去强引用后才能回收；凡是挂在模块级 `Map`/`Set` 的无界缓存都会稳步把堆推向 95% 四连低效熔断线 [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.h)。
- [ ] 留意 Kubernetes 原地垂直扩容（In-Place Resize）不会自动更新已运行进程的旧堆上限：Node.js `v26.15.1` 仅在进程启动时按 `--max-old-space-size-percentage` 算一次上限 [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc)，变更 Pod 内存规格后需通过滚动重启生效。

## 延伸阅读

- [JS-12｜V8 堆分区布局、新生代 Scavenger（Cheney）与 MinorMS 并发标记清除](./12-v8-heap-spaces-scavenger-minorms.md)：理解小容器半空间缩容引发的早晋升如何把短命垃圾源源不断灌入本文的老生代。
- [JS-14｜Oilpan（CppHeap）跨 JS/C++ 统一回收与 Node.js 内存泄漏根因图谱](./14-oilpan-cppheap-external-memory-leaks.md)：继续追踪未计入 `OLD_SPACE` 的 C++ 宿主对象与外部内存压力如何与 V8 Orinoco 联动，以及 Node.js 高发泄漏模式。
- [JS-22｜Heap Snapshot、Sampling Profiler、eBPF/perf 混合火焰图与生产排障闭环](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md)：掌握在不触发线上内存 OOM 的前提下，用 Sampling Heap Profiler 与 `process.report` 定位泄漏根因。
- [Java 源码长卷 · JVM-11 ZGC 染色指针与读屏障并发整理](https://zyaochen.github.io/java-source-scroll/11-zgc-colored-pointers-load-barriers/)：横向对照 V8 Orinoco（Dijkstra 写屏障 + 并行 STW 疏散）与 HotSpot ZGC（读屏障 + 全并发重定位）的工程取舍。

## 参考文献

[1] V8 Team. Concurrent marking in V8 (2018) [https://v8.dev/blog/concurrent-marking](https://v8.dev/blog/concurrent-marking)

[2] V8 Team. Trash talk: the Orinoco garbage collector (2019) [https://v8.dev/blog/trash-talk](https://v8.dev/blog/trash-talk)

[3] Node.js / V8 Contributors. deps/v8/src/heap/mark-compact.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.h)

[4] Node.js / V8 Contributors. deps/v8/src/heap/mark-compact.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)

[5] Node.js / V8 Contributors. deps/v8/src/heap/concurrent-marking.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/concurrent-marking.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/concurrent-marking.h)

[6] Node.js / V8 Contributors. deps/v8/src/heap/concurrent-marking.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/concurrent-marking.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/concurrent-marking.cc)

[7] Node.js / V8 Contributors. deps/v8/src/heap/incremental-marking.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/incremental-marking.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/incremental-marking.h)

[8] Node.js / V8 Contributors. deps/v8/src/heap/heap-write-barrier.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-write-barrier.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-write-barrier.h)

[9] Node.js / V8 Contributors. deps/v8/src/heap/remembered-set.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/remembered-set.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/remembered-set.h)

[10] Node.js / V8 Contributors. deps/v8/src/heap/sweeper.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/sweeper.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/sweeper.h)

[11] Node.js / V8 Contributors. deps/v8/src/heap/heap-controller.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.h)

[12] Node.js / V8 Contributors. deps/v8/src/heap/heap-controller.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.cc)

[13] Node.js / V8 Contributors. deps/v8/src/heap/heap.cc (Node.js v26.15.1, Ineffective mark-compacts) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap.cc)

[14] Node.js / V8 Contributors. deps/v8/src/flags/flag-definitions.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)

[15] Node.js Contributors. src/node_options.cc (Node.js v26.15.1, --max-old-space-size-percentage) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_options.cc)

[16] Node.js Contributors. src/node.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node.cc)

[17] Node.js Contributors. src/node_process_methods.cc (Node.js v26.15.1, uv_get_constrained_memory) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_process_methods.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_process_methods.cc)

[18] Node.js Contributors. src/node_report.cc (Node.js v26.15.1, constrained_memory diagnostics) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_report.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_report.cc)

[19] Node.js Core. process.constrainedMemory() UINT64_MAX boundary (nodejs/node#59227) (2025) [https://github.com/nodejs/node/issues/59227](https://github.com/nodejs/node/issues/59227)

[20] Node.js Core. test-max-old-space-size-percentage CI tracking (nodejs/node#59639) (2025) [https://github.com/nodejs/node/issues/59639](https://github.com/nodejs/node/issues/59639)

[21] Node.js Core. Container OOMKill & --max-heap-size vs Buffer external memory (nodejs/node#24225) (2018) [https://github.com/nodejs/node/issues/24225](https://github.com/nodejs/node/issues/24225)

[22] Node.js Core. Ineffective mark-compacts near heap limit report (nodejs/node#37150) (2021) [https://github.com/nodejs/node/issues/37150](https://github.com/nodejs/node/issues/37150)

[23] Node.js Documentation. CLI --max-old-space-size-percentage & process.constrainedMemory() (2026) [https://nodejs.org/api/cli.html](https://nodejs.org/api/cli.html)

---

上一篇：[JS-12｜Orinoco 并发垃圾回收与堆治理｜V8 堆分区布局、新生代 Scavenger（Cheney）与 MinorMS 并发标记清除](./12-v8-heap-spaces-scavenger-minorms.md) · [目录](./README.md) · 下一篇：[JS-14｜Orinoco 并发垃圾回收与堆治理｜Oilpan（CppHeap）跨 JS/C++ 统一回收与 Node.js 内存泄漏根因图谱](./14-oilpan-cppheap-external-memory-leaks.md)
