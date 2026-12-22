# JS-02｜值表示、对象模型与内存布局｜Hidden Class（Map）、DescriptorArray、过渡树与快慢属性退化

> JavaScript 把对象定义为运行期可任意增删键值的属性袋，但 V8 14.6（Node.js v26.15.1）通过外提 72 B 的隐藏类（`Map`）、沿线性过渡链共享 `DescriptorArray`、在前 7 次构造后借 Slack Tracking 收缩对象内槽，将热路径属性读取压成单次固定偏移加载；一旦命中 `delete`、`Object.create(null)`、空字面量第 20 个动态键或 1020 硬上限，对象便滑入 `NameDictionary`，单对象堆占用放大至 7.13 倍并击穿内联缓存。

## 导读 · 先给结论

动态语言跑出接近 C++ 结构体的访存速度，核心矛盾在于偏移确定性：静态语言在编译期写死字段偏移，JavaScript 却允许同类实例在运行期拥有不同的键集合、顺序与类型。如果每个 `JSObject` 自带哈希表，一次 `obj.x` 读取都要执行哈希计算、桶取模与二次探测，CPU 周期和堆内存都会成倍放大。

基于本地 Node.js v26.15.1 LTS（commit `941629326e`，内置 V8 14.6.202.34）源码精读与 `calc/02.py` 复算，全篇核心结论如下：

- **元数据外提与线性共享**：每个堆对象首字指向 `Map`。在 Node.js v26.15.1 默认 64 位非压缩指针构建（`common.gypi` 中 `v8_enable_pointer_compression = 0`，$`k_{\text{tagged}} = 8\text{ B}`$）下 `Map::kSize` 为 72 B，开启指针压缩（$`k_{\text{tagged}} = 4\text{ B}`$）后降至 40 B。键名、31 位 `PropertyDetails` 与字段类型集中存放在 `DescriptorArray` 中，沿单链添加属性时父子 `Map` 共用同一份数组，仅以 `number_of_own_descriptors` 截取前缀视图。
- **三档存储与 7 次宽裕构造回收**：快模式优先把字段紧贴 24 B `JSObject` 对象头排布（In-Object Properties，0 次额外跳转，上限 252 槽）；构造函数首次实例化时额外预留 8 个冗余槽，在前 7 次构造（`kSlackTrackingCounterStart = 7`）完成后由 Slack Tracking 遍历整棵过渡树收缩 `instance_size`。溢出槽位的命名属性进入 `PropertyArray`（每次扩容 `+3` 槽），仍保持 $`O(1)`$ 固定偏移直访。
- **表示宽化的真实弃用边界**：V8 14.6 的 `Representation::CanBeInPlaceChangedTo` 已将 `kSmi`/`kHeapObject`/`kDouble` 向 `kTagged` 的宽化全部做成原地更新描述符，零 `Map` 弃用；真正会触发 `DeprecateTransitionTreeImpl` 与存量对象盒装迁移的只有 `kNone`/`kSmi` 升格为 `kDouble`。
- **`delete` 的 2024 年语义反转**：V8 在 2024 年 1 月（commit `389ea9be7d68`）移除了末属性沿 `back_pointer` 快速回滚路径。现行 `LookupIterator::Delete` 对任意可配置自身命名属性的删除一律调用 `JSObject::NormalizeProperties`，连同 `Object.create(null)`、空字面量第 20 个动态键及 1020 硬上限，均会把对象送入 `NameDictionary`（`SwissNameDictionary` 在 `deps/v8/BUILD.gn` 中默认关闭）。

![动态对象靠 Map、过渡树与字典跑出静态速度](assets/02-hidden-classes-maps-descriptor-arrays/fig-01.svg)

| 章节 | 核心问题 | 关键源码定位（`nodejs/node@v26.15.1`） |
|---|---|---|
| 第 1 章 | `Map` 72 B / 40 B 字段排布、`DescriptorArray` 共享与线性/二分切换 | `map.{tq,h,cc}`、`descriptor-array.{tq,h,inl.h}`、`property-details.h` |
| 第 2 章 | In-Object、Out-of-Object 与 Dictionary 三态，Slack Tracking 与原型有效单元 | `js-objects.{tq,h,cc}`、`field-index-inl.h`、`property-array.h`、`js-function.cc` |
| 第 3 章 | 过渡树六态编码、顺序裂变、`Representation`/`Constness` 迁移与 `MapUpdater` | `transitions.h`、`map-updater.cc`、`property-details.h` |
| 第 4 章 | `delete` 快路径移除、`Object.create(null)`、展开合并、软硬阈值与两类字典 | `lookup.cc`、`builtins-internal-gen.cc`、`dictionary.h`、`swiss-name-dictionary.h` |
| 第 5 章 | 3 起公开事故（Node.js `RetainedMaps`、Fastify 形状分叉、TanStack `delete`）与百万对象算例 | `nodejs/node#57412`、`fastify#3317`、`tanstack.com` 与 `calc/02.py` |
| 第 6 章 | 12 条生产排障与代码治理 Runbook | `--trace-maps`、`--trace-generalization`、`%HasFastProperties` |

---

## 1. Hidden Class（Map）与 DescriptorArray：把动态对象改造成定长偏移布局

### 1.1 把对象「形状」从实例内存中剥离

在 C++、Go 或 Rust 中，结构体成员偏移在编译期直接编码进机器指令，实例内存只存字段值。ECMAScript 则允许同一构造函数的不同实例在运行期动态增删键、修改可写/可枚举/可配置标志（`PropertyAttributes`），或把数据属性改写为 getter/setter。若为每个实例维护独立哈希表，100 万个同构对象会重复存储 100 万份键指针、属性标志与空桶，且每次属性读取都要做哈希探查。

V8 沿袭 Self 语言的隐藏类思路，把「拥有哪些属性、各自落在何处、字段表示为何、原型是谁」整体抽离进堆上的 `Map` 对象 [[24]](https://v8.dev/blog/fast-properties)。同构实例只需在偏移 0 处共用同一个 `Map` 指针，实例体便退化为紧凑的值槽数组。内联缓存（IC）与 Maglev/Turboshaft JIT 只需核对一条 `obj.map == expected_map` 指针比较，命中后直接按常量偏移读写值槽。

### 1.2 `Map` 72 B（非压缩）/ 40 B（压缩）布局与位域拆解

阅读 `deps/v8/src/objects/map.tq`，`Map` 继承自 `HeapObject`，分为前半段的标量位域区与后半段的 6 条 Tagged 指针区 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.tq)：

```torque
// deps/v8/src/objects/map.tq (Node.js v26.15.1 / V8 14.6.202.34)
extern class Map extends HeapObject {
  instance_size_in_words: uint8;
  inobject_properties_start_or_constructor_function_index: uint8;
  used_or_unused_instance_size_in_words: uint8;
  visitor_id: uint8;
  instance_type: InstanceType;          // uint16
  bit_field: MapBitFields1;             // uint8
  bit_field2: MapBitFields2;            // uint8
  bit_field3: MapBitFields3;            // uint32

  @if(TAGGED_SIZE_8_BYTES) optional_padding: uint32;
  @ifnot(TAGGED_SIZE_8_BYTES) optional_padding: void;

  prototype: JSReceiver|Null;
  constructor_or_back_pointer_or_native_context: Object;
  instance_descriptors: DescriptorArray|WasmStruct;
  dependent_code: DependentCode|Map;
  prototype_validity_cell: Zero|Cell;
  transitions_or_prototype_info: Map|Weak<Map>|TransitionArray|PrototypeInfo|
      PrototypeSharedClosureInfo|Zero;
}
```

