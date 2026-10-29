# KeePassHO 2.3.0 版本评审报告（dev → main）

> 评审对象：`dev` 分支（HEAD `b51f013f`）相对 `main` 分支（HEAD `5292aef4`，即 2.2.0 发布版）的全部差异
>
> 评审日期：2026-10-29 | 版本：2.3.0（versionCode 2003000）
>
> 评审方式：git 全量 diff 审查（`git diff main...dev`）+ 关联设计文档交叉核对（`docs/feature-gap-analysis.md`、`docs/import-format-expansion-report.md`、`docs/save-pipeline-optimization.md`、`docs/entry-color-prevparent-tan-design.md` 等）

---

## 一、评审概要

| 项 | 结论 |
|---|---|
| 变更规模 | 65 个提交，158 个文件（新增 89 / 修改 67 / 删除 2），+20379 / -1935 行 |
| 主体代码 | 82 个文件，+9520 / -1246 行（entry 主代码 + kdbxweb 库） |
| 测试代码 | 59 个文件，+7360 / -684 行（约占 diff 44%，新增 27 个测试文件） |
| 功能主线 | 条目到期提醒、导入格式扩展、TOTP 二维码导出、KDBX 4.1 语义补全（颜色/恢复原位置/TAN）、大数据库打开与保存性能优化 |
| 总体评价 | **建议通过评审**。功能交付完整、架构扩展点设计良好、测试覆盖充分；存在少量需在发布前确认的风险项（见 §七） |

版本主旨：2.3.0 是一次「功能补齐 + 性能翻身」版本——以三大 KeePass 参考实现为对标（KeePass 2.x / KeePassXC / KeePass2Android），集中补齐导入格式广度与 KDBX 4.1 双向互操作能力，并系统性解决大数据库（11MB / 1491 条目级别）打开与保存的主线程卡顿问题。

---

## 二、功能特性逐项评审

### 2.1 条目到期提醒体系（M1 + M2）

| 项 | 内容 |
|---|---|
| 提交 | `7676e70a`（M1 解锁后提醒）、`0417f01f`（M2 搜索语法 + 剩余天数）、`e36a7665` / `13b7255a` / `ee79c5e9` / `df8c74f9`（UI 打磨） |
| 核心新增 | `services/ExpiryRemindService.ets`（156 行）、`pages/ExpiryReport.ets`（371 行）、`components/ExpiryHintBar.ets` / `HintBanner.ets` |
| 数据支撑 | `DateUtils` 新增 willExpire 系列、`KdbxUtils` 到期搜索、`SettingsService` 新增提醒设置分组 |

**评审意见：**

- ✅ 功能闭环完整：解锁横幅提醒 → 到期报表页（今日/本周/本月分组）→ `is:expired` 搜索语法 → 条目详情剩余天数，四条路径共享同一服务，无状态分裂。
- ✅ 防打扰语义经过两轮迭代（「今日不再提示」→「关闭」按钮），`ExpiryRemindService` 以纯函数风格判定提醒资格，测试覆盖 244 行，包含跨日边界用例（`ExpiryRemindService.test.ets`、`DateUtilsWillExpire.test.ets`）。
- ✅ 提示条组件化（`HintBanner` 基类 → `ExpiryHintBar` / `ChildDbHintBar`），消除了此前 DatabaseView 内联提示条的三处重复。
- ⚠️ 到期报表页为新增路由页（`ExpiryReport`），发布前建议真机核验大库（1000+ 条目）下报表首屏构建耗时。

### 2.2 导入格式扩展（P0-3 / P2-7，M1 ~ M2-6）

| 项 | 内容 |
|---|---|
| 提交 | `4eefd0b7`（首批 CSV 家族）、`11079bd0` / `d6d8fa02`（固定表头 + Keeper/Enpass）、`3db22f24`（JSON 族 + Proton Pass）、`a8327a7d` / `04dbeea3`（列映射向导）、`51ec420c`（编码检测）、`9977d067`（KeePass CSV 直导）、`6b826d3c`（格式提示）、`a1fa4d34`（真实夹具测试） |
| 核心新增 | `sniffing/FormatSignatureLibrary.ets`（379 行，12 条 CSV 签名）、`csvimport/` 六个模型/引擎类、`handlers/import/` 13 个新 handler、`wizard/ImportWizardBridge.ets`、`pages/importwizard/ColumnMappingWizardPage.ets`（670 行）、`catalog/ImportFormatCatalog.ets` |
| 删除 | 旧 `CsvImportHandler.ets`（收敛为签名库数据行，属计划内重构） |

**评审意见：**

