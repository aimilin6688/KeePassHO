# 保存/加载链路性能优化方案（第二轮）

> 版本：2026-10-29 | 影响模块：`kdbxweb`（lib）、`entry`（编排 / 页面）
> 目标设备实测：HUAWEI Mate 60 Pro+，debug 构建，11MB Test.kdbx（v4 + Argon2 + AES-CBC，2059 条目 / 1491 TOTP 条目）
> 前置文档：`docs/save-pipeline-optimization.md`（第一轮 A/B/C/D 已全部落地）
> 基线数据：2026-10-29 20:52 真机日志（加载→浏览→编辑→保存全流程）

## 1. 基线：本轮真机日志实测

| 阶段 | 耗时 | 线程 | 日志锚点 | 评估 |
|---|---|---|---|---|
| v3 流式还原（XML 解析 + 建模） | 3835ms | 主线程 | `m0 consume: 3835 ms, streaming=true` | **待优化（P1）** |
| ├─ XML 拉取解析 | 3809ms | 主线程 | `xml pull parse: total=3809ms`（read=253ms，tokenize+build=3441ms，events=1085422） | 瓶颈在建模而非 IO |
| save-ready 容器构建 | **4712ms** | 主线程 | `kdbx to save-ready container time: 4712 ms` | **最大瓶颈（P0）** |
| Worker 保存（快路径） | 238ms | Worker | `save total (no-conflict): 238 ms`（build 192ms + upload 22ms） | 已最优，不动 |
| ├─ fast-path 版本比对 | 命中 | Worker | `save fast-path: hit (version matched, skip download+sha256)` | 已最优 |
| ├─ argon2 | ~12ms | Worker | B 命中免算（`B prefetch done for next save`） | 已最优 |
| ├─ deflate | 110ms | Worker | `kdbx deflate (stream) time: 110ms` | 无压缩空间 |
| 解锁后 DatabaseView 列表刷新 | ×2 次 | 主线程 | `refreshList: 2059 items, version 1` / `version 2`（间隔 64ms） | 冗余（P2） |
| TotpView TOTP 扫描 | ~295ms/次 | 主线程 | `Found 1491 TOTP entries`（每次 database_update 全量） | 冗余（P3） |

**结论**：Worker 侧（A/B 快路径）已经打满，保存总链路 ~5.2s 中 **90% 是主线程 `KdbxSnapshot.saveReady`**；解锁链路的固定成本是主线程 3.8s XML 建模。第二轮优化全部瞄准这两处 + 两个小冗余。

---

## 2. 优化项总览

| 优先级 | 项 | 目标 | 预期收益 | 复杂度 | 风险 |
|---|---|---|---|---|---|
| **P0** | save-ready 容器**增量序列化** | 单条目编辑场景 saveReady 4712ms → **< 500ms** | 保存全链路 5.2s → ~1s | 高 | 中（有字节一致性测试兜底） |
| **P1a** | 加载侧 **History 懒解析** | 解锁 m0 consume 3835ms → ~2s（取决于 History 占比，Phase 0 实测） | 高 | 高 | 中 |
| P1b | 解析器微优化 | tokenize+build 再降 20~30% | 中 | 低 | 低 |
| P2 | 解锁后双 refreshList 去重 | 少一次 2059 项全列表构建 + 渲染 | 小 | 低 | 低 |
| P3 | TotpView 可见性门控 | 非可见时省 295ms/次保存 | 小 | 低 | 低 |
| P4 | 日志/噪音清理 | 无性能收益，改善排障体验 | — | 低 | 低 |

实施顺序：**Phase 0（细分计时）→ P0 → P3 → P2 → P1a → P1b**。

---

## 3. Phase 0：先补细分计时（前置，0.5 天）

当前日志只有阶段级 totals，无法定位 4712ms 内部 build / serialize / encode 的占比，也无法确认 History 在 108.5 万事件中的占比。先加两组探针，用数据决定 P0/P1a 的实现侧重：

