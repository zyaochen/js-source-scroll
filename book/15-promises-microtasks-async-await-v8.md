# JS-15｜异步微任务、libuv 事件循环与 Node.js 运行时｜Promise 状态机、Microtask Queue、async/await 零额外 Tick 与饥饿陷阱

> **一句话**：JavaScript 单线程高并发的调度心脏由两层微队列共同驱动——V8 以 56 B `JSPromise`、48 B `PromiseReaction` 单链表和 2 次幂 `MicrotaskQueue` 环形数组（最小容量 8）实现仅耗 1 个 Tick 的 `async/await`；而 Node.js `v26.15.1` 在 `processTicksAndRejections()` 里用 `do...while` 循环让 `process.nextTick()` 始终抢在 V8 微任务之前排干，一旦递归自生微任务就会彻底饿死 libuv 的 I/O 与 Timer 阶段。
>
> 🎯 **这篇解决什么问题**：看透 `JSPromise` 与 `PromiseReaction` 在 Torque 中的字节排布与链表反转顺序；搞懂 V8 7.2 之后 `async/await` 如何把 3 次微任务与 3 个 Promise 压成 1 次微任务且顺手拿到零开销异步栈；读懂 Node.js `task_queues.js:72-109` 为什么让 `nextTick` 永远压过 `Promise.then`；并掌握 `Promise.race` 不可退订内存泄漏（`nodejs/node#17469`）与微任务 I/O 饥饿的工程止血法。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中对象尺寸、3→1 Tick 节省量与 40,000 次 `nextTick` 阻塞 / 5,000 req/s `Promise.race` 泄漏算例均可通过配套脚本 `calc/15.py` 复算。

## 导读 · 先给结论

不少开发者把 `Promise.then`、`queueMicrotask`、`process.nextTick`、`setImmediate` 和 `setTimeout(fn, 0)` 笼统理解成「都是异步排队」，结果在线上频频踩中三类隐蔽故障：探针健康检查被微任务死循环饿死超时、长命信号对象反复参加 `Promise.race` 把老生代撑爆、或者未捕获拒绝在生产直接杀掉整个 Worker 进程。直接对照 Node.js `v26.15.1` 与 V8 14.6 源码，可以确立四条硬核规律：

