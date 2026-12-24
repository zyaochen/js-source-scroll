# JS-05｜解析、Ignition 字节码与内联缓存｜扫描器、懒解析（PreParser）、词法作用域与 Context 闭包逃逸

> JavaScript 源码在进入 Ignition 解释器之前，先后穿越词法扫描、急切/懒解析双轨分流、词法作用域消解与堆上下文分配四道关卡。V8 14.6（Node.js v26.15.1）以 512 码元字符缓冲、四槽 Token 前瞻环和 52 词完美哈希压低扫描开销，以 CRTP 共用语法的 `PreParser` 配合每变量 2 bit 的 `PreparseData` 与 6 轮 Major GC 字节码刷清躲开启动期冷函数浪费，再借 `Scope::Lookup` 与 `AllocateVariablesRecursively` 将跨函数引用的变量提拔到堆上 `Context` 对象；然而「单个词法作用域只建一份共享 `Context`」这一省内存设计，会在兄弟闭包、`WeakRef` 包装器乃至直接 `eval` 场景下酿成数万倍保留放大的隐蔽内存泄漏。

## 导读 · 先给结论

浏览器首屏加载与 Node.js 服务端冷启动中，源码解析与编译常占启动总耗时的两成以上；而在长驻服务端进程与单页应用里，闭包引起的堆滞留又是仅次于全局缓存的高发 OOM 根因。这两类工程难题在 V8 源码里共用同一条前端管线：`Scanner` → `Parser` / `PreParser` → `Scope` 分配 → `Context` 与 `SharedFunctionInfo` 生命周期。基于 Node.js v26.15.1 LTS（commit `941629326e`，内置 V8 14.6.202.34，默认 64 位非压缩指针 $`k_{\text{tagged}} = 8\text{ B}`$、关闭 V8 Sandbox）一手源码拆解与 `calc/05.py` 复算，核心结论如下：

- **词法扫描靠「单字符前瞻 + 四槽 Token 环 + 完美关键字哈希」消灭回溯**：`BufferedCharacterStream` 以 `kBufferSize = 512` 个 UTF-16 码元（1,024 B）为块批量供数，`Scanner` 仅保留 `kCharacterLookaheadBufferSize = 1` 的字符前瞻 `c0_`，同时以 `token_storage_[4]`（`current_`、`next_`、`next_next_`、`next_next_next_`）四槽环形窗应对 `async x =>` 等多步文法歧义，并用 gperf 生成的 `PerfectKeywordHash`（52 个关键字、长度区间 2..10、最大哈希值 64、128 槽掩码表）单次查表完成关键字分类。
- **双轨懒解析以每变量 2 bit 的 `PreparseData` 规避重复预解析，再靠 6 轮 GC 刷清回收冷字节码**：`Parser` 与 `PreParser` 通过 CRTP 基类 `ParserBase<Impl>` 共用同一套递归下降语法；冷函数在临时 `preparser_zone_` 内预解析完毕即释放，不建 AST，只向堆上 `PreparseData` 写入每变量 2 bit（`maybe_assigned` 与 `has_forced_context_allocation`）。外层已有 `ConsumedPreparseData` 时，`SkipFunction` 直接 `SeekForward(end_position - 1)` 零重扫跳过。在 10,000 函数、80% 启动冷函数的包里，前端内存从 9.77 MiB 压低至 2.14 MiB（节省 78.1%）；函数编译后历经 `bytecode_old_age = 6` 轮 Major GC 未再执行，`FlushBytecodeFromSFI` 便回收 `BytecodeArray` 退回未编译态。
- **PIFE 启发式与显式编译提示决定急切编译边界**：V8 将 `(function(){})`、`(async function(){})`、`((x)=>x)` 与 `!function(){}` 识别为 PIFE，触发 `set_next_function_is_likely_called()` 急切编译；V8 14.6 还借 `Scanner::TryToParseMagicComment` 解析 `//# allFunctionsCalledOnLoad` 与 VLQ-Base64 编码的 `//# functionsCalledOnLoad=...`，使核心启动脚本在后台线程完成急切编译。
- **变量逃逸以「跨函数边界」与「直接 `eval`」为硬开关，且同层所有闭包共享唯一 `Context`**：`Scope::Lookup` 跨过任意 `FUNCTION_SCOPE` 即调用 `ForceContextAllocation()`；`MustAllocateInContext` 在遇 `catch`、顶层词法变量、强迫逃逸或 `inner_scope_calls_eval()` 时将变量迁入堆上 `Context`（64 位非压缩常规头 32 B、含 `EXTENSION_INDEX` 扩展头 40 B，每捕获 1 槽增 8 B；槽数不超过 `function_context_cells_max_size = 2` 时可启用 40 B `ContextCell`）。同一作用域下所有 `JSFunction`（箭头函数 56 B、常规函数 64 B）的 `context` 字段均指向这同一份 `Context`，单个存活闭包即可连带钉死兄弟闭包引用的大对象、串联历史帧，甚至击穿 `WeakRef` 与 `FinalizationRegistry`。

![扫描与懒解析压低启动耗时而共享上下文引爆闭包泄漏](assets/05-scanner-parser-preparser-scopes-closures/fig-01.svg)

| 章节 | 核心问题 | 关键源码定位（`nodejs/node@v26.15.1`） |
|---|---|---|
| 第 1 章 | `Utf16CharacterStream`、`Scanner` 四槽前瞻环、`PerfectKeywordHash` 与魔法注释解析 | `scanner.h`、`scanner.cc`、`scanner-character-streams.cc`、`keywords-gen.h` |
| 第 2 章 | `ParserBase<Impl>` CRTP 双轨、`ParseFunctionLiteral` / `SkipFunction`、`PreparseData` 位压缩与 Bytecode Flushing | `parser-base.h`、`parser.cc`、`preparser.cc`、`preparse-data.cc`、`shared-function-info.{tq,cc}`、`mark-compact.cc` |
| 第 3 章 | `ScopeType` 与 `VariableMode`、`Scope::Lookup` 逃逸判定、`AllocateVariablesRecursively`、`Context` 与 `ContextCell` 布局 | `globals.h`、`variables.h`、`scopes.{h,cc}`、`contexts.{tq,h}`、`scope-info.tq`、`js-function.tq` |
| 第 4 章 | 单 `Context` 共享语义、兄弟闭包连带保活、`WeakRef` 失效机理与直接 `eval` 全作用域逃逸 | `scopes.cc`、`contexts.h`、`js-function.tq`、`flag-definitions.h` |
| 第 5 章 | 3 起公开事故（Meteor Spark、LiveKit `WeakRef` 击穿、Module Federation 直接 `eval`）与量化算例 | `meteor#1157`、`49e98134fd`、`client-sdk-js#2008`、`#2222`、`module-federation#5030`、`calc/05.py` |
| 第 6 章 | 12 条生产启动解析优化与闭包上下文泄漏排障 Runbook | `--log-function-events`、`--print-scopes`、Heap Snapshot `Context` 追踪、工厂函数外提与 `vm.Script` 治理 |

---

## 1. 词法扫描器（Scanner）：字符流缓冲、四槽前瞻环与完美关键字哈希

### 1.1 异构源码输入与 `Utf16CharacterStream` 512 码元缓冲

JavaScript 源码进入 V8 时形态各异：网络层按块递送 UTF-8 字节流，Node.js 读盘或执行 `vm.Script` 时则持有堆内 `SeqOneByteString` / `SeqTwoByteString` 或堆外 `ExternalString`。ECMAScript 规范将一切位置偏移与语法边界定义在 UTF-16 码元序列之上；若扫描前先把数兆源码整体转码成扁平 UTF-16 数组，既翻倍冷启动内存峰值，又阻断流式解析与网络下载重叠。

