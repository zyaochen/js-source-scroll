# JS-22｜跨语言边界、WebAssembly 与生产排障｜V8 Heap Snapshot、Sampling Profiler、Diagnostics Channel 与 eBPF/perf 生产排障

> **一句话**：全卷最后一条基本原则是「可观测工具绝不能成为压垮生产服务的最后一根稻草」——在满载 2 GiB 容器里盲目调用 `v8.writeHeapSnapshot()` 会因全堆 STW 与 ~2x 峰值构图内存直接触发 OS OOMKill（`nodejs/node#50711`），生产线上应先用泊松采样 `SamplingHeapProfiler`（默认 512 KiB 均值，零停顿）、`Diagnostic Report` 与 `node:diagnostics_channel` 缩窄怀疑面，跨 JS/V8 C++/libuv/内核态则以 Linux `perf` + `--perf-prof`（`jit-<pid>.dump`）替代日写超 1 GB `/tmp` 地图的旧 `--perf-basic-prof`。
>
> 🎯 **这篇解决什么问题**：直读 `heap-snapshot-generator.cc`、`sampling-heap-profiler.cc`、`cpu-profiler.cc`、`perf-jit.cc`、`diagnostics_channel.js` 与 `node_report.cc` 厘清六大诊断工具的真实开销与盲区；复盘 `nodejs/node#50711` / `#33790` / `#63952`、Netflix `--perf-basic-prof` 爆盘与 `TracingChannel` 零订阅者提前分配三类生产踩坑；把 JS-01 至 JS-22 全卷底层机理收口为一张可直接上值班台的「崩 / 慢 / 涨」5 分钟排障决策树。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中 1.2 GiB 堆转储 2,580 MiB OOM 峰值、512 KiB 泊松采样、`perf.map` 30 天磁盘膨胀与 30 s CPU 采样帧数均可通过配套脚本 `calc/22.py` 复算。

## 导读 · 先给结论

