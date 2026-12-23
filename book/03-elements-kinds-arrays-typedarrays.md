# JS-03｜值表示、对象模型与内存布局｜Elements Kinds 格退化、稀疏数组、TypedArray 与 ArrayBuffer 堆外内存

> ECMAScript 允许数组在运行期混入整数、浮点、字符串与空洞；V8 14.6（Node.js v26.15.1）将整数索引剥离至 `elements` 槽、用 42 种 `ElementsKind` 偏序格将数值压成无盒装连续内存、借 `kMaxGap = 1024` 与 3 倍密度因子把极端稀疏下标切入 `NumberDictionary`，并以 64 B 堆内小定型数组和堆外 `BackingStore` 支撑二进制与变长缓冲；误混异构值、跳写超大下标或阻塞堆外析构会把内存推高 8 倍以上，甚至引发类型混淆漏洞。

## 导读 · 先给结论

动态语言数组同时面对异构写入与数值吞吐两套诉求：若统一用指针数组或哈希表存整数下标，每次浮点读写都要承受 `HeapNumber` 盒装、解引用与写屏障开销。基于本地 Node.js v26.15.1 LTS（commit `941629326e`，内置 V8 14.6.202.34）源码与 `calc/03.py` 复算，核心结论如下：

- **42+2 种 `ElementsKind` 与 6 态偏序格**：`MapBitFields2` 以 6 位编码元素种类。V8 14.6 的 `kElementsKindCount = 42`（6 态快数组、7 态不可扩展/密封/冻结/共享、`DICTIONARY_ELEMENTS`、4 态 sloppy `arguments`/字符串包装、12 种定长 `TypedArray` 含 ES2025 `FLOAT16_ELEMENTS`，以及 12 种 `RAB_GSAB_*`），加 `WASM_ARRAY_ELEMENTS` 与 `NO_ELEMENTS` 共 44 个枚举项。常规读写单向向下迁移，`PACKED → HOLEY` 与 `SMI → OBJECT` 零拷贝换 `Map`，`SMI ↔ DOUBLE` 与 `DOUBLE → OBJECT` 则触发重分配与盒装；2025 年起 `Array.prototype.fill` 全量覆写初始 `JSArray` 时可逆向回切。
- **空洞双编码、三大守卫与稀疏阈值**：`FixedArray` 用 `the_hole_value`、`FixedDoubleArray` 用 `kHoleNanInt64`（`0xFFF7FFFF_FFF7FFFF`）标洞（GN 构建另启用 `kUndefinedNanInt64 = 0xFFF6FFFF_FFF6FFFF`）。读洞靠 `NoElementsProtector` 免原型链遍历。扩容按 `old + (old >> 1) + 16` 推进；越界达到 `kMaxGap = 1024`，或超老生代 500 / 新生代 5000 免检线且满足 `3 * ComputeCapacity(used) * 3 <= new_capacity` 时，退化为三槽 `NumberDictionary`。
- **64 B 堆内快路径与原生堆外 `BackingStore`**：Node.js v26.15.1 默认 64 位非压缩构建（$`k_{\text{tagged}} = 8\text{ B}`$）下，`JSArrayBuffer` 含 2 个 Embedder 槽占 96 B（压缩 68 B），`JSTypedArray` 占 104 B（压缩 76 B）。字节长不超过 `kMaxSizeInHeap = 64 B` 时直接在新生代分配 `ByteArray` 与空 `JSArrayBuffer`（零 `malloc`），凭 `external_pointer + static_cast<Tagged_t>(base_pointer)` 统一无分支寻址；首次读 `.buffer` 才由 `GetBuffer` 迁至堆外。
- **变长缓冲、单视图分离与八倍内存差**：RAB/GSAB 预留虚拟页并按需 `SetPermissions` 原地伸缩（GSAB 用 `seq_cst` CAS）；`transfer()` 借 `views_or_detach_key` 将单视图原位迁为 `JSDetachedTypedArray`，免击穿 `ArrayBufferDetachingProtector`。百万双精度时序复算中，`Float64Array` 占 8.00 MB（V8 堆 200 B），动态 `push` 占 9.68 MB（26 次扩容拷贝 19.35 MB），混入 `null` 升至 25.68 MB（3.21×），跳写尾部进字典达 66.33 MB（8.29×）。

![数组靠单向格、稀疏字典与堆外缓冲兼顾速度与安全](assets/03-elements-kinds-arrays-typedarrays/fig-01.svg)

| 章节 | 核心问题 | 关键源码定位（`nodejs/node@v26.15.1`） |
|---|---|---|
| 第 1 章 | `JSArray` 双轨头、42+2 种 `ElementsKind`、6 态偏序格、`AllocationSite` 与 `fill` 逆向特例 | `elements-kind.{h,cc}`、`js-array.h`、`builtins-array.cc`、`fixed-array.h` |
| 第 2 章 | `the_hole` 双编码、`NoElementsProtector`、`NewElementsCapacity` 与 `NumberDictionary` 判定 | `globals.h`、`fixed-array-inl.h`、`protectors.h`、`js-objects.{h,inl.h}`、`dictionary.h`、`elements.cc` |
| 第 3 章 | `JSArrayBuffer`/`JSTypedArray` 布局、64 B 堆内快路径、`DataPtr()` 与 `ArrayBufferSweeper` | `js-array-buffer.{tq,h,inl.h,cc}`、`typed-array-createtypedarray.tq`、`backing-store.cc`、`array-buffer-sweeper.h` |
| 第 4 章 | RAB/GSAB 虚页原地伸缩、4 类视图、`transfer()` 单视图护栏与 ES2025 `Float16Array` | `backing-store.cc`、`builtins-arraybuffer.cc`、`js-array-buffer.{tq,cc}`、`elements-kind.h` |
| 第 5 章 | 3 起公开事故（`CVE-2020-6418`、`CVE-2023-3079`、`nodejs/node#38300`）与百万时序算例 | `v8/v8@fb0a60e`、`v8/v8@e144f3b`、`nodejs/node#38300` 与 `calc/03.py` |
| 第 6 章 | 12 条生产排障与数组治理 Runbook | `--trace-elements-transitions`、`%DebugPrint`、`process.memoryUsage()` |

---

## 1. Elements Kinds 完整谱系与单向偏序格

### 1.1 `JSObject` 双轨分离与 `JSArray` 对象头

ECMAScript 将数组索引定义为落在 $`[0, 2^{32} - 2]`$ 区间内的规范无符号整数键（`arr[0]` 与 `arr['0']` 等价）。若把整数键混入命名属性描述符，每次追加元素都会撑爆 `DescriptorArray` 1020 条上限并破坏连续访存 [[21]](https://v8.dev/blog/elements-kinds)。V8 因此在 `JSObject` 根部实施双轨分离：`properties_or_hash` 承载命名属性，`elements: FixedArrayBase` 专职承载整数索引元素；`JSArray` 继承 `JSObject` 并附加 `length: Number`（`Smi` 或 `HeapNumber`）。

在 Node.js v26.15.1 默认 64 位非压缩构建（$`k_{\text{tagged}} = 8\text{ B}`$）与指针压缩构建（$`k_{\text{tagged}} = 4\text{ B}`$）下，基础结构尺寸如下（见 `calc/03.py`）：

- **`JSObject` / `JSArray` 对象头**：分别占 3 槽（24 B / 12 B）与 4 槽（32 B / 16 B）。
- **`FixedArray` / `FixedDoubleArray` / `ByteArray` 头部**：均占 2 槽（`map` 与 Smi `length`，16 B / 8 B） [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array.h)。

`deps/v8/src/objects/js-array.h` 与 `fixed-array.h` 设定了四条容量护栏 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array.h)：空数组预分配 `kPreallocatedArrayElements = 4`；规范最大长度 `kMaxArrayLength = kMaxUInt32`（4,294,967,295）；快数组长度上限 `kMaxFastArrayLength = 32 * 1024 * 1024`（33,554,432，低限模式 8 Mi），超出即由 `SetLengthWouldNormalize` 转字典；底层固定数组硬上限 `kMaxFixedArrayCapacity = 128 * 1024 * 1024`（134,217,728，且 `FixedDoubleArray::kMaxLength == FixedArray::kMaxLength`，128 Mi 个 8 B 槽加 16 B 头合计 1,073,741,840 B 落入 `int32` 以便生成 `FreeSpace` 填充并保证 `Smi → Double` 不越限）。

