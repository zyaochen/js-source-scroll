# JS-14｜Orinoco 并发垃圾回收与堆治理｜Oilpan（CppHeap）跨 C++/JS 统一追踪、ExternalMemory 与闭包/定时泄漏治理

> **一句话**：单看 V8 托管堆只能看见 Node.js 内存冰山的一半——Node.js `v26.15.1`（V8 `14.6.202.34`）不仅将 V8 托管的 Oilpan（`CppHeap`，128 KiB 常规页、64 KiB 大对象门槛）与 `CppgcMixin` 拉入统一三色标记以终结 JS↔C++ 循环引用，还以 `v8::ExternalMemoryAccounter` 接替标为弃用的 `AdjustAmountOfExternalAllocatedMemory` 填补堆外缓冲盲区；而生产中最棘手的泄漏仍集中在 `EventEmitter`、`knownTimersById`、`AsyncLocalStorage` 与空闲页池滞留（`nodejs/node#66564`）。
>
> 🎯 **这篇解决什么问题**：理解为什么纯 JS 堆 GC 面对 C++ 宿主对象会陷入跨界循环引用与析构顺序陷阱，看清 Oilpan（`CppHeap`）如何用 `Member<T>` 与 `TracedReference` 把双侧引用图纳入单轮统一三色标记；掌握为何 31.25 KiB 的 JS 包装器就能暗藏 1,000 MiB 原生堆触发静默 OOMKill，以及 `ExternalMemoryAccounter` 的反馈闭环；系统梳理 Node.js 五大高频泄漏根因，并学会区分真内存泄漏与 V8 MemoryReducer 页池滞留。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中 Oilpan 分页几何、32,768 倍堆外盲区放大与 200 req/s 定时上下文泄漏模型均可通过配套脚本 `calc/14.py` 复算。

## 导读 · 先给结论

排查 Node.js 线上内存问题时，最令人抓狂的现场莫过于两种极端：一种是进程 RSS 已经逼近容器上限，抓出来的 V8 Heap Snapshot 里 `heapUsed` 却平静如水；另一种是 `heapUsed` 稳定爬升，但业务代码里明明没有任何全局数组。读透 V8 14.6 Oilpan 与 Node.js `v26.15.1` 的桥接源码后，可以抓住四条核心脉络：

