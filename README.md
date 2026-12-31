# JavaScript 源码长卷

一本按「机制 → 源码 → 演进」三步讲清 V8 `14.6.202.34`、libuv `1.52.1`、Undici `8.14.1` 与 Node.js `v26.15.1` LTS（commit `941629326e`）一手源码的手绘读本。

正文在 [`book/`](book/README.md)，从总览 JS-00 读起。在线阅读：<https://zyaochen.github.io/js-source-scroll/>；本地预览：`pip install -r docs-site/requirements.txt && mkdocs serve`。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

## 这本书在做什么

现代 JavaScript 运行时早已不是简单的脚本解释器：底层 V8 14.6 用指针压缩与 1 TiB 内存安全沙箱、隐藏类 `Map` 与内联缓存、Ignition → Sparkplug → Maglev → Turboshaft 四级分层编译、Orinoco 分代并发 GC 与 Oilpan `CppHeap` 统一追踪撑起了高吞吐与安全边界；上层 Node.js v26.15.1 则把 libuv 1.52.1 事件循环与 `io_uring` 双轨分流、64 KiB Buffer 池与 Stream 高水位、Undici 8.14.1 连接池、默认 `require(esm)`、可移植磁盘编译缓存、`worker_threads`/SAB、Node-API/Fast API 与 WasmGC/8 GiB 陷阱笼融进了同一套生产运行时。

这本书的目标很朴素：让你写下一行对象属性变更、`await`、`Buffer.from()`、`fetch()`、`require(esm)`、`new Worker()` 或调一个 V8/Node 启动参数时，知道它在 `deps/v8/src/`、`deps/uv/src/`、`deps/undici/src/` 与 `src/`、`lib/` 里对应哪段源码、为什么这样设计、线上踩过哪些真实生产坑。

- **22 篇正文 + 1 篇总览**，六阶段：值表示、对象模型与内存布局 → 解析、Ignition 字节码与内联缓存 → 四级 JIT 编译器、去优化与沙箱 → Orinoco 并发垃圾回收与堆治理 → 异步微任务、libuv 事件循环与 Node.js 运行时 → 跨语言边界、WebAssembly 与生产排障
- **199 张手绘 SVG**（每篇 9 张 + 总览 1 张，统一由 [sketch-figure](https://github.com/zyaochen/skills) 引擎在 spec 上确定性生成，禁止 `<foreignObject>` 与外链字体）
- **66 起公开事故**（全部来自 V8、Chrome 安全通告与 CVE 复盘、Node.js、libuv、Undici、Electron、TypeScript、Cloudflare、Fastify、Mapbox 等社区的公开 Issue、PR、CVE 与工程复盘）与 **6 条单命令探针**（[`probes/`](probes/README.md)：用本机 `node` 直接观察多态去优化、Hidden Class、Ignition 字节码、Orinoco GC、CPU Profile 与 libuv 线程池）
- **558 条一手引用**，全部核对至 Node.js `v26.15.1` LTS 源码树与公开一手资料

它不教「JavaScript 语法入门」。它聚焦在：V8 怎么排布对象、怎么做四级 JIT 与去优化、怎么跑并发 GC 与沙箱隔离、libuv/Buffer/Undici/模块系统在 Node 26 下演进出了哪些新默认值与新陷阱，以及生产值班如何安全地完成全栈排障。

## 源码基线

- [`nodejs/node`](https://github.com/nodejs/node) `v26.15.1` LTS（commit `941629326e`）
  - 内置 V8 `14.6.202.34`（`deps/v8/`）
  - 内置 libuv `1.52.1`（`deps/uv/`）
  - 内置 Undici `8.14.1`（`deps/undici/`）

全书逐条核对上述源码树中的真实常量与行为变化（如 `Buffer.poolSize` 升至 64 KiB、`defaultHighWaterMarkBytes` 升至 64 KiB、`kScavengerDefaultMaxCapacity` 升至 32 MiB、Wasm `kFullGuardSize32` 收窄至 8 GiB、`v8_enable_sandbox = 0` 默认配置、libuv `io_uring` `epoll_ctl` 批处理默认开而 SQPOLL 默认关、V8 14.6 以四层防御替代旧 `kMaxDeoptCount` 等）。

## 目录结构

| 路径 | 内容 |
|---|---|
| `book/README.md` | JS-00 总览、阅读路线与问题速查 |
| `book/NN-slug.md` | 第 NN 篇正文，文件名编号与标题里的 `JS-NN` 一致 |
| `book/assets/NN-slug/fig-KK.svg` | 配图 SVG（已生成可直接浏览） |
| `figures/NN-slug/KK.json` | 配图 spec：判断句标题、结构要素、数字与来源 |
| `probes/` | 单命令编译器/运行时探针，说明见 [`probes/README.md`](probes/README.md) |
| `book.json` | 篇号前缀、阶段名与门禁阈值 |
| `tools/check_book.py` | 全书门禁：标题格式、引用一一对应、配图标题对账、Runbook 清单、篇幅与禁用词 |
| `tools/build_figures.py` | 从 spec 生成 SVG；`--check` 校验已提交的 SVG 是否与 spec 一致 |
| `mkdocs.yml`、`docs-site/` | 在线阅读站配置、构建钩子与锁定依赖 |

## 本地校验

```bash
python3 -m unittest discover -s tools     # check_book 单测
python3 -m unittest discover -s docs-site # MkDocs 构建钩子单测
python3 tools/check_book.py --all         # 全部 Markdown 门禁检查
python3 tools/build_figures.py --check    # 配图 spec ↔ SVG 一致性
```

## 限制

- 所有事实只用公开来源。「公开事故」标【公开事故】并附复盘或通告链接；按机制构造的算例标【示意】，参数与算式在正文给出；`probes/` 仅作机制层面的可复现观察，不替代真实线上负载压测。
- 内存尺寸与常量锚定 64 位 Node.js `v26.15.1`（非压缩默认配置）及明确标注的 Chrome 指针压缩对比基线，不替代真实线上流量的基准压测。
- V8 与 Node.js 持续快速演进，内部行号与实验标志可能随上游版本变化。如发现过期或疏漏，欢迎提 Issue。

## 许可

[MIT](LICENSE)。文中引用的官方文档、源码注释与公开技术复盘，版权归原作者所有。