- ✅ **架构扩展模型优秀**：以「签名库数据行 + 家族调度器（`CsvFamilyDispatcherImportHandler` / `JsonFamilyDispatcherImportHandler`）+ 注册表驱动 UI」实现零上层改动扩展；新增格式 = 追加一条签名数据，UI/ViewModel/Facade 零改动。`ImportFormatCatalog` 从真实 handler 实例构建清单（单一数据源防漂移），设计考究。
- ✅ 签名评分规则明确（必需表头缺失 → 0 分；不可识别未知列 → 忽略；命中 → 90 分），且顺序即优先级有文档锚定（对齐 KeePass 2.x Norton/TrueKey 与 keeweb 权威表头）。12 个 CSV 来源覆盖 Chrome/Edge/Brave/Opera/Vivaldi/Safari、Firefox、LastPass、1Password、Dashlane、KeePass、Bitwarden、Keeper、Enpass、Proton Pass、Norton、True Key 高频来源，JSON 侧新增 Proton Pass。
- ✅ 列映射向导（四步：文件 → 编码 → 列映射 → 预览）补齐了对 KeePassXC `gui/csvImport` 的差距；编码检测（`CsvEncodingUtils`，UTF-8/GBK）解决中文 Windows 导出文件乱码痛点。
- ✅ **测试充分度突出**：27 个新测试文件中 20 个属导入模块，包括 `PresetCsvImportFormats.test.ets`（904 行，12 CSV × 真实夹具全量断言）、`ImportFixtureFiles.test.ets`（502 行，基于真实导出夹具）、`FormatSignatureLibrary.test.ets`（418 行）。夹具含 17 个真实/仿真导出文件。
- ⚠️ `ColumnMappingWizardPage.ets` 单文件 670 行，UI 状态机较重，后续可拆分预览子组件（非阻断）。
- ⚠️ M3（1Password 1PUX/OpVault、KDB 1.x）未启动，属已知范围外，发布说明不应宣称「支持 1Password 全格式」（当前仅 CSV）。

### 2.3 TOTP 二维码导出

| 项 | 内容 |
|---|---|
| 提交 | `b954c266`（设计）、`815e02db`（TotpQrHelper）、`7f1fdef6`（TotpQrDialog + 入口） |
| 核心新增 | `common/utils/TotpQrHelper.ets`（otpauth:// URL 规范化构建）、`components/TotpQrDialog.ets`（233 行） |

**评审意见：**

- ✅ Helper 与 UI 分离，`TotpQrHelper` 纯函数实现，`TotpQrHelper.test.ets`（160 行）覆盖各字段组合与转义。
- ⚠️ 二维码弹窗展示的是**明文 TOTP secret**（otpauth URI 可被任意扫码器读取），建议确认产品预期（分享场景便利 vs 旁人窥屏风险）；如需收紧可在设置中提供开关（非阻断，与 KeePass2Android 行为一致）。

### 2.4 KDBX 4.1 语义补全：条目颜色 + PreviousParentGroup + TAN（P2-4）

| 项 | 内容 |
|---|---|
| 提交 | `ff3aaf84`（设计）、`7e850a10`（数据层 4.1 拷贝/合并/升级）、`d4fc8169`（回收站恢复原位置）、`e6e3529f` / `3dcbc5f3`（TAN）、`934ec6f1`（颜色渲染）、`952d88e6`（评审问题修复） |
| 核心新增 | `components/TanWizardDialog.ets`（270 行）、`services/TanService.ets`；`KdbxUtils` +287 行（TAN API、恢复原位置 API、parseEntryColor） |
| 数据层 | `kdbx-entry.ts` / `kdbx-group.ts` copyFrom 补全 customData/tags/qualityCheck/previousParentGroup；merge 按 LocationChanged 落地 previousParentGroup；`getMinKdbxVersion()` 4.0→4.1 自动升级 |

**评审意见：**

- ✅ 设计文档先行（643 行），以 G1~G7 差距矩阵驱动，实现与设计一一对应。G3（merge/回滚静默丢字段）属数据丢失级 bug，本版修复后与 KeePassXC 双向互操作不再丢 4.1 字段。
- ✅ 回收站「恢复到原位置」消费 PreviousParentGroup，单项 + 批量入口齐备，`KdbxRestorePreviousLocation.test.ets`（199 行）覆盖恢复语义（含 Kdbx.move 交换语义回归）。
- ✅ TAN 实现遵循 KeePass 官方语义：复制即过期、到期提醒/报表排除 TAN、编号与字段保护。`952d88e6` 修复了首轮评审发现的 UUID 重复、正则注入、编号保护问题——**自评审闭环有效**。
- ✅ `parseEntryColor` 对 fgColor/bgColor 非法值归一化继承默认色，防止脏数据渲染异常。
- ✅ 测试配套完整：`Kdbx41CopyFrom` / `Kdbx41Merge` / `Kdbx41VersionUpgrade` / `KdbxTan` 四个新套件共 812 行。
- ⚠️ 4.0→4.1 自动升级发生在保存时（`getMinKdbxVersion` 触发），老库用户首次保存后文件 minor 版本变化属预期行为，建议在发布说明中提示（部分老旧第三方工具仅识别 4.0）。

