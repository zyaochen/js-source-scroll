# JS-10｜四级 JIT 编译器、去优化与沙箱｜推测性优化与 Deoptimization（Eager/Lazy）、OSR 与逆优化风暴治理

> **一句话**：推测性优化之所以敢把动态 JavaScript 编译成直逼 C++ 的无锁机器码，底气全在 Deoptimization 安全网——在 Node.js v26.15.1（V8 `14.6.202.34`）中，`Deoptimizer` 统一收口了 76 种急切退出（Eager）与 17 种延迟退出（Lazy）共 93 类去优化原因，通过 4 B 退出跳板、栈帧翻译与按需物化无缝回退至 Ignition，并借助 `was_once_deoptimized`、`DoUpdateFeedback` 与无失效 OSR 退帧取代早期硬计数禁用，治理去优化风暴。
>
> 🎯 **这篇解决什么问题**：看清 Eager Deopt 与 Lazy Deopt 在汇编跳板、栈帧改写与代码摘链上的本质区别；搞懂单个优化栈帧如何展开为多层内联 Ignition 帧并按 `ObjectState` 蓝图物化标量替换对象；拆解 OSR（On-Stack Replacement）如何在长循环中途热替换栈帧；掌握为什么 V8 14.6 不再依赖早期固定计数熔断，以及生产中如何定位并止血类似 `mapbox/pbf#155` 的无限去优化死循环。
>
> 源码基线：Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 `14.6.202.34`）。文中跳板尺寸、OSR 预算门槛与 10 万 req/s 去优化风暴算例均可通过配套脚本 `calc/10.py` 复算。

## 导读 · 先给结论

JavaScript 是一门运行期连 `a + b` 都可能触发原型查找、getter 执行或 `BigInt` 抛错的语言。Maglev 与 TurboFan/Turboshaft 之所以能把热函数压成短短几条寄存器算术指令，靠的不是静态证明「永远只有整数」，而是依据 `FeedbackVector` 赌「大概率仍是 Smi 或同一张 `Map`」，并在假设被打破的瞬间借 Deoptimization 退回 Ignition 解释器重跑同一条字节码 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.h) [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)。读完本篇，可以先记住四条经源码验证的核心判断：

- Eager 与 Lazy 是两套截然不同的拦截机制：Eager Deopt 由热路径内联的类型守卫（`CheckMaps`、`CheckSmi`、`CheckBounds` 等 76 种原因）当场跳入 4 B 退出跳板；Lazy Deopt 则在 `DependentCode` 感知到原型链、常量 `PropertyCell` 或 `Map` 依赖失效后，先置位代码头 `marked_for_deoptimization`，再由 `ActivationsFinder` 遍历调用栈改写活跃优化帧的返回地址，等子调用 `RET` 时才安全落入延迟跳板（17 种原因） [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h) [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.cc)。
- 栈帧翻译在严苛的无 GC 禁区内完成：优化码常把三四层函数内联成单一紧凑栈帧，还将局部对象标量替换进寄存器。`Deoptimizer::DoComputeOutputFrames` 在 `DisallowGarbageCollection` 保护下解码压缩的 `DeoptimizationFrameTranslation` 表，构造多个 Ignition 输出帧，把需要按 `ObjectState` 重建的虚拟对象登记到待物化队列，待切回安全上下文后由 `MaterializedObjectStore` 落盘到堆 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/materialized-object-store.h)。
- OSR 是「运行中换引擎」而非重头调用：当长循环在解释器里消耗完预算，`TieringManager` 逐级抬高 `FeedbackVector::osr_urgency`（上限 `kMaxOsrUrgency = 6`），在 `JumpLoop` 回边切入 Maglev OSR（门槛 `100 × bytecode_length`），随后再由 Maglev 无失效退帧升入 TurboFan OSR（受 `maglev_overwrite_osr_budget` 影响实际门槛为 `800 × bytecode_length`，Maglev 侧按 `0.8` 系数缩放） [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h) [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc) [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- 现代 V8 已淘汰简单的固定次数禁用：早期博客常提 `kMaxDeoptCount` 计数熔断，但 V8 14.6 改为四层自适应防线——`DoUpdateFeedback` 主动拓宽反馈槽、`FeedbackVector::was_once_deoptimized()` 关掉易致循环的激进猜测、PGO 置 `kDelayMaglev` 延缓过早编译，以及 `SharedFunctionInfo::DisableOptimization` 拦截不可优化的终态 `BailoutReason` [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.cc) [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/bailout-reason.h)。

![V8 去优化机制三代演进：急切摘链到延迟摘链与分层防循环](assets/10-deoptimization-osr-bailouts-speculation/fig-01.svg)

| 章节 | 核心机制 | 关键源码路径（Node.js `v26.15.1`） |
|---|---|---|
| 1. Eager 与 Lazy 去优化的双轨机制 | 76+17 种原因、4 B/8 B 跳板、`DependentCode` 依赖组与 `ActivationsFinder` 改栈 | `deoptimizer/{deoptimizer.{h,cc},deoptimize-reason.h}`、`objects/dependent-code.{h,cc}` |
| 2. 栈帧翻译、内联展开与虚拟对象物化 | `TranslatedState` 解码、`MaterializedObjectStore`、256 B 栈裕量与 Lazy Unlinking | `deoptimizer/{translated-state.{h,cc},frame-translation-builder.h,materialized-object-store.h}` |
| 3. OSR 热循环替换与无失效退帧 | `JumpLoop`、`osr_urgency`（0..6）、Maglev→TurboFan 接力与 `PrepareForOnStackReplacement` | `execution/tiering-manager.cc`、`objects/feedback-vector.h`、`flags/flag-definitions.h` |
| 4. 去优化风暴与四道防死循环机制 | `DoUpdateFeedback`、`was_once_deoptimized`、`kDelayMaglev` 与终态 `BailoutReason` | `deoptimizer/deoptimizer.cc`、`codegen/bailout-reason.h`、`objects/shared-function-info.cc` |
| 5. 公开事故与去优化风暴算例 | `mapbox/pbf#155`、`CVE-2026-6307`、V8 Lazy Unlinking 复盘与 10 万 req/s 算例 | GitHub / NVD / v8.dev / `calc/10.py` |
| 6. 排障与治理 Runbook | 12 条面向 `--trace-deopt`、`--trace-osr`、类型稳态与代码拆分的实操清单 | `flags/flag-definitions.h` |

## 1. Eager 与 Lazy 去优化：93 种退出原因、4 B 跳板与回栈补丁

### 1.1 `DeoptimizeKind` 与 93 种精细原因分类

查看 `deps/v8/src/deoptimizer/deoptimizer.cc:580-590`，V8 14.6 把运行时去优化分为三种 `DeoptimizeKind`：`kEager`（输出日志 `deopt-eager`）、`kLazy`（`deopt-lazy`）以及面向 V8 Fast API 外部直调的 `kLazyAfterFastCall`（`deopt-lazy-after-fastcall`） [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)。对应地，`deps/v8/src/deoptimizer/deoptimize-reason.h` 维护了两张独立宏表 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h)：

