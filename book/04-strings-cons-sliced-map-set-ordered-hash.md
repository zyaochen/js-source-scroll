# JS-04｜值表示、对象模型与内存布局｜V8 字符串五种形态（Cons/Sliced/Thin）、内化表与 Map/Set 确定性哈希

> ECMAScript 将字符串定义为不可变的 UTF-16 码元序列，将 `Map`/`Set` 定义为按插入序迭代的键值集合；V8 14.6（Node.js v26.15.1）以 `InstanceType` 低 7 位拆分出五种字符串物理形态、以 `StringTable` 与 `StringForwardingTable` 支撑并发驻留，并用 `OrderedHashTable` 桶数组加紧凑数据槽同时满足 $`O(1)`$ 查找与确定性插入序；这套追求零拷贝与快路径的设计，也留下了 13 字符 `SlicedString` 钉死 50 MiB 父串、单非 Latin-1 字符令整串内存翻倍、以及单张 `Map`/`Set` 触顶 $`2^{24}`$ 硬上限抛出 `RangeError` 的典型生产暗礁。

## 导读 · 先给结论

服务端 JavaScript 进程中，字符串与集合常占过半老生代堆内存。表面上的 `a + b`、`str.slice(0, 16)`、`map.set(k, v)` 与 `weakMap.set(obj, meta)` 对应 V8 对象模型里形态变化最剧烈、保留路径最隐蔽的两套子系统。基于 Node.js v26.15.1 LTS（commit `941629326e`，V8 14.6.202.34，默认 64 位非压缩指针 $`k_{\text{tagged}} = 8\text{ B}`$、关闭 V8 Sandbox）源码精读与 `calc/04.py` 复算，核心结论如下：

- **五种字符串形态由 `InstanceType` 低 7 位编码**：V8 把字符串拆成 `SeqString`（Latin-1 / UTF-16）、延迟拼接二叉树 `ConsString`、父串视图 `SlicedString`、内化重定向 `ThinString` 与堆外 `ExternalString`。`ConsString::kMinLength` 与 `SlicedString::kMinLength` 均为 13；小于 13 字符直接拷贝成扁平串，达到 13 字符则构造 32 B（压缩指针 20 B）间接对象。因 GC 未实现切片截断，留存 1 个 16 字符子串即可将 50 MiB 父串钉死在老生代，保留放大 1,638,401.5 倍。
- **单字节紧凑编码与整串 UTF-16 升格**：码点全落在 `0x00..0xFF` 的串用 `SeqOneByteString`（1 B/字符）；混入 1 个中文或 Emoji 即令整条扁平串升格为 `SeqTwoByteString`，100,000 字符 ASCII 串尾拼 1 个汉字或 Emoji 后从 100,016 B 翻倍至 200,024 B（2.00 倍）。64 位单串硬上限 `String::kMaxLength` 为 $`2^{29} - 24 = 536{,}870{,}888`$ 码元。
- **32 位 `raw_hash_field` 四态复用与无锁读 `StringTable`**：`Name::raw_hash_field` 低两位 `HashFieldType` 区分常规 `rapidhash`（`0b10`）、数组索引缓存（`0b00`，长度不超过 7 位且 Node.js v26.15.1 默认开启 `V8_ENABLE_SEEDED_ARRAY_INDEX_HASH` 三轮可逆置换）、共享堆转发表下标（`0b01`）与空态（`0b11`）；超 16,383 字符退化为长度哈希。`StringTable` 以堆外 `OffHeapStringHashSet` 实现无锁 `Acquire_Load` 读、锁外预分配与 `write_mutex_` 双检写，扩容留存 `previous_data_` 避免悬空读。
- **`OrderedHashTable` 的 $`2^{24}`$ 硬上限与 `EphemeronHashTable` 十轮退守**：`Map`/`Set` 在单块 `FixedArray` 内并置桶数组与顺序数据槽，`kLoadFactor = 2`，删除写入 `hash_table_hole_value()` 并在活跃数跌破容量 $`1/4`$ 时半容量缩容；受 `FixedArray::kMaxLength`（128 Mi 槽）与 2 次幂容量约束，单张 `Map`/`Set` 上限均为 $`2^{24} = 16{,}777{,}216`$ 条，超限直接抛 `RangeError`。`WeakMap`/`WeakSet` 底层为 `EphemeronHashTable`，Mark-Compact 不动点迭代超 10 轮切换 `key_to_values_` 线性反查，避免深链 $`O(K^2)`$ 停顿。

![五种字符串形态与两类集合决定堆占用和查找上限](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-01.svg)

| 章节 | 核心问题 | 关键源码定位（`nodejs/node@v26.15.1`） |
|---|---|---|
| 第 1 章 | `InstanceType` 低 7 位编码、五种字符串物理布局、13 字符门槛与 `SlowFlatten` | `instance-type.h`、`string.{tq,h,inl.h,cc}`、`factory-base.cc`、`factory.cc` |
| 第 2 章 | `raw_hash_field` 四态编码、`rapidhash` 加盐、`StringTable` 无锁读与 `StringForwardingTable` | `name.h`、`string-hasher-inl.h`、`hash-seed.cc`、`string-table.cc`、`string-forwarding-table.h` |
| 第 3 章 | `OrderedHashMap`/`OrderedHashSet` 桶槽布局、`SameValueZero`、空洞缩容与 $`2^{24}`$ 上限 | `ordered-hash-table.{h,cc}`、`fixed-array.h`、`builtins-collections-gen.cc`、`objects.cc` |
| 第 4 章 | `WeakMap`/`WeakSet` `EphemeronHashTable`、对象身份哈希藏匿与十轮不动点退守 | `hash-table.h`、`objects.cc`、`mark-compact.cc`、`v8.dev/blog/hash-code` |
| 第 5 章 | 3 起公开事故（Crawlee `SlicedString`、Node.js `rapidhash`/索引 HashDoS、TS `Map` 上限）与量化算例 | `crawlee#3809`、`node#31891`、`CVE-2025-27209`、`CVE-2026-21717`、`TypeScript#55630`、`calc/04.py` |
| 第 6 章 | 12 条生产排障与代码治理 Runbook | Heap Snapshot、`--trace-gc`、`Buffer` 脱钩、分片 `Map` 与 `WeakMap` 审计 |

---

## 1. V8 字符串五种形态、`InstanceType` 位编码与延迟扁平/切片机制

### 1.1 为何不能只用一种连续字符数组

按照 ECMAScript 规范，JavaScript 字符串具有不可变性与按 UTF-16 码元索引两条约束。如果运行时对一切字符串操作都采用单一连续双字节数组，两类高频工作负载会立刻撞墙：

- **拼接放大**：模板渲染、日志拼装与流式响应组装常在循环中连续执行 `s += chunk`。若每次 `+` 都分配新数组并拷贝前后两段，$`N`$ 次拼接的总拷贝字节数退化为 $`O(N^2)`$。
- **切片与全宽编码浪费**：HTML/JSON 解析、正则捕获组与 URL 拆分会产生海量短命子串；同时服务端绝大多数 HTTP 头、JSON 键名与 UUID 只含 ASCII/Latin-1 字符（码点 $`\le \text{0xFF}`$），一律按 UTF-16 双字节存放会直接浪费一半堆空间与缓存带宽。

V8 把「逻辑上不可变的字符串」拆解为五种可相互转换的堆对象物理形态：`SeqString`、`ConsString`、`SlicedString`、`ThinString` 与 `ExternalString` [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.tq)。上层 JS 代码感知不到物理形态切换，所有字符读取、比较与哈希计算都由引擎依据 `Map::instance_type` 的位掩码快速分派。

### 1.2 `InstanceType` 低 7 位编码与五种对象内存布局

