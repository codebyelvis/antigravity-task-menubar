---
req_id: 2026-12-09-agy-task-menubar
status: passed
verify_cmd: "bash scripts/verify.sh"
allowed_paths: [".gitignore", "README.md", "Sources/**", "Tests/**", "plugin/**", "scripts/**"]
verify_mode: auto
---

# 自建零风控 macOS 菜单栏 AGY 后台任务彩色监控条

## 需求与边界

在独立仓库 `本仓库根目录` 实现零第三方依赖的原生 Swift/AppKit macOS 菜单栏状态监控条与官方 AGY Hook 插件（Sources/**、Tests/**、plugin/**、scripts/**、README.md、.gitignore）。核心实现：官方 6 事件只观测 Hook 状态追踪、区分运行中(running)与待确认(waiting)的零误报状态机、高饱和 Retina 双色胶囊徽标渲染、下拉任务详情菜单及一键激活 Antigravity App、单实例互斥与防僵尸自愈、可选内存态本地 ConversationService 只读对账（绝不落盘凭据）。非目标：不修改 AGY 客户端本体或 app.asar、不使用 CDP 注入、不访问任何外部云端接口、不改动 ~/.gemini/config/hooks.json。

### 用户原话硬约束

1. 自建零风控 macOS 菜单栏彩色监控条，原生常驻顶部栏，零额外第三方依赖，高亮运行中/待确认状态；2. 菜单栏高饱和彩色徽标，一眼区分运行中 vs 待确认数量；3. 绝不触发 AGY 风控（零 OAuth 抓取、零云端未公开接口、零 CDP/app.asar 篡改）。

### Agent 提炼默认假设

1. 源码独立存放于本仓库根目录，部署脚本将其安装为官方 AGY 插件 ~/.gemini/config/plugins/agy-task-menubar/ 并注册 macOS LaunchAgent 常驻；2. ask_question/ask_user 等交互工具在 PreToolUse 立即标 waiting，write/edit 类工具 >4s 未 PostToolUse 升格 waiting，run_command 超过 clamp(WaitMsBeforeAsync,5000,10000)+4000ms 未 PostToolUse 升格 waiting；3. 若 Hook 环境含官方 ANTIGRAVITY_LS_ADDRESS 与 ANTIGRAVITY_CSRF_TOKEN 仅在内存中只读对账 ConversationService/ListConversations 且不写盘 Token，无则纯本地降级；4. 下拉菜单点击任务条目可置前 Antigravity.app 并复制标题。

## 验收标准

1. 命令验收：`bash scripts/verify.sh` 退出码为 `0`。
1. 零第三方依赖原生 Swift 编译（scripts/build.sh）以严格警告检查通过，生成单一可执行文件 build/agy-task-menubar；2. 全量 Swift 状态机与渲染单元测试（Tests/StateMachineTests.swift）全部通过（0 失败），覆盖 SessionStart/PreInvocation/PreToolUse/PostToolUse/PostInvocation/Stop 全生命周期、交互工具即时 waiting、run_command 与文件写入审批超时升格及正常执行零误报、fullyIdle=false 保活、PID/mtime 防僵尸收敛、并发原子写安全、LS 只读快照对账与零 Token 落盘；3. 真实二进制 CLI 端到端测试：通过 stdin 喂入真实 AGY Hook JSON 验证 stdout 严格返回合法 protojson（PreToolUse 返回 {}、Stop 返回 {"decision":""}），--status --json 输出准确计数，单实例锁生效；4. 离线 Retina 徽标渲染（--render-preview）成功输出 idle/running/waiting/both 4 张非空高亮 PNG 且像素颜色断言命中高饱和翠绿与橙红通道；5. 静态安全与零风控检查确认仓库零 OAuth/CDP/app.asar/外网请求，plugin.json 与 hooks.json 合法；6. verify.sh 退出码为 0。