- `JSPromise` 用 1 个复用槽位 + 31 位位域封装完整三态机：打开 `deps/v8/src/objects/js-promise.tq:5-36`，一个 64 位非压缩 `JSPromise` 占 56 B（40 B 含两宿主槽的对象头 + 8 B `reactions_or_result` + 8 B `flags` Smi），其中 `flags` 将 `status`（2 位）、`has_handler`（1 位）、`is_silent`（1 位）与 `async_task_id`（27 位）紧密压入 31 位；在 Pending 期间 `reactions_or_result` 挂着一条头插的 `PromiseReaction` 单链表（每个节点 48 B，含 `AsyncContextFrame` 透传槽），Settle 时先反转链表保证 FIFO 唤醒再覆写为结果值 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-promise.tq) [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/promise.tq)。
- 现代 V8 `async/await` 仅需 1 次微任务且零额外 `throwaway` Promise：经 2018 年 TC39 规范修订与 V8 7.2 改造（`v8.dev/blog/fast-async`），`await` 遇到原生 `JSPromise` 时直接复用而非二次包装，同时把 `PromiseReaction::promise_or_capability` 置为 `undefined`，将单次 `await` 从早期的 3 Tick / 3 个 Promise 压成 1 Tick / 1 个 Promise（64 位 Node.js 每次省 112 B 堆分配），并可沿 Reaction 链零运行时开销地逆推出异步调用栈 [[1]](https://v8.dev/blog/fast-async) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-resolve.tq) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-async-function-gen.cc)。
- Node.js `processTicksAndRejections` 决定了 `nextTick > Promise > libuv` 绝对优先级：`lib/internal/process/task_queues.js:72-109` 在每次 JS 回调返回 C++ 前循环排空 `FixedQueue` 里的全部 `process.nextTick` 回调，随后才调用 `runMicrotasks()` 排空 V8 `MicrotaskQueue` 环形缓冲区，且若微任务里又插入了新 `nextTick`，外层 `do...while` 会立刻回头继续排干——两者任何一方无限自我续接，都会把控制权彻底锁死，饿死 libuv 的 Poll、Timers 与 `setImmediate` [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.h) [[9]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/task_queues.js) [[13]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/fixed_queue.js)。
- Promise 天生缺乏退订原语，`Promise.race` 混入长命 Promise 必酿泄漏：因为 ECMAScript 规范没有提供 `removeReaction` / `unthen` 操作，高频请求每次与长命 `shutdownPromise` 做 `Promise.race` 都会永久追加 48 B `PromiseReaction` 与闭包（`nodejs/node#17469`），生产超时与取消控制应全面改用 `AbortController` / `AbortSignal.timeout()` [[14]](https://github.com/nodejs/node/issues/17469) [[20]](https://tc39.es/ecma262/#sec-promise-objects)。

![V8 异步微任务三代演进：3 Tick 包装到 1 Tick 零开销异步栈](assets/15-promises-microtasks-async-await-v8/fig-01.svg)

| 章节 | 核心机制 | 关键源码路径（Node.js `v26.15.1`） |
|---|---|---|
| 1. `JSPromise` 与 `PromiseReaction` 源码解剖 | 56 B / 48 B 内存布局、31 位 `flags`、头插反转 FIFO 与不可逆三态机 | `deps/v8/src/objects/{js-promise.tq,promise.tq}`、`builtins/promise-reaction-job.tq` |
| 2. `async/await` 1 Tick 革命与零开销异步栈 | 3→1 Tick 演进、`AsyncFunctionAwait` 直挂无壳 Reaction、异步栈逆推 | `deps/v8/src/builtins/{promise-resolve.tq,builtins-async-function-gen.cc}` |
| 3. `MicrotaskQueue` 环形队列与 Node.js 双轨排空 | `ring_buffer_`（最小容量 8 倍增）、`FixedQueue` 与 `processTicksAndRejections` | `execution/microtask-queue.{h,cc}`、`lib/internal/process/task_queues.js`、`src/node_task_queue.cc` |
| 4. 四种异步原语选型与 `unhandledRejection` | `nextTick` vs `queueMicrotask` vs `setImmediate` vs `setTimeout(0)` 与崩溃策略 | `lib/internal/process/promises.js`、`lib/internal/promise_hooks.js` |
| 5. 公开事故与微任务饥饿/泄漏算例 | `nodejs/node#17469`、`v8.dev/blog/fast-async`、`#37484`/`#51871`/`#5084` 与双模型算例 | GitHub / v8.dev / Node.js Docs / `calc/15.py` |
| 6. 异步微任务排障与治理 Runbook | 12 条面向微任务饥饿、Reaction 泄漏、超时取消与未捕获拒绝的实操清单 | `lib/internal/process/{task_queues.js,promises.js}` |

## 1. `JSPromise` 与 `PromiseReaction`：56 B 对象与单链表状态机

### 1.1 位级内存布局：用两槽承载三态、回调链与 `AsyncContextFrame`

打开 `deps/v8/src/objects/js-promise.tq:5-36` 与 `deps/v8/src/objects/promise.tq:35-44`，V8 把整套 Promise 异步机制做到了极致的紧凑 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-promise.tq) [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/promise.tq)：

- `JSPromise` 继承自 `JSObjectWithEmbedderSlots`（64 位非压缩模式下固定头 24 B 加 2 个宿主槽 16 B = 40 B），自身仅额外声明两个 8 B 槽位（总计 56 B）：
  - `reactions_or_result`：处于 `kPending` 时存放以 `Smi(0)` 结尾的 `PromiseReaction` 单向链表头；一旦敲定（Settled），立即被覆写为最终的 `value` 或 `reason`。
  - `flags`（31 位 `SmiTagged<JSPromiseFlags>`）：打包了 `status`（2 位：`kPending = 0`、`kFulfilled = 1`、`kRejected = 2`）、`has_handler`（1 位：是否已挂载 `.catch`/拒绝处理器）、`is_silent`（1 位：调试器静默标记）以及 `async_task_id`（27 位：异步任务追踪编号）。
- `PromiseReaction` 是一个无属性表开销的轻量 `Struct`（`Map` 头 8 B 加 5 个字段 = 48 B）：
  - `continuation_preserved_embedder_data`：启用 CPED 时原生保存当前 `AsyncContextFrame`，让 `AsyncLocalStorage` 跨 `.then`/`await` 自动透传而无需沉重的 `async_hooks` 回调 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/promise.tq)；
  - `next`：指向前一个挂入的 `PromiseReaction` 或 `Smi(0)`；
  - `reject_handler` 与 `fulfill_handler`：用户传入的回调闭包或 `undefined`；
  - `promise_or_capability`：指向下游子 `JSPromise`、自定义 `PromiseCapability`，或者在快速 `await` 路径下直接为 `undefined` [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/promise.tq)。