- `DEOPTIMIZE_REASON_LIST`（第 20–109 行，含 `DEOPTIMIZE_IN_BUILTIN_REASON_LIST` 中的 `OutOfBounds`）：共 76 种急切退出原因，覆盖算术假设违背（`NotASmi`、`NotInt32`、`Overflow`、`MinusZero`、`DivisionByZero`、`LostPrecision`、`NotAdditiveSafeInteger`）、对象/数组形态违背（`WrongMap`、`DeprecatedMap`、`Hole`、`ArrayLengthChanged`、`ArrayBufferWasDetached`）、内联反馈不足（13 项 `InsufficientTypeFeedbackFor*`）与 OSR 控制退出（`PrepareForOnStackReplacement`、`OSREarlyExit`） [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h)。
- `LAZY_DEOPTIMIZE_REASON_LIST`（第 117–136 行）：共 17 种延迟退出原因，精确对应编译器在 `CompilationDependencies` 里登记的全局假设，包括 `MapDeprecated`、`PrototypeChange`、`PropertyCellChange`、`FieldTypeConstChange`、`FieldRepresentationChange`、`AllocationSiteTenuringChange`、`ContextCellChange`、`WeakObjects`、`Debugger` 以及 `FrameValueMaterialized` [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/compiler/compilation-dependencies.h)。

![V8 14.6 优化代码生命周期：Eager、Lazy 与 OSR 无失效退帧](assets/10-deoptimization-osr-bailouts-speculation/fig-02.svg)

### 1.2 Eager Deopt：用 4 B 退出跳板把冷路径压出指令缓存

如果在热循环里为每次 `CheckMaps` 或 `CheckSmi` 内联一整段保存寄存器、调用 C++ 运行时的代码，指令体积会膨胀数倍并冲刷 L1I 缓存。V8 的做法是在每个优化 `Code` 对象的指令流末尾集中排列一块紧凑的 Deopt Exit Jump Table：

- 在 x64（`deps/v8/src/deoptimizer/x64/deoptimizer-x64.cc:27-32`）与 arm64（`arm64/deoptimizer-arm64.cc:15-19`）上，每个 Eager Exit Stub 严格固定为 4 B（仅一条短跳转/调用至统一内置入口 `DeoptimizationEntry_Eager`），Lazy Exit Stub 默认同样为 4 B（开启 Intel CET / ARM BTI 控制流完整性时为 8 B，用于安放 `endbr64` / `bti` 着陆指令） [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/x64/deoptimizer-x64.cc) [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/arm64/deoptimizer-arm64.cc)。
- `Deoptimizer` 构造时根本不需要额外在热代码里传递整数编号：它只需读取跳板压入的返回地址 `from_`，减去 `deopt_start` 并除以 `kEagerDeoptExitSize`（或减去 `lazy_deopt_start` 除以 `kLazyDeoptExitSize`），就能 O(1) 反推出精确的 `deopt_exit_index_`（`deoptimizer.cc:715-736`） [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)。
- 单份优化代码允许的去优化入口上限为 `Deoptimizer::kMaxNumberOfEntries = 16384`（`deoptimizer.h:167`），对应 Eager 跳板区最大仅 64 KiB [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.h)。一旦超大函数经激进内联后超过该上限，编译器会直接放弃优化并回退 Bailout。

### 1.3 Lazy Deopt：`DependentCode` 依赖组与 `ActivationsFinder` 改写调用栈

Eager Deopt 保护的是「局部输入值」，而 Lazy Deopt 保护的是「跨函数的世界假设」——例如 `Object.prototype` 未被篡改、某个全局配置常量 `PropertyCell` 仍处于 `kConstant`、或某个类的原型方法未被 monkey-patch。这些假设不可能在每条指令前都重查一遍，于是编译器在编译期将当前 `Code` 对象的弱引用注册进目标 `Map`/`PropertyCell` 的 `DependentCode` 数组，并打上对应的 `DependencyGroups` 位图 [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.h) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/compiler/compilation-dependencies.h)。

一旦未来某次子调用 `mutate()` 改写了原型链或字段表示，内核立即走完四步链式反应（`dependent-code.cc:135-182` 与 `deoptimizer.cc:404-451`） [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.cc) [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)：

