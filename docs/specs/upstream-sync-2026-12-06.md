# 上游同步记录：2026-12-06（Search 1.0.26）

- **上游镜像同步**：`ChasLui/Search:main` 快进至 `driceroland/Search:main` 精确提交 `9c20e42a8be695ea2066c4e65230edb42d37f8f3`（原 `2d00504646b0ed38c2192b8816b99496eb08bd4c`，共 8 个提交，无分叉）。
- **目标开发分支**：`ChasLui/Search:chaslui-dev`（基线 `4ad01c71724679d6a107ce995a984faab5619130`）。
- **同分支附加修复**：`ce785a57`（修复实包验收发现的 2 处网络优化行为回退：`Extensions.swift` 挂起扩展更新每日复弹窗与 `AgentControl.swift`/`PageHands.swift` `wait_for` 观测脚本 JS 语法错误，以及 `NetAISyncOptTests` 回环测试服务器 POST body 排干）。

## 逐提交核对清单（8/8 全部移植）

| 上游 SHA | 标题 | 处理结果 | Fork 适配说明 |
| --- | --- | --- | --- |
| `00926ddb` | Triage 6 Dec（#2134 / #2137 / #2141 / #2142 / #2140 / #2130） | 已移植（`46e72b59`） | 解决 `ShortcutsPage.swift` 与 fork 本地化冲突，保留 `Command.found(by:key:)` 菜单搜索并同时支持中文本地化标题与分区名匹配；补充 `settings.tabs.sleep.dimWaitingPins.{title,detail,more}` 中英文资源。 |
| `d258ee38` | Glass: no light line down the column's edge beside an edge-to-edge page (idea 1829) | 已移植（`5ccefa52`） | 零冲突应用，保留 `GlassColumnEdgeTests`。 |
| `26cce2d2` | Agents: the question says plainly when an agent named no space or profile (#2147) | 已移植（`897e1fe4`） | 解决 `AgentBanner.swift` 与 fork 本地化冲突，新增 `AgentQuestion.detail(program:askedFor:language:)` 同步更新 `agent.details` 与 `agent.details_from` 中英文文案。 |
| `1baef352` | CHANGELOG: the agent question's place when none was named (#2147) | 已移植（`b89bb716`） | 零冲突应用。 |
| `9227316a` | No crash on macOS 15 as tabs open, change or have their address typed in (#2139) | 已移植（`20fa9e66`） | 零冲突应用，保留 `Windows.swift`、`SplitView.swift` 及 `BrowserViewConstraintsTests`/`PaneLayersGeometryTests`；已核对不破坏 `docs/specs/window-drag-tiling-upstream.md` 与 `docs/specs/tab-bar-grouping-performance.md`。 |
| `c82ceba0` | Search 1.0.26 (`VERSION`) | 已移植（`ef211c67`） | 版本号升至 `1.0.26`。 |
| `5dd6282e` | Search 1.0.26: CHANGELOG section, notes and What's New | 已移植（`68e8ef79`） | 零冲突应用，补充 `whatsnew.release.1.0.26.*` 与 `whatsnew.notes.1.0.26.*` 中英文资源并通过 `check-localization.py`。 |
| `9c20e42a` | Updates: the feed is signed with ML-DSA, its key in the app (1.0.26) | 已移植（`da123e5a`） | 零冲突应用，保留 `Updater.swift` 的 304 周期检查优化及启动/手动完整 ML-DSA-65 验证。 |

## Fork 规格复核

- `docs/specs/interface-localization-upstream.md`：全部新增设置、Agent 提示与 1.0.26 更新日志已补齐 `en.lproj` / `zh-Hans.lproj`，`python3 Tests/check-localization.py` 通过。
- `docs/specs/tab-bar-grouping-performance.md` & `docs/specs/window-drag-tiling-upstream.md`：`9227316a` 仅修复 macOS 15 约束重入与 `PaneLayers` 负尺寸几何，未改变标签栏虚拟化或窗口拖拽/平铺逻辑。
- `docs/specs/extension-performance-upstream.md` & `docs/specs/extension-popup-motion-upstream.md`：无上游冲突，保持扩展性能与弹窗动效优化完整。
- `docs/specs/local-cdn-upstream.md`：维持不发布本地 CDN 决定，未引入任何相关代码。
