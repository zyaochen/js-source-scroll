# JS-18｜异步微任务、libuv 事件循环与 Node.js 运行时｜CJS 与 ESM 双模块系统、`require(esm)` 同步互操作、编译缓存与 Startup Snapshot

> **一句话**：Node.js 耗时十年的模块分裂正在 `v26.15.1` 走向合流——`ModuleJobSync.runSync()` 已默认开启 `require(esm)` 让同步 ESM 图无需双包即可被 CJS 消费，但遇 Top-Level Await 或 ESM/CJS 跨界循环仍会立即拒载；而在冷启动治理上，`NODE_COMPILE_CACHE` 用 20 B 二进制校验头持久化 V8 字节码即可零改码砍掉一半解析开销，V8 Startup Snapshot（`--build-snapshot`）则把整个初始化堆烘焙为二进制快照，把千级模块冷启动压缩至十几毫秒。
>
> 🎯 **这篇解决什么问题**：从 `cjs/loader.js` 与 `esm/module_job.js` 源码看透 CJS 单阶段同步求值与 ESM 三阶段活绑定的本质差异；拆解 `require(esm)`（`#51977` / `#55085`）的同步状态机与真实边界事故（Dual Package Hazard `modules#409`、`#56267`、`#58945`）；深入 `src/compile_cache.cc` 的 20 B 文件头校验与 `portable` 可移植缓存（`#58797`），以及 `src/node_snapshotable.cc` 的快照序列化/反序列化钩子红线，形成可落地的模块与冷启动治理 Runbook。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`）。文中 20 B 缓存头结构、1,500 模块冷启动三档耗时模型与 200 双包额外堆开销算例均可通过配套脚本 `calc/18.py` 复算。

## 导读 · 先给结论

- 双模块体系的根本分歧在生命周期：CommonJS（`lib/internal/modules/cjs/loader.js`）在 `require()` 瞬间同步读盘、包裹函数并执行，导出值是普通对象或拷贝；ECMAScript Modules（`lib/internal/modules/esm/loader.js` / `module_job.js`）把加载拆为 Parse、Link、Evaluate 三阶段，导出是静态只读的活绑定（Live Binding），按完整 URL 缓存且不提供 `delete require.cache` 式清除 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/cjs/loader.js)[[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)[[3]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/loader.js)[[19]](https://nodejs.org/api/esm.html)。
- `require(esm)` 在 Node.js v23/v26 已默认启用（`#51977` / `#55085`）：`ModuleJobSync.runSync()` 在当前主线程同步完成链接与 `module.evaluateSync()`，不派生后台线程；一旦依赖子图中任意节点包含 Top-Level Await，立刻抛出 `ERR_REQUIRE_ASYNC_MODULE`，若撞上 ESM 与 CJS 跨界循环则抛 `ERR_REQUIRE_CYCLE_MODULE` [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/cjs/loader.js)[[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)[[11]](https://github.com/nodejs/node/pull/51977)[[12]](https://github.com/nodejs/node/pull/55085)。
- Dual Package Hazard（`nodejs/modules#409`）是混合模块仓库最隐蔽的状态污染源：同一包经 `import` 和 `require` 分别加载两套独立模块实例，直接击碎 `instanceof` 检查、全局单例与 `Symbol()` 身份；有了默认 `require(esm)` 后，新库优先发布无 TLA 的纯 ESM 单一实现即可彻底根治双包问题 [[15]](https://github.com/nodejs/modules/issues/409)[[16]](https://github.com/nodejs/node/issues/52173)。
- `NODE_COMPILE_CACHE`（`src/compile_cache.cc`，`#52535`）是零改码的冷启动第一档杠杆：磁盘文件以 5 个 `uint32_t`（20 B）校验魔数、源码长度、缓存长度与双哈希，命中后直接加载 V8 序列化字节码，1,500 模块冷启动示意模型下耗时从 457.5 ms 降至 228.0 ms（降幅 50.2%），且 Node 26 已支持 `portable` 相对路径模式（`#58797`）用于容器镜像预热 [[6]](https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.cc)[[13]](https://github.com/nodejs/node/pull/52535)[[14]](https://github.com/nodejs/node/pull/58797)[[20]](https://nodejs.org/api/module.html)。
- V8 Startup Snapshot（`--build-snapshot`，`src/node_snapshotable.cc`）是 CLI 与 Serverless 的最高阶冷启动加速手段（1,500 模块示意模型压至 18.0 ms，提速 25.4x），但严禁在构建期持有 socket、fd、定时器或敏感环境变量，必须用 `addDeserializeCallback` 在运行期重建活状态 [[8]](https://github.com/nodejs/node/blob/v26.15.1/src/node_snapshotable.cc)[[9]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/main/mksnapshot.js)[[21]](https://nodejs.org/api/v8.html)。

---

## 1. CJS 与 ESM 双模块系统：为什么十年互操作如此艰难

Node.js 早期采用 CommonJS 规范时，JavaScript 语言本身还没有官方模块标准。CJS 的设计极度务实：`require(id)` 只是一个普通同步函数，调用时按路径解析表同步读入源码，包裹在 `(function (exports, require, module, __filename, __dirname) { ... })` 中立即编译求值，把 `module.exports` 写入 `Module._cache[filename]` 后返回 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/cjs/loader.js)。因为一切都是同步运行时行为，所以 `if (cond) require('./a')` 动态路径、按需打补丁和 `delete require.cache[...]` 都可以随心所欲。

ECMAScript 2015 引入的 ESM 则是完全不同的编译期图模型，在 Node.js `lib/internal/modules/esm/loader.js`、`resolve.js` 与 `src/module_wrap.cc` 中被拆成严格的三段流水线 [[3]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/loader.js)[[4]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/resolve.js)[[5]](https://github.com/nodejs/node/blob/v26.15.1/src/module_wrap.cc)：

1. 解析与构造（Parse / Construction）：沿着静态 `import` 声明递归解析所有依赖 URL（遵循 `package.json` 的 `exports` 条件表，无自动补 `.js` 扩展名与目录 `index.js`），为每个文件创建一个 `v8::Module`（JS 侧由 `ModuleWrap` 封装）并放进以完整 URL 为键的加载缓存中。
2. 链接（Link / Instantiate）：在不执行任何顶层业务代码的前提下，校验所有具名导入/导出是否一一匹配，并把导入标识符直接绑定到目标模块的同一内存槽位（Live Binding）。一旦某个导出名拼写错误，整张模块图在运行第一行代码前就会直接失败。
3. 求值（Evaluate）：按后序深度优先遍历执行模块顶层语句；当 ES2022 引入 Top-Level Await（TLA）后，单个模块的求值可以暂停在异步 Promise 上，使得整张 ESM 依赖图的求值天然具备异步语义 [[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)[[19]](https://nodejs.org/api/esm.html)。

![CommonJS（CJS）与 ECMAScript Modules（ESM）底层生命周期对比](assets/18-modules-cjs-esm-require-esm-snapshots/fig-01.svg)
*图 18-01：CommonJS 与 ES Modules 在加载阶段、导出绑定、缓存策略与 `package.json` 条件导出上的核心差异。*

过去很长一段时间，Node.js 允许 ESM 通过 `import` 加载 CJS（异步等同步很容易），却严格禁止 CJS 用 `require()` 加载 ESM——直接抛出 `ERR_REQUIRE_ESM`。正是这道单向门，把整个 npm 生态拖进了长达五年的双包泥潭。

---

## 2. `require(esm)` 同步互操作源码：`ModuleJobSync.runSync()` 与三条红线

2024 年 3 月，`nodejs/node#51977` 打破了「ESM 图必然异步」的思维定式：真实世界中超过 95% 的 ESM 库根本没有使用 Top-Level Await，它们的解析、链接与求值在主线程上完全可以同步跑完 [[11]](https://github.com/nodejs/node/pull/51977)。随后在 Node.js v23 与 v26 中，`nodejs/node#55085` 正式移除了实验标志，使 `require(esm)` 成为开箱即用的默认能力 [[12]](https://github.com/nodejs/node/pull/55085)。

打开 Node.js `v26.15.1` 的 `lib/internal/modules/esm/module_job.js:523-561`，可以看到 `ModuleJobSync.runSync(parent)` 的完整状态流转 [[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)：

```js
// lib/internal/modules/esm/module_job.js:523-561 (Node.js v26.15.1, 精简)
runSync(parent) {
  let status = this.module.getStatus();
  if (status === kUninstantiated) {
    if (this.module.getModuleRequests().length === 0) {
      this.module.link([]);
    }
    this.module.instantiate();
    status = this.module.getStatus();
  }
  if (status === kInstantiated || status === kErrored) {
    this.throwIfAsyncGraph(parent);
    if (status === kInstantiated) {
      setHasStartedUserESMExecution();
      const namespace = this.module.evaluateSync();
      return { __proto__: null, module: this.module, namespace };
    }
    throw this.module.getError();
  } else if (status === kEvaluating || status === kEvaluated) {
    this.throwIfAsyncGraph(parent);
    return { __proto__: null, module: this.module, namespace: this.module.getNamespace() };
  }
  throw new ERR_REQUIRE_ESM_RACE_CONDITION();
}
```

源码注释里那句 `This is a fully synchronous job and does not spawn additional threads in any way` 极其关键 [[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)——社区早年有人提议用 `Atomics.wait` + 后台 Worker 线程硬等异步 ESM，那套方案会引发死锁和对象跨 Isolate 无法共享的问题；Joyee Cheung 最终落地的方案是在当前主线程内同步推进 V8 `v8::Module` 状态机，并立下三条硬红线 [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/cjs/loader.js)[[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)[[5]](https://github.com/nodejs/node/blob/v26.15.1/src/module_wrap.cc)：

1. 零 TLA 约束（`throwIfAsyncGraph`）：如果目标 ESM 模块自身，或其任意一层传递依赖使用了 Top-Level Await，立刻抛出 `ERR_REQUIRE_ASYNC_MODULE`，要求调用方改用动态 `await import()`。
2. 禁止 ESM 与 CJS 跨界循环（`ERR_REQUIRE_CYCLE_MODULE`）：`cjs/loader.js:1115` 显式拦截 CJS→ESM→CJS 跨系统循环依赖，而单纯的 CJS↔CJS 循环仍允许返回半初始化的 `exports` [[1]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/cjs/loader.js)[[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)。
3. 导出互操作约定：默认返回标准的 Module Namespace 对象（所有具名导出挂在属性上，默认导出在 `.default`）；如果 ESM 源码中刻意导出了名为 `'module.exports'` 的特殊具名导出（`export { foo as 'module.exports' }`），`require(esm)` 会直接解包返回 `foo`，实现与经典 CJS 单函数导出完全一致的体验。同时，库作者可在 `package.json` 的 `exports` 中新增 `"module-sync"` 条件，让支持 `require(esm)` 的 Node.js 版本优先命中纯 ESM 入口而不必回退到旧 CJS 产物。

![require(esm) 同步互操作状态机（ModuleJobSync.runSync）](assets/18-modules-cjs-esm-require-esm-snapshots/fig-02.svg)
*图 18-02：`ModuleJobSync.runSync()` 的五态转换及 TLA、跨界循环与并发竞态守卫（来源：`module_job.js:523-561`）。*

---

## 3. 公开事故拆解：双包分裂与 `require(esm)` 缓存边界缺陷

![Node.js 双模块互操作与冷启动加速演进（2019–2026）](assets/18-modules-cjs-esm-require-esm-snapshots/fig-08.svg)
*图 18-08：从 2019 年 Dual Package Hazard 到 2026 年默认 `require(esm)` 与可移植磁盘编译缓存的七年演进。*

### 3.1 【公开事故】Dual Package Hazard（`nodejs/modules#409` & `nodejs/node#52173`）

在 `require(esm)` 普及之前，主流 npm 库为了同时服务 CJS 与 ESM 用户，普遍在 `package.json` 里写条件导出：`"import": "./dist/index.mjs"`、`"require": "./dist/index.cjs"`。2019 年 `nodejs/modules#409` 正式将由此衍生的灾难命名为 Dual Package Hazard [[15]](https://github.com/nodejs/modules/issues/409)。

当业务代码用 ESM `import { Store } from 'pkg'` 加载了 `index.mjs`，而某个第三方插件在内部用 `require('pkg')` 加载了 `index.cjs` 时，Node.js 的两个模块加载器各自独立执行了同一份逻辑的两份编译产物，在同一个 V8 堆里创建出两个完全隔离的闭包状态、两份全局单例（如数据库连接池、OpenTelemetry Context、GraphQL Schema 注册表）以及两个地址不同的构造函数 `ClassA` 与 `ClassB`。随后插件把 `new ClassB()` 传给业务层，`obj instanceof ClassA` 莫名其妙返回 `false`，或者 Context 在两个单例之间神秘丢失 [[15]](https://github.com/nodejs/modules/issues/409)。

![Dual Package Hazard：同一依赖被 CJS 与 ESM 加载成两份独立实例](assets/18-modules-cjs-esm-require-esm-snapshots/fig-03.svg)
*图 18-03：业务侧 `import` 与三方插件 `require` 分别命中双包出口，造成平行单例与 `instanceof` 失效的时空链。*

在 `calc/18.py` 的内存模型里，若大型 Monorepo 后端存在 200 个被双加载的依赖模块（平均每模块解析后堆占用 120 KiB），仅重复字节码与对象副本就会多吃掉 23.4 MiB 堆内存，并拉长冷启动时间。2024 年 `nodejs/node#52173` 还专门讨论了实验性 `require(esm)` 阶段在旧双包配置下可能扩大双包风险的边界 [[16]](https://github.com/nodejs/node/issues/52173)。进入 Node.js v26 后，根治方法已经极其清晰：新库直接发布无 Top-Level Await 的纯 ESM 单一入口，把 `"exports"` 同时指向同一份 ESM 文件（或旧双包保持「所有有状态核心放 CJS，ESM 出口仅作薄包装 `re-export`」），让 `import` 与 `require` 始终落在同一份模块实例上。

### 3.2 【公开事故】`nodejs/node#56267` 与 `#58945`：`require(esm)` 顶层报错引发的双重拒绝与缓存污染（2024–2025）

由于 `require(esm)` 底层复用了 ESM Loader 缓存与 V8 `v8::Module` 异常状态机，它在走向成熟的过程中暴露过两起教科书级别的跨范式边界缺陷：

- `nodejs/node#56267`（2024 年 12 月）：当 CJS 调用方把 `require('./broken.mjs')` 包裹在同步 `try { ... } catch (e) {}` 中捕获了 ESM 顶层异常时，底层 `ModuleJob` 关联的内部 Promise 链却没有被标记为已处理，导致进程在捕获同步异常后依然抛出致命的 `UnhandledPromiseRejection` 直接崩溃（后续经 `#56122` 修复）[[17]](https://github.com/nodejs/node/issues/56267)。
- `nodejs/node#58945`（2025 年 7 月）：当 `require('./broken.mjs')` 因顶层代码抛错失败并落入 `kErrored` 状态后，其残留状态污染了 ESM 模块缓存，导致同一进程后续执行异步 `await import('./broken.mjs')` 时本应重抛该错误，却被静默吞掉 [[18]](https://github.com/nodejs/node/issues/58945)。

![require(esm) 异常传播与缓存污染事故链（#56267 & #58945）](assets/18-modules-cjs-esm-require-esm-snapshots/fig-07.svg)
*图 18-07：`require(esm)` 顶层失败进入 `kErrored` 后，早期版本在同步 `try/catch` 与后续 `await import()` 间的异常语义缺口。*

在 Node.js `v26.15.1` 的 `module_job.js:540-547` 中可以看到修复后的严谨语义：只要状态是 `kErrored`，`runSync()` 在确认非异步图后会直接 `throw this.module.getError()`，与 ECMAScript 规范要求的「模块求值失败不可变、后续加载必重抛同一异常对象」保持一致 [[2]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)。

---

## 4. 冷启动加速双引擎：`NODE_COMPILE_CACHE` 与 V8 Startup Snapshot

在 CLI 工具、Serverless FaaS 与 K8s 弹性扩容场景里，Node.js 冷启动的头号瓶颈不是业务计算，而是启动阶段把成百上千个 `node_modules` 文件逐一从磁盘读出、经 V8 Scanner/Parser 语法分析并编译为 Ignition 字节码（见 [JS-06](06-ignition-register-bytecode-interpreter.md)）。Node.js `v26.15.1` 提供了两档原生的官方加速器。

### 4.1 第一档：`NODE_COMPILE_CACHE`（`src/compile_cache.cc`）

2024 年 4 月经 `nodejs/node#52535` 引入、随后补充 JS API（`module.enableCompileCache()` / `module.flushCompileCache()`）与可移植路径（`nodejs/node#58797`）的内置编译缓存，把过去依赖第三方 `v8-compile-cache` 垫片的黑魔法变成了原生 C++ 基础设施 [[6]](https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.cc)[[7]](https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.h)[[10]](https://github.com/nodejs/node/blob/v26.15.1/lib/module.js)[[13]](https://github.com/nodejs/node/pull/52535)[[14]](https://github.com/nodejs/node/pull/58797)。

直接翻看 `src/compile_cache.cc:111-175`，其磁盘校验协议简洁而严密 [[6]](https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.cc)：

1. 固定 20 B 二进制文件头：由 5 个 `uint32_t` 组成——`kMagicNumberOffset`（校验 Node/V8 版本与 ABI 魔数）、`kCodeSizeOffset`（源码字节数）、`kCacheSizeOffset`（序列化缓存长度）、`kCodeHashOffset`（源码哈希）和 `kCacheHashOffset`（缓存体完整性哈希）。
2. 强一致快速回退：读取时先比对魔数、再比对源码大小与源码哈希，任意一项失配（比如开发者改了一行代码或升级了 Node.js 小版本）立即安全丢弃旧缓存并走正常 V8 编译，绝不会执行过期字节码。
3. 进程退出统一落盘 + 手动刷盘：运行期新增的 V8 `ScriptCompiler::CachedData` 会在进程正常退出时由 `CompileCacheHandler::Persist()` 写盘；对于可能被直接 `SIGKILL` 冻结回收的 Serverless 容器，应在初始化结束后显式调用 `module.flushCompileCache()` 提前落盘 [[10]](https://github.com/nodejs/node/blob/v26.15.1/lib/module.js)[[20]](https://nodejs.org/api/module.html)。
4. 容器构建期预热（`#58797` `portable` 模式）：早期缓存键强绑定磁盘绝对路径，导致 Dockerfile 里 `/build` 预热的缓存挪到运行期 `/app` 后命中率为 0；Node 26 通过 `NODE_COMPILE_CACHE_PORTABLE=1`（或 `module.enableCompileCache({ directory, portable: true })`）把键改为相对路径，让镜像构建期一次预热、全集群零冷启动生效 [[14]](https://github.com/nodejs/node/pull/58797)。

![NODE_COMPILE_CACHE 磁盘缓存二进制格式与校验流程（compile_cache.cc:135-175）](assets/18-modules-cjs-esm-require-esm-snapshots/fig-04.svg)
*图 18-04：`CompileCacheHandler::ReadCacheFile()` 的 20 B 固定头校验布局与 `portable` 容器预热路径。*

### 4.2 第二档：V8 Startup Snapshot（`--build-snapshot` / `node_snapshotable.cc`）

`NODE_COMPILE_CACHE` 虽然跳过了语法解析和字节码生成，但启动时仍需逐个 `stat`/`open` 文件并执行所有模块的顶层初始化代码。如果目标场景是大型 CLI（如 TypeScript 编译器、构建工具）或极低延迟 FaaS，需要把冷启动压进 20 ms 以内，就要动用第二档武器：用户态 Startup Snapshot（`lib/internal/main/mksnapshot.js` + `src/node_snapshotable.cc`）[[8]](https://github.com/nodejs/node/blob/v26.15.1/src/node_snapshotable.cc)[[9]](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/main/mksnapshot.js)[[21]](https://nodejs.org/api/v8.html)。

其原理是两阶段分离：在构建阶段运行 `node --build-snapshot entry.js`，Node.js 执行完顶层纯 JS 模块加载与初始化后，调用 `v8::SnapshotCreator` 与 `SnapshotSerializer` 把整个 V8 堆（包含已解析函数、常量表、类原型与初始化后的静态配置对象）序列化成一份二进制 `snapshot.blob`；运行阶段通过 `node --snapshot-blob snapshot.blob` 启动时，`SnapshotDeserializer` 直接把这块二进制堆整块映射还原，随后触发预先注册的 `v8.startupSnapshot.addDeserializeCallback()` 回调与主入口 `setDeserializeMainFunction()` [[8]](https://github.com/nodejs/node/blob/v26.15.1/src/node_snapshotable.cc)[[21]](https://nodejs.org/api/v8.html)。

![V8 Startup Snapshot（--build-snapshot）序列化与反序列化边界](assets/18-modules-cjs-esm-require-esm-snapshots/fig-05.svg)
*图 18-05：构建期序列化与运行期反序列化的职责切分，以及严禁进入快照的活状态红线（来源：`node_snapshotable.cc`）。*

快照的最大反例与红线非常明确：构建期严禁打开 TCP socket、文件描述符、libuv 定时器、数据库连接，也严禁在模块顶层把构建机的 `process.env` 密钥、`Date.now()` 时间戳或 `crypto.randomBytes` 固化进闭包——否则运行期反序列化要么直接崩溃，要么全集群共享同一份构建期过时时间与固定随机数。Node.js 自身在 [JS-17](17-nodejs-buffer-streams-backpressure-undici.md) 看过的 `lib/buffer.js:205-211` 就是最标准的教科书示范：检测到 `isBuildingSnapshot()` 时注册 `addDeserializeCallback(() => createPool())`，把无法序列化的 `allocPool` 延后到运行期重建。

### 4.3 定量算术：1,500 模块冷启动三档模型对比

通过 `calc/18.py` 对一个包含 1,500 个 JS 模块的典型后端服务建模（示意算例：每模块寻址 35 us、解析编译 180 us、顶层求值 90 us），三档冷启动方案的收益与工程代价一目了然：

![1,500 模块冷启动三档方案定量对比（Plain vs Compile Cache vs Snapshot）](assets/18-modules-cjs-esm-require-esm-snapshots/fig-06.svg)
*图 18-06：1,500 模块服务在普通启动、`NODE_COMPILE_CACHE` 与 Startup Snapshot 下的冷启动耗时与工程约束（来源：`calc/18.py` 示意算例）。*

---

## 5. 模块互操作故障与冷启动优化决策树

当团队在迁移 ESM、排查诡异的 `instanceof` 失败或优化 Serverless 冷启动时，按图 18-09 两条主分支即可直达最小侵入方案：

![模块互操作故障与冷启动优化决策树](assets/18-modules-cjs-esm-require-esm-snapshots/fig-09.svg)
*图 18-09：围绕错误码（`ERR_REQUIRE_ASYNC` / `CYCLE`）、双包单例分裂与启动剖析占比的决策树。*

---

## 6. 生产核查清单（Runbook）

- [ ] 盘点核心共享库与内部 SDK 的 `package.json` `exports` 配置，确认无状态/有状态库不再同时暴露两份独立编译的 CJS/ESM 实现；面向 Node 22/26 的新库优先发布无 Top-Level Await 的纯 ESM 单一入口，从源头杜绝 Dual Package Hazard。
- [ ] 若历史双包短期内无法合并为纯 ESM，强制把全部全局单例、类定义与 `Symbol` 状态收口到单一 CJS 核心文件中，ESM 入口只保留薄包装 `re-export`，并编写单测验证 `import` 与 `require` 拿到的类满足 `instanceof === true`。
- [ ] 审查计划被 CJS 通过 `require(esm)` 消费的 ESM 模块及其全部传递依赖，确认零 Top-Level Await 与零 ESM↔CJS 跨界循环；需要异步初始化的逻辑一律封装进显式 `async init()` 函数。
- [ ] 禁止在生产长运行服务中为实现 ESM 热重载而拼接递增查询串（如 `import('./cfg.mjs?v=' + Date.now())`），ESM Loader 按完整 URL 永久缓存，动态查询串会导致每次加载的 `ModuleWrap` 与闭包永不释放。
- [ ] 为 CLI 工具、Serverless 函数与高频重启的微服务开启 `NODE_COMPILE_CACHE=/path/to/cache`（或在入口尽早调用 `module.enableCompileCache()`），并通过 `NODE_DEBUG_NATIVE=COMPILE_CACHE` 验证缓存命中率。
- [ ] 在 Docker/OCI 容器镜像构建阶段预热编译缓存时，同步开启 `NODE_COMPILE_CACHE_PORTABLE=1`（`#58797`），并在预热脚本结束前调用 `module.flushCompileCache()` 确保缓存完整落盘；在排查疑似缓存损坏时留好 `NODE_DISABLE_COMPILE_CACHE=1` 一键回退开关。
- [ ] 若在 FaaS/CLI 中落地 `--build-snapshot`，建立构建期静态检查清单：禁止顶层打开任何 socket/fd/timer/worker，禁止顶层固化 `process.env`、`Date.now()` 与随机数，所有运行期资源统一放进 `v8.startupSnapshot.addDeserializeCallback()`。
- [ ] 监控冷启动阶段指标，对冷启动超过 500 ms 的服务先用 `--cpu-prof` 拆分「文件系统寻址」「V8 Parse/Compile」「顶层 Evaluate」三段耗时，按需组合依赖裁剪（减少 `node_modules` 文件数）、编译缓存与懒加载。
- [ ] 在混合 CJS/ESM 仓库升级 Node.js 时，确保运行基线已包含 `#56267`（`try/catch` 捕获 `require(esm)` 误发未处理拒绝）与 `#58945`（失败 `require(esm)` 污染后续 `import()`）修复补丁（Node.js v26.15.1 已全量内置）。
- [ ] 对 `package.json` 中的 `"exports"` 严格区分 `"module-sync"`、`"import"`、`"require"` 与 `"default"` 顺序（`"default"` 必须排在最后），并在 CI 中同时跑 ESM 与 CJS 两套消费者冒烟测试。

---

## 延伸阅读

- [JS-06｜Ignition 字节码、Scanner/Parser 与懒编译](./06-ignition-register-bytecode-interpreter.md) — 深入 `NODE_COMPILE_CACHE` 所持久化的 V8 `SharedFunctionInfo` 与 Ignition 字节码格式。
- [JS-17｜Node.js Buffer 8 KiB 池、Streams/Web Streams 背压机制与 HTTP/Undici 连接治理](./17-nodejs-buffer-streams-backpressure-undici.md) — 对照 `lib/buffer.js:205-211` 在 Startup Snapshot 反序列化期重建 Buffer 池的源码范例。
- [JS-19｜V8 Isolate/Context 多租户隔离、Worker Threads、SharedArrayBuffer 与 Atomics](./19-isolates-contexts-worker-threads-sab.md) — 承接快照与多环境初始化，拆解多线程 Isolate 的模块独立加载与内存隔离。

---

## 参考文献

[1] Node.js Contributors. lib/internal/modules/cjs/loader.js (Node.js v26.15.1, CJS loader & ERR_REQUIRE_CYCLE_MODULE) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/cjs/loader.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/cjs/loader.js)

[2] Node.js Contributors. lib/internal/modules/esm/module_job.js (Node.js v26.15.1, ModuleJobSync.runSync & throwIfAsyncGraph) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/module_job.js)

[3] Node.js Contributors. lib/internal/modules/esm/loader.js (Node.js v26.15.1, ESM ModuleLoader) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/loader.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/loader.js)

[4] Node.js Contributors. lib/internal/modules/esm/resolve.js (Node.js v26.15.1, package.json exports resolution) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/resolve.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/modules/esm/resolve.js)

[5] Node.js Contributors. src/module_wrap.cc (Node.js v26.15.1, v8::Module binding & evaluateSync) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/module_wrap.cc](https://github.com/nodejs/node/blob/v26.15.1/src/module_wrap.cc)

[6] Node.js Contributors. src/compile_cache.cc (Node.js v26.15.1, 20 B cache header & persistence) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.cc](https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.cc)

[7] Node.js Contributors. src/compile_cache.h (Node.js v26.15.1, CompileCacheHandler definitions) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.h](https://github.com/nodejs/node/blob/v26.15.1/src/compile_cache.h)

[8] Node.js Contributors. src/node_snapshotable.cc (Node.js v26.15.1, v8::SnapshotCreator serializer/deserializer) (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/node_snapshotable.cc](https://github.com/nodejs/node/blob/v26.15.1/src/node_snapshotable.cc)

[9] Node.js Contributors. lib/internal/main/mksnapshot.js (Node.js v26.15.1, --build-snapshot entry) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/internal/main/mksnapshot.js](https://github.com/nodejs/node/blob/v26.15.1/lib/internal/main/mksnapshot.js)

[10] Node.js Contributors. lib/module.js (Node.js v26.15.1, enableCompileCache & flushCompileCache) (2026) [https://github.com/nodejs/node/blob/v26.15.1/lib/module.js](https://github.com/nodejs/node/blob/v26.15.1/lib/module.js)

[11] Joyee Cheung / Node.js Core. module: support require()ing synchronous ESM graphs (nodejs/node#51977) (2024) [https://github.com/nodejs/node/pull/51977](https://github.com/nodejs/node/pull/51977)

[12] Node.js Core. module: unflag --experimental-require-module (nodejs/node#55085) (2024) [https://github.com/nodejs/node/pull/55085](https://github.com/nodejs/node/pull/55085)

[13] Joyee Cheung / Node.js Core. module: implement NODE_COMPILE_CACHE for automatic on-disk code caching (nodejs/node#52535) (2024) [https://github.com/nodejs/node/pull/52535](https://github.com/nodejs/node/pull/52535)

[14] Node.js Core. src: add an option to make compile cache path relative (nodejs/node#58797) (2025) [https://github.com/nodejs/node/pull/58797](https://github.com/nodejs/node/pull/58797)

[15] Node.js Modules Team. Dual package hazard (nodejs/modules#409) (2019) [https://github.com/nodejs/modules/issues/409](https://github.com/nodejs/modules/issues/409)

[16] Node.js Core. module: increased surface for hazards with require(esm) experimental flag (nodejs/node#52173) (2024) [https://github.com/nodejs/node/issues/52173](https://github.com/nodejs/node/issues/52173)

[17] Node.js Core. require(esm) error caught by try/catch also generates unhandled rejection (nodejs/node#56267) (2024) [https://github.com/nodejs/node/issues/56267](https://github.com/nodejs/node/issues/56267)

[18] Node.js Core. require(esm) with top level error taints future await import(esm) swallowing errors (nodejs/node#58945) (2025) [https://github.com/nodejs/node/issues/58945](https://github.com/nodejs/node/issues/58945)

[19] Node.js Documentation. Modules: ECMAScript modules (2026) [https://nodejs.org/api/esm.html](https://nodejs.org/api/esm.html)

[20] Node.js Documentation. Modules: node:module API & Compile Cache (2026) [https://nodejs.org/api/module.html](https://nodejs.org/api/module.html)

[21] Node.js Documentation. V8 Startup Snapshot API (2026) [https://nodejs.org/api/v8.html](https://nodejs.org/api/v8.html)

---

上一篇：[JS-17｜异步微任务、libuv 事件循环与 Node.js 运行时｜Node.js Buffer 8 KiB 池、Streams/Web Streams 背压机制与 HTTP/Undici 连接治理](./17-nodejs-buffer-streams-backpressure-undici.md) · [目录](./README.md) · 下一篇：[JS-19｜异步微任务、libuv 事件循环与 Node.js 运行时｜V8 Isolate/Context 多租户隔离、Worker Threads、SharedArrayBuffer 与 Atomics](./19-isolates-contexts-worker-threads-sab.md)
