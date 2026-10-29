# EntryView 历史记录批量删除开发计划

> 功能：条目详情页（EntryView）"历史记录"Tab 支持多选历史版本并一键批量删除。
>
> 编写日期：2026-10-30 | 目标版本：2.4.0 | 涉及模块：entry（UI 层为主，kdbxweb 零改动）

---

## 一、背景与目标

### 1.1 背景

条目每次保存都会 `pushHistory()` 产生一条历史版本。当前 EntryView 的"历史记录"Tab（`EntryView.ets:768-808`）只能**点击单条 → 进入历史详情页 → 删除该条**（`EntryView.ets:399-425`）。当某条目累积几十条历史（如频繁修改密码、TAN 条目）时，逐条进出删除效率极低。

### 1.2 目标

1. 历史记录 Tab 支持**进入选择模式**：逐项勾选、全选/取消全选；
2. 底部操作栏一键**批量删除**选中历史，带确认对话框；
3. 删除后自动清理孤儿附件、保存数据库、刷新列表；
4. 交互与现有 `DatabaseView` 批量选择模式（条目/分组批量删除）保持一致，复用 `SelectionModeBar` 组件与既有文案资源。

### 1.3 非目标（本期不做）

- 按"保留最近 N 条 / 最近 N 天"的规则化清理（KeePass `db.cleanup({ historyRules: true })` 已具备能力，可作为后续"历史清理"设置项单独排期）；
- 回收站式"撤销删除"（KDBX 历史删除是即时 tombstone，无回收站语义）；
- 历史详情页（`selectedHistoryIndex >= 0` 视图）内的批量操作。

---

## 二、现状分析（可复用的基础）

| 已有能力 | 位置 | 复用方式 |
|---|---|---|
| 历史列表数据 `@State historyEntries: Array<EntryHistoryView>`（含 `index`/`date`/`historyId`） | `EntryView.ets:22-26, 47, 306-327` | 直接扩展；`index` 为 `entry.history` 正序原始索引，`historyId` 可作选中集合 key |
| 单条历史删除链路：`removeHistory` → `cleanupOrphanedBinaries` → `saveDatabaseFromUi` | `EntryView.ets:399-425` | 批量删除完全复刻此链路，仅把"单索引"换成"索引集合" |
| kdbxweb `KdbxEntry.removeHistory(index, count = 1)`（含 tombstone 写入） | `libs/kdbxweb/src/main/ets/format/kdbx-entry.ts:331-341` | **零改动**；逐条调用即可（tombstone 语义与 KeePass 一致） |
| 批量选择模式状态机（进入/退出/切换/全选） | `DatabaseView.ets:1338-1400` | 交互范式照搬，实现按历史场景精简 |
| 底部选择操作栏组件 | `components/SelectionModeBar.ets` | 复用并扩展：新增 `showMove` 开关（历史场景隐藏"移动"） |
| 批量删除确认对话框模式 | `DatabaseView.ets:1484-1504` | 照搬（`showAlertDialog` + `batch_delete_confirm_message` 带数量占位） |
| 文案资源：`select_all_button`（全选）/ `deselect_all_button`（取消全选）/ `batch_delete_confirm_message`（确定要删除 %d 个项目吗？） | `resources/*/element/string.json` | 复用；另需新增 2 条历史专属文案（见 4.4） |
| 保存回调 `ToastSaveDatabaseCallback.wrap()` | `workers/callback/ToastSaveDatabaseCallback.ets` | 复用（成功/失败均有 toast） |
| 空态展示（`no_history`） | `EntryView.ets:788-805` | 全部删除后自动回落到该空态，无需改动 |

### 2.1 关键约束

1. **索引方向**：`historyEntries` 按 `lastModTime` **倒序**展示（最新在前，`EntryView.ets:326`），而 `entry.history` 数组为正序。删除时必须使用 `EntryHistoryView.index`（原始索引），且**从大到小**逐个删除，避免前面的删除导致后续索引位移。
2. **V1 状态观测**：`EntryView` 是 V1 `@Component`，`@State` 对 `Set`/`Map` 的 `add`/`delete` **不触发** UI 刷新，必须整体替换赋值（参照 `DatabaseView.ets:1368-1374` 的 `new Map(...)` 模式）。
3. **并发刷新**：`onDatabaseUpdate`（`EventBus.DATABASE_UPDATE`/`DATABASE_RELOAD`）会调 `loadEntry()` 重建 `historyEntries`，选择模式期间若触发会丢失勾选状态。现有代码在 `selectedHistoryIndex >= 0` 时跳过 reload（`EntryView.ets:54-59`），选择模式需**同样短路**。
4. **tombstone 语义**：`removeHistory` 每次调用都会 `addHistoryTombstone` 写入 `DeletedObject`，用于同步合并时正确处理"远端历史删除"。逐条删除产生的多个 tombstone 是**预期正确行为**，不可为省事直接 `entry.history = []`（会丢失 tombstone，导致 WebDAV/S3 多端同步时历史"复活"）。

