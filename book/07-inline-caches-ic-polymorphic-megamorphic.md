# JS-07｜解析、Ignition 字节码与内联缓存｜Inline Cache（IC）状态机：单态、多态、超态退化与 Prototype 链失效

> 源码基线：Node.js v26.15.1 LTS（commit `941629326e`，内置 V8 14.6.202.34）。Node.js 默认构建在 `common.gypi` 中保持 `v8_enable_pointer_compression = 0` 与 `v8_enable_sandbox = 0`，即 64 位全宽 8 B Tagged Pointer（`kTaggedSize = 8`，32 位有符号 `Smi`）；文中字节布局以 Node.js v26.15.1 默认 8 B 口径为准，并同步列出浏览器开启指针压缩与 V8 Sandbox（`kTaggedSize = 4`，31 位 `Smi`）的对照值。

## 导读 · 先给结论

JavaScript 对象在语言规范层面是动态键值映射，每次 `obj.prop` 读取或写入都要查找自身描述符与整条原型链。即便已有 Hidden Class（`Map`）与 `DescriptorArray`（见《JS-02》），若每次执行字节码都重新查表，热循环吞吐量仍会被属性查找拖垮。Inline Cache（IC，内联缓存）把「上次在此字节码位点见过的 `Map` 到字段偏移」的查找结果缓存在 `FeedbackVector` 槽位中，并把实时形状分布喂给 Maglev 与 Turboshaft 作为推测性优化依据[[23]](https://mathiasbynens.be/notes/shapes-ics)[[25]](https://mrale.ph/blog/2015/01/11/whats-up-with-monomorphism.html)。拆解 V8 14.6.202.34 `deps/v8/src/ic/`、`deps/v8/src/objects/{feedback-vector,property-cell,prototype-info,map,js-objects}.*` 与 `deps/v8/src/execution/protectors.*` 源码，整套机制收敛为四条结论：

- **八态单向格与 4 态多态悬崖**：`InlineCacheState` 共定义 8 个状态（`NO_FEEDBACK`、`UNINITIALIZED`、`MONOMORPHIC`、`RECOMPUTE_HANDLER`、`POLYMORPHIC`、`MEGADOM`、`MEGAMORPHIC`、`GENERIC`）[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)。常规访问沿 `0 -> 1 -> P(<=4) -> N` 单向退化，上限锁在 `DEFAULT_MAX_POLYMORPHIC_MAP_COUNT = 4`[[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)；第 5 个有效 `Map` 即落入超态，仅 Major GC `ClearSlots` 清空死弱引用方可重置。
- **Data-driven IC 用 31 位 Smi 替代运行时机器码生成**：V8 弃用 Full-codegen 动态补丁代码页，改以无堆分配 `Smi` 位域编码读写，由快照内置 CSA 处理器 `AccessorAssembler` 解码执行[[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.h)[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc)。`LoadHandler` 16 种与 `StoreHandler` 12 种 `Kind` 严守 31 位压缩 Smi 边界，仅原型链、过渡写与访问器分配 24–48 B（8 B 口径）的 `DataHandler`[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/data-handler.h)。
- **三张 60 KiB 两级 `StubCache` 托底超态，活跃对超 2,048 即颠簸**：每个 `Isolate` 持 `load`、`store`、`define_own` 三张独立表（合计 180 KiB on 8 B / 90 KiB on 4 B），各含 2,048 项 Primary 与 512 项 Secondary[[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.h)[[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.cc)。`calc/07.py` 仿真显示活跃对 ≤1,024 时双重未命中为 0.00%，突破 2,048 跃升至 13.40%，到 3,200 对达 34.32%。
- **弱 `NativeContext` `ValidityCell`、四态 `PropertyCell` 与 21 枚 `Protector`**：V8 14.6 在 `ValidityCell` 内写入 `MakeWeak(native_context)`，祖先原型改写时沿 `PrototypeInfo.prototype_users` 级联置为 `kClearedWeakValue`[[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)[[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)。全局属性经 `PropertyCell` 四态格驱动优化（旧版漏判失稳 `Map` 酿成 `CVE-2021-30632`[[29]](https://chromereleases.googleblog.com/2021/09/stable-channel-update-for-desktop.html)）；21 枚全 Isolate `Protector` 一旦触发即永久熔断并引发去优化[[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/protectors.h)。

![从代码补丁到数据驱动：V8 内联缓存三代演进](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-01.svg)

| 章节 | 核心问题 | 关键源码定位 |
|---|---|---|
| 1. 八态 IC 状态机与双槽反馈向量编码 | 为何存在 8 个状态与 4 Map 上限？弱引用槽位如何编码四态与复位？ | `globals.h`, `ic.{h,cc}`, `feedback-vector.cc`, `flag-definitions.h` |
| 2. Data-driven IC 位域编码与 CSA 快路径 | 31 位 Smi 如何装下字段偏移与属性描述？无栈帧汇编快路径如何省开销？ | `handler-configuration.{h,cc}`, `data-handler.h`, `accessor-assembler.cc` |
| 3. 超态退化与两级 `StubCache` 颠簸机理 | 3 张 60 KiB 两级表如何哈希与驱逐？活跃对超 2,048 为何引发雪崩？ | `stub-cache.{h,cc}`, `ic.cc`, `accessor-assembler.cc`, `calc/07.py` |
| 4. 原型链 `ValidityCell`、`PropertyCell` 与 21 枚 `Protector` | 原型改写如何级联清空整枝缓存？全局属性槽与 21 枚熔断器怎么触发去优化？ | `prototype-info.h`, `map.cc`, `js-objects.cc`, `property-cell.h`, `objects.cc`, `protectors.h`, `lookup.cc` |
| 5. 典型故障与公开事故 | Node.js WebStreams 闭包共享、TypeScript AST 超态、`CVE-2021-30632` 与算例 | `nodejs/node#67433`, `TypeScript#51880/#59198`, `v8/v8@6391d7a`, `calc/07.py` |
| 6. 生产排障与治理 Runbook | 12 条可立即执行的 `--log-ic` 采样、Protector 追踪、形状收敛与回归防线 | `--log-ic`, `--trace-protector-invalidation`, `--trace-prototype-users` |

---

## 1. Inline Cache 八态状态机与双槽反馈向量编码

### 1.1 从机器码补丁到数据驱动：为何内联缓存脱离代码页

Inline Cache 源于 Smalltalk-80 与 Self 虚拟机，依赖一个程序局部性事实：同一属性访问点在运行期见到的对象形状（`Map`）通常高度集中。缓存「上次 `Map` 到属性偏移」的映射，就能把描述符搜索与原型链遍历压缩为单次指针比对加固定偏移内存加载[[21]](https://v8.dev/blog/fast-properties)[[23]](https://mathiasbynens.be/notes/shapes-ics)。

早期 V8 在 Full-codegen 阶段采用「代码补丁式 IC」：每处属性访问编译为对原生 Stub 的 `call` 指令，未命中时在可执行页动态生成硬编码了新 `Map` 与偏移量的机器码 Stub，再原地覆写调用点跳转地址。这套路线暴露出三项瓶颈：不同偏移量与原型深度各自生成独立机器码导致基线代码占堆近三分之一；运行期动态写可执行页与现代操作系统 W^X 内存保护冲突并冲击指令缓存；Ignition 解释器使用只读字节码流（见《JS-06》），不存在可原地覆写的原生调用指令。

因此 V8 全面转向「数据驱动内联缓存（Data-driven IC）」[[22]](https://v8.dev/blog/fast-super)：机器码侧只保留一套编译进快照的通用 CSA 处理器（`deps/v8/src/ic/accessor-assembler.cc`），把「见过哪些 `Map`、如何取数」压缩为纯数据写入 `FeedbackVector` 槽位。运行期零机器码生成、零代码页改写，并直接充当 Maglev 与 Turboshaft 的类型反馈输入。

### 1.2 `InlineCacheState` 八态格与 `IC::SetCache` 单向迁移路径

打开 `deps/v8/src/common/globals.h` 第 1817–1834 行，V8 14.6.202.34 将 IC 状态空间定义为 8 个枚举值[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)：

```cpp
// deps/v8/src/common/globals.h:1817-1834
enum class InlineCacheState {
  NO_FEEDBACK,        // 不收集反馈（冷函数尚未分配 FeedbackVector）
  UNINITIALIZED,      // 从未执行
  MONOMORPHIC,        // 单态：仅见过 1 个接收者 Map
  RECOMPUTE_HANDLER,  // 同 Map 但原型链失效或 Map 废弃，需重算 Handler
  POLYMORPHIC,        // 多态：2–4 个有效 Map
  MEGADOM,            // 多类 DOM/API 对象共享同一原生访问器
  MEGAMORPHIC,        // 超态：超过多态上限，查两级全局 StubCache
  GENERIC,            // 通用态（主要为 CallIC），停止细粒度类型收集
};
```

`deps/v8/src/ic/ic.cc` 第 59–79 行的 `IC::TransitionMarkFromState` 为这 8 个状态赋予单字符标记，启用 `--log-ic` 时以 `old->new` 打印（如 `0->1`、`1->P`、`P->N`、`1->^`）[[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.cc)：

| 状态枚举 | 日志字符 | 触发条件与槽位语义 | 对 Maglev / Turboshaft 影响 |
|---|---|---|---|
| `NO_FEEDBACK` | `X` | 冷函数尚未分配 `FeedbackVector`（懒分配需扣尽 8 倍字节码长度预算） | 走 `LoadIC_NoFeedback` 通用桩，未入优化层 |
| `UNINITIALIZED` | `0` | 已分配 `FeedbackVector`，该位点从未执行 | JIT 视作冷分支，插入软去优化（Soft Deopt）哨兵 |
| `MONOMORPHIC` | `1` | 仅见过 1 个有效 `Map`（键控 IC 还需同名） | 黄金态：单次 `CheckMaps` 后直接内联偏移加载与常量折叠 |
| `RECOMPUTE_HANDLER` | `^` | 运行时过渡态：`Map` 未变，但原型 `ValidityCell` 失效或 `Map` 废弃 | 原地覆写新 `Handler` 维持原态，避免误判多态或超态 |
| `POLYMORPHIC` | `P` | 2 至 4 个有效 `Map`（`DEFAULT_MAX_POLYMORPHIC_MAP_COUNT = 4`） | 生成 2–4 路 `Map` 分派树，相同偏移的分支可合并 |
| `MEGADOM` | `D` | 需 `--mega-dom-ic` 且 `MegaDOMProtector` 完好；多类 API 共享 Getter | 跳过 4 态墙，经 `MegaDomHandler` 直调 API 模板函数 |
| `MEGAMORPHIC` | `N` | 有效 `Map` > 4，或键控 IC 键名变化且非 Wasm 特化 | 运行时查两级 `StubCache`，JIT 放弃形状内联退化为通用桩 |
| `GENERIC` | `G` | `CallIC` 见到多个不相关目标函数 | 按通用调用桩编译，不再内联被调函数 |

![八态内联缓存格：单态到超态单向退化路径](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-02.svg)

状态迁移主调度位于 `deps/v8/src/ic/ic.cc` 第 826–875 行的 `IC::SetCache`，通过四处 `[[fallthrough]]` 把整个单向退化格收拢在一个 `switch` 中[[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.cc)：

```cpp
// deps/v8/src/ic/ic.cc:826-875 (核心骨架)
void IC::SetCache(DirectHandle<Name> name, const MaybeObjectHandle& handler) {
  switch (state()) {
    case UNINITIALIZED:
      UpdateMonomorphicIC(handler, name);
      break;
    case RECOMPUTE_HANDLER:
    case MONOMORPHIC:
      if (IsGlobalIC()) { UpdateMonomorphicIC(handler, name); break; }
      if (UpdateOneMapManyNamesIC(name)) break;
      [[fallthrough]];
    case POLYMORPHIC:
      if (UpdatePolymorphicIC(name, handler)) break;
      if (UpdateMegaDOMIC(handler, name)) break;
      if (!is_keyed() || state() == RECOMPUTE_HANDLER) {
        CopyICToMegamorphicCache(name);
      }
      [[fallthrough]];
    case MEGADOM:
      ConfigureVectorState(MEGAMORPHIC, name);
      [[fallthrough]];
    case MEGAMORPHIC:
      UpdateMegamorphicCache(lookup_start_object_map(), name, handler);
      vector_set_ = true;
      break;
    default: UNREACHABLE();
  }
}
```

其中三处边界条件直接决定线上退化速度：

1. **多态硬上限 4 与废弃 `Map` 计数**：`IC::UpdatePolymorphicIC`（`ic.cc` 第 632–716 行）扫描槽内已有条目，统计 `deprecated_maps` 与可原地覆写的 `handler_to_overwrite`（包含同 `Map` 原型失效重算及 `IsTransitionOfMonomorphicTarget` 过渡后继）。第 687–692 行设双闸门：未计入新 `Map` 的 `number_of_valid_maps >= max_valid_polymorphic_map_count`（默认 `DEFAULT_MAX_POLYMORPHIC_MAP_COUNT = 4`），或 `deprecated_maps >= 4`，均返回 `false` 穿透入超态。即便最终形状收敛，槽内堆积 4 个未迁移废弃 `Map` 也会提前触发超态。
2. **死循环防线与超态预热**：若新旧 `Map` 与 `Handler` 完全相同且状态并非 `RECOMPUTE_HANDLER`（第 664–667 行），`UpdatePolymorphicIC` 主动返回 `false` 强制转超态，防止反复 Miss 死循环。而在跌入 `MEGAMORPHIC` 前夕，第 857–859 行的 `CopyICToMegamorphicCache(name)` 会把多态数组中已缓存的最多 4 组 `(Map, Handler)` 预先灌入全局 `StubCache`，避免紧接着爆发 4 次冷启动 C++ Miss。
3. **IC 类继承树**：`deps/v8/src/ic/ic.h` 第 27–370 行定义基类 `IC`，分化出 `LoadIC`（派生 `LoadGlobalIC`、`KeyedLoadIC`）与 `StoreIC`（派生 `StoreGlobalIC`、`KeyedStoreIC`、`StoreInArrayLiteralIC`）；对象字面量自有属性定义则走 `DefineNamedOwn`/`DefineKeyedOwn` 反馈槽种类与独立 `define_own_stub_cache_`[[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.h)。

### 1.3 `FeedbackVector` 双槽布局、弱 Map 编码与 GC `ClearSlots` 复位

Ignition 每处属性读写字节码在 `FeedbackVector` 中占连续 2 个 Tagged 槽（16 B on 8 B / 8 B on 4 B）：首槽 `feedback`（`slot + 0`）与次槽 `extra`（`slot + 1`）。`deps/v8/src/objects/feedback-vector.cc` 第 675–751 行的 `FeedbackNexus::ic_state()` 与第 644–664、1096–1144 行的 `Configure*` 不额外占用状态字节，直接靠首槽的弱引用位与只读哨兵符号反推出状态[[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.cc)：

![双槽反馈向量编码：四态槽位布局与弱引用对比](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-03.svg)

- **`UNINITIALIZED`**：双槽均为只读 `UninitializedSymbol`。
- **`MONOMORPHIC`（命名属性）**：`slot + 0` 存 `MakeWeak(*receiver_map)`（指针低两位 `0b11`），`slot + 1` 直接存 Smi Handler 或 `DataHandler`，零额外堆分配。
- **`POLYMORPHIC`（2–4 Map）**：`ConfigurePolymorphic` 分配长度 `2 * receiver_count` 的 `WeakFixedArray` 交错存放 `[Weak(Map_i), Handler_i]`，且将未废弃 `Map` 排在前、废弃 `Map` 排在后；`slot + 0` 强引用该数组，`slot + 1` 置 `UninitializedSentinel()`（`SKIP_WRITE_BARRIER`）。含 2 槽对象头，2、3、4 态数组在 8 B 口径下分别占 48 B、64 B、80 B（4 B 下 24 B、32 B、40 B，见 `calc/07.py`）。
- **`MEGAMORPHIC`**：`slot + 0` 写 `MegamorphicSymbol`，`slot + 1` 写 `IcCheckType` Smi（标记元素或命名属性），双槽跳过写屏障，原多态数组可被下次 GC 回收。
- **`MEGADOM`**：`slot + 0` 写 `MegaDOMSymbol`，`slot + 1` 写 `MegaDomHandler`（内部弱引用 `FunctionTemplateInfo` 与 `NativeContext`）。

弱引用 `MakeWeak(Map)` 的设计目标是防止热函数的 `FeedbackVector` 永久钉死历史上短命的动态类及其过渡树。Major GC 清理死 `Map` 后，槽内弱指针变为 `kClearedWeakValue`；随后的 `FeedbackVector::ClearSlots`（`feedback-vector.cc` 第 417–435 行）遍历各槽调用 `FeedbackNexus::Clear`，可将全部弱引用失效的单态或多态槽重置回 `UNINITIALIZED`。但超态槽内已无弱 `Map`，因此常规执行中一旦步入 `MEGAMORPHIC` 便不会自行恢复。

### 1.4 命名 IC 与键控 IC 差异，以及 Wasm `OneMapManyNames` 特化

命名属性 `obj.x` 的键名固化在字节码常量池，`ConfigureMonomorphic` 传入空 `name`，直接用双槽存 `Weak(Map)` 与 `Handler`。而键控属性 `obj[k]`（`KeyedLoadIC`/`KeyedStoreIC`）在 `k` 为属性名时，需同时记住键名与 `Map`：`feedback-vector.cc` 第 1105–1110 行将内部化 `Name` 写入 `slot + 0`，另分配 2 元 `WeakFixedArray` 放入 `slot + 1` 存 `[Weak(Map), Handler]`。只要下一次执行时键名 `k` 换了字符串，`UpdatePolymorphicIC` 第 635–637 行的 `nexus()->GetName() != *name` 立即返回 `false`——即便 `obj` 永远是同一个 `Map`，普通 JS 对象的键控命名访问（如 `for (const k of keys) sum += obj[k]`）也会在第 2 轮循环直接跳过多态、直落 `MEGAMORPHIC`。

唯一特例是 `ic.cc` 第 609–630 行的 `IC::UpdateOneMapManyNamesIC`：针对 WebAssembly GC 对象（`IsWasmObjectMap`），同一 `Map` 遇到不同键名时，V8 安装绑定该 `Map` 的 `LoadGeneric`/`StoreGeneric` Smi Handler 留住 `Map` 信息喂给优化编译器；普通 JS 对象则直接转入超态查表或通用桩。

---

## 2. Data-driven IC：`LoadHandler`/`StoreHandler` 位域编码与 `AccessorAssembler` 快速路径

### 2.1 `LoadHandler` 16 种 `Kind` 与 `StoreHandler` 12 种 `Kind` 的 31 位 Smi 压缩极限

Data-driven IC 的性能基石是把高频属性读写编码进单枚无堆分配 `Smi`。为同时兼容浏览器指针压缩构建（`kSmiValueSize = 31`）与 Node.js 默认 64 位非压缩构建（`kSmiValueSize = 32`），`deps/v8/src/ic/handler-configuration.h` 用编译期 `static_assert(...::kLastUsedBit < kSmiValueSize)` 把所有 Smi Handler 严格锁死在 31 位以内[[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.h)。

`LoadHandler::Kind`（第 49–67 行）共 16 种枚举值，恰好填满最低 4 位 `KindBits`：`kElement`、`kElementWithTransition`、`kIndexedString`、`kNormal`、`kGlobal`、`kField`、`kConstantFromPrototype`、`kAccessorFromPrototype`、`kNativeDataProperty`、`kApiGetter`、`kInterceptor`、`kSlow`、`kProxy`、`kNonExistent`、`kModuleExport`、`kGeneric`。`StoreHandler::Kind`（第 261–276 行）共 12 种：`kField`、`kConstField`、`kAccessorFromPrototype`、`kNativeDataProperty`、`kSharedStructField`、`kApiSetter`、`kGlobalProxy`、`kNormal`、`kInterceptor`、`kSlow`、`kProxy`、`kGeneric`。

```cpp
// deps/v8/src/ic/handler-configuration.h:67-113, 300-318 (位域关键定义)
// LoadHandler kField (JS): 共 20 bit
using KindBits          = base::BitField<Kind, 0, 4>;                  // bit 0..3
using DoAccessCheckBits = KindBits::Next<bool, 1>;                     // bit 4
using LookupStartBits   = DoAccessCheckBits::Next<bool, 1>;            // bit 5
using IsWasmStructBits  = LookupStartBits::Next<bool, 1>;              // bit 6
using IsInobjectBits    = IsWasmStructBits::Next<bool, 1>;             // bit 7
using IsDoubleBits      = IsInobjectBits::Next<bool, 1>;               // bit 8
using FieldIndexBits    = IsDoubleBits::Next<unsigned, 10 + 1>;        // bit 9..19

// StoreHandler kField: 共 31 bit (紧贴 31-bit Smi 上限)
using DescriptorBits     = LookupStartBits::Next<unsigned, 10>;        // bit 6..15
using StoreInobjectBits  = DescriptorBits::Next<bool, 1>;              // bit 16
using RepresentationBits = StoreInobjectBits::Next<Representation::Kind, 3>; // bit 17..19
using StoreFieldIdxBits  = RepresentationBits::Next<unsigned, 10 + 1>; // bit 20..30
```

![Smi 位域压榨极限：读写处理器占满 31 位边界](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-04.svg)

按 `calc/07.py` 逐位核算，四条主力 Smi 分支的位宽预算如下：

| Handler 分支 | 位域拆解（低位到高位） | 已用位宽 | 31 位压缩 Smi 余量 | 32 位 Node Smi 余量 |
|---|---|---|---|---|
| `LoadHandler` JS `kField` | `Kind`(4) + `AccessChk`(1) + `LookupStart`(1) + `IsWasm`(1) + `IsInobj`(1) + `IsDouble`(1) + `FieldIndex`(11) | 20 bit | 11 bit | 12 bit |
| `LoadHandler` WasmStruct `kField` | `Kind`(4) + `AccessChk`(1) + `LookupStart`(1) + `IsWasm=1`(1) + `WasmFieldType`(4) + `WasmFieldOffset`(20) | 31 bit | 0 bit | 1 bit |
| `LoadHandler` JS `kElement` | `Kind`(4) + `AccessChk`(1) + `LookupStart`(1) + `AllowOOB`(1) + `IsWasmArr`(1) + `IsJsArray`(1) + `AllowHole`(1) + `ElementsKind`(8) | 18 bit | 13 bit | 14 bit |
| `StoreHandler` `kField` / `kConstField` | `Kind`(4) + `AccessChk`(1) + `LookupStart`(1) + `Descriptor`(10) + `IsInobj`(1) + `Representation`(3) + `FieldIndex`(11) | 31 bit | 0 bit | 1 bit |

`StoreHandler` `kField` 需要携带 10 位 `DescriptorBits`（`kDescriptorIndexBitCount = 10`，`property-details.h` 第 242 行[[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)）与 3 位 `RepresentationBits` 来执行运行时写类型守卫，恰好占满 31 位压缩 Smi（0 位余量）；`LoadHandler` 的 WasmStruct 分支同样以 20 位字段偏移（1 MiB）顶满 31 位。这也是 V8 快属性上限锁死在 `kMaxNumberOfDescriptors = (1 << 10) - 4 = 1,020` 的底层位宽硬约束。

### 2.2 堆上 `DataHandler`：原型链读、过渡写与访问器载体

单枚 `Smi` 无法容纳指针引用。涉及原型链属性读取（`LoadHandler::LoadFromPrototype`）、不存在属性读取（`LoadHandler::LoadNonExistent`，缓存复用在 `PrototypeInfo::cached_handler[2]` 中以节省分配[[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/prototype-info.h)）、访问器 Getter/Setter、C++ `Interceptor` 或慢对象过渡写时，V8 在堆上分配 `DataHandler` 子类（`LoadHandler` / `StoreHandler`）[[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.cc)[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/data-handler.h)：

```cpp
// deps/v8/src/objects/data-handler.h:60-66
  TaggedMember<UnionOf<Smi, Code>> smi_handler_;   // +8 B (8B) / +4 B (4B)
  TaggedMember<UnionOf<Smi, Cell>> validity_cell_; // +16 B (8B) / +8 B (4B)
  FLEXIBLE_ARRAY_MEMBER(TaggedMember<MaybeObject>, data); // 0..3 槽
```

加上基类 `StructLayout` 的 `map` 头，按 `calc/07.py` 核算，`DataHandler` 在 8 B 口径下为 24 B（0 data）、32 B（1 data）、40 B（2 data）或 48 B（3 data），4 B 压缩下减半为 12–24 B。`smi_handler_` 内部仍复用完全相同的 Smi 位域编码；而快属性过渡写 `StoreHandler::StoreTransition`（`handler-configuration.cc` 第 359–410 行）更进一步省掉了 `DataHandler`：当目标 `transition_map` 不是字典 `Map` 时，直接把原型 `validity_cell` 写入 `transition_map->prototype_validity_cell`，再将 `MaybeObjectHandle::Weak(transition_map)` 直接作为 Handler 存入反馈槽[[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.cc)。

### 2.3 `AccessorAssembler` 汇编快路径：无栈帧直出与四级探查

Ignition 字节码与 Sparkplug 基线机器码的属性读写均交由 `deps/v8/src/ic/accessor-assembler.cc` 生成的原生 CSA 桩执行[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc)：

![LoadIC 汇编快慢路径：四级探查与运行时回退](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-05.svg)

1. **零栈帧单态直出（`LoadIC_BytecodeHandler` & `TryMonomorphicCase`，第 70–99、3266–3298 行）**：源码注释专门指出，该函数经过手工调优以对单态字段/常量及多态前 2 项省略栈帧构建（frame omission）。`TryMonomorphicCase` 给接收者 `Map` 打上弱引用低位标记 `MakeWeak`，从 `vector + header_size + slot * 8` 读出首槽执行单条 `TaggedEqual`；命中即从 `+kTaggedSize` 取出 `handler` 跳入解码。
2. **Smi `kField` 直接偏移加载（`HandleLoadField`，第 418–447 行）**：解出 11 位 `FieldIndexBits` 左移乘 `kTaggedSize`，凭 `IsInobjectBits` 选定对象本体或外挂 `PropertyArray`，一条加载指令取数；若 `IsDoubleBits == 0` 直接返回累加器。若为拆箱双精度字段（`IsDoubleBits == 1`），则核验非 Smi 且为 `HeapNumber` 后取浮点值重新装箱（`rebox_double`），避免泄漏可变内部槽指针。
3. **多态逆序线性扫描（`HandlePolymorphicCase`，第 101–143 行）**：单态失配后验证 `feedback` 是 `WeakFixedArray`，从 `length - 2` 步进 `-2` 倒序扫完最多 4 对 `[Weak(Map), Handler]`。倒序遍历可在循环尾仅与 `0` 比较，省去一个寄存器存放长度上限。
4. **超态查表与运行时慢路径（`LoadIC_Noninlined`，第 3555–3586 行）**：若 `feedback` 为 `MegamorphicSymbol`，调用 `TryProbeStubCache` 依次探查 `load_stub_cache_` 的 Primary 与 Secondary 表；若为 `MegaDOMSymbol` 则进 `TryMegaDOMCase`。仍未命中才构建 `ExitFrame` 切入 C++ `Runtime::kLoadIC_Miss`，由 `LookupIterator` 查表计算新 Handler 并回填。

### 2.4 `LoadSuperIC` 与 `TryMegaDOMCase`：`super.x` 与 API 对象特化

- **`LoadSuperIC` 分离 `receiver` 与 `lookup_start_object`**：`super.x` 要求从 HomeObject 原型（`lookup_start_object`）起步查属性，但调用 Getter 时传入的 `this` 仍为子类实例（`receiver`）[[22]](https://v8.dev/blog/fast-super)。V8 通过 `LdaNamedPropertyFromSuper` 与 `AccessorAssembler::LoadSuperIC`（第 3386–3430 行）按 `lookup_start_object` 的 `Map` 建缓存，同时透传 `receiver`，使 `super` 享有完整的单态/多态/超态快路径。
- **`TryMegaDOMCase` 绕开 4 态墙**：数十种 DOM/C++ 嵌入器子类各自持有不同 `Map`，却共享同一底层 `FunctionTemplateInfo` Getter。开启 `--mega-dom-ic` 且 `MegaDOMProtector` 有效时，`IC::UpdateMegaDOMIC`（`ic.cc` 第 550–607 行）确认对象属 `JSApiObject` 且为简单 API 回调后切入 `MEGADOM`；`TryMegaDOMCase`（`accessor-assembler.cc` 第 145–193 行）校验 `IsJSApiObjectMap`、无访问检查位与 `MegaDOMProtector` 有效后直接尾调 `Builtin::kCallFunctionTemplate_Generic`，避免挤爆 `StubCache`。

---

## 3. 超态退化与两级 `StubCache`：哈希算法、驱逐机制与颠簸拐点

### 3.1 `Isolate` 三张独立 `StubCache` 与 180 KiB 内存几何

进入 `MEGAMORPHIC` 后，反馈槽只存 `MegamorphicSymbol`，不再持有任何局部 `Map`。为避免每次超态读写都坠入 C++，每个 `Isolate` 在 `deps/v8/src/execution/isolate.h` 第 2594–2596 行持有三张独立的全局两级哈希缓存，经 `IC::stub_cache()`（`ic.cc` 第 932–944 行）按语义分流[[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.cc)：

- `load_stub_cache_`：服务超态 `LoadIC`、`KeyedLoadIC`、`LoadSuperIC`；
- `store_stub_cache_`：服务超态 `StoreIC`、`KeyedStoreIC` 普通赋值；
- `define_own_stub_cache_`：独立服务 `DefineNamedOwnIC` 与 `DefineKeyedOwnIC`（自有属性定义语义不同，隔离防混用）；`HasIC`（`in` 运算）被排除在外。

`deps/v8/src/ic/stub-cache.h` 第 34–92 行写死了三张表的物理尺寸[[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.h)：

```cpp
// deps/v8/src/ic/stub-cache.h:34-43, 86-91
struct Entry {
  StrongTaggedValue key;    // 内部化 Name（空槽为 empty_string）
  TaggedValue       value;  // Handler（空槽为 Builtin::kIllegal）
  StrongTaggedValue map;    // 接收者 Map（空槽为 Smi::zero()）
};
static const int kCacheIndexShift    = Name::HashBits::kShift; // 2
static const int kPrimaryTableBits   = 11;                     // 2,048 项
static const int kSecondaryTableBits = 9;                      // 512 项
```

按 `calc/07.py` 精确核算：单条 `Entry` 含 3 个 Tagged 字段，在 8 B 口径下占 24 B（4 B 下 12 B）；单张 `StubCache` 包含 2,048 项 Primary（48 KiB on 8 B）与 512 项 Secondary（12 KiB on 8 B），共 2,560 项、占 60 KiB（4 B 下 30 KiB）；全 `Isolate` 3 张表合计 180 KiB（4 B 下 90 KiB），恰好落入现代 CPU 的 L2 私有缓存容量区间，避免了表过大导致的 L3/DRAM 延迟。因为 `Entry` 以强引用持有 `key` 与 `map`（且断言二者不在年轻代），每次 Major GC 都会调用 `StubCache::Clear()` 将全部 2,560 槽清空，防止泄漏废弃 `Map`。

### 3.2 Primary 与 Secondary 双哈希公式与 Victim 驱逐策略

为了在 CSA 汇编里实现定长无循环探查，`StubCache` 弃用拉链与线性探测，采用两级直映 + Victim 退位设计（`deps/v8/src/ic/stub-cache.cc` 第 32–56、89–119 行）[[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.cc)：

```cpp
// deps/v8/src/ic/stub-cache.cc:32-56
int StubCache::PrimaryOffset(Tagged<Name> name, Tagged<Map> map) {
  uint32_t field = name->RawHash();
  uint32_t map_low32bits =
      static_cast<uint32_t>(map.ptr() ^ (map.ptr() >> kPrimaryTableBits));
  return (map_low32bits + field) & ((kPrimaryTableSize - 1) << kCacheIndexShift);
}

int StubCache::SecondaryOffset(Tagged<Name> name, Tagged<Map> old_map) {
  uint32_t key = static_cast<uint32_t>(old_map.ptr()) + static_cast<uint32_t>(name.ptr());
  key = key + (key >> kSecondaryTableBits);
  return key & ((kSecondaryTableSize - 1) << kCacheIndexShift);
}
```

设计中三处工程取舍极为考究：

1. **正交双哈希防短名共振**：Primary 混用 `name->RawHash()` 与折叠 `map` 地址；Secondary 弃用内容哈希，改用 `name` 与 `map` 指针地址相加折叠，避免压缩代码里的单字母属性名在两级表中同时撞槽。
2. **零右移字节偏移缩放**：`Name::HashBits` 从 bit 2 起步（低 2 位是 `HashFieldTypeBits`），因此直接掩码保留低 2 位零就得到了 `index * 4`。汇编 `TryProbeStubCacheTable`（`accessor-assembler.cc` 第 3200–3202 行）仅乘以 `kMultiplier = sizeof(Entry) >> 2`（8 B 下乘 6、4 B 下乘 3）即直达精确字节偏移[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc)。
3. **Primary 驱逐退位入 Secondary**：`StubCache::Set` 覆写 Primary 槽前，若原槽有效，则计算 `SecondaryOffset(old_name, old_map)` 将旧条目搬移至 Secondary 槽（覆盖 Secondary 原值），再写入新条目。

### 3.3 `TryProbeStubCache` 汇编探查与全进程串扰

`AccessorAssembler::TryProbeStubCache`（`accessor-assembler.cc` 第 3229–3262 行）按固定两跳探查：先查 Primary 比对内部化指针 `cached_key == name` 与 `cached_map == map`，未命中再查 Secondary；两次均未命中则累加 `megamorphic_stub_cache_misses` 并跌进 C++ `Runtime::kLoadIC_Miss`[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc)。由于整条主线程（同一 `Isolate`）的所有框架、业务与日志序列化代码共享同一张 2,560 槽的 `load_stub_cache_`，旁路模块产生的大批量超态 `(Map, Name)` 对会持续冲刷主业务热条目，形成隐蔽的跨模块性能串扰。

### 3.4 200,000 次探查仿真：活跃对突破 2,048 的颠簸拐点

`calc/07.py` 严格复刻 `StubCache::Set` 的 Primary 覆盖与 Secondary 退位逻辑，以固定种子 `20261223` 对 $`M`$ 个等概率活跃 `(Map, Name)` 对做 200,000 次探查，并对照理论 Primary 碰撞率 $`1 - (1 - 1/2048)^{M-1}`$：

![三张 60 KiB 两级缓存：活跃对超容触发颠簸](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-06.svg)

仿真结果划出清晰的三段式边界：

- **安全区间（$`M \le 1,024`$）**：即使 `M = 1,024` 时理论 Primary 冲突率已达 39.32%，512 槽 Secondary Victim 表仍把双重未命中稳稳压在 0.00%（Primary 79.43% + Secondary 20.57%），仅增加约两成的二次哈希成本。
- **拐点撕裂（$`M = 2,048`$）**：活跃对追平 Primary 表容量，Primary 命中跌至 63.41%，Secondary 救回 23.20%，双重未命中从 0.00% 突跳至 13.40%，开始高频跨入 C++ `LoadIC_Miss`。
- **全面颠簸（$`M = 3,200 \sim 4,096`$）**：活跃对越过总容量 2,560 来到 3,200 时，Primary 命中跌破半数（49.73%），双重未命中飙至 34.32%；到 4,096 对时达 44.53%，近半数属性读沦为 C++ 运行时调用。

---

## 4. Prototype 链 `ValidityCell`、`PropertyCell` 状态机与 21 枚全 Isolate `Protector`

### 4.1 `PrototypeInfo`、`PrototypeUsers` 弱链表与 V8 14.6 弱 `NativeContext` `ValidityCell`

读取原型链上的属性或验证属性不存在时，仅比对实例自身 `Map` 无法保证祖先原型未被修改；逐跳查链又会破坏 IC 的 O(1) 优势[[24]](https://mathiasbynens.be/notes/prototypes)。V8 在 `deps/v8/src/objects/prototype-info.h` 与 `deps/v8/src/objects/map.cc` 中实现了「写时反向失效、读时单指令核验」架构[[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/prototype-info.h)[[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)：

1. **原型专属 `Map` 与 `PrototypeInfo`**：对象作为原型使用时经 `JSObject::OptimizeAsPrototype` 获配独立原型 `Map` 并挂接 80 B（8 B 口径）/ 40 B（4 B 口径）的 `PrototypeInfo`（10 个 Tagged 槽）。
2. **`PrototypeUsers` 反向弱链表**：首次为原型链分配有效性单元时，`Map::GetOrCreatePrototypeChainValidityCell`（`map.cc` 第 2506–2549 行）调用 `JSObject::LazyRegisterPrototypeUser`，把当前原型 `Map` 弱登记进父原型的 `prototype_users`（`WeakArrayList`），下标 0 维护空闲槽链表以复用槽位。
3. **V8 14.6 `ValidityCell` 编码演进**：区别于旧资料常写的 `Smi(1)/Smi(0)`，V8 14.6.202.34 在 `map.cc` 第 2540–2548 行把 `MakeWeak(native_context)` 写入新建 `ValidityCell`，并以 `Map::kPrototypeChainInvalid = kClearedWeakValue` 作为失效哨兵（`map.h` 第 548–554 行；仅当直接原型是 `null` 或 `JSProxy` 时置 `kNoValidityCellSentinel = Smi::zero()`）[[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)。这样既支持 O(1) 失效比对，又能在整个 `NativeContext`（如 `vm.Context` 或 `iframe`）被 GC 回收时自动借弱引用清空令旧缓存失效。

```cpp
// deps/v8/src/objects/map.cc:2540-2548
Handle<Cell> cell = isolate->factory()->NewCell();
Tagged<NativeContext> native_context = validity_cell_holder_map->map()->native_context();
cell->set_maybe_value(MakeWeak(native_context));
validity_cell_holder_map->set_prototype_validity_cell(*cell, kRelaxedStore);
```

### 4.2 `InvalidatePrototypeChainsInternal` 级联失效树与单指令守卫

任一原型发生属性增删、描述符改动或原型链重挂，V8 即调用 `JSObject::InvalidatePrototypeChains`（`deps/v8/src/objects/js-objects.cc` 第 5237–5326 行）[[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)：

![原型链失效传播树：一次改写清空整枝缓存](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-07.svg)

`InvalidatePrototypeChainsInternal` 以「单链循环 + 多分叉递归」遍历 `prototype_users` 弱链表下所有后代原型 `Map`，逐个执行 `InvalidateOnePrototypeValidityCellInternal`：把 `prototype_validity_cell` 原地改为 `Map::kPrototypeChainInvalid`（`SKIP_WRITE_BARRIER`），清空 `prototype_chain_enum_cache` 与 2 个 `cached_handler` 槽，并在字典原型常量追踪开启时调用 `DependentCode::DeoptimizeDependencyGroups(..., kPrototypeCheckGroup)` 触发去优化。

热路径上，无论原型链多深，所有 `DataHandler` 仅需在 `AccessorAssembler::CheckPrototypeValidityCell`（`accessor-assembler.cc` 第 2000–2017 行）读一次 `cell->maybe_value` 并与 `PrototypeChainInvalidConstant()` 比对一次，不等即放行，相等即转入 `miss`[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc)。这也解释了为何运行期改动 `Object.prototype` 极具破坏力：它居于几乎所有用户对象原型树的根部，一次修改即可沿 `prototype_users` 瞬间击穿全进程所有子类的 `ValidityCell`，诱发集中 `RECOMPUTE_HANDLER`（`^`）重建风暴。

### 4.3 `LoadGlobalIC` 与 `PropertyCell` 四态退化机制

全局对象底层采用 `GlobalDictionary` 哈希表，V8 为其中每条全局属性分配一枚 40 B（8 B 口径）/ 20 B（4 B 口径）的 `PropertyCell`（5 个 Tagged 字段：`map`、`name`、`property_details_raw`、`value`、`dependent_code`，`deps/v8/src/objects/property-cell.h`）[[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-cell.h)。`LoadGlobalIC` 首次命中数据属性后通过 `ConfigurePropertyCellMode`（`ic.cc` 第 915 行）直接将弱 `PropertyCell` 写入反馈槽；热路径 `LoadGlobalIC_TryPropertyCellCase`（`accessor-assembler.cc` 第 3689–3710 行）绕开全局哈希表直读 `cell->value`，仅检验非 `the_hole` 即返值[[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.cc)[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc)。

每枚 `PropertyCell` 还在 `property_details_raw` 中维护单向状态机 `PropertyCellType`（`property-details.h` 第 253–263 行[[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)；跃迁逻辑 `UpdatedType` 与 `RemainsConstantType` 位于 `objects.cc` 第 6091–6175 行[[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/objects.cc)）：

![全局属性槽四态退化与 Protector 永久熔断](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-08.svg)

- **`kUndefined`（1）**：全局属性初建为 `undefined`；
- **`kConstant`（2）**：首次赋非 `undefined` 值，JIT 可将其直接常量折叠进机器码；
- **`kConstantType`（3）**：重新赋值但仍满足 `RemainsConstantType`（同为 `Smi`，或同为 `HeapObject` 且 `Map` 相同且 `map->is_stable()`），JIT 仍可省略 `CheckMaps` 按定型布局访问；
- **`kMutable`（0 / `kNoCell`）**：跨类型赋值或 `Map` 失稳后进入终态，放弃常量与类型特化；
- **去优化联动**：`kInTransition`（4）为后台线程可见的过渡哨兵；`PrepareForAndSetValue` 在状态变化或转为只读时调用 `DependentCode::DeoptimizeDependencyGroups(..., kPropertyCellChangedGroup)` 强制去优化全部依赖机器码。

### 4.4 21 枚全 Isolate `Protector` 清单与永久熔断代价

ECMAScript 规范允许用户改写内置原型或 `Symbol` 属性（如 `Array.prototype[0]`、`Symbol.species`、`Symbol.iterator`、`Promise.prototype.then`），若每次数组读洞、展开运算或 `await` 都完整查链，热路径吞吐将直接受挫。V8 在 `deps/v8/src/execution/protectors.h` 第 15–103 行通过 `DECLARED_PROTECTORS_ON_ISOLATE` 为每个 `Isolate` 预置了 21 枚特殊 `PropertyCell`（`Protector`）：

| 分类 | `Protector` 名称（共 21 枚） | 保护的核心快路径假设 | 典型熔断触发动作（`lookup.cc` / 运行时） |
|---|---|---|---|
| 数组与集合（7 枚） | `NoElements`、`ArrayIteratorLookupChain`、`ArraySpeciesLookupChain`、`IsConcatSpreadableLookupChain`、`TypedArraySpeciesLookupChain`、`MapIteratorLookupChain`、`SetIteratorLookupChain` | `Array/Object.prototype` 无索引元素；内置容器迭代器、`Symbol.species` 与 `Symbol.isConcatSpreadable` 干净 | 给 `Array/Object.prototype` 写数字索引；改写 `Symbol.iterator`、`constructor` 或 `%IteratorPrototype%` |
| 字符串与正则（5 枚） | `StringIteratorLookupChain`、`StringLengthOverflowLookupChain`、`StringWrapperToPrimitive`、`NumberStringNotRegexpLike`、`RegExpSpeciesLookupChain` | 原始串迭代无副作用；`String/Number.prototype` 无正则类 `Symbol`；正则物种与包装器转换未篡改 | 改写 `String.prototype[Symbol.iterator]`、`Symbol.replace` 或修改包装器 `valueOf`/`toString` |
| Promise 异步（4 枚） | `PromiseHook`、`PromiseThenLookupChain`、`PromiseResolveLookupChain`、`PromiseSpeciesLookupChain` | 无 PromiseHook；`Promise.prototype.then`、`Promise.resolve` 与 `constructor` 未覆写 | 注册 `async_hooks` PromiseHook、覆写 `Promise.prototype.then` 或替换 `constructor` |
| 引擎与宿主（5 枚） | `ArrayBufferDetaching`、`MegaDOM`、`NoProfiling`、`NoUndetectableObjects`、`NoDateTimeConfigurationChange` | 无 ArrayBuffer detach、DOM 原型干净、未开剖析、无不可探测对象、时区未变 | detach `ArrayBuffer`、改 DOM 原型、启动 CPU Profiler、改进程时区 |

全部 21 枚 `Protector` 遵循同一熔断逻辑（`protectors.cc` 第 48–60 行，`objects.cc` 第 6178–6186 行）[[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/objects.cc)：初值 `kProtectorValid = 1`，一旦 `LookupIterator::UpdateProtector`（`deps/v8/src/objects/lookup.cc` 第 200–385 行）监测到红线修改即调用 `InvalidateProtector` 将其原子置为 `kProtectorInvalid = 0`，同时通过 `DependentCode::DeoptimizeDependencyGroups` 清理全 Isolate 依赖机器码[[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/lookup.cc)。

需要格外留意的是：`Protector` 熔断是不可逆且跨上下文波及全 `Isolate` 的。即便立刻 `delete` 掉污染属性，`NoElementsProtector` 也不会恢复为 `1`；直到进程重启，所有 `HOLEY` 数组空洞读（`accessor-assembler.cc` 第 702 行）与字符串越界读（第 736 行）都将永久绕离快路径。在测试环境挂载 `--trace-protector-invalidation`（`flag-definitions.h` 第 1054 行）即可第一时间抓出暗中篡改原型的依赖[[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。

---

## 5. 典型故障与公开事故：共享反馈向量、AST 形状爆炸与全局属性零日漏洞

### 5.1 【公开事故】Node.js WebStreams（`nodejs/node#67433`）：闭包工厂共享 `FeedbackVector` 致全链路 brand check 超态退化

2026 年 11 月，Node.js 在 WebStreams 性能优化第 25 轮改造（PR `nodejs/node#67433`，2026-11-16 合入）中定位了一起典型的闭包共享反馈槽超态事故[[26]](https://github.com/nodejs/node/pull/67433)。

- **根因链路**：WebStreams 的每次 `read()`、`write()`、`enqueue()` 与访问器入口均需执行品牌校验（`isReadableStream`、`isWritableStreamDefaultWriter`、`isTransformStreamDefaultController` 等）。此前这些校验函数全由单一工厂 `isBrandCheck(brand)` 批量返回闭包。在 V8 内部，同一函数字面量创建的闭包共享同一个 `FeedbackVector`，于是所有不同流类的对象全部汇流到同一处 `value[kState]` 与 `value[kType]` `LoadIC` 槽位，接收者 `Map` 数量越过 4 个上限，导致整条 WebStreams 热路径的品牌校验全面退化为 `MEGAMORPHIC`。
- **修复与实测收益**：PR `#67433` 移除 `isBrandCheck` 工厂，将每项品牌校验改为独立的具名函数以隔离 `FeedbackVector`。一手实测显示：交替校验不同流类的微基准单次耗时从约 53 ns 降至约 22 ns（降幅 58.49%，吞吐提升 2.41 倍，见 `calc/07.py`）；单核绑核 20 轮 `benchmark/compare.js` 测试中，`webstreams/readable-read.js` 提速 5.91%、`webstreams/pipe-through.js`（`kind='transform'`）提速 3.28%、`webstreams/encoding-streams.js`（`kind='decode'`）提速 2.48%，其余 31 组无统计回归[[26]](https://github.com/nodejs/node/pull/67433)。

### 5.2 【公开事故】Microsoft TypeScript（`#51880` / `#59198`）：AST `Node` 与 `Symbol` 形状越界引爆全编译器超态悬崖

TypeScript 编译器在 2022 至 2024 年间两次集中治理了 V8 多态 4 形状墙导致的全链路超态退化[[27]](https://github.com/microsoft/TypeScript/pull/51880)[[28]](https://github.com/microsoft/TypeScript/issues/59198)。

- **根因链路**：`tsc` 最热的 `switch (node.kind)`、`is*` 类型守卫与 `addDeclarationToSymbol` 反复读取 `Node`、`Type`、`Symbol` 的公共字段。但旧版将各语法节点与符号变体（`Symbol`、`TransientSymbol`、`MappedSymbol`、`ReverseMappedSymbol`）的专属可选字段直接平铺在顶层实例上，使接收者 `Map` 数量膨胀至数十个，所有核心分发点的 `LoadIC` 均锁死在 `MEGAMORPHIC`，不仅运行期频繁查 `StubCache`，更阻断了 JIT 的字段偏移内联。
- **两阶段治理与实测数据**：
  1. **Symbol 单态化（PR `microsoft/TypeScript#51880`，2022-12）**：将 `SymbolLinks` 可选字段统一迁入每个 `Symbol` 无条件初始化的 `links` 属性，彻底稳定 `Symbol` 的 `Map` 形状，使符号访问回归 `MONOMORPHIC`[[27]](https://github.com/microsoft/TypeScript/pull/51880)。
  2. **AST `Node` / `Type` / `Signature` 外壳单态化（Issue `#59198` & PR `#58928`，2024-07）**：保留 `pos`、`end`、`kind`、`id`、`data` 在单态外壳上，将子变体字段下沉到 `this.data` 并以原型访问器兼容 API。PR `#58928` 实测总编译耗时平均缩短 16.0%（10.5%–23.7%）、类型检查（checker）耗时平均缩短 20.8%（16.6%–26.8%），仅增加 2.7%（1.9%–4.4%）堆内存；分项贡献为 AST `Node` 3.3%–9%、`Type` 4.1%–20%、`Signature` 0.45%–1.72%[[28]](https://github.com/microsoft/TypeScript/issues/59198)。

### 5.3 【公开事故】Google Chrome / V8（`CVE-2021-30632`）：`PropertyCell` `kConstantType` 漏判不稳定 `Map` 致在野零日类型混淆

2021 年 9 月 13 日，Google 发布 Chrome `93.0.4577.82` 紧急修复已确认在野利用的零日漏洞 `CVE-2021-30632`（`crbug/1247763`，CVSS 8.8，入选 CISA KEV）[[29]](https://chromereleases.googleblog.com/2021/09/stable-channel-update-for-desktop.html)。

- **根因链路**：当全局属性 `x` 的 `PropertyCell` 处于 `PropertyCellType::kConstantType` 时，旧版 TurboFan `JSNativeContextSpecialization::ReduceGlobalAccess` 编译赋值 `store(y) { x = y; }` 插入 `DependOnGlobalProperty` 与 `CheckMaps`，随后检测 `property_cell_value_map.is_stable()`。当该 `Map` 已失稳时，旧代码竟落入无操作 `else` 分支（并留下误判注释「`This is safe because it merely prolongs the limbo state that we are in already.`」），既未注册 `DependOnStableMap`，也未退回运行时将 `PropertyCell` 降级为 `kMutable`，而是直接放行编译[[30]](https://github.com/v8/v8/commit/6391d7a58d0c58cd5d096d22453b954b3ecc6fec)。
- **利用路径与修复验证**：攻击脚本先让 `x = {a: 1}` 进入 `kConstantType`，再给同形对象 `x1.b = 1` 使 `Map_0` 失稳并触发优化 `store`；接着对全局 `x.b = 1` 原地迁移至新 `Map_1`——由于 `store` 未挂稳定依赖而未被去优化；再优化 `load() { return x.b; }` 使其假定 `x` 恒为 `Map_1` 无检查直读偏移 `b`；最后调 `store(x3)` 把不带 `b` 的旧形 `Map_0` 对象写回 `x`，引发 `load()` 类型混淆与堆越界读写。V8 commit `6391d7a58d0c58cd5d096d22453b954b3ecc6fec` 删除了危险的 `else` 分支[[30]](https://github.com/v8/v8/commit/6391d7a58d0c58cd5d096d22453b954b3ecc6fec)；在本文基线 V8 14.6.202.34 的 `deps/v8/src/compiler/js-native-context-specialization.cc` 第 1036–1042 与 1150–1160 行中，遇到 `kConstantType` 伴随 `!map.is_stable()` 直接 `return NoChange()` 且写路径无条件调用 `DependOnStableMap`[[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/compiler/js-native-context-specialization.cc)。

### 5.4 【示意】高频事件路由热路径四态吞吐与 `StubCache` 颠簸算例

以下为按机制构造的示意场景，数字为算例（复算代码见 `calc/07.py`）。假设单核每秒处理 1,000,000 条入站事件，热函数 `routeEvent(evt)` 读取 4 个字段（`tenant`、`kind`、`latency`、`status`），即每秒 4,000,000 次命名 `LoadIC`。基准成本设为：单态 Smi `kField` 1.50 ns、4 态多态 4.00 ns、超态命中 `StubCache` 20.00 ns、双重未命中跌入 C++ `Runtime::kLoadIC_Miss` 350.00 ns：

| 工况 | 接收者形态与 IC 状态 | 活跃 `(Map, Name)` 对数 | 仿真 `StubCache` 双重未命中率 | 等效单次读取耗时 | 400 万次/秒单核 CPU 占用 | 相对单态倍率 |
|---|---|---|---|---|---|---|
| 工况 A | 统一形状初始化（1 Map，`MONOMORPHIC`） | —（槽内直出） | 0.00% | 1.50 ns | 6.00 ms/s（0.60%） | 1.00× |
| 工况 B | 4 类定型事件（4 Map，`POLYMORPHIC`） | —（扫 2.5 次） | 0.00% | 4.00 ns | 16.00 ms/s（1.60%） | 2.67× |
| 工况 C | 24 类动态载荷（`MEGAMORPHIC` 稳态） | 96 对 | 0.00% | 20.00 ns | 80.00 ms/s（8.00%） | 13.33× |
| 工况 D | 800 种插件拼接形状（`MEGAMORPHIC` 颠簸） | 3,200 对（超 2,560 总槽） | 34.32% | 133.26 ns | 533.04 ms/s（53.30%） | 88.84× |

在工况 D 下，活跃对跨过两级 `StubCache` 总槽位 2,560 后，34.32% 的读取跌落 C++ 运行时，平均单次读取耗时从 1.50 ns 拉升至 133.26 ns（$`0.6568 \times 20 + 0.3432 \times 350 = 133.26\text{ ns}`$），单核 53.30% 的 CPU 时间被 4 次点号属性读吞噬。

![线上 IC 退化与原型失效排障治理决策树](assets/07-inline-caches-ic-polymorphic-megamorphic/fig-09.svg)

---

## 6. 生产排障与治理 Runbook

面向线上 CPU 毛刺、属性访问退化与隐蔽原型污染，按「观测定位 → 根因收敛 → 回归防线」列出 12 条排查清单：

- [ ] **用 `--log-ic` 替代已废弃的 `--trace-ic` 采集跃迁日志**：V8 14.6 已移除 `--trace-ic`，运行 `node --log-ic app.js`（隐含开启 `--log-code`，`flag-definitions.h` 第 3103–3105 行），将 `isolate-*-v8.log` 导入 V8 `tools/system-analyzer` 或 Deopt Explorer，按 `N`（`MEGAMORPHIC`）与 `^`（`RECOMPUTE_HANDLER`）降序定位热点。
- [ ] **审计高阶闭包工厂是否造成 `FeedbackVector` 跨类串流**：排查 `makeBrandCheck`、`createValidator`、`wrapAccessor` 等工厂闭包；若 `--log-ic` 显示同一字面量处发生 `1->P->N`，拆分为独立具名函数以隔离 `FeedbackVector`（参照 Node.js `#67433`）。
- [ ] **对高频领域对象实行「单态外壳 + 变体下沉」初始化**：在构造函数中按固定顺序全量初始化公共字段（缺省值显式赋 `undefined` 或 `null`），把可选或变体字段收进统一 `data`/`meta` 子对象，将热路径 `Map` 严控在 1–2 个以内（参照 TypeScript `#51880`/`#59198`）。
- [ ] **消除热循环内动态键控对象读取触发的瞬时超态**：`for (const k of keys) acc += obj[k]` 在第 2 轮换键即令 `KeyedLoadIC` 跌入 `MEGAMORPHIC`；动态字典场景改用 `Map`（走 `OrderedHashMap` 专用路径，见《JS-04》），避免污染全局 `load_stub_cache_`。
- [ ] **在集成测试与金丝雀节点常开 `--trace-protector-invalidation`**：捕获 stdout 中任意 `Invalidating protector cell ...` 记录（重点关注 `NoElements`、`ArraySpeciesLookupChain`、`PromiseThenLookupChain`、`ArrayIteratorLookupChain`），发现即阻断发布并二分定位篡改原型的依赖。
- [ ] **用 `--trace-prototype-users` 捕获运行期原型链抖动**：若 `--log-ic` 频繁打印 `1->^` / `P->^` 且火焰图停留在 `JSObject::InvalidatePrototypeChains`，开启 `--trace-prototype-users` 定位服务启动后仍动态修改 `Object.prototype` 或基类原型的模块，迁至冷启动期一次性完成。
- [ ] **治理 `globalThis` 混态赋值与动态删除**：全局配置与单例句柄在启动期一次定型以停留在 `PropertyCellType::kConstant`，避免在热路径混写不同形状对象或执行 `delete`，防止 `PropertyCell` 降级与依赖去优化。
- [ ] **核查 Major GC 后的超态重填毛刺与 `StubCache` 颠簸**：若 P99 延迟随 Major GC 周期抖动且 `--cpu-prof` 显示 `Runtime::kLoadIC_Miss` 与 `StubCache::Set` 占比偏高，因 Major GC 会执行 `StubCache::Clear()` 清空 3 张 60 KiB 表，优先收敛超态位点将活跃 `(Map, Name)` 对压回 1,024 以下。
- [ ] **排查「4 个废弃 `Map` 未迁移」导致的隐形超态**：依据 `ic.cc` 第 690–692 行，`deprecated_maps >= 4` 同样触发超态；开启 `--log-maps` 检查热点构造函数是否因整型、浮点、`null` 混写造成 `Map` 树频繁废弃。
- [ ] **避免在生产环境调大 `--max-valid-polymorphic-map-count`**：将其从默认 4 调大虽可延后超态，却会拉长多态逆序线性扫描与 JIT 分支代码膨胀；该参数仅适合作为离线排查对照手段，根治方式仍是收敛接收者形状。
- [ ] **确认未误关 `--super-ic` 且未运行期替换继承链原型**：核对启动参数保持默认 `--super-ic`（`flag-definitions.h` 第 3138 行），避免对类实例或 `HomeObject` 原型调用 `Object.setPrototypeOf` 导致 `LoadSuperIC` 反复失效。
- [ ] **在核心库 CI 接入 `--log-ic` 健康度回归门禁**：针对最热入口跑自动化日志断言，统计关键函数内的 `MEGAMORPHIC`（`N`）槽数与 `Protector` 失效数，新增超态热点或拉断任意保护器即标红拦截。

---

## 延伸阅读

- 隐藏类 `Map`、过渡树、快慢属性退化与 `DescriptorArray` 布局：[JS-02｜值表示、对象模型与内存布局｜Hidden Class（Map）、DescriptorArray、过渡树与快慢属性退化](./02-hidden-classes-maps-descriptor-arrays.md)
- `FeedbackVector` 延迟分配、25 类反馈槽与字节码处理器分发：[JS-06｜解析、Ignition 字节码与内联缓存｜Ignition 累加器寄存器字节码、字节码处理器与 FeedbackVector 收集](./06-ignition-register-bytecode-interpreter.md)
- Sparkplug 复用 `FeedbackVector` 与 Maglev 消费单态/多态反馈建 SSA 图：[JS-08｜四级 JIT 编译器、去优化与沙箱｜Sparkplug 无 IR 基线编译与 Maglev 中层 SSA 编译器](./08-sparkplug-baseline-maglev-midtier-jit.md)
- `DependentCode::DeoptimizeDependencyGroups` 懒去优化与逆优化风暴治理：[JS-10｜四级 JIT 编译器、去优化与沙箱｜推测性优化与 Deoptimization（Eager/Lazy）、OSR 与逆优化风暴治理](./10-deoptimization-osr-bailouts-speculation.md)
- 跨语言对照——CPython PEP 659 自适应内联缓存：[《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)；HotSpot 单态/双态/超态调用点与 CHA：[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)；LuaJIT Trace Recorder 规避动态表查找：[《LuaJIT 源码长卷》](https://zyaochen.github.io/luajit-source-scroll/)

---

## 参考文献

[1] Node.js / V8 Authors. deps/v8/src/common/globals.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)

[2] Node.js / V8 Authors. deps/v8/src/ic/ic.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.h)

[3] Node.js / V8 Authors. deps/v8/src/ic/ic.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/ic.cc)

[4] Node.js / V8 Authors. deps/v8/src/ic/handler-configuration.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.h)

[5] Node.js / V8 Authors. deps/v8/src/ic/handler-configuration.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/handler-configuration.cc)

[6] Node.js / V8 Authors. deps/v8/src/ic/stub-cache.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.h)

[7] Node.js / V8 Authors. deps/v8/src/ic/stub-cache.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/stub-cache.cc)

[8] Node.js / V8 Authors. deps/v8/src/ic/accessor-assembler.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ic/accessor-assembler.cc)

[9] Node.js / V8 Authors. deps/v8/src/objects/data-handler.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/data-handler.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/data-handler.h)

[10] Node.js / V8 Authors. deps/v8/src/objects/feedback-vector.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/feedback-vector.cc)

[11] Node.js / V8 Authors. deps/v8/src/objects/property-cell.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-cell.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-cell.h)

[12] Node.js / V8 Authors. deps/v8/src/objects/property-details.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)

[13] Node.js / V8 Authors. deps/v8/src/objects/objects.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/objects.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/objects.cc)

[14] Node.js / V8 Authors. deps/v8/src/objects/prototype-info.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/prototype-info.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/prototype-info.h)

[15] Node.js / V8 Authors. deps/v8/src/objects/map.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)

[16] Node.js / V8 Authors. deps/v8/src/objects/js-objects.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)

[17] Node.js / V8 Authors. deps/v8/src/execution/protectors.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/protectors.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/protectors.h)

[18] Node.js / V8 Authors. deps/v8/src/objects/lookup.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/lookup.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/lookup.cc)

[19] Node.js / V8 Authors. deps/v8/src/flags/flag-definitions.h (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)

[20] Node.js / V8 Authors. deps/v8/src/compiler/js-native-context-specialization.cc (Node.js v26.15.1 / V8 14.6.202.34) (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/compiler/js-native-context-specialization.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/compiler/js-native-context-specialization.cc)

[21] Camillo Bruni / V8 Team. Fast properties in V8 (2017) [https://v8.dev/blog/fast-properties](https://v8.dev/blog/fast-properties)

[22] Marja Hölttä / V8 Team. Super fast super property access (2021) [https://v8.dev/blog/fast-super](https://v8.dev/blog/fast-super)

[23] Mathias Bynens & Benedikt Meurer. JavaScript engine fundamentals: Shapes and Inline Caches (2018) [https://mathiasbynens.be/notes/shapes-ics](https://mathiasbynens.be/notes/shapes-ics)

[24] Mathias Bynens & Benedikt Meurer. JavaScript engine fundamentals: optimizing prototypes (2018) [https://mathiasbynens.be/notes/prototypes](https://mathiasbynens.be/notes/prototypes)

[25] Vyacheslav Egorov. What's up with monomorphism? (2015) [https://mrale.ph/blog/2015/01/11/whats-up-with-monomorphism.html](https://mrale.ph/blog/2015/01/11/whats-up-with-monomorphism.html)

[26] Matteo Collina (Node.js PR #67433). stream: use distinct webstreams brand checks (2026) [https://github.com/nodejs/node/pull/67433](https://github.com/nodejs/node/pull/67433)

[27] Ron Buckton (Microsoft TypeScript PR #51880). Monomorphic Symbol access (2022) [https://github.com/microsoft/TypeScript/pull/51880](https://github.com/microsoft/TypeScript/pull/51880)

[28] Microsoft TypeScript Issue #59198. Performance: Monomorphic AST Nodes (2024) [https://github.com/microsoft/TypeScript/issues/59198](https://github.com/microsoft/TypeScript/issues/59198)

[29] Google Chrome Releases. Stable Channel Update for Desktop 93.0.4577.82 — CVE-2021-30632 (2021) [https://chromereleases.googleblog.com/2021/09/stable-channel-update-for-desktop.html](https://chromereleases.googleblog.com/2021/09/stable-channel-update-for-desktop.html)

[30] Georg Neis (V8 commit 6391d7a). Fix a bug in global property access reduction (crbug 1247763 / CVE-2021-30632) (2021) [https://github.com/v8/v8/commit/6391d7a58d0c58cd5d096d22453b954b3ecc6fec](https://github.com/v8/v8/commit/6391d7a58d0c58cd5d096d22453b954b3ecc6fec)

---

上一篇：[JS-06｜解析、Ignition 字节码与内联缓存｜Ignition 累加器寄存器字节码、字节码处理器与 FeedbackVector 收集](./06-ignition-register-bytecode-interpreter.md) · [目录](./README.md) · 下一篇：[JS-08｜四级 JIT 编译器、去优化与沙箱｜Sparkplug 无 IR 基线编译与 Maglev 中层 SSA 编译器](./08-sparkplug-baseline-maglev-midtier-jit.md)