阅读 `deps/v8/src/objects/instance-type.h`，V8 把全部字符串类型安排在 `uint16_t` `InstanceType` 数值空间的最底端 `0..127`：只要高 9 位（bits 7..15，`kIsNotStringMask = ~((1 << 7) - 1)`）全为 0，一条位与指令就能判定任意 `HeapObject` 是字符串，无需范围比较 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/instance-type.h)。低 7 位各自承担正交语义：

```text
StringInstanceType (uint16_t, deps/v8/src/objects/instance-type.h & string.tq)

bit 7..15 : 000000000  (kIsNotStringMask = 0xFF80; 全 0 即 String)
bit 6     : is_shared              (kSharedStringTag = 1 << 6, 跨 Isolate 共享串)
bit 5     : is_not_internalized    (kNotInternalizedTag = 1 << 5; 0=已内化, 1=未内化)
bit 4     : is_uncached            (kUncachedExternalStringTag = 1 << 4; 仅 External)
bit 3     : is_one_byte            (kOneByteStringTag = 1 << 3; 1=Latin-1, 0=UTF-16)
bit 0..2  : StringRepresentationTag
              0x0 (0b000) = kSeqStringTag       (Direct)
              0x1 (0b001) = kConsStringTag      (Indirect, bit0 = 1)
              0x2 (0b010) = kExternalStringTag  (Direct)
              0x3 (0b011) = kSlicedStringTag    (Indirect, bit0 = 1)
              0x5 (0b101) = kThinStringTag      (Indirect, bit0 = 1, bit2 = kThinStringTagBit)
```

这套位布局有两处硬件友好设计：第一，bit 0（`kIsIndirectStringMask = 1 << 0`）把五种形态一刀切为「直接串（Direct：`Seq`、`External`）」与「间接串（Indirect：`Cons`、`Sliced`、`Thin`）」，`String::Flatten` 入口只需测一位就能让扁平串零分支返回 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-inl.h)；第二，`kThinStringTag = 0x5` 独占 bit 2（`kThinStringTagBit`），使热路径能单指令识别转发串。

所有字符串继承自 `Name`，共享定长 `String` 头部：偏移 0 的 `map`（$`k_{\text{tagged}}`$）、4 B 的 `raw_hash_field` 与 4 B 的 `length`。在 Node.js v26.15.1 默认 64 位非压缩构建（$`k_{\text{tagged}} = 8\text{ B}`$、`V8_ENABLE_SANDBOX = 0` 故外部指针槽为 8 B）与浏览器压缩指针加沙箱构建（$`k_{\text{tagged}} = 4\text{ B}`$、外部指针句柄 4 B）下，五种形态的精确堆尺寸如下（见 `calc/04.py`）：

| 物理形态 | 字段构成（紧随 `String` 头部） | 非压缩 64 位（Node 默认） | 压缩 + 沙箱（浏览器） | 典型生成途径 |
|---|---|---|---|---|
| `SeqOneByteString(N)` | `uint8_t chars[N]` 按字对齐 | $`\lceil(16 + N)/8\rceil \times 8\text{ B}`$ | $`\lceil(12 + N)/4\rceil \times 4\text{ B}`$ | ASCII/Latin-1 字面量、短拷贝、单字节扁平化 |
| `SeqTwoByteString(N)` | `uint16_t chars[N]` 按字对齐 | $`\lceil(16 + 2N)/8\rceil \times 8\text{ B}`$ | $`\lceil(12 + 2N)/4\rceil \times 4\text{ B}`$ | 含非 Latin-1 字符（中文/Emoji）的扁平串 |
| `ConsString` | `first: String` + `second: String` | 32 B | 20 B | `+` 拼接结果长度 $`\ge 13`$ |
| `SlicedString` | `parent: String` + `offset: Smi` | 32 B | 20 B | `slice`/`substring`/`RegExp` 捕获长度 $`\ge 13`$ |
| `ThinString` | `actual: String` | 24 B | 16 B | 非原地内化时把原串原地改写为重定向指针 |
| `ExternalString`（缓存/非缓存） | `resource` (+ `resource_data`) | 32 B / 24 B | 20 B / 16 B | 宿主 C++ / Node.js 零拷贝暴露堆外缓冲 |

![低七位编码区分五种字符串形态与单双字节布局](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-02.svg)

关于单串长度硬上限，`deps/v8/include/v8-primitive.h` 将 `v8::String::kMaxLength` 定义为指针宽度相关的编译期常量 [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-primitive.h)：64 位平台为 $`2^{29} - 24 = 536{,}870{,}888`$ 个码元（对应 `SeqOneByteString` 约 512.00 MiB、`SeqTwoByteString` 约 1024.00 MiB），32 位平台为 $`2^{28} - 16 = 268{,}435{,}440`$ 个码元（约 256.00 MiB）。`deps/v8/src/objects/string.h` 的 `ObjectTraits<String>` 用四条 `static_assert` 锁定该上限的工程原因：任意字符串的 `length`、两串相加的 `2 * kMaxLength` 及最大双字节串的字节总数 `kMaxLength * 2 + kHeaderSize`，均要装进 31 位有符号 `Smi` 与 32 位 `int`，保证堆分配器用 `FreeSpace` 填充覆盖该对象时不发生整数溢出 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.h)。超出 `kMaxLength` 会立即抛出 `RangeError: Invalid string length`。

### 1.3 `SeqOneByteString` 到 `SeqTwoByteString` 的传染式翻倍

ECMAScript 允许字符串承载任意 16 位 UTF-16 码元，V8 在 `Factory::NewStringFromTwoByte` 与 `FactoryBase::NewConsString` 中则尽量维持单字节表示：全部码元落在 `0x00..0xFF`（`unibrow::Latin1::kMaxChar`）即分配 `SeqOneByteString`。`String::NonOneByteStart` 用掩码 `0xFF00FF00...` 按 64 位字成批扫描 4 个 `uint16_t` 码元，任一高字节非零即转双字节。

紧凑编码的代价是整串升格。`FactoryBase::NewConsString` 的编码推导如下 [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/factory-base.cc)：

```cpp
// deps/v8/src/heap/factory-base.cc (Node.js v26.15.1 / V8 14.6.202.34)
bool left_is_one_byte = left->IsOneByteRepresentation();
bool right_is_one_byte = right->IsOneByteRepresentation();
bool is_one_byte = left_is_one_byte && right_is_one_byte;
```

左右任一侧为双字节，新建 `ConsString` 即挂上 `cons_two_byte_string_map()`；一旦因正则、`indexOf` 或编码写入而扁平化，`StringSlowFlatten` 分配 `SeqTwoByteString`，把数十万 ASCII 字符统一扩宽成 2 B。按 `calc/04.py` 复算：100,000 字符纯 ASCII 串占 100,016 B（97.67 KiB），末尾拼 1 个汉字或 1 个代理对 Emoji（2 个 UTF-16 码元）并扁平化后涨至 200,024 B（195.34 KiB），精确翻倍 2.00 倍。即便双字节父串仅开头含 1 个非 Latin-1 字符，对纯 ASCII 后半段切片生成的 `SlicedString` 仍继承双字节 `Map`，仅在长度小于 13 走 `NewCopiedSubstring` 时才会重新扫描降回单字节。

### 1.4 `ConsString` 延迟扁平化与 GC 短路消除

执行 `a + b` 时，`FactoryBase::NewConsString` 剥离两侧 `ThinString` 后按总长度路由：

1. 任一侧为空串直接返回另一侧，零分配；
2. 总长为 2 走 `MakeOrFindTwoCharacterString(c1, c2)` 复用双字符缓存；
3. 总长小于 `ConsString::kMinLength`（13）直接分配 `SeqString` 拷贝，避免 32 B 间接头大于正文；
4. 总长达 13 及以上分配 32 B（压缩指针 20 B）`ConsString`，以 $`O(1)`$ 写入 `first` 与 `second`。