### 1.2 `ElementsKind` 完整枚举：从 21 种扩至 V8 14.6 的 42+2 种

旧资料常引用「21 种 `ElementsKind`」 [[21]](https://v8.dev/blog/elements-kinds)，但核对 Node.js v26.15.1 的 `deps/v8/src/objects/elements-kind.h:92-186`，现行 V8 14.6 已用满 6 位 `MapBitFields2` 中的 44 个编码（`kElementsKindBits = 6`，容量 64，剩余 20 空位），其中 `kElementsKindCount = LAST_ELEMENTS_KIND - FIRST_ELEMENTS_KIND + 1 = 42` [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.h)：

```cpp
// deps/v8/src/objects/elements-kind.h:92-158 (V8 14.6.202.34)
enum ElementsKind : uint8_t {
  PACKED_SMI_ELEMENTS, HOLEY_SMI_ELEMENTS,         // 0..1: Smi
  PACKED_ELEMENTS, HOLEY_ELEMENTS,                 // 2..3: Tagged (Fast 终态)
  PACKED_DOUBLE_ELEMENTS, HOLEY_DOUBLE_ELEMENTS,   // 4..5: 无盒装 8B f64
  PACKED_NONEXTENSIBLE_ELEMENTS, HOLEY_NONEXTENSIBLE_ELEMENTS, // 6..7
  PACKED_SEALED_ELEMENTS, HOLEY_SEALED_ELEMENTS,   // 8..9
  PACKED_FROZEN_ELEMENTS, HOLEY_FROZEN_ELEMENTS,   // 10..11
  SHARED_ARRAY_ELEMENTS,                           // 12
  DICTIONARY_ELEMENTS,                             // 13: NumberDictionary
  FAST_SLOPPY_ARGUMENTS_ELEMENTS, SLOW_SLOPPY_ARGUMENTS_ELEMENTS, // 14..15
  FAST_STRING_WRAPPER_ELEMENTS, SLOW_STRING_WRAPPER_ELEMENTS,     // 16..17
  // 18..29: 12 种定长 TYPED_ARRAYS (Uint8..Float64 + Float16)
  // 30..41: 12 种变长 RAB_GSAB_TYPED_ARRAYS
  // 42: WASM_ARRAY_ELEMENTS, 43: NO_ELEMENTS
};
```

枚举排布暗藏三条位运算优化 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.h)：

- **快数组范围单次比较**：`IsFastElementsKind(kind)` 只需判断 `kind <= 5`；`IsSmiOrObjectElementsKind(kind)` 覆盖 `[0, 3]` 全部 `FixedArray` 形态；`IsHoleyElementsKind(kind)` 只需测奇偶 `kind % 2 == 1 && kind <= 5`，`PACKED → HOLEY` 直接加 1（`kFastElementsKindPackedToHoley = 1`）。
- **冻结与密封不再退化字典**：6..12 号专设 6 种 `NONEXTENSIBLE`/`SEALED`/`FROZEN` 与 `SHARED_ARRAY_ELEMENTS`，让 `Object.freeze(arr)` 仍保持连续 `FixedArray` 索引访问。
- **定型数组步长位移表**：18..41 号的 24 种定型数组（12 定长 + 12 `RAB_GSAB_*`，含 ES2025 `FLOAT16_ELEMENTS` [[24]](https://tc39.es/proposal-float16array/)）通过 `ElementsKindToShiftSize` 映射到 `0/1/2/3`，左移即得 1/2/4/8 B 元素宽。严格模式 `arguments` 无形参别名，直接复用 `PACKED_ELEMENTS` 而非 14/15 号 sloppy 形态——这一细微差别正是后文 `CVE-2023-3079` 的诱因。

### 1.3 单向偏序格、存储转换成本与 2025 年 `fill` 逆向特例

在 6 态快数组内部，`deps/v8/src/objects/elements-kind.cc` 用 `kFastElementsKindSequence` 与 `IsMoreGeneralElementsKindTransition` 定义了单向偏序格 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.cc)：值域只能向右宽化（`SMI → DOUBLE → ELEMENTS` 或 `SMI → ELEMENTS`），紧凑度只能向下劣化（`PACKED → HOLEY`），终态锁定在 `TERMINAL_FAST_ELEMENTS_KIND = HOLEY_ELEMENTS`。常规读写不会反向恢复，把 `[1, 2, 3.5]` 改回 `[1, 2, 3]` 或把空洞填满后，数组仍停留在更宽或含洞的 `ElementsKind`。

![六态快数组只沿格向下迁移，全量填充才可逆转](assets/03-elements-kinds-arrays-typedarrays/fig-02.svg)

不同格迁移边的代价相差悬殊。核对 `deps/v8/src/objects/elements-kind.h:519-523` [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.h)：

```cpp
inline bool IsSimpleMapChangeTransition(ElementsKind from_kind,
                                        ElementsKind to_kind) {
  return (GetHoleyElementsKind(from_kind) == to_kind) ||
         (IsSmiElementsKind(from_kind) && IsObjectElementsKind(to_kind));
}
```

- **零拷贝仅换 `Map`**：`PACKED_* → HOLEY_*` 与 `SMI → OBJECT` 不改变底层容器（均为 `FixedArray`），只需沿 `Map` 过渡边切换对象头指针。
- **整表重分配与盒装**：凡跨越 `FixedArray` 与 `FixedDoubleArray` 边界的迁移——`SMI → DOUBLE` 须分配新 `FixedDoubleArray` 并逐槽将 `Smi` 转为 8 B IEEE 754；`DOUBLE → OBJECT` 则须分配新 `FixedArray` 并将每个浮点单独盒装成 `HeapNumber`（非压缩 16 B / 压缩 12 B） [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements.cc)。

![无盒装双精度数组免堆分配并用特制空洞值编码](assets/03-elements-kinds-arrays-typedarrays/fig-03.svg)

为避免工厂函数里的 `const a = []; a.push(1.1);` 每次重复搬迁，`TransitionElementsKindImpl` 会顺手调用 `JSObject::UpdateAllocationSite(isolate, object, to_kind)`，借紧跟新生代数组的 `AllocationMemento` 将目标 `ElementsKind` 回写进调用点对应的 `AllocationSite`；后续同一点构造的 `[]` 直接以 `PACKED_DOUBLE_ELEMENTS` 出生 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements.cc)。