- 生产内存排查严禁起手就抓全量 `HeapSnapshot`：`deps/v8/src/profiler/heap-snapshot-generator.cc` 生成快照前必须先执行一次全量 STW GC 并在堆内/原生内存中构造完整节点边表与源码行号缓存，峰值内存约达当前堆的 2 倍；在 2 GiB 容器承载 1.2 GiB 堆时峰值冲至 ~2,580 MiB 直接触发 OS OOMKill（`nodejs/node#50711`），即便未炸也会因 `glibc` 碎片导致 RSS 长期不降（`#33790`）[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/heap-snapshot-generator.cc)[[7]](https://github.com/nodejs/node/blob/v26.15.1/src/node_v8.cc)[[11]](https://github.com/nodejs/node/issues/50711)[[12]](https://github.com/nodejs/node/issues/33790)。
- 线上常驻内存定位首选泊松采样 `SamplingHeapProfiler`（`--heap-prof` / `HeapProfiler.startSampling`）：`deps/v8/src/profiler/sampling-heap-profiler.cc` 按均值 512 KiB 的泊松过程无偏抽样内存分配并挂弱回调追踪存活对象，CPU 开销 < 2%、额外内存仅十几 MiB、零 STW 停顿，先用它锁死泄漏调用栈，确需支配树再先摘流、留足 2.2x 内存余量后用「三快照法」实锤 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/sampling-heap-profiler.cc)[[18]](https://nodejs.org/api/cli.html)[[19]](https://nodejs.org/en/learn/diagnostics/memory/using-heap-snapshot)。
- 堆外 `Buffer` / 原生插件 OOM 不会触发 `--heapsnapshot-near-heap-limit`（`nodejs/node#63952`）：该钩子只盯 V8 JS 堆上限，当 `heapUsed` 平稳而 `arrayBuffers`/`rss` 冲顶被内核 137 杀掉时，需查 Buffer 64 KiB 池驻留（见 [JS-17](17-nodejs-buffer-streams-backpressure-undici.md)）、原生插件 `HandleScope`（见 [JS-20](20-napi-v8-fast-api-native-addons.md)）与 `glibc` allocator 碎片 [[13]](https://github.com/nodejs/node/issues/63952)。
- `node:diagnostics_channel`（`lib/diagnostics_channel.js`）以发布/订阅取代脆弱的 monkey-patching：热路径先判 `channel.hasSubscribers` 近乎零成本，但必须警惕在 `hasSubscribers` 之前就通过默认参数提前构造 context 对象（可能带来 ~20% 无订阅空转开销）；且接上 OpenTelemetry 后降低采样率只省导出费用，不省每请求 `AsyncLocalStorage` 传播与钩子 CPU 开销 [[5]](https://github.com/nodejs/node/blob/v26.15.1/lib/diagnostics_channel.js)[[15]](https://nodejs.org/api/diagnostics_channel.html)。
- 看透 C++ / libuv / 内核态必须上 Linux `perf` + eBPF：`--cpu-prof` 只见 JS 栈，看不到内核态与 C++ 阻塞；用 `perf record -k mono` 配合 V8 `--perf-prof`（`deps/v8/src/diagnostics/perf-jit.cc` 生成 `jit-<pid>.dump`）+ `perf inject --jit` 可绘出四层同框全栈火焰图，同时规避旧 `--perf-basic-prof` 日写超 1 GB `/tmp/perf-<pid>.map` 的爆盘陷阱 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/cpu-profiler.cc)[[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/diagnostics/perf-jit.cc)[[14]](https://www.brendangregg.com/FlameGraphs/cpuflamegraphs.html)[[20]](https://v8.dev/docs/linux-perf)。

---

## 1. 六大生产诊断工具全景：开销、盲区与红线

在生产环境排障，最昂贵的错误不是「工具不会用」，而是「在不合时宜的时机用了开销最大的工具」——比如在单机内存已经吃紧到 85% 的流量高峰期，顺手对在线节点发了一条 `v8.writeHeapSnapshot()`，把原本只是缓慢泄漏的告警直接变成全站雪崩。把 Node.js `v26.15.1` 内建的六把核心诊断工具摆在一张对比表上，就能清晰划定各自的使用边界：

![Node.js 生产诊断六大工具开销、适用症状与风险红线全景图](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-01.svg)
*图 22-01：HeapSnapshot、SamplingHeapProfiler、CPU Profiler、Diagnostics Channel、Linux perf/eBPF 与 Diagnostic Report 的开销与红线对比。*

其中最容易被低估的是第六把工具——Diagnostic Report（`src/node_report.cc`）[[6]](https://github.com/nodejs/node/blob/v26.15.1/src/node_report.cc)[[16]](https://nodejs.org/api/report.html)。在启动参数常驻开启 `--report-on-fatalerror --report-on-uncaught-exception --report-on-signal`（默认信号 `SIGUSR2`），平时零 CPU 与零内存损耗；一旦进程因 V8 堆 OOM、未捕获异常或原生断言崩死，Node.js 会在几毫秒内吐出一份结构化 JSON，完整记录 JS 调用栈、C++ 原生栈、各空间堆统计、所有活跃 `uv_handle_t`（socket/timer/file）、共享库列表与环境变量，是生产容器最划算的「黑匣子」。

---

## 2. 内存剖析双轨：`HeapSnapshot` 事故教训 vs `SamplingHeapProfiler`

### 2.1 【公开事故】`nodejs/node#50711`、`#33790` 与 `#63952`：为什么全量快照会把容器炸死

翻开 `deps/v8/src/profiler/heap-snapshot-generator.cc` 与 `src/node_v8.cc`，`v8.writeHeapSnapshot()` 的工作流是完全同步阻塞的 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/heap-snapshot-generator.cc)[[7]](https://github.com/nodejs/node/blob/v26.15.1/src/node_v8.cc)：先触发一次全量 STW Major GC，再冻结主线程遍历整个 V8 堆与 `CppHeap`、在内存中构造庞大的 `HeapEntry` / `HeapGraphEdge` 图与字符串表，最后才序列化成 `.heapsnapshot` JSON 落盘。

![V8 HeapSnapshot（全量 STW + 2x 峰值）vs SamplingHeapProfiler（512 KiB 泊松采样）](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-02.svg)
*图 22-02：2 GiB 容器承载 1.2 GiB 活跃 V8 堆时，全量 `writeHeapSnapshot()` 触发 2,580 MiB OOMKill vs 泊松采样仅 1,212 MiB（来源：`calc/22.py`）。*

三起真实 `nodejs/node` 公开议题把全量快照的三大死穴刻在了石碑上：

1. 二次 OOMKill 陷阱（`nodejs/node#50711`）：配置了 `--heapsnapshot-near-heap-limit` 打算在 OOM 前留遗书，结果还没写完快照就被 Linux 内核直接 `SIGKILL`（退出码 137），磁盘上只剩半截无法解析的 0 字节文件 [[11]](https://github.com/nodejs/node/issues/50711)。维护者定位指出，V8 在生成快照期间不仅需要建立对象图，还会额外在堆内分配行号计算缓存（line-ends cache），使峰值内存瞬间飙到活跃堆的 ~2 倍（如图 22-06 所示，`1.2 GiB` 堆在 2 GiB 容器里冲到 `2,580 MiB` 直接撞死 cgroup）[[11]](https://github.com/nodejs/node/issues/50711)。
2. 抓完快照 RSS 永久居高不下（`nodejs/node#33790`）：即使容器侥幸没被杀，调用 `v8.writeHeapSnapshot()` 申请的数百 MB 临时 C++ 容器在 `free()` 后往往因 Linux `glibc` 的 `brk(2)` 碎片而无法退还给操作系统，导致服务 RSS 永久虚高（换成 `jemalloc` 即可消除），且短时间内还会拖慢 Minor GC [[12]](https://github.com/nodejs/node/issues/33790)。
3. 堆外 OOM 完全盲区（`nodejs/node#63952`）：如果容器是被 `Buffer`、`ArrayBuffer` 或原生插件的 C++ 内存撑爆的，V8 JS 堆并未触及上限，`--heapsnapshot-near-heap-limit` 根本不会触发 [[13]](https://github.com/nodejs/node/issues/63952)。

![生产容器误抓 writeHeapSnapshot() 引发二次雪崩 OOMKill（nodejs/node#50711）](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-06.svg)
*图 22-06：内存逼近上限时直接触发全堆快照导致 STW 冻结、探针失联与 cgroup 137 强杀的二次事故链。*

### 2.2 生产正解：先用泊松采样锁定嫌疑栈，再摘流做「三快照法」

正确的线上内存排查严格分两步走：

- 第一步（在线零风险）：通过启动参数 `--heap-prof` 或运行期 `node:inspector/promises` 动态调用 `HeapProfiler.startSampling({ samplingInterval: 524288 })` 启用 `SamplingHeapProfiler`（`deps/v8/src/profiler/sampling-heap-profiler.cc`）[[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/sampling-heap-profiler.cc)[[8]](https://github.com/nodejs/node/blob/v26.15.1/lib/inspector.js)[[9]](https://github.com/nodejs/node/blob/v26.15.1/src/inspector/main_thread_interface.cc)[[17]](https://nodejs.org/api/inspector.html)。它利用泊松分布（指数随机间隔，默认均值 512 KiB）在分配热路径抽样，给被抽中的对象挂上弱回调 `OnWeakCallback`——被 GC 回收的短命对象自动从统计树里扣减，最终留在树里的全是长期存活的真实大户，且对延迟几乎无感。
- 第二步（单机摘流实锤）：如果采样栈指向某个复杂闭包或第三方库、需要看精确引用链（Retainers），先将该实例从负载均衡器摘除流量（或在预发复现，且预留 `>= 2.2x` 堆内存余量），然后按「三快照法（Three-Snapshot）」拍摄 S1、S2、S3 [[19]](https://nodejs.org/en/learn/diagnostics/memory/using-heap-snapshot)：

![Heap Snapshot「三快照法（Three-Snapshot）」定位真实内存泄漏流程](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-03.svg)
*图 22-03：通过预热拍 S1、施压拍 S2、二次施压拍 S3 并筛选「在 S1–S2 之间分配且到 S3 仍存活」的对象集直指 GC Root。*

在 Chrome DevTools 打开 S3 并选择 `Objects allocated between Snapshot 1 and Snapshot 2`，重点只盯两个指标：`Retained Size`（释放该对象后能连带腾出的总堆字节，而非仅自身头部的 `Shallow Size`）和 `Retainers` 面板里 `Distance` 最短的强引用链（往往就是某个全局 `Map`、`EventEmitter` 监听器数组或共享 `Context` 闭包，呼应 [JS-05](05-scanner-parser-preparser-scopes-closures.md) 与 [JS-14](14-oilpan-cppheap-external-memory-leaks.md)）。

---

## 3. CPU 剖析、Linux `perf` / eBPF 与 Netflix `/tmp` 爆盘教训

### 3.1 `--cpu-prof` 的适用边界

Node.js 内置的 V8 采样 CPU 剖析器（`deps/v8/src/profiler/cpu-profiler.cc`，可通过 `--cpu-prof` 启动或经 `node:inspector` 动态启停）默认每 `1000 us`（1 kHz，30 秒采集 30,000 个调用栈样本，见 `calc/22.py`）挂起采样一次主线程栈帧，输出标准 `.cpuprofile` 文件 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/cpu-profiler.cc)[[18]](https://nodejs.org/api/cli.html)[[21]](https://nodejs.org/en/learn/diagnostics/flame-graphs)。

它最适合诊断「ELD P99 高、主线程繁忙」的纯 JS 问题（如大 JSON 解析、ReDoS、IC 超态退化或 Maglev 去优化死循环，见 [JS-07](07-inline-caches-ic-polymorphic-megamorphic.md) 与 [JS-10](10-deoptimization-osr-bailouts-speculation.md)）。但它有两个天然盲区：第一，所有 C++ 原生扩展内部、V8 后台线程与 Linux 内核系统调用在 `.cpuprofile` 里全部折叠成模糊的 `(program)`、`(garbage collector)` 或 `(idle)`；第二，无法追踪主线程休眠期间的 off-CPU 阻塞时长。

### 3.2 Linux `perf` + `--perf-prof`（`jitdump`）全栈火焰图与【公开教训】Netflix `/tmp/perf-*.map` 日写超 1 GB

要一眼穿透「JS 代码 → V8 编译器/GC C++ → libuv → Linux 内核 TCP/文件系统」，标准工业兵器是 Linux `perf` 或 eBPF 采样器（如 `profile` / Parca / Pyroscope）配合 V8 JIT 符号导出 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/diagnostics/perf-jit.cc)[[14]](https://www.brendangregg.com/FlameGraphs/cpuflamegraphs.html)[[20]](https://v8.dev/docs/linux-perf)。

![Linux perf + eBPF 穿透 JS / V8 C++ / libuv / 内核态的全栈火焰图管线](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-05.svg)
*图 22-05：通过 `perf record -k mono` + V8 `--perf-prof`（`jit-<pid>.dump`）+ `perf inject --jit` 生成四层同框火焰图。*

这里有一条著名的生产避坑案例：性能专家 Brendan Gregg 在分享 Netflix 线上大规模使用 Linux `perf` 剖析 Node.js 时披露，V8 早期的 `--perf-basic-prof` 参数会把所有 JIT 编译产物（包括大量短命内建桩与反复去优化重编的代码地址）源源不断地追加写入 `/tmp/perf-<pid>.map`，在线上长运行服务中每天会写出 **超过 1 GB** 的文本符号表（30 天可达 30 GB+，直接把容器临时盘或根分区打满），且不经整理时新旧重叠地址还会造成 `perf` 解析错乱 [[14]](https://www.brendangregg.com/FlameGraphs/cpuflamegraphs.html)。

在 Node.js `v26.15.1`（V8 14.6）中，生产合规的两种写法是 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/diagnostics/perf-jit.cc)[[20]](https://v8.dev/docs/linux-perf)：

1. 精准短期采样首选 `--perf-prof`（对应 `deps/v8/src/diagnostics/perf-jit.cc:121` 的 `PerfJitLogger`，写出带时间戳与代码迁移记录的二进制 `jit-<pid>.dump`）：先运行 `perf record -F 99 -k mono -g -- node --perf-prof app.js`，再用 `perf inject --jit -i perf.data -o perf.jit.data` 合并符号生成全栈火焰图，精准处理 V8 代码页移动与重编译；
2. 若持续剖析 Agent 仅支持读取文本 `.map` 文件，则必须使用瘦身参数 `--perf-basic-prof-only-functions`（只记录 JS 函数名，大幅削减体量）并配置定时轮转/清理机制。

---


### 3.3 线上零重启动态采样：`node:inspector/promises` 与 `perf_hooks` 闭环

传统做法往往要求先改启动参数加上 `--cpu-prof` 或 `--heap-prof` 再重启进程，但重启本身就把线上长达数小时才累积出来的泄漏现场冲刷得一干二净。在 Node.js `v26.15.1` 中，可以结合 `lib/inspector.js` 与 `lib/internal/perf/performance.js` [[8]](https://github.com/nodejs/node/blob/v26.15.1/lib/inspector.js)[[10]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/perf/performance.js)，在进程内部挂一条受鉴权的内部控制信号（如 `SIGUSR2` 或受私有网络隔离的管理端点），在不重启、不暴露公网 9229 端口的前提下按需采集 30 秒 CPU Profile 或 5 分钟泊松堆采样：

```js
import { Session } from 'node:inspector/promises';
import { PerformanceObserver, monitorEventLoopDelay, performance } from 'node:perf_hooks';
import { writeFile } from 'node:fs/promises';

// 1. 常驻轻量 GC 与 ELD 观察器（lib/internal/perf/performance.js）
const eld = monitorEventLoopDelay({ resolution: 20 });
eld.enable();
const gcObs = new PerformanceObserver((list) => {
  for (const entry of list.getEntries()) {
    if (entry.duration > 50) {
      console.warn({ gcKind: entry.detail?.kind, durationMs: entry.duration.toFixed(1) });
    }
  }
});
gcObs.observe({ entryTypes: ['gc'] });

// 2. 收到内部采样指令时动态开启 30s CPU Profile，绝不对外开放 9229 端口
export async function captureCpuProfile(seconds = 30, out = '/tmp/node.cpuprofile') {
  const session = new Session();
  session.connect();
  await session.post('Profiler.enable');
  await session.post('Profiler.setSamplingInterval', { interval: 1000 });
  await session.post('Profiler.start');
  await new Promise((r) => setTimeout(r, seconds * 1000));
  const { profile } = await session.post('Profiler.stop');
  session.disconnect();
  await writeFile(out, JSON.stringify(profile));
}
```

这套动态闭环有两个关键安全边界：第一，`session.connect()` 走进程内内存通道，绝不在生产容器开启 `--inspect=0.0.0.0:9229`（公网或同集群任意可访问 Inspector WebSocket 的进程都可以直接注入任意 JS 实现 RCE）；第二，开启 `PerformanceObserver({ entryTypes: ['gc'] })` 与 `performance.eventLoopUtilization()` 的常驻 CPU 损耗远低于 0.5%，却能把「Minor GC 频繁抖动」「Major GC 长 STW」「主线程饱和」三类信号实时送上 Prometheus，与下游的 `--heap-prof` / `perf + jitdump` 形成严密证据链 [[10]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/perf/performance.js)[[17]](https://nodejs.org/api/inspector.html)。

## 4. `Diagnostics Channel` 与零侵入生产观测的真实开销

早期 Node.js APM 探针（追踪 HTTP、MySQL、Redis、Undici 分段耗时）普遍依赖 `require-in-the-middle` 篡改模块导出的 monkey-patching 手段，到了 ESM 静态只读活绑定时代（见 [JS-18](18-modules-cjs-esm-require-esm-snapshots.md)）这套做法彻底难以为继。Node.js 于是提供了官方原生发布/订阅总线 `node:diagnostics_channel`（`lib/diagnostics_channel.js`）以及面向全周期包裹的 `TracingChannel` [[5]](https://github.com/nodejs/node/blob/v26.15.1/lib/diagnostics_channel.js)[[15]](https://nodejs.org/api/diagnostics_channel.html)。

![Node.js Diagnostics Channel 与 TracingChannel 零侵入埋点架构](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-04.svg)
*图 22-04：`Channel.hasSubscribers` 快速短路路径、`TracingChannel` 五钩子与 OpenTelemetry 订阅开销边界。*

但「原生通道零开销」并非无条件成立，2026 年社区基准实测揭示了两条极有价值的工程边界：

1. 无订阅者时的隐性对象分配陷阱：在 `lib/diagnostics_channel.js` 中，纯布尔检查 `if (channel.hasSubscribers)` 确实接近零开销；但 2026 年 11 月 AdonisJS 团队在基准测试中发现，即便没有任何订阅者，盲目调用 `tracingChannel.traceSync(fn, context)` 或 `tracePromise` 如果在调用点（或默认参数求值期）就已经 `new` 出了 `context` 对象，就会在热路径上制造大量短命小对象分配，带来约 20% 的基准吞吐损失。正确实践是：在高频框架热路径上，先用 `if (!tc.hasSubscribers) return fn();` 短路，只在确有订阅者时才构造并传入 `context` 对象。
2. 挂载 OpenTelemetry + `AsyncLocalStorage` 后的采样率误区：即便 Node 24/26 已把 `AsyncLocalStorage` 迁移至 V8 原生 `AsyncContextFrame`（见 [JS-14](14-oilpan-cppheap-external-memory-leaks.md)），一旦 APM 挂载了活跃订阅者，把 OTel 采样率从 100% 调到 10% 只会减少网络 Span 导出费用，无法减少每个请求进入 `TracingChannel` 钩子与上下文传播的 CPU 基线损耗（在极致空跑 HTTP 端点上约 0.2 ms/req）。高吞吐网关应精简订阅频道集合，只订阅关键边界（入口 HTTP、出站 Undici、DB/RPC），避免对内部细碎 helper 过度埋点。

---

## 5. 全卷总收口：四大故障画像速查矩阵与 5 分钟排障总决策树

至此，我们从 [JS-01](01-tagged-pointers-smi-pointer-compression.md) 的 4 GiB 指针压缩笼一路走过隐藏类与 IC、Ignition/Sparkplug/Maglev/Turboshaft 四级 JIT、去优化、1 TiB V8 Sandbox、Orinoco 分代并发 GC、Oilpan `CppHeap`、Promise 微任务、libuv `epoll`/`io_uring` 与线程池、Buffer 64 KiB 池与 Undici、CJS/ESM 与快照、Worker Threads/SAB、Node-API/Fast API 与 WebAssembly。全部 22 篇的底层原理最终全部汇流到线上值班台上的四类核心故障画像：

![线上四大疑难故障的「现象—盲区—必杀探针」速查矩阵](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-07.svg)
*图 22-07：全卷 JS-01 至 JS-22 知识收口——四大生产故障的误诊盲区、第一手指标与精准探针矩阵。*

![Node.js 生产线上故障 5 分钟标准化排障总决策树](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-09.svg)
*图 22-09：告警响起后按「崩 / 慢 / 涨」三路分流、5 分钟直达最小风险取证动作的标准排障总决策树。*

![Node.js 生产可观测性与剖析体系演进（2015–2026）](assets/22-heap-snapshots-cpu-profiler-ebpf-diagnostics/fig-08.svg)
*图 22-08：2015–2026 年 Node.js 从侵入式打补丁与高危全堆转储，演进到泊松采样、原生频道与 `jitdump` 的可观测体系路线图。*

---

## 6. 生产可观测与排障核查清单（Runbook）

- [ ] 为所有生产 Node.js 容器默认开启 `--report-on-fatalerror --report-on-uncaught-exception --report-on-signal` 并定向至持久化诊断卷（注意脱敏环境变量），确保进程崩溃时毫秒级保留 JS/C++ 栈与 `uv_handle_t` 现场。
- [ ] 监控大盘必须拆开展示并分别告警四组核心指标：`process.memoryUsage()` 四曲线（`heapUsed`/`external`/`arrayBuffers`/`rss`）、`monitorEventLoopDelay` P99（> 50 ms）、`eventLoopUtilization`（> 0.85）以及 GC 暂停耗时（`perf_hooks` `PerformanceObserver` `gc` 条目）。
- [ ] 建立生产内存排障规范：严禁对承载在线流量的满载容器直接调用 `v8.writeHeapSnapshot()`；第一步一律在线开启低开销 `SamplingHeapProfiler`（`--heap-prof` 或 Inspector 512 KiB 泊松采样）锁定泄漏调用栈。
- [ ] 确需抓取全量 `.heapsnapshot` 查看 `Retained Size` 与 `Retainers` 支配树时，先从负载均衡摘除该实例流量、确认可用物理内存 >= `2.2 * heapUsed`，并严格采用「预热 S1 → 压测 S2 → 再压测 S3」三快照差集法。
- [ ] 谨慎配置 `--heapsnapshot-near-heap-limit`：确保 `--max-old-space-size`（或 `--max-old-space-size-percentage`）与容器 cgroup 硬限之间留出足够余量防止 `#50711` 式快照期 OOMKill，且明知其无法覆盖堆外 `Buffer`/原生内存 OOM（`#63952`）。
- [ ] 当 `heapUsed` 平稳而 `rss`/`arrayBuffers` 持续攀升时，立即停止抓 V8 HeapSnapshot，转向核查 64 KiB Buffer 池切片解绑（JS-17）、Node-API `HandleScope`/`napi_ref`（JS-20）、Undici 未消费响应体及 Linux `glibc` 碎片（评估 `MALLOC_ARENA_MAX=2` 或 `jemalloc`/`mimalloc`）。
- [ ] 延迟飙升故障严格执行「ELD/ELU 分水岭」：ELD 高则通过 Inspector 动态采 30 s `--cpu-prof` 查同步 JS / GC / 去优化热点；ELD 低且主线程闲置则通过 `diagnostics_channel` 查 `dns.lookup` 线程池排队与上游网络分段耗时。
- [ ] 需要穿透 JS、V8 C++、libuv 与 Linux 内核态时，使用 `perf record -F 99 -k mono -g` + `--perf-prof`（`jit-<pid>.dump`）+ `perf inject --jit` 绘制全栈火焰图；严禁在线上长运行进程无轮转开启 `--perf-basic-prof` 防止 `/tmp/perf-*.map` 日写超 1 GB 撑爆磁盘。
- [ ] 编写框架或 SDK 内置 `diagnostics_channel` / `TracingChannel` 埋点时，在调用 `traceSync`/`tracePromise` 前显式用 `if (!channel.hasSubscribers)` 短路，杜绝无订阅者时提前构造 `context` 对象造成热路径分配倒退。
- [ ] 接入 OpenTelemetry 等分布式追踪时，压测验证活跃订阅者带来的每请求基线 CPU 开销，仅订阅关键 I/O 边界频道，并明确「调低导出采样率不会降低已挂载钩子的 CPU 传播成本」。

---

## 延伸阅读

- [JS-14｜Oilpan（CppHeap）跨 C++/JS 统一追踪、ExternalMemory 与闭包/定时泄漏治理](./14-oilpan-cppheap-external-memory-leaks.md) — 承接堆外内存排查与 `AsyncContextFrame` 驱动的新一代 `AsyncLocalStorage`。
- [JS-16｜libuv 事件循环六阶段、epoll/kqueue、uv_work 线程池与 DNS/FS 阻塞](./16-libuv-event-loop-epoll-kqueue-threadpool.md) — 回顾 ELD/ELU 分水岭与「低 CPU + 低 ELD + 高超时」线程池饥饿根因。
- [JS-00｜目录与全卷总览](./README.md) — 返回全书 6 阶段 22 篇总目录与公开事故案例库。

---

## 参考文献

[1] Node.js / V8 Contributors. deps/v8/src/profiler/heap-snapshot-generator.cc (Node.js v26.15.1 / V8 14.6, HeapSnapshot generation) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/heap-snapshot-generator.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/heap-snapshot-generator.cc)

[2] Node.js / V8 Contributors. deps/v8/src/profiler/sampling-heap-profiler.cc (Node.js v26.15.1 / V8 14.6, Poisson SamplingHeapProfiler) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/sampling-heap-profiler.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/sampling-heap-profiler.cc)

[3] Node.js / V8 Contributors. deps/v8/src/profiler/cpu-profiler.cc (Node.js v26.15.1 / V8 14.6, CpuProfiler sampling) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/cpu-profiler.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/profiler/cpu-profiler.cc)

[4] Node.js / V8 Contributors. deps/v8/src/diagnostics/perf-jit.cc (Node.js v26.15.1 / V8 14.6, PerfJitLogger jit-<pid>.dump) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/diagnostics/perf-jit.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/diagnostics/perf-jit.cc)

[5] Node.js Contributors. lib/diagnostics_channel.js (Node.js v26.15.1, hasSubscribers & TracingChannel) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/diagnostics_channel.js](https://github.com/nodejs/node/blob/v26.15.1/lib/diagnostics_channel.js)

[6] Node.js Contributors. src/node_report.cc (Node.js v26.15.1, Diagnostic Report generator) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_report.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_report.cc)

[7] Node.js Contributors. src/node_v8.cc (Node.js v26.15.1, v8.writeHeapSnapshot & near-heap-limit) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_v8.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_v8.cc)

[8] Node.js Contributors. lib/inspector.js (Node.js v26.15.1, node:inspector API) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/inspector.js](https://github.com/nodejs/node/blob/v26.15.1/lib/inspector.js)

[9] Node.js Contributors. src/inspector/main_thread_interface.cc (Node.js v26.15.1, Inspector thread bridge) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/inspector/main_thread_interface.cc](https://github.com/nodejs/node/blob/v26.15.1/src/inspector/main_thread_interface.cc)

[10] Node.js Contributors. lib/internal/perf/performance.js (Node.js v26.15.1, perf_hooks metrics) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/perf/performance.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/perf/performance.js)

[11] Node.js Core. node process killed by os during heap snapshot due to OOM (nodejs/node#50711) (2023) [https://github.com/nodejs/node/issues/50711](https://github.com/nodejs/node/issues/50711)

[12] Node.js Core. v8.writeHeapSnapshot doesn't release its resources correctly (nodejs/node#33790) (2020) [https://github.com/nodejs/node/issues/33790](https://github.com/nodejs/node/issues/33790)

[13] Node.js Core. Heap snapshot on OOM due to buffers/external memory/large arrays rather than V8 heap (nodejs/node#63952) (2026) [https://github.com/nodejs/node/issues/63952](https://github.com/nodejs/node/issues/63952)

[14] Brendan Gregg. CPU Flame Graphs & Linux perf for Node.js (Netflix production perf.map experience) (2017) [https://www.brendangregg.com/FlameGraphs/cpuflamegraphs.html](https://www.brendangregg.com/FlameGraphs/cpuflamegraphs.html)

[15] Node.js Documentation. Diagnostics Channel API (2026) [https://nodejs.org/api/diagnostics_channel.html](https://nodejs.org/api/diagnostics_channel.html)

[16] Node.js Documentation. Diagnostic Report (--report-on-fatalerror) (2026) [https://nodejs.org/api/report.html](https://nodejs.org/api/report.html)

[17] Node.js Documentation. Inspector API (HeapProfiler & Profiler) (2026) [https://nodejs.org/api/inspector.html](https://nodejs.org/api/inspector.html)

[18] Node.js Documentation. Command-line API (Profiling Flags) (2026) [https://nodejs.org/api/cli.html](https://nodejs.org/api/cli.html)

[19] Node.js Official Guide. Using Heap Snapshot for Memory Diagnostics (2026) [https://nodejs.org/en/learn/diagnostics/memory/using-heap-snapshot](https://nodejs.org/en/learn/diagnostics/memory/using-heap-snapshot)

[20] V8 Documentation. Using Linux perf with V8 (--perf-prof / --perf-basic-prof) (2026) [https://v8.dev/docs/linux-perf](https://v8.dev/docs/linux-perf)

[21] Node.js Official Guide. Flame Graphs in Node.js (2026) [https://nodejs.org/en/learn/diagnostics/flame-graphs](https://nodejs.org/en/learn/diagnostics/flame-graphs)

---

上一篇：[JS-21｜跨语言边界、WebAssembly 与生产排障｜V8 WebAssembly 引擎：Liftoff/Turboshaft 分层、WasmGC、64 位线性内存陷阱保护](./21-wasm-liftoff-turbofan-memory-sandboxing.md) · [目录](./README.md)
