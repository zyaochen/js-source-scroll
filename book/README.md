# JS-00｜索引｜JavaScript 源码长卷：地图、篇目与阅读路径

> **一句话**：从 64 位指针压缩笼、`Map` 隐藏类、`ElementsKind` 与 `SlicedString`/`OrderedHashMap` 一路讲到预解析与闭包 `Context`、Ignition 字节码、IC 多态与超态悬崖、Sparkplug/Maglev/Turboshaft 四级 JIT、去优化与 OSR、1 TiB V8 沙箱、Orinoco 分代并发 GC、Oilpan `CppHeap`、Promise 微任务、libuv `epoll`/`io_uring` 与 `uv_work` 线程池、Buffer 64 KiB 池与 Undici 8.14、`require(esm)` 与 Startup Snapshot、Worker Threads/SAB、Node-API/Fast API、WasmGC/8 GiB 陷阱保护笼，最终落脚到 `SamplingHeapProfiler`/`diagnostics_channel`/`perf` 全栈火焰图，把 V8 14.6 与 Node.js v26.15.1 的 22 个核心机制域对齐到一手源码与真实公开事故。
>
> 🎯 **这本书解决什么问题**：写过大型 Node.js 后端服务、网关、BFF、前端框架或 Electron 应用，在线上踩过单堆 4 GiB 指针压缩 OOM、`delete` 触发慢模式字典退化、`SlicedString` 钉死整页父串、IC 超态与去优化死循环、容器 137 堆外 OOMKill、慢 DNS 打满 `uv_work` 半池、`Buffer` 64 KiB 池驻留、未消费 `fetch()` 响应体锁死连接池、`Dual Package Hazard`、`vm2` 沙箱逃逸或满载容器抓 `HeapSnapshot` 二次雪崩的工程师；想知道一行 JavaScript 在 V8 `14.6.202.34`、libuv `1.52.1`、Undici `8.14.1` 与 Node.js `v26.15.1` 里对应哪段 C++/Torque/JS 源码、为什么这样设计、踩过哪些真实生产坑。
>
> 使用方式：先看本篇主旨与三种阅读路线，按需直达 6 大阶段 22 篇目，或从文末「按具体问题速查表」定位正在排查的线上问题。文中公开资料核对于 2026 年 12 月。

## 主旨与边界

JavaScript 运行时在过去十八年里完成了从浏览器脚本解释器到云原生高性能引擎的持续演进：V8 14.6 用四级分层编译（Ignition → Sparkplug → Maglev → Turboshaft CFG）、1 TiB 内存安全沙箱 + 五张笼外指针表、Orinoco 分代并发回收与 Oilpan `CppHeap` 撑起了极限吞吐与内存安全；Node.js `v26.15.1` LTS 则在其上叠加了 libuv `1.52.1`（`epoll_ctl` `io_uring` 批处理 + 全局 `uv_work` 半池门控）、64 KiB Buffer 池与 Stream 高水位、Undici `8.14.1`、默认 `require(esm)`、可移植磁盘编译缓存与新一代 `AsyncContextFrame` 可观测体系。全书按「机制 → 源码 → 演进」三步串起一条完整源码长卷：