2025 年 2 月 28 日，V8 commit `785a0f641980` 在 `Array.prototype.fill` 中打破了「绝不可逆」的旧常规 [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-array.cc) [[22]](https://github.com/v8/v8/commit/785a0f641980a255e70ead6ebdca62a5531a5098)。阅读 `deps/v8/src/builtins/builtins-array.cc:312-343`，当 `TryFastArrayFill` 检测到全量覆写（`start == 0 && end == length`）且接收者仍为初始 `JSArray` `Map` 时，`GetReplacedElementsKindsMap` 允许逆向替换 `Map` 为 `Object::OptimalElementsKind(*value, isolate)` 对应的紧凑形态，必要时分配匹配的 `FixedArray` 或 `FixedDoubleArray`。因此，在 Node.js v26.15.1（V8 14.6）中，`new Array(1024).fill(0)` 会自动恢复为 `PACKED_SMI_ELEMENTS`，`new Array(1024).fill(0.5)` 转为 `PACKED_DOUBLE_ELEMENTS`；仅在部分区间填充或对象附加自定义命名属性时退回单向格。

### 1.4 跨语言数组布局对照

Go `[]T` 与 Rust `Vec<T>` 编译期单态化，零运行期种类迁移开销，但不可混放异构类型；CPython `list` 恒为 `PyObject**` 指针数组（等价于永久停在 `PACKED_ELEMENTS`），数值计算常需借助 NumPy `ndarray`；LuaJIT `GCtab` 融合数组与哈希段并借 64 位 NaN-boxing 消除 `FixedArray`/`FixedDoubleArray` 间搬迁，代价是最低槽宽锁在 8 B；V8 借 6 态偏序格加 `TypedArray` 兼顾动态语义与无盒装数值吞吐。

---

## 2. `the_hole` 哨兵、稀疏判定与 `NumberDictionary` 退化边界

### 2.1 `the_hole` 双编码与 `V8_ENABLE_UNDEFINED_DOUBLE` 构建差异

在 JavaScript 中，数组空洞与显式 `undefined` 语义不等价：`0 in [,]` 为 `false`、`[,].map(x => 1)` 跳过空洞、读洞触发原型链查找；而 `0 in [undefined]` 为 `true`、读到显式 `undefined` 即停止查找。V8 针对两类底层容器分别采用两套空洞编码：

- **`FixedArray`（Tagged 槽）**：存入只读堆单例 `the_hole_value`，判洞仅做一次指针比较 [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h)。
- **`FixedDoubleArray`（原始 8 B 浮点槽）**：无法存放 Tagged 指针，于是利用 IEEE 754 NaN 的冗余尾数位编码静默 NaN 哨兵。核对 `deps/v8/src/common/globals.h:2102-2133` [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)：

```cpp
// deps/v8/src/common/globals.h:2109-2122 (x64 / arm64; MIPS pre-R6 为 0xFFFF7FFF)
constexpr uint32_t kHoleNanUpper32 = 0xFFF7FFFF;
constexpr uint32_t kHoleNanLower32 = 0xFFF7FFFF;
#ifdef V8_ENABLE_UNDEFINED_DOUBLE
constexpr uint32_t kUndefinedNanUpper32 = 0xFFF6FFFF;
constexpr uint32_t kUndefinedNanLower32 = 0xFFF6FFFF;
#endif
constexpr uint64_t kHoleNanInt64 =
    (static_cast<uint64_t>(kHoleNanUpper32) << 32) | kHoleNanLower32;
```

普通 JS 算术产生的 NaN 均被规范化，不会与 `0xFFF7FFFF_FFF7FFFF` 碰撞，`FixedDoubleArray::is_the_hole` 按 64 位整型比对 `get_representation(index) == kHoleNanInt64` 即可判洞 [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h)。在 `deps/v8/BUILD.gn:472` 中，GN 构建默认开启 `v8_enable_undefined_double = true`，另用 `kUndefinedNanInt64 = 0xFFF6FFFF_FFF6FFFF` 把显式 `undefined` 留在 `FixedDoubleArray` 内免于盒装退化；但实核 Node.js v26.15.1 的 `common.gypi` 与 `tools/v8_gypfiles/` 可见，Node.js 默认 GYP 编译并未定义 `V8_ENABLE_UNDEFINED_DOUBLE`。因此在 Node.js 服务端数值数组里，仍应使用 `NaN` 而非 `undefined` 表示缺失浮点，避免意外触发 `HOLEY_ELEMENTS` 退化。

### 2.2 `HOLEY_*` 读取成本与三大 `Protector` 全局守卫

`PACKED_*` 与 `HOLEY_*` 的性能分水岭在于读洞后的原型链兜底 [[21]](https://v8.dev/blog/elements-kinds)。`PACKED_*` 通过 `0 <= i < length` 边界检查后即可直读槽位；`HOLEY_*` 读到 `the_hole` 后按规范需沿 `Array.prototype` 与 `Object.prototype` 查找索引属性。

为豁免常规场景的原型链遍历，`deps/v8/src/execution/protectors.h` 部署了 Isolate 级一次性守卫单元（`PropertyCell`，1 表示完好、0 表示永久失效） [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/protectors.h)：

- **`NoElementsProtector`**：担保 `Array.prototype` 与 `Object.prototype` 无任何整数索引属性。完好时，`HOLEY_*` 读洞直接返回 `undefined`；一旦代码执行 `Array.prototype[0] = ...` 或修改原型，该守卫置 0 并触发依赖它的优化代码 Lazy Deopt，全进程 `HOLEY_*` 读取永久降速。
- **`ArraySpeciesProtector`**：担保 `Array[Symbol.species]` 未被篡改，放行 `map`/`filter`/`slice` 的原生快路径。
- **`ArrayBufferDetachingProtector`**：担保未发生不可追踪视图的缓冲区分离，让定长 `TypedArray` 热循环省略逐迭代 `was_detached` 检查。

![读空洞沿原型链回溯并靠全局守卫单元防劣化](assets/03-elements-kinds-arrays-typedarrays/fig-04.svg)

### 2.3 `NewElementsCapacity` 扩容轨迹与 `ShouldConvertToSlowElements` 稀疏决策

写入越界下标 `index >= capacity` 时，V8 由 `deps/v8/src/objects/js-objects.h:662-678, 944-953` 与 `js-objects-inl.h:1088-1116` 决定继续快数组扩容还是切换为 `NumberDictionary` [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects-inl.h)：

```cpp
// deps/v8/src/objects/js-objects.h & js-objects-inl.h
static constexpr uint32_t NewElementsCapacity(uint32_t old_capacity) {
  return old_capacity + (old_capacity >> 1) + 16;
}
static inline bool ShouldConvertToSlowElements(
    Tagged<JSObject> object, uint32_t cap, uint32_t index, uint32_t* new_cap) {
  if (index < cap) { *new_cap = cap; return false; }
  if (index - cap >= JSObject::kMaxGap) return true; // kMaxGap = 1024
  *new_cap = JSObject::NewElementsCapacity(index + 1);
  if (*new_cap <= JSObject::kMaxUncheckedOldFastElementsLength ||      // 500
      (*new_cap <= JSObject::kMaxUncheckedFastElementsLength &&        // 5000
       HeapLayout::InYoungGeneration(object))) return false;
  return NumberDictionary::kPreferFastElementsSizeFactor *             // 3
         NumberDictionary::ComputeCapacity(object->GetFastElementsUsage()) *
         NumberDictionary::kEntrySize <= *new_cap;                     // 3
}
```

这套四层判定把「容量增长」与「稀疏保护」严密咬合：

1. **1.5 倍 + 16 扩容轨迹**：经 `calc/03.py` 模拟从 `[]` 连续 `push` 1,000,000 次，容量依次经历 `0 → 16 → 40 → 76 → 130 → 211 → 332 → 514 → 787 → …`，全程 26 次扩容、终态容量 1,209,695 槽（1.21× 长度）、累计拷贝 2,418,566 槽（8 B 槽合计 19.35 MB）。
2. **`kMaxGap = 1024` 硬闸门**：单次越界空隙 `index - capacity >= 1024` 立即退化为字典；对空数组写 `a[1024] = 1` 当场转慢。
3. **老/新生代分代免检差**：老生代上限 `500` 较新生代 `5000` 严格十倍。对空数组写 `a[1023] = 1`（`gap = 1023 < 1024`，`NewElementsCapacity(1024) = 1552`）：对象在新生代时因 `1552 <= 5000` 保留为 `HOLEY_SMI_ELEMENTS`（占 12,432 B 非压缩 / 6,216 B 压缩）；一旦晋升老生代（`1552 > 500`），因 `used = 0`、`ComputeCapacity(0) = 4`、阈值 `3 * 4 * 3 = 36 <= 1552` 立即退化为字典。
4. **3 倍密度因子与 `delete` 抽检**：按 $`\text{ComputeCapacity}(u) = \max(4, \text{RoundUpPow2}(u + \lfloor u/2 \rfloor))`$，V8 容忍快数组占到字典 3 倍槽数才切换（如 `used = 100` 时阈值 $`3 \times 256 \times 3 = 2304`$，容量 1500 留快、2400 转慢） [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h)。此外，`deps/v8/src/objects/elements.cc:2252-2302` 对 `length >= 64`（`kMinLengthForSparsenessCheck`）的数组删除引入计数器抽检：每累计删除 `length / 16` 次（`kLengthFraction = 16`）才扫描 `num_used` 决定是否调用 `NormalizeElements` [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements.cc)。而用 `Object.defineProperty` 修改元素属性描述符或写入超出 `kRequiresSlowElementsLimit = (1 << 29) - 1`（536,870,911）的下标，则会置位 `requires_slow_elements()` 永久锁死在字典模式 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h)。

![空隙过千或密度跌破三倍阈值即转数字字典](assets/03-elements-kinds-arrays-typedarrays/fig-05.svg)

### 2.4 `NumberDictionary` 内部布局与稀疏/密集空间对比

`NumberDictionary` 基于 `FixedArray` 实现开放寻址二次探测哈希表 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h)：头部 2 槽（`map`、`length`），前缀 4 槽（`kNumberOfElementsIndex`、`kNumberOfDeletedElementsIndex`、`kCapacityIndex`、`kMaxNumberKeyIndex`），随后是 `capacity` 个桶，每桶 `kEntrySize = 3` 槽（`key`、`value`、`31-bit PropertyDetails Smi`）。总字节数为：