核对 `common.gypi` 可见，Node.js v26.15.1 默认 64 位构建将 `v8_enable_pointer_compression` 设为 0（`TAGGED_SIZE_8_BYTES` 为真，$`k_{\text{tagged}} = 8\text{ B}`$），而浏览器及开启指针压缩的构建使用 $`k_{\text{tagged}} = 4\text{ B}`$ [[23]](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)。按字段求和得到 `Map::kSize`：

$$
\text{Map::kSize} = k_{\text{tagged}} + (4 \times 1 + 2 + 1 + 1 + 4) + \text{pad}(k_{\text{tagged}}) + 6 \cdot k_{\text{tagged}}
$$

非压缩下标量区含 4 B 对齐填充共 24 B，加 6 条 8 B 指针（48 B），总计 72 B；指针压缩下 `optional_padding` 变为 `void`（0 B），标量区 16 B 加 6 条 4 B 指针（24 B），总计 40 B，单 `Map` 省下 44.4%（见 `calc/02.py`）。

![Map 用 72 字节位域与六条指针外提对象布局](assets/02-hidden-classes-maps-descriptor-arrays/fig-02.svg)

各字段分工与复用规则如下：

- **四个 `uint8` 紧凑尺寸头**：`instance_size_in_words` 以 `kTaggedSize` 记录对象总大小，单字节上限 255 导出 `JSObject::kMaxInstanceSize = 255 * kTaggedSize`（2040 B / 1020 B） [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h)；`inobject_properties_start_or_constructor_function_index` 对 `JSObject` 存首个内联槽字偏移；`used_or_unused_instance_size_in_words` 供 Slack Tracking 追踪剩余槽；`visitor_id` 索引 GC 扫描分发表。
- **三组位域**：`MapBitFields1`（8 位）存 `is_callable`、`is_constructor`、`has_named_interceptor`、`is_undetectable` 等行为标志；`MapBitFields2`（8 位）低 6 位存 `elements_kind`，高 2 位存 `new_target_is_base` 与 `is_immutable_prototype`；`MapBitFields3`（32 位）集中承载 10 位 `enum_length`、10 位 `number_of_own_descriptors`（导出 `kMaxNumberOfDescriptors = 1020`）、9 个布尔位（`is_prototype_map`、`is_dictionary_map`、`owns_descriptors`、`is_in_retained_map_list`、`is_deprecated`、`is_unstable`、`is_migration_target`、`is_extensible`、`may_have_interesting_properties`）及 3 位 `construction_counter`（0..7，Slack Tracking 倒计时） [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.h)。
- **六条 Tagged 指针**：`prototype` 存原型引用；`constructor_or_back_pointer_or_native_context` 在根 `Map` 存构造函数或 `NativeContext`，在子 `Map` 存父指针 `back_pointer` [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-inl.h)；`instance_descriptors` 指向共享 `DescriptorArray`；`dependent_code` 挂载依赖该 `Map` 的优化代码组（失效触发 Lazy Deopt） [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)；`prototype_validity_cell` 用单次 `Cell` 检查替代原型链遍历；`transitions_or_prototype_info` 承载过渡边、弃用迁移缓存或 `PrototypeInfo` [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/transitions.h)。

### 1.3 `DescriptorArray` 共享、`PropertyDetails` 31 位编码与查找切换

`DescriptorArray`（`deps/v8/src/objects/descriptor-array.{tq,h}`）头部由 `map`、`number_of_all_descriptors`（含冗余槽容量，uint16）、`number_of_descriptors`（已写入条目数，uint16）、`raw_gc_state`（并发标记状态，uint32）、`flags`（含 2 位 `FastIterableState`，用于判定能否走 `JSON.stringify` 无转义单字节快路径 `kJsonFast`）、非压缩模式 4 B 填充及 `enum_cache`（缓存 `for..in`/`Object.keys` 的键与槽位数组）构成，头部固定占 32 B（非压缩）/ 20 B（压缩） [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array.tq) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array.h)。其后每条 `DescriptorEntry` 占 3 个 Tagged 槽（24 B / 12 B）：内化后的 `key`（指针相等即键相等）、打包成 31 位 `Smi` 的 `details`（`PropertyDetails`），以及 `value`（字段位置为 `kField` 时存弱引用 `FieldType`，`kDescriptor` 时存访问器 `AccessorPair` 等强引用值）。

`PropertyDetails`（`deps/v8/src/objects/property-details.h`）把快模式与字典模式的元信息全部压入 31 位，确保在 31 位 Smi 指针压缩构建下也不发生堆分配 [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)：

```text
PropertyDetails (31-bit Smi, deps/v8/src/objects/property-details.h)

公共低 5 位 [bit 0..4]:
  bit 0      : KindField        (0=kData, 1=kAccessor)
  bit 1      : ConstnessField   (0=kMutable, 1=kConst)
  bit 2..4   : AttributesField  (READ_ONLY | DONT_ENUM | DONT_DELETE)

快模式高位 [bit 5..28]:
  bit 5      : LocationField       (0=kField, 1=kDescriptor)
  bit 6..8   : RepresentationField (kNone/kSmi/kDouble/kHeapObject/kTagged/kWasmValue)
  bit 9..18  : DescriptorPointer   (10 bits: 按 Name::hash() 排序的逻辑下标)
  bit 19..28 : FieldIndexField     (10 bits: 值槽序号 0..1023)

字典模式高位 [bit 5..30]:
  bit 5..7   : PropertyCellTypeField  (全局对象用，普通字典为 kNoCell)
  bit 8..30  : DictionaryStorageField (23 bits: 插入枚举序 enumeration_index)
```

为了同时满足「物理数组按添加顺序排列（服务 `Object.keys` 与前缀共享）」与「未命中 IC 时避免全表扫描」，V8 将按哈希值排序后的第 $`k`$ 个槽位编号写进第 $`k`$ 项的 `DescriptorPointer` 位域，形成零额外空间的隐式排序索引。`DescriptorArray::Search`（`deps/v8/src/objects/descriptor-array-inl.h`）以 `kMaxElementsForLinearSearch = 32` 为阈值：自有描述符数 $`\le 32`$ 或处于后台并发线程（`concurrent_search == true`）时走线性扫描，超过 32 条则在主线程切为 $`O(\log n)`$ 二分查找 [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array.h) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array-inl.h)。

更关键的是线性链共享协议（`Map::CopyAddDescriptor` / `Map::ShareDescriptor`，`deps/v8/src/objects/map.cc`） [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)：沿 `M0 {} → M1 {x} → M2 {x, y}` 单链扩展时，只要父 `Map` 非根且持有 `owns_descriptors == true`，`ShareDescriptor` 直接把新条目追加进同一份 `DescriptorArray` 末尾（无 slack 时按 `SlackForArraySize` 扩容），再把 `owns_descriptors` 移交给子 `Map`。`M1` 靠 `number_of_own_descriptors = 1` 只看前缀 `[x]`，`M2` 看 `[x, y]`，整条 12 属性构造链仅需 1 份 320 B 的 `DescriptorArray`。唯有从 `M1` 分叉新增 `z` 生成 `M2' {x, z}` 时，因 `M1` 已失去所有权，才调用 `DescriptorArray::CopyUpTo` 拷贝前缀生成独立的 `DA_fork`。

![线性过渡链共用一份描述符数组，分叉才触发拷贝](assets/02-hidden-classes-maps-descriptor-arrays/fig-03.svg)

### 1.4 跨语言演进对照