- 机制：每个抽象在 V8 堆、JIT 管线、GC 写屏障、事件循环与系统调用里的精确语义、不变量和失效边界，配最小反例与可复算的字节/时延/吞吐算例。
- 源码：直接锚定 Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`、libuv `1.52.1`、Undici `8.14.1`）的真实文件路径、结构体偏移、Torque 定义与默认参数，顺手纠偏大量停留在十年前旧版本的二手资料（如 `Buffer.poolSize` 8 KiB → 64 KiB、`highWaterMark` 16 KiB → 64 KiB、`kScavengerDefaultMaxCapacity` 16 MiB → 32 MiB、Wasm 陷阱笼 10 GiB → 8 GiB、`v8_enable_sandbox = 0` 默认配置与 `io_uring` 双轨分流）。
- 演进：沿着 2008 年初版 V8 → Ignition/TurboFan → Sparkplug/Maglev/Orinoco → Turboshaft/V8 Sandbox/WasmGC/Node 26 的替换史，结合 66 起公开工程事故、CVE 在野零日复盘与 GitHub Issue/PR 标出真实边界。

![JavaScript 运行时（V8 14.6 + Node.js v26.15.1）六代跃迁：从单级 JIT 走到四级管线、沙箱与云原生运行时](assets/00-index/fig-01.svg)
*图 00-01：V8 与 Node.js 从 2008 年 Hidden Class + Crankshaft 到 2026 年 Turboshaft + V8 Sandbox + Node 26 的六代架构演进。*

全书规模：22 篇正文 + 1 篇总览索引、199 张手绘 SVG（每篇 9 张 + 本篇总览 1 张）、66 起公开事故、22 份纯标准库可复算 Python 算例脚本、558 条一手引用。

与兄弟书的分工（按需跳转，不重复展开）：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 GMP 调度器、Green Tea GC 与运行时源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin 与并发内存序源码长卷。
- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：CPython 3.15.3 对象模型、PEP 659/703 无 GIL 与 mimalloc 源码长卷。
- [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：BEAM/ERTS 与 OTP 29.2 软实时 Actor 虚拟机源码长卷。
- [Java 源码长卷](https://zyaochen.github.io/java-source-scroll/)：OpenJDK 27 紧凑对象头、分层 JIT、虚拟线程与分代 ZGC 源码长卷。
- [LuaJIT 源码长卷](https://zyaochen.github.io/luajit-source-scroll/)：LuaJIT 2.1 NaN 装箱、Trace JIT、FFI 与 OpenResty 网关源码长卷。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上进程运行时治理与排障清单。
- [SRE-System](https://zyaochen.github.io/sre-system/)：操作系统、CPU 缓存、虚拟内存与网络层性能排障。

## 阅读路线（三种入口）

1. 想搞清 V8 对象如何排布、隐藏类与内联缓存如何加速、四级 JIT 与去优化如何博弈：按顺序读 [JS-01](./01-tagged-pointers-smi-pointer-compression.md) → [JS-02](./02-hidden-classes-maps-descriptor-arrays.md) → [JS-03](./03-elements-kinds-arrays-typedarrays.md) → [JS-04](./04-strings-cons-sliced-map-set-ordered-hash.md) → [JS-05](./05-scanner-parser-preparser-scopes-closures.md) → [JS-06](./06-ignition-register-bytecode-interpreter.md) → [JS-07](./07-inline-caches-ic-polymorphic-megamorphic.md) → [JS-08](./08-sparkplug-baseline-maglev-midtier-jit.md) → [JS-09](./09-turbofan-turboshaft-sea-of-nodes-cfg.md) → [JS-10](./10-deoptimization-osr-bailouts-speculation.md) → [JS-11](./11-v8-sandbox-pointer-tables-memory-safety.md)。
2. 排查内存泄漏、容器 OOMKill、GC 停顿与异步事件循环/线程池卡顿：读 [JS-12](./12-v8-heap-spaces-scavenger-minorms.md) → [JS-13](./13-major-gc-orinoco-concurrent-marking-compaction.md) → [JS-14](./14-oilpan-cppheap-external-memory-leaks.md) → [JS-15](./15-promises-microtasks-async-await-v8.md) → [JS-16](./16-libuv-event-loop-epoll-kqueue-threadpool.md) → [JS-17](./17-nodejs-buffer-streams-backpressure-undici.md)。
3. 专注 Node.js 模块与冷启动、多线程隔离、C++/Rust 原生扩展、WebAssembly 与线上可观测排障：直达 [JS-18](./18-modules-cjs-esm-require-esm-snapshots.md) → [JS-19](./19-isolates-contexts-worker-threads-sab.md) → [JS-20](./20-napi-v8-fast-api-native-addons.md) → [JS-21](./21-wasm-liftoff-turbofan-memory-sandboxing.md) → [JS-22](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md)。

## 6 大阶段 22 篇目

| 阶段 | 篇目 |
|---|---|
| 值表示、对象模型与内存布局 | [JS-01 指针标记、Smi、HeapNumber 与 4 GiB 指针压缩](./01-tagged-pointers-smi-pointer-compression.md)；[JS-02 隐藏类（Map）、DescriptorArray、属性转换树与慢模式字典](./02-hidden-classes-maps-descriptor-arrays.md)；[JS-03 ElementsKind 格演化、密集/稀疏数组与 TypedArray](./03-elements-kinds-arrays-typedarrays.md)；[JS-04 字符串表示（Seq/Cons/Sliced/Thin）与 Map/Set 有序哈希表](./04-strings-cons-sliced-map-set-ordered-hash.md) |
| 解析、Ignition 字节码与内联缓存 | [JS-05 Scanner、Parser、PreParser 懒解析、作用域与闭包 Context 泄漏](./05-scanner-parser-preparser-scopes-closures.md)；[JS-06 Ignition 寄存器字节码解释器、BytecodeHandler 与 FeedbackVector](./06-ignition-register-bytecode-interpreter.md)；[JS-07 内联缓存（IC）：单态、多态、超态退化与形状设计](./07-inline-caches-ic-polymorphic-megamorphic.md) |
| 四级 JIT 编译器、去优化与沙箱 | [JS-08 Sparkplug 基线编译器与 Maglev 中层优化编译器](./08-sparkplug-baseline-maglev-midtier-jit.md)；[JS-09 TurboFan 与 Turboshaft：从 Sea-of-Nodes 到 CFG 的编译架构演进](./09-turbofan-turboshaft-sea-of-nodes-cfg.md)；[JS-10 去优化（Eager/Lazy Deopt）、OSR 栈上替换与 Bailout 治理](./10-deoptimization-osr-bailouts-speculation.md)；[JS-11 V8 Sandbox 内存安全沙箱、外部指针表与 TrustedSpace](./11-v8-sandbox-pointer-tables-memory-safety.md) |
| Orinoco 并发垃圾回收与堆治理 | [JS-12 V8 堆空间划分、新生代 Scavenger（32 MiB）与 MinorMS](./12-v8-heap-spaces-scavenger-minorms.md)；[JS-13 老生代 Orinoco 并发三色标记、写屏障、压缩与容器堆上限](./13-major-gc-orinoco-concurrent-marking-compaction.md)；[JS-14 Oilpan（CppHeap）跨 C++/JS 统一追踪、ExternalMemory 与闭包/定时泄漏治理](./14-oilpan-cppheap-external-memory-leaks.md) |
| 异步微任务、libuv 事件循环与 Node.js 运行时 | [JS-15 Promise、MicrotaskQueue、async/await 与 V8 异步栈](./15-promises-microtasks-async-await-v8.md)；[JS-16 libuv 事件循环六阶段、epoll/kqueue、io_uring 双轨与 uv_work 线程池](./16-libuv-event-loop-epoll-kqueue-threadpool.md)；[JS-17 Node.js Buffer 64 KiB 池、Streams/Web Streams 背压与 Undici 8.14](./17-nodejs-buffer-streams-backpressure-undici.md)；[JS-18 CJS 与 ESM 双模块系统、require(esm) 同步互操作、编译缓存与 Startup Snapshot](./18-modules-cjs-esm-require-esm-snapshots.md)；[JS-19 V8 Isolate/Context 多租户隔离、Worker Threads、SharedArrayBuffer 与 Atomics](./19-isolates-contexts-worker-threads-sab.md) |
| 跨语言边界、WebAssembly 与生产排障 | [JS-20 Node-API（N-API）ABI 稳定性、HandleScope 陷阱与 V8 Fast API 零开销直调](./20-napi-v8-fast-api-native-addons.md)；[JS-21 V8 WebAssembly 引擎：Liftoff/Turboshaft 分层、WasmGC 与 8 GiB 线性内存陷阱保护](./21-wasm-liftoff-turbofan-memory-sandboxing.md)；[JS-22 V8 Heap Snapshot、Sampling Profiler、Diagnostics Channel 与 eBPF/perf 生产排障](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md) |

## 按具体问题速查表

| 线上现象 / 问题 | 第一落点 | 关联篇目 |
|---|---|---|
| Electron / 大型 TS 工程在 4 GiB 附近 OOM | [JS-01](./01-tagged-pointers-smi-pointer-compression.md) | [JS-11](./11-v8-sandbox-pointer-tables-memory-safety.md)、[JS-13](./13-major-gc-orinoco-concurrent-marking-compaction.md) |
| 热路径 `delete` 或条件赋值导致吞吐腰斩 | [JS-02](./02-hidden-classes-maps-descriptor-arrays.md) | [JS-07](./07-inline-caches-ic-polymorphic-megamorphic.md) |
| 小字符串切片把几 MB HTML 网页永久钉在堆里 | [JS-04](./04-strings-cons-sliced-map-set-ordered-hash.md) | [JS-14](./14-oilpan-cppheap-external-memory-leaks.md)、[JS-22](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md) |
| 看似无关的闭包或 `+setTimeout()` 造成内存缓涨 | [JS-05](./05-scanner-parser-preparser-scopes-closures.md) | [JS-14](./14-oilpan-cppheap-external-memory-leaks.md)、[JS-15](./15-promises-microtasks-async-await-v8.md) |
| 升级 Node 26 后热循环变慢或频繁去优化 | [JS-10](./10-deoptimization-osr-bailouts-speculation.md) | [JS-08](./08-sparkplug-baseline-maglev-midtier-jit.md)、[JS-09](./09-turbofan-turboshaft-sea-of-nodes-cfg.md) |
| K8s 容器触发 137 OOMKill，或 `Ineffective mark-compacts` 崩溃 | [JS-13](./13-major-gc-orinoco-concurrent-marking-compaction.md) | [JS-12](./12-v8-heap-spaces-scavenger-minorms.md)、[JS-17](./17-nodejs-buffer-streams-backpressure-undici.md) |
| 低 CPU、低 ELD 却大面积 `getaddrinfo EAI_AGAIN` 超时 | [JS-16](./16-libuv-event-loop-epoll-kqueue-threadpool.md) | [JS-15](./15-promises-microtasks-async-await-v8.md)、[JS-22](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md) |
| `heapUsed` 稳但 `arrayBuffers`/RSS 飙升，或 `fetch()` 挂死 5 分钟 | [JS-17](./17-nodejs-buffer-streams-backpressure-undici.md) | [JS-14](./14-oilpan-cppheap-external-memory-leaks.md)、[JS-20](./20-napi-v8-fast-api-native-addons.md) |
| CJS/ESM 双包 `instanceof` 失效，或 FaaS 冷启动过慢 | [JS-18](./18-modules-cjs-esm-require-esm-snapshots.md) | [JS-06](./06-ignition-register-bytecode-interpreter.md) |
| 不可信代码沙箱选型、Worker 池 OOM 或 `SharedArrayBuffer` 报错 | [JS-19](./19-isolates-contexts-worker-threads-sab.md) | [JS-11](./11-v8-sandbox-pointer-tables-memory-safety.md)、[JS-21](./21-wasm-liftoff-turbofan-memory-sandboxing.md) |
| 原生 `.node` 插件在 Electron / Worker 下崩溃或泄漏 | [JS-20](./20-napi-v8-fast-api-native-addons.md) | [JS-19](./19-isolates-contexts-worker-threads-sab.md)、[JS-21](./21-wasm-liftoff-turbofan-memory-sandboxing.md) |
| 满载容器抓 `HeapSnapshot` 触发 OOM 崩溃、或需要 JS+C++ 内核全栈火焰图 | [JS-22](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md) | [JS-14](./14-oilpan-cppheap-external-memory-leaks.md)、[JS-16](./16-libuv-event-loop-epoll-kqueue-threadpool.md) |