$$
\text{Bytes}_{\text{dict}}(n) = \bigl(6 + 3 \cdot \text{ComputeCapacity}(n)\bigr) \cdot k_{\text{tagged}}
$$

它是一把典型的双刃剑（见 `calc/03.py`）：

- **极稀疏场景省 99.18%**：在下标 0..1,000,000 内仅写 1,000 个浮点数时，`HOLEY_DOUBLE` 需 8.00 MB，而 `NumberDictionary`（2,048 桶 + 1,000 个 `HeapNumber`）总计仅 65.23 KB。
- **密集误退化膨胀 8.29 倍**：若先写 `arr[1_000_000] = 0` 再填满 100 万浮点，桶数向上取整至 2,097,152（$`2^{21}`$），单哈希表在非压缩 64 位下占 50.33 MB，叠加上 100 万 `HeapNumber`（16.00 MB）达 66.33 MB，且每次读写均退化为哈希探测。

---

## 3. `TypedArray` 与 `ArrayBuffer`：64 B 堆内快路径与堆外 `BackingStore`

### 3.1 `JSArrayBuffer` 与 `JSTypedArray` 字节级布局

对图像、协议帧、音频与数值矩阵而言，`JSArray` 存在三项硬约束：无法提供 1/2/4 B 紧致元素、底层数组计入 V8 老生代上限且随 GC 移动、不支持多视图切片共享。ECMAScript 因此拆分出「裸字节容器 `ArrayBuffer`」与「类型视图 `TypedArray`/`DataView`」。

核对 `deps/v8/src/objects/js-array-buffer.tq` 与 `js-array-buffer.h` [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.tq) [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.h)，两者均继承自 `JSAPIObjectWithEmbedderSlots`（3 槽 `JSObject` + `cpp_heap_wrappable` + 尾部 2 个 8 B Embedder Slot）：

```torque
// deps/v8/src/objects/js-array-buffer.tq (V8 14.6.202.34)
extern class JSArrayBuffer extends JSAPIObjectWithEmbedderSlots {
  views_or_detach_key: Weak<JSArrayBufferView>|Smi|Cell;
  raw_byte_length: uintptr; raw_max_byte_length: uintptr; // Sandbox 下 BoundedSize
  backing_store: RawPtr; extension: ExternalPointer;      // SandboxedPtr + ABExtension
  bit_field: JSArrayBufferFlags;
  @if(TAGGED_SIZE_8_BYTES) optional_padding: uint32;
}
extern class JSArrayBufferView extends JSAPIObjectWithEmbedderSlots {
  buffer: JSArrayBuffer; bit_field: JSArrayBufferViewFlags;
  @if(TAGGED_SIZE_8_BYTES) optional_padding: uint32;
  raw_byte_offset: uintptr; raw_byte_length: uintptr;
}
extern class JSTypedArray extends JSArrayBufferView {
  raw_length: uintptr; external_pointer: RawPtr; base_pointer: ByteArray|Smi;
}
```

按 `calc/03.py` 逐字段求和：默认 64 位非压缩构建下，`JSArrayBuffer` 头 80 B、含 2 个 Embedder 槽共 96 B（指针压缩 + Sandbox 为 52 B / 68 B）；`JSArrayBufferView` 头 64 B（40 B）；`JSTypedArray` 头 88 B、含 2 个 Embedder 槽共 104 B（60 B / 76 B）。一个挂接独立 `ArrayBuffer` 的堆外 `Float64Array`，无论承载 1 KiB 还是 100 MiB，在 V8 堆内永远只占 200 B（压缩 144 B），零元素 GC 扫描。

### 3.2 `kMaxSizeInHeap = 64 B` 堆内小视图与无分支 `DataPtr()`

为避免 16 B UUID 或 32 B SHA-256 `new Uint8Array(32)` 每次走原生 `malloc`/`free` 并挂接清扫链表，V8 设定 `JSTypedArray::kMaxSizeInHeap = 64`（`js-array-buffer.h:494`） [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.h)。阅读 `deps/v8/src/builtins/typed-array-createtypedarray.tq:125-141` [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/typed-array-createtypedarray.tq)：

- 当 `byteLength <= 64` 且按长度直接构造时，V8 在新生代用线性指针碰撞分配一个空的 `JSArrayBuffer`（`AllocateEmptyOnHeapBuffer()`，`extension == nullptr`、`byte_length == 0`）和一块堆内 `ByteArray(byteLength)` 挂进 `elements`，随后 `memset` 清零——全程零 `malloc`、零 `ArrayBufferExtension`；
- 将 `base_pointer` 指向该 `ByteArray`，将 `external_pointer` 设为数据区相对偏移（开启指针压缩时由 `ExternalPointerCompensationForOnHeapArray` 预先叠加 4 GiB 笼基址 `cage_base` [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer-inl.h)）。

这一布局让 `JSTypedArray::DataPtr()`（`js-array-buffer-inl.h:401-409`）化简为一条无分支加法 [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer-inl.h)：

```cpp
void* JSTypedArray::DataPtr() {
  static_assert(kOffHeapDataPtrEqualsExternalPointer);
  return reinterpret_cast<void*>(external_pointer() +
                                 static_cast<Tagged_t>(base_pointer().ptr()));
}
```