---

## 三、交互设计

### 3.1 选择模式入口（两个，互补）

| 入口 | 触发方式 | 初始状态 |
|---|---|---|
| "管理"文字按钮 | 历史记录 Tab 列表顶部（"历史记录"Tab 内容区顶部新增一行工具栏，右侧"管理"） | 进入选择模式，无预选 |
| 长按历史项 | 历史项 `LongPress` 手势 | 进入选择模式并**预选该项** |

与 `DatabaseView` 的"菜单 → 选择"入口习惯一致，长按为快捷路径。

### 3.2 选择模式 UI

```
┌─────────────────────────────────────┐
│  [×] 已选 3 条        全选 | 取消全选 │  ← 顶部工具栏（替换"管理"按钮位置）
├─────────────────────────────────────┤
│  ☑ [时钟图标] 历史版本 #5  2026-10-28 │  ← 每项左侧 Checkbox，
│  ☐ [时钟图标] 历史版本 #4  2026-10-25 │     点击整行 = 切换勾选
│  ☑ [时钟图标] 历史版本 #3  2026-10-20 │     （不再跳转详情）
│  ...                                │
├─────────────────────────────────────┤
│       [ 删除 ]        [ 取消 ]       │  ← 底部悬浮操作栏
└─────────────────────────────────────┘
```

- 顶部工具栏：左侧已选计数（`selected_count`），右侧"全选/取消全选"（复用既有文案，随选中态切换）；
- 历史项：左侧新增 `Checkbox`（选中态与 `selectedHistoryIds` 双向同步），右侧箭头隐藏；点击行为从"跳详情"切换为"切换勾选"；
- 底部栏：复用 `SelectionModeBar`，隐藏"移动"按钮（新增 `showMove` 属性），保留"删除"（红色，无选中时置灰）与"取消"（退出选择模式）；
- 返回键/返回手势：退出选择模式（拦截一次返回，不退出页面）——若实现成本高可降级为不拦截，列为可选优化。

### 3.3 批量删除流程

```
点击"删除"（选中数 > 0）
  → showAlertDialog 确认（"确定要删除 %d 条历史记录吗？"）
      取消 → 关闭对话框
      确定 → executeBatchDelete()
           → 取原始 entry（KdbxUtils.getEntry，当前视图）
           → 选中索引按降序排序，逐个 entry.removeHistory(index)
           → KdbxUtils.cleanupOrphanedBinaries(database)   // 清理孤儿附件
           → exitSelectionMode()                            // 先退出，解除 reload 短路
           → loadEntry()                                   // 重建 fields/historyEntries
           → KdbxSaveService.saveDatabaseFromUi(ToastSaveDatabaseCallback.wrap({...}))
```

- 删除**不 pop 页面**（与单条历史删除不同：单条删除发生在详情页需返回；批量删除发生在当前条目页，删除后原地刷新）；
- 保存失败：toast 提示（`ToastSaveDatabaseCallback` 已处理），内存数据保持已删状态，与项目既有"先内存后持久化"模式一致，下次保存自动补持久化；
- 全部历史删完后，列表区回落到既有 `no_history` 空态；
- 确认对话框使用新文案 `history_batch_delete_confirm_message`（区分于条目/分组的 `batch_delete_confirm_message`，明确单位是"条历史记录"）。

---

## 四、详细改动清单

### 4.1 `components/SelectionModeBar.ets`（扩展，向后兼容）

新增属性：

```typescript
/** 是否显示"移动"按钮（默认 true；历史批量删除场景传 false） */
showMove: boolean = true;
/** 选中数量（用于删除按钮文案/可用性，可选增强） */
```

- `if (this.showMove)` 包裹"移动"按钮（模式与既有 `showRestore` 一致）；
- `DatabaseView` 调用处不传新属性，行为不变。

### 4.2 `pages/EntryView.ets`（主要改动）

**新增状态**（V1 `@State`，整体替换赋值保证刷新）：

