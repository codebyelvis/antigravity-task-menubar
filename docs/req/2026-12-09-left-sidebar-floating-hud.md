---
req_id: 2026-12-09-left-sidebar-floating-hud
status: passed
verify_cmd: "bash scripts/verify.sh"
allowed_paths: [".gitignore", "README.md", "Sources/**", "Tests/**", "plugin/**", "scripts/**", "docs/req/2026-12-09-agy-task-menubar.md", "docs/req/2026-12-09-fix-pretooluse-allow-contract.md"]
verify_mode: auto
---

# 实现方案 B：吸附在 Antigravity 左侧栏的零风控高亮悬浮条（NSPanel）

## 需求与边界

在 agy-task-menubar 现有零风控底座上增量实现方案 B：原生非激活置顶悬浮条（NSPanel），零额外系统权限通过 CGWindowListCopyWindowInfo 自动吸附在 Antigravity 窗口左侧栏底部（支持手动拖拽停靠、一键折叠为单行胶囊、空闲自动隐藏、待确认自动亮橙红置顶提醒、点击条目切回 Antigravity 并复制标题）。修改 Sources/Core/Models.swift、新增 Sources/Core/HUDLayout.swift 与 Sources/App/FloatingHUDController.swift，集成至 MenuBarController.swift 与 main.swift，同步扩展 Tests/StateMachineTests.swift、scripts/build.sh、scripts/verify.sh 与 README.md。非目标：不修改 app.asar、不做 CDP 注入、不碰 OAuth、不改动 ~/.gemini/config/hooks.json。

### 用户原话硬约束

1. 采用方案 B（吸附在 AGY 左侧栏区域的高亮悬浮条），解决左侧栏进程显示不友好问题；2. 严格保持零风控、零第三方依赖，不破坏已有 Hook 零拦截契约。

### Agent 提炼默认假设

1. 通过 CGWindowListCopyWindowInfo 零权限读取 Antigravity 窗口几何并默认吸附在左侧栏左下角，支持拖拽固定与菜单栏一键切回自动吸附；2. 全部空闲时自动隐藏零打扰，有运行中/待确认任务时立即浮现，支持一键折叠为单行胶囊与临时关闭（新待确认任务到达时自动重新唤醒）；3. 保留现有顶部菜单栏图标作为控制入口与双保险。

## 验收标准

1. 命令验收：`bash scripts/verify.sh` 退出码为 `0`。
1. swiftc -O -warnings-as-errors 编译通过，新增 Sources/Core/HUDLayout.swift 与 Sources/App/FloatingHUDController.swift 零警告；2. MonitorConfig 向后兼容旧版 config.json 解码，HUDLayoutCalculator 纯函数覆盖 CG->AppKit 坐标换算、多屏/贴边 clamp、自定义停靠、空闲自动隐藏与新待确认唤醒单测全通过；3. 离线渲染 --render-preview 除原有 5 张菜单栏徽标外，同步生成 hud_expanded.png 与 hud_collapsed.png 两张 @2x 浮条预览图且像素颜色断言命中高饱和橙红/翠绿与深色卡片底色；4. 现有 10 项单测、PreToolUse allow 与 4 重 fail-open E2E、零风控静态审计全部保持全绿，verify.sh 退出码为 0。
