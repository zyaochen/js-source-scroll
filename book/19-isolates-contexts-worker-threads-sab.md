# JS-19｜异步微任务、libuv 事件循环与 Node.js 运行时｜V8 Isolate/Context 多租户隔离、Worker Threads、SharedArrayBuffer 与 Atomics

> **一句话**：JavaScript 的执行隔离是一个从软到硬的连续谱——同 Isolate 下的 `node:vm`（`ContextifyContext`）连最小安全边界都守不住（`vm2` `CVE-2023-37903` 终结了基于 `Proxy` 的进程内沙箱幻想）；`worker_threads` 为每条线程建立独立 V8 Isolate 与 `uv_loop_t` 并靠 `resourceLimits` 兜住单堆 OOM，但仍共享进程地址空间、信号与全局 `uv_work` 线程池；而零拷贝多线程协作靠 `ArrayBuffer` TransferList（64 MiB ~0.05 ms）与 `SharedArrayBuffer` + `Atomics.waitAsync`（浏览器须过 COOP/COEP 跨源隔离）完成。
>
> 🎯 **这篇解决什么问题**：直读 `src/node_contextify.cc`、`src/node_worker.cc`、`src/node_messaging.cc` 与 V8 `futex-emulation.cc` 厘清 `Context`、`Isolate`、进程与 MicroVM 四级隔离边界；拆穿 `vm2`（`CVE-2023-37903`）跨 Context 逃逸链、Spectre 迫使 `SharedArrayBuffer` 走上 COOP/COEP 的因果，以及 `nodejs/node#43205` 式 Worker 崩溃连带击倒主进程的边界；给出 2 GiB 容器下的 Worker 池内存精算与无锁并发 Runbook。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中 2 GiB 容器 4–16 Worker 内存总上限与 64 MiB 跨线程三种传递耗时模型均可通过配套脚本 `calc/19.py` 复算。

## 导读 · 先给结论