堆内态用 `offset(+cage_base) + ByteArray*` 一步定位字节区（Scavenger 搬移对象只更新 `base_pointer`）；堆外态 `base_pointer = Smi::zero()`，`external_pointer + 0` 直出原生地址，热循环零分支开销。

![小定型数组走堆内字节数组，取缓冲才迁堆外](assets/03-elements-kinds-arrays-typedarrays/fig-06.svg)

首次访问 `ta.buffer` 时，V8 进入 `JSTypedArray::GetBuffer`（`js-array-buffer.cc:331-375`）执行一次性晋升 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.cc)：通过 `BackingStore::Allocate` 申请堆外内存、`memcpy` 拷出 `ByteArray`、`array_buffer->Setup(...)` 挂接 `ArrayBufferExtension`、清空 `elements = empty_byte_array`，最后调用 `SetOffHeapDataPtr` 先写 `external_pointer` 再以 `kReleaseStore` 清零 `base_pointer`（防并发 JIT 读到撕裂对）。按 `calc/03.py` 算例，100,000 个 32 B 摘要若不触碰 `.buffer`，每个占 248 B（压缩 184 B）全在新生代快速回收、0 次 `malloc`；一旦在循环内误读 `.buffer`，立刻引爆 100,000 次原生堆分配与清扫节点登记，推高原生堆碎片与 GC 压力。

### 3.3 堆外 `BackingStore`、`ArrayBufferExtension` 与并发清扫

堆外内存跟随 `JSArrayBuffer` 可达性释放的机制由三层原生组件协同完成 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.h) [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/backing-store.cc) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/array-buffer-sweeper.h)：

- **`BackingStore`**：原生 C++ 载体，由 `std::shared_ptr<BackingStore>` 管辖，封装裸指针 `buffer_start_`、原子长度 `byte_length_`、`max_byte_length_`、`byte_capacity_`、标志位集（shared/resizable/immutable/wasm/custom_deleter/empty_deleter）与释放器。
- **`ArrayBufferExtension`**：每个非空 `JSArrayBuffer` 绑定的原生 GC 代理节点，持有 `shared_ptr<BackingStore>`、标记位以及把长度与分代年龄（`kYoung`/`kOld`）打包在同一 64 位原子字段中的 `AccountingState`（保证并发清扫与 `resize()` 无锁一致）。
- **`ArrayBufferSweeper`**：维护年轻代与老生代两条扩展节点链表。STW 阶段仅标记存活扩展节点，GC 结束后由 `RequestSweep` 派发后台并发任务析构未标记节点并释放底层内存，将 `free()`/`munmap()` 移出暂停窗口 [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/array-buffer-sweeper.h)。

![原生堆外缓冲靠扩展节点与并发清扫器解耦回收](assets/03-elements-kinds-arrays-typedarrays/fig-07.svg)

需重点留意 `BackingStore::PerIsolateAccountingLength()` 的边界条件：`kIsShared`（`SharedArrayBuffer`）、`is_wasm_memory()` 与 `kEmptyDeleter` 一律返回 0，不驱动单 Isolate 外部内存 GC 阈值；若宿主用 `BackingStore::WrapAllocation` 挂接自定义 `DeleterCallback` 并把 `free()` 延后到事件循环下一轮，V8 堆指标会显示已彻底回收，而进程 `rss` 却持续飙升。

### 3.4 V8 Sandbox 下的上限与安全指针编码

`JSArrayBuffer::kMaxByteLength` 随目标平台分三档 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.h)：32 位限 `kMaxInt`（2 GiB - 1）；64 位非沙箱（如 Node.js v26.15.1 默认构建）限 `kMaxSafeInteger`（$`2^{53} - 1`$）；64 位开启 `V8_ENABLE_SANDBOX`（如 Chrome 桌面版）限 `kMaxSafeBufferSizeForSandbox = 32 GiB - 1`（34,359,738,367 B），且 `backing_store`/`external_pointer` 改为指向 1 TiB 沙箱空间的 `SandboxedPointer`、`raw_byte_length`/`raw_byte_offset`/`raw_length` 改为高位左移保护的 `BoundedSize`，堵死堆内篡改长度直接越界覆写 C++ 控制流的攻击路径。

---

## 4. 变长缓冲区（RAB/GSAB）、`transfer()` 零拷贝与 `Float16Array` 演进

### 4.1 预留虚拟页 + 按需提交：`ResizeInPlace` 与 `GrowInPlace`

ECMAScript 引入 `ResizableArrayBuffer`（`new ArrayBuffer(init, { maxByteLength })`）与 `GrowableSharedArrayBuffer`（`new SharedArrayBuffer(init, { maxByteLength })`），借助操作系统的虚拟地址保留（Reserve）与物理页提交（Commit）分离实现地址不变的原地伸缩。创建时，`GetResizableBackingStorePageConfiguration` 按 `AllocatePageSize()` 将初值与上限对齐为 `initial_pages` 与 `max_pages` [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.cc)，`TryAllocateAndPartiallyCommitMemory` 一次性保留最大虚拟地址区间、仅提交前 `initial_pages` 读写权限。如 `calc/03.py` 所示，`new ArrayBuffer(8192, { maxByteLength: 64 * 1024 * 1024 })` 预留 64 MiB（16,384 个 4 KiB 页）虚存，初始仅提交 8 KiB（2 页，占 0.0122%）。

`ab.resize(newLen)` 调用 `BackingStore::ResizeInPlace`（`deps/v8/src/objects/backing-store.cc:606-668`） [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/backing-store.cc)：

```cpp
// deps/v8/src/objects/backing-store.cc:619-667 (节选)
if (new_byte_length < byte_length_) {
  memset(static_cast<uint8_t*>(buffer_start_) + new_byte_length, 0,
         byte_length_ - new_byte_length); // 清零防再扩容见旧字节
  if (new_committed_pages < old_committed_pages &&
      !i::SetPermissions(GetPlatformPageAllocator(),
          static_cast<uint8_t*>(buffer_start_) + new_committed_length,
          old_committed_length - new_committed_length, PageAllocator::kNoAccess))
    return kFailure;
  byte_length_ = new_byte_length;
  return kSuccess;
}
if (!i::SetPermissions(GetPlatformPageAllocator(), buffer_start_,
                       new_committed_length, PageAllocator::kReadWrite)) return kFailure;
byte_length_ = new_byte_length;
return kSuccess;
```

缩容时先显式 `memset` 清零再对多余整页设 `kNoAccess`，同时兜底了末页残余字节与部分 OS 重新提交不保证归零的差异。跨线程共享的 GSAB 只允许单调增长：`BackingStore::GrowInPlace`（`backing-store.cc:671-718`）以 `memory_order_seq_cst` 读取 `old_byte_length`，循环执行 `SetPermissions(kReadWrite)` 与 `byte_length_.compare_exchange_weak`；多核并发 `grow` 时，若另一线程已扩至更大尺寸则返回 `kRace` 抛 `RangeError`，反之自动重试 [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/backing-store.cc)。

### 4.2 四类视图与 `RAB_GSAB_*` 12 态动态边界检查

`deps/v8/src/objects/js-array-buffer.tq:61-71` 用 `JSArrayBufferViewFlags`（`is_length_tracking`、`is_backed_by_rab`）区分四类视图 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.tq)：

