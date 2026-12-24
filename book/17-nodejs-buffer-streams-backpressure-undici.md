# JS-17｜异步微任务、libuv 事件循环与 Node.js 运行时｜Node.js Buffer 8 KiB 池、Streams/Web Streams 背压机制与 HTTP/Undici 连接治理

> **一句话**：很多资料仍停留在「Buffer 8 KiB 池 + Stream 16 KiB 水位」的旧印象里，但 Node.js `v26.15.1` LTS 已经把两道水位双双抬高至 64 KiB——`Buffer.poolSize` 经 `#63597` 升至 64 KiB（64 B 缓存行对齐，半池门槛 32 KiB），Linux/macOS 流默认 `highWaterMark` 经 `#52037` 升至 64 KiB，同时内置 Undici `8.14.1` 默认开启 `allowH2` 与 300 s 超时；吞吐大涨的另一面，是小切片钉池放大至 4,096x、万级双工流缓冲涨至 4 倍，以及未消费 `fetch()` 响应体悄悄锁死连接池。
>
> 🎯 **这篇解决什么问题**：直读 `lib/buffer.js:188-584` 厘清 `alloc` / `allocUnsafe` / `from(str)` / `allocUnsafeSlow` 四条分配路径与 64 KiB slab 驻留放大算术；拆透 Node.js Streams 与 WHATWG Web Streams 的背压状态机差异及互转适配器开销；对照 Undici `8.14.1` `client.js` 默认超时与 `allowH2` 策略，结合 `nodejs/node#63597`、`CVE-2024-24750` / `undici#3895` 与 `undici#3433` 三起公开事件，给出完整的堆外内存与出站连接治理 Runbook。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 Undici `8.14.1`）。文中 8 KiB→64 KiB 驻留放大、10,000 条双工流缓冲上限与无背压 2.7 GiB 积压算例均可通过配套脚本 `calc/17.py` 复算。

## 导读 · 先给结论