1. **saveReady 内部拆分**（`kdbx-snapshot.ts:237`）：
   - `buildVirtualXmlChunked` 耗时（树构建）
   - `serializeVirtualSaveReadyChunked` 耗时（序列化 + protected XOR + base64）
   - `stringToBytes + arrayToBuffer` 耗时（UTF-8 编码 10.8MB）
   - 日志格式：`saveReady split: build=Xms, serialize=Yms, encode=Zms`
2. **解析器事件分型计数**（`xml-pull-parser.ts` KdbxModelBuilder）：
   - 按 `FrameKind` / 元素名统计 startElement 次数，重点输出 `<History>` 子树内事件数占比
   - 日志格式：`xml pull parse: ... history events=NNN (PP%)`

> 若 Phase 0 实测 History 占比 < 25%，则 P1a 降级为可选项，仅做 P1b。

---

## 4. P0：save-ready 容器增量序列化（主攻）

### 4.1 现状

`KdbxSnapshot.saveReady`（`kdbx-snapshot.ts:237`）每次保存全量执行：

```
upgradeMinorVersionIfNeeded → generateSalts
→ buildVirtualXmlChunked     // 2059 个 entry/group 全量 write，构建 ~50 万元素级节点
→ serializeVirtualSaveReadyChunked  // 全量 10.8MB 字符串序列化（escape + protected XOR + base64）
→ chunks.join('') → stringToBytes  // 10.8MB 字符串拼接 + UTF-8 编码
```

典型保存只改 1 个条目，其余 2058 个条目的构建与序列化结果是逐字节不变的（同 key 下密文不变）。

### 4.2 关键约束

1. **protectedStreamKey 每轮重随机**：`generateSalts()`（`kdbx-header.ts:826`，random(32)/(64)）每次保存刷新内层流密钥 → **上一轮的密文片段不可跨轮复用**。任何"缓存加密结果"的方案都必须每轮重做 XOR+base64。
2. **内层流密钥位置相关**：`ProtectSaltGenerator.getSalt(n)` 按文档序推进密钥流（`virtual-xml.ts:228`），片段密文依赖其前方所有 protected 值的字节总量 → 增量装配必须保持文档序，且每个 protected 槽位的 byteLength 固定后方可直接按序取流。
3. **ArkTS Worker 结构化克隆限制**：`Kdbx` 模型实例无法跨线程转移（class 实例丢失原型），这是 saveReady 只能在主线程的根本原因，本轮不改架构。
4. **entry.write 内联 History**（`kdbx-entry.ts:259-261`）：条目片段天然包含历史，脏判定必须覆盖 `entry.history`。
5. **字节一致性是硬验收**：容器 XML 区必须与现全量路径逐字节一致，Worker 快路径（`splitSaveReadyContainer`）零改动、零感知。

### 4.3 备选方案与取舍

| 方案 | 思路 | 结论 |
|---|---|---|
| ① 跨轮复用密文片段 | 固定 protectedStreamKey 不重随机，直接缓存密文 | **否决**：未变更条目跨版本密文相等，扩大信息泄露面；且偏离 KeePass 每轮换流密钥的惯例 |
| ② 仅缓存虚拟树 | 缓存 `VirtualXmlElement` 子树，脏条目重建，序列化仍全量 | **否决**：若 Phase 0 显示 serialize 占大头（大概率），收益有限 |
| ③ **明文片段缓存 + 内容摘要校验 + 每轮轻量重加密**（采纳） | 每条目缓存"已转义的字符串段 + protected 槽位"，保存时按文档序拼装并对槽位重加密 | 正确性靠摘要校验保证，不依赖变异点审计；密钥每轮刷新，安全语义与现状完全一致 |

### 4.4 设计详述（方案③）

#### 4.4.1 片段结构

