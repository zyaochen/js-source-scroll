# JS-01｜值表示、对象模型与内存布局｜Tagged Pointer、Smi 编码、HeapNumber 与 4 GiB 指针压缩

> JavaScript 变量在运行期可以在整数、双精度浮点、布尔值、字符串与对象之间自由切换，但 CPU 寄存器与内存槽位本身不携带类型标签。V8 在 64 位平台上放弃了 SpiderMonkey 与 LuaJIT 采用的 NaN-Boxing，转而以低两位对齐标记构建 Tagged Pointer 体系，并在浏览器与边缘运行时中将 64 位堆内指针压成 32 位偏移加专用基址寄存器的 4 GiB 指针压缩笼。这一抉择直接决定了数值何时触发堆装箱、31 位与 32 位 Smi 的边界落差、约 40% 的堆内存压缩红利，以及官方 Node.js v26.15.1 默认关闭指针压缩的工程原因。

## 导读

排查 Node.js 或 Electron 线上内存膨胀与 OOM 时，工程师常会遇到三类反直觉现象：一个纯整数数组在数值跨过十亿出头（$`2^{30}-1`$）时内存突然阶跃且新生代 GC 频率抬升；Electron 或 VS Code 扩展进程里即便传入 `--max-old-space-size=8192`，堆上限仍卡死在 4 GiB 附近；同一份纯 JS 服务跑在标准 Node.js 与指针压缩构建中，堆内存可相差四成左右。这些现象的根源全部藏在 V8 最底层的值表示协议与内存布局里。

先给出四条核心结论：