将 `Map + DescriptorArray` 放进主流运行时谱系中观察，能看清动态对象布局的共同收敛方向：Go 与 Rust 把字段偏移固化在编译期机器码里，普通结构体几乎零对象头，代价是不支持运行期改形；CPython 3.11+ 的 Key-Sharing Dict 把键表抽离到类对象的 `PyDictKeysObject`、实例只保留连续值数组，思路与共享 `DescriptorArray` 相近，但查找仍经过字典哈希；JavaScriptCore（`Structure`）与 SpiderMonkey（`Shape`/`PropMap`）则与 V8 走在同一条「隐藏类 + 过渡树 + 字典兜底」路线上，V8 的特色在于连续描述符数组、`EnumCache` 与 `FastIterableState` 对序列化与遍历热路径的协同加速。

---

## 2. 三种属性存储模式与 Slack Tracking：从零跳内联到七倍字典膨胀

### 2.1 `JSObject` 对象头与 `FieldIndex` 双段偏移数学

打开 `deps/v8/src/objects/js-objects.tq`，所有普通 JavaScript 对象共用 3 个 Tagged 槽的头部（`map`、`properties_or_hash`、`elements`），`JSObject::kHeaderSize` 在非压缩 64 位下为 24 B（指针压缩下 12 B） [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.tq)：

```torque
// deps/v8/src/objects/js-objects.tq
extern class JSReceiver extends HeapObject {
  properties_or_hash: SwissNameDictionary|FixedArrayBase|PropertyArray|Smi;
}

extern class JSObject extends JSReceiver {
  elements: FixedArrayBase;
}
```

`properties_or_hash` 的槽位复用相当克制：无溢出属性且未求哈希时指向只读 `empty_fixed_array`；仅存入 `Map`/`WeakMap` 需要 `identity hash` 时直接塞入一个 `Smi` 哈希值，零堆分配；只有溢出到 `PropertyArray` 或退化为 `NameDictionary` 时，该槽才指向数组或字典（对象哈希则顺延存到 `PropertyArray::length_and_hash` 高位或 `NameDictionary` 头部 `kObjectHashIndex`） [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-array.h) [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h)。

给定字段序号 $`i = \text{details.field\_index()}`$ 与当前 `Map` 的对象内槽数 $`N_{\text{in}} = \text{map->GetInObjectProperties()}`$，`FieldIndex::ForPropertyIndex`（`deps/v8/src/objects/field-index-inl.h`）给出两段线性偏移 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/field-index-inl.h)：

$$
\text{offset}(i) =
\begin{cases}
(3 + i) \cdot k_{\text{tagged}}, & 0 \le i < N_{\text{in}} \quad (\text{对象内直访，0 跳}) \\
(2 + i - N_{\text{in}}) \cdot k_{\text{tagged}}, & i \ge N_{\text{in}} \quad (\text{经 } \text{PropertyArray} \text{，1 跳})
\end{cases}
$$

![三种属性存储模式在寻址跳数与堆占用上拉开七倍差距](assets/02-hidden-classes-maps-descriptor-arrays/fig-04.svg)

### 2.2 In-Object Properties 与 Slack Tracking：7 次宽裕构造后的无痛缩容

In-Object Properties 紧随 24 B 对象头排布，单对象上限由 `JSObject::kMaxInstanceSize = 255 * kTaggedSize` 推导得出：$`(255 - 3) = 252`$ 槽 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h)。访问任意对象内属性只需一次内存加载，且高概率与对象头命中同一条 64 B CPU Cache Line。

但堆对象分配完成后无法原地拉长。解析器虽能静态统计构造函数体里的 `this.x = ...` 数量（`expected_nof_properties`），却无法预判调用方是否会在 `new Foo()` 之后继续追加字段。预留不足会频繁溢入 `PropertyArray`，预留过多则浪费海量堆内存。V8 的解法是 In-Object Slack Tracking [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.h) [[25]](https://v8.dev/blog/slack-tracking)：

1. **初始宽裕预留（`+8` 槽）**：`JSFunction::CalculateExpectedNofProperties`（`js-function.cc:1502-1508`）沿构造函数继承链累加预计属性数，大于 0 时额外加 8 个冗余槽（封顶 252） [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-function.cc)。例如 6 字段构造函数初始获得 14 槽，实例大小 136 B（非压缩）。
2. **7 次倒计时与 Filler 填充**：首次构造调用 `Map::StartInobjectSlackTracking()` 将 `construction_counter` 置为 `kSlackTrackingCounterStart = 7`。在前 7 次构造期间，新实例的已用槽填 `undefined`，冗余尾槽填满只读单例 `one_pointer_filler_map`。
3. **第 7 次构造触发全树收缩**：计数器归零时，`MapUpdater::CompleteInobjectSlackTracking`（`map-updater.cc:469`）调用 `ComputeMinObjectSlack` 遍历过渡树求得最小未用槽数 `slack`，随后持 `map_updater_access` 锁把整树每个 `Map` 的 `instance_size` 减去 `slack * kTaggedSize` 并置 `construction_counter = kNoSlackTracking` [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-updater.cc)。
4. **旧实例零搬移回收**：此前分配的 7 个 136 B 旧实例无需搬移——堆遍历器与并发清扫器越过缩容后的 72 B 边界，读到的恰好是 8 个合法的 1-word 填充对象（`one_pointer_filler_map`），下一次 GC 即可无痛回收这 448 B。

![七次宽裕构造后遍历过渡树回收未用对象内槽位](assets/02-hidden-classes-maps-descriptor-arrays/fig-05.svg)

按 `calc/02.py` 复算，6 字段构造函数经 Slack Tracking 后单实例从 136 B 缩至 72 B（节省 47.1%），100 万个实例直接省下 64.00 MB（61.04 MiB）。而空对象字面量 `{}` 对应的 `Object` 初始 `Map` 固定预留 `JSObject::kInitialGlobalObjectUnusedPropertiesCount = 4` 个对象内槽 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h)。

### 2.3 Fast Out-of-Object Properties（`PropertyArray` 溢出存储）

超出对象内预留槽的新增命名属性不会令对象退化，而是溢入独立的 `PropertyArray`（`deps/v8/src/objects/property-array.h`），挂在 `properties_or_hash` 槽上。其头部占 2 个 Tagged 槽（`map` 与 `length_and_hash` Smi，共 16 B 非压缩 / 8 B 压缩），低 10 位存长度（`kMaxLength = 1023`，与 `kMaxNumberOfDescriptors + kFieldsAdded = 1020 + 3` 严丝合缝），高位存对象哈希 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-array.h)。

为平摊扩容拷贝成本，每次溢出按 `JSObject::kFieldsAdded = 3` 槽递增。一个从 `{}` 起步、顺序写入 12 个命名属性的对象，前 4 个填满对象内槽（56 B），第 5、8、11 个属性分别触发长度 3（40 B）→ 6（64 B）→ 9（88 B）的 `PropertyArray` 分配，最终定格在 $`56 + 88 = 144\text{ B}`$（比 12 槽全内联的 120 B 多出 20%），读取后 8 个字段多 1 次指针解引用，且构造过程产生了 104 B 短命数组垃圾。

### 2.4 Slow / Dictionary Properties 与原型对象的专属保护

第三档 Slow / Dictionary Properties 将 `bit_field3.is_dictionary_map` 置 1、`instance_descriptors` 指向空描述符数组、普通对象以 `CLEAR_INOBJECT_PROPERTIES` 清零对象内槽并缩回 24 B，所有属性迁入 `NameDictionary` [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)。