```ts
/** 单个 protected 槽位：序列化时位于 parts[i] 与 parts[i+1] 之间 */
interface FragmentProtectedSpot {
    value: ProtectedValue;   // 引用模型实例（未变异时 value/salt 即内存态）
    /** 空文本保护值不产生槽位（现路径自闭合语义，virtual-xml.ts:237-239） */
}

/** 条目/分组级序列化片段（明文语义，已按 save-ready 规则转义） */
interface XmlFragment {
    /** 已转义的非保护文本段（含标签、属性、普通文本） */
    parts: string[];
    /** protected 槽位（与 parts 交错，长度 = parts.length - 1 或以哨兵约定） */
    spots: FragmentProtectedSpot[];
    /** 内容摘要（脏判定，见 4.4.2） */
    digest: number;
    /** 生成时的 ctx 指纹（exportXml/snapshot 组合，防跨上下文误用） */
    ctxFingerprint: number;
}
```

产出方式：`entry.write` / `group.writeSelf` 仍产 `VirtualXmlElement` 子树（复用现有写路径，零语义漂移），随后对子树做一次性"片段化序列化"——与 `serializeVirtualSaveReadyChunked` 同一套转义/发射规则，但输出不是单个大字符串，而是 parts/spots。片段缓存的正确性由此直接继承现网已验证的序列化实现。

#### 4.4.2 内容摘要（脏判定，正确性基石）

**不依赖"所有 UI 变异点都打了 dirty 标记"**（审计面太大、易漏、漏了就是静默数据丢失）。改为保存前对每个条目/分组重算轻量摘要，与缓存摘要不一致才重建片段：

- 摘要算法：FNV-1a（32/64 位滚动哈希），对模型做**规范化遍历**——遍历顺序与 `write()` 读取顺序完全一致，逐字段喂入原始值（字符串喂 charCode、日期喂 getTime()、字节喂 Uint8Array 分块异或、集合喂 size + 逐元素递归），**不做** escape/base64/字符串拼接（这些正是序列化的热点开销）。
- 覆盖范围与 `KdbxEntry.write` / `KdbxGroup.writeSelf` / `KdbxMeta.write` 的读取集合一一对齐：uuid、iconId/customIcon、颜色、overrideURL、tags、times 全部时间、fields（key 序 + 值字节 + protected 标记）、autoType（含 items）、binaries（key + ref/hash）、customData、qualityCheck、previousParentGroup、**history 递归**。
- 成本估算：等效 ~10.8MB 数据的字节级遍历，解释执行约 50~150ms（远低于 4712ms 的字符串操作）。
- **防漂移**：摘要覆盖集合与 write() 的耦合由测试锁定（见 4.7），lib 新增写字段时测试强制同步摘要。

#### 4.4.3 保存装配流程（替换 saveReady 的 build+serialize 段）

```
saveReadyIncremental(kdbx, onProgress):
  1. upgradeMinorVersionIfNeeded → generateSalts（不变）
  2. meta 片段：重算摘要 → miss 则重建片段
  3. 按文档序遍历 groups 树（分组先于条目、各自原序——与 buildVirtualXmlChunked 任务队列一致）：
     a. group 片段：摘要校验 → miss 则重建
     b. 逐 entry：摘要校验 → miss 则重建（含其 history）
     c. 装配：parts 直拼，spots 按序 gen.getSalt(len) → XOR → base64（每轮新流密钥）
  4. deletedObjects：规模小，直接重建（不缓存）
  5. join → stringToBytes → buildV3ContainerPrefix（不变）
```

要点：

- **结构调整免失效**：条目移动/增删只改变第 3 步的装配列表，不触发任何片段重建（片段粒度 = 单条目自身内容）。这是片段方案相对"整库缓存"的关键优势。
- **密钥流位置天然正确**：装配严格按文档序调用 `gen.getSalt`，槽位 byteLength 在片段生成时已固定（值未变），密钥流推进与全量路径逐位置相等——无需记录/比对 offset。
- **miss 率门槛回退**：单轮摘要 miss 的条目数 > 30% 时（merge 后首存、批量导入等场景），整轮直接走现有全量路径并重建缓存，避免增量模式下的最坏情况劣化。
- **时间片让出**：装配循环沿用每 64 项 + ≥50ms 让出（4ms 定时器），摘要遍历同理。