- **Tagged Pointer 胜在可压缩与零地址假设**：V8 借用堆对象至少 4 B 对齐空出的低 2 位编码类型（0 为 Smi、01 为强引用堆对象、11 为弱引用、对象头 00 表 GC 转发指针），不要求用户态指针局限于低 47 位，又能把 64 位槽位腰斩为 32 位压缩偏移，而固定 64 位宽的 NaN-Boxing 无法缩至 4 B 槽宽[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)[[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/tagged.h)[[16]](https://v8.dev/blog/pointer-compression)。
- **Smi 位宽随指针压缩收缩，装箱成本成倍放大**：Node.js v26.15.1 默认非压缩 64 位构建采用 32 位有符号 Smi（$`[-2^{31},\, 2^{31}-1]`$），超界数值装箱为 16 B `HeapNumber`；启用指针压缩后，Smi 收缩为 31 位（$`[-2^{30},\, 2^{30}-1]`$），`HeapNumber` 缩为 12 B，但落在 $`[2^{30},\, 2^{31}-1]`$ 的十亿多个正整数从零分配内联退化为堆装箱[[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/smi.h)[[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/heap-number.h)。
- **4 GiB 压缩笼用四成堆内存换编译期红线**：真实网页约 70% 的 V8 堆是 Tagged 值，指针压缩靠 4 GiB 对齐笼与基址寄存器（x64 `r14`、arm64 `x28`）两指令解压，将 V8 堆平均压低 40%（最高 43%），并解锁 `StaticRoots` 编译期常量直判[[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/roots/static-roots-intl-wasm.h)[[17]](https://v8.dev/blog/v8-release-80)[[19]](https://v8.dev/blog/static-roots)。但 32 位字节偏移将单笼硬锁在 4,096 MiB，运行期参数无法突破[[24]](https://www.electronjs.org/blog/v8-memory-cage)。
- **Node.js v26.15.1 默认关闭压缩，多笼隔离补齐最后拼图**：本地源码 `common.gypi` 将 `v8_enable_pointer_compression`、`v8_enable_pointer_compression_shared_cage` 与 `v8_enable_sandbox` 全部置 0，保留服务端大于 4 GiB 单堆能力与旧插件 ABI 兼容；`src/api/environment.cc` 已合入 `v8::IsolateGroup`，让实验性压缩构建可为每个 Worker 分配独立 4 GiB 笼[[13]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)[[14]](https://github.com/nodejs/node/blob/v26.15.1/configure.py)[[15]](https://github.com/nodejs/node/blob/v26.15.1/src/api/environment.cc)[[28]](https://github.com/nodejs/node/pull/60254)。

![64 位值表示演进：从裸指针到多笼压缩隔离](assets/01-tagged-pointers-smi-pointer-compression/fig-01.svg)

全文源码基线锁定为 Node.js `v26.15.1` LTS（commit `941629326e`，内置 V8 14.6.202.34）。阅读路径如下：

| 章节 | 核心问题 | 关键源码与证据 |
|---|---|---|
| 第 1 章 | V8 为何选用低两位 Tagged Pointer 而非 NaN-Boxing？31 位与 32 位 Smi 如何编码？ | `v8-internal.h`、`tagged.h`、`smi.h`、`globals.h`、`Value.h`、`lj_obj.h` |
| 第 2 章 | `HeapNumber`、`-0.0`、NaN 规范化、`BigInt`、`Oddball` 与 `StaticRoots` 的内存布局如何？ | `heap-number.h`、`oddball.h`、`bigint.h`、`fixed-array-inl.h`、`static-roots-intl-wasm.h` |
| 第 3 章 | 4 GiB 压缩笼如何用 `r14`/`x28` 两指令解压？外部代码空间与多笼隔离如何协同？ | `ptr-compr.h`、`ptr-compr-inl.h`、`macro-assembler-x64.cc`、`heap.cc` |
| 第 4 章 | Node.js 为何默认关闭指针压缩而 Chrome/Electron/Workers 默认开启？如何做工程选型？ | `common.gypi`、`configure.py`、`environment.cc`、`node_options.cc` |
| 第 5 章 | 4 GiB 硬顶、共享笼挤兑与构建断层如何酿成事故？2,000 万条记录算例能省多少内存？ | Electron/VS Code、Cloudflare Workers、Node.js v22 构建故障与 `calc/01.py` |
| 第 6 章 | 面对堆内存陡增、隐性装箱或 4 GiB OOM，如何落地线上排障与调优？ | 12 条可执行 Runbook 检查项 |

---

## 1. 值表示的底层抉择：Tagged Pointer、Smi 编码与 NaN-Boxing 对照

### 1.1 动态类型语言的共同命题：在单一机器字内塞进值与类型

在 C 或 Rust 等静态类型语言里，类型在编译期即被擦除，内存槽只保存裸整数、浮点数或指针。ECMAScript 规范则要求同一个变量、对象属性槽或数组槽在运行期可以随时承载 IEEE 754 双精度浮点数（Number）、任意精度整数（BigInt）、布尔值、字符串、`null`、`undefined`、Symbol 或对象引用[[21]](https://tc39.es/ecma262/multipage/ecmascript-data-types-and-values.html)。

若引擎为每个值分配「类型标签 + 载荷」的双字结构体（如 16 B 判别联合体），栈帧、对象属性数组与指针数组的内存占用会翻倍，寄存器传参效率也会骤降。动态语言虚拟机由此分化出两条压缩路线：

1. **Tagged Pointer（低位标记指针）**：利用堆分配器按机器字（4 B 或 8 B）对齐的物理事实——合法堆地址最低 2 位恒为 0——将这 2 位冗余比特征用为类型标签。高频小整数（Smi）直接内联塞进机器字，其余数值与对象放在堆上由带标签指针指向。V8 与 OCaml 均采用此方案。
2. **NaN-Boxing（静默 NaN 尾数装箱）**：利用 IEEE 754 `binary64` 规则——当 11 位指数全为 1 且 52 位尾数非零时硬件均视其为 `NaN`——把除标准静默 NaN 之外的庞大位模式空间（约 $`2^{51}`$ 种编码）用来存放类型标签与 47 位指针或 32 位整数。SpiderMonkey、JavaScriptCore 与 LuaJIT 沿此路线演进[[22]](https://github.com/LuaJIT/LuaJIT/blob/v2.1/src/lj_obj.h)[[23]](https://searchfox.org/mozilla-central/source/js/public/Value.h)。

两种路线在 32 位时代各有所长，但 2014 年浏览器全面转向 64 位后，内存压力把二者的演进空间彻底拉开：Tagged Pointer 可以在 64 位机器上进一步演化出 4 B 指针压缩槽位，而绑定在 64 位 `double` 骨架上的 NaN-Boxing 难以把单个值槽压回 4 B。

### 1.2 低两位标记位协议：Smi、强引用、弱引用与 GC 转发指针

查阅 Node.js v26.15.1 内置的 `deps/v8/include/v8-internal.h`，V8 的全部标记协议凝结在十余行常量中[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)：

```cpp
// deps/v8/include/v8-internal.h (Node.js v26.15.1 / V8 14.6.202.34)
const int kHeapObjectTag = 1;
const int kWeakHeapObjectTag = 3;
const int kHeapObjectTagSize = 2;
const intptr_t kHeapObjectTagMask = (1 << kHeapObjectTagSize) - 1;

const int kForwardingTag = 0;        // 0b00 in map word = GC forwarding pointer
const int kForwardingTagSize = 2;

const int kSmiTag = 0;
const int kSmiTagSize = 1;
const intptr_t kSmiTagMask = (1 << kSmiTagSize) - 1;
```

这套协议由四条精密配合的位级约定组成：

- **最低位（bit 0）一刀区分 Smi 与堆指针**：最低位为 0（`value & 1 == 0`）即小整数 Smi，最低位为 1 即堆对象指针（`HeapObject`）。Smi 判定只需一条 `test reg, 1` 指令，且编码态 Smi 直接满足加法同态——两个已左移 1 位的 Smi 相加，最低位仍保持 0，连解码和重编码都能省去。
- **次低位（bit 1）区分强引用与弱引用**：在最低位为 1 的堆指针里，低两位 01（`kHeapObjectTag = 1`）表示强引用，11（`kWeakHeapObjectTag = 3`）表示弱引用。堆对象按至少 4 B 对齐，真实地址低两位必然是 00，加 1 或加 3 不会与高位发生进位冲突。
- **偏移减 1 零指令解引用**：`HeapObjectLayout::ptr()` 返回 `address() + kHeapObjectTag`。机器码通过强引用访问偏移为 `offset` 的字段（例如偏移 0 的 `map_` 或偏移 4/8 的 `HeapNumber::value_`）时，直接生成 `[reg + offset - 1]` 寻址指令，减 1 被折叠进 CPU 偏移立即数中，不消耗额外 ALU 周期。
- **GC 期间的 00 转发指针与清空弱引用哨兵**：每个 `HeapObject` 首字恒为指向 `Map` 的强引用（低两位为 01）。新生代 Scavenger 搬运或老生代整理把对象拷贝到新地址后，将旧对象首字原地覆写为新地址并保持低两位 00（`kForwardingTag = 0`），扫描器看首字低两位为 00 即可确认对象已迁走[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。对于已回收的弱引用，`deps/v8/src/common/globals.h` 定义了 `kClearedWeakHeapObjectLower32 = 3`[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)：由于任意合法堆页起始偏移 0 属于页头元数据，真实堆对象低 32 位永不可能等于 3，因此只比对低 32 位就能判定弱引用是否清空，且压缩模式下高 32 位保留原笼基址以便调试断言捕获跨笼写入。

![低两位标记区分 Smi、堆对象、弱引用与转发](assets/01-tagged-pointers-smi-pointer-compression/fig-02.svg)

`deps/v8/src/objects/tagged.h` 头部注释给出了三种构建形态下 `Tagged<T>` 的精确位图[[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/tagged.h)：

```text
32 位架构：
            |----- 32 bits -----|
Pointer:    |______address____w1|
Smi:        |____int31_value___0|

64 位架构 + 开启指针压缩（Chrome / Electron / Cloudflare Workers）：
            |----- 32 bits -----|----- 32 bits -----|
Pointer:    |________base_______|______offset_____w1|
Smi:        |......garbage......|____int31_value___0|

64 位架构 + 关闭指针压缩（Node.js v26.15.1 默认构建）：
            |----- 32 bits -----|----- 32 bits -----|
Pointer:    |________________address______________w1|
Smi:        |____int32_value____|00...............00|
```

压缩 64 位模式下 Smi 高 32 位标注的 `garbage` 是后续两指令无分支解压的关键伏笔：寄存器里解压态 Smi 的高 32 位可以是任意比特（包括被顺手加上的笼基址高 32 位），只要读取时截断低 32 位再算术右移 1 位即可还原精确整数。

### 1.3 31 位 Smi 与 32 位 Smi：`SmiTagging<4>` 和 `SmiTagging<8>` 的位宽落差

V8 在 `deps/v8/include/v8-internal.h` 中用模板特化 `SmiTagging<size_t>` 分别支撑 4 B 槽宽（32 位平台与 64 位指针压缩）和 8 B 槽宽（64 位非压缩，即 Node.js 默认构建）[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)：

```cpp
// deps/v8/include/v8-internal.h
template <>
struct SmiTagging<4> {
  enum { kSmiShiftSize = 0, kSmiValueSize = 31 };
  V8_INLINE static constexpr int SmiToInt(Address value) {
    return static_cast<int32_t>(static_cast<uint32_t>(value)) >> 1;
  }
};

template <>
struct SmiTagging<8> {
  enum { kSmiShiftSize = 31, kSmiValueSize = 32 };
  V8_INLINE static constexpr int SmiToInt(Address value) {
    return static_cast<int>(static_cast<intptr_t>(value) >> 32);
  }
};
```

对比两个特化，核心差异集中在三点（均由 `calc/01.py` 核实）：

1. **数值范围相差一倍**：压缩 64 位构建（定义 `V8_31BIT_SMIS_ON_64BIT_ARCH`）采用 `SmiTagging<4>`，`kSmiValueSize = 31`，Smi 覆盖 $`[-2^{30},\, 2^{30}-1] = [-1{,}073{,}741{,}824,\; 1{,}073{,}741{,}823]`$，共 2,147,483,648 个整数；非压缩 64 位构建采用 `SmiTagging<8>`，`kSmiValueSize = 32`，低 32 位填零、高 32 位存完整 `int32_t`，覆盖 $`[-2^{31},\, 2^{31}-1] = [-2{,}147{,}483{,}648,\; 2{,}147{,}483{,}647]`$，共 4,294,967,296 个整数。
2. **非压缩 64 位为何停在 32 位而非 63 位**：ECMAScript 位运算（`|`、`&`、`^`、`<<`、`>>`）与数组下标的高频语义锚定在 32 位整数上，且 IEEE 754 `binary64` 仅保证 53 位安全整数精度（$`2^{53}-1 = 9{,}007{,}199{,}254{,}740{,}991`$）。将 Smi 放在高 32 位、低 32 位清零，既完整覆盖 `int32_t`，又能直接借用 64 位硬件加法的溢出标志位 `OF` 一步判定结果是否越出 32 位 Smi。
3. **全零未初始化哨兵**：`deps/v8/src/objects/smi.h` 中 `Smi::uninitialized_deserialization_value()` 返回 `Tagged<Smi>(kNullAddress)`（全零）[[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/smi.h)。全零既是合法 Smi 0，被按外部嵌入指针解释时又是 `nullptr`，因此反序列化未填满的字段不会让 GC 或嵌入方误解引用野指针。

这个 31 位与 32 位之间的 10.73 亿正整数断层（$`[2^{30},\, 2^{31}-1]`$）在真实工程里非常常见：2026 年的 Unix 秒级时间戳已达 17.9 亿，许多数据库自增 ID、IPv4 整数与 32 位哈希同样落在该区间。它们在默认 Node.js 下全是零堆分配的 32 位 Smi，一旦同一代码跑进 Electron、Chrome 或指针压缩容器，这些值会全部越过 31 位红线转为堆装箱的 `HeapNumber`。

### 1.4 为什么 V8 放弃 NaN-Boxing：与 SpiderMonkey、LuaJIT 的四维取舍

既然 ECMAScript 规范把所有 `Number` 定义为 IEEE 754 双精度浮点，SpiderMonkey 和 LuaJIT 都通过 NaN-Boxing 实现了浮点零装箱，V8 坚持 Tagged Pointer 的底气何在？对照 SpiderMonkey `js/public/Value.h`[[23]](https://searchfox.org/mozilla-central/source/js/public/Value.h) 与 LuaJIT `src/lj_obj.h`[[22]](https://github.com/LuaJIT/LuaJIT/blob/v2.1/src/lj_obj.h)，四维取舍一目了然：

- **SpiderMonkey `JS_PUNBOX64`**：每个 `JS::Value` 固定 8 B。高 17 位（`JSVAL_TAG_SHIFT = 47`）存类型标签，高 17 位小于等于 `JSVAL_TAG_MAX_DOUBLE`（`0x1FFF0`）按原生 `double` 解释，超过该阈值的静默 NaN 区间按类型码编码，低 47 位存对象指针或 32 位整数[[23]](https://searchfox.org/mozilla-central/source/js/public/Value.h)。
- **LuaJIT `LJ_GC64`**：`union TValue` 同样固定 8 B，高 13 位全 1（`0xfff8...`）标识静默 NaN，紧跟 4 位按位取反的 `itype` 标签，低 47 位存 GC 对象指针、原语或 `LJ_DUALNUM` 模式下的 32 位整数[[22]](https://github.com/LuaJIT/LuaJIT/blob/v2.1/src/lj_obj.h)。

![低位标记指针与 NaN 装箱四维工程取舍](assets/01-tagged-pointers-smi-pointer-compression/fig-03.svg)

四项工程权衡决定了最终分化：

1. **槽宽与指针压缩能力（核心分水岭）**：NaN-Boxing 把值表示焊死在 64 位双精度格式上，槽宽固定 8 B。真实网页里约 70% 的 V8 堆由 Tagged 值占据[[16]](https://v8.dev/blog/pointer-compression)，V8 正是依靠 Tagged Pointer 将堆内槽位缩至 4 B（`Tagged_t = uint32_t`），才在 64 位硬件上省下约 40% V8 堆内存并使单条 64 B CPU 缓存行容纳的字段数翻倍。
2. **浮点装箱 vs JIT 拆箱**：NaN-Boxing 写浮点零分配；Tagged Pointer 在解释器与泛型属性槽中遇到非 Smi 数值确需分配 `HeapNumber`。但 Maglev 与 TurboFan/Turboshaft 在热循环、寄存器与 `PACKED_DOUBLE_ELEMENTS` 数组里直接操作拆箱后的裸 64 位 `double`，叠加 2025 年落地的 `ScriptContext` 可变 `HeapNumber` 槽优化[[20]](https://v8.dev/blog/mutable-heap-number)，已将热路径装箱税压至极低。
3. **指针解引用开销**：NaN-Boxing 解引用指针前需用掩码清掉高 17 位标签；Tagged Pointer 强引用直接通过寻址偏移减 1 去标签，非压缩模式零额外指令，压缩模式仅需两条低延迟指令完成零扩展与基址相加[[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/x64/macro-assembler-x64.cc)。
4. **虚拟地址空间演进兼容**：NaN-Boxing 依赖用户态有效虚拟地址落在低 47 位内，面对 Intel 5 级页表（LA57，57 位地址）或 ARM64 TBI/PAC 特性需依赖操作系统映射约束；Tagged Pointer 仅要求对象 4 B/8 B 对齐，对高位地址零假设，且天然契合 4 GiB 压缩笼与 V8 沙箱。

---

## 2. 原语堆对象解剖：HeapNumber、-0.0 与 NaN 规范化、BigInt 与 StaticRoots

凡无法装进内联 Smi 的 JavaScript 值，均以 `HeapObject` 形式分配在 V8 堆上。`deps/v8/src/objects/heap-object.h` 中的基类 `HeapObjectLayout` 仅含一个首字段 `TaggedMember<Map> map_`，满足 `sizeof(HeapObjectLayout) == kTaggedSize`（压缩下 4 B、非压缩下 8 B）。下面依次剖析四类核心原语堆对象。

### 2.1 HeapNumber 装箱代价、非对齐访问与可变槽演进

`deps/v8/src/objects/heap-number.h` 定义了 `HeapNumber` 的完整布局[[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/heap-number.h)：

```cpp
// deps/v8/src/objects/heap-number.h (Node.js v26.15.1 / V8 14.6.202.34)
V8_OBJECT class HeapNumber : public PrimitiveHeapObject {
 public:
  inline double value() const;
  inline void set_value(double value);
  inline uint64_t value_as_bits() const;
  static const int kValueOffset;
 private:
  UnalignedDoubleMember value_;
} V8_OBJECT_END;
constexpr int HeapNumber::kValueOffset = offsetof(HeapNumber, value_);
```

两处细节直接影响线上内存估算与底层实现：

- **精确体积与装箱放大倍数**：`HeapNumber` 仅含 `map_` 与 8 B `value_`，压缩 64 位下占 `4 + 8 = 12 B`，非压缩 64 位下占 `8 + 8 = 16 B`。计入外部持有该引用的 1 个指针槽位后，单次装箱在压缩模式下共占 16 B（相对 4 B 内联 Smi 放大 4.0 倍），非压缩模式下共占 24 B（相对 8 B 内联 Smi 放大 3.0 倍）。
- **非对齐访问护栏**：指针压缩模式下 `kObjectAlignment = kTaggedSize = 4 B`[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)，4 B `map_` 之后的 8 B `value_` 可能落在模 8 余 4 的地址上。因此字段类型显式采用 `UnalignedDoubleMember`，并经由 `deps/v8/src/common/ptr-compr.h` 中的 `ReadMaybeUnalignedValue` / `WriteMaybeUnalignedValue` 安全读写，规避未定义行为与严格对齐平台异常[[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr.h)。

常规语义下，暴露给 JS 的 `HeapNumber` 属于不可变对象——多个变量可能共享同一引用，原地修改会破坏数值按值传递语义。这在模块顶层或脚本上下文的浮点/大整数累加器里曾造成高频分配。2025 年 2 月，V8 在 `ScriptContext` 中落地可变 `HeapNumber` 与可变 `Int32` 槽跟踪机制[[20]](https://v8.dev/blog/mutable-heap-number)：只要脚本上下文独占该 `HeapNumber` 且不对外泄漏对象地址，写回时就地覆写 8 B `value_`，消除每次更新的新对象分配，仅此一项即让 JetStream2 的 `async-fs` 基准提速 2.5 倍[[20]](https://v8.dev/blog/mutable-heap-number)。

![原语堆对象剖面：压缩与非压缩的字节差](assets/01-tagged-pointers-smi-pointer-compression/fig-04.svg)

### 2.2 -0.0 为什么不能做 Smi，以及 kHoleNanInt64 逼出的 NaN 静默规范化

`FactoryBase::NewNumber(double value)` 把 C++ `double` 封装为 V8 `Number` 时，先调用 `DoubleToSmiInteger`（`deps/v8/src/numbers/conversions-inl.h`）检查能否内联成 Smi：

```cpp
// deps/v8/src/numbers/conversions-inl.h
bool IsSmiDouble(double value) {
  return value >= Smi::kMinValue && value <= Smi::kMaxValue &&
         !IsMinusZero(value) && value == FastI2D(FastD2I(value));
}
```

这里立着两道不容松动的语义与安全防线：

1. **显式排除 `-0.0`**：二进制补码整数里 0 只有唯一编码，无法区分 `+0` 与 `-0`；但 ECMAScript 要求 `Object.is(-0, +0)` 返回 `false`、`1 / -0` 返回 `-Infinity`[[21]](https://tc39.es/ecma262/multipage/ecmascript-data-types-and-values.html)。`IsSmiDouble` 因此用 `!IsMinusZero(value)` 把 `-0.0` 挡在 Smi 门外，改走 `HeapNumber`。为避免反复分配，V8 在堆初始化（`deps/v8/src/heap/setup-heap-internal.cc`）时已将 `minus_zero_value`、`nan_value`、`infinity_value`、`minus_infinity_value` 提前分配进只读空间 `RO_SPACE` 作为全局单例复用。
2. **静默 NaN 规范化防伪造 `kHoleNanInt64`**：IEEE 754 `binary64` 允许海量不同的 NaN 位模式，而 V8 在拆箱双精度数组 `FixedDoubleArray` 中借用了一个特定静默 NaN 位模式标识数组空洞（the hole）。`deps/v8/src/common/globals.h` 定义如下[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)：
   ```cpp
   // deps/v8/src/common/globals.h
   constexpr uint32_t kHoleNanUpper32 = 0xFFF7FFFF;
   constexpr uint32_t kHoleNanLower32 = 0xFFF7FFFF;
   constexpr uint64_t kHoleNanInt64 =
       (static_cast<uint64_t>(kHoleNanUpper32) << 32) | kHoleNanLower32;
   ```
   若用户通过 `DataView` 或 `Float64Array` 构造位模式恰好等于 `0xFFF7FFFF_FFF7FFFF` 的合法 NaN 并写入致密双精度数组（`PACKED_DOUBLE_ELEMENTS`），未清洗的 NaN 会直接冒充内部空洞哨兵 `the_hole`，击穿 JIT 编译器对无空洞数组的不变量假设甚至诱发越界访问漏洞。为此，`deps/v8/src/objects/fixed-array-inl.h` 在写入 `FixedDoubleArray` 时强制将所有 NaN 归一为标准静默 NaN（JIT 侧对应 `Float64SilenceNaN`）[[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h)：
   ```cpp
   // deps/v8/src/objects/fixed-array-inl.h
   void FixedDoubleArray::set(uint32_t index, double value) {
     if (std::isnan(value)) {
       value = std::numeric_limits<double>::quiet_NaN();
     }
     values()[index].set_value(value);
     DCHECK(!is_the_hole(index));
   }
   ```
   在启用 `V8_ENABLE_UNDEFINED_DOUBLE` 的配置下，V8 还额外使用 `kUndefinedNanInt64 = 0xFFF6FFFF_FFF6FFFF` 在拆箱数组里区分 `undefined` 与空洞，同样依靠这条规范化防线阻断位模式碰撞[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)[[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h)。

![数值装箱与 NaN 静默规范化状态流转](assets/01-tagged-pointers-smi-pointer-compression/fig-05.svg)

### 2.3 BigInt 变长数字布局与 BIGINT_NEEDS_PADDING 对齐开销

任意精度整数 `BigInt` 填补了 $`2^{53}-1`$ 以上的精确整数缺口[[21]](https://tc39.es/ecma262/multipage/ecmascript-data-types-and-values.html)。V8 对 `BigInt` 不设内联 Smi 编码，哪怕 `0n` 或 `1n` 也分配为堆对象 `BigIntBase`。阅读 `deps/v8/src/objects/bigint.h` 可得完整布局[[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/bigint.h)：

```cpp
// deps/v8/src/objects/bigint.h
#if V8_HOST_ARCH_64_BIT && !V8_COMPRESS_POINTERS
#define BIGINT_NEEDS_PADDING 1
#endif

V8_OBJECT class BigIntBase : public PrimitiveHeapObject {
 public:
  static const uint32_t kMaxLengthBits = 1 << 30;  // 128 MiB
  static const uint32_t kMaxLength =
      kMaxLengthBits / (kSystemPointerSize * kBitsPerByte);
  using SignBits = base::BitField<bool, 0, 1>;
  using LengthBits = SignBits::Next<uint32_t, 30>;
 private:
  using digit_t = uintptr_t;  // 8 B on 64-bit
  std::atomic_uint32_t bitfield_;
#ifdef BIGINT_NEEDS_PADDING
  char padding_[4];
#endif
  FLEXIBLE_ARRAY_MEMBER(UnalignedValueMember<digit_t>, raw_digits);
} V8_OBJECT_END;
```

这套布局在压缩与非压缩 64 位平台上产生三项精确差异（经 `calc/01.py` 复算）：

- **32 位原子位域合存符号与字长**：`bitfield_` 最低 1 位记录符号（`true` 为负），随后 30 位记录 64 位 `digit_t` 的个数，并以原子变量存储以便并发 GC 标记线程安全读取长度。
- **非压缩 64 位多出 4 B 对齐填充**：压缩模式下 `map_`(4 B) + `bitfield_`(4 B) = 8 B，后面的 `raw_digits` 天然 8 字节对齐，总大小为 $`8 + 8 \times \text{length}`$ B（`0n` 占 8 B，64 位值占 16 B，128 位 UUID 占 24 B）。非压缩 64 位模式下 `map_`(8 B) + `bitfield_`(4 B) = 12 B，宏 `BIGINT_NEEDS_PADDING` 补入 4 B `padding_`（初始化由 `clear_padding()` 清零防信息泄露），头部扩至 16 B，总大小变为 $`16 + 8 \times \text{length}`$ B（`0n` 占 16 B，64 位值占 24 B，128 位值占 32 B）[[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/bigint.h)。
- **位宽红线与不可变性**：单值位宽上限 `kMaxLengthBits = 1 << 30`（1,073,741,824 位，128 MiB），在 64 位平台最多容纳 16,777,216 个 `digit_t`，越界抛出 `RangeError`。`BigInt` 构造完成后即不可变，热循环中高频 `BigInt` 算术会持续制造新生代分配压力。

### 2.4 Oddball 五字段布局与 StaticRoots 编译期常量地址

`undefined`、`null`、`false`、`true` 四个高频原语单例并非特殊位标签，而是常驻只读空间 `RO_SPACE` 的正规堆对象 `Oddball`（`deps/v8/src/objects/oddball.h`）[[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/oddball.h)：

```cpp
// deps/v8/src/objects/oddball.h
V8_OBJECT class Oddball : public PrimitiveHeapObject {
  static constexpr uint8_t kFalse = 0, kTrue = 1, kNull = 3, kUndefined = 4;
 private:
  UnalignedDoubleMember to_number_raw_;
  TaggedMember<String> to_string_;
  TaggedMember<Number> to_number_;
  TaggedMember<String> type_of_;
  TaggedMember<Smi> kind_;
} V8_OBJECT_END;
```

启动阶段 `Oddball` 将 `String(x)`、`Number(x)` 与 `typeof x`（如 `'undefined'`、`'object'`）全部预缓存进对象字段，避免每次动态转换查表。按字段累加，单个 `Oddball` 在压缩模式下占 `4 + 8 + 4 * 4 = 28 B`（`0x1c`），非压缩模式下占 `8 + 8 + 4 * 8 = 48 B`（`0x30`）。

关闭指针压缩时，判定一个值是否为 `undefined` 需要先经根寄存器 `kRootRegister`（x64 `r13`、arm64 `x26`）加载只读根表里的 64 位地址再比较。开启指针压缩后，V8 推出了在 Chrome 111 上线的 Static Roots（静态根）优化[[19]](https://v8.dev/blog/static-roots)：既然不可移动的只读堆由 `mksnapshot` 编译期确定性生成，只需将 `RO_SPACE` 固定铺在每个 4 GiB 压缩笼的最开头（偏移 `0x0` 起始页），所有核心单例与内置 `Map` 的 32 位压缩偏移便凝固为编译期常量。

查阅 Node.js v26.15.1 源码里自动生成的 `deps/v8/src/roots/static-roots-intl-wasm.h`[[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/roots/static-roots-intl-wasm.h)：

```cpp
// deps/v8/src/roots/static-roots-intl-wasm.h (Node.js v26.15.1 / V8 14.6.202.34)
struct StaticReadOnlyRoot {
  static constexpr Tagged_t kUndefinedValue = 0x11;
  static constexpr Tagged_t kNullValue = 0x2d;
  static constexpr Tagged_t kempty_string = 0x49;
  static constexpr Tagged_t kFalseValue = 0x55;
  static constexpr Tagged_t kTrueValue = 0x71;
  static constexpr Tagged_t kHeapNumberMap = 0x515;
  static constexpr Tagged_t kBigIntMap = 0x53d;
};
```

十六进制相减可直接核验前文的对象体积：`0x2d - 0x11 = 0x1c = 28 B`，`0x49 - 0x2d = 28 B`，`0x71 - 0x55 = 28 B`，相邻 `Oddball` 严丝合缝紧密排布且自带 `+1` 强引用标签。于是 C++ 代码与内置函数检查 `IsUndefined` 退化为单条 `cmp reg32, 0x11` 立即数比较，免去访存查表；而默认关闭指针压缩的 Node.js 构建因 64 位完整地址随 ASLR 随机化，无法启用静态根（`deps/v8/BUILD.gn` 明确断言 `v8_enable_static_roots` 依赖 `v8_enable_pointer_compression` 与 `v8_enable_external_code_space`）。

---

## 3. 4 GiB 指针压缩笼：r14/x28 两指令解压、外部代码空间与多笼隔离

### 3.1 64 位内存膨胀困局：为何 Tagged 值占堆约 70%

2014 年 Chrome 桌面端迁往 64 位进程后，地址空间与寄存器数量扩大带来了安全与计算收益，却付出了可观的内存代价：堆内每个指针槽从 4 B 扩到 8 B。V8 团队采样真实网页快照发现，对象指针与 Smi 构成的 Tagged 值占了约 70% 的 V8 堆空间[[16]](https://v8.dev/blog/pointer-compression)。槽宽翻倍不仅直接拉高内存占用，更使相同大小的 CPU L1/L2 缓存能装下的对象图节点近乎减半，GC 标记与清扫的访存带宽同步承压。

2019 年底 V8 8.0 正式上线 Pointer Compression（指针压缩）[[17]](https://v8.dev/blog/v8-release-80)：向操作系统保留一整块连续且按 4 GiB（$`2^{32}`$ B）对齐的虚拟地址区间——Pointer Compression Cage（指针压缩笼），让单个堆的全部托管对象落在其中。笼内所有指针的高 32 位完全一致（即 `cage_base`），堆内存中仅保留各自不同的 32 位偏移 `Tagged_t`（`uint32_t`），高 32 位常驻一颗专用 CPU 寄存器。V8 团队实测显示，指针压缩平均节省 40% V8 堆内存（最高达 43%），桌面渲染进程整体内存最多省 20%，且因缓存命中率上升与 GC 遍历量减半获得正向吞吐收益[[16]](https://v8.dev/blog/pointer-compression)[[17]](https://v8.dev/blog/v8-release-80)。

### 3.2 V8HeapCompressionSchemeImpl 与 x64 r14 / arm64 x28 两指令解压

打开 `deps/v8/src/common/ptr-compr-inl.h`，压缩与解压核心逻辑简洁至极[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr-inl.h)：

```cpp
// deps/v8/src/common/ptr-compr-inl.h (Node.js v26.15.1 / V8 14.6.202.34)
template <typename Cage>
Tagged_t V8HeapCompressionSchemeImpl<Cage>::CompressObject(Address tagged) {
  return static_cast<Tagged_t>(tagged);
}

template <typename Cage>
Address V8HeapCompressionSchemeImpl<Cage>::DecompressTagged(Tagged_t raw_value) {
  Address result = base() + static_cast<Address>(raw_value);
  V8_ASSUME(static_cast<uint32_t>(result) == raw_value);
  return result;
}
```

压缩就是 32 位截断，解压就是零扩展后加上 4 GiB 对齐的 `cage_base`——全程不做「这是 Smi 还是指针」的分支判断。原因正是前文 `tagged.h` 留下的约定：若为堆指针，低 32 位恒为零的 `cage_base` 与 32 位偏移相加精确还原 64 位地址且保留低 2 位标签；若为 31 位 Smi，高 32 位被加上笼基址高 32 位也毫无妨碍，因为 `SmiTagging<4>::SmiToInt` 只截断低 32 位算术右移 1 位[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。

相比 V8 早期需要 5 条指令的掩码无分支方案，这套 4 GiB 起点对齐设计将机器码解压压到了两条指令[[16]](https://v8.dev/blog/pointer-compression)。核对本地汇编生成器：

- **x64 平台**（`deps/v8/src/codegen/x64/register-x64.h` 与 `macro-assembler-x64.cc`[[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/x64/macro-assembler-x64.cc)）：保留 callee-saved 寄存器 `r14` 为 `kPtrComprCageBaseRegister`（`r13` 为 `kRootRegister`），发出：
  ```cpp
  movl(destination, field_operand);              // 32位加载自动零扩展高32位
  addq(destination, kPtrComprCageBaseRegister);  // 叠加 r14
  ```
  遇到编译期立即数（如静态根）时，更直接折叠为单条 `leaq dst, [r14 + imm32]`。
- **arm64 平台**（`deps/v8/src/codegen/arm64/register-arm64.h` 与 `macro-assembler-arm64.cc`）：保留 `x28` 为 `kPtrComprCageBaseRegister`（`x26` 为 `kRootRegister`），借低 32 位恒零改用按位或 `Orr`：
  ```cpp
  Ldr(destination.W(), field_operand);
  Orr(destination, kPtrComprCageBaseRegister, destination);  // x28 | wDst
  ```

![x64 与 arm64 两指令解压压缩指针时序](assets/01-tagged-pointers-smi-pointer-compression/fig-06.svg)

需留意架构差异带来的微代价：x64 只有 16 个通用寄存器，占去 `rsp`、`rbp`、`r13` 后再固定划走 `r14`，寄存器压力略大于拥有 31 个通用寄存器的 arm64。另一方面，同笼内指针 `===` 比较、`Map` 核对与静态根直判只需比对低 32 位（`tagged-impl.h` 的 `operator==` 直接比较 `static_cast<Tagged_t>`），连解压的两条指令都能省去。

### 3.3 External Code Space 跨 4 GiB 折返解压与指针句柄表

把常规对象锁进 4 GiB 主笼后，JIT 机器码（`InstructionStream`）与堆外原生 C++ 指针需要独立安置方案。

首先是 External Code Space（`V8_EXTERNAL_CODE_SPACE`）。早期把 `CODE_SPACE` 塞在 4 GiB 主笼里，一方面主笼因强求 4 GiB 边界对齐而难以紧贴进程 `.text` 段，拖累 `±2 GiB` 相对短跳转调用内置函数；另一方面可执行代码页与 JS 对象同笼扩大了安全攻击面。外部代码空间将机器码迁出主笼，放进一块大小不超过 4 GiB、仅需操作系统页对齐的独立代码区，由 `ExternalCodeCompressionScheme` 压缩（`deps/v8/src/common/ptr-compr.h` 与 `ptr-compr-inl.h`）[[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr.h)[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr-inl.h)。因为允许代码区横跨 4 GiB 地址边界，解压时多一步折返判断：

```cpp
// deps/v8/src/common/ptr-compr-inl.h
Address ExternalCodeCompressionScheme::DecompressTagged(Tagged_t raw_value) {
  Address cage_base = base();
  Address diff = static_cast<Address>(static_cast<uint32_t>(raw_value)) -
                 static_cast<Address>(static_cast<uint32_t>(cage_base));
  if (static_cast<intptr_t>(diff) < 0) diff += size_t{4} * GB;
  return cage_base + diff;
}
```

其次是 V8 Sandbox（`V8_ENABLE_SANDBOX`）下的句柄表体系。开启沙箱时，4 GiB 主笼嵌套在 1 TiB 虚拟地址沙箱（Android 128 GiB、iOS 16 GiB，外围配 36 GiB 保护页）起点[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)，所有堆内对象不再直接保存沙箱外的 64 位原生指针，改为存 32 位移位句柄，去沙箱外定长表间接寻址：

- **`ExternalPointerTable`**：桌面与服务端保留 `512 MiB`，每条目 8 B，容量上限 67,108,864（$`2^{26}`$）条，句柄左移 6 位存储以省去查表越界检查[[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)。
- **`JSDispatchTable`**：保留 256 MiB，每条目 16 B，上限 16,777,216（$`2^{24}`$）条，句柄左移 8 位防越界[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)。
- **`TrustedCage`**：托管沙箱外的受信任字节码与代码元数据，使用独立的 `TrustedSpaceCompressionScheme`。因不同笼内的 32 位偏移可能撞号，跨笼指针相等比较统一走 `TaggedImpl::SafeEquals` 比对完整 64 位地址。

![4 GiB 主笼、外部代码空间与多笼隔离边界](assets/01-tagged-pointers-smi-pointer-compression/fig-07.svg)

### 3.4 4 GiB 单笼红线、共享笼与 IsolateGroup 多笼演进

启用指针压缩后，能否通过命令行参数突破 4 GiB？查阅 `deps/v8/src/heap/heap.cc` 中的 `Heap::AllocatorLimitOnMaxOldGenerationSize` 可得源码级答案：

```cpp
// deps/v8/src/heap/heap.cc (Node.js v26.15.1 / V8 14.6.202.34)
size_t Heap::AllocatorLimitOnMaxOldGenerationSize(uint64_t physical_memory) {
#ifdef V8_COMPRESS_POINTERS
  if (v8_flags.new_old_generation_heap_size) {
    return kPtrComprCageReservationSize;
  }
  return kPtrComprCageReservationSize -
         YoungGenerationSizeFromSemiSpaceSize(
             DefaultMaxSemiSpaceSize(physical_memory));
#else
  return std::numeric_limits<size_t>::max();
#endif
}
```

只要编译期定义了 `V8_COMPRESS_POINTERS`，老生代、新生代、大对象空间与只读空间全部受限于同一块 `kPtrComprCageReservationSize = 4,096 MiB` 虚存笼；即便物理机内存充裕且传入 `--max-old-space-size=16384`，也会被 `std::min` 强行截断在 4 GiB 以内。非压缩构建则直接返回 `size_t::max()`，放行超大老生代。

在单进程多 Isolate 场景中，指针压缩经历了三代演进：

1. **V8 8.0 早期（每 Isolate 一笼）**：每个 Isolate 独立 `mmap` 一块 4 GiB 笼并用 `thread_local` 存基址，多 Worker 时虚存保留量显著上升且难以共享堆结构。
2. **V8 9.2 共享笼（`V8_COMPRESS_POINTERS_IN_SHARED_CAGE`）**：2021 年 7 月 V8 9.2 默认改为全进程共享同一块 4 GiB 笼[[18]](https://v8.dev/blog/v8-release-92)，`MainCage::base_` 变为全局静态变量省去 TLS 读取，却将整进程所有线程的 V8 堆总额锁死在 4 GiB——1 主线程加 3 Worker 平均每线程仅分到 1,024 MiB。
3. **2024–2025 多笼隔离（`v8::IsolateGroup`）**：Cloudflare 联合 Igalia 在 V8 上游落地 `IsolateGroup`，每组拥有独立 4 GiB 笼与独立沙箱[[27]](https://blog.cloudflare.com/safe-in-the-sandbox-security-hardening-for-cloudflare-workers/)[[28]](https://github.com/nodejs/node/pull/60254)。多笼模式（`V8_COMPRESS_POINTERS_IN_MULTIPLE_CAGES`）下 `MainCage::base_` 回归 `thread_local`，切换 Isolate 时由 `PtrComprCageAccessScope` 原子刷新主笼、外部代码空间与受信任笼基址[[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr.h)[[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr-inl.h)。

至于源码 `globals.h` 中出现的 `V8_COMPRESS_POINTERS_8GB` 宏（拟靠 8 B 对象对齐与偏移移位扩至 8 GiB）[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)，V8 负责人 Toon Verwaest 在 2025 年 10 月的 `nodejs/node#60254` 讨论中明确确认该特性仍属早期未完成实验、不受 V8 支持[[28]](https://github.com/nodejs/node/pull/60254)。现阶段启用指针压缩，单 Isolate 4 GiB 仍是刚性红线。

---

## 4. Chrome、Electron、Workers 与 Node.js 的路线分化

### 4.1 Node.js v26.15.1 构建实核：common.gypi 默认关闭与双实验开关

核查本地 Node.js `v26.15.1` 根目录下的 `common.gypi` 与 `configure.py`，可见官方发布版至今默认关闭指针压缩[[13]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)[[14]](https://github.com/nodejs/node/blob/v26.15.1/configure.py)：

```python
# common.gypi (Node.js v26.15.1, lines 80-96)
    'v8_enable_pointer_compression%': 0,
    'v8_enable_31bit_smis_on_64bit_arch%': 0,
    'v8_enable_pointer_compression_shared_cage%': 0,
    'v8_enable_external_code_space%': 0,
    'v8_enable_sandbox%': 0,
```

`configure.py` 提供了两个标注 `[Experimental]` 的源码编译开关[[14]](https://github.com/nodejs/node/blob/v26.15.1/configure.py)：

1. `--experimental-enable-pointer-compression`：同步启用 `v8_enable_pointer_compression`、`v8_enable_external_code_space` 与 `v8_enable_31bit_smis_on_64bit_arch`，未传共享笼标志时启用 `V8_COMPRESS_POINTERS_IN_MULTIPLE_CAGES`（多笼模式），并明确提示单堆上限 4 GiB 及 ABI 变更。
2. `--experimental-pointer-compression-shared-cage`：配合前者启用进程级共享笼与 `v8_enable_sandbox`。

与此同时，Node.js v26.15.1 的 C++ 运行时已完成两项关键就绪改造：

- **Worker 独立多笼（`src/api/environment.cc`）**：`GetOrCreateIsolateGroup()` 在多笼压缩构建下为每个环境调用 `IsolateGroup::Create()`，让主线程与每个 `worker_threads` 线程各自持有独立 4 GiB 笼，突破整进程共享 4 GiB 的旧瓶颈[[15]](https://github.com/nodejs/node/blob/v26.15.1/src/api/environment.cc)[[28]](https://github.com/nodejs/node/pull/60254)。
- **百分比堆上限自动封顶（`src/node_options.cc`）**：使用 `--max-old-space-size-percentage` 计算堆配额时，`#ifdef V8_COMPRESS_POINTERS` 分支先将 `uv_get_total_memory()` 与 `kMaxPointerCompressionHeap`（4 GiB）取最小值作为 `total_memory`，在无 cgroup 限制时防止按 64 GiB 宿主机推导出压缩笼无法兑现的虚假上限。

### 4.2 服务端与端侧的路线分化：四类运行时的真实权衡

同样基于 V8，四大生态的开关选择完全由各自场景的约束倒推而成：

- **Chrome**：标签页按站点隔离，单渲染进程 V8 堆多在数十至数百 MiB，极少触碰 4 GiB，却极度敏感于多标签整机内存。指针压缩平均省 40% 堆内存、最高省 20% 渲染进程内存，并解锁 `StaticRoots` 与沙箱防护[[16]](https://v8.dev/blog/pointer-compression)[[19]](https://v8.dev/blog/static-roots)。
- **Electron**：紧跟 Chromium 上游构建。Electron 团队说明偏离上游关闭指针压缩会丢掉最高 40% 堆节省与 5%–10% CPU/GC 提升，且失去 V8 沙箱保护并引入未测试风险，故自 Electron 14 起固定开启压缩、21 起启用 V8 Memory Cage[[24]](https://www.electronjs.org/blog/v8-memory-cage)。
- **Cloudflare Workers**：单进程高密度托管数千多租户 Isolate，单 Isolate 配额本就在 128 MiB 级，省内存与 V8 沙箱隔离是刚需；唯一障碍是 V8 9.2 共享笼全进程 4 GiB 上限，于是直接投资打造 `IsolateGroup` 破局[[27]](https://blog.cloudflare.com/safe-in-the-sandbox-security-hardening-for-cloudflare-workers/)。
- **官方 Node.js**：背负三项浏览器不存在的包袱——大型前端构建（TypeScript/Webpack）与内存 SSR 常需单个 Isolate 突破 6 GiB–16 GiB；`node-gyp` 生态大量旧 NAN / 直调 V8 C++ 插件会因 `kApiTaggedSize` 变更触发 ABI 断裂（走 Node-API 的插件不受影响）[[13]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)；以及 Node.js C++ 层尚存绑定到静态存储或堆外地址的 `ArrayBuffer` Backing Store，阻滞了随压缩一并启用 V8 沙箱[[30]](https://github.com/nodejs/node/pull/58171)。

随着 `nodejs/node#60254` 合入多笼支持，Node.js TSC 成员 Matteo Collina 在同一 PR 中实测了一个 Next.js SSR 示例应用：启用多笼指针压缩后总堆占用从约 400 MB 降至约 200 MB（接近减半）[[28]](https://github.com/nodejs/node/pull/60254)。双轨并存——默认发行版守护大堆与 ABI 兼容、容器高密场景按需选用多笼压缩构建——正成为最现实的演进方向。

### 4.3 工程选型与迁移路径

![服务端与端侧是否启用指针压缩选型树](assets/01-tagged-pointers-smi-pointer-compression/fig-08.svg)

落地选型时按四条边界逐级判断：

1. **单 Isolate 老生代峰值超过 3.5 GiB**：坚守标准非压缩 Node.js，利用 `--max-old-space-size` 与 32 位 Smi；若外层宿主是 Electron，则将重型语言服务或索引器拆至独立标准 Node.js 子进程[[24]](https://www.electronjs.org/blog/v8-memory-cage)[[26]](https://github.com/microsoft/vscode/pull/191019)。
2. **依赖闭源旧 NAN / V8 C++ 原生插件**：先完成向 Node-API（N-API）迁移再评估指针压缩，避免二进制 ABI 错配。
3. **单堆稳定在 2 GiB 内且受容器内存强约束**：评估开启多笼指针压缩构建，压测时同步核对堆下降幅度、P99 延迟以及主键/时间戳跨越 31 位 Smi 带来的 `HeapNumber` 增量。
4. **千万级密集数值集合优先堆外化**：将浮点遥测或矩阵改存进 `Float64Array` / `Int32Array` / `BigInt64Array` 列式存储，其 Backing Store 位于 4 GiB 笼外，既不占 V8 堆配额又零 GC 扫描。

---

## 5. 典型故障与公开事故：4 GiB 笼硬顶、共享笼挤兑与构建断层

![指针压缩三类生产红线与实测算例对照](assets/01-tagged-pointers-smi-pointer-compression/fig-09.svg)

### 5.1 【公开事故】Electron 14+ 与 VS Code Monorepo：4 GiB 指针压缩笼封顶导致 tsserver 反复 OOM

- **时间与主体**：2021–2023 年，Electron 与 Microsoft VS Code（`electronjs.org/blog/v8-memory-cage`[[24]](https://www.electronjs.org/blog/v8-memory-cage)、`microsoft/vscode#151245`[[25]](https://github.com/microsoft/vscode/issues/151245)、`microsoft/vscode#191019`[[26]](https://github.com/microsoft/vscode/pull/191019)）。
- **现象**：Electron 14 随 Chromium 启用指针压缩，将 V8 堆上限锁在 4 GiB[[24]](https://www.electronjs.org/blog/v8-memory-cage)。VS Code 在大型 TypeScript Monorepo 中用内置 Electron 进程运行 `tsserver`，AST 与类型符号表迅速吃满 4 GiB 触发反复 OOM；即便调高 `--max-memory=8192`，实测 `heap_size_limit` 仍停留在 4 GiB 附近，且社区常用的 `tsserver-bridge` 绕法在 TypeScript 4.6 后失效[[25]](https://github.com/microsoft/vscode/issues/151245)。
- **根因**：指针压缩是编译期常量抉择，32 位偏移无法突破 4,096 MiB；Electron 维护方也明确不提供关闭指针压缩的独立二进制以防偏离上游安全与性能基线[[24]](https://www.electronjs.org/blog/v8-memory-cage)。
- **修复**：2023 年 9 月 6 日 VS Code 合入 `microsoft/vscode#191019`（修复 `#151245` 与 `#172719`），新增自定义外置 Node.js 可执行文件设置，让 `tsserver` 改跑系统上关闭指针压缩的标准 Node.js，彻底解除 4 GiB 束缚[[26]](https://github.com/microsoft/vscode/pull/191019)。

### 5.2 【公开事故】Cloudflare Workers 多租户进程撞上 V8 4 GiB 共享笼墙与 IsolateGroup 改造

- **时间与主体**：2021–2025 年，Cloudflare Workers（`workerd`）与 Igalia（Cloudflare 2025 沙箱工程复盘[[27]](https://blog.cloudflare.com/safe-in-the-sandbox-security-hardening-for-cloudflare-workers/)、`nodejs/node#60254`[[28]](https://github.com/nodejs/node/pull/60254)）。
- **现象**：V8 9.2 默认开启进程级 4 GiB 共享笼并将其作为 V8 Sandbox 的前置条件[[18]](https://v8.dev/blog/v8-release-92)。单进程需承载数千租户 Isolate 的 Cloudflare Workers 撞上全进程 4 GiB 天花板，既无法把数千租户挤进同一块 4 GiB 笼，又因关闭共享笼属于非受支持配置而长期无法接入官方 V8 沙箱[[27]](https://blog.cloudflare.com/safe-in-the-sandbox-security-hardening-for-cloudflare-workers/)。
- **修复与演进**：Cloudflare 委托 Igalia 在 V8 上游实现 `v8::IsolateGroup`，让每个 IsolateGroup 持有独立 4 GiB 对象堆与独立沙箱（Cloudflare 生产每组采用 8 GiB 沙箱——4 GiB 对象堆加 4 GiB 缓冲区——配 32 GiB 保护页与硬件内存保护键 Memory Protection Keys / PKU）[[27]](https://blog.cloudflare.com/safe-in-the-sandbox-security-hardening-for-cloudflare-workers/)；2025 年 10 月该多笼能力经 `nodejs/node#60254` 回馈 Node.js 主干[[15]](https://github.com/nodejs/node/blob/v26.15.1/src/api/environment.cc)[[28]](https://github.com/nodejs/node/pull/60254)。

### 5.3 【公开事故】Node.js v22 指针压缩编译链路断裂与原生堆外指针冲突

- **时间与主体**：2024–2025 年，Node.js 核心仓库（`nodejs/node#54531`[[29]](https://github.com/nodejs/node/issues/54531)、`nodejs/node#58171`[[30]](https://github.com/nodejs/node/pull/58171)）。
- **现象**：自 `v22.5.1` 之后横跨 `v23.0`–`v24.1`，使用 `--experimental-enable-pointer-compression` 从源码构建 Node.js 在 `gen/node_snapshot.cc` 阶段持续崩溃，下游团队无法升级[[29]](https://github.com/nodejs/node/issues/54531)。
- **根因与修复**：Joyee Cheung 在修复 PR `nodejs/node#58171`（2025 年 5 月 18 日合入）中阐明，V8 上游将指针压缩与沙箱深度绑定并移除旧 `V8::InitializeSandbox()`，但 Node.js C++ 层存在大量指向静态存储的 `ArrayBuffer` Backing Store 导致无法同步开启沙箱，使「压缩但无沙箱」成为 V8 不保证兼容的夹缝组合[[30]](https://github.com/nodejs/node/pull/58171)。该 PR 移除废弃沙箱初始化、理顺外部代码空间耦合后恢复构建，也印证了非默认编译配置隐藏的上游契约风险。

### 5.4 【示意】2,000 万条遥测事件记录的槽宽、31 位 Smi 越界与 4 GiB 笼定量推演

以下为按机制构造的示意场景，数字为算例（全部数值由配套脚本 `calc/01.py` 依据本地 V8 14.6.202.34 对象布局精确复算）。

设想一个内存态遥测指标聚合服务在单个 V8 Isolate 老生代常驻 2,000 万条事件记录。每条记录为普通 JS 对象，含 3 个对象头槽位（`map`、`properties`、`elements`）与 6 个对象内属性槽位（`id`、`ts`、`amount`、`latency`、`status`、`meta`），共 9 个 Tagged 槽。其中 `status` 恒为 Smi，`meta` 指向共享元数据字典（不计增量），`ts`（13 位毫秒时间戳）、`amount` 与 `latency`（双精度浮点）合计产生 3 个 `HeapNumber`：

1. **基准情形 A（标准 Node.js 非压缩 64 位，`kTaggedSize = 8 B`，32 位 Smi）**：单条记录占 $`9 \times 8 + 3 \times 16 = 120`$ B，2,000 万条总计 2,400,000,000 B（2,288.8 MiB / 2.24 GiB）。若扩容至 4,000 万条，占 4,577.6 MiB（4.47 GiB），在非压缩 Node.js 下配置 `--max-old-space-size=8192` 即可平稳承载。
2. **情形 B1（启用指针压缩 64 位，`kTaggedSize = 4 B`，31 位 Smi，`id` 落在 $`[0,\, 2^{30}-1]`$）**：单条记录降至 $`9 \times 4 + 3 \times 12 = 72`$ B，2,000 万条仅占 1,440,000,000 B（1,373.3 MiB / 1.34 GiB），净省 40.0%，与 V8 官方平均压缩收益吻合[[17]](https://v8.dev/blog/v8-release-80)。
3. **情形 B2（31 位 Smi 越界反噬：`id` 进入 $`[2^{30},\, 2^{31}-1]`$）**：在非压缩 Node.js 仍为 Smi 的这批 `id`，在压缩模式下跨过 1,073,741,823 上限，每条多出 1 个 12 B `HeapNumber`。单条记录从 72 B 涨至 84 B（+16.7%），2,000 万条跳升至 1,602.2 MiB，净增 228.9 MiB 且老生代多出 2,000 万个待 GC 扫描对象。
4. **情形 B3（4 GiB 笼顶）与情形 C（`Float64Array` 堆外突围）**：压缩模式下记录增至 5,500 万条时，存活对象即达 3,776.6 MiB（3.69 GiB），叠加新生代与碎片后逼近并撞穿 4,096 MiB 笼顶；若处于 1 主线程 + 3 Worker 共享笼模式，每线程均值仅 1,024 MiB，连 2,000 万条都无法容纳。若将 3 个浮点字段迁入 `Float64Array` 堆外列式存储，单条仅占 $`3 \times 8 = 24`$ B，2,000 万条仅耗 457.8 MiB 堆外内存——相比压缩态堆内 48 B（3 指针槽 + 3 `HeapNumber`）再省 50.0%，相比非压缩态 72 B 省 66.7%，且 GC 扫描开销归零。

---

## 6. 生产排障与调优 Runbook（12 条可执行检查项）

- [ ] **核实运行时的指针压缩开关与堆上限**：执行 `node -e 'console.log(process.config.variables.v8_enable_pointer_compression, require("v8").getHeapStatistics().heap_size_limit / 1048576)'`，先确认 `v8_enable_pointer_compression` 为 0 还是 1，再核对生效的 `heap_size_limit`（MiB），避免误把非压缩参数经验套进压缩运行时。
- [ ] **识别被压缩笼静默截断的 `--max-old-space-size`**：若命令行配置了 `--max-old-space-size=8192` 但实测 `heap_size_limit` 仍停留在约 4,096 MiB，说明二进制编译时启用了 4 GiB 压缩笼；继续放大参数无效，需将超额任务拆往独立非压缩 Node.js 子进程或移入堆外 `TypedArray`。
- [ ] **排查多 Worker 进程是否落入共享 4 GiB 笼**：检查 `process.config.variables.v8_enable_pointer_compression_shared_cage`；若为 1，整进程所有 `worker_threads` 共享 4,096 MiB 总额，单 Worker 预算需按并发数等比切分，或换用基于 `v8::IsolateGroup` 的多笼构建。
- [ ] **离线用 `%DebugPrint` 验明目标数值的真实编码**：在测试环境运行 `node --allow-natives-syntax -e 'let x = 1073741824; %DebugPrint(x);'`，直接查看输出是 `Smi` 还是 `HeapNumber`，精准确认当前发行版的 31 位或 32 位 Smi 落点（仅限离线排查，勿用于生产进程）。
- [ ] **审计高频十亿级整数与时间戳的 31 位 Smi 越界**：在 Electron、Workers 或压缩版 Node.js 中，重点核查自增 ID、Unix 秒级时间戳、IPv4 整数与 32 位哈希是否落入 $`[2^{30},\, 2^{31}-1]`$；对高频存储该区间的热字段，评估存相对基准差值或迁入 `Uint32Array` / `Int32Array` 消除 `HeapNumber` 装箱。
- [ ] **消除热循环里无意识制造的 `-0.0` 污染**：对乘除法或 `Math.round(-0.1)` 可能产生 `-0.0` 且业务不区分负零的路径，用 `val + 0` 归约为 `+0`（Smi 0），防止触发 `IsSmiDouble` 拒绝而装箱为 `HeapNumber` 并拖累数组元素形态退化。
- [ ] **将百万级数值表改造成列式 `TypedArray` 堆外存储**：面对海量浮点遥测、行情或坐标，优先以 `Float64Array` / `Float32Array` / `Int32Array` 替代「对象数组 + `HeapNumber`」，既消除 3 倍–4 倍装箱开销，又把载荷移出 4 GiB 托管堆并削减老生代标记耗时。
- [ ] **收敛热路径中的高频 `BigInt` 算术分配**：因 V8 对 `BigInt` 无 Smi 内联且构造后不可变（64 位单字在默认 Node.js 占 24 B、压缩下占 16 B），53 位以内计数器保持用 `Number`；确需大量 64 位精确整数时优先使用 `BigInt64Array` / `BigUint64Array`。
- [ ] **在二进制协议解码边界归一非标准 NaN**：从 `DataView` 或 Wasm 内存读取浮点并写回普通 JS 数组时，外部非规范 NaN 位模式会触发 V8 静默规范化保护；在边界执行 `Number.isNaN(v) ? NaN : v` 归约可确保跨引擎行为一致。
- [ ] **用 Heap Snapshot 中的 `HeapNumber` 占比定位装箱风暴**：当新生代晋升率飙升或老生代充满碎小对象时，抓取 V8 Heap Snapshot 或 Sampling Heap Profiler 按构造函数排序；若 `HeapNumber` 数量与浅层体积居前，优先回溯热循环里的非 Smi 算术与顶层作用域可变变量。
- [ ] **迁移指针压缩前全量盘点 `.node` 原生插件 ABI**：扫描 `node_modules` 下原生模块，区分稳定 Node-API（`napi_register_module_v1`）与旧 NAN / 直调 V8 C++ 头文件的扩展；存在后者时在切换 `--experimental-enable-pointer-compression` 前全量以匹配头文件重编译并跑通集成测试。
- [ ] **协同核查容器 cgroup 限额与 4 GiB 压缩笼双重封顶**：在容器内运行指针压缩 Node.js 时，同时校验 `uv_get_constrained_memory()` 读出的 cgroup 限额与 `kMaxPointerCompressionHeap`（4 GiB），为堆外 `ArrayBuffer`、Buffer 池与原生线程栈预留至少 25%–30% 的 RSS 余量，防止触发内核 OOM Killer。

---

## 延伸阅读

- **本书后续联动**：弄清单个 Tagged 值编码后，多个属性如何共享结构描述并在内存中免去哈希表查找，见 [JS-02｜值表示、对象模型与内存布局｜Hidden Class（Map）、DescriptorArray、过渡树与快慢属性退化](./02-hidden-classes-maps-descriptor-arrays.md)；`PACKED_SMI`、`FixedDoubleArray` 与堆外 `ArrayBuffer` 详见 [JS-03｜值表示、对象模型与内存布局｜Elements Kinds 格退化、稀疏数组、TypedArray 与 ArrayBuffer 堆外内存](./03-elements-kinds-arrays-typedarrays.md)；V8 Sandbox 1 TiB 虚拟沙箱与外部指针表的安全防御详见 [JS-11｜四级 JIT 编译器、去优化与沙箱｜V8 Sandbox 内存安全隔离：外部指针表、CodePointerTable 与 JIT 漏洞防御](./11-v8-sandbox-pointer-tables-memory-safety.md)。
- **跨语言运行时对照**：横向比较不同虚拟机如何解「动态值表示与 64 位指针压缩」命题，可对照《LuaJIT 源码长卷》（[https://zyaochen.github.io/luajit-source-scroll/](https://zyaochen.github.io/luajit-source-scroll/)）的 `TValue` NaN-Boxing、《Python 源码长卷》（[https://zyaochen.github.io/python-source-scroll/](https://zyaochen.github.io/python-source-scroll/)）的 `PyObject` 装箱、《Java 源码长卷》（[https://zyaochen.github.io/java-source-scroll/](https://zyaochen.github.io/java-source-scroll/)）的 HotSpot Compressed OOPs（靠 8 B 对齐左移 3 位将压缩堆扩至 32 GiB，与 V8 按字节偏移停在 4 GiB 形成鲜明对照），以及《Go 源码长卷》（[https://zyaochen.github.io/go-source-scroll/](https://zyaochen.github.io/go-source-scroll/)）与《Rust 源码长卷》（[https://zyaochen.github.io/rust-source-scroll/](https://zyaochen.github.io/rust-source-scroll/)）的零成本值类型布局。

---

## 参考文献

[1] Node.js Project (V8 14.6.202.34). deps/v8/include/v8-internal.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/include/v8-internal.h)

[2] Node.js Project (V8 14.6.202.34). deps/v8/src/objects/tagged.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/tagged.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/tagged.h)

[3] Node.js Project (V8 14.6.202.34). deps/v8/src/objects/smi.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/smi.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/smi.h)

[4] Node.js Project (V8 14.6.202.34). deps/v8/src/objects/heap-number.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/heap-number.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/heap-number.h)

[5] Node.js Project (V8 14.6.202.34). deps/v8/src/objects/oddball.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/oddball.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/oddball.h)

[6] Node.js Project (V8 14.6.202.34). deps/v8/src/objects/bigint.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/bigint.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/bigint.h)

[7] Node.js Project (V8 14.6.202.34). deps/v8/src/common/ptr-compr.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr.h)

[8] Node.js Project (V8 14.6.202.34). deps/v8/src/common/ptr-compr-inl.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/ptr-compr-inl.h)

[9] Node.js Project (V8 14.6.202.34). deps/v8/src/common/globals.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)

[10] Node.js Project (V8 14.6.202.34). deps/v8/src/roots/static-roots-intl-wasm.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/roots/static-roots-intl-wasm.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/roots/static-roots-intl-wasm.h)

[11] Node.js Project (V8 14.6.202.34). deps/v8/src/objects/fixed-array-inl.h (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/fixed-array-inl.h)

[12] Node.js Project (V8 14.6.202.34). deps/v8/src/codegen/x64/macro-assembler-x64.cc (2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/x64/macro-assembler-x64.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/codegen/x64/macro-assembler-x64.cc)

[13] Node.js Project. common.gypi: Default V8 Build Variables (2026) [https://github.com/nodejs/node/blob/v26.15.1/common.gypi](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)

[14] Node.js Project. configure.py: Experimental Pointer Compression Options (2026) [https://github.com/nodejs/node/blob/v26.15.1/configure.py](https://github.com/nodejs/node/blob/v26.15.1/configure.py)

[15] Node.js Project. src/api/environment.cc: GetOrCreateIsolateGroup (2026) [https://github.com/nodejs/node/blob/v26.15.1/src/api/environment.cc](https://github.com/nodejs/node/blob/v26.15.1/src/api/environment.cc)

[16] V8 Team (Igor Sheludko & Santiago Aboy Solanes). Pointer Compression in V8 (2020) [https://v8.dev/blog/pointer-compression](https://v8.dev/blog/pointer-compression)

[17] V8 Team. V8 release v8.0 (2019) [https://v8.dev/blog/v8-release-80](https://v8.dev/blog/v8-release-80)

[18] V8 Team. V8 release v9.2: Shared Pointer Compression Cage (2021) [https://v8.dev/blog/v8-release-92](https://v8.dev/blog/v8-release-92)

[19] V8 Team (Olivier Flückiger). Static Roots: Objects with Compile-Time Constant Addresses (2024) [https://v8.dev/blog/static-roots](https://v8.dev/blog/static-roots)

[20] V8 Team. Turbocharging V8 with mutable heap numbers (2025) [https://v8.dev/blog/mutable-heap-number](https://v8.dev/blog/mutable-heap-number)

[21] TC39. ECMAScript Language Specification: ECMAScript Data Types and Values (2026) [https://tc39.es/ecma262/multipage/ecmascript-data-types-and-values.html](https://tc39.es/ecma262/multipage/ecmascript-data-types-and-values.html)

[22] Mike Pall / LuaJIT Project. src/lj_obj.h: LuaJIT VM Tags, Values and Objects (2026) [https://github.com/LuaJIT/LuaJIT/blob/v2.1/src/lj_obj.h](https://github.com/LuaJIT/LuaJIT/blob/v2.1/src/lj_obj.h)

[23] Mozilla SpiderMonkey. js/public/Value.h: JS::Value NaN-Boxing Representation (2026) [https://searchfox.org/mozilla-central/source/js/public/Value.h](https://searchfox.org/mozilla-central/source/js/public/Value.h)

[24] Electron Team (Jeremy Rose). Electron and the V8 Memory Cage (2022) [https://www.electronjs.org/blog/v8-memory-cage](https://www.electronjs.org/blog/v8-memory-cage)

[25] Microsoft VS Code. Issue #151245: TypeScript's dependency on electron limits the heap size to a point that breaks monorepos (2022) [https://github.com/microsoft/vscode/issues/151245](https://github.com/microsoft/vscode/issues/151245)

[26] Microsoft VS Code. Pull Request #191019: Add custom Node option to run TS Server (2023) [https://github.com/microsoft/vscode/pull/191019](https://github.com/microsoft/vscode/pull/191019)

[27] Cloudflare (Erik Corry & Ketan Gupta). Safe in the sandbox: security hardening for Cloudflare Workers (2025) [https://blog.cloudflare.com/safe-in-the-sandbox-security-hardening-for-cloudflare-workers/](https://blog.cloudflare.com/safe-in-the-sandbox-security-hardening-for-cloudflare-workers/)

[28] Node.js Project (James M. Snell). Pull Request #60254: src: initial enablement of IsolateGroups (2025) [https://github.com/nodejs/node/pull/60254](https://github.com/nodejs/node/pull/60254)

[29] Node.js Project. Issue #54531: node 22.x fails to build with pointer compression (2024) [https://github.com/nodejs/node/issues/54531](https://github.com/nodejs/node/issues/54531)

[30] Node.js Project (Joyee Cheung). Pull Request #58171: build: fix pointer compression builds (2025) [https://github.com/nodejs/node/pull/58171](https://github.com/nodejs/node/pull/58171)

上一篇：[JS-00｜索引｜JavaScript 源码长卷：地图、篇目与阅读路径](./README.md) · [目录](./README.md) · 下一篇：[JS-02｜值表示、对象模型与内存布局｜Hidden Class（Map）、DescriptorArray、过渡树与快慢属性退化](./02-hidden-classes-maps-descriptor-arrays.md)