V8 将编码适配下沉至 `Utf16CharacterStream`，使上层 `Scanner` 只面对单调前进的 UTF-16 游标 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.h)。2019 年扫描器重构通过消除热循环虚调用、收紧空白/注释跳过与关键字查表，将单 Token 扫描提速约 1.4 倍、字符串扫描提速约 1.3 倍、多行注释扫描提速约 2.1 倍、标识符扫描提速 1.2 至 1.5 倍 [[22]](https://v8.dev/blog/scanner)。在 `scanner-character-streams.cc` 中，字符流按源码连续性与驻留位置拆为两套模板和四类字节源 [[3]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner-character-streams.cc)：

- **四类底层字节源**：`OnHeapStream`（堆内串）、`ExternalStringStream`（宿主堆外串）、`ChunkedStream`（网络分片流）与 `TestingStream`。
- **零拷贝直读（`UnbufferedCharacterStream`）**：当底层已是连续 UTF-16 只读内存时，直接将 `buffer_cursor_` 与 `buffer_end_` 指向原内存区间，零中间拷贝。
- **固定块转码缓冲（`BufferedCharacterStream`）**：面对需拓宽或解码的 Latin-1 / UTF-8 源，内联固定数组 `base::uc16 buffer_[kBufferSize]`，其中 `kBufferSize = 512`（1,024 B，刚好驻留 L1 数据缓存热区）。扫描热循环仅做指针比较与自增，每越过 512 码元才调用一次虚函数 `ReadBlock()` 批量续填。
- **GC 防护与并行克隆**：堆内可移动串经 `RelocatingCharacterStream` 在安全点后重算指针；支持只读克隆（`can_be_cloned_for_parallel_access()`）的流可交由后台线程并行编译，且 `flag-definitions.h` 默认启用 `lazy_streaming = true` [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。

### 1.2 单字符前瞻 `c0_` 与四槽 `TokenDesc` 环形窗

`Scanner` 对前瞻窗口的约束极为克制 [[1]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.h)：

1. **字符级前瞻锁死为 1**：`kCharacterLookaheadBufferSize = 1` 由 `static_assert` 写死，`Init()` 仅预读一个字符 `c0_`，源码当前精确位置恒为 `source_->pos() - 1`。多字符运算符（`>>>=`、`**=`、`?.`）在 `ScanSingleToken()` 内直接推进，无需字符回退栈。
2. **Token 级前瞻采用 4 槽指针轮转**：ECMAScript 并非纯粹 LL(1)——解析 `async x => x + 1` 时，停在 `async` 处需向后偷看 `next_`（标识符）与 `next_next_`（`Token::kArrow`），并核验 `after_line_terminator` 是否存在非法换行；自动分号插入（ASI）与 `let [` 歧义同理。`Scanner` 在对象内联四个 `TokenDesc`（`token_storage_[4]`），每槽保存 `location`、`token`、`literal_chars`、`raw_literal_chars`、`number_kind`、`smi_value` 与 `after_line_terminator`，由四根指针 `current_`、`next_`、`next_next_`、`next_next_next_` 轮转指向：

```text
Scanner 双层滑动窗（deps/v8/src/parsing/scanner.h & scanner-character-streams.cc）

  [Utf16CharacterStream]
   buffer_[512] (1,024 B) ──► buffer_cursor_ ──► c0_ (1 字符前瞻, pos - 1)
                                                   │
                                        ScanSingleToken()
                                                   ▼
  token_storage_[4] 环形槽（零堆分配，Next() 仅轮转四根指针）：
   ┌──────────┐   ┌──────────┐   ┌────────────┐   ┌─────────────────┐
   │ current_ │──►│  next_   │──►│ next_next_ │──►│ next_next_next_ │
   │ 已消费词 │   │ peek()   │   │ PeekAhead()│   │ PeekAheadAhead()│
   └──────────┘   └──────────┘   └────────────┘   └─────────────────┘
```

每次 `Next()` 仅循环交换四根指针、复用旧 `current_` 中的 `LiteralBuffer` 向量，避免热路径拷贝与堆分配。需要回退或跳过函数体时，`Scanner::BookmarkScope` 记录流位置以便回溯，`SeekForward(end_position - 1)` 则直接将字符流快进到函数右括号前并清空前瞻槽 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.cc) [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser.cc)。

### 1.3 52 词 `PerfectKeywordHash`、`AstRawString` 与编译提示魔法注释

在 `keywords-gen.h` 中，V8 以 `gperf -m100` 离线生成无冲突完美哈希表 `PerfectKeywordHash`：收录 `TOTAL_KEYWORDS = 52` 个关键字，长度区间 `[MIN_WORD_LENGTH = 2, MAX_WORD_LENGTH = 10]`，`MAX_HASH_VALUE = 64`，查表用 `Hash(str, len) & 0x7f` 索引 128 槽数组 [[4]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/keywords-gen.h)：

```cpp
// deps/v8/src/parsing/keywords-gen.h (Node.js v26.15.1 / V8 14.6)
inline Token::Value PerfectKeywordHash::GetToken(const char* str, int len) {
  if (base::IsInRange(len, MIN_WORD_LENGTH, MAX_WORD_LENGTH)) {
    unsigned int key = Hash(str, len) & 0x7f;
    if (len == kPerfectKeywordLengthTable[key]) {
      const char* s = kPerfectKeywordHashTable[key].name;
      while (*s != 0) {
        if (*s++ != *str++) return Token::kIdentifier;
      }
      return kPerfectKeywordHashTable[key].value;
    }
  }
  return Token::kIdentifier;
}
```

压缩产物中高频出现的单字符变量（`a`、`e`、`t`）在第一行范围判断即短路返回 `Token::kIdentifier`；其余普通标识符大多在 128 B 长度表比对阶段淘汰，省去逐字节比较。标识符识别后先在解析 `Zone` 内经 `AstValueFactory` 去重为 `AstRawString`，留待主线程编译期再集中内化进堆内 `StringTable`，避免后台线程争抢堆锁（V8 v7.4 剔除 `PreParser` 对对象属性名的冗余去重后，流式解析速度提升 10.5% [[24]](https://v8.dev/blog/v8-release-74)）。

此外，单行注释 `//` 后紧跟 `#` 或 `@` 时，`Scanner::TryToParseMagicComment` 解析五类工程指令 [[2]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.cc)：`sourceURL`、`sourceMappingURL`、`debugId`，以及两类显式编译提示——出现在脚本首个非注释词法前（`!saw_non_comment_`）且无 `=` 的 `//# allFunctionsCalledOnLoad`（置位 `saw_magic_comment_compile_hints_all_`），以及经 `ProcessPerFunctionCompileHints` 做 VLQ-Base64 相对偏移解码的函数级 `//# functionsCalledOnLoad=<VLQ>` [[25]](https://v8.dev/blog/explicit-compile-hints)。

![扫描器凭四槽环与完美哈希零回溯切分源码词法](assets/05-scanner-parser-preparser-scopes-closures/fig-02.svg)

---

## 2. 双轨解析器（Parser vs PreParser）、`PreparseData` 与 Bytecode Flushing

### 2.1 CRTP 双轨设计：为何既不能全量急切，也不能粗暴数括号跳过

大型前端与 Node.js 包加载后的前几百毫秒内，通常仅有约 20% 的函数被真正调用，其余 80% 属于冷分支。若全部急切建 AST 并生成字节码，启动 CPU 与堆空间将被无谓吞噬。可 ECMAScript 规范又禁止用大括号配对粗暴跳过冷函数，因为引擎在首次加载时仍需同步完成三件事 [[23]](https://v8.dev/blog/preparser)：抛出早期语法错误（Early Errors，如重复 `let` 或严格模式非法标识符）、识别冷函数体对外部局部变量的引用以提前决定外层变量是否逃逸入堆，以及提取函数起止偏移、`function.length`、语言模式与 `super` 使用标记。

V8 采用双轨解析破题：`Parser` 构建完整 AST 供 Ignition 生成字节码；`PreParser` 轻扫冷函数，不建 AST 节点却跑完语法校验与作用域逃逸分析。为了防止两套解析器行为漂移，`parser-base.h` 用 C++ CRTP 模板 `template <typename Impl> class ParserBase` 让 `Parser` 与 `PreParser` 共享同一份递归下降语法实现——前者的 `ExpressionT`/`StatementT` 是堆区 AST 节点指针，后者的对应类型仅是几位栈上标记，内联后几乎零分配 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser-base.h) [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparser.cc)。

### 2.2 `ParseFunctionLiteral`、PIFE 启发式与显式编译提示演进

每遇到函数定义，`Parser::ParseFunctionLiteral` 依据五类信号计算 `eager_compile_hint` [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser.cc)：

```cpp
// deps/v8/src/parsing/parser.cc (L2808-2816, V8 14.6)
FunctionLiteral::EagerCompileHint eager_compile_hint =
    function_state_->next_function_is_likely_called() || is_wrapped ||
            params_need_validation ||
            (info()->flags().compile_hints_magic_enabled() &&
             scanner()->SawMagicCommentCompileHintsAll()) ||
            (info()->flags().compile_hints_per_function_magic_enabled() &&
             scanner()->HasPerFunctionCompileHint(compile_hint_position))
        ? FunctionLiteral::kShouldEagerCompile
        : default_eager_compile_hint();
```

随后结合宿主注入的 `GetEmbedderCompileHint` 以及后台任务分派条件（`can_post_parallel_task`），决定 `should_preparse = can_preparse && (is_lazy || should_post_parallel_task)`——即便顶层急切函数允许后台并行编译，主线程也会先轻扫跳过边界再派发给工作线程并发编译，免得阻塞后续扫描。

上述信号中与源码写法最相关的是 `next_function_is_likely_called()`，即 V8 称作 PIFE（Possibly-Invoked Function Expression）的启发式。在 `parser-base.h` 中，只要未开启 `--max-lazy` [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)，两类语法会提前点亮该标记 [[5]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser-base.h)：

1. **左括号紧随函数或箭头函数**：`ParsePrimaryExpression` 消费 `(` 后见 `function` 或 `async function` 即调用 `set_next_function_is_likely_called()`；括号包裹的箭头函数 `((x) => ...)` 则借 `position_after_last_primary_expression_open_parenthesis_ == beg_pos` 置位 `could_be_immediately_invoked`。
2. **一元非号紧随函数**：`ParseUnaryOrPrefixExpression` 消费 `!` 后见 `function` 同样置位，专门兼容 UglifyJS 等压缩器将 `(function(){})()` 改写为 `!function(){}()` 的惯例 [[23]](https://v8.dev/blog/preparser)。

这条启发式见证了前端构建与引擎十年的协同演进：2016 年社区借助 `optimize-js` 在压缩后反手给模块工厂和回调强套括号，弥补老版本 V8 懒解析慢与双重解析的短板；到 2019 年 V8 v7.5 凭借扫描器提速和 `PreparseData` 让默认懒解析反超「旧 V8 + `optimize-js`」，滥加括号反倒会把冷函数拖入急切编译浪费内存，`optimize-js` 随之停止维护 [[23]](https://v8.dev/blog/preparser)。到 2025 年 Chrome 136 起，V8 推出显式编译提示 `//# allFunctionsCalledOnLoad`（V8 14.6 已同步实现函数级 `//# functionsCalledOnLoad`）：在 20 个流行网页的实测中，17 个页面取得改善，前台解析与编译耗时平均减少 630 ms，因为核心脚本的急切编译得以在后台流式线程与网络下载并行完成，避开主线程按需重解析 [[25]](https://v8.dev/blog/explicit-compile-hints)。

![解析器按启发式与编译提示将函数分流至急切或懒解析](assets/05-scanner-parser-preparser-scopes-closures/fig-03.svg)

### 2.3 `SkipFunction`、`PreparseData` 2-bit 压缩与 $`O(1)`$ `SeekForward`

走懒解析路径时，`ParseFunctionLiteral` 在独立临时池 `&preparser_zone_` 上创建 `DeclarationScope` 并进入 `Parser::SkipFunction` [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser.cc)，内部按是否已有父级预解析缓存分叉为快慢两条路径：

- **首次预解析（慢路径）**：调用 `reusable_preparser()->PreParseFunction(...)`，开启 `PreparseDataBuilder::DataGatheringScope`，在不建 AST 的情况下扫完参数表与函数体，将作用域标志与变量分配数据序列化进堆对象 `PreparseData`，再把未消解的外部变量名迁回外层主 Zone 并整块清空 `&preparser_zone_` [[7]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparser.cc) [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparse-data.cc)。
- **二次跳过（$`O(1)`$ 快路径）**：若存在三层嵌套 `outer -> middle -> inner`，早期 V8 在 `middle` 首次被调用全解析时会再次预解析 `inner`，导致 $`d`$ 层嵌套退化为 $`O(d \cdot N)`$ 重复扫描。V8 14.6 让 `middle` 携带首次预解析产出的 `ConsumedPreparseData` 进场：遇到 `inner` 直接调用 `consumed_preparse_data_->GetDataForSkippableFunction(...)` 取出 `end_position`、参数数与语言模式，执行 `scanner()->SeekForward(end_position - 1)` 并核对 `}`，以常数步长越过整段冷函数体，一个 Token 都不再重扫 [[6]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser.cc)。

`PreparseData` 的发布态空间压缩极为紧凑。在 `preparse-data.cc` L34-35 与 L405-410 中，每个作用域只写 1 字节标志位（记录 `ScopeSloppyEvalCanExtendVarsBit`、`InnerScopeCallsEvalField` 等 4 位），每个可序列化变量只编码 2 bit 并用 `WriteQuarter` 按每字节 4 个变量紧缩写入 [[8]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparse-data.cc)：

```cpp
// deps/v8/src/parsing/preparse-data.cc (L34-35 & L405-410, Release 构建)
using VariableMaybeAssignedField = base::BitField8<bool, 0, 1>;
using VariableContextAllocatedField = VariableMaybeAssignedField::Next<bool, 1>;

uint8_t variable_data = VariableMaybeAssignedField::encode(
                            var->maybe_assigned() == kMaybeAssigned) |
                        VariableContextAllocatedField::encode(
                            var->has_forced_context_allocation());
byte_data_.Reserve(kUint8Size);
byte_data_.WriteQuarter(variable_data);
```

依据 `shared-function-info.tq` 的 `PreparseData` 对象头（64 位非压缩：`map` 8 B + `data_length` 4 B + `children_length` 4 B = 16 B）[[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.tq)，含 16 个变量的冷函数载荷仅 $`\lceil 16 / 4 \rceil + 1 = 5\text{ B}`$，按 8 B 对齐后整块 `PreparseData` 仅占 24 B；而急切编译产出 `BytecodeArray` 与常量池元数据通常约 1,024 B。以 10,000 函数、20% 启动热函数 / 80% 冷函数的服务端包复算（见 `calc/05.py`）：全量急切需 9.77 MiB，懒解析配 `PreparseData` 仅占 2.14 MiB，节省 78.1% 前端内存。

![全解析与预解析在抽象语法树作用域和内存间各取权衡](assets/05-scanner-parser-preparser-scopes-closures/fig-05.svg)

### 2.4 Bytecode Flushing：6 轮 Major GC 后退回未编译态的回收机制

懒解析挡住了从未执行的冷函数，但长驻进程中仍有大量「只在初始化跑过一次」的温函数；V8 团队统计字节码与关联元数据通常占 V8 堆约 15% [[24]](https://v8.dev/blog/v8-release-74)。V8 自 v7.4 起默认开启 Bytecode Flushing（`flag-definitions.h` 默认 `flush_bytecode = true`、`bytecode_old_age = 6`、`flush_baseline_code = false`）[[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)，由 `SharedFunctionInfo`（SFI）的 `age: uint16` 与 `@customWeakMarking trusted_function_data` 共同驱动 [[17]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.tq)：

1. **执行归零、大回收增龄**：函数每次进入 Ignition 或 Sparkplug 序言即将 `sfi->age` 置 0；每轮老生代 Mark-Compact GC 标记阶段，`MarkingVisitorBase::MakeOlder` 用 CAS（`CompareExchangeAge`）按策略推进 `age`——Node.js 默认采用 GC 轮次计数，每轮加 1 直至达到 `bytecode_old_age = 6`（另支持按秒计时的 `flush_code_based_on_time` 与浏览器前后台感知的 `flush_code_based_on_tab_visibility`）[[20]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/marking-visitor-inl.h)。
2. **自定义弱标记保活活跃栈帧**：当 `ShouldFlushCode(sfi)` 判定 `sfi->age() >= 6`（或处于濒临 OOM 的 last-resort GC 强制刷清），标记访问器将 `sfi->trusted_function_data` 降为弱引用；若该函数恰好位于活跃调用栈上，栈根集仍会强标黑 `BytecodeArray`，不会冲掉正在执行的字节码。
3. **原地刷清回退 `UncompiledData`**：标记结束后仍为白色的字节码由 `MarkCompactCollector::FlushBytecodeFromSFI` 回收——剥离编译元数据、在 Sandbox 构建下 `Zap` 掉 `TrustedPointerTable` 槽位、清除 `OLD_TO_NEW`/`OLD_TO_SHARED` 记忆集，并借助静态断言 `BytecodeArray::SizeFor(0) >= sizeof(UncompiledDataWithoutPreparseData)`，安全把 SFI 替换为仅含 `inferred_name`、`start_position`、`end_position` 的 `UncompiledDataWithoutPreparseData`（显式反编译入口 `SharedFunctionInfo::DiscardCompiled` 同步调用 `ClearPreparseData`）[[18]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.cc) [[19]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)。

日后若冷函数再次被调用，V8 只需依据 `[start_position, end_position]` 重新切片 `Script::source` 做全解析即可透明复活；这也意味着只要脚本中还有任意函数对象存活，原始 `Script::source` 字符串通常就必须留驻在堆内。

![共享函数在未编译与字节码间随六轮大回收流转](assets/05-scanner-parser-preparser-scopes-closures/fig-04.svg)

---

## 3. 词法作用域分析、变量栈/堆分配与 `Context` 对象内存布局

### 3.1 `DeclarationScope::Analyze`、十类 `ScopeType` 与 TDZ 消除

AST 构建完毕后，编译流程进入 `DeclarationScope::Analyze(ParseInfo* info)` [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)：先处理非严格 `eval` 的块级函数提升，若当前是懒编译则经 `ConsumedPreparseData::RestoreScopeAllocationData` 还原预解析阶段存下的 2-bit 变量标志，随后在 `AllocateVariables(info)` 中依次完成 ESM 模块槽分配、私有字段消解、`ResolveVariablesRecursively` 标识符绑定，以及 `AllocateVariablesRecursively` 栈/堆槽编号。

在 `globals.h` 中，V8 定义了 10 种 `ScopeType`（`SCRIPT_SCOPE`、`REPL_MODE_SCOPE`、`CLASS_SCOPE`、`EVAL_SCOPE`、`FUNCTION_SCOPE`、`MODULE_SCOPE`、`CATCH_SCOPE`、`BLOCK_SCOPE`、`WITH_SCOPE`、`SHADOW_REALM_SCOPE`）及对应的 `VariableMode`（`kLet`、`kConst`、`kUsing`、`kAwaitUsing`、`kVar`、`kTemporary`、`kDynamic*`）[[9]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)。每个 `Variable` 在 `variables.h` 的 32 位 `bit_field_` 内编码 `LocationField`、`ForceContextAllocationBit`、`IsUsedField` 与赋值标志 [[10]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/variables.h)，最终落入五类物理位置：

- **`PARAMETER` / `LOCAL`（Ignition 栈帧）**：形参、普通局部与全部 `kTemporary` 临时变量；`BLOCK_SCOPE` 向上委托给最近的 `DeclarationScope` 共享函数栈槽 `num_stack_slots_++`，函数返回即销毁，零堆分配。
- **`CONTEXT`（堆上下文槽）**：由 `AllocateHeapSlot` 递增 `num_heap_slots_++`，运行期按固定 `(depth, slot_index)` 读写。
- **`MODULE`（ESM 实时绑定单元）**：分配进模块 `Cell` 表支撑只读实时绑定。
- **`LOOKUP`（运行时动态查链）**：遇 `with` 或非严格直接 `eval` 且无法排除遮蔽时由 `Scope::NonLocal` 标记为 `LOOKUP`（索引 `-1`），退化为运行时沿链查名。
- **`UNALLOCATED`**：未使用的死局部与全局对象属性不占任何槽。

绑定阶段 `Scope::ResolveTo` 还会通过 `UpdateNeedsHoleCheck` 做 TDZ（暂时性死区）空洞检查消除 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)：若 `let`/`const`/`using` 变量与读取点同处一个 `GetClosureScope()`、作用域线性（非 `switch`）且读取位置晚于初始化器偏移（`var->initializer_position() < proxy->position()`），则静态省去运行期 `the_hole` 校验；一旦跨闭包读取，则保守打标 `kHasHoleCheckUseInDifferentClosureScope` 保留校验。

### 3.2 `Scope::Lookup` 与 `MustAllocateInContext`：变量逃逸入堆的四道硬开关

变量留栈还是入堆，由 `ast/scopes.cc` 中的两段函数决定 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)。第一段是沿词法链向上查找的 `Scope::Lookup`：

```cpp
// deps/v8/src/ast/scopes.cc (L2105-2145, 精简核心循环)
while (true) {
  Variable* var = (mode == kParsedScope)
      ? scope->LookupLocal(proxy->raw_name())
      : scope->LookupInScopeInfo(proxy->raw_name(), cache_scope);
  if (var != nullptr) {
    if (mode == kParsedScope && force_context_allocation && !var->is_dynamic()) {
      var->ForceContextAllocation();
    }
    return var;
  }
  if (scope->outer_scope_ == outer_scope_end) break;
  if (V8_UNLIKELY(scope->is_dynamic_scope())) {
    // sloppy_eval_can_extend_vars() -> LookupSloppyEval(...)
    // is_with_scope()               -> LookupWith(...)
  }
  force_context_allocation |= scope->is_function_scope();
  scope = scope->outer_scope_;
}
```

关键开关就在倒数第二行：`force_context_allocation |= scope->is_function_scope();`。同函数内跨越任意多层块级作用域查找时该位始终为假，变量安稳驻栈；只要跨越哪怕一层 `FUNCTION_SCOPE`，该位永久置真，命中的外层变量随即调用 `ForceContextAllocation()`。对于被 `PreParser` 跳过的内部函数，`ResolvePreparsedVariable` 顺外层链执行等价标记，保证懒解析与全解析对逃逸集合的判定完全一致。

第二段是分配期裁决 `MustAllocate` 与 `MustAllocateInContext` [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)：

```cpp
// deps/v8/src/ast/scopes.cc (L2395-2430)
bool Scope::MustAllocate(Variable* var) {
  if (!var->raw_name()->IsEmpty() &&
      (inner_scope_calls_eval() || is_catch_scope() || is_script_scope())) {
    var->set_is_used();
    if (inner_scope_calls_eval() && !var->is_this()) var->SetMaybeAssigned();
  }
  CHECK(!var->has_forced_context_allocation() || var->is_used());
  return !var->IsGlobalObjectProperty() && var->is_used();
}

bool Scope::MustAllocateInContext(Variable* var) {
  VariableMode mode = var->mode();
  if (mode == VariableMode::kTemporary) return false;
  if (is_catch_scope()) return true;
  if (is_script_scope() || is_eval_scope()) {
    if (IsLexicalVariableMode(mode)) return true;
  }
  return var->has_forced_context_allocation() || inner_scope_calls_eval();
}
```

合并 `AllocateParameterLocals` 与 `AllocateVariablesRecursively`，令变量逃逸入堆的硬开关一共四类：

1. **跨函数词法引用与映射 `arguments`**：任意内部函数体（即便处于死分支或从未执行）提及外层变量即触发逃逸；非严格函数若使用映射型 `arguments`（`CreateArgumentsType::kMappedArguments`），`AllocateParameterLocals` 倒序遍历形参表强制全部形参入堆并关闭 `ContextCell`，维持 `arguments[i]` 双向别名。
2. **`catch (err)` 与顶层词法声明**：`CATCH_SCOPE` 恒建 `CatchContext` 并将异常存于 `THROWN_OBJECT_INDEX`（槽 2）；`SCRIPT_SCOPE` 与 `EVAL_SCOPE` 的顶层 `let`/`const`/`class`/`using` 进入 `ScriptContext` 并挂入 `ScriptContextTable` 供后续脚本查槽 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.tq)。
3. **直接 `eval` 触发 `inner_scope_calls_eval()` 全层连坐**：只要当前或任意内层作用域出现直接 `eval(...)`，外层链上所有具名局部变量都会被 `MustAllocate` 强标 `is_used()` 并被 `MustAllocateInContext` 全部送入 `Context`。
4. **强迫空上下文与零逃逸省略**：`AllocateVariablesRecursively` 中，对于 `with`、`MODULE_SCOPE`、`sloppy_eval_can_extend_vars()` 或语言模式严于外层的块（`ForceContextForLanguageMode()`），即便无变量捕获也保留头槽；反之若既无逃逸变量也不满足 `must_have_context`，`num_heap_slots_` 归零，`Scope::NeedsContext()` 返回 `false`，运行期直接省掉 `Context` 堆分配 [[11]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.h)。

![作用域分析按跨函数引用与动态求值决定变量驻栈或入堆](assets/05-scanner-parser-preparser-scopes-closures/fig-06.svg)

### 3.3 `Context`、`ContextCell`、`ScopeInfo` 与 `JSFunction` 精确字节布局

对照 `contexts.tq`、`contexts.h`、`scope-info.tq` 与 `js-function.tq`，四类堆对象的精确字节构成如下 [[13]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.tq) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h) [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/scope-info.tq) [[16]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-function.tq)：

- **`Context`**：继承自 `HeapObject`（`map` + `length: Smi` + `elements[length]`），`FunctionContext`、`BlockContext`、`CatchContext`、`WithContext`、`EvalContext`、`ScriptContext`、`ModuleContext`、`AwaitContext` 共用物理布局。总大小由 `Context::SizeFor(length)` 确定：
  $$
  \text{Size}(\text{Context}, K, e) = \bigl(2 + \text{HeaderSlots}(e) + K\bigr) \times k_{\text{tagged}}
  $$
  常规头槽 `MIN_CONTEXT_SLOTS = 2`（`SCOPE_INFO_INDEX = 0` 存不可变 `ScopeInfo`，`PREVIOUS_INDEX = 1` 指外层 `Context`）；含 `sloppy_eval_can_extend_vars()` 或 `with` 时升为 `MIN_CONTEXT_EXTENDED_SLOTS = 3`，槽 2 插入 `EXTENSION_INDEX`（8 B 指针下多占 8 B）。
- **V8 14.6 新增 `ContextCell` 槽级类型特化**：`contexts.tq` 引入 `ContextCell`（`map` + `tagged_value` + `dependent_code` + `state: int32` + 8 B 指针下 4 B 对齐填充 + `double_value: float64`，非压缩 40 B / 压缩 24 B），由 `script_context_cells = true` 与 `function_context_cells = true` 默认启用 [[21]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)。当函数捕获槽数不超过 `function_context_cells_max_size = 2`（且无映射 `arguments`）时，`ContextCell` 用 `kConst`、`kSmi`、`kInt32`、`kFloat64`、`kDetached` 五态跟踪槽值，使 Maglev/TurboFan 能直接常量折叠或拆箱读写 `double_value`，越态时经 `dependent_code` 去优化；超出 2 槽则关闭该优化控住堆体积 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)。
- **`ScopeInfo` 与 `JSFunction`**：`ScopeInfo` 存 `flags`、`parameter_count`、`context_local_count`、`position_info` 与内联/哈希形式变量名表，支撑懒编译反查与调试器检查；`JSFunction` 继承 `JSObject`（3 槽）+ `dispatch_handle`（4 B，8 B 指针补 4 B）+ `shared_function_info` + `context` + `feedback_cell` + 可选 `prototype_or_initial_map`（箭头函数与方法省去原型槽）。

下表对比 Node.js v26.15.1 默认 64 位非压缩（$`k_{\text{tagged}} = 8\text{ B}`$）与浏览器压缩指针（$`k_{\text{tagged}} = 4\text{ B}`$）的精确堆尺寸（`calc/05.py` 复算）：

| 堆对象形态 | 槽数公式 | Node.js v26.15.1（8 B 指针） | 浏览器压缩指针（4 B 指针） | 关键说明 |
|---|---|---|---|---|
| 常规 `FunctionContext`（$`K = 0`$ / 1 / 2 / 5） | $`(4 + K) \times k_{\text{tagged}}`$ | 32 B / 40 B / 48 B / 72 B | 16 B / 20 B / 24 B / 36 B | `MIN_CONTEXT_SLOTS = 2` |
| 扩展 `Eval`/`With` `Context`（$`K = 0`$ / 5） | $`(5 + K) \times k_{\text{tagged}}`$ | 40 B / 80 B | 20 B / 40 B | `MIN_CONTEXT_EXTENDED_SLOTS = 3` |
| `JSFunction`（箭头函数/方法） | `JSObject` + `dispatch` + 3 槽 | 56 B | 28 B | `context` 直指共享 `Context` |
| `JSFunction`（常规函数，含原型槽） | `JSObject` + `dispatch` + 4 槽 | 64 B | 32 B | 末尾多 `prototype_or_initial_map` |
| `ContextCell` | 3 槽 + `state(4)` + pad + `f64(8)` | 40 B | 24 B | `function_context_cells_max_size = 2` |
| `PreparseData`（16 变量冷函数） | 16 B 头 + 5 B 载荷（8 B 对齐） | 24 B | 20 B | `WriteQuarter` 2 bit/变量 |

![单作用域仅建一份上下文对象并由所有同层闭包共享](assets/05-scanner-parser-preparser-scopes-closures/fig-07.svg)

---

## 4. 经典闭包逃逸暗礁：单作用域共享 `Context`、链式保活与 `WeakRef` 击穿

### 4.1 为什么 V8 不为每个内部闭包单独裁剪一份 `Context`

既然闭包 B 从未提及外层变量 `bigPayload`，V8 为何不替每个闭包单独裁剪捕获集？原因受三条运行时约束锁死：

1. **可变绑定需共享同一存储单元**：JavaScript 闭包捕获的是可读写绑定，同层闭包 A 写 `hits++`、闭包 B 读 `hits` 需命中同一槽位；若按「闭包×变量」子集拆成多个上下文，外层每次调用都要做多次堆分配，并把单链 `PREVIOUS_INDEX` 复杂化为多父网状图。
2. **静态固定偏移与单份 `ScopeInfo`**：单作用域单 `Context` 让所有逃逸变量的寻址在编译期固化为 `(depth, slot_index)`，整层共享一份 `ScopeInfo`，兼顾 Ignition 寻址速度、元数据体积与 DevTools 断点一致性 [[15]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/scope-info.tq) [[23]](https://v8.dev/blog/preparser)。
3. **兼容 `PreParser` 懒解析**：编译外层函数时，同层兄弟闭包大多尚未全解析；单 `Context` 模型让 `ResolvePreparsedVariable` 仅需给外层变量打一个 1 bit 逃逸标记，无需在预解析期维护复杂的逐闭包存活交集 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)。

这笔权衡在常规代码里高效且省内存，却造就了一条反直觉的堆保留公理：只要外层作用域分配了堆上 `Context`，所有在该作用域（或其任意嵌套子作用域）内创建的 `JSFunction`，无论自身函数体是否读写槽内变量，其 `fn.context` 都会直接或经 `PREVIOUS_INDEX` 强引用整份共享 `Context`。

### 4.2 三种在生产中反复出现的逃逸拓扑

1. **拓扑一：死兄弟闭包连带钉死大对象（Sibling Retention）**：同一处理器函数里，死分支或调试闭包 `unusedDebug` 提及了 2 MiB 的 `rawPayload`，长命箭头回调 `onMetric` 只读写 `hits`。函数返回后 `unusedDebug` 立即被回收，可 `rawPayload` 早已进入 `FunctionContext`，由 `GC Root -> onMetric -> context -> rawPayload` 永久保活：

```js
function handleSession(rawPayload) {
  let hits = 0;
  function unusedDebug() { // 即使永不调用，解析期已触发 rawPayload.ForceContextAllocation()
    if (rawPayload) return rawPayload.byteLength;
  }
  return () => {           // 56 B 箭头函数：不读 rawPayload，仍指向含两槽的同一 48 B Context
    hits += 1;
    return hits;
  };
}
```

2. **拓扑二：前驱指针叠代形成的无界历史链（Chained Context Leak）**：当全局状态 `current` 每轮被新对象覆写、局部变量 `prev = current` 被同层死闭包提及、而新对象上挂着同层存活闭包 `someMethod` 时，新 `Context` 槽强引用 `prev`，`prev` 持有旧 `someMethod`，旧 `someMethod` 又持有旧 `Context`，首尾相扣连成永不断裂的跨代链表，每轮把一整份历史负载钉入老生代。后文 Meteor Spark 事故即此模式 [[26]](https://github.com/meteor/meteor/issues/1157) [[27]](https://github.com/meteor/meteor/commit/49e98134fda0f81948cb71b6081ac4c417713f99)。
3. **拓扑三：构造函数共享 `Context` 击穿 `WeakRef` 与 `FinalizationRegistry`**：若在类 `constructor()` 中用 `new WeakRef(this)` 编写事件监听回调、或向 `FinalizationRegistry.register(this, () => controller.abort())` 传入内联清理闭包，而同一构造函数里恰好有其他捕获 `this` 的兄弟箭头函数（如日志闭包 `() => this.logContext` 或编译器生成的 `__awaiter(this, ...)`），`this` 便逃逸进构造函数的共享 `Context`。于是 `WeakRef` 监听器借 `onEvent.context -> ConstructorContext -> this` 强引用宿主，`FinalizationRegistry` 强持有的 held-value 回调更形成 `Registry -> WeakCell -> heldClosure -> ConstructorContext -> this` 自锁环，弱引用与终结器双双失效 [[28]](https://github.com/livekit/client-sdk-js/issues/2008) [[29]](https://github.com/livekit/client-sdk-js/pull/2222)。

![无关闭包借共享上下文与前驱链把两兆负载永久钉堆](assets/05-scanner-parser-preparser-scopes-closures/fig-08.svg)

### 4.3 直接 `eval` 全域逃逸与块级作用域隔离误区

相比兄弟闭包仅污染「被提及的个别变量」，直接 `eval(code)` 与 `with` 会把当前及所有祖先作用域的 `inner_scope_calls_eval_` 置真，强迫外层链上每一个具名局部变量进入 `Context`；非严格模式下更触发 `sloppy_eval_can_extend_vars()`，把 `Context` 头从 32 B 扩至 40 B（附加 `EXTENSION_INDEX`），并将内层查找退化为 `LOOKUP` 动态查链 [[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc) [[14]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h)。直接 `eval` 产出的所有闭包都会挂接调用点这份臃肿的 `Context`——若调用点恰好有数兆原始脚本文本 `data`，所有动态模块闭包便会将其永久保活。改用间接 `(0, eval)(code)` 或 Node.js 的 `vm.Script` / `vm.compileFunction`，即可脱离局部词法域切断该链 [[30]](https://github.com/module-federation/core/pull/5030)。

此外，用 `{ const big = ...; }` 块级作用域隔离大对象仅在「存活闭包声明在块外」时有效；若存活闭包在块内而大对象已进入外层 `FunctionContext`，内层 `BlockContext` 仍会经 `PREVIOUS_INDEX` 强链到外层 `FunctionContext`。工程上真正稳固的解法只有三条：将长命回调外提至独立顶层工厂函数、移交前显式置空大局部槽（`payload = null`），以及在静态检查层封杀直接 `eval`。

---

## 5. 典型故障与公开事故：共享 `Context` 闭包链、WeakRef 击穿与直接 `eval` 逃逸

### 5.1 【公开事故】Meteor Spark 模板引擎单 `Context` 链式保活（`meteor/meteor#1157`，2013）

- **背景与现象**：2013 年 6 月，Meteor 社区在 GitHub 提报 Issue `#1157`：在官方 Todos 与 Telescope 演示应用中反复切换模板列表时，Chrome 内存快照从 10 MB 迅速涨至 50 MB 以上；大型长驻应用很快突破 100 MB 且无法被 GC 回收，甚至令 DevTools 卡顿崩溃 [[26]](https://github.com/meteor/meteor/issues/1157)。
- **源码级根因**：2013 年 6 月 25 日，Meteor 核心开发者 David Greenspan 在 commit `49e98134fd`（`packages/spark/spark.js`）查明根因，David Glasser 随后提炼出广为人知的 `replaceThing` / `originalThing` 模型。在 `Spark.createLandmark` 内部，局部变量 `renderer` 持有本轮渲染补丁及历史 `LiveRange` 引用；挂在新建 `range` 上的长命回调 `range.finalize` 并未读写 `renderer`，但同一作用域的另一嵌套闭包引用了 `renderer`，促使 V8 将 `renderer` 放进 `Spark.createLandmark` 唯一的共享 `FunctionContext`。于是每个存活 `LiveRange` 都借 `range.finalize -> FunctionContext -> renderer -> old LiveRanges -> old renderer` 串成历史链表，所有旧模板状态永不释放 [[27]](https://github.com/meteor/meteor/commit/49e98134fda0f81948cb71b6081ac4c417713f99)。
- **修复与启示**：commit `49e98134fd` 的补丁仅有一行——在回调末尾执行 `renderer = null;`。共享 `FunctionContext` 虽仍被 `range.finalize` 持有，但其槽位指针已被清空，整条历史 `LiveRange` 链在下一轮 GC 即告瓦解 [[27]](https://github.com/meteor/meteor/commit/49e98134fda0f81948cb71b6081ac4c417713f99)。

### 5.2 【公开事故】LiveKit Client SDK 构造函数共享 `Context` 击穿 `WeakRef` 与 `FinalizationRegistry`（`livekit/client-sdk-js#2008` / `#2222`，2026）

- **背景与现象**：2026 年 7 月，开发者在 `livekit/client-sdk-js` 提报 Issue `#2008`，指出使用 `livekit-client 2.19.2`（及 `2.22.3`）在官方演示站 `meet.livekit.io` 与生产 React 应用中反复入会并 `await room.disconnect()` 后，旧 `Room` 连同整套 WebRTC 引擎与 PeerConnection 永久滞留：6 轮独立入会/离会并强制 GC 后，堆快照残留 12 个 `Room` 实例（每轮净增 2 个）；在 `2.22.3` 下 3 轮切换后 `navigator.mediaDevices` 上的 `devicechange` 监听器从 7 个涨至 10 个 [[28]](https://github.com/livekit/client-sdk-js/issues/2008)。
- **源码级根因**：LiveKit 此前在 `#1944` 已专门引入 `new WeakRef(this)` 与 `FinalizationRegistry` 防止监听器保活 `Room`，却被 V8 的共享 `Context` 双路击穿。合并于 2026 年 11 月 2 日的修复 PR `#2222` 给出两条经堆快照实证的强保留路径 [[29]](https://github.com/livekit/client-sdk-js/pull/2222)：
  1. `MediaDevices -> onDeviceChange -> Context -> Room`：`onDeviceChange` 虽只用 `roomRef.deref()`，但创建在 `Room` 构造函数体内，而同构造函数包含捕获 `this` 的兄弟箭头函数（如 `() => this.logContext` 与 `__awaiter(this, ...)`），迫使 `this` 进入构造函数共享 `Context`；叠加 `handleDisconnect()` 误传 `this.handleDeviceChange` 给 `removeEventListener` 致监听器卸载失败，`MediaDevices` 经 `onDeviceChange` 的 `context` 钉死 `Room`。
  2. `CoreRoom.cleanupRegistry -> WeakCell -> closure -> Context -> Room`：传给 `FinalizationRegistry` 的 held-value 回调 `() => cleanupController.abort()` 同样声明在构造函数内并共享含 `this` 的 `Context`，而注册表强持有 held-value，导致 `Room` 永不回收、终结器永不触发。
- **修复与启示**：PR `#2222` 将 `WeakRef` 监听器构建器与清理回调抽离为构造函数外的独立顶层辅助函数（只按参数传入 `roomRef` 与 `cleanupController`），同步补全 `disconnect()` 中对 `cleanupController` 的中止逻辑 [[28]](https://github.com/livekit/client-sdk-js/issues/2008) [[29]](https://github.com/livekit/client-sdk-js/pull/2222)。在 V8 中使用 `WeakRef` 与 `FinalizationRegistry` 时，回调工厂不可与捕获宿主的兄弟闭包共处同一词法作用域。

### 5.3 【公开事故】Module Federation Node SSR 直接 `eval` 致全作用域逃逸与双倍 Chunk 驻留（`module-federation/core#5030`，2026）

- **背景与现象**：2026 年 9 月，`module-federation/core` 在 PR `#5030` 披露了一起 Next.js 14 SSR 与 Rspack React SSR 宿主的内存增长故障：`@module-federation/node` 通过 `registerRemotes(..., { force: true })` 周期热刷新远程 Chunk 时，每刷新一次 3 MB 的远程构建产物，Node.js 内存净增约 6.4 MB，且常规 Heap Snapshot 难以抓全来源 [[30]](https://github.com/module-federation/core/pull/5030)。
- **源码级根因**：该故障将直接 `eval` 作用域逃逸与 Isolate 脚本编译缓存叠加在了一起 [[30]](https://github.com/module-federation/core/pull/5030)：
  1. **直接 `eval` 致 `closure -> context -> data` 双倍滞留**：`fetchAndRun` 经 HTTP 拉取远程源码串 `data` 后，用直接 `eval` 执行 `(function(exports, require, __dirname, __filename){ ... })` 包装串。按 `ast/scopes.cc` 的 `inner_scope_calls_eval()` 规则，`fetchAndRun` 作用域内所有具名变量（含 3 MB 的 `data`）全部逃逸进扩展 `FunctionContext`，使 Chunk 内每个模块工厂闭包在 V8 为脚本保留的扁平源码之外，再多钉死一份 3 MB 字符串——单个 3 MB 活跃 Chunk 吞掉 6 MB 字符串内存（2.0 倍放大）[[12]](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)。
  2. **Isolate 编译缓存不随时间淘汰且拍照即清**：V8 的 Isolate 编译缓存保留每个不同脚本的源码与编译结果，仅在逼近堆上限（默认取物理内存而非容器 cgroup）时淘汰；且采集 Heap Snapshot 会清空该缓存，令线上每轮约 6.4 MB 的增长在快照里「隐身」。
- **修复方案与启示**：PR `#5030`（截至 2026-12 仍在上游评审推进）提出废除 `fetchAndRun` 中的直接 `eval`，统一由 SDK 经 `vm.Script` 编译远程模块并绕过编译缓存，以切断 `closure -> context -> data` 双倍滞留链 [[30]](https://github.com/module-federation/core/pull/5030)。

### 5.4 【示意】共享 `Context` 链式滞留放大与堆上限击穿定量算例

以下为按机制构造的示意场景，数字为算例，用于把共享 `Context` 保留放大比与老生代 OOM 倒计时精确核算到字节（结果由 `calc/05.py` 复算）。

设某长驻 Node.js v26.15.1 进程（64 位非压缩指针 $`k_{\text{tagged}} = 8\text{ B}`$）配置 `--max-old-space-size=2048`，常驻工作集占 512 MiB，可用老生代余量 $`H_{\text{free}} = 1{,}536\text{ MiB} = 1{,}610{,}612{,}736\text{ B}`$。调度器以每分钟 60 次（1 次/秒）的速率运行 `rotateSnapshot(payload)`：每轮传入 2.00 MiB（2,097,152 B）载荷 `payload`，局部变量 `prevHandle` 记录上一轮句柄，同函数内有未调用的调试闭包 `inspect()` 提及 `payload` 与 `prevHandle`，并挂出一个仅计数用的 56 B 箭头回调 `onTick`：

```js
// 示意代码：死闭包迫使 payload 与 prevHandle 进入共享 FunctionContext
let currentHandle = null;
function rotateSnapshot(payload) { // 2.00 MiB = 2,097,152 B
  const prevHandle = currentHandle;
  let ticks = 0;
  function inspect() {             // 从未调用，但解析期触发两变量逃逸入堆
    return prevHandle && payload ? payload.length : 0;
  }
  const onTick = () => {           // 56 B 箭头函数：不读 payload，却共享同一 Context
    ticks += 1;
    return ticks;
  };
  currentHandle = { onTick };
  return currentHandle;
}
```

以 `calc/05.py` 中 2 捕获槽（`payload` + `prevHandle`）最小泄漏模型对照拆作用域/置空后的单槽干净模型逐字节核算：

- **泄漏路径**：每轮保留 1 个箭头函数（56 B）+ 1 个 2 槽常规 `FunctionContext`（$`(4 + 2) \times 8 = 48\text{ B}`$）+ 被槽位钉死的 2,097,152 B 载荷，合计：
  $$
  B_{\text{leak}} = 56 + 48 + 2{,}097{,}152 = 2{,}097{,}256\text{ B}
  $$
- **修复路径**：拆分顶层工厂函数或末尾置空 `payload = null; prevHandle = null`，每轮仅留 1 个 56 B 箭头函数 + 1 个单槽 40 B `FunctionContext`，合计 $`B_{\text{clean}} = 56 + 40 = 96\text{ B}`$。
- **放大比与 OOM 时间线**：保留放大比达 $`2{,}097{,}256 / 96 = 21{,}846.4`$ 倍；1,536 MiB 余量可承载 $`\lfloor 1{,}610{,}612{,}736 / 2{,}097{,}256 \rfloor = 767`$ 轮，按 60 次/分计仅需 12.8 分钟即在第 768 轮（1,536.08 MiB）触发 OOM：

| 累计轮转次数 $`N`$ | 泄漏路径累计老生代滞留 | 修复路径累计滞留 | 距离 1,536 MiB 余量状态 |
|---|---|---|---|
| 1 轮 | 2.00 MiB（2,097,256 B） | 0.09 KiB（96 B） | 单次波动不可见 |
| 100 轮（1.7 分钟） | 200.01 MiB | 9.38 KiB | 老生代呈阶梯爬升，Full GC 底线不回落 |
| 500 轮（8.3 分钟） | 1,000.05 MiB | 46.88 KiB | 逼近三分之二水位，Mark-Compact 频率飙升 |
| 767 轮（12.8 分钟） | 1,534.08 MiB | 71.91 KiB | 第 768 轮（1,536.08 MiB）击穿堆上限 OOM |

拆分顶层工厂或显式清空槽引用后，768 轮总滞留从 1,536.08 MiB 降至 72.00 KiB，降幅 21,846.4 倍。

![直接求值与共享上下文在多次刷新后引发堆内存线性失控](assets/05-scanner-parser-preparser-scopes-closures/fig-09.svg)

---

## 6. 生产排障与治理 Runbook

面向服务端冷启动解析调优与线上闭包 `Context` 泄漏排障，以下 12 条可执行检查项覆盖前端诊断、作用域审计、堆快照取证与回归门禁：

- [ ] **用 `--log-function-events` 盘点启动期二次解析热点**：预发启动入口脚本时附加 `node --log-function-events app.js`，检索同一函数先出现 `preparse-resolution` / `preparse-no-resolution`、随后数毫秒内又触发 `full-parse` 的记录，定位未命中 PIFE 而被重复解析的首屏热函数。
- [ ] **按实测热函数占比审慎投放 `//# allFunctionsCalledOnLoad` 编译提示**：仅对冷启动执行率超过七成的核心入口文件在首行非注释词法前添加魔法注释，避免对含海量冷分支的公共依赖库开启急切编译，防止前端内存从懒解析态（约 2.14 MiB/万函数）倒灌至全急切态（约 9.77 MiB/万函数）。
- [ ] **清理构建链路中已废弃的 `optimize-js` 并核查压缩器括号策略**：排查前端与 SSR 打包配置是否残留 `optimize-js` 或盲目开启全量 `wrap_func_args`，在 V8 14.6 上依赖原生 PIFE 识别（`(function(){})` 与 `!function(){}`）加 `NODE_COMPILE_CACHE` 字节码缓存，避免人为破坏懒解析边界。
- [ ] **排查低频任务跨过 6 轮 Major GC 触发 Bytecode Flushing 重解析抖动**：针对每数十分钟执行一次的重型函数，交叉核对 `--trace-gc` 与函数事件日志，确认两次调用间是否跨过 `bytecode_old_age = 6` 轮 Major GC 导致 `FlushBytecodeFromSFI` 刷清并反复全解析，必要时在批处理进程中评估调高 `--bytecode-old-age`。
- [ ] **在调试构建中用 `--print-scopes` 核验热路径大对象的栈/堆归属**：对高频工厂函数或处理兆级载荷的中间件，运行调试构建 `--print-scopes` 检查目标变量旁标注 `local` 还是 `context`，提早发现被死分支或调试闭包拖入 `FunctionContext` 的隐蔽逃逸。
- [ ] **把 `WeakRef` 与 `FinalizationRegistry` 回调工厂全部外提至模块顶层作用域**：参照 LiveKit `#2222` 范式，不在构造函数或含捕获 `this` 兄弟闭包的方法体内联写 `WeakRef` 监听器或 `FinalizationRegistry` held-value 回调，统一抽为独立顶层工厂（如 `createWeakListener(weakRef, controller)`），保证其 `Context` 不含宿主指针。
- [ ] **在同时含大载荷与长命闭包的函数中拆出窄作用域工厂或显式置空槽引用**：凡函数体既处理大对象（原始 HTTP 串、Buffer、AST、前驱句柄）又注册长命闭包（监听器、定时器、全局回调），优先把长命闭包拆到只收标量参数的独立函数；无法拆分时在返回前将大局部槽显式赋 `null`（如 Meteor `#1157` 的 `renderer = null`）。
- [ ] **在静态扫描与 CI 中封杀直接 `eval(...)` 与 `with` 语句**：将 ESLint 的 `no-eval` 与 `no-with` 设为阻断项；动态模块加载、热更新或模板编译（如 Module Federation Node 运行时）改用 `vm.Script` 或 `vm.compileFunction` 隔离词法环境，消除 `inner_scope_calls_eval()` 全层逃逸与 `EXTENSION_INDEX` 扩展头退化。
- [ ] **在 Heap Snapshot 中沿 `system / Context` 与 `previous` 链追踪闭包保留树**：老生代阶梯爬坡时按「预热后 → 压测一轮 → 再压测一轮」连采 3 份快照，在 Comparison 视图按 `# Delta` 过滤 `Context` 与 `(closure)`，展开 `Retainers` 逐层核对 `context` 槽位指向的对象及 `previous` 前驱链。
- [ ] **识别 Heap Snapshot 清空 V8 Isolate 编译缓存造成的「幽灵内存」错觉**：若动态编译新脚本后 RSS 与 `v8.getHeapStatistics().total_heap_size` 线性上涨，但导出 Heap Snapshot 后内存瞬间回落且快照里查无泄漏，优先排查高频动态编译塞满 Isolate 编译缓存的问题，通过限制编译频次或复用脚本模板治理。
- [ ] **在长驻 React / SSR 组件中审查 `useCallback` 与长命异步句柄的共享作用域**：组件体内同时存在大数据状态与多个 `useCallback`/`useEffect` 闭包时，避免让长命回调与读取大对象的兄弟闭包共处同一渲染函数作用域，将长命逻辑下沉至仅接收最小标量参数的自定义 Hook。
- [ ] **在 CI 压测中建立高频建连/热刷新路径的 `Context` 存活数回归门禁**：针对音视频 `join/leave`、SSR 远程模块刷新、长连接重连等路径，在压测脚本循环执行 20 轮并配合 `--expose-gc` 强制 `global.gc()`，断言目标大对象（如 `Room`、Chunk 文本）与外层 `FunctionContext` 存活数保持恒定。

---

## 延伸阅读

- **本卷上下游**：前文 [JS-04｜V8 字符串五种形态（Cons/Sliced/Thin）、内化表与 Map/Set 确定性哈希](./04-strings-cons-sliced-map-set-ordered-hash.md) 剖析了扫描器内化标识符依赖的 `StringTable` 与字符串底层形态；下一篇 [JS-06｜Ignition 累加器寄存器字节码、字节码处理器与 FeedbackVector 收集](./06-ignition-register-bytecode-interpreter.md) 将承接 AST 与 `Scope` 分配产物，拆解 `BytecodeGenerator` 如何生成 `CreateFunctionContext` / `LdaContextSlot` 字节码；后续 [JS-14｜Oilpan（CppHeap）跨 C++/JS 统一追踪、ExternalMemory 与闭包/定时泄漏治理](./14-oilpan-cppheap-external-memory-leaks.md) 与 [JS-18｜CJS 与 ESM 双模块系统、`require(esm)` 同步互操作、编译缓存与 Startup Snapshot](./18-modules-cjs-esm-require-esm-snapshots.md) 将继续深挖编译缓存持久化与全栈泄漏排查体系。
- **兄弟书横向对照**：不同运行时在解析架构与闭包逃逸上的取舍，可横向对照 [《Python 源码长卷》](https://zyaochen.github.io/python-source-scroll/)（CPython 3.15 PEG 解析器与按单变量独立分配的 `PyCellObject` 单元格闭包，避免单作用域共享大 Context 但增加单元格间接寻址）、[《Go 源码长卷》](https://zyaochen.github.io/go-source-scroll/)（编译器逃逸分析为每个闭包构造最小捕获集 `funcval`，不连坐兄弟变量）、[《LuaJIT 源码长卷》](https://zyaochen.github.io/luajit-source-scroll/)（Open/Closed `GCupval` 链表与栈槽关闭协议）以及 [《Rust 源码长卷》](https://zyaochen.github.io/rust-source-scroll/)（按字段精确捕获的 `Fn`/`FnMut`/`FnOnce` 零成本结构体与借用检查）。

---

## 参考文献

[1] Node.js / V8 Team. deps/v8/src/parsing/scanner.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.h)

[2] Node.js / V8 Team. deps/v8/src/parsing/scanner.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner.cc)

[3] Node.js / V8 Team. deps/v8/src/parsing/scanner-character-streams.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner-character-streams.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/scanner-character-streams.cc)

[4] Node.js / V8 Team. deps/v8/src/parsing/keywords-gen.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/keywords-gen.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/keywords-gen.h)

[5] Node.js / V8 Team. deps/v8/src/parsing/parser-base.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser-base.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser-base.h)

[6] Node.js / V8 Team. deps/v8/src/parsing/parser.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/parser.cc)

[7] Node.js / V8 Team. deps/v8/src/parsing/preparser.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparser.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparser.cc)

[8] Node.js / V8 Team. deps/v8/src/parsing/preparse-data.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparse-data.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/parsing/preparse-data.cc)

[9] Node.js / V8 Team. deps/v8/src/common/globals.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/common/globals.h)

[10] Node.js / V8 Team. deps/v8/src/ast/variables.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/variables.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/variables.h)

[11] Node.js / V8 Team. deps/v8/src/ast/scopes.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.h)

[12] Node.js / V8 Team. deps/v8/src/ast/scopes.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/ast/scopes.cc)

[13] Node.js / V8 Team. deps/v8/src/objects/contexts.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.tq)

[14] Node.js / V8 Team. deps/v8/src/objects/contexts.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/contexts.h)

[15] Node.js / V8 Team. deps/v8/src/objects/scope-info.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/scope-info.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/scope-info.tq)

[16] Node.js / V8 Team. deps/v8/src/objects/js-function.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-function.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/js-function.tq)