#### 4.4.4 缓存生命周期

- 挂载点：`Kdbx` 实例字段（如 `saveFragments: SaveFragmentCache | undefined`），随库实例生灭，多库天然隔离。
- 失效（整体清空）：`load`/`loadFromReader` 完成后初始化为空；merge 保存、换密、XC 两阶段、`canSavePrebuilt()` 为 false → 增量路径不启用（入口守卫与 `isSaveReadyEligible` 同点）。
- **内存预算**：片段字符串总量 ≈ XML 明文大小（11MB 库 ≈ 10.8MB）+ 模型原有驻留。设上限（如 32MB，常量），超限禁用缓存并记日志；`aboutToDisappear` 无需处理（随 Kdbx 实例 GC）。
- `ctxFingerprint` 不匹配（exportXml/snapshot 组合变化）→ 整缓存作废。

### 4.5 涉及文件（预估）

| 文件 | 改动 |
|---|---|
| `format/kdbx-snapshot.ts` | `saveReady` 增量装配主流程 + miss 门槛回退 |
| `utils/virtual-xml.ts`（或新增 `fragment-xml.ts`） | 子树片段化序列化器（复用现有转义规则）；片段结构定义 |
| `format/kdbx.ts` | `SaveFragmentCache` 挂载、`canSaveIncremental()` 门面、缓存失效点 |
| `format/kdbx-entry.ts` / `kdbx-group.ts` / `kdbx-meta.ts` | 摘要遍历函数（只读，不改 write） |
| `utils/xml-pull-parser.ts` | 无改动 |
| `entry/.../KdbxSaveService.ets` | 无改动（产出侧签名不变） |
| `workers/DatabaseSave.ets` | 无改动 |

### 4.6 测试计划

1. **字节一致性（核心）**：随机组合变异（改字段 / 加历史 / 删条目 / 移动分组 / 改 meta / 空保护值）后，增量装配输出 vs 现全量路径输出逐字节比对（同一 kdfSalt、同一 protectedStreamKey 注入）。
2. **摘要敏感性**：对每个 `write()` 读取的字段逐一赋不同值，断言摘要变化；`write()` 新增字段时此测试失败，强制摘要同步。
3. **miss 门槛回退**：构造 > 30% 变异场景，断言走全量路径且结果一致。
4. **缓存失效**：load → save → merge → save → 换密 → save，断言各轮正确。
5. 既有套件回归：`kdbx-save-to-file.test.ets`（AES 往返 / canSavePrebuilt 谓词）、S6 流式管道用例。
6. 真机锚点：`saveReady split: build/serialize/encode` 计时 + 增量命中日志（`fragment cache: hit=2058, miss=1, digest=Xms, assemble=Yms`）。

### 4.7 风险与回退

| 风险 | 缓解 |
|---|---|
| 摘要遗漏字段 → 陈旧片段落盘（静默数据丢失） | 摘要与 write() 读取集合测试锁定；字节一致性测试覆盖全字段矩阵；上线初期可留 debug 开关强制全量 |
| 片段缓存内存放大 | 32MB 上限 + 超限自动禁用；上限值经真机内存实测校准 |
| 增量最坏情况劣化（批量场景） | 30% miss 门槛整轮回退全量 |
| 装配顺序与任务队列语义漂移 | 装配遍历直接复用 `buildVirtualXmlChunked` 的遍历骨架（同一函数抽出共享遍历器） |

---

## 5. P1：加载路径优化

### 5.1 现状

`v3 restore` 3809ms 中 read 仅 253ms，`tokenize+build` 3441ms、108.5 万事件（~527 事件/条目）。建模发生在主线程（`successMessageToKdbx` → `loadFromReader`），是解锁延迟的固定成本。

### 5.2 P1a：History 懒解析（依赖 Phase 0 数据）

**思路**：`<History>` 子树在解锁时只记录字节偏移、不建模；首次访问时再从原始 XML 懒解析。