![JSPromise（56 B）与 PromiseReaction（48 B）位级结构与单链反转](assets/15-promises-microtasks-async-await-v8/fig-02.svg)

### 1.2 为什么头插法加结算反转能兼顾 O(1) 注册与 FIFO 规范

当一个 Pending 状态的 Promise 被连续调用三次 `p.then(f1); p.then(f2); p.then(f3);` 时，如果 V8 维护尾指针就得多占 8 B 内存，而从头遍历找尾则会退化成 O(N^2)。V8 的解法非常巧妙：每次 `.then()` 都是 O(1) 头插（链表呈现 `f3 -> f2 -> f1 -> 0`）；等到 `resolve(val)` 真正触发时（`promise-reaction-job.tq`），一次性原地反转单链表恢复 `f1 -> f2 -> f3`，再按顺序逐个封装为 `PromiseReactionJobTask` 推入 `MicrotaskQueue`，既保住 56 B 极限体积又 100% 严守 ECMAScript 先进先出（FIFO）唤醒顺序 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-reaction-job.tq) [[20]](https://tc39.es/ecma262/#sec-promise-objects)。

同时，`js-promise.tq:17-22` 的 `SetStatus` 用断言锁定了三态不可逆不变量：只有 `kPending` 可以跃迁至 `kFulfilled` 或 `kRejected`，之后任何重复 `resolve`/`reject` 调用都被静默丢弃。若是 `kRejected` 且 `has_handler == false`，V8 会把该 Promise 通知宿主（Node.js 经 `lib/internal/process/promises.js` 记入待检拒绝列表），直到本轮微任务检查点彻底排空仍无人挂 `.catch()` 时才触发 `unhandledRejection` [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-promise.tq) [[12]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/promises.js)。

![JSPromise 不可逆三态机与 unhandledRejection 延迟告警时机](assets/15-promises-microtasks-async-await-v8/fig-03.svg)

## 2. `async/await` 零额外 Tick 革命与零开销异步栈跟踪

### 2.1 从 3 Tick / 3 Promise 到 1 Tick / 1 Promise

2017 年 `async/await` 初登舞台时，不少性能压测发现它竟比等价的手写 `.then()` 链慢了一截。V8 团队在 2018 年《Faster async functions and promises》中完整揭示了根源 [[1]](https://v8.dev/blog/fast-async)：

- 早期 ES2017 规范要求 `await p` 无条件执行一次新建包装 `new Promise(r => r(p))`——哪怕 `p` 本身已经是一个标准原生 `Promise`，也会额外造出一个中间 Promise 并触发一次 `PromiseResolveThenableJob`（消耗 2 个微任务 Tick），再给内部 `PerformPromiseThen` 附带一个毫无用处的 `throwaway` Promise，使单次 `await` 耗费整整 3 个微任务 Tick 与 3 个 Promise 对象 [[1]](https://v8.dev/blog/fast-async)。
- 经 TC39 采纳规范修订（改用 `PromiseResolve` 语义：若 `p` 是未被篡改原型的原生 `Promise` 则直接返回自身）后，V8 在 `builtins-async-function-gen.cc` 与 `promise-resolve.tq` 中将 `AsyncFunctionAwait` 彻底轻量化：不再创建中间包装 Promise，也不再分配 `throwaway` Promise（把 `PromiseReaction::promise_or_capability` 置为 `undefined`），直接往目标原生 `p` 上挂一条指向生成器恢复桩的 `PromiseReaction` [[1]](https://v8.dev/blog/fast-async) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-resolve.tq) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-async-function-gen.cc)。
- 量化收益（见 `calc/15.py`）：每次 `await` 微任务跳转次数从 3 降为 1（减少 3 倍调度切换），64 位 Node.js 每次 `await` 少分配 2 个 56 B `JSPromise` 即节省 112 B 堆分配。

![async/await 演进对比：3 Microtask 旧路径 vs 现代 V8 1 Microtask 直达](assets/15-promises-microtasks-async-await-v8/fig-04.svg)

### 2.2 零开销异步栈跟踪（Zero-cost Async Stack Traces）

手写 `.then()` 链的传统痛点是：当深层异步回调抛出异常时，外层同步调用栈早已弹空，错误堆栈里只剩最内层孤零零的一帧，排查线上报错如同盲人摸象。

现代 V8 巧妙利用了 `async/await` 天然存在的对象链：挂起的 `async` 函数本身就保存在堆上的 `JSAsyncFunctionObject`（生成器对象）里，记录着精确的 `BytecodeOffset`；它等待的 `JSPromise` 的 `PromiseReaction` 链又反指回外层 `async` 函数的生成器对象。正常执行无异常时，V8 付出 0 字节、0 周期的额外记录成本；只有当 `new Error()` 真正被抛出并读取 `error.stack` 时，V8 才顺着这条现成的 `JSPromise -> PromiseReaction -> JSAsyncFunctionObject` 链逆向拼出完整的 `at async outer() -> at async inner()` 异步调用栈 [[1]](https://v8.dev/blog/fast-async)。因此，在 Node.js 生产代码中优先坚持 `async/await` 而非散装 `.then()`，同时赢得性能与可观测性双重红利。

## 3. `MicrotaskQueue` 环形队列与 Node.js `nextTick` 双轨排空

### 3.1 V8 `MicrotaskQueue`：2 次幂原生环形数组

V8 并不把微任务塞进托管 JS 数组（那样会给 GC 制造大量短命写入开销）。打开 `deps/v8/src/execution/microtask-queue.{h,cc}`，可以看到它是一块位于 C++ 堆上的连续原生指针环形数组 `Address* ring_buffer_` [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.cc)：

- 最小容量 `MicrotaskQueue::kMinimumCapacity = 8`（`microtask-queue.cc:32`），容量恒为 2 的幂次；
- 满队扩容直接翻倍 `capacity_ << 1`（`microtask-queue.cc:107`），排空后自动按需缩容；
- 入队与出队靠 `ring_buffer_[(start_ + i) & (capacity_ - 1)]` 纯位掩码寻址完成，并通过 CSA 汇编桩在 `PerformCheckpointInternal` 里紧循环连续消费，免去每条微任务反复进出 C++ 的边界税 [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.cc)。

### 3.2 Node.js `processTicksAndRejections()` 源码逐行解析

如果说 V8 `MicrotaskQueue` 遵循浏览器统一的 HTML/ECMA 标准，那么 Node.js 在其之上叠加的一层历史特权队列——`process.nextTick()`——正是无数面试题与线上饥饿事故的根源。直接阅读 Node.js `v26.15.1` 的 `lib/internal/process/task_queues.js:72-109` 与 `src/node_task_queue.cc` [[9]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/task_queues.js) [[10]](https://github.com/nodejs/node/blob/v26.15.1/src/node_task_queue.cc)：

```js
// lib/internal/process/task_queues.js:72-109 (Node.js v26.15.1)
function processTicksAndRejections() {
  let tock;
  do {
    while ((tock = queue.shift()) !== null) {
      const priorContextFrame = AsyncContextFrame.exchange(tock[async_context_frame]);
      ...
      callback(...);
      AsyncContextFrame.set(priorContextFrame);
    }
    runMicrotasks();
  } while (!queue.isEmpty() ||
           (hasRejectionToWarn() && processPromiseRejections()));
  setHasTickScheduled(false);
  setHasRejectionToWarn(false);
}
```

这 38 行代码把全部调度秘密摊在阳光下：

1. 内层 `while` 先把 `nextTick` 的 `FixedQueue`（`lib/internal/fixed_queue.js`，分块环形链表以规避数组 `shift()` O(N) 开销 [[13]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/fixed_queue.js)）彻底清空，期间每次回调前后都会交换并恢复 `AsyncContextFrame`；
2. 紧接着第 104 行才调用 `runMicrotasks()` 排空 V8 `MicrotaskQueue` 里的全部 `Promise.then` 与 `queueMicrotask` 回调；
3. 外层 `do...while`（第 105–106 行）立刻复查：如果刚才某个 `Promise.then` 里又调了 `process.nextTick()`，或者产生了需要处理的 `unhandledRejection`，循环绝不退出，立即回头重新跑完新一轮 `nextTick` + `runMicrotasks()`；
4. 只有三者全部彻底归零，控制权才会交还给下一篇要拆解的 libuv 事件循环（去检查新到达的 TCP 报文、文件回调、Timer 与 `setImmediate`） [[19]](https://nodejs.org/en/learn/asynchronous-work/event-loop-timers-and-nexttick)。

![V8 MicrotaskQueue 环形缓冲区与 Node.js processTicksAndRejections 双轨排空](assets/15-promises-microtasks-async-await-v8/fig-05.svg)

## 4. 四种异步调度原语选型与 `unhandledRejection` 生产策略

对比 Node.js 中最常见的四种异步延后工具，可以看到清晰的分工边界（详见下图） [[16]](https://github.com/nodejs/node/pull/37484) [[19]](https://nodejs.org/en/learn/asynchronous-work/event-loop-timers-and-nexttick)：

- 仅需「在当前同步栈之后、下一次 I/O 之前」做一次极短异步回调且希望与浏览器/Deno/Bun 行为一致时，优先使用标准的 `queueMicrotask()`；
- 需要将一批较大的循环、解析或递归回调切片执行、防止阻塞事件循环与健康检查时，必须使用 `setImmediate()`（落入 libuv Check 阶段，每批之间必让出事件循环处理已就绪的网络 I/O）；
- `process.nextTick()` 仅保留用于维护历史 Node.js 风格兼容（例如在构造函数返回后、用户挂载 `.on()` 之前触发同步错误事件），新业务代码应遵循 `nodejs/node#37484` 的官方指引避免滥用 [[16]](https://github.com/nodejs/node/pull/37484)；
- `setTimeout(fn, 0)` 在 Node.js 内部会被钳位为最少 1 ms 延迟，不应拿来当零延迟分片工具。

![四种异步调度 API 精确对比：nextTick、queueMicrotask、setImmediate 与 setTimeout(0)](assets/15-promises-microtasks-async-await-v8/fig-06.svg)

针对 `unhandledRejection`（`lib/internal/process/promises.js` 与 `lib/internal/promise_hooks.js`） [[11]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/promise_hooks.js) [[12]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/promises.js)，自 Node.js 15 起默认策略已从「仅打印警告」升级为 `throw`（未注册监听器时直接以非零状态码退出进程）。历史讨论（如 `nodejs/node#5084`）反复证实：默默吞掉未处理 Promise 拒绝会让并发服务处于半损坏、锁/连接泄漏的不可信状态；正确做法是在业务边界确保每条 Promise 链均有明确处理，并在顶层告警后受控重启 [[18]](https://github.com/nodejs/node/issues/5084)。

## 5. 典型故障与公开事故：`Promise.race` 泄漏、微任务饥饿演进与量化模型

### 5.1 【公开事故】Node.js `Promise.race` 与长命 Promise 组合引发 Reaction 链无限泄漏（`nodejs/node#17469`，2017–长期）

`nodejs/node#17469`（`Memory leak in Promise.race with long-lived promise`）是 JavaScript 异步生态中最经典、也最常在生产死灰复燃的规范级陷阱之一 [[14]](https://github.com/nodejs/node/issues/17469)。

- 根因链条：不少服务端代码为了支持优雅停机或全局取消，会在进程启动时创建一个常驻 `Pending` 态的 `shutdownPromise`，随后在每个 HTTP 请求或消息消费循环中写 `await Promise.race([handleTask(), shutdownPromise])`。`Promise.race` 底层会调用 `shutdownPromise.then(resolve, reject)`，向这个常驻 Promise 的 `reactions_or_result` 单链表头插一个全新的 `PromiseReaction` 及派生闭包。由于 ECMAScript 规范没有提供任何退订（`unthen`）机制，即便 `handleTask()` 毫秒级完成，挂在 `shutdownPromise` 上的节点与闭包也永远无法摘除 [[14]](https://github.com/nodejs/node/issues/17469) [[20]](https://tc39.es/ecma262/#sec-promise-objects)。
- 根治手段：用可显式注销的 `AbortController` / `AbortSignal` 替代长命 `Promise.race`（在 `finally` 中 `signal.removeEventListener('abort', onAbort)`），对单次超时则直接使用 `AbortSignal.timeout(ms)` 或在 `.finally()` 中清理 `setTimeout`。

![nodejs/node#17469 复盘：长命信号 Promise 反复参与 Promise.race 引发 Reaction 链 OOM](assets/15-promises-microtasks-async-await-v8/fig-07.svg)

### 5.2 【公开事故】V8 `async/await` 3→1 微任务改造与异步栈破局（V8 官方复盘，2018）

2018 年 11 月，V8 团队发布《Faster async functions and promises》，系统复盘了早期 ES2017 `async/await` 在高频异步基准中落后手写 Promise 链的根源 [[1]](https://v8.dev/blog/fast-async)。

- 问题与转折：早期每次 `await` 强制创建额外包装 Promise 与 throwaway Promise 并穿行 3 次微任务检查点，不仅徒增新生代分配，还让异步微基准性能劣于传统写法；同时生产排障中 Promise 链堆栈断裂导致排障困难。
- 落地收益：推动 TC39 修订规范并随 V8 7.2 推出单微任务快速路径与零开销异步栈跟踪后，`async/await` 全面追平乃至反超手写 `.then()` 链，且在零稳态性能损失下恢复了完整跨 `await` 错误堆栈，奠定了现代 Node.js 异步编程基石 [[1]](https://v8.dev/blog/fast-async)。

### 5.3 【公开记录】Node.js `process.nextTick` 排空语义演变与 I/O 饥饿警示（`nodejs/node#37484` / `#51871`，2021–2024）

Node.js 官方 API 规范与核心仓库的两组变更记录了 `process.nextTick` 饥饿问题的治理脉络 [[15]](https://nodejs.org/api/process.html#processnexttickcallback-args) [[16]](https://github.com/nodejs/node/pull/37484) [[17]](https://github.com/nodejs/node/issues/51871)：

- 语义与风险定义（Node.js `process.nextTick` API 文档）：Node.js 将 `nextTick` 队列定义为「在当前操作完成后、事件循环继续前立即排空」，在提供极低延迟的同时，官方文档明确警示递归调用 `process.nextTick()` 会阻止事件循环进入 `poll` 阶段，从而饿死底层 I/O [[15]](https://nodejs.org/api/process.html#processnexttickcallback-args)。
- 官方推荐转向（`#37484`，2021 & `#51871`，2024）：随着跨端库与高并发服务因混用 `nextTick` 触发事件循环阻塞与顺序困惑，Node.js 通过 PR `#37484` 修订官方文档，推荐优先选用标准 `queueMicrotask()`（跨运行时语义统一）或 `setImmediate()`（避免饿死 I/O），并在 `#51871` 持续澄清微任务与 tick 边界 [[16]](https://github.com/nodejs/node/pull/37484) [[17]](https://github.com/nodejs/node/issues/51871)。

### 5.4 【示意】微任务饥饿与 `Promise.race` 泄漏双模型算例

以下两组模型均按 Node.js `v26.15.1` 64 位非压缩对象布局构造，数字为算例（完整计算见 `calc/15.py`）：

- 模型 A（递归 `nextTick` 饿死事件循环）：某批处理逻辑单次回调耗时 5 us，因采用递归 `process.nextTick()` 连续处理 40,000 条消息，整条 `processTicksAndRejections()` 循环被死锁整整 `40,000 × 5 us = 200.0 ms`，期间所有新接入 TCP 请求与 `/healthz` 探针全部卡在内核缓冲；改为每 200 条通过 `setImmediate()` 切片一次后，单轮最大事件循环阻塞骤降至 1.0 ms（尾延迟改善 200 倍）。
- 模型 B（长命信号 `Promise.race` 泄漏）：某 5,000 req/s 的网关每请求调用 `Promise.race([work(), shutdownPromise])`，每次在 `shutdownPromise` 上滞留 1 个 48 B `PromiseReaction` 加约 192 B 闭包与能力对象（合计 240 B），则净泄漏速率为：

$$
R_{\text{race}} = 5{,}000 \times 240\text{ B/s} = 1{,}171.9\text{ KiB/s} \approx 68.66\text{ MiB/min} \approx 4.02\text{ GiB/h}
$$

仅需 1 小时，这单个 Pending Promise 上就会挂满 18,000,000 个无法回收的 `PromiseReaction` 节点直奔 OOM；改用 `AbortSignal` 并在 `finally` 注销后，累积残留降至 0 B。

![【示意】微任务饥饿与 Promise.race 泄漏双模型对比（calc/15.py）](assets/15-promises-microtasks-async-await-v8/fig-08.svg)

## 6. 异步微任务排障与治理 Runbook

在线上服务出现 Event Loop Delay 尖峰、微任务堆积或未捕获 Promise 退出时，按以下 12 条清单逐项核查：

![线上遭遇事件循环卡死、Promise 泄漏或 unhandledRejection 崩溃时的排障决策树](assets/15-promises-microtasks-async-await-v8/fig-09.svg)

- [ ] 持续接入 `perf_hooks.monitorEventLoopDelay({ resolution: 20 })` 上报事件循环 P99 延迟：一旦发现 CPU 未满或单核飙高且 Event Loop Delay 突破 50–100 ms，立刻采集 CPU Profile 检查是否大片耗时落在 `processTicksAndRejections` 与 `runMicrotasks` [[9]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/task_queues.js)。
- [ ] 严禁在递归循环、流数据分块或批量队列消费中使用 `process.nextTick()` 或无界 `Promise.resolve().then()` 链：大批量异步切片统一使用 `setImmediate()` 并在每批（如 1–5 ms 或 100–500 条）后交还事件循环，放行 libuv I/O 与健康探针 [[16]](https://github.com/nodejs/node/pull/37484)。
- [ ] 全面审查代码库中的 `Promise.race` / `Promise.any` 调用：禁止把生命周期短于进程的对象与长命/永不 settle 的 Promise 一起 `race`；超时控制改用 `AbortSignal.timeout(ms)`，优雅停机取消改用 `AbortController` 并在 `finally` 中 `removeEventListener` [[14]](https://github.com/nodejs/node/issues/17469)。
- [ ] 排查 `Promise.race([req, delay(ms)])` 是否遗漏 `clearTimeout`：若保留手写超时包装，必须在 `.finally(() => clearTimeout(timer))` 中立刻销毁定时器，避免失败分支把整个请求上下文滞留到超时结束。
- [ ] 新代码优先用 `async/await` 替代手写 `.then()` 链：在现代 V8 中不仅享受 1 Tick 零额外 Promise 性能，还能免费获得零稳态开销的完整异步异常调用栈，大幅缩短线上故障定位时间 [[1]](https://v8.dev/blog/fast-async)。
- [ ] 避免在热路径中构造自定义非原生 `thenable` 对象（仅含 `.then` 方法的普通对象）：`await` 原生 `JSPromise` 仅需 1 个 Tick，而 `await` 自定义 `thenable` 仍会回退慢路径触发额外 `PromiseResolveThenableJob` 分配与调度 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-resolve.tq)。
- [ ] 切忌在 `async` 函数外「先创建并发 Promise、后 `await`」时漏处理早先拒绝的分支：例如 `const p1 = f1(); const p2 = f2(); await p1; await p2;` 中若 `p2` 在 `p1` 结束前就 reject，会先于 `await p2` 触发 `unhandledRejection`；并发请求统一用 `Promise.all([f1(), f2()])` 或 `Promise.allSettled([...])` 收口。
- [ ] 禁止用空监听器 `process.on('unhandledRejection', () => {})` 吞掉未捕获拒绝：保持默认 `throw` 行为或在监听器中记录完整结构化日志、触发告警并执行优雅摘流重启 [[12]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/promises.js) [[18]](https://github.com/nodejs/node/issues/5084)。
- [ ] 在测试与 CI 环境启用 `--unhandled-rejections=strict`：把任何延迟挂载或漏挂 `.catch()` 的隐患直接升级为测试失败，避免潜伏到生产才引发突发重启。
- [ ] 警惕在同步初始化路径中混用 `process.nextTick` 与 `Promise.then` 造成执行顺序反转：排查跨库回调乱序 bug 时，对照 `task_queues.js:72-109` 确认是否有某方使用了 `nextTick` 抢跑在 `Promise` 微任务之前 [[9]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/task_queues.js)。
- [ ] 对高并发 `Promise.all` 列表施加并发度上限（如信号量 / `p-limit`）：一次性把 10 万条任务全塞进 `Promise.all` 会瞬间在堆上生成数十万个 `JSPromise`、`PromiseReaction` 与挂起连接，既冲爆老生代又可能打垮下游。
- [ ] 遇到怀疑 Promise 链泄漏时，在 Heap Snapshot 中按构造函数直接过滤 `PromiseReaction` 与 `JSPromise`：若某单个 `Pending` `JSPromise` 的 Retained Size 异常巨大且挂着成千上万级 `next` 链，基本可直接锁定未退订 `Promise.race` 或永不触发的全局等待锁 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/promise.tq) [[14]](https://github.com/nodejs/node/issues/17469)。

## 延伸阅读

- [JS-14｜Oilpan（CppHeap）跨 C++/JS 统一追踪、ExternalMemory 与闭包/定时泄漏治理](./14-oilpan-cppheap-external-memory-leaks.md)：回顾 `AsyncContextFrame` 如何通过本文 `PromiseReaction::continuation_preserved_embedder_data` 跨微任务传播，以及定时器泄漏如何连带钉死 ALS 上下文。
- [JS-16｜libuv 事件循环六阶段、`epoll`/`kqueue`/`io_uring` 与 `UV_THREADPOOL_SIZE` 阻塞治理](./16-libuv-event-loop-epoll-kqueue-threadpool.md)：接续追踪 `processTicksAndRejections()` 退出交出控制权后，libuv 如何在 Timers / Pending / Poll / Check / Close 六阶段调度 I/O 与 `setImmediate`。
- [JS-17｜Node.js Buffer 8 KiB Slab 池、Streams 背压协议、WebStreams 与 Undici 连接池](./17-nodejs-buffer-streams-backpressure-undici.md)：看清异步流式消费中 `for await...of` 的微任务往返开销与经典背压协议。

## 参考文献

[1] V8 Team. Faster async functions and promises (2018) [https://v8.dev/blog/fast-async](https://v8.dev/blog/fast-async)

[2] Node.js / V8 Contributors. deps/v8/src/objects/js-promise.tq (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-promise.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-promise.tq)

[3] Node.js / V8 Contributors. deps/v8/src/objects/promise.tq (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/promise.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/promise.tq)

[4] Node.js / V8 Contributors. deps/v8/src/builtins/promise-reaction-job.tq (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-reaction-job.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-reaction-job.tq)

[5] Node.js / V8 Contributors. deps/v8/src/builtins/promise-resolve.tq (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-resolve.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/promise-resolve.tq)

[6] Node.js / V8 Contributors. deps/v8/src/builtins/builtins-async-function-gen.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-async-function-gen.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-async-function-gen.cc)

[7] Node.js / V8 Contributors. deps/v8/src/execution/microtask-queue.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.h)

[8] Node.js / V8 Contributors. deps/v8/src/execution/microtask-queue.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/microtask-queue.cc)

[9] Node.js Contributors. lib/internal/process/task_queues.js (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/task_queues.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/task_queues.js)

[10] Node.js Contributors. src/node_task_queue.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_task_queue.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_task_queue.cc)

[11] Node.js Contributors. lib/internal/promise_hooks.js (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/promise_hooks.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/promise_hooks.js)

[12] Node.js Contributors. lib/internal/process/promises.js (Node.js v26.15.1, unhandledRejection handling) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/promises.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/process/promises.js)

[13] Node.js Contributors. lib/internal/fixed_queue.js (Node.js v26.15.1, nextTick FixedQueue) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/fixed_queue.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/fixed_queue.js)

[14] Node.js Core. Memory leak in Promise.race with long-lived promise (nodejs/node#17469) (2017) [https://github.com/nodejs/node/issues/17469](https://github.com/nodejs/node/issues/17469)

[15] Node.js API Documentation. `process.nextTick(callback[, ...args])` — Queue Draining & I/O Starvation Warning (2026) [https://nodejs.org/api/process.html#processnexttickcallback-args](https://nodejs.org/api/process.html#processnexttickcallback-args)

[16] Node.js Core. doc: recommend queueMicrotask over process.nextTick (nodejs/node#37484) (2021) [https://github.com/nodejs/node/pull/37484](https://github.com/nodejs/node/pull/37484)

[17] Node.js Core. Clarify nextTick queue draining semantics (nodejs/node#51871) (2024) [https://github.com/nodejs/node/issues/51871](https://github.com/nodejs/node/issues/51871)

[18] Node.js Core. unhandledRejection stack trace and postmortem debugging (nodejs/node#5084) (2016) [https://github.com/nodejs/node/issues/5084](https://github.com/nodejs/node/issues/5084)

[19] Node.js Documentation. Event Loop, Timers, and process.nextTick() (2026) [https://nodejs.org/en/learn/asynchronous-work/event-loop-timers-and-nexttick](https://nodejs.org/en/learn/asynchronous-work/event-loop-timers-and-nexttick)

[20] TC39. ECMA-262 Promise Objects & Job Queues Specification (2026) [https://tc39.es/ecma262/#sec-promise-objects](https://tc39.es/ecma262/#sec-promise-objects)

---

上一篇：[JS-14｜Orinoco 并发垃圾回收与堆治理｜Oilpan（CppHeap）跨 C++/JS 统一追踪、ExternalMemory 与闭包/定时泄漏治理](./14-oilpan-cppheap-external-memory-leaks.md) · [目录](./README.md) · 下一篇：[JS-16｜异步微任务、libuv 事件循环与 Node.js 运行时｜libuv 事件循环六阶段、`epoll`/`kqueue`/`io_uring` 与 `UV_THREADPOOL_SIZE` 阻塞治理](./16-libuv-event-loop-epoll-kqueue-threadpool.md)