连续拼接构造出左倾 `ConsString` 二叉树（Rope）。首次遇到 `str[i]`、`indexOf`、`RegExp.exec`、哈希或 UTF-8 编码需要连续指针时，V8 调用 `String::Flatten` → `String::SlowFlatten`（Torque 内建 `StringSlowFlatten`）：

```torque
// deps/v8/src/objects/string.tq (Node.js v26.15.1 / V8 14.6.202.34)
builtin StringSlowFlatten(cons: ConsString): String {
  // 分配与总长度等大的 SeqOneByteString 或 SeqTwoByteString
  // 调用 StringWriteToFlatOneByte/TwoByte 递归展平 Cons 树写入 allocated.chars
  cons.first = flat;
  cons.second = kEmptyString;
  return flat;
}
```

原地覆写 `cons.first = flat`、`cons.second = kEmptyString` 兼得两利：后续再访直接命中 `cons.IsFlat()` 解引用 `cons.first`；同时带 `kConsStringTag | kNotInternalizedTag` 位编码且右子树为空串的节点命中 `IsShortcutCandidate`，下一次 Scavenger 或 Mark-Compact 扫描槽位时会自动短路直指 `cons.first`，回收 32 B 中间壳与旧树骨架。按 `calc/04.py` 复算，10,000 次 16 字符拼接在扁平化前产生 9,999 个 `ConsString` 节点（骨架占 319,968 B = 312.47 KiB），首次索引触发 160,016 B（156.27 KiB）连续分配并展平，GC 短路随即腾空 312.47 KiB 骨架。

### 1.5 `SlicedString` 零拷贝陷阱、`ThinString` 与 `ExternalString`

与 `ConsString` 共用 13 字符门槛的 `SlicedString`，是 Node.js 服务里最常见的隐蔽 OOM 制造者。阅读 `Factory::NewProperSubString` [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/factory.cc)：

```cpp
// deps/v8/src/heap/factory.cc (Node.js v26.15.1 / V8 14.6.202.34)
Handle<String> Factory::NewProperSubString(DirectHandle<String> str,
                                           uint32_t begin, uint32_t end) {
  str = String::Flatten(isolate(), str);
  if (begin >= end) return empty_string();
  uint32_t length = end - begin;
  if (length == 1) return LookupSingleCharacterStringFromCode(str->Get(begin));
  if (length == 2) return MakeOrFindTwoCharacterString(str->Get(begin), str->Get(begin + 1));

  if (!v8_flags.string_slices || length < SlicedString::kMinLength) {
    return NewCopiedSubstring(str, begin, length);
  }

  int offset = begin;
  if (IsSlicedString(*str)) {
    auto slice = Cast<SlicedString>(str);
    str = direct_handle(slice->parent(), isolate());
    offset += slice->offset();
  }
  if (IsThinString(*str)) {
    auto thin = Cast<ThinString>(str);
    str = direct_handle(thin->actual(), isolate());
  }
  slice->set_parent(*str);
  slice->set_offset(offset);
  return handle(slice, isolate());
}
```

![十三字符门槛决定拼接与切片走零拷贝还是深拷贝](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-03.svg)

这段 C++ 揭示了四条工程事实：

- **12 字符与 13 字符的悬崖边界**：`SlicedString::kMinLength = 13`，`v8_flags.string_slices` 在 `flag-definitions.h` 中为只读常量 `DEFINE_BOOL_READONLY(string_slices, true, ...)`，运行期无法关闭。单测中 8–12 字符短假数据走 `NewCopiedSubstring` 拷贝，大父串立即释放；线上遇到 16 字符 TraceID、24 字符 ObjectId 或 36 字符 UUID 时，长度跨过 13 即生成 `SlicedString` 钉住整块父串。
- **反嵌套解包延续跨层保活**：在切片上再切片会自动解包到根部 `SeqString` 或 `ExternalString` 并累加 `offset`。因此 `sub.slice(0)`、`sub.trim()`（结果长度仍 $`\ge 13`$）或二次正则提取都无法切断与原始 50 MiB 父串的引用。
- **GC 未实现切片截断的取舍**：`string.h` 注释明确写着 `Currently missing features are: truncating sliced string to enable otherwise unneeded parent to be GC'ed`。父串没有反向切片指针，若 GC 盲目拷贝切片，挂载数千条重叠切片的父串会在内存临界点反而放大堆占用甚至 OOM；而在每条字符串头加反向槽又会拖累全堆。
- **`ThinString` 与 `ExternalString`**：`ThinString`（24 B / 16 B）专用于内化重定向——原串在 `StringTable` 命中既有规范串且无法原地换 `Map` 时，`String::MakeThin` 原地改写为 `ThinString`、写入 `actual_`、借 `NotifyObjectSizeChange` 用 `FreeSpace` 填平尾部并以 `kReleaseStore` 切换 `Map`，交由下次 GC 短路 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.cc)。`ExternalString`（缓存型 32 B / 20 B，非缓存型 24 B / 16 B）通过 `ExternalPointerMember` 直指堆外 C++ 字符缓冲，零拷贝桥接宿主文本，GC 销毁时回调 `DisposeResource`。

---

## 2. `Name` 哈希缓存、`rapidhash` 加盐防御与 `StringTable` 并发内化

### 2.1 `raw_hash_field` 32 位四态编码与数组索引快路径

字符串既作普通文本，又作 `JSObject` 属性键、`Map`/`Set` 键与 `StringTable` 驻留键。为避免每次查找都重算哈希，V8 在所有 `Name`（`String` 与 `Symbol` 的父类）对象头偏移 `kTaggedSize` 处固定预留了 32 位原子字段 `raw_hash_field_`（`deps/v8/src/objects/name.h`），实现「延迟计算、一次缓存、四态复用」 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/name.h)：

```cpp
// deps/v8/src/objects/name.h (Node.js v26.15.1 / V8 14.6.202.34)
enum class HashFieldType : uint32_t {
  kHash = 0b10,             // bit 2..31: 30 位 rapidhash（或超长串长度）
  kIntegerIndex = 0b00,     // bit 2..25: 24 位数组索引值（或加盐置换值）; bit 26..31: 6 位长度
  kForwardingIndex = 0b01,  // bit 2: IsInternalized; bit 3: IsExternal; bit 4..31: 28 位转发表下标
  kEmpty = 0b11             // 尚未计算，新分配字符串默认值
};
static constexpr int kHashNotComputedMask = 1;
static const int kMaxCachedArrayIndexLength = 7;
static constexpr int kArrayIndexValueBits = 24;
static const unsigned int kDoesNotContainIntegerOrForwardingIndexMask = 0b10;
```

![三十二位哈希字段兼顾常规哈希、数组索引与转发槽](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-04.svg)

观察最低两位 `HashFieldType` 的编码分工：

- **单比特可用性判定**：`kHash`（`0b10`）与 `kIntegerIndex`（`0b00`）的 bit 0 均为 0，高 30 位可直接当哈希用；`kEmpty`（`0b11`）与 `kForwardingIndex`（`0b01`）的 bit 0 均为 1（命中 `kHashNotComputedMask = 1`），调用方一条 `raw_hash_field & 1` 即可区分快慢路径。
- **数组索引缓存快路径**：对形如 `"0"`、`"42"`、`"9999999"` 的规范十进制下标字符串，只要长度不超过 `kMaxCachedArrayIndexLength = 7`（上限 $`10^7 - 1 = 9{,}999{,}999 < 2^{24} = 16{,}777{,}216`$），V8 把 24 位下标值与 6 位长度打包写入 `raw_hash_field` 并标记 `kIntegerIndex = 0b00`。后续访问 `arr[key]` 时，`ContainsCachedArrayIndex` 凭一次位掩码测试直接解出整数下标，免去逐字符十进制解析；混入 6 位长度也防止 `"0"` 的哈希为 0。
- **超长字符串退化为长度哈希**：`String::ComputeAndSetRawHash` 在算哈希前校验 `length > String::kMaxHashCalcLength`（16,383）；超限串直接调 `StringHasher::GetTrivialHash(length)` 以长度为 30 位哈希 [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/strings/string-hasher-inl.h)。任意两条超 16,383 字符且等长的字符串——无论内容差异多大——都会在 `StringTable`、`Map`、`Set` 与慢属性字典中发生 100% 哈希碰撞，故不宜将超长正文直接用作表键。

