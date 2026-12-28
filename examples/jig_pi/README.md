# jig-pi v0.1 — Formally Verified Minimal Coding Agent

`jig-pi` 是 Jig 语言（Wave 12 v3.0，零 GC、契约验证系统编程语言）的首个端到端真实系统级示例项目，以极简 coding agent [`pi`](https://github.com/badlogic/pi-mono) 为设计参考，同时验证了 Jig 通过 `--link-zig` 直接复用 **Zig 0.13 标准库生态** 的双层架构模式。

## 架构设计：纯验证内核 + 薄 Zig 生态桥接

```
examples/jig_pi/
├── core/                  # 100% --forbid-unsafe --lock-specs（327 VCs proved, 0 refuted）
│   ├── state.jig          # Agent 状态机 (pending/running/blocked/completed/orphaned) + 工具队列
│   ├── edit_core.jig      # 精确文本匹配替换（byte_cursor 风格、零越界、零可变别名）
│   ├── trunc_core.jig     # UTF-8 边界安全的 50 KB / 2,000 行有界截断 + 行范围切片
│   ├── jsonl_core.jig     # Arena(SessionEntry) 会话管理 + token 预算上界 struct invariant
│   ├── protocol.jig       # SSE 帧解析（TOOL|read/write/edit/bash 与 FINAL）
│   └── *.lock.json        # 规格锁文件（防止契约静默退化）
├── zig_bridge/
│   └── pi_bridge.zig      # Zig 0.13 生态桥接：std.http.Client(TLS/SSE)、std.process.Child、std.json
├── shell/
│   ├── bridge_ffi.jig     # 极薄 extern fn ABI 声明（仅此层声明 unsafe_ffi）
│   └── main.jig           # CLI 入口（-p Print 模式 / --mode json 事件流 / --session JSONL）
├── demo_workspace/        # 自包含演示项目（含故意埋入 bug 的 calc.py 与 test_calc.py）
├── tests/e2e_mock.py      # 全量自动化验证 + c11/qbe 字节级差分测试
└── demo.sh                # 一键端到端演示脚本
```

## Z3 形式化验证覆盖（`--forbid-unsafe --lock-specs`）

| 模块 | SMT Proved | Refuted | Proven Bounds | 核心契约 |
| :--- | :---: | :---: | :---: | :--- |
| `core/state.jig` | 41 | 0 | 2 | 非法状态转移禁止、队列长度与轮次单调不变量 |
| `core/edit_core.jig` | 70 | 0 | 8 | 精确子串查找与零越界拼接（满足 `E_MUT_ALIAS`） |
| `core/trunc_core.jig` | 45 | 0 | 4 | 50 KB (51,200B) / 2,000 行硬截断 + UTF-8 安全回退 |
| `core/jsonl_core.jig` | 24 | 0 | 0 | `used_tokens <= max_tokens` 预算不变量 + `Arena` 零泄漏 |
| `core/protocol.jig` | 147 | 0 | 36 | 无动态分配的 SSE 协议解析与全切片边界证明 |
| **合计** | **327** | **0** | **50** | **纯验证内核 0 `unsafe`、0 逃逸引用** |

## 快速开始

### 1. 一键运行完整离线演示（无需 API Key）

```bash
bash examples/jig_pi/demo.sh
```

演示脚本会在临时目录中自动完成 6 个步骤（不破坏仓库内 `demo_workspace/`）：
1. 对 5 个核心模块执行 `jig verify --forbid-unsafe --lock-specs`。
2. 分别使用 `c11` 和 `qbe` 后端通过 `--link-zig` 编译原生二进制 `jig-pi`。
3. 在修复前运行 `python3 test_calc.py`，复现 `calc.py` 的折扣计算 bug（20% vs 10%）。
4. 运行 `jig-pi --mode json --session session.jsonl`，实时打印 6 轮完整闭环：`read -> bash(FAIL) -> edit -> bash(PASS) -> write(FIX_REPORT.md) -> final`。
5. 输出 `diff -u` 补丁、修复后 `ALL 3 TESTS PASSED` 结果、`FIX_REPORT.md` 与 `session.jsonl` token 预算记录。
6. 在 `qbe` 后端上实测 70 KB 与 3,000 行输出被精确截断至 `51,200 bytes` / `2,000 lines`。

### 2. 编译与手动运行

```bash
# 编译（支持 --backend=c11 或 --backend=qbe）
./zig-out/bin/jig build --backend=c11 \
  --link-zig=examples/jig_pi/zig_bridge/pi_bridge.zig \
  -o /tmp/jig-pi \
  examples/jig_pi/shell/main.jig
```

#### Print 模式 (`-p`)

```bash
JIG_PI_MOCK_SSE=examples/jig_pi/demo_workspace/mock_fix_sse.txt \
  /tmp/jig-pi -p "Fix calc.py" --session /tmp/session.jsonl
```

#### JSON / RPC 事件流模式 (`--mode json`)

```bash
echo "Fix calc.py" | \
  JIG_PI_MOCK_SSE=examples/jig_pi/demo_workspace/mock_fix_sse.txt \
  /tmp/jig-pi --mode json --session /tmp/session.jsonl
```

### 3. 连接真实 LLM（DeepSeek / OpenAI / 本地 Ollama）

不设置 `JIG_PI_MOCK_SSE` 时，`pi_bridge.zig` 自动通过 Zig `std.http.Client` 发起真实 `/chat/completions` 流式 SSE 请求，并维护多轮对话历史：

```bash
# DeepSeek API
export OPENAI_BASE_URL="https://api.deepseek.com/v1"
export OPENAI_API_KEY="sk-..."
export OPENAI_MODEL="deepseek-chat"
/tmp/jig-pi -p "Read calc.py, fix the discount bug, and run test_calc.py"

# 本地 Ollama / vLLM（localhost 无需 API Key）
export OPENAI_BASE_URL="http://127.0.0.1:11434/v1"
export OPENAI_MODEL="qwen2.5-coder:14b"
/tmp/jig-pi --mode json <<< "Inspect calc.py and fix the failing test"
```

### 4. 运行自动化 E2E 与双后端差分测试

```bash
python3 examples/jig_pi/tests/e2e_mock.py
```