- `v8::Context` 与 `v8::Isolate` 不是一个维度的概念：`v8::Context`（`node:vm` 的 `ContextifyContext`）只在同一个 V8 堆里换了一套独立的 `globalThis` 与内建原型链，共享同一座堆、同一个 GC 和同一条事件循环线程 [[4]](https://github.com/nodejs/node/blob/v26.15.1/src/node_contextify.cc)[[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h)；`v8::Isolate` 则拥有独立的堆、GC、JIT 编译管线与线程所有权 [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/isolate.h)[[21]](https://blog.cloudflare.com/cloud-computing-without-containers/)。
- `node:vm` 绝对不是安全沙箱：`vm2` 的连续逃逸直至 `CVE-2023-37903`（CVSS 9.8，经 `util.inspect.custom` 拿到宿主对象再沿 `constructor.constructor` 获取宿主 `Function`）证明，同 Isolate 下单靠 JavaScript `Proxy` 拦截无法穷举引擎与运行时接口，运行不可信多租户代码必须上 OS 进程/容器/MicroVM [[9]](https://github.com/nodejs/node/blob/v26.15.1/lib/vm.js)[[11]](https://github.com/advisories/GHSA-g644-9gfx-q4q4)[[12]](https://github.com/patriksimek/vm2/issues/533)[[14]](https://nodejs.org/api/vm.html)。
- `worker_threads` 提供的是「CPU 并行 + 单堆 OOM 软隔离」，不是强崩溃隔离：`src/node_worker.cc:135-156` 支持按 Worker 设定 `resourceLimits`（`maxOldGenerationSizeMb` 等），单 Worker 触发 JS 堆上限只抛 `ERR_WORKER_OUT_OF_MEMORY` 而不拖垮主线程；但全部 Worker 共享同一虚拟地址空间、原生扩展信号（如 `nodejs/node#43205` 类 `SIGSEGV`）及全局 4 线程 `uv_work` 线程池，总堆和堆外内存之和击穿 cgroup 仍会触发整进程 OOMKill [[1]](https://github.com/nodejs/node/blob/v26.15.1/src/node_worker.cc)[[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/worker.js)[[13]](https://github.com/nodejs/node/issues/43205)[[15]](https://nodejs.org/api/worker_threads.html)。
- 跨线程大数据传输绝不能裸用 Structured Clone：`src/node_messaging.cc` 的 `v8::ValueSerializer` 传 64 MiB 数据需双端序列化拷贝（示意 ~853 ms）；改用 `ArrayBuffer` TransferList 做 O(1) `BackingStore` 指针移交仅 ~0.05 ms，使用 `SharedArrayBuffer` 共享底层物理内存则零拷贝且支持并发 [[3]](https://github.com/nodejs/node/blob/v26.15.1/src/node_messaging.cc)[[16]](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/SharedArrayBuffer)。
- `SharedArrayBuffer` 与 `Atomics`（`futex-emulation.cc`）必须严守两条红线：主线程严禁调用阻塞的 `Atomics.wait`（必须改用返回 Promise 的 `Atomics.waitAsync`），浏览器端因 Spectre 侧信道防御必须通过 `COOP: same-origin` 与 `COEP: require-corp` 开启跨源隔离方可使用 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/futex-emulation.cc)[[17]](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/Atomics)[[18]](https://web.dev/articles/coop-coep)[[20]](https://security.googleblog.com/2018/07/mitigating-spectre-with-site-isolation.html)。

---

## 1. 四级隔离全景：Context、Isolate、Process 与 MicroVM 的边界划分

工程团队在设计「插件系统」「低代码表达式引擎」「在线脚本沙箱」或「高并发 CPU 并行计算」时，最容易犯的架构错误就是混淆「命名空间隔离」「堆隔离」与「安全隔离」。把 JavaScript 生态从轻到重的四级边界排在一张对照表里，每一层的防护范围与成本代价立刻分明：

![四级 JavaScript 执行隔离边界全景对比（Context → Isolate → Process → MicroVM）](assets/19-isolates-contexts-worker-threads-sab/fig-01.svg)
*图 19-01：`vm.Context`、`Worker Thread`、OS 进程/容器与 MicroVM 四级隔离边界在共享面、启动开销与安全能力上的对比。*

在 V8 内部，`v8::Isolate` 与 `v8::Context` 是严格的两层嵌套 [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/isolate.h)[[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h)：

- 一个 `v8::Isolate` 是一整座独立的 V8 虚拟机实例：拥有独立的新生代/老生代堆（见 [JS-12](12-v8-heap-spaces-scavenger-minorms.md)）、独立的 GC 状态机、独立的 JIT 代码空间以及单线程进入锁（任意时刻只能有一条 OS 线程进入该 Isolate）。在 Node.js 中，主线程拥有 Isolate #0，每创建一个 `new Worker()`，C++ 层的 `src/node_worker.cc` 都会派生一条新 OS 线程、新建一个 `v8::Isolate`、一个独立 `uv_loop_t` 与一个全新的 Node.js `Environment` [[1]](https://github.com/nodejs/node/blob/v26.15.1/src/node_worker.cc)[[8]](https://github.com/nodejs/node/blob/v26.15.1/lib/worker_threads.js)。
- 一个 `v8::Context`（内部对应 `NativeContext`）只是某个 Isolate 内部的一套全局执行环境（`globalThis`、一套独立的 `Object.prototype` / `Array.prototype` / `Function` 构造器）。浏览器里同源父页面与 `<iframe>`、Node.js 里 `vm.createContext()`（`src/node_contextify.cc`）以及 TC39 新引入的 `ShadowRealm`（`src/node_shadow_realm.cc`）本质上都是在同一个 `v8::Isolate` 里切换不同 `v8::Context` [[4]](https://github.com/nodejs/node/blob/v26.15.1/src/node_contextify.cc)[[10]](https://github.com/nodejs/node/blob/v26.15.1/src/node_shadow_realm.cc)。

![V8 Isolate、NativeContext 与 Node.js Environment 三层嵌套关系](assets/19-isolates-contexts-worker-threads-sab/fig-02.svg)
*图 19-02：主线程 Isolate、Worker Isolate 与进程级共享资源（虚拟地址空间、fd、全局 `uv_work` 线程池）的真实边界。*

特别要注意图 19-02 右栏标红的「进程级共享资源」：哪怕开了 8 条 Worker Threads，它们依然共享同一进程地址空间、文件描述符表、进程信号处理器以及 [JS-16](16-libuv-event-loop-epoll-kqueue-threadpool.md) 拆解过的全局 4 线程 `uv_work` 线程池。

---

## 2. 【公开事故】`vm2` `CVE-2023-37903`：为什么同 Isolate 沙箱注定被击穿

长期以来，不少 Node.js 平台曾用 `vm2`（底层基于 `node:vm` `ContextifyContext` 再套一层全量 `Proxy` 包装）在主服务进程里直接执行用户上传的脚本，试图在不启动独立容器的前提下隔离宿主环境。2023 年 7 月披露的 `CVE-2023-37903`（`GHSA-g644-9gfx-q4q4`，CVSS 9.8）及项目随后发布的停维公告（`patriksimek/vm2#533`；即便维护者后来更新公告宣称恢复维护）清楚表明：在同 Isolate 下仅依赖 JavaScript `Proxy` 拦截无法穷举运行时接口，这条路线不能替代操作系统级强隔离边界 [[11]](https://github.com/advisories/GHSA-g644-9gfx-q4q4)[[12]](https://github.com/patriksimek/vm2/issues/533)。

![vm2 沙箱逃逸原理（CVE-2023-37903）：跨 Context 原型链如何直达宿主 RCE](assets/19-isolates-contexts-worker-threads-sab/fig-03.svg)
*图 19-03：同 Isolate 下跨 Context 逃逸的经典链条——只要拿到任一未包膜的宿主对象引用，即可经由原型链拿到宿主 `Function` 实现 RCE。*

为什么哪怕把 `vm2` 的 Proxy 膜补丁打了几十轮，依然接二连三冒出 `CVE-2023-32314`、`CVE-2023-37466`、`CVE-2023-37903`？核心原因藏在 V8 与 Node.js 的同 Isolate 结构里：

1. 在同一个 V8 堆里，跨 Context 的对象指针完全可以直接互指——没有任何 MMU 页表或硬件隔离阻拦沙箱里的代码顺着某个漏网宿主对象的 `.constructor.constructor` 一路爬回主 Context 的 `Function` 构造器；
2. 拿到宿主 `Function` 后，一句 `HostFunction('return process')().mainModule.require('child_process').execSync(...)` 就能直接接管整台宿主机；
3. Node.js 与 V8 持续演进的内部钩子（如 `util.inspect.custom`、`Error.prepareStackTrace`、`AsyncFunction`、`Proxy` 异常回调、SourceTextModule）是一个不断扩张的攻击面，靠黑名单/JS 膜防御永远是在打地鼠 [[11]](https://github.com/advisories/GHSA-g644-9gfx-q4q4)[[14]](https://nodejs.org/api/vm.html)。

Node.js 官方文档在 `node:vm` 首页顶部写得再直白不过：`The node:vm module is not a security mechanism. Do not use it to run untrusted code.` [[14]](https://nodejs.org/api/vm.html)。面向真实多租户不可信代码时，业界仅有两条经受过实战检验的路线：要么采用如 Cloudflare Workers 那样深度改造 V8 + `IsolateGroup` + PKU 沙箱 + 极窄宿主白名单 ABI + 无文件系统/原生模块的专用运行时（见 [JS-01](01-tagged-pointers-smi-pointer-compression.md) 与 [JS-11](11-v8-sandbox-pointer-tables-memory-safety.md)）[[21]](https://blog.cloudflare.com/cloud-computing-without-containers/)；要么直接把不可信执行迁出主进程，放入受 seccomp/cgroup 约束的独立 OS 进程、无特权容器或 Firecracker MicroVM。

---

## 3. Worker Threads 源码剖析：`resourceLimits` 与进程级崩溃边界

对于可信但耗费 CPU 的计算任务（如大规模 JSON 校验、图像处理、密码学哈希、模板编译、规则引擎），`node:worker_threads` 则是解放 Node.js 单线程事件循环的正牌武器 [[8]](https://github.com/nodejs/node/blob/v26.15.1/lib/worker_threads.js)[[15]](https://nodejs.org/api/worker_threads.html)。

### 3.1 `src/node_worker.cc` 中的 Isolate 创建与 `resourceLimits` 护栏

翻开 `src/node_worker.cc:135-185`，当你在 JS 中传入 `new Worker(file, { resourceLimits: { maxOldGenerationSizeMb: 128, maxYoungGenerationSizeMb: 16, codeRangeSizeMb: 16, stackSizeMb: 4 } })` 时，Node.js 会把这四项上限直接写进 `v8::Isolate::CreateParams` 的 `ResourceConstraints` 中 [[1]](https://github.com/nodejs/node/blob/v26.15.1/src/node_worker.cc)[[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/worker.js)：

- `maxOldGenerationSizeMb`：封顶该 Worker 老生代堆上限；一旦该 Worker 内部发生业务对象泄漏触达阈值，V8 的近堆上限回调会精准终止这条 Worker Isolate，并在主线程的 `Worker` 实例上触发 `'error'` 事件（`err.code === 'ERR_WORKER_OUT_OF_MEMORY'`）随后退出（exit code 1），主线程与其余健康 Worker 毫发无损 [[1]](https://github.com/nodejs/node/blob/v26.15.1/src/node_worker.cc)[[15]](https://nodejs.org/api/worker_threads.html)。
- `maxYoungGenerationSizeMb`：控制该 Worker 新生代 Semi-Space 尺寸，避免多 Worker 场景下大量短命对象占用过多年轻代空间。
- `codeRangeSizeMb`：限制 JIT 代码虚拟地址区间，在开启多 Worker 的容器里控制虚拟内存膨胀。
- `stackSizeMb`：设置 Worker 线程栈上限（默认 4 MiB），防止深递归耗尽栈空间。

### 3.2 【公开边界】`nodejs/node#43205` 与 Worker 无法兜底的两类连带崩溃

然而千万别把 `resourceLimits` 当成万能安全网。如图 19-08 所示，Worker Isolate 与主进程之间存在两道无法绕过的共享命门：

![Worker Isolate 堆 OOM 软着陆 vs 进程级连带崩溃两条路径](assets/19-isolates-contexts-worker-threads-sab/fig-08.svg)
*图 19-08：单 Worker JS 堆触达 `resourceLimits` 可软着陆恢复，但原生段错误与总内存超 cgroup 会瞬间击杀整进程。*

1. 原生代码与 C++ 析构竞态的 `SIGSEGV`：2022 年报告的 `nodejs/node#43205` 就是一个典型缩影——当 Worker 以 `eval: true` 在 `await` 之后执行动态 `import()` 触发 C++ 层生命周期异常时，直接抛出 `Segmentation fault`（信号 11 / 退出码 139），整个 Node.js 进程（连同主线程和所有正常请求）瞬间一并崩溃 [[13]](https://github.com/nodejs/node/issues/43205)。同样，任何运行在 Worker 里的 C/C++ 原生扩展（图像解码、PDF 渲染、数据库驱动）一旦空指针解引用，也会连带杀死主进程。如果业务要求「崩溃绝不能影响主服务」，必须用独立 OS 进程（`child_process.fork` / 独立微服务）。
2. 全进程内存总和击穿容器 cgroup OOM：每个 Worker 的 `resourceLimits` 只约束单条 Isolate 的 V8 JS 堆，既不约束 `Buffer` 等堆外内存，也不感知容器总配额。在 2 GiB（2,048 MiB）容器里，通过 `calc/19.py` 核算不同 Worker 池规模的最坏内存上限（假设主线程基线 180 MiB，每 Worker 基础 RSS 28 MiB + `maxOldGen = 128 MiB` + `maxYoungGen = 16 MiB`）：

![2 GiB 容器内 Worker Threads 数量与 resourceLimits 堆上限测算](assets/19-isolates-contexts-worker-threads-sab/fig-06.svg)
*图 19-06：2 GiB 容器内 4–16 条 Worker 的最坏内存总和测算——超过 8 条即突破安全边界（来源：`calc/19.py`）。*

表中结论一目了然：绝对禁止在请求热路径上「每请求 `new Worker()`」。一来每新建一条 Worker 都要重走 V8 Isolate 初始化与模块加载（冷启动 20–50 ms），二来并发突发 12 个请求就把 2 GiB 容器直接顶爆到 2,244 MiB（109.6%）触发 Linux OOMKill（退出码 137），还可能撞上 Linux 的 `vm.max_map_count` 与 `kernel.threads-max`。生产环境一律采用固定大小 Worker 池（通常 `Math.min(os.availableParallelism(), 容器核数)`，如 4–8 条，借助成熟池化库如 Piscina）配合有界任务队列与背压拒绝。

---

## 4. 跨线程通信：`ValueSerializer`、TransferList 与 `SharedArrayBuffer`

跨 Worker 传数据，90% 的性能坑都踩在「顺手把几十 MB 的对象或二进制块直接塞进 `worker.postMessage(data)`」里。打开 `src/node_messaging.cc`，Node.js 提供了三条截然不同的数据通道 [[3]](https://github.com/nodejs/node/blob/v26.15.1/src/node_messaging.cc)：

![跨 Worker 线程三种数据传递机制性能与语义对比（64 MiB 负载）](assets/19-isolates-contexts-worker-threads-sab/fig-04.svg)
*图 19-04：Structured Clone、ArrayBuffer TransferList 与 SharedArrayBuffer 在 64 MiB 负载下的底层实现与延迟量级对比（来源：`calc/19.py`）。*

1. Structured Clone（默认 `postMessage(obj)`）：底层调用 V8 的 `v8::ValueSerializer` 将源 Isolate 堆里的 JS 对象图序列化为紧凑字节流，拷贝后再由目标 Isolate 的 `v8::ValueDeserializer` 重建对象 [[3]](https://github.com/nodejs/node/blob/v26.15.1/src/node_messaging.cc)。传几 KB 的任务参数毫无压力，但若传 64 MiB 大 JSON 或未转移的二进制块，双端序列化/反序列化在示意模型下就会白白卡住主线程与 Worker 合计 ~853 ms，彻底抵消多线程收益。
2. TransferList 零拷贝所有权移交（`postMessage(ab, [ab])`）：`src/node_messaging.cc` 直接把 `ArrayBuffer` 背后的 C++ `std::shared_ptr<v8::BackingStore>` 所有权移交给目标 Isolate，发送方原 `ArrayBuffer` 立即进入 `detached` 状态（`byteLength === 0`），64 MiB 移交仅耗时 ~0.05 ms（提速超 17,000 倍）[[3]](https://github.com/nodejs/node/blob/v26.15.1/src/node_messaging.cc)。切记一条来自 [JS-17](17-nodejs-buffer-streams-backpressure-undici.md) 的关键避坑点：Node.js `Buffer` 池化切片的底层 `allocPool` 被显式调用了 `markAsUntransferable(allocPool)`，禁止把池化 `Buffer.buffer` 放进 `transferList`；需要零拷贝移交时，应使用 `new ArrayBuffer(n)`、`new Uint8Array(n)` 或 `Buffer.allocUnsafeSlow(n)` 创建独立底层块。
3. `SharedArrayBuffer`（SAB）真共享内存：通过 `postMessage(sab)` 传递时，Node.js 并不拷贝底层字节，而是把指向同一块物理 `BackingStore` 的共享句柄注册给目标 Isolate（`GetSharedArrayBufferFromId`），双端立刻看到同一段连续内存 [[3]](https://github.com/nodejs/node/blob/v26.15.1/src/node_messaging.cc)[[16]](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/SharedArrayBuffer)。

---

## 5. `Atomics` 内存模型、`FutexWaitList` 与 Spectre COOP/COEP 演进

拿到 `SharedArrayBuffer` 之后，绝不能用普通下标赋值 `view[0] = 1` 在多线程之间传递「数据已就绪」标志——现代 CPU 的乱序执行与 Store Buffer 加上 V8 TurboFan 的寄存器缓存优化，会让另一条线程永远读不到更新，或者读到一半新一半旧的撕裂数据。ECMA-262 专门为共享内存定义了顺序一致（Sequentially Consistent）原子操作族 `Atomics` [[17]](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/Atomics)[[19]](https://tc39.es/ecma262/#sec-memory-model)：

- 原子读改写：`Atomics.load` / `Atomics.store` / `Atomics.add` / `Atomics.compareExchange`（CAS）在 x86-64 / ARM64 上编译为带内存屏障的原子机器指令（如 `LOCK XADD`、`LOCK CMPXCHG`、`LDAR`/`STLR`），建立跨线程 happens-before 偏序。
- 休眠与唤醒原语（`deps/v8/src/execution/futex-emulation.cc`）：V8 在内部维护按共享内存物理地址分桶的 `FutexWaitList` [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/futex-emulation.cc)：
  - `Atomics.wait(int32Array, index, expectedValue, timeout)`：原子校验当前值是否等于 `expectedValue`；若不等立刻返回 `'not-equal'`，若相等则将当前线程挂入 `FutexWaitList` 进入内核级睡眠直至 `Atomics.notify` 唤醒或超时。它只允许在 Worker 线程中调用；在浏览器主线程调用会直接抛 `TypeError`，在 Node.js 主线程误用则会锁死整个 libuv 事件循环。
  - `Atomics.waitAsync(int32Array, index, expectedValue, timeout)`：主线程等待共享内存变更的正确姿态——它绝不阻塞事件循环，而是向 `FutexWaitList` 注册一个异步等待节点并立即返回 `{ async: true, value: Promise<'ok' | 'timed-out'> }`；当 Worker 调用 `Atomics.notify` 时，V8 将该 Promise 投递回主线程微任务队列唤醒。当某条 Worker 意外终止时，`FutexWaitList::DeleteNodesForIsolate` 会自动清扫该 Isolate 遗留的所有异步等待节点防止悬垂指针 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/futex-emulation.cc)。

![Atomics.wait / notify 与 waitAsync 的 V8 FutexWaitList 状态机](assets/19-isolates-contexts-worker-threads-sab/fig-05.svg)
*图 19-05：V8 `futex-emulation.cc` 中同步阻塞 `wait`（仅限 Worker）与非阻塞 `waitAsync`（主线程安全）的完整状态流转。*

### 5.1 【公开事故】Spectre 侧信道迫使 `SharedArrayBuffer` 退场与 COOP/COEP 回归（2018–2021）

前端与全栈工程师常困惑：为什么在 Node.js 里随手就能 `new SharedArrayBuffer(1024)`，到了浏览器页面里却报 `ReferenceError: SharedArrayBuffer is not defined`？答案源于 2018 年初震惊全行业的 CPU 推测执行侧信道漏洞 **Spectre（`CVE-2017-5753`）** [[20]](https://security.googleblog.com/2018/07/mitigating-spectre-with-site-isolation.html)。

即便浏览器把 `performance.now()` 的时间精度人为劣化到微秒级，攻击者依然可以起一条 Web Worker 在一个 `SharedArrayBuffer` 上死循环自增计数器，用这条共享计数器构造出亚纳秒级的高分辨率时钟，借以测量 CPU L1 缓存命中与未命中的时间差，进而把同进程里其他跨域网页的 Cookie 与密码全部偷读出来。2018 年 1 月全球主流浏览器不得不紧急全面下线 `SharedArrayBuffer`。

![SharedArrayBuffer 与多租户 Isolate 安全边界演进（2018–2026）](assets/19-isolates-contexts-worker-threads-sab/fig-07.svg)
*图 19-07：从 2018 年 Spectre 下线 SAB、2021 年 Chrome 92 COOP/COEP 恢复，到 2023 年 vm2 停维推动服务端分层隔离的完整演进链。*

直到 Chrome 完成进程级 Site Isolation 并与 W3C/WHATWG 确立跨源隔离协议（Chrome 92 起桌面端强制生效），`SharedArrayBuffer` 才得以安全回归浏览器 [[18]](https://web.dev/articles/coop-coep)[[20]](https://security.googleblog.com/2018/07/mitigating-spectre-with-site-isolation.html)：页面必须在 HTTPS/localhost 安全上下文中同时下发两条 HTTP 响应头——`Cross-Origin-Opener-Policy: same-origin`（切断跨源 `window.opener` 关联）与 `Cross-Origin-Embedder-Policy: require-corp`（要求所有跨域子资源显式通过 CORP/CORS 授权嵌入），使 `globalThis.crossOriginIsolated === true`，由操作系统进程边界确保本渲染进程内存中不存在任何未经授权的跨源敏感数据。

---

## 6. 隔离边界与多线程并发架构选型决策树

面对具体业务需求时，严格按照图 19-09 的三层判定顺序（先定安全信任边界、再定原生崩溃隔离、最后定跨线程传输模式），就能避免 99% 的隔离与性能返工：

![隔离边界与多线程并发架构选型决策树](assets/19-isolates-contexts-worker-threads-sab/fig-09.svg)
*图 19-09：覆盖不可信多租户、脆弱原生库与纯 JS/Wasm CPU 并行计算的完整选型决策树。*

---

## 7. 生产核查清单（Runbook）

- [ ] 全仓排查是否存在使用 `node:vm` 或 `vm2` 执行外部用户输入脚本/模板的代码路径；任何不可信多租户代码必须立即迁出主进程，改由无特权容器、独立 OS 进程（seccomp + cgroup）或 Firecracker MicroVM 承载。
- [ ] 对所有 `worker_threads` 场景严禁「每请求 `new Worker()`」，统一改用固定大小线程池（如按 `min(availableParallelism, 容器 CPU limit)` 配 4–8 条复用 Worker）并挂载有界任务队列与过载保护。
- [ ] 为每一条业务 Worker 显式设置 `resourceLimits`（`maxOldGenerationSizeMb`、`maxYoungGenerationSizeMb`、`codeRangeSizeMb`），并按 `calc/19.py` 校验 `主线程基线 + N * (28 + maxOld + maxYoung) < 0.85 * 容器内存上限`。
- [ ] 监控并处理 Worker 的 `'error'`（特别是 `ERR_WORKER_OUT_OF_MEMORY`）与非零 `'exit'` 事件，做到单条 Worker 堆溢出自动摘除并重建健康 Worker，同时记录熔断告警。
- [ ] 评估任务是否调用 C/C++ 原生扩展（图像/音视频/PDF 解析等）；若对「单次异常绝不拖垮主服务」有硬要求，优先使用 `child_process` 独立进程而非同进程 Worker Threads。
- [ ] 审查所有 `worker.postMessage` 调用，对超过 1 MiB 的二进制帧严禁走默认 Structured Clone，改用 `ArrayBuffer` TransferList（先确认底层非 `Buffer` 64 KiB 共享池 `allocPool`）或 `SharedArrayBuffer`。
- [ ] 编写基于 `SharedArrayBuffer` 的跨线程无锁数据结构时，所有共享状态标志与读写指针必须经由 `Atomics.load` / `Atomics.store` / `Atomics.compareExchange` 访问，杜绝普通下标赋值引发的乱序可见性 bug。
- [ ] 严禁在主线程（包括 Node.js 主循环与浏览器主线程）调用阻塞式 `Atomics.wait()`；主线程等待共享内存变更一律使用非阻塞的 `Atomics.waitAsync()`。
- [ ] 若前端 Web 应用依赖 `SharedArrayBuffer` 或多线程 Wasm，在网关层统一校验 HTTPS 与 `COOP: same-origin` + `COEP: require-corp`（或 `credentialless`）响应头，并核查第三方 CDN 资源是否返回 `Cross-Origin-Resource-Policy: cross-origin`。
- [ ] 谨记进程内所有 Worker Threads 仍共享同一座全局 `uv_work` 线程池，切勿把大量 `fs` 或 `dns.lookup` 阻塞 I/O 塞进 Worker 线程并误以为能借此绕开 `UV_THREADPOOL_SIZE` 限制。

---

## 延伸阅读

- [JS-11｜V8 Sandbox 内存安全沙箱与外部指针表](./11-v8-sandbox-pointer-tables-memory-safety.md) — 深入多租户场景下 V8 如何在 Isolate 内部再筑起软件+PKU 内存沙箱防线。
- [JS-16｜libuv 事件循环六阶段、epoll/kqueue、uv_work 线程池与 DNS/FS 阻塞](./16-libuv-event-loop-epoll-kqueue-threadpool.md) — 理解为什么多 Worker 依然共享同一座进程级 `uv_work` 线程池。
- [JS-20｜Node-API（N-API）ABI 稳定性、HandleScope 陷阱与 V8 Fast API 零开销直调](./20-napi-v8-fast-api-native-addons.md) — 承接本文 3.2 节原生插件崩溃边界，深入 C++/Rust 原生扩展与 V8 边界的内存安全规范。

---

## 参考文献

[1] Node.js Contributors. src/node_worker.cc (Node.js v26.15.1, Worker Isolate & resource_limits) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_worker.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_worker.cc)

[2] Node.js Contributors. lib/internal/worker.js (Node.js v26.15.1, Worker JS wrapper & resourceLimits) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/worker.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/worker.js)

[3] Node.js Contributors. src/node_messaging.cc (Node.js v26.15.1, ValueSerializer, TransferList & SharedArrayBuffer) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_messaging.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_messaging.cc)

[4] Node.js Contributors. src/node_contextify.cc (Node.js v26.15.1, node:vm ContextifyContext) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_contextify.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_contextify.cc)

[5] Node.js / V8 Contributors. deps/v8/src/execution/futex-emulation.cc (Node.js v26.15.1 / V8 14.6, FutexWaitList & waitAsync) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/futex-emulation.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/futex-emulation.cc)

[6] Node.js / V8 Contributors. deps/v8/src/execution/isolate.h (Node.js v26.15.1 / V8 14.6, Isolate & IsolateGroup) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/isolate.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/isolate.h)

[7] Node.js / V8 Contributors. deps/v8/src/objects/contexts.h (Node.js v26.15.1 / V8 14.6, NativeContext) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h)

[8] Node.js Contributors. lib/worker_threads.js (Node.js v26.15.1, worker_threads API) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/worker_threads.js](https://github.com/nodejs/node/blob/v26.15.1/lib/worker_threads.js)

[9] Node.js Contributors. lib/vm.js (Node.js v26.15.1, node:vm module) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/vm.js](https://github.com/nodejs/node/blob/v26.15.1/lib/vm.js)

[10] Node.js Contributors. src/node_shadow_realm.cc (Node.js v26.15.1, ShadowRealm implementation) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_shadow_realm.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_shadow_realm.cc)

[11] GitHub Security Advisory. vm2 Sandbox Escape via custom inspect function (GHSA-g644-9gfx-q4q4 / CVE-2023-37903) (2023) [https://github.com/advisories/GHSA-g644-9gfx-q4q4](https://github.com/advisories/GHSA-g644-9gfx-q4q4)

[12] vm2 Maintainers. vm2 Project Status Update (patriksimek/vm2#533) (2023) [https://github.com/patriksimek/vm2/issues/533](https://github.com/patriksimek/vm2/issues/533)

[13] Node.js Core. Segmentation fault when executing worker with eval: true containing dynamic import after await (nodejs/node#43205) (2022) [https://github.com/nodejs/node/issues/43205](https://github.com/nodejs/node/issues/43205)

[14] Node.js Documentation. vm (executing JavaScript) (2026) [https://nodejs.org/api/vm.html](https://nodejs.org/api/vm.html)

[15] Node.js Documentation. Worker threads & resourceLimits (2026) [https://nodejs.org/api/worker_threads.html](https://nodejs.org/api/worker_threads.html)

[16] MDN Web Docs. SharedArrayBuffer (2026) [https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/SharedArrayBuffer](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/SharedArrayBuffer)

[17] MDN Web Docs. Atomics (wait, notify, waitAsync) (2026) [https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/Atomics](https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/Atomics)

[18] web.dev. Making your website cross-origin isolated using COOP and COEP (2026) [https://web.dev/articles/coop-coep](https://web.dev/articles/coop-coep)

[19] TC39. ECMA-262 Memory Model (Shared Memory & Atomics) (2026) [https://tc39.es/ecma262/#sec-memory-model](https://tc39.es/ecma262/#sec-memory-model)

[20] Google Security Blog. Mitigating Spectre with Site Isolation in Chrome (2018) [https://security.googleblog.com/2018/07/mitigating-spectre-with-site-isolation.html](https://security.googleblog.com/2018/07/mitigating-spectre-with-site-isolation.html)

[21] Cloudflare Blog. Cloud Computing without Containers (V8 Isolates) (2018) [https://blog.cloudflare.com/cloud-computing-without-containers/](https://blog.cloudflare.com/cloud-computing-without-containers/)

---

上一篇：[JS-18｜异步微任务、libuv 事件循环与 Node.js 运行时｜CJS 与 ESM 双模块系统、`require(esm)` 同步互操作、编译缓存与 Startup Snapshot](./18-modules-cjs-esm-require-esm-snapshots.md) · [目录](./README.md) · 下一篇：[JS-20｜跨语言边界、WebAssembly 与生产排障｜Node-API（N-API）ABI 稳定性、HandleScope 陷阱与 V8 Fast API 零开销直调](./20-napi-v8-fast-api-native-addons.md)