### 2.2 `rapidhash` 演进与 Node.js v26.15.1 的三轮可逆索引加盐

V8 14.6 已把默认字符串哈希迁至 `rapidhash`（`deps/v8/third_party/rapidhash-v8/rapidhash.h`，`wyhash` 继任算法），且 `GetRapidHash` 保证单双字节一致：若 `SeqTwoByteString` 全部码元不超过 `0xFF`（`IsOnly8Bit`，长度大于 16 走 SIMD 扫描），则经 `HashConvertingTo8Bit` 按 8 位流计算，使内容等价的单双字节串产出相同 30 位哈希。

浏览器与服务端面临的 HashDoS 威胁面差异，直接体现在构建宏默认值上：

- 上游 V8 的 `deps/v8/BUILD.gn` 默认 `v8_use_default_hasher_secret = true` 且 `v8_enable_seeded_array_index_hash = false`，偏向减少启动与解码开销。
- 经历 `CVE-2025-27209` 与 `CVE-2026-21717` 后，Node.js v26.15.1 在 `tools/v8_gypfiles/features.gypi` 中开启 `'v8_enable_seeded_array_index_hash%': 1` 且不定义 `V8_USE_DEFAULT_HASHER_SECRET` [[22]](https://github.com/nodejs/node/blob/v26.15.1/tools/v8_gypfiles/features.gypi)。Isolate 初始化时，`HashSeed::InitializeRoots` 生成 64 位随机种子，调用 `rapidhash_make_secret` 派生三组 64 位秘密参数，再由 `DeriveSecretsForArrayIndexHash` 截取三个奇数乘子 `m1`/`m2`/`m3` 并用牛顿迭代算出模 $`2^{24}`$ 逆元 `m1_inv`/`m2_inv`/`m3_inv` [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/numbers/hash-seed.cc)。
- 写入数组索引缓存时，`SeedArrayIndexValue` 对 24 位下标做三轮「右移 12 位异或 + 乘以秘密奇数」双射置换；读取时 `UnseedArrayIndexValue` 逆序乘以逆元无损还原，兼得 `arr["12345"]` 快路径与 `JSON.parse()` 防数字键 HashDoS。

### 2.3 `StringTable` 并发无锁驻留与 `StringForwardingTable` 共享堆机制

JavaScript 标识符、属性名与短常量串都会内化（Internalize）进每 Isolate（或共享堆）唯一的 `StringTable`：等价内化串指向同一地址，属性查找退化为指针比较。

现代 V8 将 `StringTable` 迁至 C++ 堆外 `OffHeapStringHashSet`（`kEntrySize = 1`，最小容量 `kMinCapacity = 2048`，二次探测开放定址，空槽 `Smi(0)`、墓碑 `Smi(1)`） [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-table.cc) [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/off-heap-hash-table-inl.h)：

- **容量守卫**：`HasSufficientCapacityToAdd` 要求写入后留出至少 50% 空位（`nof + nof / 2 <= capacity`）且墓碑不超剩余空位一半，否则 `ComputeCapacity` 按 `n + (n >> 1)` 向上取 2 次幂扩容。按 `calc/04.py` 复算，100,000 条内化串对应容量 262,144（$`2^{18}`$），堆外槽数组占 2.00 MiB（压缩指针 1.00 MiB）；1,000,000 条对应容量 2,097,152（$`2^{21}`$），占 16.00 MiB。
- **缩容条件**：GC 清理弱引用后，下次写入调 `ComputeCapacityWithShrink` 若发现填充率跌破 25%（`at_least_space_for <= capacity / kMaxEmptyFactor`，`kMaxEmptyFactor = 4`）则缩容，下限 2048。

为支持后台解析、优化编译与 `--shared-string-table` 多 Worker 并发查表，`StringTable::LookupKey` 实现无锁读 + 锁外预分配 + 双检写协议：

```cpp
// deps/v8/src/objects/string-table.cc (核心协议摘要)
Data* const current_data = data_.load(std::memory_order_acquire);
InternalIndex entry = current_data->table().FindEntry(isolate, key, key->hash());
if (entry.is_found()) {
  return DirectHandle<String>(Cast<String>(current_data->table().GetKey(isolate, entry)), isolate);
}
// 未命中：锁外预分配新内化串（避免持锁触发 GC 死锁）
key->PrepareForInsertion(isolate);
{
  base::MutexGuard table_write_guard(&write_mutex_);
  Data* data = EnsureCapacity(isolate, 1);  // 扩容时旧表挂在 new_data->previous_data_
  DisallowGarbageCollection no_gc;
  entry = data->table().FindEntryOrInsertionEntry(isolate, key, key->hash());
  // 二次查重：若空或墓碑则 Release_Store 写入，否则返回抢先插入的既有串
}
```

![并发内化靠无锁快查、互斥写入与转发表解耦停顿](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-05.svg)

无锁读成立的不变量是「非 GC 安全点下只增不删」：读者撞上并发扩容读到旧表，最坏仅漏掉刚写入的新串（假阴性）并落入加锁复查，绝不命中已删脏串（假阳性）；而 `Data::Resize` 将旧表交给 `new_data->previous_data_` 保留至下一次 GC 安全点调用 `DropOldData()` 才释放，杜绝悬空指针。

启用 `--shared-string-table` 在 Shared Heap 上跨 Isolate 共享字符串时，并发线程无法在运行期直接调用 `MakeThin` 改写正被别线程读取的共享字符串内存。此时 `SetInternalizedReference` 将转发映射追加写入无锁分块数组 `StringForwardingTable`（首块 `kInitialBlockSize = 16`，按块翻倍扩容并留存旧块向量），仅用 `kReleaseStore` 将 28 位下标与 `HashFieldType::kForwardingIndex`（`0b01`）写入原串 `raw_hash_field`，把真正的 `ThinString` 内存转换推迟到全局 STW Full GC 集中执行 [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-forwarding-table.h)。

---

## 3. `Map` 与 `Set` 的 `OrderedHashTable`：插入序迭代、空洞缩容与 $`2^{24}`$ 硬上限

### 3.1 同时满足 $`O(1)`$ 查找与确定性插入序的存储难题

ES2015 为 `Map` 与 `Set` 规定了严苛的语义组合：查找、插入、删除需要均摊 $`O(1)`$，同时 `for..of`、`keys()`、`values()` 与 `forEach()` 严格遵循首次插入顺序；迭代中途删除未访问键后不再吐出该键，删除后重插则排至末尾；中途触发扩缩容时，既有活跃迭代器不能跳项、重项或崩溃。

若采用哈希表加双向链表（如 Java `LinkedHashMap`），每条节点既多出两条指针槽又分散在堆各处，迭代退化为随机访存。V8 采纳了 Jason Orendorff 在 MozillaWiki 整理的「确定性哈希表（Deterministic Hash Table，最早归功于 Tyler Close）」方案，在单块连续 `FixedArray` 内紧凑完成全部布局 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/ordered-hash-table.h) [[24]](https://wiki.mozilla.org/User:Jorend/Deterministic_hash_tables)。

### 3.2 `OrderedHashMap` 与 `OrderedHashSet` 的内存剖面

`JSMap` 与 `JSSet` 都是薄 `JSCollection` 壳，仅持有一条 `table` 字段指向继承自 `FixedArray` 的 `OrderedHashMap` 或 `OrderedHashSet`，在单块 `FixedArray` 内划分三段：

```text
OrderedHashTable<Derived, entrysize> 布局（继承 FixedArray, kPrefixSize = 0, kLoadFactor = 2）

[FixedArray 头]  map (kTaggedSize) | length (kTaggedSize)
[0]              NumberOfElements        (Smi, 在役活跃条目数 nof; 废弃态改存 NextTable 指针)
[1]              NumberOfDeletedElements (Smi, 已删空洞数 nod; clear 后写 kClearedTableSentinel = -1)
[2]              NumberOfBuckets         (Smi, 桶数量 B = capacity / 2, 为 2 的幂)
[3 .. 3+B-1]     HashTable 桶头数组      (B 个 Smi: 指向该桶最新条目的 DataTable 下标，空桶为 -1)
[3+B .. end]     DataTable 顺序数据槽    (capacity 个条目，按插入先后顺序追加)
                   - OrderedHashMap (entrysize=2, kEntrySize=3): [key, value, chain_next_entry]
                   - OrderedHashSet (entrysize=1, kEntrySize=2): [key,        chain_next_entry]
```

![有序哈希表靠桶数组加紧凑数据槽保住插入序](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-06.svg)

这套「桶头数组 + 顺序数据槽」设计兼顾两条路径：

- **查找与插入（$`O(1)`$）**：按 `bucket = hash & (num_buckets - 1)` 读 `HashTable[bucket]`，沿槽尾 `kChainOffset` 链比对键；因 `kLoadFactor = 2`，满载平均链长仅 2 [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/ordered-hash-table.cc)。新条目追加至 `DataTable` 尾槽 `new_entry = nof + nod` 并头插桶链，天然保持插入序。
- **顺序迭代与小表变体**：`for..of` 从 `entry = 0` 线性扫至 `UsedCapacity() = nof + nod`，遇空洞跳过，对 CPU 预取极度友好。内部有序字典另配 `SmallOrderedHashTable`（单字节 `uint8_t` 索引、`kNotFound = 0xFF`、`kMaxCapacity = 254`）；用户侧 `JSMap`/`JSSet` 从只读空表起步，首次写入分配 `kInitialCapacity = 4`（2 桶）。

### 3.3 `SameValueZero`、`-0` 归一化与 `hash_table_hole_value`

`Map`/`Set` 键等价采用 `SameValueZero`：`NaN` 等于 `NaN`，`-0` 等于 `+0` 且插入 `-0` 时存为 `+0`。CSA 热路径 `CollectionsBuiltinsAssembler::NormalizeNumberKey` 遇到值为 `0.0`（含 `-0.0`）的 `HeapNumber` 直接替换为 `SmiConstant(0)` [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-collections-gen.cc)；C++ 层 `Object::SameValueZero` 对数字判 `this_value == other_value || (std::isnan(this_value) && std::isnan(other_value))`，字符串走 `String::Equals`，`BigInt` 走 `BigInt::EqualToBigInt`，堆对象比指针 [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/objects.cc)。

删除不能前移槽位（否则桶下标与迭代器全失效），只能逻辑删除：`MapPrototypeDelete` 与 `OrderedHashTable::Delete` 将被删槽覆写为专用哨兵 `hash_table_hole_value()`（`HashTableHoleConstant()`，V8 14.6 独立 `Hole` 类型，不再与稀疏数组 `the_hole` 混用），保持 `kChainOffset` 链下标不变，将 `nof` 减 1、`nod` 加 1。

### 3.4 扩容、空洞压缩、缩容、`NextTable` 迭代器迁移与 $`2^{24}`$ 硬上限

持续增删驱动 `OrderedHashTable` 在四条路径间流转：

1. **同容量空洞压缩（Compact）**：写入触发 `EnsureCapacityForAdding` 且 `nof + nod == capacity` 时，若 `nod >= (capacity >> 1)`（空洞至少占半），以 `new_capacity = capacity` 分配等大新表搬迁存活项并清洞，滑动窗口式边插边删不会撑爆容量。
2. **翻倍扩容（Grow）**：若满槽时 `nod < (capacity >> 1)`，执行 `new_capacity = capacity << 1` 翻倍重哈希。
3. **半容量缩容（Shrink）**：删除后满足 `2 * number_of_elements < number_of_buckets`（即 `nof < capacity / 4`，严格小于）时调 `Runtime::kMapShrink` → `OrderedHashTable::Shrink` 减半重哈希，$`1/4`$ 与 $`1/2`$ 间的滞回带抑制边界震荡。
4. **废弃表 `NextTable` 链与活跃迭代器迁移**：每次 `Rehash` 或 `clear()` 将旧表 `slot[0]` 覆写为新表指针 `NextTable`（`IsObsolete()` 即 `!IsSmi(get(0))`），并在原桶区 `slot[3..]` 记录被删空洞下标 `RemovedIndexAt`；`clear()` 在 `slot[1]` 写 `kClearedTableSentinel = -1`。活跃迭代器下次 `HasMore()` 时由 `OrderedHashTableIterator::Transition()` 沿链追至新表并扣除小于当前游标的空洞数（遇 `-1` 归零），零锁续跑。

![空洞阈值触发原地压缩、翻倍扩容或半容量缩容](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-07.svg)

单表条目硬上限由 `OrderedHashTable::MaxCapacity()` 与 `FixedArray::kMaxLength` 共同锁定 [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array.h)：

$$
\text{MaxCapacity} = \left\lfloor \frac{\text{FixedArray::kMaxLength} - \text{HashTableStartIndex}}{1 + k_{\text{EntrySize}} \cdot k_{\text{LoadFactor}}} \right\rfloor
$$

代入 Node.js v26.15.1 常规常量 `FixedArray::kMaxLength = 128 * 1024 * 1024 = 134,217,728`、`HashTableStartIndex = 3`、`kLoadFactor = 2`（见 `calc/04.py`）：

- **`OrderedHashMap`（`kEntrySize = 3`）**：分母为 $`7`$，`MaxCapacity() = 19,173,960`。因 `Allocate()` 要求 2 次幂容量，最大合法容量为 $`2^{24} = 16{,}777{,}216`$（58,720,259 槽，非压缩 64 位 448.00 MiB，压缩指针 224.00 MiB）。第 16,777,217 条请求 $`2^{25} > 19{,}173{,}960`$，`Runtime_MapGrow` 抛出 `RangeError: Map maximum size exceeded`。
- **`OrderedHashSet`（`kEntrySize = 2`）**：分母为 $`5`$，`MaxCapacity() = 26,843,545`，最大 2 次幂容量同样为 $`2^{24} = 16{,}777{,}216`$（41,943,043 槽，非压缩 320.00 MiB，压缩指针 160.00 MiB），第 16,777,217 条抛出 `RangeError: Set maximum size exceeded`。

该上限与 `--max-old-space-size` 无关：即使老生代配到 64 GiB，单张 `Map`/`Set` 仍在第 16,777,217 条崩溃。

---

## 4. `WeakMap` 与 `WeakSet` 的 `EphemeronHashTable`：对象身份哈希与十轮不动点退守

### 4.1 开放定址 `EphemeronHashTable` 与 21 位对象身份哈希藏身术

`WeakMap` 与 `WeakSet` 不可枚举也无需插入序，以开放定址 `EphemeronHashTable`（`kEntrySize = 2`）为后端 [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/hash-table.h)。其键只接受 `JSReceiver` 或非全局注册 `Symbol`（`JSWeakCollection::Set` 断言 `IsJSReceiver(*key) || IsSymbol(*key)`）——原始字符串与数字按值相等，没有独立 GC 生命周期。

V8 移动式 GC 会搬迁对象地址，不能拿地址作哈希；挂隐藏属性又会触发 `Map` 过渡污染 IC。自 V8 6.3 起，`Object::GetOrCreateHash` 生成的 21 位随机身份哈希直接藏进 `properties_or_hash`：无外溢属性数组时存为 `Smi`；已有 `PropertyArray` 时复用其 `length_and_hash` Smi 的高 21 位（低 10 位存长度，最大 1020 槽），零 `Map` 过渡 [[23]](https://v8.dev/blog/hash-code)。当大 `WeakMap` 容量超过 $`2^{21}`$ 桶时，`EphemeronHashTableShape` 启用 `kDoHashSpreading = true` 将 21 位哈希向高位扩散以抑制桶聚集。

### 4.2 Ephemeron 语义与 Mark-Compact 十轮不动点退守线性算法

`WeakMap` 属于 Ephemeron（蜉蝣表）：只有 `WeakMap` 本体与键 `k`（经由外部强引用链）同时可达时，值 `v` 才被标活；只要 `k` 仅剩 `WeakMap` 内部引用，GC 即清除 `(k, v)`，即便 `v` 反向强引用 `k` 也不泄漏。

在 Orinoco Mark-Compact 标记阶段，长度 $`K`$ 的级联弱键链 `wm.set(o_0, o_1)`、……、`wm.set(o_{K-1}, o_K)` 需逐轮追完传递闭包。朴素不动点循环最坏需 $`K(K+1)/2 = O(K^2)`$ 次检查（$`K = 10{,}000`$ 时达 50,005,000 次，见 `calc/04.py`）。V8 14.6 在 `mark-compact.cc` 中采用「十轮不动点 + 线性反查兜底」两阶段收敛 [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)：

```cpp
// deps/v8/src/heap/mark-compact.cc (Node.js v26.15.1 / V8 14.6.202.34)
bool MarkCompactCollector::MarkTransitiveClosureUntilFixpoint() {
  int iterations = 0;
  int max_iterations = v8_flags.ephemeron_fixpoint_iterations;  // 默认 10
  do {
    if (iterations >= max_iterations) {
      return false;  // 超过 10 轮未收敛，放弃不动点迭代，切换线性算法
    }
    PerformWrapperTracing();
    weak_objects_.current_ephemerons.Merge(weak_objects_.next_ephemerons);
    another_ephemeron_iteration_main_thread = ProcessEphemerons();
    ++iterations;
  } while (another_ephemeron_iteration_main_thread ||
           heap_->concurrent_marking()->another_ephemeron_iteration() ||
           !local_marking_worklists_->IsEmpty() || ...);
  return true;
}
```

![弱集合从不动点迭代十轮退守线性键值反查表](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-08.svg)

常规业务很少形成超 10 层弱键链，绝大多数 GC 在 1–3 轮并行 `ProcessEphemerons()` 内零额外内存收工；一旦超限，`MarkTransitiveClosureLinear()` 将剩余未决 `(key, value)` 写入临时哈希表 `key_to_values_`，在排空标记工作表时以 `kProcessRememberedEphemerons` 模式每标活一个对象即 $`O(1)`$ 反查并触发对应 `value` 入队，把最坏复杂度压回 $`O(K)`$。标记收尾后死亡条目置洞回收；`JSWeakCollection::Set` 扩容换表后立即 `FillEntriesWithHoles` 清空旧表，防止并发标记误读。

---

## 5. 典型故障与公开事故：零拷贝切片泄漏、哈希洪水与单表硬上限崩溃

### 5.1 【公开事故】Apify Crawlee（`CheerioCrawler`）与 Node.js `#31891`：`SlicedString` 十三字符门槛永久钉住整页 HTML 致 OOM

2026 年 7 月，Apify Crawlee Issue `#3809`（Node.js v26.4.0、`crawlee@3.17.0`）披露了一起生产 `SlicedString` 泄漏 [[25]](https://github.com/apify/crawlee/issues/3809)。用户在 `CheerioCrawler` 中每页提取约 40 字节的 `title` 与 `imgUrl` 收入内存数组；`htmlparser2` 对原始 HTML 做零拷贝切片，两字段均不短于 `SlicedString::kMinLength = 13`。抓取约 2,500 个分类页（单页 2.3–4 MB）时进程反复 OOM，堆快照显示约 1 GB 老生代全是完整 `<!DOCTYPE html>...` 原文，仅由结果中的 15,266 条 `SlicedString`（`title` 7,176 条、`imgUrl` 8,090 条）保活，峰值突破 2.4 GB。改用 `Buffer.from(value, 'utf8').toString('utf8')` 脱钩（或流式落盘 `Dataset`）后，堆占用稳在 150–390 MB。

该故障与 2020 年 Node.js Issue `#31891` 一脉相承 [[26]](https://github.com/nodejs/node/issues/31891)：循环构造 10 MiB 随机串并仅留 `text.substr(0, 12)` 时 100 轮内存平稳；仅将长度增至 13（`text.substr(0, 13)`），`SlicedString` 即永久滞留每块 10 MiB 父串直至 OOM。任何从大报文长期留存长度 $`\ge 13`$ 子串的代码都需在入库前显式脱钩。

### 5.2 【公开事故】Node.js 安全公告 `CVE-2025-27209` 与 `CVE-2026-21717`：`rapidhash` 硬编码秘密与整数索引快路径两次触发 `StringTable` HashDoS

2025 年 7 月与 2026 年 3 月，Node.js 官方安全公告连续披露两起针对 V8 字符串哈希与 `StringTable` 的 HashDoS 漏洞 [[27]](https://nodejs.org/en/blog/vulnerability/july-2025-security-releases) [[28]](https://nodejs.org/en/blog/vulnerability/march-2026-security-releases)：

- **2025 年 7 月 15 日 `CVE-2025-27209`（高危）**：Node.js v24.0.0 切换至 `rapidhash` 时沿用硬编码秘密常量且未随 Isolate 随机加盐，攻击者可离线构造海量碰撞键将属性表与 `Map`/`Set` 打成 $`O(N^2)`$，单包打满事件循环 CPU；Node.js 按服务端威胁模型定级高危并紧急补丁。
- **2026 年 3 月 24 日 `CVE-2026-21717`（中危）**：即使常规 `rapidhash` 已加盐，长度不超过 7 位的纯数字字符串快路径 `HashFieldType::kIntegerIndex`（`0b00`）仍直接写原值；攻击者向 `JSON.parse()` 接口投喂特制数字键即可在 `StringTable` 制造可预测同桶冲突（波及 Node.js 20/22/24/25）。该漏洞直接促使 Node.js v26.15.1 在 `features.gypi` 默认开启 `V8_ENABLE_SEEDED_ARRAY_INDEX_HASH`，以三轮可逆置换消除数字键可预测性。

### 5.3 【公开事故】Microsoft TypeScript（`#55630` / `#55851`）：类型关系缓存突破单 `Map` $`2^{24}`$ 硬上限抛出 `RangeError` 崩溃

2023 年 9 月，TypeScript Issue `#55630` 报告不到 15 行的 TSX 文件同时引入 `antd` 与 `@fortawesome/react-fontawesome` 即触发 `tsc` 崩溃：`RangeError: Map maximum size exceeded at Map.set (recursiveTypeRelatedTo)`（Node.js 16 早期模板缺失参数时报错 `RangeError: Value undefined out of range...`），调大 `--max-old-space-size` 亦无效 [[29]](https://github.com/microsoft/TypeScript/issues/55630)。

Anders Hejlsberg 在修复 PR `#55851` 中确认根因：`react-fontawesome` 超 30,000 成员的 `IconName` 联合类型与 `ReactNode` 交叉展开引发组合爆炸，单张关系缓存 `Map` 撞上 V8 `OrderedHashMap` 受 `FixedArray::kMaxLength` 锁死的 $`2^{24} = 16{,}777{,}216`$ 上限 [[30]](https://github.com/microsoft/TypeScript/pull/55851)。修复方案在单次关系计算新增项超过缓存容量 $`1/8`$ 时提前报复杂度错误中止，避免裸抛 `RangeError`；服务端用单张 `Map`/`Set` 装千万级键面临同样硬上限。

### 5.4 【示意】五十 MiB JSON 留存、单字符双字节翻倍与百万 `Map` 增删的堆占用量化算例

以下为按机制构造的示意场景，数字为算例，全部字节数均按 Node.js v26.15.1（默认 64 位非压缩指针 $`k_{\text{tagged}} = 8\text{ B}`$）源码公式由 `calc/04.py` 复算输出。

设某日志聚合进程老生代上限为 4 GiB（`--max-old-space-size=4096`），持续消费单条 50 MiB（52,428,800 个纯 ASCII 字符，`SeqOneByteString` 占 52,428,816 B）的批量 JSON 报文，并维护一张 1,000,000 条目的活跃会话 `Map`：

- **场景 A（子串长度 12 字符 vs 16 字符的留存悬崖）**：每消费一包 50 MiB JSON，用 `.slice()` 提取批次 ID 放进审计队列，共处理 100 包。若批次 ID 长 12 字符（小于 `SlicedString::kMinLength = 13`），V8 走 `NewCopiedSubstring` 分配 32 B 独立 `SeqOneByteString`，100 条总计仅占 3,200 B（3.12 KiB），5,000 MiB 父 JSON 全被回收；若批次 ID 升级为 16 字符 TraceID（$`\ge 13`$），每条变成 32 B 的 `SlicedString` 钉住 52,428,816 B 父串，单条实际保留 52,428,848 B（相比独立拷贝 32 B 放大 1,638,401.5 倍，堆浪费率 99.99994%）。队列攒到第 82 条，总保留达 4,299,165,536 B（4.004 GiB），击穿 4 GiB 老生代 OOM；攒满 100 条则达 4.883 GiB。
- **场景 B（单字符非 Latin-1 触发整串翻倍）**：缓存 10,000 条 100,000 字符的纯 ASCII 模板文本，原占 953.83 MiB（单条 100,016 B = 97.67 KiB）；末尾拼入 1 个中文备注字或 1 个 Emoji 代理对并扁平化后，单条 `SeqTwoByteString` 涨至 200,024 B（195.34 KiB，精确 2.00 倍），总堆占用跃升至 1,907.58 MiB，凭空多吞近 1 GiB 老生代。
- **场景 C（百万条目 `OrderedHashMap` 增删与硬上限阶跃）**：1,000,000 条会话写入单张 `Map`，容量取 $`2^{20} = 1{,}048{,}576`$（524,288 桶），后端 `FixedArray` 占 3,670,019 槽、29,360,168 B（28.00 MiB，均摊 29.36 B/条，不含键值对象；压缩指针下 14.00 MiB）。删去 786,431 条使 `nof = 262,145`（仍 $`\ge 262{,}144 = \text{cap}/4`$），表仍保持 28.00 MiB；再删 2 条跌至 `nof = 262,143 < 262,144` 即触发 `Shrink` 减半至 14.00 MiB。若满槽 1,048,576 时累计 `nod >= 524,288` 个空洞，再插 1 条会同容量 28.00 MiB 重哈希清洞而不翻倍至 56.00 MiB；但若在线条目跨过 16,777,216（此时单表后端 `FixedArray` 已占 448.00 MiB），第 16,777,217 条即直接以 `RangeError: Map maximum size exceeded` 崩溃。

![十三字符切片与单表扩容把百万负载推向 OOM 与崩溃](assets/04-strings-cons-sliced-map-set-ordered-hash/fig-09.svg)

---

## 6. 生产排障与代码治理 Runbook（12 条可核验清单）

- [ ] **在 Heap Snapshot 中按 `(sliced string)` 专查隐蔽父串保活**：打开 Chrome DevTools Memory 面板，按 Constructor 筛选 `(sliced string)` 并按 Retained Size 倒序排列，展开顶部条目的 `parent` 指针与 Retainers 树，核查是否存在几十字节短字段钉住数 MiB HTML/JSON/日志全文的现象。
- [ ] **对大报文抽取且需跨请求留存的子串执行显式脱钩拷贝**：凡是从超过 4 KiB 的网络响应、文件全文或日志块中通过 `slice`/`substring`/`split`/`RegExp` 截取且长度可能达到 13 字符并存入全局缓存、数组或 `Map` 的字符串，在入库前统一用 `Buffer.from(s, 'utf8').toString('utf8')` 切断 `parent` 引用，不依赖易随 V8 版本失效的 `(' ' + s).slice(1)` 偏方。
- [ ] **排查 `(concatenated string)` 堆积与首次扁平化长尾延迟**：在 Heap Snapshot 中检查 `(concatenated string)` 数量与深度；对超大文本流式拼接优先写入 `Buffer[]` 数组并在出口一次性 `Buffer.concat()`，避免在请求响应出口首次触发数十 MiB `ConsString` 的 `SlowFlatten` 分配尖峰。
- [ ] **隔离纯 ASCII 协议缓冲与含中文/Emoji 的展示文本**：审查高频拼接的日志行、指标标签、缓存键与序列化模板，避免把零星非 Latin-1 字符混入十万级长度的纯 ASCII 字符串导致整串从 `SeqOneByteString` 升格为 `SeqTwoByteString`（堆占用翻倍 2.00 倍）。
- [ ] **避免将超过 16,383 字符的超长字符串用作 `Map`/`Set` 键或对象属性键**：因 `String::kMaxHashCalcLength = 16383` 之上全部退化为长度哈希 `GetTrivialHash`，相同长度的超长串会发生 100% 哈希碰撞；对大文本去重或索引先用 `crypto.createHash('sha256')` 摘要成 64 字符十六进制串再入表。
- [ ] **检查 Node.js 运行时版本以确认 `CVE-2025-27209` 与 `CVE-2026-21717` 修复到位**：执行 `node -v` 核验线上版本已升至包含 `rapidhash` 随机秘密与 `V8_ENABLE_SEEDED_ARRAY_INDEX_HASH` 保护的安全补丁版（如 Node.js v26.15.1 LTS 或维护线最新安全发布），并对外部不可信 `JSON.parse()` 入口加设键数与报文体积上限。
- [ ] **审视高基数动态字符串是否意外涌入 `StringTable`**：避免将不可控外部随机 UUID、时间戳拼接串动态写入普通对象属性 `obj[dynamicKey] = val`（会强制内化进 `StringTable` 并推高堆外槽数组与 GC 弱表清理耗时）；高基数动态键值表统一改用 `new Map()`，让字符串停留在普通堆串形态而免于内化。
- [ ] **为可能突破千万级条目的 `Map`/`Set` 实施显式分片或外置存储**：盘点所有进程内全量索引、去重集与内存缓存，一旦峰值条目逼近 $`2^{24} = 16{,}777{,}216`$ 硬上限，按哈希前缀拆分为 $`M`$ 张分片 `Map`（如 16 片可承载 $`2.68 \times 10^8`$ 条）或下沉至堆外/外部存储，并在 8,000,000 条处设 `size` 预警。
- [ ] **核查循环增删 `Map`/`Set` 的空洞滞留与缩容阈值**：对于峰值曾达数百万条目、日常回落到三成左右的常驻 `Map`，因活跃数未跌破 `capacity / 4`（例如 1,048,576 容量在 262,144 条以上不会缩容），后端 `FixedArray` 会长期保持峰值体积；若需立刻归还内存，可在低峰期 `clear()` 或重建新 `Map` 迁移存活项。
- [ ] **排查迭代中途高频 `set`/`delete` 导致的废弃 `OrderedHashTable` 链滞留**：避免在长期挂起（如 `async` 生成器 `yield` 暂停跨多个事件循环）的 `Map`/`Set` 迭代器存活期间对集合执行成百上千次扩容或 `clear()`，否则迭代器持有的旧 `table` 指针会顺着 `NextTable` 链把历代废弃表全部保活直至迭代器推进或释放。
- [ ] **用 `--trace-gc-verbose` 监控 `WeakMap`/`WeakSet` Ephemeron 标记耗时**：若老生代 Mark-Compact 暂停中的弱闭包阶段（`MC_MARK_WEAK_CLOSURE_EPHEMERON_MARKING` / `LINEAR`）占比异常偏高，审查是否存在 `wm.set(a, b)` 与 `wm.set(b, c)` 构成的超 10 跳级联 `WeakMap` 链，将其拍平为单层对象关联。
- [ ] **用 `v8.getHeapStatistics()` 与三快照差分建立字符串/集合泄漏回归门禁**：在压测环境以固定请求量前后采集 3 份 Heap Snapshot（基线、预热后、压测后），对比第 2 份与第 3 份中 `(sliced string)`、`OrderedHashMap`、`EphemeronHashTable` 与 `string` 总数的净增量，拦截非零线性增长。

---

## 延伸阅读

- **本卷上下游**：前文 [JS-01｜Tagged Pointer、Smi 编码、HeapNumber 与 4 GiB 指针压缩](./01-tagged-pointers-smi-pointer-compression.md) 拆解了 `kTaggedSize` 与 `Smi` 底座；[JS-02｜Hidden Class（Map）、DescriptorArray、过渡树与快慢属性退化](./02-hidden-classes-maps-descriptor-arrays.md) 与 [JS-03｜Elements Kinds 格退化、稀疏数组、TypedArray 与 ArrayBuffer 堆外内存](./03-elements-kinds-arrays-typedarrays.md) 分别剖析了对象命名属性与数组元素的存储格；下一篇 [JS-05｜扫描器、懒解析（PreParser）、词法作用域与 Context 闭包逃逸](./05-scanner-parser-preparser-scopes-closures.md) 将沿着源码词法扫描如何向 `StringTable` 批量内化标识符展开；后续 [JS-13｜老生代 Orinoco：并发三色标记、写屏障、增量整理与老生代 OOM 边界](./13-major-gc-orinoco-concurrent-marking-compaction.md) 与 [JS-22｜V8 Heap Snapshot、Sampling Profiler、Diagnostics Channel 与 eBPF/perf 生产排障](./22-heap-snapshots-cpu-profiler-ebpf-diagnostics.md) 将深入 GC 短路、Ephemeron 标记与堆快照保留树排障。
- **兄弟书横向对照**：其他运行时对字符串切片、紧凑编码与有序哈希表的工程取舍，可横向对照 [《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)（PEP 393 紧凑 Unicode 串与插入序紧凑 `dict`）、[《Java 源码长卷》](https://zyaochen.github.io/java-source-scroll/)（JDK 9 Compact Strings 与 JDK 7u6 取消 `String.substring` 共享数组的历史决策）、[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)（`string` 切片共享底层数组与 `SwissTable` 演进）以及 [《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)（UTF-8 切片借用生命周期静态防泄漏与 `hashbrown`）。

---

## 参考文献

[1] Node.js / V8 Team. deps/v8/src/objects/instance-type.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/instance-type.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/instance-type.h)

[2] Node.js / V8 Team. deps/v8/src/objects/string.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.tq)

[3] Node.js / V8 Team. deps/v8/src/objects/string.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.h)

[4] Node.js / V8 Team. deps/v8/src/objects/string-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-inl.h)

[5] Node.js / V8 Team. deps/v8/src/objects/string.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string.cc)

[6] Node.js / V8 Team. deps/v8/include/v8-primitive.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-primitive.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-primitive.h)

[7] Node.js / V8 Team. deps/v8/src/heap/factory-base.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/factory-base.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/factory-base.cc)

[8] Node.js / V8 Team. deps/v8/src/heap/factory.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/factory.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/factory.cc)