唯一的优待群体是原型对象（`is_prototype_map == true`）：对象一旦通过 `Map::SetPrototype` 成为原型，`JSObject::OptimizeAsPrototype` 就为它切出独占 `Map` 并尝试 `MigrateSlowToFast` 保持快模式，同时用 `prototype_validity_cell` 保护整条原型链的 IC 有效性 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc) [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)。即便对原型执行了 `delete`，`LookupIterator::Delete` 也会改用 `KEEP_INOBJECT_PROPERTIES` 并在末尾调用 `JSObject::ReoptimizeIfPrototype` 将其拉回快模式，防止单点原型退化拖垮下游所有子实例 [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/lookup.cc)。

---

## 3. Transition Tree（过渡树）、字段表示迁移与 Map 弃用

### 3.1 `TransitionsAccessor` 六态编码与弱引用修剪

从同一初始 `Map` 出发，每次新增属性、改原型、切换 ElementsKind 或 `Object.freeze`/`seal` 都会在父子 `Map` 之间连出一条有向边，形成 Transition Tree。为了避免仅有 0 条或 1 条出边的大量 `Map` 浪费数组头，`TransitionsAccessor`（`deps/v8/src/objects/transitions.h`）把 `transitions_or_prototype_info` 复用为六种互斥形态 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/transitions.h)：

| `TransitionsAccessor::Encoding` | 槽位物理内容 | 适用场景与内存代价 |
|---|---|---|
| `kUninitialized` | `Smi(0)` | 叶子 `Map`，无出边，0 额外堆开销 |
| `kWeakRef` | `Weak<Map>` | 仅有 1 条属性过渡边，直接原地存目标弱指针（属性名从目标 `LastAdded()` 反推），0 额外数组 |
| `kFullTransitionArray` | `TransitionArray` | 出边 ≥ 2 或含特殊过渡，按哈希排序，硬上限 `kMaxNumberOfTransitions = 1536` |
| `kMigrationTarget` | 目标 `Map` | 仅在当前 `Map` 已弃用时复用，缓存迁移目标捷径 |
| `kPrototypeInfo` | `PrototypeInfo` | 原型对象专属 `Map`，追踪子 `Map` 与 `Object.create` 缓存 |
| `kPrototypeSharedClosureInfo` | 共享闭包信息 | 原型赋值序列延迟闭包优化专用 |

`TransitionArray`（`WeakFixedArray` 子类）的 `[0]` 号槽存原型过渡弱数组，`[1]` 号槽存 Side-Step Transition 数组（含 `kCloneObject`、`kObjectAssign` 与 `kObjectAssignValidityCell`），让 `{ ...src }` 与 `Object.assign({}, src)` 可以直接从源 `Map` 一步跳到目标字面量 `Map` 而免去逐边过渡 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/transitions.h)。更重要的是，所有父到子的过渡边目标全是 GC 弱引用——一旦某条分支上再无存活业务对象，Major GC 会自动清理死边并原地右裁剪 `TransitionArray`；将 `kMaxNumberOfTransitions` 封顶在 `1024 + 512 = 1536`，正是为了防止过渡数组落入不支持原地右裁剪的大对象空间（Large Object Space）而泄漏内存 [[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/transitions.h)。

### 3.2 属性添加顺序、条件赋值与过渡树裂变

过渡树查找要求父 `Map`、属性名、`PropertyKind` 与 `PropertyAttributes` 完全一致。由此直接衍生出两类生产高频反模式：

```javascript
// 反模式 1：添加顺序不同 -> 两条互不相交的过渡分支
const p1 = {}; p1.x = 1; p1.y = 2; // M0 -> M1(x) -> M2(x, y)
const p2 = {}; p2.y = 2; p2.x = 1; // M0 -> M1'(y) -> M2'(y, x)

// 反模式 2：条件赋值 -> 2^k 形状组合爆炸
function buildReq(raw) {
  const ctx = { id: raw.id };
  if (raw.user) ctx.user = raw.user;
  if (raw.trace) ctx.trace = raw.trace;
  if (raw.region) ctx.region = raw.region;
  if (raw.retry) ctx.retry = raw.retry;
  return ctx; // 4 个可选字段 -> 最多 16 个不同 Map
}
```

经 `calc/02.py` 核算：仅 4 个字段按任意顺序写入，就会裂变出 $`4! = 24`$ 个叶子 `Map`、整树 65 个节点；8 个可选字段按固定顺序条件写入也会产生 $`2^8 = 256`$ 个不同 `Map`（仅 `Map` 自身便占 18,432 B，另带大量分叉 `DescriptorArray`）。而 V8 多态 IC 单点最多容纳 4 个 `Map`，只要 5 个及以上形状流经同一读取点，IC 即退化为 Megamorphic（超态），回退到全局 `StubCache` 查找并失去单点直访指令。将可选字段在构造函数中按统一顺序初始化为 `null` 或 `undefined`，即可把 256 条分支收束为 1 个共享 `Map`。

### 3.3 `Representation` 与 `PropertyConstness` 迁移：V8 14.6 的真实弃用边界

即使属性名与添加顺序完全相同，字段值类型的变化仍会推动 `DescriptorArray` 演化。V8 14.6 在 `deps/v8/src/objects/property-details.h` 定义了 `kNone`、`kSmi`、`kDouble`、`kHeapObject`、`kTagged` 与 `kWasmValue` 六种表示，以及 1 位 `PropertyConstness`（`kConst` / `kMutable`） [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)。

与早期 V8 6.x 教程「字段从 Smi 变成字符串就弃用 `Map`」的旧结论不同，精读 V8 14.6.202.34 的 `property-details.h:141-169` 可以看到非常清晰的真实边界 [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)：

```cpp
// deps/v8/src/objects/property-details.h (Node.js v26.15.1 / V8 14.6.202.34)
bool MightCauseMapDeprecation() const {
  // HeapObject to tagged and boxed double to tagged are always done in-place.
  if (IsTagged() || IsHeapObject() || IsDouble() || IsWasmValue()) {
    return false;
  }
  // None to double and smi to double require deprecation (box allocation).
  DCHECK(IsNone() || IsSmi());
  return true;
}

bool CanBeInPlaceChangedTo(const Representation& other) const {
  if (Equals(other)) return true;
  if (IsWasmValue() || other.IsWasmValue()) return false;
  if (IsNone()) return !other.IsDouble();
  if (!other.IsTagged()) return false;
  DCHECK(IsSmi() || IsDouble() || IsHeapObject());
  return true;
}
```

这一设计背后的内存不变量十分干净：

1. **`kSmi`/`kHeapObject`/`kDouble` → `kTagged` 全量原地宽化（零 `Map` 弃用）**：V8 14.6 中 `kDouble` 字段存放指向可变 `HeapNumber` 的标准 Tagged 指针（对象内裸 64 位非盒装浮点槽已随指针压缩与沙箱架构退出），三者本身都是合法 `kTagged` 值。向 `kSmi` 字段写入字符串时，`generalize(kSmi, kHeapObject)` 得出 `kTagged`，`MapUpdater::TryReconfigureToDataFieldInplace` 直接原地更新描述符并反优化旧依赖代码，既不新建 `Map`，也不迁移存量对象。
2. **仅 `kNone → kDouble` 与 `kSmi → kDouble` 触发 `Map` 弃用**：升级为 `kDouble` 后，JIT 假定该槽永远存着可变 `HeapNumber` 指针，读取直接解引用取 float64、写入直接覆盖 `HeapNumber->value_`。若堆上旧实例槽里仍是裸 Smi（低位为 0），原地改描述符会导致解引用崩溃。因此 `MapUpdater::ConstructNewMap` 调用 `Map::DeprecateTransitionTreeImpl`（`map.cc:663`）把分叉点以下整棵旧子树标为 `is_deprecated = true`、撤销 `DependentCode::kTransitionGroup`、构建新 `Map` 并缓存到旧 `Map` 的 `kMigrationTarget` 快捷槽。存量旧实例在下次访问时惰性进入 `MigrateFastToFast`，逐个分配 `HeapNumber` 盒装并换上新 `Map`。
3. **`PropertyConstness`（`kConst → kMutable`）降级**：新字段默认 `kConst` 以供 JIT 常量折叠；首次二次赋值时 `UpdateFieldType` 原地改写为 `kMutable`（不弃用 `Map`），但会触发依赖该常量的优化代码去优化。

![仅转 Double 会弃用 Map，其余表示就地宽化](assets/02-hidden-classes-maps-descriptor-arrays/fig-06.svg)

### 3.4 `MapUpdater` 状态机全链路

综合上述规则，`MapUpdater`（`deps/v8/src/objects/map-updater.cc`）以确定性四阶段推进所有 `Map` 演化 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-updater.cc)：