```cpp
// deps/v8/src/objects/dependent-code.cc:174-182 (Node.js v26.15.1)
void DependentCode::DeoptimizeDependencyGroups(
    Isolate* isolate, DependentCode::DependencyGroups groups) {
  DisallowGarbageCollection no_gc_scope;
  bool marked_something = MarkCodeForDeoptimization(isolate, groups);
  if (marked_something) {
    DCHECK(AllowCodeDependencyChange::IsAllowed());
    Deoptimizer::DeoptimizeMarkedCode(isolate);
  }
}
```

1. `MarkCodeForDeoptimization` 遍历 `DependentCode` 弱数组，把所有位图命中 `groups` 的 `Code` 对象置上 `marked_for_deoptimization` 标志，并记录首个命中的 `LazyDeoptimizeReason` [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.cc)。
2. `Deoptimizer::DeoptimizeMarkedCode` 启动 `ActivationsFinder` 扫描当前线程及全部归档线程（`IterateArchivedThreads`）的调用栈，找出所有正处在调用栈上的已标失效优化帧 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)。
3. 对每个命中栈帧，通过 `SafepointTable`（TurboFan）或 `MaglevSafepointTable`（Maglev）查到当前子调用挂起 PC 对应的 Lazy Deopt 索引，把栈帧上保存的返回地址原地改写为对应的 Lazy Exit Stub 地址 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)。
4. `mutate()` 继续正常跑完并返回；当 CPU 执行 `RET` 跳回调用者 `outer()` 时，指令指针并不会回到已失效的优化机器码，而是精准跌入 Lazy Deopt 跳板，将 `outer()` 翻译回 Ignition 解释器从调用之后的那条字节码安全续跑。

![Lazy Deoptimization 跨调用栈时序：原型变更如何触发回栈补丁](assets/10-deoptimization-osr-bailouts-speculation/fig-04.svg)

## 2. 栈帧翻译、`ObjectState` 按需物化与 Lazy Unlinking

### 2.1 一帧变多帧：`TranslatedState` 如何还原内联调用栈

去优化最惊险的时刻在于：优化代码在运行期为了极致吞吐，已经把 `f() → g() → h()` 三层函数揉成一个物理栈帧，把原本 64 位带标记的对象拆成了裸 `Int32`/`Float64` 寄存器，甚至把未逃逸对象彻底抹掉了堆分配（见 JS-09）。一旦最内层 `h()` 触发去优化，CPU 上只剩一份紧凑寄存器快照，但 Ignition 解释器要求看到三层完全标准、带合法 `BytecodeArray`、`BytecodeOffset`、`Context` 与累加器的解释器栈帧。

为此，编译器在生成优化码时同步用 `FrameTranslationBuilder`（`deps/v8/src/deoptimizer/frame-translation-builder.h`）把每个安全点的虚拟状态流压缩写进 `DeoptimizationFrameTranslation` 字节数组 [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/frame-translation-builder.h)。去优化发生时，`Deoptimizer::DoComputeOutputFrames` 在 `DisallowGarbageCollection` 禁止垃圾回收的前提下执行（`deoptimizer.cc:572-578, 1612-1620`） [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)：

1. 按 `deopt_exit_index_` 索引 `DeoptimizationData`，取出字节码偏移与翻译流起点 `TranslationIndex`。
2. `TranslatedState`（`translated-state.{h,cc}`）读取保存下来的全部通用/浮点寄存器和输入栈槽，将压缩指令解码为一条 `TranslatedFrame` 链表（外层 `f()` → 中层 `g()` → 内层 `h()`，必要时还包含 `BuiltinContinuation` 或 `ConstructCreateStub` 合成帧） [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.h) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.cc)。
3. 针对每个 `TranslatedFrame`，`DoComputeUnoptimizedFrame` 计算标准 Ignition 帧的布局、PC（指向内置 `InterpreterEntryTrampoline` 续跑入口）、`Context`、参数、虚拟寄存器与累加器，填进 `FrameDescription` 堆外缓冲区 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.h)。
4. 涉及需要新分配堆内存的值——如裸 `Float64` 重新装箱成 `HeapNumber`，或被逃逸分析标量替换的 `VirtualObject` 按 `ObjectState` 重建——在无 GC 区内绝不直接分配，而是先填入 `arguments_marker()` 哨兵并经 `QueueValueForMaterialization` 入队（`deoptimizer.cc:3116-3122`），等汇编桩把新栈帧整体拷贝覆盖到主线程栈并退出无 GC 禁区后，再统一调用 `MaterializeHeapObjects` 借 `MaterializedObjectStore` 分配真实对象并回填到对应栈槽 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/materialized-object-store.h)。

![栈帧翻译全景：从单个优化帧展开为多个 Ignition 内联解释帧](assets/10-deoptimization-osr-bailouts-speculation/fig-03.svg)

### 2.2 栈溢出防线：为什么优化代码必须预留 256 B 退帧裕量

展开后的多层 Ignition 解释帧几乎总是比原先单个优化帧占更多原生栈空间。如果主线程恰好在非常接近栈底的位置发生去优化，覆盖输出帧就会一头撞穿线程栈保护页导致进程崩溃。

查看 `deps/v8/src/deoptimizer/deoptimizer.cc:1828-1838` 与 `deps/v8/src/common/globals.h:219`，V8 用两项协同约束守住底线：优化代码在入口做栈深度检查（`kArchStackPointerGreaterThan`）时，就已经把「最坏退帧展开增量」折算进栈检查偏移；同时 `Deoptimizer` 额外留出 `kStackLimitSlackForDeoptimizationInBytes = 256` B 缓冲余量，并在翻译收尾用 `CHECK_GT` 硬校验输出帧顶未跌破 `real_jslimit() - 256` [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)。