[9] Node.js / V8 Team. deps/v8/src/objects/name.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/name.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/name.h)

[10] Node.js / V8 Team. deps/v8/src/strings/string-hasher-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/strings/string-hasher-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/strings/string-hasher-inl.h)

[11] Node.js / V8 Team. deps/v8/src/numbers/hash-seed.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/numbers/hash-seed.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/numbers/hash-seed.cc)

[12] Node.js / V8 Team. deps/v8/src/objects/string-table.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-table.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-table.cc)

[13] Node.js / V8 Team. deps/v8/src/objects/off-heap-hash-table-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/off-heap-hash-table-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/off-heap-hash-table-inl.h)

[14] Node.js / V8 Team. deps/v8/src/objects/string-forwarding-table.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-forwarding-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/string-forwarding-table.h)

[15] Node.js / V8 Team. deps/v8/src/objects/ordered-hash-table.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/ordered-hash-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/ordered-hash-table.h)

[16] Node.js / V8 Team. deps/v8/src/objects/ordered-hash-table.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/ordered-hash-table.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/ordered-hash-table.cc)

[17] Node.js / V8 Team. deps/v8/src/objects/fixed-array.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array.h)

[18] Node.js / V8 Team. deps/v8/src/builtins/builtins-collections-gen.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-collections-gen.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-collections-gen.cc)