```typescript
@State isHistorySelectMode: boolean = false;          // 是否处于历史选择模式
@State selectedHistoryIds: Set<string> = new Set();   // 选中的 historyId 集合（key = historyEntry.uuid.id）
```

**新增方法**（命名与 `DatabaseView` 对齐）：

| 方法 | 职责 |
|---|---|
| `enterHistorySelectionMode(historyId?: string)` | 置 `isHistorySelectMode = true`，可预选一项 |
| `exitHistorySelectionMode()` | 清空集合并退出 |
| `toggleHistorySelection(historyId: string)` | 切换勾选（`new Set(...)` 整体替换） |
| `isAllHistorySelected(): boolean` | `historyEntries.length > 0 && selectedHistoryIds.size === historyEntries.length` |
| `selectAllHistory()` / `deselectAllHistory()` | 全选 / 取消全选（整体替换赋值） |
| `confirmBatchDeleteHistory()` | 确认对话框（数量 = `selectedHistoryIds.size`） |
| `executeBatchDeleteHistory()` | 降序逐个 `removeHistory` → 清孤儿附件 → 退出选择模式 → `loadEntry()` → 保存 |

**修改点**：

| 位置 | 改动 |
|---|---|
| `onDatabaseUpdate`（54-59 行） | 短路条件追加 `|| this.isHistorySelectMode`，选择期间不 reload |
| `HistoryItem` Builder（459-503 行） | 选择模式下：左侧渲染 `Checkbox`（`.select(this.selectedHistoryIds.has(item.historyId))`，`onChange` 调 `toggleHistorySelection`）、隐藏右箭头；整行 `onClick` 改为切换勾选；追加 `LongPressGesture`（非选择模式时进入并预选） |
| 历史 TabContent（768-808 行） | 顶部插入工具栏：非选择模式显示右侧"管理"按钮；选择模式显示"已选 N 条 + 全选/取消全选"；底部挂 `SelectionModeBar({ showMove: false, ... })` |
| `loadHistory()`（306-327 行） | 无需改动（`historyId` 已采集）；但 `executeBatchDeleteHistory` 删除后需重调 `loadEntry()` 触发其重建 |

### 4.3 kdbxweb / KdbxUtils

**零改动**。`removeHistory(index, count)`、`cleanupOrphanedBinaries`、保存链路全部现成。

> 备选（本期不采用）：在 `KdbxUtils` 增加 `removeHistoryBatch(entry, indexes: number[])` 静态工具。删除逻辑仅 10 行且单点使用，直接放页面内即可；若后续"历史清理规则"功能落地再上提。

### 4.4 字符串资源（`resources/base` + `resources/zh_CN`，en_US 如有同步）

| name | base（en） | zh_CN |
|---|---|---|
| `history_batch_delete_confirm_message`（新增） | `Are you sure you want to delete %d history entries?` | `确定要删除 %d 条历史记录吗？` |
| `history_manage_button`（新增） | `Manage` | `管理` |
| `selected_count`（新增） | `%d selected` | `已选 %d 条` |
| `select_all_button` / `deselect_all_button` / `delete_button_text` / `cancel_button_text` / `dialog_confirm_title`（复用） | — | 全选 / 取消全选 / 删除 / 取消 / 确认 |

> 注：`DatabaseView` 菜单里的"选择"目前是硬编码中文字面量（`DatabaseView.ets:1121`），本功能**新增**资源化的 `history_manage_button`，不顺手改动既有硬编码（控制 diff 范围）。

### 4.5 事件与生命周期

- `aboutToDisappear` 无需新增 off（未新增 EventBus 订阅）；
- 页面被 pop 时选择模式随组件销毁，无残留状态；
- 从历史 Tab 切到"字段"Tab：**保持**选择模式与勾选（状态在组件级，切 Tab 不清空）；返回历史 Tab 可继续操作。若认为易引起困惑，可改为切 Tab 即退出——默认保持，实现最简。

---

## 五、实施步骤（建议 3 个提交）

### M1：组件与资源（`refactor:` / `feat:` 底座）

1. `SelectionModeBar` 增加 `showMove` 属性并条件渲染"移动"按钮；
2. 新增 3 条字符串资源（base + zh_CN）；
3. 验证：`devecocli check arkts` + `devecocli build`，`DatabaseView` 回归无变化。

### M2：选择模式 UI（`feat:`）