[17] Node.js / V8 Team. deps/v8/src/objects/shared-function-info.tq (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.tq](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.tq)

[18] Node.js / V8 Team. deps/v8/src/objects/shared-function-info.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/objects/shared-function-info.cc)

[19] Node.js / V8 Team. deps/v8/src/heap/mark-compact.cc (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/mark-compact.cc)

[20] Node.js / V8 Team. deps/v8/src/heap/marking-visitor-inl.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/marking-visitor-inl.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/heap/marking-visitor-inl.h)

[21] Node.js / V8 Team. deps/v8/src/flags/flag-definitions.h (Node.js v26.15.1, 2026) [https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h](https://github.com/nodejs/node/blob/v26.15.1/deps/v8/src/flags/flag-definitions.h)

[22] Toon Verwaest (V8 Team). Blazingly fast parsing, part 1: optimizing the scanner (2019) [https://v8.dev/blog/scanner](https://v8.dev/blog/scanner)

[23] Toon Verwaest & Marja Hölttä (V8 Team). Blazingly fast parsing, part 2: lazy parsing (2019) [https://v8.dev/blog/preparser](https://v8.dev/blog/preparser)

[24] V8 Team. V8 release v7.4 — Bytecode flushing & streaming parser improvements (2019) [https://v8.dev/blog/v8-release-74](https://v8.dev/blog/v8-release-74)

[25] Marja Hölttä (V8 Team). Giving V8 a Heads-Up: Faster JavaScript Startup with Explicit Compile Hints (2025) [https://v8.dev/blog/explicit-compile-hints](https://v8.dev/blog/explicit-compile-hints)

[26] Meteor Project. Issue #1157: Memory leaking in Spark template engine (2013) [https://github.com/meteor/meteor/issues/1157](https://github.com/meteor/meteor/issues/1157)

[27] David Greenspan (Meteor Project). Commit 49e98134fd: fix Spark memory leak (#1157) (2013) [https://github.com/meteor/meteor/commit/49e98134fda0f81948cb71b6081ac4c417713f99](https://github.com/meteor/meteor/commit/49e98134fda0f81948cb71b6081ac4c417713f99)

[28] LiveKit Project. Issue #2008: Memory leak: Room instances remain in the heap after disconnect(), accumulating across repeated join/leave cycles (2026) [https://github.com/livekit/client-sdk-js/issues/2008](https://github.com/livekit/client-sdk-js/issues/2008)

[29] LiveKit Project. Pull Request #2222: fix: let a dropped Room be garbage collected (2026) [https://github.com/livekit/client-sdk-js/pull/2222](https://github.com/livekit/client-sdk-js/pull/2222)

[30] Module Federation Project. Pull Request #5030: fix(node,sdk): compile remote code without eval and outside V8's compilation cache (2026) [https://github.com/module-federation/core/pull/5030](https://github.com/module-federation/core/pull/5030)

上一篇：[JS-04｜值表示、对象模型与内存布局｜V8 字符串五种形态（Cons/Sliced/Thin）、内化表与 Map/Set 确定性哈希](./04-strings-cons-sliced-map-set-ordered-hash.md) · [目录](./README.md) · 下一篇：[JS-06｜解析、Ignition 字节码与内联缓存｜Ignition 累加器寄存器字节码、字节码处理器与 FeedbackVector 收集](./06-ignition-register-bytecode-interpreter.md)