### 2.3 从 Eager Unlinking 到 Lazy Unlinking：卸掉 GC 里的摘链重担

代码对象被标记为 `marked_for_deoptimization` 后，除了处理当前已在栈上的活跃帧，还必须阻止未来新的函数调用继续跳进这份废代码。早期 V8 在每个 `NativeContext` 上维护一条全局 `OptimizedCodeList` 链表，一旦发生去优化或 GC，就必须同步遍历链表把废代码从对应的 `JSFunction` 上逐个摘除（Eager Unlinking） [[20]](https://v8.dev/blog/lazy-unlinking)。

2017 年 V8 彻底废除了这条沉重的链表，转向 **Lazy Unlinking（延迟摘链）** [[20]](https://v8.dev/blog/lazy-unlinking)：去优化时只需给 `Code` 对象置一个位标志，什么链表都不用扫；等到下一次某函数真正被调用、在统一调用桩检查 `marked_for_deoptimization` 标志为真时，才顺手把它切回 `CompileLazy` / Ignition 入口。这项改动不仅让代码摘链从 O(N) 降为均摊 O(1)，更大幅削减了垃圾回收期遍历弱代码链的停顿开销 [[20]](https://v8.dev/blog/lazy-unlinking)。

## 3. OSR（On-Stack Replacement）：长循环中途热替换与无失效退帧

### 3.1 `osr_urgency`（0..6）与 `JumpLoop` 回边触发机制

普通函数优化只在「函数再次被调用」时生效。如果一个服务初始化脚本或大型数据解码器只被调用一次，内部却跑着千万次迭代的 `for` / `while` 循环，普通分层优化永远没有切入机会。解决这一困局的正是 **OSR（On-Stack Replacement，栈上替换）**。

追踪 `deps/v8/src/objects/feedback-vector.h:335-365` 与 `deps/v8/src/execution/tiering-manager.cc:191, 267-291`，V8 14.6 的 OSR 触发链条非常克制且精准 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h) [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc)：

1. Ignition 在循环末尾的 `JumpLoop` 字节码处持续扣减中断预算（同时检查循环深度 `loop_depth` 是否小于 `FeedbackVector::osr_urgency()`）。
2. 当一个仍在低层（Ignition/Sparkplug）执行的帧耗尽预算且仍在运行，说明线程正被困在长循环里，`TieringManager::MaybeOptimizeFrame` 调用 `TryIncrementOsrUrgency` 将 `osr_urgency` 逐级加 1，直至上限 `FeedbackVector::kMaxOsrUrgency = 6`（`feedback-vector.h:338`、`tiering-manager.cc:282-286`）——内层嵌套越深的循环，越早满足 `loop_depth < osr_urgency` 并优先获得 OSR 资格 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h) [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc)。
3. 满足条件后，`JumpLoop` 触发运行时请求并发 OSR 编译（`--concurrent-osr`，默认开启），生成的 OSR 机器码被直接缓存到该 `JumpLoop` 对应的 `FeedbackVector` 槽中（`SetOptimizedOsrCode`）；下一次循环回边命中该槽，直接把当前解释器栈帧里的局部变量与累加器拷入优化帧入口，零重启切换进原生机器码 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h) [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。

![OSR 热循环热替换路径：从 Ignition JumpLoop 跃升至 Maglev 与 TurboFan](assets/10-deoptimization-osr-bailouts-speculation/fig-05.svg)

### 3.2 四级分层下的两跳 OSR：为什么 Maglev 升 TurboFan 要先「去优化」

核对 `deps/v8/src/flags/flag-definitions.h:1100-1116, 1330-1335, 1541-1556` 可以发现，V8 14.6 的 OSR 也是分两跳完成的 [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)：

- 第一跳（Ignition/Sparkplug → Maglev OSR）：默认开启 `--maglev-osr`，调用预算为 `invocation_count_for_maglev_osr = 100`。对一个 256 B 字节码的函数而言，只需走过 25,600 bytecode-bytes 即可切入 Maglev OSR（见 `calc/10.py`） [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h) [[21]](https://v8.dev/blog/maglev)。
- 第二跳（Maglev OSR → TurboFan OSR）：`--maglev-osr` 弱联动打开 `--osr-from-maglev` 与 `--maglev-overwrite-osr-budget`，把 `invocation_count_for_osr` 从基础值 500 改写为 800（Maglev 侧乘以 `osr_from_maglev_interrupt_scale_factor = 0.8` 等效 640），避免短命循环过早惊动重型 TurboFan/Turboshaft 编译器 [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- 最精巧的一步藏在 `deoptimize-reason.h:160-168`：`IsDeoptimizationWithoutCodeInvalidation` 专门把 `kPrepareForOnStackReplacement` 与 `kOSREarlyExit` 列为「不作废代码的去优化」 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h)。因为 Maglev 优化帧的物理布局与标准未优化帧不同，为了切入 TurboFan OSR 入口，V8 会故意借一次 `PrepareForOnStackReplacement` 退帧把 Maglev 帧还原回标准解释器帧布局，再立即跳进 TurboFan OSR——并且绝不销毁原先那份完好的 Maglev 代码对象，以免白白触发重编译 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h)。

## 4. 去优化风暴（Deopt Loop）成因与现代 V8 四道防线

### 4.1 为什么会出现「优化 → 退出 → 再优化」死循环

按理想闭环，函数第一次因为 `WrongMap` 或 `NotASmi` 退回 Ignition 后，重新执行那条失配字节码时会把新遇到的 `Map` 或 `Number` 类型写进 `FeedbackVector`；下一轮编译器再读 `FeedbackVector`，就能生成兼容多种形态的机器码，从此风平浪静。

但真实世界里有三大裂缝会让闭环失灵，演变成持续吞噬 CPU 的去优化风暴（Deopt Loop）：

1. 反馈粒度与编译期猜测不匹配：最典型的例子是 Maglev/TurboFan 在算术表达式上把一段除法乐观地编译为 `Int32` 除法，而运行期特定输入（如 `-0`、溢出或非整数商）反复撞上 `NotInt32`；如果该字节码对应的反馈槽没有能准确表达「切回浮点但别再猜 Int32」的更宽状态，或者重编译路径再次做出相同猜测，函数就会陷入永无止境的「编译 → 退帧 → 重编译」死循环（下文 `mapbox/pbf#155` 正是 2026 年 Node 26 上的鲜活实例） [[23]](https://github.com/mapbox/pbf/pull/155)。
2. 隐蔽的跨对象依赖持续抖动：代码里每次请求都动态修改原型链、给全局配置对象的常量字段赋新值、或者反复创建/废弃 `Map`，导致刚编译好的代码立刻被 `DependentCode` 批量打上 `LazyDeopt` 失效标志。
3. 并发编译窗口错位：主线程刚因为新形状去优化，但后台并发编译线程里排队的是去优化前拍下的旧 `FeedbackVector` 快照；旧编译结果装回后立刻再次失配，形成震荡。

### 4.2 纠偏旧认知：V8 14.6 如何用四道自适应防线取代固定计数熔断

许多十年前流传至今的 V8 调优文章仍写着「函数去优化超过 10 次（`kMaxDeoptCount`）就会被永久禁用优化」。在 Node.js `v26.15.1`（V8 14.6）源码里检索全仓，那套一刀切的固定计数熔断早已不复存在，取而代之的是四层精细化防线：

![Deoptimization 防死循环四道防线：现代 V8 14.6 与旧版计数法对照](assets/10-deoptimization-osr-bailouts-speculation/fig-06.svg)

- 第一道防线：`Deoptimizer::ProcessDeoptReason` 与 `TranslatedState::DoUpdateFeedback`（`deoptimizer.cc:3104-3114`、`translated-state.cc:2879`）。在 Eager Deopt 当场不等待重新执行，直接把失配原因（如 `OutOfBounds` 禁用越界猜测）回写进对应的 `FeedbackVector` 槽位，从根源切断「盲目重演同一猜测」的可能 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.cc)。
- 第二道防线：`FeedbackVector::was_once_deoptimized()`（`feedback-vector.h:376-381`、`deoptimizer.cc:1817`）。只要该函数发生过任意一次导致代码失效的去优化，就永久置位该标志；后续再优化时，编译器会直接关闭那些「无法证明无去优化死循环」的激进变换（例如把类型检查外提到循环体之前） [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h) [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)。
- 第三道防线：PGO 缓存分层延缓（`deoptimizer.cc:1796-1807`）。如果一份刚编译出的 Maglev 代码很快发生早期去优化，V8 会把 `SharedFunctionInfo` 的 `cached_tiering_decision` 改为 `CachedTieringDecision::kDelayMaglev`，强迫下次多在解释器/Sparkplug 收集更充分的反馈后再重新升档；同时重置中断预算与 `kInvocationCountBeforeStableDeoptSentinel = 0xff` [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h)。
- 第四道防线：`SharedFunctionInfo::DisableOptimization` 与终态 `BailoutReason`（`bailout-reason.h:132-163`、`shared-function-info.h:687-691`、`shared-function-info.cc:523`、`tiering-manager.cc:430`）。对于超出 `max_optimized_bytecode_size` 的巨型函数（`kFunctionTooBig`）、参数超限（`kTooManyArguments`）或图构建/代码生成失败的终态原因，V8 才会真正把该函数标为永久不可优化 [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.h) [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.cc) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/bailout-reason.h) [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc)。