[19] Node.js / V8 Team. deps/v8/src/objects/objects.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/objects.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/objects.cc)

[20] Node.js / V8 Team. deps/v8/src/objects/hash-table.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/hash-table.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/hash-table.h)

[21] Node.js / V8 Team. deps/v8/src/heap/mark-compact.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)

[22] Node.js Project. tools/v8_gypfiles/features.gypi (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/tools/v8_gypfiles/features.gypi](https://github.com/nodejs/node/blob/v26.15.1/tools/v8_gypfiles/features.gypi)

[23] Sathya Gunasekaran (V8 Team). Optimizing hash tables: hiding the hash code (2018) [https://v8.dev/blog/hash-code](https://v8.dev/blog/hash-code)

[24] Jason Orendorff (MozillaWiki, citing Tyler Close). Deterministic hash tables (2013) [https://wiki.mozilla.org/User:Jorend/Deterministic_hash_tables](https://wiki.mozilla.org/User:Jorend/Deterministic_hash_tables)

[25] Apify Crawlee Project. Issue #3809: CheerioCrawler: extracted strings pin the entire page HTML in memory (V8 sliced strings) (2026) [https://github.com/apify/crawlee/issues/3809](https://github.com/apify/crawlee/issues/3809)

[26] Node.js Project. Issue #31891: heap out of memory because strings are kept in memory when 13 chars substrings are referenced (2020) [https://github.com/nodejs/node/issues/31891](https://github.com/nodejs/node/issues/31891)

[27] Node.js Project. Tuesday, July 15, 2025 Security Releases — CVE-2025-27209 (2025) [https://nodejs.org/en/blog/vulnerability/july-2025-security-releases](https://nodejs.org/en/blog/vulnerability/july-2025-security-releases)

[28] Node.js Project. Tuesday, March 24, 2026 Security Releases — CVE-2026-21717 (2026) [https://nodejs.org/en/blog/vulnerability/march-2026-security-releases](https://nodejs.org/en/blog/vulnerability/march-2026-security-releases)

[29] Microsoft TypeScript Project. Issue #55630: Compiler crash with RangeError: Map maximum size exceeded (2023) [https://github.com/microsoft/TypeScript/issues/55630](https://github.com/microsoft/TypeScript/issues/55630)

[30] Anders Hejlsberg (Microsoft TypeScript). Pull Request #55851: Error on excessive relation complexity (2023) [https://github.com/microsoft/TypeScript/pull/55851](https://github.com/microsoft/TypeScript/pull/55851)

上一篇：[JS-03｜值表示、对象模型与内存布局｜Elements Kinds 格退化、稀疏数组、TypedArray 与 ArrayBuffer 堆外内存](./03-elements-kinds-arrays-typedarrays.md) · [目录](./README.md) · 下一篇：[JS-05｜解析、Ignition 字节码与内联缓存｜扫描器、懒解析（PreParser）、词法作用域与 Context 闭包逃逸](./05-scanner-parser-preparser-scopes-closures.md)