- **普通固定视图**：定长 AB/SAB 或显式定长 GSAB 视图，构造后永不越界，使用常规 12 种 `TYPED_ARRAYS` 元素种类，直读本地 `raw_length`。
- **定长 RAB 视图**：`rab.resize()` 缩至 `offset + len` 以下时进入越界失效态（`IsOutOfBounds()`），方法调用经 `JSTypedArray::Validate` 抛 `TypeError`。
- **长度追踪 RAB 视图**（省略长度构造）：`byte_length` 置 0，每次访问动态读取 `JSArrayBuffer.byte_length - byte_offset`。
- **长度追踪 GSAB 视图**：经 `JSArrayBuffer::GsabByteLength` 对底层 `BackingStore::byte_length_` 做 `seq_cst` 原子读，防止读到旧长度 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.cc)。

V8 为后三类独立划出 12 种 `RAB_GSAB_*` `ElementsKind`，避免动态长度回查污染定长视图快路径；固定尺寸载荷应继续使用定长 `ArrayBuffer`。

### 4.3 `ArrayBuffer.prototype.transfer()` 与单视图分离保护

ES2024 的 `ArrayBuffer.prototype.transfer([newLength])` 与 `transferToFixedLength`（及 V8 14.6 已实现的 `transferToImmutable` / `sliceToImmutable`）把所有权移交新缓冲并将旧缓冲置为 `detached` [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-arraybuffer.cc) [[23]](https://tc39.es/proposal-arraybuffer-transfer/)。

为避免单次 `transfer()` 击穿全局 `ArrayBufferDetachingProtector`，V8 14.6 引入单视图追踪（`typed-array-createtypedarray.tq:29-49`、`js-array-buffer.cc:178-238`） [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.cc) [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/typed-array-createtypedarray.tq)：`views_or_detach_key` 从 `kNoView`（`Smi(0)`）起，挂首个视图时记为弱引用 `StrongToWeak(view)`，挂第二个视图才退化为 `kManyViews`（`Smi(1)`）。`DetachInternal` 调用 `TryDetachViews` 时，若仅有 0 或 1 个 `JSTypedArray`，直接由 `JSTypedArray::MarkDetached` 把该视图原位迁移至 `JSDetachedTypedArray` 并将 `raw_length` 清零，全局 `ArrayBufferDetachingProtector` 保持完好，收窄了分离操作的去优化影响面。

### 4.4 ES2025 `Float16Array` 与全家族选型矩阵

V8 14.6 原生支持 ES2025 `Float16Array`（`FLOAT16_ELEMENTS` 与 `RAB_GSAB_FLOAT16_ELEMENTS`，IEEE 754 `binary16` 2 B 步长，配合 `Math.f16round` 与 `DataView.{get,set}Float16`） [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.h) [[24]](https://tc39.es/proposal-float16array/)，在 AI 嵌入向量与 WebGPU 纹理载荷下相比 `Float32Array` 再省 50%、相比 `Float64Array` 省 75%。六大存储形态横向对照如下：

![六类数组方案在槽宽、扫描压力与扩容上差异悬殊](assets/03-elements-kinds-arrays-typedarrays/fig-08.svg)

---

## 5. 典型故障与公开事故：格混淆、哨兵泄漏与堆外清扫阻塞

`ElementsKind`、空洞哨兵与堆外 `BackingStore` 紧密耦合：编译器或 IC 漏掉一次格转换便可能酿成类型混淆零日，宿主阻塞堆外清扫则会在 `heapUsed` 平稳的假象下冲爆 RSS。以下拆解三起公开事故与一组定量算例。

### 5.1 【公开事故】Google Chrome / V8（`CVE-2020-6418`）：TurboFan 漏标 `kJSCreate` 副作用引发 `ElementsKind` 类型混淆

2020 年 2 月，Google TAG 的 Clément Lecigne 上报在野零日 `CVE-2020-6418`（Chromium issue `1053604`，影响 Chrome 60–80），Google 于 2020 年 2 月 24 日在 Chrome `80.0.3987.122` 修复；Google Project Zero（Samuel Groß、Sergei Glazunov）公布了完整 RCA [[26]](https://googleprojectzero.github.io/0days-in-the-wild/0day-RCAs/2020/CVE-2020-6418.html)。

TurboFan 内联 `Array.prototype.pop`/`push` 时调用 `NodeProperties::InferReceiverMapsUnsafe` 沿效果链推断接收者 `Map`（含 `ElementsKind`）。正常遇到潜在副作用节点需降级为 `kUnreliableReceiverMaps` 以保留 `CheckMaps`；但 `src/compiler/node-properties.cc` 对 `IrOpcode::kJSCreate` 只检查了当前节点是否为接收者分配点，否则直接 `break`，漏标不可靠。攻击者把带 `get` 陷阱的 `Proxy` 作为 `Reflect.construct` 的 `newTarget`，借 `kJSCreate` 查 `prototype` 的副作用向 `PACKED_SMI_ELEMENTS` 数组写入 `1.1`，瞬间将其转为 `FixedDoubleArray`；TurboFan 仍按旧 `Map` 省略检查，令无盒装双精度与 Tagged 指针互相混淆，构造 `fakeobj` 与伪造 `TypedArray` 覆写 WebAssembly RWX 机器码执行壳码（野外串联 Windows 零日 `CVE-2020-0938`/`1020`/`1027`） [[26]](https://googleprojectzero.github.io/0days-in-the-wild/0day-RCAs/2020/CVE-2020-6418.html)。

Georg Neis 于 2020 年 2 月 19 日提交 commit `fb0a60e15695`，仅补上一行 `result = kUnreliableReceiverMaps;` 便封堵漏洞 [[25]](https://github.com/v8/v8/commit/fb0a60e15695466621cf65932f9152935d859447)：

```cpp
// v8/v8 commit fb0a60e15695466621cf65932f9152935d859447 (src/compiler/node-properties.cc)
case IrOpcode::kJSCreate: {
  if (IsSame(receiver, effect)) return kNoReceiverMaps;
  result = kUnreliableReceiverMaps;  // JSCreate can have side-effect.
  break;
}
```

### 5.2 【公开事故】Google Chrome / V8（`CVE-2023-3079`）：`KeyedStoreIC` 漏拦严格模式 `arguments` 扩容致 `the_hole` 哨兵泄漏

2023 年 6 月 1 日，Google TAG 的 Clément Lecigne 再次报告在野零日类型混淆漏洞 `CVE-2023-3079`（Chromium issue `1450481`，高危），Google 于 6 月 5 日在 Chrome `114.0.5735.106`（macOS/Linux）与 `114.0.5735.110`（Windows）紧急修复 [[28]](https://chromereleases.googleblog.com/2023/06/stable-channel-update-for-desktop.html)。

根因落在了严格模式 `arguments` 与 `JSArray` 的细微夹缝上：严格模式 `arguments`（`JSStrictArgumentsObject`）复用 `PACKED_ELEMENTS`，但并非 `JSArray`。当多态 `KeyedStoreIC::StoreElementHandler()`（`src/ic/ic.cc`）带着面向 `JSArray` 的越界扩容模式为严格模式 `arguments` 选派处理器时，错误下发了快路径扩容桩；越界写入扩出底层 `FixedArray` 并用 `the_hole` 填充新槽，却漏掉了对非 `JSArray` 对象的 `PACKED_ELEMENTS → HOLEY_ELEMENTS` 迁移。后续读取信任 `PACKED_ELEMENTS` 不变量跳过空洞检查，直接把内部 `the_hole` 哨兵泄漏给用户态 JS，进而击穿内置集合与 JIT 类型边界。

Igor Sheludko 于 2023 年 6 月 2 日提交 commit `e144f3b71e64` 修复 [[27]](https://github.com/v8/v8/commit/e144f3b71e64e01d6ffd247eb15ca1ff56f6287b)：

```cpp
// v8/v8 commit e144f3b71e64e01d6ffd247eb15ca1ff56f6287b (src/ic/ic.cc)
if (receiver_map->IsJSArgumentsObjectMap() &&
    receiver_map->has_fast_packed_elements()) {
  code = StoreHandler::StoreFastElementBuiltin(isolate(), STANDARD_STORE);
}
```

强制让严格模式 `arguments` 仅在界内走快写、越界回退慢路径完成正确的 `ElementsKind` 迁移，守住了 `PACKED` 不变量防止 `the_hole` 外泄。

### 5.3 【公开事故】Node.js Core（`#38300`）：`Buffer.from(str)` 自定义 `BackingStore` 析构延迟致同步循环 RSS 升至 4.92 GB

2021 年 4 月 19 日，社区在 `nodejs/node#38300` 报告 Node.js v14.5.0 起引入（波及 v14.16.1、v15.14.0 与 v16.0.0-pre）的生产 OOM 回归：在同步循环中调用 100 万次 `Buffer.from('x'.repeat(10000))` 且每 10 万次显式触发 `gc()`，macOS 上 `v16.0.0-pre` 的进程 `rss` 在第 50 万步冲至 4,917,829,632 B（4.92 GB / 4.58 GiB），循环结束后仍停留在 4.56 GB，而 `heapUsed` 仅 3.16 MB（`rss / heapUsed` 达 1,443 倍）、`arrayBuffers` 仅 10.04 KB（v14.16.1 峰值亦达 4.74 GB）；但字符串长度低于 4096 或循环让出事件循环时即不复现 [[29]](https://github.com/nodejs/node/issues/38300)。

维护者排查确认：长度 $`\ge 4096`$ 绕过 8 KiB 半池后，`src/node_buffer.cc` 通过 `UncheckedMalloc` 分配原生内存并包装为带自定义释放回调的 `v8::BackingStore`；为遵守原生扩展 ABI（回调需在创建线程执行且允许跑 JS），`OnBackingStoreFree()` 调用 `SetImmediateThreadsafe()` 将 `free()` 延后到下一轮事件循环。同步循环不让出控制权，导致 V8 GC 虽已回收全部 JS 包装，海量堆外字节却堆积在 `SetImmediate` 队列中直至 OOM。

2021 年 4 月 21 日，James M Snell 在 PR `#38337`（commit `720fdf2f80`）改为直接调用 `v8::ArrayBuffer::NewBackingStore(isolate, length)` 交由 V8 `ArrayBufferAllocator` 与 `ArrayBufferSweeper` 回收 [[30]](https://github.com/nodejs/node/commit/720fdf2f80b4973b9f5276df6ebf4d67e17e37a2)。复测峰值 `rss` 从 4.92 GB 压平至 72,593,408 B（72.59 MB，降幅 98.52%），耗时亦从 9.3 s 降至 7.9 s [[29]](https://github.com/nodejs/node/issues/38300)。

### 5.4 【示意】100 万点金融时序特征流水线：五种数组存储方案的堆内外内存与拷贝定量复算

以下为按机制构造的示意场景，数字为算例，均按 Node.js v26.15.1 默认 64 位非压缩构建（对照指针压缩）由 `calc/03.py` 复算。设风控流水线需缓存 $`N = 1,000,000`$ 个双精度浮点特征值：

- **方案 A（`new Float64Array(1_000_000)`）**：堆外数据区 8,000,000 B + V8 堆内 200 B（`JSTypedArray` 104 B + `JSArrayBuffer` 96 B；压缩 144 B）= 8,000,200 B（8.00 MB / 7.63 MiB，基线 1.00×），0 次扩容、0 元素 GC 扫描。
- **方案 B（`new Float32Array(1_000_000)`）**：容忍约 7 位有效数字时，总计 4,000,200 B（4.00 MB / 3.81 MiB，0.50× 基线）。
- **方案 C（`[]` 循环 `push` 保持 `PACKED_DOUBLE_ELEMENTS`）**：按 `1.5x + 16` 经历 26 次扩容、累计拷贝 2,418,566 槽（19.35 MB），终态容量 1,209,695 槽，总计 9,677,608 B（9.68 MB / 9.23 MiB，1.21× 基线）。
- **方案 D（混入 1 个 `null` 退化为 `HOLEY_ELEMENTS`）**：底层转 `FixedArray`（9.68 MB / 压缩 4.84 MB）且 100 万浮点全部盒装为 `HeapNumber`（16.00 MB / 压缩 12.00 MB），总计 25,677,608 B（25.68 MB / 24.49 MiB，3.21×；压缩 16.84 MB），外加 100 万老生代 GC 追踪对象。
- **方案 E（先写 `arr[1_000_000] = 0` 触发 `kMaxGap = 1024` 进 `NumberDictionary`）**：填满 100 万点后哈希表扩至 2,097,152 桶（50.33 MB / 压缩 25.17 MB），叠加 100 万 `HeapNumber` 后总计 66,331,728 B（66.33 MB / 63.26 MiB，8.29× 基线；压缩 37.17 MB）。

![百万浮点时序在不同存储下总内存相差八倍以上](assets/03-elements-kinds-arrays-typedarrays/fig-09.svg)

---

## 6. 生产排障与代码治理 Runbook（12 条可核验清单）

- [ ] **用 `%DebugPrint` 核查热路径 `ElementsKind`**：本地运行 `node --allow-natives-syntax -e 'const a=[1,2]; %DebugPrint(a);'` 确认数值集合停在 `PACKED_SMI`/`PACKED_DOUBLE`，不带入生产参数。
- [ ] **用 `--trace-elements-transitions` 定位退化栈**：压测执行 `node --trace-elements-transitions app.js 2>&1 | grep -E 'DICTIONARY_ELEMENTS|HOLEY_ELEMENTS'` 捕获盒装或字典化调用点。
- [ ] **消除数值数组 `null`/`undefined` 占位**：缺失浮点改用 `NaN` 或并行 `Uint8Array` 掩码，维持 `PACKED_DOUBLE_ELEMENTS` 防止百万 `HeapNumber` 盒装。
- [ ] **禁用跳写尾部预扩容**：排查 `arr[len - 1] =` 等大跨度写入，避免触碰 `kMaxGap = 1024` 或老生代 500 阈值，改用 `TypedArray` 或 Node.js v26+ `new Array(len).fill(0)`。
- [ ] **替换循环中的 `delete arr[i]`**：改用原地覆盖、`splice` 或尾交换 `pop()`，避免引入空洞并触发每 `length / 16` 次的 `NormalizeElements` 抽检。
- [ ] **用 `--trace-protector-invalidation` 验证守卫完好**：预发加载全量依赖，核查 `NoElements`、`ArraySpecies` 与 `ArrayBufferDetaching` 无失效日志。
- [ ] **审计小定型数组（$`\le 64\text{ B}`$）的 `.buffer` 访问**：短 `Uint8Array` 直接按视图读写，避免触发 `JSTypedArray::GetBuffer` 原生 `malloc` 与拷贝。
- [ ] **联合监控 `rss` 与 `heapUsed`/`arrayBuffers`**：采点 `process.memoryUsage()`，若 `rss` 独涨而 V8 指标平稳，按 `nodejs/node#38300` 排查原生自定义 `DeleterCallback` 延迟释放。
- [ ] **保持 `transfer()`/`postMessage` 目标为单视图**：借 `views_or_detach_key` 单弱引用原位转 `JSDetachedTypedArray`，避免击穿 `ArrayBufferDetachingProtector`。
- [ ] **收窄 RAB/GSAB `{ maxByteLength }` 适用面**：仅在流式伸缩或跨 Worker 增长缓冲启用，评估虚存保留与 GSAB `seq_cst` 动态读开销；定长数据坚持普通 `ArrayBuffer`。
- [ ] **在嵌入向量与媒体场景评估 `Float16Array` / `Float32Array`**：Node.js v26.15.1 支持 ES2025 `Float16Array`（2 B/项），相对 `Float64Array` 省 75% 堆外内存与传输带宽。
- [ ] **用 Heap Snapshot 对比 `NumberDictionary` 与 `HeapNumber` 增量**：按 Retained Size 排序，沿 Retainers 链反向定位被稀疏退化或异构污染的业务数组。

---

## 延伸阅读

- **本卷上下游**：上一篇 [JS-02｜Hidden Class（Map）与快慢属性退化](./02-hidden-classes-maps-descriptor-arrays.md) 拆解了 `Map` 布局与命名属性；下一篇 [JS-04｜V8 字符串五种形态与 Map/Set 确定性哈希](./04-strings-cons-sliced-map-set-ordered-hash.md) 剖析字符串切片泄漏与有序哈希表；后续 [JS-11｜V8 Sandbox 内存安全隔离](./11-v8-sandbox-pointer-tables-memory-safety.md)、[JS-14｜Oilpan 与 ExternalMemory 泄漏治理](./14-oilpan-cppheap-external-memory-leaks.md) 与 [JS-17｜Node.js Buffer 8 KiB 池与 Streams 背压](./17-nodejs-buffer-streams-backpressure-undici.md) 进一步衔接沙箱指针表、堆外内存压力与 `Buffer` 池化。
- **兄弟书对照**：单态切片与扩容对照 [《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/) 与 [《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)；全指针列表与 NaN-boxing 混合表对照 [《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/) 与 [《LuaJIT 源码长卷》](https://zyaochen.github.io/luajit-source-scroll/)；虚页预留与 RSS 治理见 [《SRE-Runtime》](https://zyaochen.github.io/sre-runtime/) 与 [《SRE-System》](https://zyaochen.github.io/sre-system/)。

---

## 参考文献

[1] Node.js / V8 Team. deps/v8/src/objects/elements-kind.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.h)

[2] Node.js / V8 Team. deps/v8/src/objects/elements-kind.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements-kind.cc)

[3] Node.js / V8 Team. deps/v8/src/objects/elements.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/elements.cc)

[4] Node.js / V8 Team. deps/v8/src/objects/js-array.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array.h)

[5] Node.js / V8 Team. deps/v8/src/objects/js-objects.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h)

[6] Node.js / V8 Team. deps/v8/src/objects/js-objects-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects-inl.h)

[7] Node.js / V8 Team. deps/v8/src/objects/fixed-array.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array.h)

[8] Node.js / V8 Team. deps/v8/src/objects/fixed-array-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h)

[9] Node.js / V8 Team. deps/v8/src/objects/dictionary.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h)

[10] Node.js / V8 Team. deps/v8/src/common/globals.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)