1. `EntryView` 新增选择模式状态与 6 个方法；
2. `onDatabaseUpdate` 短路；
3. `HistoryItem` 改造（Checkbox / 行为切换 / 长按手势）；
4. 历史 Tab 顶部工具栏 + 底部 `SelectionModeBar({ showMove: false })`；
5. 验证：`check arkts` + `build` + 真机手工走查（进入/退出/勾选/全选/计数/置灰）。

### M3：批量删除逻辑（`feat:`）

1. `confirmBatchDeleteHistory` 确认对话框；
2. `executeBatchDeleteHistory`：降序删除 → 孤儿附件清理 → 退出选择模式 → `loadEntry()` → 保存；
3. 验证：完整链路真机测试（见第六节用例），覆盖多端同步场景。

---

## 六、测试计划

### 6.1 手工/真机用例（必测）

| # | 用例 | 预期 |
|---|---|---|
| 1 | 历史为空时进入历史 Tab | 无"管理"按钮（或置灰），显示空态 |
| 2 | 点击"管理"进入选择模式 | 出现 Checkbox/顶部计数/底部栏；"删除"置灰 |
| 3 | 长按某历史项 | 进入选择模式且该项已勾选 |
| 4 | 逐项勾选 / 取消 | 计数同步；底部"删除"随选中数启停 |
| 5 | 全选 → 再点变"取消全选" → 点击清空 | 文案与状态正确切换 |
| 6 | 勾选 3 条 → 删除 → 确认 | 3 条消失、列表刷新、toast 保存成功、退出选择模式 |
| 7 | 勾选后点"取消" | 退出选择模式，列表无变化 |
| 8 | 删除全部历史 | 回落 `no_history` 空态 |
| 9 | 批量删除含附件的历史版本 | 附件文件按引用计数正确清理（`cleanupOrphanedBinaries` 日志核对） |
| 10 | 批量删除后退出重进数据库 | 历史仍为删除后状态（持久化成功） |
| 11 | 批量删除后，另一端（WebDAV 桌面端）同步 | 被删历史**不复活**（tombstone 生效） |
| 12 | 选择模式期间触发数据库更新事件（如后台同步完成） | 勾选状态不丢失、列表不闪烁 |
| 13 | 保存失败场景（断网 + 远程库） | toast 失败提示，页面不崩溃；恢复网络后再保存成功 |

### 6.2 自动化（可选，建议补）

- `src/ohosTest/` 增加针对"降序索引删除"的纯逻辑用例（构造 10 条历史、选删第 2/5/8 条，断言剩余 index 与 tombstone 数量）；删除逻辑若直接写在页面内不便单测，是**上提到 `KdbxUtils.removeHistoryBatch`** 的唯一充分理由，M3 时可顺手上提；
- kdbxweb 侧 `removeHistory` 已有充分用例（`kdbx.merge.test.ets:828-866`），无需新增。

---

## 七、风险与注意事项

| 风险 | 影响 | 缓解 |
|---|---|---|
| 索引位移导致删错条目 | **高**（数据错误） | 严格用 `EntryHistoryView.index` 降序删除；M3 代码评审重点；补 6.2 用例 |
| 绕过 `removeHistory` 直接操作 `history` 数组 | 高（多端同步历史复活） | 设计评审禁止；仅允许走 `removeHistory` |
| V1 `@State` Set 不刷新 | 中（勾选 UI 不更新） | 全部整体替换赋值；`check arkts` + 真机走查覆盖 |
| 选择期间 reload 重建列表 | 中（勾选丢失/索引过期） | `onDatabaseUpdate` 短路；删除流程先 `exitSelectionMode` 再 `loadEntry()` |
| `SelectionModeBar` 改动影响 DatabaseView | 低 | `showMove` 默认 true，向后兼容；M1 单独提交便于回滚 |
| 大量历史（数百条）逐条 splice 性能 | 低（O(n²) 但 n 小） | 历史量级通常 < 100；如超预期再合并连续区间调 `removeHistory(index, count)` |

---

## 八、验收标准

1. 历史记录 Tab 可进入/退出选择模式，勾选、全选、计数、置灰行为与 `DatabaseView` 批量操作一致；
2. 批量删除后：列表正确刷新、附件正确清理、数据库保存成功、重进不复活；
3. 多端同步（WebDAV）下被删历史不复活；
4. `devecocli check arkts` 与 `devecocli build` 通过，`DatabaseView` 既有批量操作回归无变化；
5. 新增文案中英文齐全，无硬编码中文。