```text
MapUpdater (deps/v8/src/objects/map-updater.cc)
  1. TryReconfigureToDataFieldInplace()
     └─ 属性/种类/位置不变 且 CanBeInPlaceChangedTo() 为真 -> 原地 GeneralizeField() -> 结束
  2. FindRootMap()
     └─ 沿 back_pointer 回溯至根 Map，校验原型与 ElementsKind
  3. FindTargetMap()
     └─ 从根 Map 沿既有过渡边匹配；若已有兼容更新 Map 则直接复用
  4. ConstructNewMap()
     └─ BuildDescriptorArray() 合并最宽表示与 FieldType
     └─ FindSplitMap() 定位分叉点 -> 对旧分支 DeprecateTransitionTree()
     └─ 分叉点出边已达 1536 -> Normalize("Normalize_CantHaveMoreTransitions")
     └─ 建新 Map 链，缓存 kMigrationTarget 供存量对象惰性 MigrateFastToFast
```

---

## 4. 字典退化全景：`delete` 的历史反转、空原型、展开运算符与 1020 硬上限

只要对象操作破坏了「属性单调增长且规模有限」的前提，V8 就调用 `JSObject::NormalizeProperties`（`deps/v8/src/objects/js-objects.cc:3906`），经 128 槽 `NormalizedMapCache`（`kMapCacheSize = 128`）取得字典 `Map`，再执行 `MigrateFastToSlow` 将全部属性搬入哈希表 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc) [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h) [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)。

![删属性、空原型与超限动态键各自通往字典退化](assets/02-hidden-classes-maps-descriptor-arrays/fig-07.svg)

### 4.1 `delete obj.x` 的 2024 年反转：删末属性也会退化为字典

2017–2023 年间，V8 确实为 `delete` 保留过一条著名特例：删中间属性（如对 `{a, b, c}` 执行 `delete obj.a`）会破坏前缀偏移而触发 `NormalizeProperties`，但删掉最后添加的属性（`delete obj.c`）可以沿 `Map` 的 `back_pointer` 回滚到父 `Map` `M2(a, b)`，保持快模式。

