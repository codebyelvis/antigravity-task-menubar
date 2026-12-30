# agy-task-menubar

零风控、零第三方依赖的原生 Swift / AppKit macOS 顶部菜单栏 Antigravity 后台任务彩色监控条。

## 核心特性

- **吸附在 Antigravity 左侧栏的高亮悬浮条（NSPanel）**：
  - 无需辅助功能/屏幕录制权限，通过 `CGWindowListCopyWindowInfo` 自动吸附停靠在 Antigravity 窗口左侧栏底部，视线无需离开左侧区域；
  - 全部空闲时自动隐藏零打扰；有运行中/待确认任务时自动浮现高饱和翠绿/橙红描边卡片；
  - 支持一键折叠为单行双色胶囊、任意拖拽停靠并记忆位置、点击任务行一键置前 Antigravity 并复制标题，以及临时关闭后遇到新待确认任务自动唤醒。
- **高饱和双色菜单栏胶囊徽标（双保险 + 控制入口）**：在 macOS 顶部菜单栏用翠绿实心胶囊显示**运行中（Running）**数量，橙红实心胶囊显示**待确认（Waiting）**数量；点开可控制左侧栏浮条显隐、折叠形态与一键恢复自动吸附。
- **零风控纯本地四态架构**：
  - 保留磁盘三态（`waiting / running / idle`）向后兼容；展示层细分为 **待确认（橙红） / 主回合运行（翠绿） / 后台任务 `>_`（青蓝虚线） / 空闲** 四态；
  - 仅通过 Antigravity 官方插件规范（`~/.gemini/config/plugins/agy-task-menubar/hooks.json`）监听 6 个生命周期事件；`PreToolUse` 严格有界锁 fail-open 返回 `{"decision":"allow"}`，绝不拦截其他任务；
  - 通过只读 SQLite（`conversation_summaries.db?mode=ro` + `PRAGMA table_info` 探测 + `PRAGMA data_version` 门控）核验 `not_fully_idle` / `status` / `killed` / `nesting_depth`，彻底根治 `ListConversations` `RUN_STATE_IDLE` 误杀 `1 task running`（`>_`）后台任务及子代理重复计数；
  - 若 Hook 进程继承官方本地回环环境变量 `ANTIGRAVITY_LS_ADDRESS` 与 `ANTIGRAVITY_CSRF_TOKEN`，仅在内存中节流只读调用本地 `ConversationService/ListConversations`（显式拒绝重定向），**绝不落盘 Token**；
  - 严格只读 Accessibility API（零 `AXUIElementSetAttributeValue` 写入）并在独立后台串行队列扫描，带窗口身份/generation 校验与防抖合并，大幅降低常驻 CPU；
  - 零 OAuth 抓取、零外部云端接口、零 `app.asar` 篡改、零 CDP 注入。
- **零误报待确认判定与防僵尸自愈**：
  - `ask_question` / `ask_user` / `notify_user` 等交互工具触发 `PreToolUse` 立即标为橙红待确认；
  - `write_file` / `edit_file` 等本地文件修改工具超过 4s 未 `PostToolUse` 自动升格待确认；
  - `run_command` 超过 `clamp(WaitMsBeforeAsync, 5s, 10s) + 4s` 未 `PostToolUse` 自动升格待确认（`>_`），避免正常后台长命令误报；
  - 结合 `fullyIdle`、CLI 进程 PID 存活检测、`transcript.jsonl` 修改时间与本地 LS 快照双向对账，自动清理幽灵态。
- **下拉任务总览与快捷跳转**：点击菜单栏徽标查看按「待确认 → 运行中 → 最近完成」分组的跨项目会话列表、当前阶段与已耗时；点击条目一键置前 Antigravity 并复制会话标题。

## 构建、验证与安装

```bash
# 编译 + 单元测试 + 真实二进制 E2E + 徽标预览渲染 + 零风控静态审计
bash scripts/verify.sh

# 部署为官方 AGY 插件并注册 macOS LaunchAgent 常驻启动
bash scripts/install.sh

# 完整卸载
bash scripts/uninstall.sh
```