[11] Node.js / V8 Team. deps/v8/src/execution/protectors.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/protectors.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/execution/protectors.h)

[12] Node.js / V8 Team. deps/v8/src/objects/js-array-buffer.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.tq)

[13] Node.js / V8 Team. deps/v8/src/objects/js-array-buffer.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.h)

[14] Node.js / V8 Team. deps/v8/src/objects/js-array-buffer-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer-inl.h)

[15] Node.js / V8 Team. deps/v8/src/objects/js-array-buffer.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-array-buffer.cc)

[16] Node.js / V8 Team. deps/v8/src/objects/backing-store.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/backing-store.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/backing-store.cc)

[17] Node.js / V8 Team. deps/v8/src/heap/array-buffer-sweeper.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/array-buffer-sweeper.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/array-buffer-sweeper.h)

[18] Node.js / V8 Team. deps/v8/src/builtins/builtins-array.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-array.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-array.cc)

[19] Node.js / V8 Team. deps/v8/src/builtins/builtins-arraybuffer.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-arraybuffer.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-arraybuffer.cc)

[20] Node.js / V8 Team. deps/v8/src/builtins/typed-array-createtypedarray.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/typed-array-createtypedarray.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/typed-array-createtypedarray.tq)

[21] Mathias Bynens (V8 Team). Elements kinds in V8 (2017 / updated 2025) [https://v8.dev/blog/elements-kinds](https://v8.dev/blog/elements-kinds)

[22] Leszek Swirski (V8). [array] Array.fill tries to transition to optimal elements kind — commit 785a0f641980 (2025) [https://github.com/v8/v8/commit/785a0f641980a255e70ead6ebdca62a5531a5098](https://github.com/v8/v8/commit/785a0f641980a255e70ead6ebdca62a5531a5098)

[23] TC39. ECMAScript Proposal: ArrayBuffer transfer (2024) [https://tc39.es/proposal-arraybuffer-transfer/](https://tc39.es/proposal-arraybuffer-transfer/)

[24] TC39. ECMAScript Proposal: Float16Array (2024–2025) [https://tc39.es/proposal-float16array/](https://tc39.es/proposal-float16array/)

[25] Georg Neis (V8). [turbofan] Fix bug in receiver maps inference — commit fb0a60e15695 (2020) [https://github.com/v8/v8/commit/fb0a60e15695466621cf65932f9152935d859447](https://github.com/v8/v8/commit/fb0a60e15695466621cf65932f9152935d859447)

[26] Samuel Groß & Sergei Glazunov (Google Project Zero). CVE-2020-6418: Chrome incorrect side-effect modelling issue in Turbofan leading to type confusions (2020) [https://googleprojectzero.github.io/0days-in-the-wild/0day-RCAs/2020/CVE-2020-6418.html](https://googleprojectzero.github.io/0days-in-the-wild/0day-RCAs/2020/CVE-2020-6418.html)

[27] Igor Sheludko (V8). [ic] Fix store handler selection for arguments objects — commit e144f3b71e64 (2023) [https://github.com/v8/v8/commit/e144f3b71e64e01d6ffd247eb15ca1ff56f6287b](https://github.com/v8/v8/commit/e144f3b71e64e01d6ffd247eb15ca1ff56f6287b)

[28] Chrome Releases Team. Stable Channel Update for Desktop — CVE-2023-3079 (2023) [https://chromereleases.googleblog.com/2023/06/stable-channel-update-for-desktop.html](https://chromereleases.googleblog.com/2023/06/stable-channel-update-for-desktop.html)

[29] Node.js Project. Issue #38300: Buffer.from(str) memory leak (2021) [https://github.com/nodejs/node/issues/38300](https://github.com/nodejs/node/issues/38300)

[30] James M Snell (Node.js). Commit 720fdf2f80: src: avoid deferred gc/cleanup for Buffer.from — PR #38337 (2021) [https://github.com/nodejs/node/commit/720fdf2f80b4973b9f5276df6ebf4d67e17e37a2](https://github.com/nodejs/node/commit/720fdf2f80b4973b9f5276df6ebf4d67e17e37a2)

上一篇：[JS-02｜值表示、对象模型与内存布局｜Hidden Class（Map）、DescriptorArray、过渡树与快慢属性退化](./02-hidden-classes-maps-descriptor-arrays.md) · [目录](./README.md) · 下一篇：[JS-04｜值表示、对象模型与内存布局｜V8 字符串五种形态（Cons/Sliced/Thin）、内化表与 Map/Set 确定性哈希](./04-strings-cons-sliced-map-set-ordered-hash.md)