但在 2024 年 1 月 11 日，Toon Verwaest 提交了 V8 commit `389ea9be7d68`（`[runtime] Drop fast last-property deletion`，`chromium:1517354`），正式删掉了这条末属性快路径，提交理由明确指出它与其他优化交互不良且实际极少出现 [[26]](https://github.com/v8/v8/commit/389ea9be7d68bb189e16da79f6414edbd4f7594f)——原地回退 `Map` 同时清理 GC 写屏障槽位并撤销 `kConst` 常量假设，在并发 Maglev/TurboFan 架构下极易诱发类型假设漏洞。

查验 Node.js v26.15.1（V8 14.6.202.34）一手源码即可印证这一反转。首先，`TF_BUILTIN(DeleteProperty)`（`deps/v8/src/builtins/builtins-internal-gen.cc:935-940`）仅对字典 `Map` 走内联删除，快属性一律跳入 `Runtime::kDeleteProperty` [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-internal-gen.cc)；随后 `LookupIterator::Delete()`（`deps/v8/src/objects/lookup.cc:790-801`）无条件执行规范化 [[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/lookup.cc)：

```cpp
// deps/v8/src/objects/lookup.cc (Node.js v26.15.1 / V8 14.6.202.34)
PropertyNormalizationMode mode =
    is_prototype_map ? KEEP_INOBJECT_PROPERTIES : CLEAR_INOBJECT_PROPERTIES;

if (holder->HasFastProperties(isolate_)) {
  JSObject::NormalizeProperties(isolate_, Cast<JSObject>(holder), mode, 0,
                                "DeletingProperty");
  ReloadPropertyInformation<false>();
}
JSReceiver::DeleteNormalizedProperty(holder, dictionary_entry());
if (IsJSObject(*holder, isolate_)) {
  JSObject::ReoptimizeIfPrototype(Cast<JSObject>(holder));
}
```

结合本地 Node.js 26 `--allow-natives-syntax` 实测（`%HasFastProperties`），现行规则十分明确：对普通快模式对象执行 `delete`，只要目标键是自身存在且可配置的命名属性，**无论删除第 1 个还是最后 1 个属性**，都会立即退化为字典模式。此外，`MigrateFastToSlow`（`deps/v8/src/objects/js-objects.cc:3385`）在搬迁 12 属性对象时会额外加上 `NameDictionary::kInitialCapacity = 2`，按 14 个槽调用 `ComputeCapacity(14)` 向上取整出 32 桶字典（832 B）；删完 1 键后余 11 键，因 `DictionarySpecificDelete` 的缩容门限要求 `new_nof <= capacity >> 2` 且 `new_nof >= 16` [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-internal-gen.cc)，32 桶字典不会缩容，单次 `delete` 让对象永久停在 856 B。

### 4.2 `Object.create(null)` 与 `{ __proto__: null }`：出生即字典

`Map::GetObjectCreateMap`（`deps/v8/src/objects/map.cc:926-928`）对 `null` 原型做了直截了当的短路 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)：

```cpp
// deps/v8/src/objects/map.cc
if (IsNull(*prototype, isolate)) {
  return isolate->slow_object_with_null_prototype_map();
}
```

无论通过 `Object.create(null)` 还是 `{ __proto__: null, x: 1 }` 创建，对象从第 0 个属性起就持有 `is_dictionary_map == true` 的 `Map`。V8 假定把原型置空的业务意图是充当动态哈希映射，提前走字典可省去先过渡再退化的迁徙开销。工程上据此划线：需要动态增删外部键并免疫 `__proto__` 污染的映射表，选用标准 `new Map()`；固定结构的数据记录（DTO、请求上下文）使用普通 `class` 或字面量，不套 `Object.create(null)`。

### 4.3 动态键软上限、`{ ...a, ...b }` 与 `Object.assign` 分流、1020 硬上限

持续追加属性时，V8 对动态键与命名属性设置了两道不同门槛：

1. **动态键软上限 `Map::TooManyFastProperties`（`deps/v8/src/objects/map-inl.h:223-232`）** [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-inl.h)：仅在 `StoreOrigin::kMaybeKeyed`（如 `obj[key] = val`）、非原型对象且 `UnusedPropertyFields() == 0` 时检查，当对象外字段数 `external > max(v8_flags.fast_properties_soft_limit, GetInObjectProperties())` 时触发字典退化。`fast_properties_soft_limit` 默认值为 12。对空字面量 `{}`（4 对象内槽，`kFieldsAdded = 3`），第 1..4 键入内联槽，第 5..16 键把 `PropertyArray` 扩至 12 槽；写入第 17 键时 `external = 12`，`12 > 12` 为假，扩至 15 槽容纳第 17..19 键；写入 **第 20 个动态键** 时 `external = 15 > 12` 首次成立，触发 `NormalizeProperties`（已在 `calc/02.py` 与 Node.js 26 实测确认：19 键为 `true`，20 键为 `false`）。
2. **`{ ...a, ...b }` 与 `Object.assign` 源码分流（`deps/v8/src/objects/js-objects.cc:451-533`）** [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)：源对象为快模式时，`{ ...a }` 优先走 `CloneObjectIC` 侧步过渡或 `FastAssign` 维持快模式；若源对象已是字典模式且可枚举键数超过 1020，第 486 行直接预先规范化目标对象；当慢源对象键数在 20..1020 之间（如 30 键）时，`Object.assign({}, slow30)` 的 `use_set = true` 分支在第 519 行以 `StoreOrigin::kMaybeKeyed` 写入，会撞上 `TooManyFastProperties` 把目标一并拖入字典模式，而 `{ ...slow30 }` 的 `use_set = false` 分支调用 `CreateDataProperty` 暂时保住快模式——但若热循环内反复对异构键集执行 `{ ...a, ...b }`，仍会把父 `Map` 出边推至 `kMaxNumberOfTransitions = 1536` 上限而退化。
3. **命名属性硬上限 `kMaxNumberOfDescriptors = 1020`（`deps/v8/src/objects/property-details.h:247`）** [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)：受限于 10 位描述符索引（$`2^{10} - 4 = 1020`$），哪怕全用静态命名 `obj.p1 = ...`，写入第 1021 个属性时 `Map::CopyWithField` 返回空句柄，`TransitionToDataProperty` 强制执行 `Map::Normalize` [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)。

### 4.4 `NameDictionary` 与 `SwissNameDictionary` 内存与探测对照

核对 `deps/v8/BUILD.gn:381` 可确认：在 Node.js v26.15.1（V8 14.6.202.34）中，`v8_enable_swiss_name_dictionary` 默认仍为 `false` [[22]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/BUILD.gn)。生产 Node.js 进程默认运行的是传统 `NameDictionary`，`SwissNameDictionary` 仅作编译期可选实现保留在树中。

![传统三槽哈希表与可选 Swiss 字典的内存布局对照](assets/02-hidden-classes-maps-descriptor-arrays/fig-08.svg)

对照两者布局（`deps/v8/src/objects/dictionary.h`、`hash-table-inl.h` 与 `swiss-name-dictionary.h`） [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h) [[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/hash-table-inl.h) [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/swiss-name-dictionary.h)：

- **`NameDictionary`（默认启用）**：`FixedArray` 子类，采用开放寻址与二次探测（`NextProbe(last, number, size) = (last + number) & (size - 1)`）。头部固定 8 个 Tagged 槽（64 B 非压缩 / 32 B 压缩：2 槽 `FixedArray` 头 + 3 槽 `HashTableBase` + `kPrefixSize = 3` 前缀），每桶固定占 `kEntrySize = 3` 槽（`key`、`value`、`details`，24 B / 12 B），未用桶填 `undefined`，已删桶填 `the_hole`。容量由 `ComputeCapacity(n)` 先加 50% 冗余（$`n + \lfloor n/2 \rfloor`$）再向上取 2 的幂（最小 4），最大负载不超过 2/3；`Object.keys` 枚举需先抽取 23 位 `enumeration_index` 再排序。
- **`SwissNameDictionary`（编译期可选）**：借鉴 Abseil Swiss Table，将哈希表拆为数据表（每桶仅 `key`/`value` 2 槽）、控制字节表（每桶 1 字节存 7 位哈希指纹 `H2` 或空/删哨兵，末尾复制 `kGroupWidth` 字节消除环绕分支）与 1 字节 `PropertyDetailsTable`（由 `PropertyDetails::ToByte()` 压缩） [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h) [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/swiss-name-dictionary.h)。x64 SSE2 下 1 条指令并行匹配 16 字节（`Group::kWidth = 16`），最大负载提至 7/8，枚举顺序挪入独立 `ByteArray` Meta Table 实现 $`O(n)`$ 无排序遍历。即便如此，14 目标槽的 Swiss 字典含对象头仍占 384 B（主表 328 B + Meta 32 B + 头 24 B），是快模式内联（120 B）的 3.20 倍，且同样失去固定偏移 IC。

---

## 5. 典型故障与公开事故：Map 泄漏、形状分叉与 `delete` 引发的慢模式悬崖

### 5.1 【公开事故】Node.js v22 `RetainedMaps` 弱引用列表失控导致的 V8 `Map` 内存泄漏（2025）

- **时间与影响**：2025 年 3 月曝光于 Node.js v22.0.0–v22.14.x（`nodejs/node#57412`），长周期运行的服务进程在持续创建临时构造函数与弱集合时出现堆内存单调上涨，Heap Snapshot 中 `(system) > system / NativeContext > retained_maps :: system / WeakArrayList` 体积不断膨胀 [[27]](https://github.com/nodejs/node/issues/57412)。
- **源码根因**：V8 为每个 `NativeContext` 维护 `retained_maps` 弱引用列表（配合 `Map::bit_field3.is_in_retained_map_list`） [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.tq)，以每条 2 槽（`[Weak<Map>, age Smi]`）保活新生 `Map` 若干轮 GC。上游重构把追加方式改为批量写入（`maps.size() * 2`）后，旧的压缩守卫却仍停留在 `if (array->IsFull()) CompactRetainedMaps(*array);` [[28]](https://github.com/nodejs/node/commit/4a852ba11b5e86abf78c47fcc0d067f89a7a284a)。批量写入时 `length` 几乎从未恰好等于 `capacity`，而是直接越过容量上限跳过压缩、触发 `WeakArrayList::EnsureSpace` 不断扩容，导致大量已被 GC 清空的死弱引用槽长期堆积。
- **修复与启示**：V8 commit `c172ffc5bf54`（Choongwoo Han，2025-03-06，经 Node.js PR `#57437` / commit `4a852ba11b` 移植进 v22.15.0）将守卫改为 `if (array->length() + new_maps_size > array->capacity()) CompactRetainedMaps(*array);` [[28]](https://github.com/nodejs/node/commit/4a852ba11b5e86abf78c47fcc0d067f89a7a284a)。排查「业务对象浅堆稳定但老生代缓涨」的泄漏时，除了查业务闭包，还需展开 `NativeContext > retained_maps` 与 `system / Map` 计数。

### 5.2 【公开事故】Fastify `decorateRequest`/`decorateReply` 条件赋值引发的 `Map` 形状分叉（2021）

- **时间与影响**：2021 年 9 月由社区在 `fastify/fastify#3316` 提出并经 PR `#3317` 修复，涉及高并发 HTTP 框架最核心的 `Request` 与 `Reply` 对象 [[29]](https://github.com/fastify/fastify/pull/3317)。
- **源码根因**：Fastify 早期建议用 `fastify.decorateRequest('user', '')` 把属性挂到 `Request.prototype` 上，再于 `preHandler` 钩子中按需赋值。当鉴权钩子按条件执行 `if (condition) { req.user = 'Bob Dylan' }` 时，命中条件的请求沿过渡树长出包含自有属性 `user` 的新 `Map`，未命中条件的请求则留在初始 `Map`（靠原型继承 `user`）。一旦接入多个条件装饰器，进入路由处理器的 `Request` 形状按 $`2^k`$ 裂变，迅速越过 4 槽多态 IC 上限，将所有热读取点推向超态。
- **修复与启示**：Fastify PR `#3317`（`Enforce the same shapes`）在 `lib/request.js` 与 `lib/reply.js` 中将所有装饰属性收集到 `Request.props` / `Reply.props`，在实例构造器 `buildRegularRequest` / `buildReply` 内统一预初始化 `this[props[i]] = null`，并新增 `test/same-shape.test.js` 用 `--allow-natives-syntax` 下的 `%HaveSameMap(request, req)` 写入 CI 回归门禁 [[29]](https://github.com/fastify/fastify/pull/3317)。原型默认值无法替代实例构造期对自有字段的统一占位。

### 5.3 【公开事故】TanStack Start 服务端渲染热路径 `delete` 触发字典退化与方法 CPU 回落（2026）

- **时间与影响**：2026 年 3 月 17 日，TanStack 团队（Manuel Schiller、Florian Pellet）发布 SSR 性能优化剖析报告，通过 20 余个 PR 将 `links-100` 基准（100 并发、30 s）的吞吐从 427 req/s 推升至 2,357 req/s、平均延迟从 424 ms 压至 43 ms、p99 延迟从 6,558 ms 降至 928 ms；在 Matteo Collina 的独立复测中，持续负载成功率从 75.52% 升至 100%，吞吐从 477 req/s 升至 1,041 req/s [[30]](https://tanstack.com/blog/tanstack-start-5x-ssr-throughput)。
- **源码根因**：在报告第 4 项发现（*Finding 4: `delete` can be expensive*，PR `#6456`、`#6515`）中，CPU 火焰图显示 `startViewTransition` 自身（self-time）独占约 400 ms，根源正是其中一句 `delete this.shouldViewTransition`。在 2024 年 V8 移除末属性快速删除之后 [[26]](https://github.com/v8/v8/commit/389ea9be7d68bb189e16da79f6414edbd4f7594f)，这句 `delete` 直接将路由器实例推进 `NormalizeProperties` 字典模式，破坏周边 `this.*` 内联缓存并触发 JIT 去优化。
- **修复与启示**：将该行改为 `this.shouldViewTransition = undefined` 后，`startViewTransition` 总 CPU 耗时下降超过 50%，约 400 ms 的热点 self-time 近乎消失 [[30]](https://tanstack.com/blog/tanstack-start-5x-ssr-throughput)。确实需要剔除某键再对外输出时，采用对象剩余解构 `const { secret, ...safe } = obj` 生成定形新对象，而不在热实例上调用 `delete`。

### 5.4 【示意】百万级请求上下文对象：从快模式内联槽到 `delete` 字典退化的堆与寻址量化算例

以下为按机制构造的示意场景，数字为算例，全部字节数均按 Node.js v26.15.1（默认 64 位非压缩指针 $`k_{\text{tagged}} = 8\text{ B}`$）真实布局公式由 `calc/02.py` 复算输出。

设某长连接网关进程内同时驻留 1,000,000 个请求上下文对象 `ReqContext`，每个对象承载 12 个命名属性（`reqId`、`traceId`、`tenant`、`method`、`path`、`status`、`startNs`、`authUser`、`region`、`retries`、`flags`、`debugTag`），仅计对象壳与属性存储结构（不含属性值自身堆对象）：

- **方案 A（构造函数内联，Slack Tracking 后）**：12 字段按固定顺序在构造函数初始化。前 7 次宽裕构造占 $`24 + 20 \times 8 = 184\text{ B}`$，第 7 次后回收 8 个冗余槽，后续实例每个占 $`24 + 12 \times 8 = 120\text{ B}`$。100 万对象总计 120.00 MB（114.44 MiB），全进程共享 1 个 72 B `Map` 与 1 份 320 B `DescriptorArray`，字段读取 0 次额外跳转，单态 IC 稳定生效。
- **方案 B（`{}` 字面量溢出至 `PropertyArray`）**：4 槽内联（56 B）+ 8 槽溢出（`PropertyArray` 经 3 → 6 → 9 扩容，最终 88 B），单对象 144 B（1.20× 基线），100 万对象占 144.00 MB（137.33 MiB），后 8 字段多 1 跳且构造期多丢弃 104 B/对象短命数组。
- **方案 C1（快对象执行一次 `delete ctx.debugTag`）**：即便 `debugTag` 是最后添加的第 12 个属性，`LookupIterator::Delete` → `MigrateFastToSlow` 仍清零内联槽并按 $`12 + 2 = 14`$ 请求字典容量，经 `ComputeCapacity(14)` 分配出 32 桶 `NameDictionary`（$`64 + 32 \times 24 = 832\text{ B}`$）。单对象飙升至 856 B（7.13× 基线），100 万对象吞掉 856.00 MB（816.35 MiB）——单句删除 1 个调试字段凭空多出 736.00 MB（701.90 MiB）老生代占用，同时击穿全部下游固定偏移 IC。
- **方案 C2（`Object.create(null)` 直接写 11 键）**：出生即字典，`ComputeCapacity(11) = 16` 桶（448 B），单对象 472 B（3.93× 基线），100 万对象占 472.00 MB（450.13 MiB），同样丧失固定偏移 IC。
- **方案 D（编译期开启 `SwissNameDictionary` 对照）**：14 目标槽落到 16 桶（7/8 负载），主表 328 B + 独立 Meta `ByteArray` 32 B + 对象头 24 B = 384 B（3.20× 基线），100 万对象占 384.00 MB（366.21 MiB），空间和延迟仍明显劣于快模式。

![删一属性让百万对象堆从 120 扩至 856 MB](assets/02-hidden-classes-maps-descriptor-arrays/fig-09.svg)

---

## 6. 生产排障与代码治理 Runbook（12 条可核验清单）

- [ ] **用 `%HasFastProperties` 校验核心 DTO 处于快模式**：在本地或 CI 中运行 `node --allow-natives-syntax -e 'console.log(%HasFastProperties(makeDto()))'`，确认热对象输出 `true`，并确保该调试标志不流入生产启动脚本。
- [ ] **用 `%HaveSameMap` 为核心请求/响应对象建立形状回归测试**：参照 Fastify PR `#3317`，对条件分支命中与未命中生成的两个实例断言 `%HaveSameMap(a, b) === true`，在合并前拦截隐式 `Map` 分叉。
- [ ] **用 `--trace-maps` 抓取 `Normalize` 与 `Deprecate` 根因**：在压测复现环境运行 `node --trace-maps app.js > maps.log`，检索 `DeletingProperty`、`TooManyFastProperties`、`Normalize_CantHaveMoreTransitions` 等确切原因串。
- [ ] **用 `--trace-generalization` 定位 `kSmi → kDouble` 弃用点**：筛选日志里的 `s{...}->d{...}` 记录与调用栈，将同时承载整数与小数的字段在构造期以浮点初值定型，避免存量实例触发弃用与盒装迁移。
- [ ] **用 `--trace-deopt` 核查 `kConst → kMutable` 与 `Map` 失效引起的去优化**：检查日志中 `wrong map`、`field-constness` 或 `transition` 依赖组触发的 `Lazy Deopt`，识别初始化很久之后才被覆写的伪常量属性。
- [ ] **全仓扫描热路径 `delete` 运算符**：执行 `grep -rn '\bdelete\s' src/` 盘点中间件、路由与序列化代码，可容忍 `undefined` 时改为 `obj.field = undefined`，需剔除键名时改用对象剩余解构或白名单定形构造。
- [ ] **厘清 `Object.create(null)` 与 `new Map()` 的分工**：凡用作动态外部键值表、频繁增删的场景统一迁往 `new Map()`；凡作固定结构数据记录的场景改回普通 `class` 或标准对象字面量。
- [ ] **排查空对象 `{}` 动态键聚合是否触碰 20 键软上限**：审阅循环中 `acc[dynamicKey] = val` 聚合代码，键数可能达到 20 时直接换用 `new Map()`，避免在 20 键处经历一次快转慢搬迁。
- [ ] **治理热循环内的 `{ ...a, ...b }` 与 `Object.assign` 组合爆炸**：统一基础字段顺序并用 `null`/`undefined` 对齐可选字段，防止单父 `Map` 出边逼近 `kMaxNumberOfTransitions = 1536` 或经 `Object.assign` 把慢源对象传染给目标。
- [ ] **在构造函数内按固定顺序一次初始化全部字段**：移除构造器中的条件属性挂载 `if (cond) this.x = v`，使 Slack Tracking 在第 7 次构造后精准缩容，并将高频实例字段数控制在 252 个对象内槽（及 1020 硬上限）以内。
- [ ] **借 Heap Snapshot 对比排查 `system / Map` 与 `retained_maps` 泄漏**：对比间隔 1–6 小时的两份快照，核查 `system / Map`、`DescriptorArray`、`TransitionArray` 及 `NativeContext > retained_maps` 的 `# Delta` 是否净增；Node.js v22.0–v22.14 环境核对是否已升至含 `4a852ba11b` 修复的 v22.15+ 或 v26 LTS。
- [ ] **按 Retained Size 排行筛查 `system / NameDictionary` 异常占比**：在 Heap Snapshot 中搜索 `NameDictionary`，沿 Retainers 链回溯被意外打入慢模式的业务对象，结合 `calc/02.py` 评估切回快模式后可回收的堆空间。

---

## 延伸阅读

- **本卷上下游**：上一篇 [JS-01｜Tagged Pointer、Smi 编码、HeapNumber 与 4 GiB 指针压缩](./01-tagged-pointers-smi-pointer-compression.md) 拆解了 `kTaggedSize`、`Smi` 位编码与 `HeapNumber` 盒装底座；下一篇 [JS-03｜Elements Kinds 格退化、稀疏数组、TypedArray 与 ArrayBuffer 堆外内存](./03-elements-kinds-arrays-typedarrays.md) 将沿着 `JSObject.elements` 拆解整数索引元素的 22+ 种单向格；后续 [JS-07｜Inline Cache（IC）状态机](./07-inline-caches-ic-polymorphic-megamorphic.md) 与 [JS-10｜推测性优化与 Deoptimization](./10-deoptimization-osr-bailouts-speculation.md) 将衔接单态/多态/超态 IC 与 `DependentCode` 去优化机制。
- **兄弟书横向对照**：静态编译期结构体布局可对照 [《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/) 与 [《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)；另一大动态语言的 Key-Sharing Dict 与属性缓存可对照 [《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)；内存分页与运行时排障可延伸阅读 [《SRE-Runtime》](https://zyaochen.github.io/sre-runtime/) 与 [《SRE-System》](https://zyaochen.github.io/sre-system/)。

---

## 参考文献

[1] Node.js / V8 Team. deps/v8/src/objects/map.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.tq)

[2] Node.js / V8 Team. deps/v8/src/objects/map.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.h)

[3] Node.js / V8 Team. deps/v8/src/objects/map.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map.cc)

[4] Node.js / V8 Team. deps/v8/src/objects/map-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-inl.h)

[5] Node.js / V8 Team. deps/v8/src/objects/map-updater.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-updater.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/map-updater.cc)

[6] Node.js / V8 Team. deps/v8/src/objects/descriptor-array.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array.tq)

[7] Node.js / V8 Team. deps/v8/src/objects/descriptor-array.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array.h)

[8] Node.js / V8 Team. deps/v8/src/objects/descriptor-array-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/descriptor-array-inl.h)

[9] Node.js / V8 Team. deps/v8/src/objects/transitions.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/transitions.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/transitions.h)

[10] Node.js / V8 Team. deps/v8/src/objects/property-details.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-details.h)

[11] Node.js / V8 Team. deps/v8/src/objects/js-objects.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.tq)