## 5. 典型故障与公开事故：Maglev 算术死循环、Lazy Deopt 越狱与摘链卡顿

### 5.1 【公开事故】Mapbox `pbf`（`mapbox/pbf#155`，2026）：Node 26 下 `readSVarint` 陷入 Maglev `not int32` 去优化死循环

2026 年 11 月 27 日，开源 Protobuf 解码库 `mapbox/pbf` 合入了 PR `#155`（`Avoid a V8 deoptimization loop in readSVarint`），直接记录了一起发生在 Node.js 26 与 Chromium 159 上的真实去优化死循环故障 [[23]](https://github.com/mapbox/pbf/pull/155)。

- 根因链条：有符号变长整数解码函数 `readSVarint` 原本使用算术表达式 `(num + 1) / -2` 解码 ZigZag 编码。在现代 V8 中，Maglev 将该表达式推测性编译为有符号 32 位整数除法，但输入遇到奇数或边界值产生非整数/超界结果时，立刻以 `not int32` 触发 Eager Deopt 退回 Ignition；随后预算再次耗尽，Maglev 又以完全相同的猜测重编同一份代码，导致 `readSVarint` 永远停不稳在优化态 [[23]](https://github.com/mapbox/pbf/pull/155)。
- 修复与实测收益：作者对小于 $`2^{32}`$ 的值改用 Google Protobuf 标准的纯 32 位位运算解码（右移配异或），仅对超过 32 位的大整数保留浮点分支。实测经 `@mapbox/vector-tile` 解码真实地图瓦片（每张瓦片耗时） [[23]](https://github.com/mapbox/pbf/pull/155)：
  - Node.js 26（200 张街道瓦片）：从 2.4 ms 降至 0.8 ms（提速 3.00 倍）；
  - Chromium 159（200 张街道瓦片）：从 0.75 ms 降至 0.55 ms；
  - Chromium 159（27.4 万点等高线瓦片）：从 22 ms 骤降至 1.9 ms（提速 11.58 倍）。
- 工程启示：在二进制编解码、哈希、压缩等高频热路径中，宁可用显式 32 位位运算（`>>> 1`、`^`、`| 0`）向编译器明示整数语义，也不要用看似简洁的浮点除法 `/ -2` 诱导 JIT 在 `Int32` 与 `Float64` 间反复摇摆。

### 5.2 【公开事故】Google Chrome / V8（`CVE-2026-6307`，2026）：`FrameState` 漏比 Wasm 签名引发 Lazy Deopt 类型混淆

2026 年 4 月披露、并于 Chrome `147.0.7727.101` 修复的高危漏洞 `CVE-2026-6307`，展示了 Lazy Deoptimization 的元数据一旦出错能造成何等破坏力 [[24]](https://nvd.nist.gov/vuln/detail/CVE-2026-6307) [[25]](https://github.com/0xsha/CVE-2026-6307)。

- 根因链条：当 TurboFan/Turboshaft 内联 JS-to-Wasm 调用时，需要为可能发生的延迟去优化构建 `JSToWasmFrameStateFunctionInfo` 元数据，记录调用返回寄存器应如何还原为 JS 值。该结构体的相等比较运算符 `operator==` 遗漏了对 Wasm 返回签名 `signature_` 的比对；结果优化器的公共子表达式消除（CSE/GVN）把两个仅返回类型不同（一个返回裸 64 位整数 `i64`，另一个返回带标记外部引用 `externref`）的 `FrameState` 节点错误合并成了一个 [[24]](https://nvd.nist.gov/vuln/detail/CVE-2026-6307) [[25]](https://github.com/0xsha/CVE-2026-6307)。
- 触发与危害：攻击者在 Wasm 函数返回前通过 JS 回调修改原型链触发 Lazy Deoptimization；当 Wasm 函数返回裸 `i64` 时，返回地址命中延迟跳板，`Deoptimizer` 拿着被错误合并的 `FrameState`，把寄存器里攻击者任意可控的 64 位整数当成合法的 tagged `externref` 塞回解释器栈帧（反之亦然），无需任何实验开关即可在 Chrome `146.0.7680.165` 上稳定构造未受 4 GiB 指针压缩限制的完整 64 位 `addrof`/`fakeobj` 原语并击穿沙箱 [[25]](https://github.com/0xsha/CVE-2026-6307)。
- 架构教训：去优化 `FrameState` 虽不落在正常执行热路径上，但它与热路径代码同等关键——从早期 `CVE-2016-1678` 的延迟去优化堆溢出 [[26]](https://nvd.nist.gov/vuln/detail/CVE-2016-1678) 到十年后的 `CVE-2026-6307`，任何允许 CSE 合并的去优化元数据，都必须把物理表示与类型签名完整纳入等价键；这也是 Ignition + TurboFan 架构自诞生日便强调统一去优化安全网的原因 [[22]](https://benediktmeurer.de/2017/03/01/v8-behind-the-scenes-february-edition/)。

![CVE-2026-6307 复盘：FrameState 忽略 Wasm 签名致 Lazy Deopt 类型混淆](assets/10-deoptimization-osr-bailouts-speculation/fig-07.svg)

### 5.3 【公开事故】V8 引擎 `OptimizedCodeList` 急切摘链瓶颈（V8 官方工程复盘，2017）

2017 年 10 月，V8 团队公开复盘了一起长期潜伏在去优化基础设施里的系统级性能退化 [[20]](https://v8.dev/blog/lazy-unlinking)。

- 根因链条：当时每次依赖失效触发去优化，或者垃圾回收扫描存活代码时，V8 都需要遍历 `NativeContext` 维护的全局 `OptimizedCodeList`，把所有已失效代码从绑定的 `JSFunction` 指针上立即摘除。在重度使用 Promise 链与动态闭包的应用中，大量短生命周期优化代码堆积在这张列表上，使 GC 标记与去优化摘链成为可观的 CPU 黑洞 [[20]](https://v8.dev/blog/lazy-unlinking)。
- 修复与实测数据：V8 在 2017 年将摘链彻底改造为前文第 2.3 节介绍的 Lazy Unlinking（仅置位 `Code` 头部标志，调用时按需解绑）后，x64 基准实测获得显著回升：`bluebird-parallel` 提升近 33%，`wikipedia` 提升 22.40%，`ARES-6` 综合提升 1.9%，其中 `Air steadyState` 单项提升约 5.36% [[20]](https://v8.dev/blog/lazy-unlinking)。

### 5.4 【示意】10 万 req/s 热服务：稳态优化对比去优化风暴 CPU 与尾延迟模型

以下为对照真实去优化现象构造的可复算示意模型，数字为算例（完整计算见 `calc/10.py`）：

假设某 Node.js API 服务单核处理 100,000 req/s 的核心请求编解码函数：

- 稳态单态优化（基线）：函数稳定驻留 TurboFan 机器码，单次调用耗时 1.2 us，单核仅占用：

$$
U_{\text{stable}} = \frac{100{,}000 \times 1.2\text{ us}}{10^6\text{ us/s}} = 12.0\%
$$

- 去优化风暴态：因上游偶尔传入不一致的属性顺序或混合整数/浮点字段，导致函数持续在优化与去优化间震荡。假设稳态下 30% 的请求落入 Ignition 解释执行（单次 12 us），70% 命中优化码（1.2 us），平均执行耗时升至 4.44 us（仅执行部分就占去 44.4% CPU）；同时后台每秒发生 200 次 Maglev/TurboFan 重编译（按每次 1.5 ms 计），额外吃掉 30.0% CPU。合计单核总 CPU 飙升至 74.4%（基准的 6.20 倍）；而恰好踩中 Eager Deopt + 帧翻译的那批倒霉请求，单次调用尖峰可达 45 us（正常延迟的 37.5 倍），直接把 P999 尾延迟拉断。

![【示意】10 万 req/s 热服务：稳态优化对比去优化风暴 CPU 与尾延迟](assets/10-deoptimization-osr-bailouts-speculation/fig-08.svg)

## 6. 排障与治理 Runbook

遇到线上 Node.js 服务 CPU 居高不下、压测吞吐锯齿状抖动或 P99 莫名抬升时，可按以下 12 项逐一排查：

![线上怀疑发生去优化风暴或 OSR 退化时的排障决策树](assets/10-deoptimization-osr-bailouts-speculation/fig-09.svg)

- [ ] 用 `--trace-deopt` 快速摸底去优化热点：在预发或回放流量环境中执行 `node --trace-deopt app.js 2>&1 | grep bailout | sort | uniq -c | sort -nr | head -n 30`，一眼定位高频刷屏的函数名、退出类型（`deopt-eager`/`deopt-lazy`）与 `reason` [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)。
- [ ] 开启 `--trace-deopt-verbose` 与 `--trace-compilation-dependencies` 追查根因：当 `deopt-lazy` 频繁出现时，用这两枚标志打印具体被触发的 `DependentCode` 依赖组与精确字节码偏移，迅速抓出是哪行代码在运行期改写了原型或常量字段 [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 针对 `NotInt32`/`NotASmi`/`Overflow`/`MinusZero` 治理数值路径：参照 `mapbox/pbf#155` 的经验，对位编解码与哈希热循环统一改用显式 32 位位运算（`>>> 0`、`^`、`| 0`），避免除负数或整数浮点混算诱发 Maglev 反复重编 [[23]](https://github.com/mapbox/pbf/pull/155)。
- [ ] 针对 `WrongMap`/`DeprecatedMap` 收口对象构造形状：确保热路径对象在构造函数或工厂内按固定顺序一次性初始化全部属性（缺失字段显式填 `undefined` 或 `null`），严禁在热对象上执行 `delete` 或按条件动态补挂新键。
- [ ] 针对 `Hole`/`OutOfBounds` 清理稀疏数组与越界探测：避免用 `new Array(n)` 留空洞或靠读取 `arr[arr.length]` 返回 `undefined` 作为循环终止条件，统一以显式 `i < arr.length` 约束访问边界 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h)。
- [ ] 严禁在服务启动完成后的请求期动态修改内置原型或全局变量类型：任何 `Object.prototype.*`、`Array.prototype.*` 补丁或 polyfill 必须在进程启动加载阶段一次性完成，防止运行期引爆全局 `PrototypeChange` / `PropertyCellChange` 级联 Lazy Deopt [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.cc)。
- [ ] 用 `--trace-osr` 核查长循环是否成功热替换：对批量计算、模板编译或大文件流解析任务，开启 `node --trace-osr` 检查 `osr_urgency` 是否顺利推进至 Maglev OSR 与 TurboFan OSR，确认是否存在 `OSREarlyExit` 或因函数过大跳过 OSR [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc)。
- [ ] 拆分巨型函数以避开 `max_optimized_bytecode_size` 熔断：如果 `--trace-opt` 显示核心业务函数根本没有编译记录，或出现 `Function is too big to be optimized`，将内层高频循环抽离为职责单一的小函数，降低单函数字节码长度 [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/bailout-reason.h)。
- [ ] 检查是否误在生产进程长期挂载 Inspector / Debugger：一旦附加调试器（`LazyDeoptimizeReason::kDebugger`）或触发 `Deoptimizer::DeoptimizeAll`，整进程所有优化代码会被瞬间清空重编译，排障完毕后务必断开 Inspector [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc) [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h)。
- [ ] 压测前给足分层预热窗口：Node.js `v26.15.1` 默认开启 `maglev_overwrite_budget`（TurboFan 门槛 16,000 次、TurboFan OSR 门槛 800 次），微基准测试必须包含充分预热轮次，避免把处于 Maglev 或去优化冷启动抖动期的数据误判为稳态性能 [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 用 `--deopt-every-n-times`（仅限本地/CI 调试）验证原生扩展与复杂逻辑的退帧正确性：在开发自定义 Wasm 绑定或高并发脚本沙箱时，可通过压力去优化开关提前暴露异常栈展开与资源释放缺陷 [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。
- [ ] 避免用禁用优化标志替代根因治理：生产上切勿直接挂 `--no-opt` 或 `--no-concurrent-recompilation` 来掩盖去优化风暴；应先从 CPU 火焰图确认编译线程占比与退帧热点，再通过稳定类型与形状让热点函数真正驻留在优化层。

## 延伸阅读

- [JS-08｜Sparkplug 无 IR 基线编译与 Maglev 中层 SSA 编译器](./08-sparkplug-baseline-maglev-midtier-jit.md)：前序分层如何调度预算，以及 Maglev 与 TurboFan 各自承担的编译定位。
- [JS-09｜TurboFan 到 Turboshaft：从 Sea-of-Nodes 转向 CFG IR、逃逸分析与范围推导](./09-turbofan-turboshaft-sea-of-nodes-cfg.md)：深入理解本文按需物化所依赖的 `VirtualObject`、`ObjectState` 与 `Typer` 区间契约。
- [JS-11｜V8 Sandbox 内存安全隔离：外部指针表、CodePointerTable 与 JIT 漏洞防御](./11-v8-sandbox-pointer-tables-memory-safety.md)：接续追踪当 `CVE-2026-6307` 这类 JIT/Deopt 类型混淆发生时，V8 Sandbox 如何尝试遏制越界原语演化为原生代码执行。
- [Java 源码长卷 · JVM-06 分层编译（C1/C2）、方法内联、OSR 与逆优化（Deoptimization）](https://zyaochen.github.io/java-source-scroll/06-tiered-compilation-osr-deopt/)：横向对照 HotSpot Uncommon Trap 与 V8 4 B Exit Stub / `DependentCode` 的设计异同。

## 参考文献

[1] Node.js / V8 Contributors. deps/v8/src/deoptimizer/deoptimizer.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.h)

[2] Node.js / V8 Contributors. deps/v8/src/deoptimizer/deoptimizer.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimizer.cc)

[3] Node.js / V8 Contributors. deps/v8/src/deoptimizer/deoptimize-reason.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/deoptimize-reason.h)

[4] Node.js / V8 Contributors. deps/v8/src/deoptimizer/translated-state.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.h)

[5] Node.js / V8 Contributors. deps/v8/src/deoptimizer/translated-state.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/translated-state.cc)

[6] Node.js / V8 Contributors. deps/v8/src/deoptimizer/frame-translation-builder.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/frame-translation-builder.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/frame-translation-builder.h)

[7] Node.js / V8 Contributors. deps/v8/src/deoptimizer/materialized-object-store.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/materialized-object-store.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/materialized-object-store.h)

[8] Node.js / V8 Contributors. deps/v8/src/deoptimizer/x64/deoptimizer-x64.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/x64/deoptimizer-x64.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/x64/deoptimizer-x64.cc)

[9] Node.js / V8 Contributors. deps/v8/src/deoptimizer/arm64/deoptimizer-arm64.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/arm64/deoptimizer-arm64.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/deoptimizer/arm64/deoptimizer-arm64.cc)

[10] Node.js / V8 Contributors. deps/v8/src/objects/dependent-code.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.h)

[11] Node.js / V8 Contributors. deps/v8/src/objects/dependent-code.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dependent-code.cc)

[12] Node.js / V8 Contributors. deps/v8/src/compiler/compilation-dependencies.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/compiler/compilation-dependencies.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/compiler/compilation-dependencies.h)

[13] Node.js / V8 Contributors. deps/v8/src/objects/feedback-vector.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.h)

[14] Node.js / V8 Contributors. deps/v8/src/objects/shared-function-info.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.h)