- Oilpan（`CppHeap`）把 C++ 宿主对象纳入 V8 单次统一三色标记：传统上 JS 包装器与 C++ 原生对象分属两套回收体制（V8 GC vs 引用计数/手工弱回调），一旦形成 `JS -> C++ -> JS` 跨界环就会永久泄漏。V8 提供的独立 C++ 垃圾回收库 `cppgc`（Oilpan，每常规页 128 KiB、`kLargeObjectSizeThreshold = 64 KiB`）通过 `v8::CppHeap` 与 Orinoco 深度合并为 Unified Heap，Node.js `v26.15.1` 已在 `src/util.cc:712` 与 `src/cppgc_helpers.h:55` 引入 `CppgcMixin` 与 `v8::TracedReference`，令孤立的跨界引用环在同一轮 GC 中被双侧同步清空 [[1]](https://v8.dev/blog/high-performance-cpp-gc) [[2]](https://v8.dev/blog/oilpan-library) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/internal/api-constants.h) [[13]](https://github.com/nodejs/node/blob/v26.15.1/src/cppgc_helpers.h) [[16]](https://github.com/nodejs/node/blob/v26.15.1/src/util.cc)。
- `ExternalMemoryAccounter` 接替旧 API 守住堆外内存反馈闸门：原生扩展或 `zlib` 等底层流分配的大块 C++ 缓冲区（如 2 MiB）只对应堆上一个 64 B 的 JS 壳（体积放大 32,768 倍）。若不主动上报，V8 根本不会触发 Major GC。注意在 V8 14.6（`deps/v8/include/v8-isolate.h:1083`）中，经典的 `AdjustAmountOfExternalAllocatedMemory` 已被标为 `V8_DEPRECATE_SOON`，新代码应迁移至 RAII 语义更清晰、防漏减的 `v8::ExternalMemoryAccounter`（`Increase`/`Update`/`Decrease`） [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-external-memory-accounter.h) [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-isolate.h) [[17]](https://github.com/nodejs/node/blob/v26.15.1/src/node_zlib.cc)。
- 定时器原始值转换、悬空监听与 `AsyncLocalStorage` 构成业务泄漏重灾区：Node.js 24/26 已将 `AsyncLocalStorage` 底层重构至 V8 `AsyncContextFrame`（`lib/async_hooks.js:33, 197`）大幅降耗 [[19]](https://github.com/nodejs/node/blob/v26.15.1/lib/async_hooks.js)，但一旦在请求上下文内触发 `+setTimeout(...)` 泄漏 `knownTimersById`（`nodejs/node#53335`），或在共享 `TLSSocket`/长命 `EventEmitter` 上反复 `.on()` 未注销（`#49269`），整条请求上下文与闭包便会源源不断钉死在老生代 [[21]](https://github.com/nodejs/node/issues/53335) [[23]](https://github.com/nodejs/node/issues/49269)。
- 排查泄漏前必须先排除 V8 MemoryReducer 空闲页池滞留：2026 年 10 月在 Node.js `v24.21` 与 `v26.10`（正对应 V8 `14.6.202.34`）暴露的真实回归 `nodejs/node#66564` 证明，当纯 JS 负载下 `CppHeap` 分配采样为 0 时，`HasLowEmbedderAllocationRate()` 误判会令数百 MiB 的 256 KiB 空闲页滞留约 100 秒才归还操作系统 [[20]](https://github.com/nodejs/node/issues/66564)。

![跨 JS 与 C++ 内存管理三代演进：孤立引用计数到 Oilpan 统一堆追踪](assets/14-oilpan-cppheap-external-memory-leaks/fig-01.svg)

| 章节 | 核心机制 | 关键源码路径（Node.js `v26.15.1`） |
|---|---|---|
| 1. Oilpan（`CppHeap`）与 Unified Heap 架构 | 128 KiB 页 / 64 KiB 大对象、`Member<T>`、`TracedReference` 与 `CppgcMixin` | `deps/v8/include/cppgc/*`、`cppgc-js/cpp-heap.{h,cc}`、`src/cppgc_helpers.h` |
| 2. `ExternalMemoryAccounter` 堆外压力回路 | `Increase`/`Update`/`Decrease`、`GlobalMemory` 阈值与旧接口弃用迁移 | `include/v8-external-memory-accounter.h`、`heap/heap-controller.cc`、`src/node_zlib.cc` |
| 3. Node.js 生产内存泄漏五大根因图谱 | 无界缓存、`EventEmitter`、Timer + `AsyncContextFrame`、闭包共享与原生堆 | `lib/events.js`、`lib/async_hooks.js`、`src/base_object.h` |
| 4. 公开事故与量化放大模型 | `nodejs/node#66564`、`#53335`（Armin 复盘）、`#49269` 与 32,768x / 14.6 min 算例 | GitHub / lucumr.pocoo.org / v8.dev / `calc/14.py` |
| 5. 跨界内存与泄漏排障 Runbook | 12 条面向四项内存曲线分流、原生堆剖析、ALS 裁剪与 MemoryReducer 验证清单 | `src/cppgc_helpers.h`、`lib/events.js` |

## 1. Oilpan（`CppHeap`）与 Unified Heap：彻底解决跨 JS/C++ 循环引用

### 1.1 为什么传统的 `BaseObject` 弱引用桥接容易漏水

在引入 Oilpan 之前，Node.js 与浏览器把 C++ 底层资源（如网络 Socket、加密上下文、DOM 节点）暴露给 JavaScript 的主流方式是 `BaseObject`（`src/base_object.h`）配合 V8 的 `Persistent` 强/弱句柄 [[14]](https://github.com/nodejs/node/blob/v26.15.1/src/base_object.h)：

- JS 包装对象通过内部槽保存 C++ `BaseObject*` 指针；
- C++ 对象反过来又持有指向 JS 包装对象的 `v8::Global` / `Persistent` 句柄（例如等待底层事件回调时保活 JS 监听器）。

只要双方互相强引用，V8 GC 看到的是一条被 C++ `Persistent` 钉死的根节点，而 C++ 析构又在等 V8 GC 通知弱回调——两者僵持形成永不回收的跨界孤岛环。开发者只能极其脆弱地手工在「强句柄 ↔ 弱句柄」之间来回切换状态，稍有漏切换就会演变为内存泄漏，切换早了则会诱发 C++ 悬空指针（Use-After-Free）崩溃 [[1]](https://v8.dev/blog/high-performance-cpp-gc)。

### 1.2 Unified Heap 双向三色标记与 Node.js `CppgcMixin`

Oilpan（`deps/v8/include/cppgc/*` 与 `deps/v8/src/heap/cppgc-js/cpp-heap.{h,cc}`）原本是 Chromium Blink 引擎专用的 C++ 追踪式垃圾回收器，后来被抽离为通用 `cppgc` 库直接随 V8 交付，并与 Orinoco 深度融合为 Unified Heap（统一堆） [[1]](https://v8.dev/blog/high-performance-cpp-gc) [[2]](https://v8.dev/blog/oilpan-library) [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/heap.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc-js/cpp-heap.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc-js/cpp-heap.cc)。

在 Node.js `v26.15.1` 中，每个 `v8::Isolate` 在启动阶段都会挂载由 V8 托管或 Node.js 创建的 `v8::CppHeap`（`src/node.h:454-466`、`src/util.cc:712`） [[15]](https://github.com/nodejs/node/blob/v26.15.1/src/node.h) [[16]](https://github.com/nodejs/node/blob/v26.15.1/src/util.cc)，并通过 `src/cppgc_helpers.h:55-152` 定义统一的混入基类 `CppgcMixin` [[13]](https://github.com/nodejs/node/blob/v26.15.1/src/cppgc_helpers.h)：

```cpp
// src/cppgc_helpers.h:55-118 (Node.js v26.15.1)
class CppgcMixin : public cppgc::GarbageCollectedMixin, public MemoryRetainer {
  void Trace(cppgc::Visitor* visitor) const override {
    visitor->Trace(traced_reference_);
  }
  v8::TracedReference<v8::Object> traced_reference_;
};
```

这套双向通路把两块堆接成了一张无断点的引用图：

1. JS → C++：JS 包装对象通过 `v8::Object::Wrap` 经沙箱外 `CppHeapPointerTable` 指向 Oilpan 堆上的 `CppgcMixin` 实例；当 Orinoco 标记到该 JS 对象时，自动把 C++ 实例推入 Oilpan 并发标记队列。
2. C++ → C++ 与 C++ → JS：Oilpan 线程调用该 C++ 类的 `Trace(cppgc::Visitor*)` 虚方法，顺着 `cppgc::Member<T>`（`deps/v8/include/cppgc/member.h`）遍历其他托管 C++ 成员，并顺着 `v8::TracedReference<v8::Object>` 跨回 V8 JS 堆标活目标 JS 对象 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/member.h) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/garbage-collected.h) [[13]](https://github.com/nodejs/node/blob/v26.15.1/src/cppgc_helpers.h)。
3. 环路自动瓦解：只要外部 JS 根与 C++ `cppgc::Persistent<T>` 根断开，哪怕 JS 包装器与 `CppgcMixin` 彼此死死互指，在单轮统一三色标记结束后双方仍同为白色，随即被 Orinoco 与 Oilpan 并发清扫器同步销毁，彻底根除跨界环泄漏 [[2]](https://v8.dev/blog/oilpan-library)。

![Unified Heap 跨界双向追踪：如何彻底消灭 JS <-> C++ 循环引用泄漏](assets/14-oilpan-cppheap-external-memory-leaks/fig-02.svg)

### 1.3 Oilpan 128 KiB 内存页与三种指针铁律

对比 V8 托管堆（256 KiB 常规页、128 KiB 大对象门槛，见 JS-12），Oilpan 在 `deps/v8/include/cppgc/internal/api-constants.h:33-36` 与 `src/heap/cppgc/heap-page.h` 中采用了更细粒度的分页几何：常规页 `kPageSize = 1 << 17 = 128 KiB`，大对象门槛 `kLargeObjectSizeThreshold = kPageSize / 2 = 64 KiB` [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/internal/api-constants.h) [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc/heap-page.h)。在编写 Oilpan C++ 类时有三条不容违背的指针纪律 [[2]](https://v8.dev/blog/oilpan-library) [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/member.h)：

- 堆内引用必用 `cppgc::Member<T>`（带写屏障且纳入 `Trace()`）；
- 栈上局部变量可直接用原生裸指针 `T*`（Oilpan 终标时通过保守栈扫描 CSS 扫描原生线程栈保护它们，因此对象不搬迁）；
- 只有真正独立于堆外的全局/堆外结构才允许持有强根 `cppgc::Persistent<T>`——若误在托管 C++ 类成员里放进 `Persistent<T>`，就等于亲手制造了一条永不断开的强根泄漏环。

![Oilpan 128 KiB 内存页与 Member<T> / Persistent<T> 指针体系](assets/14-oilpan-cppheap-external-memory-leaks/fig-03.svg)

## 2. `ExternalMemoryAccounter`：打通堆外原生缓冲与 GC 的盲区

即便有了 Oilpan，大量 C/C++ 库（如 `zlib` 压缩上下文、图像处理库 `sharp`/`libvips`、加密库 OpenSSL、数据库驱动与大块 `ArrayBuffer` 后端）分配的仍然是标准操作系统 `malloc`/`mmap` 堆外内存，并不在 V8 `OLD_SPACE` 或 Oilpan 页内。

如果一个原生插件每创建一个 64 B 的 JS 包装对象就 `malloc` 一块 2 MiB 的图像解码缓冲区，连续创建 500 个后：V8 眼中 JS 堆仅增长了 31.25 KiB，压根达不到 `HeapController` 触发 Major GC 的门槛；但操作系统眼中进程真实 RSS 已经暴涨 1,000 MiB（放大倍率高达 32,768 倍，见 `calc/14.py`），极易在 V8 还没来得及回收死包装器前就先撞上 Linux OOMKill。

为消除这一盲区，V8 提供了外部内存压力汇报机制（`deps/v8/src/heap/heap-controller.cc:434-444`），将上报的外部字节数计入全局内存控制器（`GlobalMemoryController`），跨过软阈值即触发 `HandleExternalMemoryInterrupt()` 敦促执行 Major GC 回收失联包装器 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.cc)。

需要特别注意的是 V8 14.6 中的 API 换代：

- 旧接口 `Isolate::AdjustAmountOfExternalAllocatedMemory(int64_t delta)`（在 `src/node_zlib.cc:748` 与 N-API `napi_adjust_external_memory` 中沿用已久）已在 `deps/v8/include/v8-isolate.h:1083` 被明确标为 `V8_DEPRECATE_SOON("Use ExternalMemoryAccounter instead.")` [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-isolate.h) [[17]](https://github.com/nodejs/node/blob/v26.15.1/src/node_zlib.cc)；
- 新标准 `v8::ExternalMemoryAccounter`（`deps/v8/include/v8-external-memory-accounter.h:23-49`）要求每个拥有堆外缓冲区的 C++ 对象在内部持有一个 `ExternalMemoryAccounter` 成员，通过成对的 `Increase(isolate, size)`、`Update(isolate, delta)` 与 `Decrease(isolate, size)` 精确核算，在析构期强制断言外部字节已全部清零，从编译与运行时根治「只加不减」或「重复扣减导致无符号下溢」的历史顽疾 [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-external-memory-accounter.h)。

![ExternalMemoryAccounter 外部内存反馈回路：防止 31 KiB JS 包装器藏匿 1 GiB 原生堆](assets/14-oilpan-cppheap-external-memory-leaks/fig-04.svg)

## 3. Node.js 生产内存泄漏五大根因图谱

从底层 V8 堆与宿主桥接回到一线 Node.js 业务代码，绝大多数线上内存泄漏都落入五类高度重复的结构模式：

![Node.js 生产内存泄漏五大根因图谱：载体、特征与诊断信号](assets/14-oilpan-cppheap-external-memory-leaks/fig-05.svg)

1. 无界全局/模块级缓存：用普通 `Map`/`Set` 或对象字典做内存缓存（如按动态请求路径、租户 ID、查询 SQL 缓存结果）却未设容量上限与 TTL；对象一旦晋升进老生代，就再也无法释放。
2. `EventEmitter` 监听器悬空注册（`lib/events.js`）：长生命周期对象（如复用 HTTP/TLS Socket、数据库连接池、全局事件总线 `process`）在每次请求或重试分支上调用 `.on('close', handler)` 却忘记 `.off()` 或未用 `.once()` / `AbortSignal` [[18]](https://github.com/nodejs/node/blob/v26.15.1/lib/events.js)。当同一事件监听器突破默认阈值 10 个（第 11 个）时，Node.js 会打印 `MaxListenersExceededWarning` 预警。
3. 定时器与 `AsyncLocalStorage` 异步上下文捕获（`lib/async_hooks.js`）：Node.js v26 已全面改用 V8 原生 `AsyncContextFrame`（`lib/async_hooks.js:33, 197`）承载 `AsyncLocalStorage` [[19]](https://github.com/nodejs/node/blob/v26.15.1/lib/async_hooks.js)，性能远胜早期 `async_hooks`；但只要在 `als.run(store, ...)` 作用域内创建的未完成定时器、悬挂 Promise 或全局监听没有清理，它们捕获的 `AsyncContextFrame` 就会把整份 `store`（不少团队习惯把庞大的 `req`/`res` 直接塞进 `store`）一并永久钉在堆上。
4. 同词法作用域闭包共享单 `Context`：如 JS-05 拆解过的 V8 作用域共享机制，只要一个长生命周期小回调与一个临时大缓冲定义在同一父函数作用域内且都被闭包槽捕获，短命大对象就会被无关闭包连坐保活。
5. 未关闭的流与堆外原生资源：`zlib`、`fs.ReadStream`、原生数据库连接或图片处理句柄在异常分支中未调用 `.destroy()`，或自研 C++ 扩展忘记汇报外部内存，造成 `heapUsed` 平稳而 `external`/`rss` 持续走高 [[17]](https://github.com/nodejs/node/blob/v26.15.1/src/node_zlib.cc)。

## 4. 典型故障与公开事故：空闲页池滞留、`+setTimeout` 泄漏与 `TLSSocket` 监听堆积

### 4.1 【公开事故】Node.js v24/v26 `CppHeap` 采样回归致空闲内存滞留 100 秒（`nodejs/node#66564`，2026-10）

2026 年 10 月 6 日，社区在 `nodejs/node#66564` 报告了一起波及 Node.js `v24.21.0`（V8 `13.6.233.17`）与 `v26.10.0`（正对应 V8 `14.6.202.34`）的真实生产级回归（Node.js `v22.23.3` 不复现） [[20]](https://github.com/nodejs/node/issues/66564)。

- 线上现象：团队从 Node 22 升级至 Node 24/26 后，监控显示服务在 5 秒突发分配约 1 GiB 短命对象并彻底释放后，即便进程完全进入空闲状态（仅跑每 2 秒打印一次的 `setInterval`），数百 MiB 的 RSS 依然被死死扣留在 V8 256 KiB 页池（`PRE_FREED` / `UNREGISTERED` 状态）中长达约 100 秒才回落，极易触发容器内存告警甚至被误诊为严重内存泄漏 [[20]](https://github.com/nodejs/node/issues/66564)。
- 源码根因：在 V8 `Heap::HasLowEmbedderAllocationRate()` 判断是否进入低分配空闲态以触发 `MemoryReducer` 缩堆 GC 时，对于几乎没有 Oilpan 分配的纯 JS 服务端负载，`CppHeap` 的采样分配速率为 `0`；`ComputeMutatorUtilization()` 错误地将 `0` 速当成了满载分配，导致 `MemoryReducer` 被持续阻断，只能干等到 ~100 秒的兜底超时才肯执行缩堆归还页面 [[20]](https://github.com/nodejs/node/issues/66564)。
- 工程启示：在 Node.js v24/v26 排障时，遇到「突发流量后 RSS 居高不下」切忌立刻判定业务泄漏——先用 `--trace-memory-reducer` 或让实例静置 120 秒观察是否回落，若回落则属页池滞留（升级至含补丁小版本或评估 `--memory-saver-mode` 即可） [[20]](https://github.com/nodejs/node/issues/66564)。

![nodejs/node#66564 复盘：V8 14.6 CppHeap 采样为 0 致空闲 RSS 滞留 ~100 秒](assets/14-oilpan-cppheap-external-memory-leaks/fig-07.svg)

### 4.2 【公开事故】Node.js `+setTimeout()` 原始值转换泄漏 `knownTimersById` 与 ALS 上下文（`nodejs/node#53335`，2024-06）

2024 年 6 月，Sentry 架构师 Armin Ronacher 公开披露并提交了 `nodejs/node#53335`（`Timeout leaks when converted into a primitive and not cleared`），迅速引起整个 Node.js / Next.js 生态震动 [[21]](https://github.com/nodejs/node/issues/53335) [[22]](https://lucumr.pocoo.org/2024/6/5/node-timeout/)。

- 根因链条：浏览器中 `setTimeout()` 返回纯数字 ID，而 Node.js 返回的是一个 `Timeout` 对象；为了兼容把定时器转数字的跨平台代码（例如框架 monkey-patch 或显式 `+setTimeout(cb, ms)`），Node.js 在 `Symbol.toPrimitive` 触发时会把该 `Timeout` 实例登记进内部全局哈希表 `knownTimersById`。然而当定时器正常到期执行完毕、用户未显式调用 `clearTimeout()` 时，定时器清理路径只从链表摘除了节点，却漏掉了从 `knownTimersById` 中删除该条目 [[21]](https://github.com/nodejs/node/issues/53335) [[22]](https://lucumr.pocoo.org/2024/6/5/node-timeout/)。
- 连锁危害：每个被转过数字 ID 的普通超时回调都会连同它捕获的闭包与 `AsyncLocalStorage` 整条请求上下文一起，被 `knownTimersById` 强引用永久钉在老生代里，直到把整个服务推向 OOM [[22]](https://lucumr.pocoo.org/2024/6/5/node-timeout/)。

![nodejs/node#53335 复盘：+setTimeout() 原始值转换如何永久钉死 AsyncLocalStorage 上下文](assets/14-oilpan-cppheap-external-memory-leaks/fig-06.svg)

### 4.3 【公开事故】Node.js `TLSSocket` `EventEmitter` 11 监听器告警与连接复用泄漏（`nodejs/node#49269`，2023-08）

2023 年 8 月，`nodejs/node#49269` 暴露了大量用户在运行 HTTPS 请求与 `npm`/`npx` 时频繁遇到 `(node) MaxListenersExceededWarning: Possible EventEmitter memory leak detected. 11 close listeners added to [TLSSocket]` 警告 [[23]](https://github.com/nodejs/node/issues/49269)。

- 根因与警示：在多路连接尝试（Happy Eyeballs / `internalConnectMultiple`）与 `_tls_wrap` 复用套接字上，重复挂载 `close` 监听器且未在分支切换或完成后及时清理，触发了 `EventEmitter` 默认 10 个监听器的保护红线 [[18]](https://github.com/nodejs/node/blob/v26.15.1/lib/events.js) [[23]](https://github.com/nodejs/node/issues/49269)。生产代码里常见到开发者随手一句 `emitter.setMaxListeners(0)` 把警告静音，殊不知正是这行「掩耳盗铃」让长连接池、WebSocket 与共享流上的真实闭包泄漏一路失控至 OOM。

### 4.4 【示意】外部内存放大与定时器泄漏量化算例：31 KiB 壳藏 1 GiB 与 14.6 分钟 OOM

以下为按 V8 14.6 外部内存机制与 `#53335` 泄漏模型构造的可复算示意算例，数字为算例（完整公式见 `calc/14.py`）：

- 模型 A（原生缓冲未登记 `ExternalMemoryAccounter`）：某图像处理原生扩展每创建一个 64 B 的 JS 包装对象，就在 C++ 侧 `malloc` 一块 2 MiB 解码缓冲。连续处理 500 张图后，JS 堆增量仅 `500 × 64 B = 31.25 KiB`，但进程真实原生内存暴涨 `500 × 2 MiB = 1,000 MiB`（原生与 JS 体积比高达 32,768 倍）。若扩展漏调 `ExternalMemoryAccounter::Increase`，V8 丝毫察觉不到内存吃紧，极易在未触发 GC 前就被容器 OOMKiller 强杀。
- 模型 B（`knownTimersById` + `AsyncLocalStorage` 上下文泄漏）：某 200 req/s 的 Web 服务每请求触发一次未清理的 `+setTimeout()`，回调捕获了含 12 KiB 数据的请求上下文与 ALS Store，则每秒净泄漏：

$$
R_{\text{leak}} = 200 \times 12\text{ KiB/s} = 2{,}400\text{ KiB/s} \approx 140.62\text{ MiB/min} \approx 8.24\text{ GiB/h}
$$

对一个拥有 2,048 MiB 可用老生代空间的实例，仅需 14.6 分钟就会彻底耗尽堆预算触发 OOM 崩溃。

![【示意】外部内存放大与定时器泄漏量化对比：31 KiB 壳藏 1 GiB 与 14.6 分钟 OOM](assets/14-oilpan-cppheap-external-memory-leaks/fig-08.svg)

## 5. 跨界内存与泄漏排障 Runbook

遇到线上 Node.js 内存曲线异常走高时，按以下 12 项逐一分流并根治：

![线上 Node.js 内存持续上涨：区分 JS 泄漏、原生堆泄漏与页池滞留的决策树](assets/14-oilpan-cppheap-external-memory-leaks/fig-09.svg)

- [ ] 先分四线判归属：持续记录 `process.memoryUsage()` 的 `heapUsed`、`heapTotal`、`external`（含 `arrayBuffers`）与 `rss`；`heapUsed` 涨查 JS 对象，`external` 涨查 Buffer/zlib/Wasm，`rss` 独涨查 C++ 原生堆或 glibc 碎片。
- [ ] 先做 120 秒空载回落实验排除页池假泄漏：在预发回放压测后切空流量静置 120 秒，若 RSS 与 `heapTotal` 自动回落，核对 `nodejs/node#66564`（`--trace-memory-reducer`）确认是否为 V8 页池/MemoryReducer 滞留 [[20]](https://github.com/nodejs/node/issues/66564)。
- [ ] 升级至含补丁的 Node.js LTS 小版本堵住已知核心泄漏：确保运行版本已包含 `#53335`（定时器原始值泄漏）、`#49269`（TLSSocket 监听堆积）与 `#66564`（CppHeap MemoryReducer 回归）修复 [[20]](https://github.com/nodejs/node/issues/66564) [[21]](https://github.com/nodejs/node/issues/53335) [[23]](https://github.com/nodejs/node/issues/49269)。
- [ ] 严禁在长命 `EventEmitter` 上用 `setMaxListeners(0)` 掩盖告警：遇到 `MaxListenersExceededWarning` 立刻打印 `emitter.listeners(eventName)` 查明重复注册源头；短生命周期监听统一改用 `.once()` 或绑定请求级 `AbortController.signal` 自动摘除 [[18]](https://github.com/nodejs/node/blob/v26.15.1/lib/events.js)。
- [ ] 严控 `AsyncLocalStorage` Store 体积：Store 中仅放 `traceId`、`userId`、轻量标志位等百字节级元数据，绝不把整份 `IncomingMessage`、`ServerResponse` 或大载荷挂进 Store，降低意外被闭包或定时器捕获时的爆炸半径 [[19]](https://github.com/nodejs/node/blob/v26.15.1/lib/async_hooks.js)。
- [ ] 业务代码显式配对清理所有定时器与外部句柄：任何自定义超时逻辑在主路径完成时立即调用 `clearTimeout(timer)`，且绝不把 Node.js `Timeout` 对象强转数字（`+timer` / `Number(timer)`） [[21]](https://github.com/nodejs/node/issues/53335)。
- [ ] 对自研 C++ 扩展与嵌入式宿主全面迁移至 `v8::ExternalMemoryAccounter`：淘汰标为 `V8_DEPRECATE_SOON` 的 `AdjustAmountOfExternalAllocatedMemory`，在所有原生大缓冲分配/释放路径成对调用 `Increase`/`Decrease`，确保 V8 及时感知堆外压力 [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-external-memory-accounter.h) [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-isolate.h)。
- [ ] 编写 Oilpan（`CppHeap`）托管 C++ 类严守指针铁律：内部成员统一用 `cppgc::Member<T>`，回指 JS 对象用 `v8::TracedReference<v8::Object>` 并在 `Trace()` 中逐一上报，禁止在托管类成员中嵌入 `cppgc::Persistent<T>` 制造强根环 [[2]](https://v8.dev/blog/oilpan-library) [[13]](https://github.com/nodejs/node/blob/v26.15.1/src/cppgc_helpers.h)。
- [ ] 检查所有流与 `zlib` 压缩管道的异常关闭路径：统一用 `stream.pipeline()` 或 `finished()` 确保下游出错或客户端断连时自动调用 `.destroy()`，立刻释放底层 C++ `z_stream` 与外部内存 [[17]](https://github.com/nodejs/node/blob/v26.15.1/src/node_zlib.cc)。
- [ ] 用 `--trace-warnings` 把 `MaxListenersExceededWarning` 与未捕获 Promise 告警补全完整调用栈：默认告警只给事件名不给注册行号，加上 `--trace-warnings` 可秒级定位漏摘监听的代码位置。
- [ ] 遇到 `rss` 独涨且 JS 快照无异常时切换到原生内存剖析器：在预发容器使用 `LD_PRELOAD=libjemalloc.so` 开启 `prof:true` 采样或用 Linux `eBPF`/`bpftrace` 追踪 `malloc`/`mmap` 未释放调用栈，同时评估 `jemalloc` 缓解 glibc arena 碎片。
- [ ] 在回归 CI 中加入长稳压测内存斜率门禁：每次发版对核心接口跑 15–30 分钟恒定流量压测，强制两次 `global.gc()`（`--expose-gc`）后检验 `heapUsed` 与 `rss` 净增斜率是否趋近于零，把慢泄漏拦截在上线前。

## 延伸阅读

- [JS-05｜Scanner、Parser、PreParser 懒解析、作用域分析与闭包 `Context` 泄漏](./05-scanner-parser-preparser-scopes-closures.md)：深入理解 V8 同作用域单 `Context` 如何在业务代码里悄悄制造无关闭包保活大对象。
- [JS-13｜老生代 Orinoco：并发三色标记、写屏障、增量整理与老生代 OOM 边界](./13-major-gc-orinoco-concurrent-marking-compaction.md)：回顾 Orinoco 与 Oilpan 共享的三色标记、写屏障与容器 cgroup 内存水位设计。
- [JS-20｜Node-API（N-API）稳定 ABI、`HandleScope` 泄漏、线程安全回调与 V8 Fast API](./20-napi-v8-fast-api-native-addons.md)：进一步拆解原生 C++ 扩展中 `napi_handle_scope` 与 `napi_adjust_external_memory` 的正确生命周期管理。
- [JS-22｜Heap Snapshot、Sampling Profiler、eBPF/perf 混合火焰图与生产排障闭环](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md)：实操三点快照对比、Sampling Heap Profiler 与混合态剖析定位线上泄漏。

## 参考文献

[1] V8 Team. High-performance garbage collection for C++ (Oilpan) (2020) [https://v8.dev/blog/high-performance-cpp-gc](https://v8.dev/blog/high-performance-cpp-gc)

[2] V8 Team. Oilpan library: garbage collection for C++ (2020) [https://v8.dev/blog/oilpan-library](https://v8.dev/blog/oilpan-library)

[3] Node.js / V8 Contributors. deps/v8/include/cppgc/heap.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/heap.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/heap.h)

[4] Node.js / V8 Contributors. deps/v8/include/cppgc/member.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/member.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/member.h)

[5] Node.js / V8 Contributors. deps/v8/include/cppgc/garbage-collected.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/garbage-collected.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/garbage-collected.h)

[6] Node.js / V8 Contributors. deps/v8/include/cppgc/internal/api-constants.h (Node.js v26.15.1, 128 KiB page) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/internal/api-constants.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/cppgc/internal/api-constants.h)

[7] Node.js / V8 Contributors. deps/v8/src/heap/cppgc-js/cpp-heap.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc-js/cpp-heap.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc-js/cpp-heap.h)

[8] Node.js / V8 Contributors. deps/v8/src/heap/cppgc-js/cpp-heap.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc-js/cpp-heap.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc-js/cpp-heap.cc)

[9] Node.js / V8 Contributors. deps/v8/src/heap/cppgc/heap-page.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc/heap-page.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/cppgc/heap-page.h)

[10] Node.js / V8 Contributors. deps/v8/include/v8-external-memory-accounter.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-external-memory-accounter.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-external-memory-accounter.h)

[11] Node.js / V8 Contributors. deps/v8/include/v8-isolate.h (Node.js v26.15.1, deprecating AdjustAmountOfExternalAllocatedMemory) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-isolate.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-isolate.h)

[12] Node.js / V8 Contributors. deps/v8/src/heap/heap-controller.cc (Node.js v26.15.1, ExternalMemory limits) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/heap-controller.cc)

[13] Node.js Contributors. src/cppgc_helpers.h (Node.js v26.15.1, CppgcMixin & TracedReference) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/cppgc_helpers.h](https://github.com/nodejs/node/blob/v26.15.1/src/cppgc_helpers.h)

[14] Node.js Contributors. src/base_object.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/base_object.h](https://github.com/nodejs/node/blob/v26.15.1/src/base_object.h)

[15] Node.js Contributors. src/node.h (Node.js v26.15.1, Isolate CppHeap ownership) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node.h](https://github.com/nodejs/node/blob/v26.15.1/src/node.h)

[16] Node.js Contributors. src/util.cc (Node.js v26.15.1, v8::CppHeap::Create) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/util.cc](https://github.com/nodejs/node/blob/v26.15.1/src/util.cc)

[17] Node.js Contributors. src/node_zlib.cc (Node.js v26.15.1, ExternalMemory accounting) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_zlib.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_zlib.cc)

[18] Node.js Contributors. lib/events.js (Node.js v26.15.1, EventEmitter & defaultMaxListeners) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/events.js](https://github.com/nodejs/node/blob/v26.15.1/lib/events.js)

[19] Node.js Contributors. lib/async_hooks.js (Node.js v26.15.1, AsyncLocalStorage & AsyncContextFrame) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/async_hooks.js](https://github.com/nodejs/node/blob/v26.15.1/lib/async_hooks.js)

[20] Node.js Core. v24/v26: idle memory not released for ~100 s after load (nodejs/node#66564) (2026) [https://github.com/nodejs/node/issues/66564](https://github.com/nodejs/node/issues/66564)

[21] Node.js Core. Timeout leaks when converted into a primitive and not cleared (nodejs/node#53335) (2024) [https://github.com/nodejs/node/issues/53335](https://github.com/nodejs/node/issues/53335)

[22] Armin Ronacher. Your Node is Leaking Memory? setTimeout Could be the Reason (2024) [https://lucumr.pocoo.org/2024/6/5/node-timeout/](https://lucumr.pocoo.org/2024/6/5/node-timeout/)

[23] Node.js Core. MaxListenersExceededWarning on TLSSocket (nodejs/node#49269) (2023) [https://github.com/nodejs/node/issues/49269](https://github.com/nodejs/node/issues/49269)

---

上一篇：[JS-13｜Orinoco 并发垃圾回收与堆治理｜老生代 Orinoco：并发三色标记、写屏障、增量整理与老生代 OOM 边界](./13-major-gc-orinoco-concurrent-marking-compaction.md) · [目录](./README.md) · 下一篇：[JS-15｜异步微任务、libuv 事件循环与 Node.js 运行时｜Promise、MicrotaskQueue、async/await 零额外封装与 nextTick 饥饿](./15-promises-microtasks-async-await-v8.md)