- **tokenizer 快跳**：进入 `History` 帧时切换 fast-skip 模式（深度计数器吞掉子树，不向 handler 发事件、不建对象），记录 `(startOffset, endOffset)`；`KdbxEntry.history` 改为懒容器（`LazyHistory`：内部持 raw 引用 + 偏移，`length/get/push` 物化后透传数组语义）。
- **原始数据保留**：v3 流式还原的 XML 区来自 m0 会话文件（`SequentialReaderChunkReader`），懒物化需保留 m0 路径 + 随时可重建的 reader；`loadV3Container` 内存路径则直接持 `xmlData` 切片。m0 生命周期与懒容器绑定（`TempFileSweeper`/`SessionFileService.sweep` 需感知活跃引用，防误删）。
- **物化触发点**（必须穷尽）：EntryView/EntryEdit 历史查看；`Kdbx.cleanup(historyRules)`（`kdbx.ts:610` → `maintainHistory` 需全量 history）；保存路径 `entry.write` 内联历史（`kdbx-entry.ts:259`）——**保存时统一全量物化**最稳妥，成本一次性回到现状水平；merge（`mergeHistory`，`kdbx-entry.ts:517`）。
- **与 P0 的交互**：物化后 P0 摘要照常覆盖 history；未物化时条目片段的 history 区可直接复用 raw 切片字节（进阶优化，二期再做）。
- **预期**：History 事件占比若达 40~60%（典型库每条目多条历史），tokenize+build 降至 ~1.5s，解锁 m0 consume ~2s。
- **风险**：`history` 数组语义被 UI 直接遍历的点需要审计改为懒容器兼容访问；懒容器物化竞态（保存中访问）需串行化。

### 5.3 P1b：解析器微优化（低风险，独立可做）

- `onStartElement` 的 `attrs: Map<string,string>` 按元素惰性分配：无属性元素（Times 子元素、自闭合 UUID 等占大头）不分配 Map（现每事件一个 Map 分配，108.5 万次）。
- 标签名/属性名驻留（interning）：解析器维护 tagName → 驻留字符串字典，避免每标签新建字符串，同时让 `switch(name)` 走同一引用快速比较。
- 文本事件合并：连续 text 回调合并后再交 handler。
- 预期再降 20~30%（~700~1000ms），与 P1a 收益叠加。

### 5.4 明确不做

- 把建模挪到 Worker：结构化克隆无法转移 class 实例，架构性改造收益/风险比不划算。
- read 路径（253ms）与 pool 路径：已无压缩空间。

---

## 6. P2：解锁后 DatabaseView 双刷新去重

**现象**：解锁完成 64ms 内 `refreshList: 2059 items` 执行两次（version 1 / version 2）。

**根因**：`rootPageChangeListener`（`DatabaseView.ets:268`，"Database available, loading..."）与 `onCurrentDatabaseChanged`（`DatabaseView.ets:258`，"Current database changed, reloading view"）在解锁事件序列中先后各触发一次 `loadDatabase()`；两事件由同一次解锁的 `current_database_changed` 广播链引发。

**方案**：`loadDatabase()` 入口加合并守卫——同一 `params.database` 实例 + 事件循环同 tick（或 `Date.now()` 窗口 ≤ 100ms）内已加载则跳过；或改为广播侧去抖（`KdbxUtils` 解锁链路只 emit 一次 `current_database_changed`，页面初始化加载仅依赖首次 rootPage 变化）。

**收益**：省一次 2059 项列表构建 + 两轮渲染帧；更重要的是消除"列表闪两下"的视觉毛刺。

**风险**：低。需回归"切换面板切库 / 子库打开"场景下 `onCurrentDatabaseChanged` 的强制重置语义（`currentGroupId`/`navigationPath` 清空）不被守卫吞掉——守卫键必须含 database 实例身份。

---

## 7. P3：TotpView 可见性门控