[15] Node.js / V8 Contributors. deps/v8/src/objects/shared-function-info.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.cc)

[16] Node.js / V8 Contributors. deps/v8/src/execution/tiering-manager.cc (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/tiering-manager.cc)

[17] Node.js / V8 Contributors. deps/v8/src/codegen/bailout-reason.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/bailout-reason.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/bailout-reason.h)

[18] Node.js / V8 Contributors. deps/v8/src/common/globals.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)

[19] Node.js / V8 Contributors. deps/v8/src/flags/flag-definitions.h (Node.js v26.15.1) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)

[20] V8 Team. An internship on laziness: lazy unlinking of deoptimized functions (2017) [https://v8.dev/blog/lazy-unlinking](https://v8.dev/blog/lazy-unlinking)

[21] V8 Team. Maglev - V8's Fastest Optimizing JIT (2023) [https://v8.dev/blog/maglev](https://v8.dev/blog/maglev)

[22] Benedikt Meurer. V8: Behind the Scenes (February Edition feat. A tale of TurboFan) (2017) [https://benediktmeurer.de/2017/03/01/v8-behind-the-scenes-february-edition/](https://benediktmeurer.de/2017/03/01/v8-behind-the-scenes-february-edition/)

[23] Mapbox pbf Contributors. Avoid a V8 deoptimization loop in readSVarint (mapbox/pbf#155) (2026) [https://github.com/mapbox/pbf/pull/155](https://github.com/mapbox/pbf/pull/155)

[24] NIST NVD. CVE-2026-6307 Detail (V8 JS-to-Wasm Lazy Deoptimization Type Confusion) (2026) [https://nvd.nist.gov/vuln/detail/CVE-2026-6307](https://nvd.nist.gov/vuln/detail/CVE-2026-6307)

[25] 0xsha. CVE-2026-6307: V8 JS-to-Wasm Lazy Deopt Type Confusion PoC (2026) [https://github.com/0xsha/CVE-2026-6307](https://github.com/0xsha/CVE-2026-6307)

[26] NIST NVD. CVE-2016-1678 Detail (V8 Lazy Deoptimization Heap Buffer Overflow) (2016) [https://nvd.nist.gov/vuln/detail/CVE-2016-1678](https://nvd.nist.gov/vuln/detail/CVE-2016-1678)

---

上一篇：[JS-09｜四级 JIT 编译器、去优化与沙箱｜TurboFan 到 Turboshaft：从 Sea-of-Nodes 转向 CFG IR、逃逸分析与范围推导](./09-turbofan-turboshaft-sea-of-nodes-cfg.md) · [目录](./README.md) · 下一篇：[JS-11｜四级 JIT 编译器、去优化与沙箱｜V8 Sandbox 内存安全隔离：外部指针表、CodePointerTable 与 JIT 漏洞防御](./11-v8-sandbox-pointer-tables-memory-safety.md)
