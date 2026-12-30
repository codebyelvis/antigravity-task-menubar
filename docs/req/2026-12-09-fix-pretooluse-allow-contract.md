---
req_id: 2026-12-09-fix-pretooluse-allow-contract
status: passed
verify_cmd: "bash scripts/verify.sh"
allowed_paths: [".gitignore", "README.md", "Sources/**", "Tests/**", "plugin/**", "scripts/**", "docs/req/2026-12-09-agy-task-menubar.md"]
verify_mode: auto
---

# 修复 agy-task-menubar PreToolUse Hook 返回空 JSON 导致其他任务被拦截的根因

## 需求与边界

修复线上 P0 问题：PreToolUse Hook 返回 {} 导致 AGY 触发 tool call denied by pre-tool hook 拦截其他会话工具调用。修改 Sources/Core/Models.swift 使 PreToolUse 显式输出 {"decision":"allow"}；加固 plugin/hooks.json 使用 PLUGIN_ROOT + 默认插件绝对路径双查找及 fail-open 兜底壳；在 Tests/StateMachineTests.swift 与 scripts/verify.sh 固化 PreToolUse allow 与缺失二进制 fail-open 断言，并更新 README.md。非目标：不修改状态机业务语义或 UI 渲染，不改动 ~/.gemini/config/hooks.json。

### 用户原话硬约束

1. 修复导致其他任务 hook 拦截无法推进的根因，确保 agy-task-menubar 绝不拦截任何工具调用；2. 继续推进 agy-task-menubar 完成验证与部署生效。

### Agent 提炼默认假设

1. PreToolUse 在 AGY 运行时中显式返回 {"decision":"allow"} 与本机 harness-guard/readonly-review-guard/codeisland 一致，不削弱其他安全 Hook 的 deny 策略；2. 部署后需用真实 agy -p 会话端到端验证工具调用零拦截且状态捕获正常。

## 验收标准

1. 命令验收：`bash scripts/verify.sh` 退出码为 `0`。
1. Sources/Core/Models.swift 中 HookEvent.preToolUse.protoResponseJSON 显式返回 {"decision":"allow"}；2. plugin/hooks.json 全部 6 个事件均优先解析 PLUGIN_ROOT 并回退至默认插件绝对路径，且 PreToolUse 在二进制缺失或异常时仍严格 fail-open 输出 {"decision":"allow"}；3. Tests/StateMachineTests.swift 全部 10 项单测及 scripts/verify.sh 真实二进制 E2E（含 PreToolUse allow 断言与 hooks.json 缺失二进制 fail-open 断言）全绿，verify.sh 退出码为 0。