### 2.5 大数据库打开/保存性能优化

#### 打开链路

| 提交 | 内容 | 效果 |
|---|---|---|
| `44ad0142` | 熔断小文件主线程直载，统一走 Worker | 消除调度抖动 |
| `f1986eb6` | v4+AES 容器快路径流式解密 | 大批量条目库打开冻结消除 |
| `3efe0287` | v3 容器 O(n²) 扫描修复 + 分段耗时日志 | 11s 卡顿消除 |
| `254d94ed` | 还原期间 HUD 迟到/悬挂修复 + 流式解析进度 | 进度可见 |
| `d983d67f` / `4ba1d79d` | DatabaseView 大库切换分组/搜索卡顿修复；滚动位置保持 | 列表交互流畅 |

#### 保存链路（A/B/C/D 四项，见 `docs/save-pipeline-optimization.md`）

| 项 | 内容 | 效果 |
|---|---|---|
| A | save-ready 容器直存（Worker 免解析免重建落盘） | Worker ~10s → <1s |
| B | argon2 派生密钥预取（上次保存后预计算下轮） | 二次保存免 KDF |
| C | 虚拟 XML（`virtual-xml.ts`，268 行）替代 xmldom DOM | 主线程 KPSN 序列化 11151ms → 4337ms |
| D | DATABASE_UPDATE 单点广播（移除 5 处重复发射） | 页面刷新次数收敛 |

真机（Mate 60 Pro+，11MB v4+AES 库，1491 条目）：**保存全链路 ~22s → ~5.5s**。

**评审意见：**

- ✅ 优化以「门控 + 快路径 + 等价回退」模式推进（`canSavePrebuilt` v4+ChaCha20/AES 门控，v3 及异常路径回退整缓冲），未破坏既有 S6 流式管道语义；`kdbx-save-to-file.test.ets` 含 AES round-trip 用例，密文字节一致性与 ChaCha20 回归均有锚定。
- ✅ `fs.write` 仅接受 ArrayBuffer 的两处确定性缺陷（`writePrebuiltInnerToFile`、`writeBinaryToFile` ProtectedValue 分支）在真机验证中暴露并修复，且完成全仓 `fs.write` 调用点审计——修复彻底，非补丁式。
- ✅ 虚拟 XML 语义与 xmldom 实测行为对齐（textContent 清子节点、空串自闭合、setAttribute 原位保序），有针对性测试。
- ✅ 让出调度统一 4ms 定时器相位（规避 6s 冻结看门狗），并修复零延迟让出失效问题。
- ⚠️ 性能数据均为 **debug 构建**，argon2 原生库 release 下数据需另行校准（设计文档已自注）；发布前建议用 release 包复测关键指标。
- ⚠️ B（密钥预取）引入跨保存周期的内存驻留密钥缓存，已有代次守卫与 `kdfParamsEqual` 校验，但**密钥驻留时长**建议结合「主密码不出主线程」安全基线再确认一次清理时机（锁定时是否清预取缓存）。

### 2.6 UI 重构与工程化

- ✅ 设置页导入导出逻辑抽取为 `DatabaseImportSection` / `DatabaseExportSection` 组件（`587fcaf6`），`SettingDatabase.ets` 减 145 行，符合单一职责。
- ✅ 移动/选择模式栏（`MoveModeBar` / `SelectionModeBar`）与可拖拽 FAB 簇（`DraggableFabCluster`）沉淀为通用组件。
- ✅ i18n 全量同步（base/zh_CN 双份 string.json），无硬编码文案遗漏（抽查）。

---

## 三、架构与代码质量综合评审

| 维度 | 评价 | 说明 |
|---|---|---|
| 扩展性 | ⭐⭐⭐⭐⭐ | 导入模块「签名库数据行 + 注册表驱动」是本版最佳架构决策，后续格式扩展成本降为 O(1) 数据行 |
| 分层 | ⭐⭐⭐⭐ | 数据层（kdbxweb）/业务层（services）/UI（pages+components）边界清晰；`ImportWizardBridge` 隔离了向导与服务层 |
| 测试 | ⭐⭐⭐⭐⭐ | 测试代码占 diff 44%，27 个新测试文件，含真实夹具驱动（904 行 Preset 套件），关键修复均有回归用例 |
| 安全 | ⭐⭐⭐⭐ | 正则注入、字段保护、UUID 唯一性在自评审轮修复；遗留 TOTP QR 明文展示与 argon2 预取缓存两项待确认（见 §七） |
| 性能 | ⭐⭐⭐⭐⭐ | 打开/保存双链路系统性优化，22s→5.5s 有真机锚点与日志证据链 |
| 提交规范 | ⭐⭐⭐⭐ | Conventional Commits 总体执行良好；存在 2 个空提交（`57d78c61`、`cc4e99ae`）与少量大粒度提交，无碍发布 |
| 文档 | ⭐⭐⭐⭐⭐ | 每个特性均有设计/计划文档先行，7 份文档随代码同版本演进，评审可追溯性强 |