[12] Node.js / V8 Team. deps/v8/src/objects/js-objects.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.h)

[13] Node.js / V8 Team. deps/v8/src/objects/js-objects.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-objects.cc)

[14] Node.js / V8 Team. deps/v8/src/objects/property-array.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-array.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/property-array.h)

[15] Node.js / V8 Team. deps/v8/src/objects/field-index-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/field-index-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/field-index-inl.h)

[16] Node.js / V8 Team. deps/v8/src/objects/js-function.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-function.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-function.cc)

[17] Node.js / V8 Team. deps/v8/src/objects/dictionary.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/dictionary.h)

[18] Node.js / V8 Team. deps/v8/src/objects/hash-table-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/hash-table-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/hash-table-inl.h)

[19] Node.js / V8 Team. deps/v8/src/objects/swiss-name-dictionary.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/swiss-name-dictionary.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/swiss-name-dictionary.h)

[20] Node.js / V8 Team. deps/v8/src/objects/lookup.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/lookup.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/lookup.cc)

[21] Node.js / V8 Team. deps/v8/src/builtins/builtins-internal-gen.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-internal-gen.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/builtins/builtins-internal-gen.cc)

[22] Node.js / V8 Team. deps/v8/BUILD.gn (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/BUILD.gn](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/BUILD.gn)