**现象**：每次 `DATABASE_UPDATE` 后 TotpView 全树扫描 2059 条目筛 1491 TOTP（~295ms），且用户不在 TOTP 页时照扫（日志 20:52:27.280，用户在 EntryView）。

**方案**（按成本递增，取前两条即可）：

1. **可见性门控**：`onDatabaseUpdate`/`onDatabaseReload` 中先判 `navManager.getCurrentRootPage() === 'TotpView'`，不可见则只置脏标记；`rootPageChangeListener` 切回 TotpView 时若脏标记在位才重扫（现有切页加载逻辑天然兜底）。
2. **版本化缓存**：扫描结果挂 `database` 实例 + 自增版本号，事件到达时版本未变则直接复用列表。
3. （进阶，不建议本轮做）增量维护 TOTP 条目集合。

**收益**：非 TOTP 页的每次保存省 ~295ms 主线程时间；切回 TotpView 时最多付一次扫描成本。

---

## 8. P4：杂项（顺带清理）

- `closeCustomDialog ... is not found`（保存链路 8 次/轮）：`PromptActionUtils.closeCustomDialog` 对未注册 dialogId 静默返回并降级日志为 debug。
- `child storage config rebuild failed: ... 缺少连接凭据`（`A0FF00` W 级）：子库无凭据是正常态，前置判断后降为 debug，避免每次解锁刷屏。
- `ensure notification permission failed: Notification disabled`（每次进 EntryView/保存后都出现）：权限拒绝结果进程内缓存，避免重复请求。

---

## 9. 实施顺序与工作量

| 序 | 项 | 工作量 | 依赖 |
|---|---|---|---|
| 1 | Phase 0 细分计时探针 | 0.5 天 | 无 |
| 2 | P0 增量序列化（lib + 测试） | 4~6 天 | Phase 0 数据校准摘要成本假设 |
| 3 | P3 TotpView 门控 | 0.5 天 | 无 |
| 4 | P2 双刷新去重 | 0.5~1 天 | 无 |
| 5 | P1a History 懒解析 | 4~5 天 | Phase 0 占比数据（< 25% 则砍掉） |
| 6 | P1b 解析器微优化 | 1~2 天 | 无（可与 P1a 并行评估） |

每步独立可交付、可独立回退；P0 完成即可拿到保存链路的主要收益。

## 10. 整体验收标准（真机锚点）

```
# P0 后（单条目编辑保存）
kdbx to save-ready container time: < 500 ms        # 现 4712ms
fragment cache: hit=N, miss=1, digest=XXms, assemble=XXms
save total (no-conflict): < 300 ms                 # 现已达标，回归确认
# 保存全链路（点击保存 → 保存完成 HUD 消失）< 1.5s（现 ~5.2s）

# P1 后（解锁）
xml pull parse: total < 2200ms                      # 现 3809ms（P1a+P1b）
m0 consume: < 2500 ms                               # 现 3835ms

# 回归
- 字节一致性测试 / 摘要敏感性测试 / AES 往返 / S6 管道用例全绿
- 既有 Hypium 套件全绿；多库切换 / merge / 换密 / XC 场景手测通过
- 真机内存：解锁 + 首存后 RSS 增幅 < 35MB（片段缓存 11MB 库实测校准）
```

## 11. 风险登记表

| 风险 | 等级 | 缓解措施 |
|---|---|---|
| P0 摘要遗漏 → 陈旧数据落盘 | 高影响/低概率 | 摘要-write 同步测试 + 字节一致性矩阵 + debug 强制全量开关 |
| P1a 懒容器物化点遗漏 → 历史缺失 | 高影响/低概率 | 保存路径全量物化兜底（宁可慢不可丢）；UI 遍历点审计清单 |
| 片段缓存内存放大 | 中 | 32MB 上限 + 超限禁用 + 真机 RSS 校准 |
| 增量最坏情况（批量导入/merge 后） | 低 | 30% miss 门槛整轮回退 |
| 双库并发保存的缓存竞态 | 低 | 缓存挂 Kdbx 实例，天然隔离；串行化由既有 saving 队列保证 |