---

## 四、删除项确认

仅删除 2 个文件，均为计划内重构（旧 `CsvImportHandler` 及其测试收敛进签名库体系），无功能损失，旧格式（KeePass 风格 CSV）由 `KEEPASS_CSV` 签名 + 通用兜底完全覆盖，且有 `PresetCsvImportFormats.test.ets` 回归。

---

## 五、测试覆盖清单（新增 27 个测试文件）

| 领域 | 套件 | 规模 |
|---|---|---|
| 导入格式 | Bitwarden/Enpass/Keeper/ProtonPass CSV、ProtonPass JSON、Generic、Preset 全量、FormatSignatureLibrary、ColumnNameMapper、CsvColumnMappingEngine、CsvParser、CsvEncodingUtils、CsvFamilyDispatcher、JsonFamilyDispatcher、CsvMappingWizard、ImportWizardBridge、ImportFixtureFiles、ImportFormatCatalog | 20 个文件 |
| KDBX 4.1 | Kdbx41CopyFrom / Kdbx41Merge / Kdbx41VersionUpgrade / KdbxTan / KdbxRestorePreviousLocation | 5 个 |
| 保存链路 | kdbx-save-to-file（lib 侧谓词 + AES 往返） | 1 个（lib） |
| 到期提醒 | ExpiryRemindService / DateUtilsWillExpire / KdbxUtilsExpiredSearch | 3 个 |
| TOTP QR | TotpQrHelper | 1 个 |

测试入口 `List.test.ets` 已同步注册全部新套件。**建议发布前在真机完整跑一轮 `aa test`**（含 ohosTest 全量），并复核 `89b01de9`（导航栈单例泄漏）修复后无套件挂起。

---

## 六、与竞品的差距变化（引用 feature-gap-analysis 结论）

- 核心能力覆盖率 75% → 约 **80%**（导入格式广度补齐、KDBX 4.1 互操作补全后）。
- 主要剩余差距：系统自动填充、安全键盘、密码健康/泄露检查、后台自动同步、Spr 引擎完整性、1PUX/OpVault/KDB 导入。
- 版本发布说明措辞建议：导入能力对外表述为「支持 14+ 种密码库格式导入（12 种 CSV 签名 + 2 种 JSON + XML + 通用 CSV 向导兜底）」，勿使用「全格式」。

---

## 七、风险与发布前待办

| # | 级别 | 项 | 建议 |
|---|---|---|---|
| R1 | 高 | 性能数据均为 debug 构建实测 | 用 release 签名包复测大库打开/保存关键指标（尤其 argon2 预取与虚拟 XML） |
| R2 | 中 | argon2 预取密钥缓存的锁定清理时机未在本轮 diff 中确认 | 核对应用锁定/数据库关闭路径是否失效预取缓存，确保符合「密钥不驻留」安全基线 |
| R3 | 中 | TOTP 二维码为明文 secret 分享 | 确认产品预期；如需收紧增加设置开关 |
| R4 | 中 | 4.0→4.1 保存时自动升级 | 在 release note / change-log 中明示老库首次保存后的版本变化 |
| R5 | 低 | 到期报表页大库首屏构建未压测 | 真机核验 1000+ 条目库报表耗时 |
| R6 | 低 | ColumnMappingWizardPage 单文件 670 行 | 后续拆分（不阻断本版） |
| R7 | 低 | 2 个空提交混入历史 | 无碍发布，后续避免 |

**发布前检查清单：**

- [ ] `hvigorw assembleHap --no-daemon -p product=default` 构建通过（含 lint）
- [ ] 真机全量 `aa test` 通过（`entry_test` + `kdbxweb` 侧套件）
- [ ] release 包复测大库打开/保存/合并三链路
- [ ] 老库（2.2.x 创建）升级安装后打开、保存、合并回归（4.1 字段兼容）
- [ ] 双语（base/zh_CN）文案抽查无缺 key
- [ ] change-log 2.3.0 条目与本报告一致

---

## 八、评审结论

**通过，建议进入发布流程。**

2.3.0 是一次高质量的功能版本：架构上建立了可持续的导入格式扩展模型，数据层完成 KDBX 4.1 双向互操作补全，性能上以带证据链的方式将大库保存从 22s 降至 5.5s，测试投入（diff 44%）显著高于行业均值。R1/R2 两项需在发布前完成确认，其余风险项均有明确跟进路径。
