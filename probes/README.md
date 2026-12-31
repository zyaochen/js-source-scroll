# JavaScript 源码长卷 · 单命令探针集（`probes/`）

本目录提供 6 条单命令探针，使用本机 `node` 直接观察《JavaScript 源码长卷》中的 V8 优化/去优化、Hidden Class 与 ElementsKind、Ignition 字节码、Orinoco GC、CPU 采样剖析与 libuv 线程池调度。

> 说明：`probes/` 用于机制层面的可复现观察，不是正文示意算例的基准复算脚本；不同 Node.js / V8 版本输出细节可能略有差异（书中基线为 Node.js v26.15.1 / V8 14.6）。

## 探针清单

| 脚本 | 观察机制 | 所需工具链 | 对应篇目 |
|---|---|---|---|
| `bash probes/01-trace-opt-deopt.sh` | `--trace-opt --trace-deopt` 观察单态优化后突遇新对象形态触发去优化 | `node` | JS-07, JS-10 |
| `bash probes/02-hidden-class.sh` | `--allow-natives-syntax` 对比同序属性（Fast）与 `delete` 退化字典模式 | `node` | JS-02, JS-03 |
| `bash probes/03-ignition-bytecode.sh` | `--print-bytecode --print-bytecode-filter=addPair` 查看 Ignition 寄存器字节码 | `node` | JS-06 |
| `bash probes/04-trace-gc.sh` | `--trace-gc` 观察 Scavenger 新生代与 Major GC 回收日志 | `node` | JS-12, JS-13 |
| `bash probes/05-cpu-prof.sh` | `--cpu-prof` 生成 V8 CPU profile JSON 并统计采样帧数 | `node` | JS-22 |
| `bash probes/06-libuv-threadpool.sh` | 对比 `UV_THREADPOOL_SIZE=1` 与 `4` 下并发 `crypto.pbkdf2` 墙钟耗时 | `node` | JS-16 |