[23] Node.js Project. common.gypi (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/common.gypi](https://github.com/nodejs/node/blob/v26.15.1/common.gypi)

[24] V8 Team. Fast properties in V8 (2017) [https://v8.dev/blog/fast-properties](https://v8.dev/blog/fast-properties)

[25] V8 Team. Slack tracking in V8 (2020) [https://v8.dev/blog/slack-tracking](https://v8.dev/blog/slack-tracking)

[26] Toon Verwaest (V8). [runtime] Drop fast last-property deletion — commit 389ea9be7d68 (2024) [https://github.com/v8/v8/commit/389ea9be7d68bb189e16da79f6414edbd4f7594f](https://github.com/v8/v8/commit/389ea9be7d68bb189e16da79f6414edbd4f7594f)

[27] Node.js Project. Issue #57412: Memory leak due to increasing RetainedMaps size in V8 (2025) [https://github.com/nodejs/node/issues/57412](https://github.com/nodejs/node/issues/57412)

[28] Node.js / V8 Team. Commit 4a852ba11b: Compact retained maps array more often (2025) [https://github.com/nodejs/node/commit/4a852ba11b5e86abf78c47fcc0d067f89a7a284a](https://github.com/nodejs/node/commit/4a852ba11b5e86abf78c47fcc0d067f89a7a284a)

[29] Fastify Project. Pull Request #3317: Enforce the same shapes (2021) [https://github.com/fastify/fastify/pull/3317](https://github.com/fastify/fastify/pull/3317)

[30] Manuel Schiller & Florian Pellet (TanStack). 5x SSR Throughput: Profiling SSR Hot Paths in TanStack Start (2026) [https://tanstack.com/blog/tanstack-start-5x-ssr-throughput](https://tanstack.com/blog/tanstack-start-5x-ssr-throughput)

上一篇：[JS-01｜值表示、对象模型与内存布局｜Tagged Pointer、Smi 编码、HeapNumber 与 4 GiB 指针压缩](./01-tagged-pointers-smi-pointer-compression.md) · [目录](./README.md) · 下一篇：[JS-03｜值表示、对象模型与内存布局｜Elements Kinds 格退化、稀疏数组、TypedArray 与 ArrayBuffer 堆外内存](./03-elements-kinds-arrays-typedarrays.md)