- 默认池大小已经改朝换代：Node.js 沿用十余年的 `Buffer.poolSize = 8 * 1024`（8 KiB）已于 Node.js `v26.3.0`（`nodejs/node#63597`）正式上调为 `64 * 1024`（64 KiB），且底层通过 `createUnsafeAlignedBuffer(poolSize, 64)` 做 64 B CPU 缓存行对齐并标记 `markAsUntransferable(allocPool)` [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)[[13]](https://github.com/nodejs/node/pull/63597)。半池门槛 `Buffer.poolSize >>> 1` 同步从 4 KiB 扩至 32 KiB，一条 16 B 长命池化切片最坏钉死整块 64 KiB slab——放大倍数从 512x 跃升到 4,096x。
- 四条 Buffer 原语泾渭分明：`Buffer.alloc(n)` 永不走池且全零填充；`Buffer.allocUnsafe(n)`、`Buffer.from(str)`（`fromStringFast`）与 `Buffer.from(arrayLike)` 在尺寸 `< 32 KiB` 时全部从共享池切片；只有 `Buffer.allocUnsafeSlow(n)`（支持 `O_DIRECT` 对齐）始终独立分配 `BackingStore` [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)[[2]](https://github.com/nodejs/node/blob/v26.15.1/src/node_buffer.cc)[[19]](https://nodejs.org/api/buffer.html)。
- 流默认水位同样翻倍到 4 倍：`lib/internal/streams/state.js:12`（`nodejs/node#52037`）将 Linux/macOS 的 `defaultHighWaterMarkBytes` 从 16 KiB 提到 64 KiB（Windows 保持 16 KiB，对象模式保持 16）[[3]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/state.js)[[14]](https://github.com/nodejs/node/pull/52037)。`highWaterMark` 只是软水位信号而非硬上限：无视 `writable.write() === false` 会让 100 MB/s 生产者对 10 MB/s 消费者在 30 秒内堆出 2,700 MiB 堆外内存；生产一律使用 `stream.pipeline()` 替代老式 `.pipe()` [[5]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/writable.js)[[6]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/pipeline.js)[[20]](https://nodejs.org/en/learn/modules/backpressuring-in-streams)。
- Node Streams 与 Web Streams 切忌频繁桥接：Node Streams 回调直传 Buffer 零额外 Promise，而 WHATWG `ReadableStream` 每 chunk 分配一个 `Promise<{value, done}>`；通过 `Stream.toWeb` / `fromWeb` 跨界互转会在中间套上双层队列与微任务跳转 [[7]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/readablestream.js)[[8]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/adapters.js)[[21]](https://nodejs.org/api/webstreams.html)。
- Node.js `v26.15.1` 内置 Undici `8.14.1` 的三大默认陷阱：`headersTimeout` 与 `bodyTimeout` 默认均高达 `300e3`（300 秒）、`allowH2` 默认开启（`allowH2 !== false`），且任何 `fetch()` 分支若不消费也不 `await res.body?.cancel()`，都会把底层 socket 钉死在连接池里直到超时或 RSS 泄漏 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js)[[15]](https://github.com/nodejs/undici/security/advisories/GHSA-9f24-jqhm-jfcw)[[16]](https://github.com/nodejs/undici/issues/3895)[[18]](https://github.com/nodejs/undici/issues/3433)。

---

## 1. Buffer 分配池源码：从 8 KiB 到 64 KiB 的演进与驻留放大

在 V8 内存模型里，Node.js 的 `Buffer` 本质上是 `Uint8Array` 的子类（`ObjectSetPrototypeOf(Buffer, Uint8Array)`），其底层字节由 C++ 堆外 `v8::BackingStore` 承载（见 [JS-03](03-elements-kinds-arrays-typedarrays.md) 与 [JS-14](14-oilpan-cppheap-external-memory-leaks.md)）[[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)[[2]](https://github.com/nodejs/node/blob/v26.15.1/src/node_buffer.cc)。如果每一次 32 B 的协议头、HMAC 摘要或 UTF-8 短串编码都要跨越 JS/C++ 边界向操作系统 `malloc` 一块新的 `ArrayBuffer`，分配与释放开销会直接拖垮高并发网关。

为此，Node.js 在 `lib/buffer.js` 里自早期版本起就内置了一座单线程 Bump-Pointer Slab 池。但许多团队升级到 Node.js 26 后，并没有意识到这座池子已经完成了一次关键扩容。翻开 `v26.15.1` 的 `lib/buffer.js:185-219` [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)：

```js
// lib/buffer.js:185-219 (Node.js v26.15.1)
// Slices handed out of the pool are 8 byte aligned relative to the start of the
// pool, so aligning the pool itself to a cache line keeps them from straddling
// one more cache line than their size requires.
const kPoolAlignment = 64;

Buffer.poolSize = 64 * 1024;
let poolSize, poolOffset, poolBase, allocPool, allocBuffer;

function createPool() {
  poolSize = Buffer.poolSize;
  allocBuffer = createUnsafeAlignedBuffer(poolSize, kPoolAlignment);
  allocPool = allocBuffer.buffer;
  poolBase = TypedArrayPrototypeGetByteOffset(allocBuffer);
  markAsUntransferable(allocPool);
  poolOffset = 0;
}

function alignPool() {
  if (poolOffset & 0x7) {
    poolOffset |= 0x7;
    poolOffset++;
  }
}
```

再对照 `allocate(size)`（`lib/buffer.js:519-532`）与 `fromStringFast(string, ops)`（`lib/buffer.js:553-578`）[[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)：

```js
// lib/buffer.js:519-532
function allocate(size) {
  if (size <= 0) return new FastBuffer();
  if (size < (Buffer.poolSize >>> 1)) {
    if (size > (poolSize - poolOffset))
      createPool();
    const b = new FastBuffer(allocPool, poolBase + poolOffset, size);
    poolOffset += size;
    alignPool();
    return b;
  }
  return createUnsafeBuffer(size);
}
```

这短短几十行代码把 Buffer 池的全部工作细节摊在桌面上了：

1. 64 B 缓存行起始对齐 + 8 B 切片对齐：`createPool()` 刻意多分配几十字节把 `poolBase` 对齐到 `kPoolAlignment = 64` 字节边界（CPU L1 缓存行大小），随后每次切片后由 `alignPool()` 把 `poolOffset` 向上对齐到 8 字节倍数，防止 64 位整数读写跨越多余缓存行 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)。
2. 禁止跨线程转移（`markAsUntransferable(allocPool)`）：整块 `allocPool` 被打上不可转移标记，所以把池化 `Buffer` 的 `.buffer` 传给 `worker.postMessage(buf.buffer, [buf.buffer])` 会直接报错——否则一条切片被 transfer 掉会把同池里其他毫不相干的 Buffer 一起 detach 致死 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)。
3. 半池门槛 `size < (Buffer.poolSize >>> 1)`：旧版 8 KiB 池下只有 `< 4 KiB` 的分配会走池；在 Node.js `v26.3.0`（`nodejs/node#63597`）之后，所有 `< 32 KiB` 的 `Buffer.allocUnsafe(size)`、`Buffer.from(str)` 与 `Buffer.from(arrayLike)` 都会从 64 KiB `allocPool` 中切片 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)[[13]](https://github.com/nodejs/node/pull/63597)。
4. 切分零回收、换池不还旧：只要 `size > (poolSize - poolOffset)`，旧池尾部剩余空间直接丢弃并重新 `createPool()`；而整块旧 `allocPool`（64 KiB 的 `ArrayBuffer`）的生命周期与其中活得最久的那一个切片完全绑定——只要还有哪怕 1 个 16 B 的 `FastBuffer` 被长期缓存持有，其余 65,520 B 永远无法归还操作系统。

![Node.js Buffer Slab 分配池演变与 64 B 缓存行对齐布局（buffer.js:188-203）](assets/17-nodejs-buffer-streams-backpressure-undici/fig-01.svg)
*图 17-01：Node.js v26.15.1 `createPool()` 的 64 KiB 对齐布局与单切片驻留整块 slab 的内存关系（来源：`lib/buffer.js:188-203,519-532`）。*

### 1.1 四条分配原语的完整语义对照

线上之所以频发两类 Buffer 事故——「把旧内存脏数据发给客户端造成信息泄漏」与「几百 KB 缓存吃掉几百 MB RSS」——几乎都源于混用了 `lib/buffer.js:455-584` 里的四个原语 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)[[19]](https://nodejs.org/api/buffer.html)：

![Buffer 四种分配原语的池化策略、清零安全与内存驻留对比](assets/17-nodejs-buffer-streams-backpressure-undici/fig-02.svg)
*图 17-02：`Buffer.alloc`、`allocUnsafe`、`from(str)` 与 `allocUnsafeSlow` 的池化条件、清零保证与典型生产风险。*

最容易被忽视的恰恰是 `Buffer.from(str)`：许多开发者知道 `Buffer.allocUnsafe` 会走池，却以为 `Buffer.from('session-key-123')` 安全无害。实际上 `fromStringFast`（`lib/buffer.js:553-578`）会先拿 `string.length * 4` 估算最大 UTF-8 字节数，只要低于 `32 KiB` 就直接写入共享 `allocBuffer` 并返回指向 `allocPool` 的视图 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)。若业务把每秒请求里解析出的一个 16 B Token 用 `Buffer.from(token)` 转存进长期 LRU 缓存，而每一条恰好落在不同的 64 KiB 池块里，10,000 条实际数据仅 156.2 KiB 的缓存最坏会钉死 625.0 MiB 堆外内存（`calc/17.py` 验算：旧 8 KiB 池最坏 78.1 MiB，64 KiB 池直接放大 8 倍至 625.0 MiB）。解绑方法极其简单：存入长命缓存前，改用 `Buffer.allocUnsafeSlow(len)` 拷贝，或显式 `Buffer.alloc(len)` + `buf.copy()`，或者调用 `Uint8Array.prototype.slice.call(buf)` 切出独立 `ArrayBuffer`。

### 1.2 【公开演进】`nodejs/node#63597`（v26.3.0）：为什么把沿用十余年的 8 KiB 池提到 64 KiB

2026 年 5 月提交、随 Node.js `v26.3.0` 发布的 `nodejs/node#63597`（`buffer: increase Buffer.poolSize default to 64 KiB`）把默认 `Buffer.poolSize` 从 8,192 字节一步拉高到 65,536 字节 [[13]](https://github.com/nodejs/node/pull/63597)。驱动这次改动的工程背景非常现实：在现代 JSON/HTTP/TLS/Protobuf 服务中，单次序列化和网络帧普遍在 4–16 KiB 区间，旧 8 KiB 池的 4 KiB 半池门槛让绝大多数真实报文根本进不了池，每次都退化成独立 C++ `BackingStore` 分配；拉高到 64 KiB 后，32 KiB 以下的短命编码几乎全量命中 Bump-Pointer 池，同时把换池频率压低到原来的 1/8 [[13]](https://github.com/nodejs/node/pull/63597)。

但正如 PR 讨论与发布说明所提示的，这是一次典型的吞吐与尾部驻留权衡：短命流式负载立竿见影降 CPU，而过去靠 8 KiB 小池侥幸没爆内存的「长命缓存持有池化切片」代码，升级 Node.js 26 后会突然看到 `process.memoryUsage().arrayBuffers` 放大最多 8 倍。

---

## 2. Node.js Streams 与 WHATWG Web Streams 的背压状态机

如果说 Buffer 决定了单块字节怎么落地，那么 Streams 就决定了上游生产速度远超下游消费速度时，内存是稳在几十 KiB 还是 30 秒冲爆 2.7 GiB。

### 2.1 `highWaterMark` 扩容至 64 KiB 与背压的真实闭环

打开 `lib/internal/streams/state.js:12-13`（Node.js `v26.15.1`）[[3]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/state.js)：

```js
// lib/internal/streams/state.js:12-13
let defaultHighWaterMarkBytes = process.platform === 'win32' ? 16 * 1024 : 64 * 1024;
let defaultHighWaterMarkObjectMode = 16;
```

自 Node.js 22 起（`nodejs/node#52037`），Linux 与 macOS 上所有字节流的默认高水位 `highWaterMark` 已从经典教程里的 16 KiB 提高到了 64 KiB（Windows 因底层句柄与分页特征保持 16 KiB，对象模式保持 16 个对象）[[3]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/state.js)[[14]](https://github.com/nodejs/node/pull/52037)。开发者既可以通过 `stream.setDefaultHighWaterMark(false, 16 * 1024)` 进程级覆写，也可以在单条流构造函数里单独传 `highWaterMark`。

理解背压必须牢记一条基本原则：`highWaterMark` 是礼貌的交通灯（软水位），不是拦车桩（硬上限） [[5]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/writable.js)[[20]](https://nodejs.org/en/learn/modules/backpressuring-in-streams)。当调用方往 `Writable` 流写入数据时，`lib/internal/streams/writable.js` 会把未落盘/未发出的字节累计进 `state.length`：

1. 只要 `state.length < highWaterMark`，`writable.write(chunk)` 返回 `true`，表示缓冲区充裕，上游可以继续推送。
2. 一旦 `state.length >= highWaterMark`，`writable.write(chunk)` 依然会接下这块数据，但返回值变为 `false`——同时把内部 `needDrain` 标志置为 `true`。
3. 守规矩的生产者收到 `false` 后必须立即调用上游 `readable.pause()`（或暂停异步迭代器拉取），等待 `Writable` 把内核发送队列排空、触发 `'drain'` 事件后再 `resume()` 继续写入。
4. 反例：如果业务代码写了个 `for` 循环无视 `write()` 返回值一路猛塞（例如从本地 NVMe 以 100 MB/s 读大文件发给仅 10 MB/s 带宽的慢客户端），每 1 秒就会净积压 90 MiB，短短 30 秒就在 `Writable` 内部链表里堆出 2,700 MiB 堆外 Buffer，直接触发 Linux OOMKill（见 `calc/17.py`）。

![Node.js Writable/Readable 背压状态机与 drain 闭环](assets/17-nodejs-buffer-streams-backpressure-undici/fig-03.svg)
*图 17-03：`Writable` `write() === false` 到 `'drain'` 的完整背压闭环，以及无视返回值时的内存爆仓分支（来源：`writable.js`、`pipeline.js`）。*

### 2.2 为什么生产代码必须用 `stream.pipeline()` 彻底淘汰 `.pipe()`

老式 `readable.pipe(transform).pipe(writable)` 虽然能自动处理 `write() === false` 与 `'drain'` 背压，却藏着一个声名狼藉的资源泄漏坑：当下游 `writable`（比如客户端中途断开 TCP 连接）提前触发 `'error'` 或 `'close'` 时，`.pipe()` 不会自动销毁上游 `readable` 与中间 `transform`。如果上游是一个打开的磁盘文件描述符或数据库游标，这些句柄就会一直泄漏直到打满 `EMFILE` 文件描述符上限。

Node.js 核心提供的 `stream.pipeline(src, tx, dst, cb)`（或 `node:stream/promises` 中的 `await pipeline(src, tx, dst)`，源码见 `lib/internal/streams/pipeline.js`）会在任意一环报错、提前关闭或传入 `AbortSignal` 取消时，自动按序 `destroy()` 整条管道里的全部流并统一回收错误 [[6]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/pipeline.js)。在现代 Node.js 代码库里，除极少数刻意保持目标流打开（`{ end: false }`）的多路复用场景外，应一律用 `pipeline()` 取代 `.pipe()`。

### 2.3 Node.js Streams vs WHATWG Web Streams：模型差异与桥接代价

随着 `globalThis.fetch`（Undici）成为标准一等公民，很多 Node.js 服务开始同时触碰两套流体系：传统的 `node:stream`（`Readable`/`Writable`/`Transform`）与 WHATWG 标准的 `node:stream/web`（`ReadableStream`/`WritableStream`/`TransformStream`）[[4]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/readable.js)[[7]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/readablestream.js)[[21]](https://nodejs.org/api/webstreams.html)。两者在底层执行模型上的差距远不止 API 名字不同：

![Node.js Streams vs WHATWG Web Streams 架构与开销对比](assets/17-nodejs-buffer-streams-backpressure-undici/fig-04.svg)
*图 17-04：Node.js Streams 与 WHATWG Web Streams 在水位策略、背压原语、每块分配开销与互转成本上的横向对比。*

在 `lib/internal/webstreams/readablestream.js` 中，Web Streams 严格遵守 WHATWG 规范的「拉取 + Promise」模型：消费者每次调用 `reader.read()` 都必须分配并返回一个新的 `Promise<{ value, done }>`，控制器则用 `controller.desiredSize = highWaterMark - queueTotalSize` 向底层源反馈剩余配额 [[7]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/readablestream.js)。这套模型语义清晰、跨浏览器/Cloudflare Workers/Deno/Node 通用，但每传输一个 chunk 都要经过 Promise 分配与微任务队列调度；在 10 Gbps 级大文件代理或密集压缩场景下，CPU 与小对象 GC 压力显著高于事件直传的 Node Streams。

更糟糕的是在热路径上反复用 `Readable.fromWeb(res.body)` 或 `Readable.toWeb(fsStream)` 来回倒腾：`lib/internal/webstreams/adapters.js` 必须维护双边状态机、错误转换与背压翻译队列 [[8]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/adapters.js)。工程上应尽量让整条链路停留在单一流生态——纯 Node 高吞吐网关优先直连 `undici.request()` / `undici.stream()`（直接产出 Node Readable/Writable，完全跳过 Web `ReadableStream` 包装），只有需要跨运行时兼容的通用库才全程采用 Web Streams。

### 2.4 定量算术：升级 Node 26 后的三笔内存对比

利用 `calc/17.py` 把 64 KiB Buffer 池、64 KiB 默认流 HWM 与背压断裂三组数字摆在一起对比，就能看懂为什么某些服务升级到 Node 22/26 后、业务代码一行未动，容器 RSS 基线却明显上浮：

![64 KiB Buffer 池驻留与 64 KiB Stream HWM 并发内存定量测算](assets/17-nodejs-buffer-streams-backpressure-undici/fig-05.svg)
*图 17-05：旧默认（8 KiB 池 / 16 KiB HWM）与 Node.js v26.15.1 默认（64 KiB 池 / 64 KiB HWM）在三类场景下的内存对照（来源：`calc/17.py`）。*

特别留意第二行：对于承载 10,000 条并发长连接（如 WebSocket/SSE/反向代理，每条连接包含 1 个读缓冲 + 1 个写缓冲）的网关进程，满水位在途缓冲上限在 16 KiB HWM 下是 `312.5 MiB`，而在 64 KiB HWM 下直接涨到 `1,250.0 MiB`（1.22 GiB）。在 2 GiB 内存上限的容器里，单靠这一项默认值变更就足以把容器推到 OOMKill 边缘——高连接数低单流吞吐的网关应主动在连接创建处显式指定 `highWaterMark: 16 * 1024`（甚至 8 KiB）。

---

## 3. HTTP 与 Undici `8.14.1` 连接治理

Node.js 的出站 HTTP 生态已经演进为双轨并存：传统 `node:http` 的 `http.Agent`（`lib/_http_agent.js`）与 `http.Server`（`lib/_http_server.js`），以及从 Node.js 18 起支撑 `globalThis.fetch` 的现代高性能客户端 Undici（Node.js `v26.15.1` 内置版本为 `8.14.1`）[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js)[[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/pool.js)[[11]](https://github.com/nodejs/node/blob/v26.15.1/lib/_http_agent.js)[[12]](https://github.com/nodejs/node/blob/v26.15.1/lib/_http_server.js)。

### 3.1 Undici `8.14.1` 连接池架构与 `client.js` 默认参数

Undici 抛弃了传统 `node:http` 围绕慢速 `IncomingMessage` / `ClientRequest` 流包装的包袱，改为直接基于原生 TCP/TLS socket + `llhttp` 状态机 + 固定队列分发器：`globalThis.fetch` 默认经由全局 `Agent`，按目标 `origin`（协议+域名+端口）维护独立的 `Pool`（`deps/undici/src/lib/dispatcher/pool.js`），每个 `Pool` 下管理若干 `Client` 连接实例（`deps/undici/src/lib/dispatcher/client.js`）[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js)[[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/pool.js)。

翻开 Node.js `v26.15.1` 里的 `deps/undici/src/lib/dispatcher/client.js:234, 309-320`，四组默认配置必须在上线前逐一审视 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js)：

1. `kPipelining = 1`：单连接同时只跑 1 个 HTTP/1.1 请求（禁用易出乱序/队头阻塞的 HTTP/1.1 Pipelining）；
2. `kKeepAliveDefaultTimeout = 4e3`（4 秒）与 `kKeepAliveTimeoutThreshold = 2e3`（2 秒）：服务端未下发 `Keep-Alive: timeout=...` 时默认空闲复用 4 秒，并在距离服务端超时还剩 2 秒时提前主动关闭连接，避开「客户端刚发出新请求、服务端恰好发来 FIN」的 `ECONNRESET` / `UND_ERR_SOCKET` 竞态窗口；
3. `kHeadersTimeout = 300e3`（300 秒）与 `kBodyTimeout = 300e3`（300 秒）：默认等待响应头和响应体块间隔长达 5 分钟。对于 P99 SLO 在 500 ms 的内部微服务，300 秒默认超时几乎等于没有超时，下游只要发生黑洞丢包，连接槽和业务协程就会成片挂死 5 分钟；
4. `allowH2` 默认开启（`if (allowH2 !== false)`）：Undici 8 默认在 TLS ALPN 阶段尝试协商 HTTP/2，带来多路复用收益的同时，也把「单条静默失活 H2 会话拖死同 origin 全部并发请求」的新故障面带进了默认 `fetch()` [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js)。

![Undici 8.14.1（Node.js v26.15.1 内置 fetch）连接池与超时参数总览](assets/17-nodejs-buffer-streams-backpressure-undici/fig-06.svg)
*图 17-06：Undici 8.14.1 `Agent → Pool → Client` 架构及 `client.js:309-320` 中需要生产收紧的核心超时与 H2 默认值。*

### 3.2 服务端 `keepAliveTimeout` 与上游负载均衡器的竞态对齐

同样关键的是入站侧（`lib/_http_server.js`）[[12]](https://github.com/nodejs/node/blob/v26.15.1/lib/_http_server.js)。Node.js `http.Server` 的默认 `keepAliveTimeout` 是 5,000 ms（5 秒），而生产环境中前置的 AWS ALB、Nginx 或 Envoy 代理默认空闲保活时间往往是 60 秒。如果保持 Node.js 默认 5 秒不变，每到第 5 秒 Node.js 就会主动向负载均衡器发 `FIN`，刚好撞上负载均衡器发过来的新请求，在用户侧随机爆出 502 Bad Gateway。

黄金对齐公式与业界共识非常明确：`server.keepAliveTimeout` 必须严格大于上游负载均衡器的 idle timeout（例如 ALB 为 60 s 时，Node 设 `server.keepAliveTimeout = 65_000`），且 `server.headersTimeout` 必须严格大于 `server.keepAliveTimeout`（如 `66_000` ms，Node 内部会对慢速请求头攻击做计时拦截）[[12]](https://github.com/nodejs/node/blob/v26.15.1/lib/_http_server.js)。

---

## 4. 公开生产事故拆解与演进脉络

![Node.js Buffer/Stream 扩容与 Undici 连接治理演进（2024–2026）](assets/17-nodejs-buffer-streams-backpressure-undici/fig-08.svg)
*图 17-08：2024–2026 年围绕 Undici 背压与 H2 会话、Stream 64 KiB 水位及 Buffer 64 KiB 池的四次关键演进。*

### 4.1 【公开事故】`CVE-2024-24750`（`GHSA-9f24-jqhm-jfcw`）与 `nodejs/undici#3895`：未消费 `fetch()` 响应体引发背压失效、RSS 泄漏与连接池死锁（2024–2025）

这是迁移到原生 `fetch()` 后最常踩中的头号线上坑。第一阶段是 2024 年 2 月披露的安全公告 `GHSA-9f24-jqhm-jfcw`（`CVE-2024-24750`）[[15]](https://github.com/nodejs/undici/security/advisories/GHSA-9f24-jqhm-jfcw)：在 Undici `>= 6.0.0, < 6.6.1` 中，封装响应体的 Web `ReadableStream` 在 `start()` 钩子里急切拉取底层网络字节而不遵守消费者背压，导致只要业务调用 `fetch(url)` 后不消费或慢速消费 `response.body`，上游发来的全部字节就会无限制堆积在内存中直至 OOM；Undici `6.6.1` 将其修复为按 `pull()` 需求拉取 [[15]](https://github.com/nodejs/undici/security/advisories/GHSA-9f24-jqhm-jfcw)。

但修完引擎背压并不意味着业务代码可以随手丢弃 `Response`。2024 年 11 月至 2025 年 3 月，`nodejs/undici#3895`（及修复 PR `#4088`）再次证实：在循环里反复 `await fetch(url)` 却不消费响应体（例如只检查 `if (!res.ok) return;` 就早退），不仅会造成未回收资源与错误客户端滞留池中、RSS 持续爬升，还会让该响应占用的底层 socket 无法归还 `Pool`——在设置了 `connections` 上限时，几十次健康检查或 4xx/5xx 早退就会把整个连接池彻底锁死，后续全部 `fetch` 一直挂起到 300 秒 `bodyTimeout` 才超时 [[16]](https://github.com/nodejs/undici/issues/3895)[[17]](https://github.com/nodejs/undici/pull/4088)。

![未消费 fetch() 响应体导致连接池耗尽与 RSS 泄漏（CVE-2024-24750 / #3895）](assets/17-nodejs-buffer-streams-backpressure-undici/fig-07.svg)
*图 17-07：错误分支直接早退丢弃 `Response.body`，导致连接槽位锁死并拖慢全站外呼的时空链。*

生产硬规矩只有一条：任何拿到 `res = await fetch(...)` 的代码路径——包括 `!res.ok`、304、HEAD 与异常处理分支——都必须要么完整消费（`await res.text()` / `json()` / `arrayBuffer()` / `bytes()`），要么在 `finally` 里显式调用 `await res.body?.cancel()`（或 `res.body?.dump()`）主动释放底层连接。

### 4.2 【公开事故】`nodejs/undici#3433`：HTTP/2 长连接复用静默失活致后续 `fetch` 无限期挂死（2024–2026）

2024 年 8 月报告的 `nodejs/undici#3433` 揭示了 HTTP/2 多路复用在连接池管理上的另一类深坑 [[18]](https://github.com/nodejs/undici/issues/3433)：当使用 `new Agent({ allowH2: true })` 向支持 HTTP/2 的站点发起首次 `fetch` 后、间隔超过 1 秒再发第二笔请求时，如果中间防火墙、NAT 或服务端静默丢弃了该 H2 会话（未发送规范的 `GOAWAY`、`RST_STREAM` 或 TCP `FIN`），Undici 连接池无法感知底层的半开死会话，仍把所有新请求继续派发到同一条死 H2 会话上，导致第二笔及之后全部 `fetch` 无限期挂死直到触碰超长超时。

随着 Node.js 26 内置的 Undici 8 把 `allowH2` 变为默认开启（`client.js:234`）[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js)，这一故障面从「手动 opt-in 才踩」升级为「所有跨公网/跨防火墙长连接默认面临的风险」。生产实践中的兜底方案非常明确：第一，为所有外部 `fetch()` 强制传入 `signal: AbortSignal.timeout(ms)`，绝不依赖默认 300 s 超时；第二，若目标上游经过长空闲静默断链的中间件或不支持健壮 H2 `PING` 探测，通过自定义 `new Agent({ allowH2: false, headersTimeout: 10_000, bodyTimeout: 30_000, connections: 128 })` 显式退回稳定的 HTTP/1.1 连接池，并经 `setGlobalDispatcher()` 统一治理。

---

## 5. 堆外 RSS 持续攀升与出站 HTTP 挂起排障决策树

当线上出现「V8 `heapUsed` 平稳，但容器 RSS / `arrayBuffers` 一路上涨」或「出站 `fetch` 间歇性卡死 5 分钟」时，按图 17-09 的二分路径可迅速锁定根因：

![Node.js 堆外 RSS 暴涨与出站 HTTP 挂起排障决策树](assets/17-nodejs-buffer-streams-backpressure-undici/fig-09.svg)
*图 17-09：围绕 `memoryUsage().arrayBuffers`、流背压状态与 Undici 连接池配置构建的排障决策树。*

---

## 6. 生产核查清单（Runbook）

- [ ] 全面审查存入全局 `Map` / `Set` / LRU 缓存或长生命周期会话对象的 `Buffer` 切片，确保所有来自 `Buffer.allocUnsafe`、`Buffer.from(str)` 或网络流的小切片（`< 32 KiB`）在入缓存前通过 `Buffer.allocUnsafeSlow` 或独立拷贝解绑，避免 16 B 钉死 Node 26 的 64 KiB `allocPool`（4,096x 放大）。
- [ ] 禁止对未经全量覆写的 `Buffer.allocUnsafe(n)` 结果直接外发或序列化；涉及密钥、令牌与用户 PII 的缓冲区统一使用 `Buffer.alloc(n)`，必要时在敏感任务启动参数评估 `--zero-fill-buffers`。
- [ ] 核查承载高并发长连接（如 > 5,000 条 WebSocket/SSE/代理流）的服务是否受 Node 22/26 默认 `highWaterMark = 64 KiB`（`state.js:12`）影响；按 `calc/17.py` 核算 `连接数 * 2 * HWM` 内存预算，必要时为连接流显式下调 `highWaterMark: 16 * 1024`。
- [ ] 全仓排查并替换裸 `readable.pipe(writable)` 调用，统一迁移至 `stream/promises` 的 `pipeline(src, ..., dst, { signal })`，确保上游/下游任一端出错或取消时自动销毁整条链并释放 fd。
- [ ] 检查所有手写 `writable.write(chunk)` 循环，严格遵守「收到 `false` 立即暂停上游并 `await once(writable, 'drain')`」，杜绝无视背压导致的堆外内存瞬间爆仓。
- [ ] 审查高吞吐流处理热路径，消除不必要的 `Readable.toWeb()` / `Readable.fromWeb()` 往返桥接；纯 Node 大吞吐网关优先选用 `undici.request()` / `undici.stream()` 直通 Node Streams。
- [ ] 对全仓所有 `fetch()` 调用建立强制 Lint/Code Review 规范：无论响应状态码为 2xx、4xx 还是 5xx，所有代码分支必须完整消费响应体或在 `finally` 中执行 `await res.body?.cancel()`。
- [ ] 在进程启动阶段通过 Undici `setGlobalDispatcher(new Agent(...))` 收紧默认 300 s 的 `headersTimeout` 与 `bodyTimeout`（例如按 SLO 设为 10 s / 30 s），并配置合理的每 origin `connections` 上限。
- [ ] 每次调用外部 `fetch()` 强制附带 `signal: AbortSignal.timeout(ms)`；对跨越易静默丢弃空闲 H2 会话的 NAT/防火墙链路，压测评估设置 `allowH2: false` 以防 `undici#3433` 风格连接挂死。
- [ ] 核对入站 `http.Server` 的 `server.keepAliveTimeout` 是否严格大于前置 ALB/Nginx/Envoy 的空闲超时（如 ALB 60 s 则 Node 设 65,000 ms），且 `server.headersTimeout` 略大于 `server.keepAliveTimeout`（如 66,000 ms），根治周期性 502。
- [ ] 在监控面板拆分采集 `process.memoryUsage()` 的 `heapUsed`、`external`、`arrayBuffers` 与 `rss` 四条曲线，设置 `arrayBuffers / rss > 0.5` 或持续斜率告警，第一时间区分 V8 堆泄漏与 Buffer/Stream 堆外泄漏。

---

## 延伸阅读

- [JS-03｜数组、TypedArray、Buffer 与 ElementsKind](./03-elements-kinds-arrays-typedarrays.md) — 承接本文第 1 节，深入 V8 `JSArrayBuffer` 与 `BackingStore` 内部对象布局。
- [JS-14｜Oilpan（CppHeap）跨 C++/JS 统一追踪、ExternalMemory 与闭包/定时泄漏治理](./14-oilpan-cppheap-external-memory-leaks.md) — 理解堆外 `Buffer` 如何经由 `v8::ExternalMemoryAccounter` 反向触发 V8 GC。
- [JS-16｜libuv 事件循环六阶段、epoll/kqueue、uv_work 线程池与 DNS/FS 阻塞](./16-libuv-event-loop-epoll-kqueue-threadpool.md) — 衔接 Undici 底层 TCP 连接建立时的 `dns.lookup` 线程池治理。

---

## 参考文献

[1] Node.js Contributors. lib/buffer.js (Node.js v26.15.1, Buffer.poolSize=64 KiB, kPoolAlignment=64, allocate & fromStringFast) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js](https://github.com/nodejs/node/blob/v26.15.1/lib/buffer.js)

[2] Node.js Contributors. src/node_buffer.cc (Node.js v26.15.1, C++ Buffer BackingStore & FastBuffer) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_buffer.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_buffer.cc)

[3] Node.js Contributors. lib/internal/streams/state.js (Node.js v26.15.1, defaultHighWaterMarkBytes 64 KiB / win32 16 KiB) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/state.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/state.js)

[4] Node.js Contributors. lib/internal/streams/readable.js (Node.js v26.15.1, Readable stream state machine) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/readable.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/readable.js)

[5] Node.js Contributors. lib/internal/streams/writable.js (Node.js v26.15.1, Writable backpressure & drain) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/writable.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/writable.js)

[6] Node.js Contributors. lib/internal/streams/pipeline.js (Node.js v26.15.1, stream.pipeline cleanup & error propagation) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/pipeline.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/streams/pipeline.js)

[7] Node.js Contributors. lib/internal/webstreams/readablestream.js (Node.js v26.15.1, WHATWG ReadableStream & desiredSize) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/readablestream.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/readablestream.js)

[8] Node.js Contributors. lib/internal/webstreams/adapters.js (Node.js v26.15.1, Node Streams <-> Web Streams adapters) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/adapters.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/webstreams/adapters.js)

[9] Node.js / Undici Contributors. deps/undici/src/lib/dispatcher/client.js (Node.js v26.15.1 / Undici 8.14.1, timeouts & allowH2) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/client.js)

[10] Node.js / Undici Contributors. deps/undici/src/lib/dispatcher/pool.js (Node.js v26.15.1 / Undici 8.14.1, connection pool) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/pool.js](https://github.com/nodejs/node/blob/v26.15.1/deps/undici/src/lib/dispatcher/pool.js)

[11] Node.js Contributors. lib/_http_agent.js (Node.js v26.15.1, legacy http.Agent keep-alive pool) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/_http_agent.js](https://github.com/nodejs/node/blob/v26.15.1/lib/_http_agent.js)

[12] Node.js Contributors. lib/_http_server.js (Node.js v26.15.1, http.Server keepAliveTimeout & headersTimeout) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/_http_server.js](https://github.com/nodejs/node/blob/v26.15.1/lib/_http_server.js)

[13] Matteo Collina / Node.js Core. buffer: increase Buffer.poolSize default to 64 KiB (nodejs/node#63597) (2026) [https://github.com/nodejs/node/pull/63597](https://github.com/nodejs/node/pull/63597)

[14] Node.js Core. stream: bump default highWaterMark (nodejs/node#52037) (2024) [https://github.com/nodejs/node/pull/52037](https://github.com/nodejs/node/pull/52037)

[15] Undici Security Advisory. Unbounded memory consumption in fetch() ReadableStream (GHSA-9f24-jqhm-jfcw / CVE-2024-24750) (2024) [https://github.com/nodejs/undici/security/advisories/GHSA-9f24-jqhm-jfcw](https://github.com/nodejs/undici/security/advisories/GHSA-9f24-jqhm-jfcw)

[16] Undici Contributors. fetch memory leak (nodejs/undici#3895) (2024) [https://github.com/nodejs/undici/issues/3895](https://github.com/nodejs/undici/issues/3895)

[17] Undici Contributors. Removed clients with unrecoverable errors from the Pool (nodejs/undici#4088) (2025) [https://github.com/nodejs/undici/pull/4088](https://github.com/nodejs/undici/pull/4088)

[18] Undici Contributors. fetch hangs indefinitely during second request when using HTTP/2 (nodejs/undici#3433) (2024) [https://github.com/nodejs/undici/issues/3433](https://github.com/nodejs/undici/issues/3433)

[19] Node.js Documentation. Buffer API (2026) [https://nodejs.org/api/buffer.html](https://nodejs.org/api/buffer.html)

[20] Node.js Documentation. Backpressuring in Streams (2026) [https://nodejs.org/en/learn/modules/backpressuring-in-streams](https://nodejs.org/en/learn/modules/backpressuring-in-streams)

[21] Node.js Documentation. Web Streams API (2026) [https://nodejs.org/api/webstreams.html](https://nodejs.org/api/webstreams.html)

---

上一篇：[JS-16｜异步微任务、libuv 事件循环与 Node.js 运行时｜libuv 事件循环六阶段、epoll/kqueue、uv_work 线程池与 DNS/FS 阻塞](./16-libuv-event-loop-epoll-kqueue-threadpool.md) · [目录](./README.md) · 下一篇：[JS-18｜异步微任务、libuv 事件循环与 Node.js 运行时｜CJS 与 ESM 双模块系统、`require(esm)` 同步互操作、编译缓存与 Startup Snapshot](./18-modules-cjs-esm-require-esm-snapshots.md)
