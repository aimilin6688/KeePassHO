# 保存链路性能优化设计

> 版本：2026-10-29 | 影响模块：`kdbxweb`（lib）、`entry`（主线程编排 / Worker / 页面）
> 目标设备实测：HUAWEI Mate 60 Pro+，debug 构建，11MB Test.kdbx（v4 + Argon2 + AES-CBC，1491 条目）

## 1. 背景与目标

大库保存全链路基线约 **22s**，瓶颈分布在四个环节：

| 环节 | 基线耗时 | 瓶颈 |
|---|---|---|
| 主线程 KPSN 序列化 | ~11.1s | DOM 构建 + DOM 序列化（xmldom 开销） |
| Worker XML 解析 | ~3.4s | 快照回读后 pull parse 全量 XML（108 万事件） |
| Worker 模型重建 + KDF | ~3.5s | buildXml 重建 + argon2 |
| 页面刷新 | 多次冗余 | DATABASE_UPDATE 多点重复广播 |

优化分四项（A/B/C/D），本轮全部落地并将 A/B 扩展至 AES-CBC 库：

- **A（save-ready 容器直存）**：主线程产出"头已定稿 + XML 已加密"的 v3 容器，Worker 免解析、免模型重建直接落盘。
- **B（argon2 派生密钥预取）**：上一轮保存成功后在后台预计算下轮 argon2 派生密钥，下轮保存直接复用。
- **C（主线程虚拟 XML）**：以自研轻量虚拟树替代 xmldom DOM 完成构建与序列化。
- **D（事件去重）**：DATABASE_UPDATE 改由保存服务单点广播，移除 5 处调用点重复发射。

## 2. C：主线程虚拟 XML（免 DOM）

新增 `libs/kdbxweb/src/main/ets/utils/virtual-xml.ts`：

- `VirtualXmlDocument` / `VirtualXmlElement`：KDBX 写路径专用轻量树节点。语义与 xmldom 实测行为对齐
  （`textContent` 赋值清空子节点、`''` 序列化为自闭合、`setAttribute` 原位替换保序、`getAttribute`
  缺失返回 `null`）。写入方（Meta/Group/Entry/Times/CustomData/DeletedObject）均为纯构建路径，
  只需 appendChild/setAttribute/setText，无需完整 DOM API。
- `Kdbx.buildVirtualXmlChunked()`（kdbx.ts）：任务队列结构与 `buildXmlChunked` 完全一致
  （分组先于条目、各自保持原序），经类型桥接作用于虚拟节点，不触碰 `this.xml`；
  每 64 项且距上次 ≥50ms 时按 `yieldFn` 时间片让出（4ms 定时器相位，规避 6s 冻结看门狗）。
- `KdbxSnapshot.save()`（KPSN 快照产出）改走 `buildVirtualXmlChunked` +
  `serializeVirtualSnapshotChunked`；`escapeText` / `escapeAttr` 导出供虚拟序列化复用。

**实测**：主线程 `kdbx to array buffer (KPSN serialize)` 11151ms → **4337ms**。

## 3. A：save-ready 容器直存

### 3.1 容器格式（v3）

```
[26B 容器头][KDBX 外层头(已定稿)][innerInfo][附件池][save-ready inner XML]
```

XML 区为 raw 模式（Protected 值已是内层流密文），磁盘引用附件以 `FLAG_STORE_REF` 标记入池。

### 3.2 产出侧（主线程，lib）

- `KdbxSnapshot.saveReady(kdbx, onProgress?, { kdfSalt? })`（kdbx-snapshot.ts）：
  门控 `kdbx.canSavePrebuilt()`；头部定稿与 saveToFile 同序
  `upgradeMinorVersionIfNeeded → generateSalts → kdfSalt 覆盖`，此后容器头即成品外层头；
  虚拟 XML 分块构建 + 分块序列化入容器。
- `Kdbx.canSavePrebuilt()`（kdbx.ts，本轮新增）：`v4 && (ChaCha20 || AES)`。
  注意与 `canSaveToFile()`（v4 + ChaCha20，merge 模型流式管道门控）语义分离，
  扩展 AES 不影响既有模型流式路径。
- `KdbxUtils.kdbxToSaveReadyContainer(kdbx, kdfSaltHex?, onProgress?)`（entry）：带计时日志的封装。

### 3.3 编排侧（主线程，entry）

`KdbxSaveService.saveDatabaseAsync`（KdbxSaveService.ets）产出切换：

```
instanceof Kdbx && isSaveReadyEligible(...)
  → kdbxToSaveReadyContainer（注入会话表 seed，生成下轮 seed 随消息下发）
  → req.data = ArrayBuffer 容器
else
  → nextKdfSeeds.delete(fileKey)   // 回退路径清理 B 会话，下轮自动重建
  → kdbxToArrayBuffer（原 KPSN 路径）
```

产出资格 `isSaveReadyEligible`：`canSavePrebuilt` 且无待应用凭证变更
（`FileService.hasPendingCredentialChangesOf`，改密走模型路径）且非 XC 两阶段挑战
（挑战应答注入需模型凭证）。

### 3.4 消费侧（Worker）

`DatabaseSave.buildSavedContent`（DatabaseSave.ets）六重守卫命中即走快路径：

1. `kdbx === undefined`（非 merge 场景）
2. `savedPath / x1Path / x2Path` 三临时文件就绪
3. `request.data instanceof ArrayBuffer`
4. `KdbxSnapshot.isSaveReadyContainer()`（魔数校验）
5. 无凭证变更（`newPassword` / `newKeyLocation` / `notUseKeyFile` 均未设置）
6. 无 XC 预挑战盐（`saveKdfSaltHex` 未设置）

`saveSaveReadyContainer`：

```
splitSaveReadyContainer(container, credentials, { attachmentStore })   // 免解析拆分
  → B 命中判定（见 §4）→ transformedKey
  → format.savePrebuiltToFile(savedPath, x1, x2, split.xmlBytes, { transformedKey })
  → scheduleTransformedKeyPrefetch(...)                                // B 预取（fire-and-forget）
```

- `splitSaveReadyContainer`（kdbx-snapshot.ts）：头部/池导入 + **XML 零拷贝视图**，
  STORE_REF 磁盘引用经 attachmentStore 复原（`readPoolFromStream` 契约）。
- `savePrebuiltToFile`（kdbx-format.ts）：容器头原样落盘（不再 generateSalts）；
  `writePrebuiltInnerToFile` 写 inner header + XML 分块（4MB/块）追加；
  `preparePayload` GZip → deflate X1→X2（含磁盘余量守卫），None → X1 即载荷；
  `finishOutFile` 按 cipher 分派加密（见 §5）→ HMAC 块包裹追加 → 密钥清零。
- `Kdbx.saveContainerToFile`（kdbx.ts）：split + savePrebuilt 的静态门面，供测试/直连调用。

### 3.5 落盘加密分派（finishOutFile）

- **ChaCha20**：流式就地异或（`encryptFromFile` + `xorInPlace` 回调），维持原实现。
- **AES-CBC**（本轮扩展）：`encryptPayloadFileAes` 读载荷文件 → 整缓冲 AES-CBC+PKCS7 预加密
  （`transformDataV4Aes`，密文与整缓冲回退路径字节一致）→ 写临时 `.enc` 文件 →
  恒等回调 HMAC 块包裹 → 用后删除临时文件。

`savePrebuiltToFile` 门控放宽为 `ChaCha20 || AES`；`saveReady` 门控同步放宽。

## 4. B：argon2 派生密钥预取

### 4.1 协议（主线程 ↔ Worker）

```
主线程 KdbxSaveService                          Worker DatabaseSave
─────────────────────────────                  ─────────────────────────────
nextKdfSeeds: Map<fileKey, seedHex>            transformedKeyCache: Map<fileKey, Entry>
  (fileKey = storageType|filePath)               (Entry = { credHash, kdfParameters, encKey })
  (常驻主线程内存)                                 (常驻 Worker 线程内存，绝不落盘)

保存 N：
  containerSeedHex = nextKdfSeeds.get(fileKey)
  prefetchSeedHex  = random(32)
  nextKdfSeeds.set(fileKey, prefetchSeedHex)
  saveReady(kdfSalt=containerSeedHex)  ──容器──▶ split（XML 零拷贝）
  req.prefetchKdfSaltHex = prefetchSeedHex ───▶ B 命中判定：
                                                 credHash 重算比对（凭据变更检测）
                                                 + kdfParamsEqual 全量比对（含 seed 'S'，KDF 设置变更检测）
                                                 命中 → transformedKey 直用，跳过 argon2
                                                savePrebuiltToFile({ transformedKey })
                                                保存成功 → 预取：
                                                改已弃用 split 的 kdfParameters 'S' = prefetchSeed
                                                → credentials.getHash() → KeyEncryptorKdf.encrypt
                                                → 代次守卫通过 → cache.set（FIFO，容量 8）
保存 N+1：
  containerSeedHex = 上轮 prefetchSeedHex  ────▶ B 命中（seed 配对成立）
```

`prefetchKdfSaltHex` 消息字段贯穿 `SaveDatabaseMessage` → `SaveDatabase`
（DatabaseSaveWorkerParam.ets，构造器拷贝）。

### 4.2 命中判定与安全边界

- **双比对强制安全网**：复合凭证哈希（`credentials.getHash()` 重算）+ 完整 KDF 参数逐键比对
  （`kdfParamsEqual`：数值/Int64/布尔/字符串/字节逐类比较）。换密、改 KDF 设置、seed 失配
  均自然 miss → 回退容器内 argon2 原路计算，正确性不受影响。
- **仅无挑战凭证参与**：`credentials.hasChallengeResponse()`（kdbx-credentials.ts，本轮新增）为 true
  时跳过命中与预取——挑战凭证的复合哈希依赖 seed，不可跨保存复用。
- **保存代次守卫**：`handleSaveDatabase` 入口 `saveGeneration++`；预取异步回写前校验代次，
  新保存已开始则作废（防过期条目覆盖缓存）。快速连存接受偶发 miss（自愈覆盖）。
- **缓存仅存 Worker 线程内存**，FIFO 容量 8（多库共享常驻 Worker）。
- 快速连存不做 in-flight 去重；`transformedKey` 传入时内部使用副本（`slice(0)`），缓存原件不被清零。

### 4.3 兼容性

- 主线程回退路径（非 v4/凭证变更/XC）删除会话表条目，Worker 侧凭据比对自然失配，下轮自动重建。
- merge / 改密 / XC 两阶段 / v2 快照回退产出：均不触发快路径（六重守卫拦截）。

## 5. A/B 的 AES-CBC 扩展（本轮）

用户实测库即 AES-CBC，`canSaveToFile()` 原语义（v4+ChaCha20）将 A/B 全部门控在外。扩展采用
**最小风险方案**：新增 `canSavePrebuilt()` 而非放宽 `canSaveToFile()`——

- merge 模型流式管道（`saveToFile`，Worker :329 分支）零改动，仍仅 ChaCha20。
- A 链路（saveReady 门控 / savePrebuiltToFile 门控 / finishOutFile cipher 分派）放宽至 AES。
- AES 落盘产物与整缓冲回退路径**密文字节一致**（同一 `transformDataV4Aes` 整缓冲加密、
  同一 HMAC 块包裹），加载侧 `readContainerHeader` 原本即接受 AES，无需改动。

## 6. D：DATABASE_UPDATE 单点广播

- `KdbxSaveService` 成功路径单点 `EventBus.emit(DATABASE_UPDATE)`（handleSuccess），
  合并保存替换库实例场景广播 `DATABASE_RELOAD`。
- 移除 5 处调用点重复发射：`ChildDatabases.ets`、`EntryEdit.ets`、`Password.ets`、
  `SettingDatabaseMeta.ets`、`TanService.ets`（后者同时简化为 `ToastSaveDatabaseCallback.wrap()`）。
- `EntryView.ets` / `ChildDatabases.ets` 补订 `DATABASE_RELOAD`（与 DATABASE_UPDATE 同处理器），
  合并保存后页面正确刷新。

## 7. 缺陷修复：fs.write 仅接受 ArrayBuffer

A 快路径文件落盘此前从未真机执行，暴露两处把 `Uint8Array` 传给仅接受
`ArrayBuffer | string` 的 `fs.write` 的确定性错误
（报错 `Invalid argument. Write failed. Invalid arraybuffer or options.`）：

1. `kdbx-format.ts` `writePrebuiltInnerToFile`：XML 分块 `subarray` 视图直传
   （本轮真机报错点，日志时序佐证：argon2 实测仅 ~12ms，.531→.545 即首块写入被拒）。
2. `kdbx-header.ts` `writeBinaryToFile` ProtectedValue 分支：`ProtectedValue.getBinary(): Uint8Array`
   直传（S6 轮遗留隐患，protected 附件二进制会触发）。

修复：统一经 `arrayToBuffer()`（byteOffset 感知拷贝）转换后写入。其余 `fs.write` 调用点审计
确认均为 ArrayBuffer（`getWrittenBytes()` / `arrayToBuffer(...)` / `new ArrayBuffer` frame）。

## 8. 真机实测（Mate 60 Pro+，debug）

| 阶段 | 主线程 | Worker | 总计 |
|---|---|---|---|
| 基线 | ~11.1s（KPSN 序列化） | ~10s（解析 3.4s + 重建 + KDF + gzip） | **~22s** |
| C+D 生效（A/B 未触发） | 4.3s | 8.0s（mode=buffer：parse 3414ms + 重建 + argon2 + gzip 62ms） | ~12.5s |
| A+B 扩展 AES 后（预期） | ~4.6s（save-ready 容器 4612ms 实测） | <1s（免解析免重建；B 命中免 argon2；AES 预加密 + HMAC 包裹） | **~5.5s** |

关键日志锚点：

```
kdbx to save-ready container time: 4612 ms          # A 主线程产出
save fast-path: hit (version matched, ...)          # 远端版本比对跳过下载
save fast-path: B transformed key hit               # B 命中（第二次保存起）
save stage build(save-ready): N ms                  # Worker 快路径构建
save fast-path: B prefetch done for next save       # B 预取完成
```

附：argon2（ohosArgon2，memoryCost 6144 / timeCost 2 / parallelism 2）真机实测约 ~12ms，
远低于早期会话的粗估；debug 原生库无优化，release 数据需另行校准。

## 9. 测试

- lib：`kdbx-save-to-file.test.ets` 新增
  - `canSavePrebuilt is true for v4 + ChaCha20/AES`（谓词断言，v3 为 false）
  - `saveContainerToFile round-trips AES-CBC kdbx`（saveReady → saveContainerToFile → Kdbx.load
    往返，覆盖 AES 整缓冲预加密 + HMAC 块包裹正确性）
- 既有 S6 流式管道用例（saveToFile 等价性 / disk-ref 附件 / 未压缩往返 / 特殊字符转义）继续有效，
  用于回归 ChaCha20 路径不受影响。
- 真机手测锚点见 §8。

## 10. 涉及文件

**libs/kdbxweb（lib）**

| 文件 | 改动 |
|---|---|
| `utils/virtual-xml.ts`（新增） | C：虚拟 XML 文档/元素/序列化 |
| `format/kdbx.ts` | `buildVirtualXmlChunked`、`canSavePrebuilt`、`saveContainerToFile` 门面 |
| `format/kdbx-snapshot.ts` | `saveReady` / `splitSaveReadyContainer` / `isSaveReadyContainer`、save() 虚拟化、`loadV3Container` / `readPoolFromStream`、applyInnerInfo Uint8Array 适配 |
| `format/kdbx-format.ts` | `savePrebuiltToFile`（门控放宽 AES）、`writePrebuiltInnerToFile`、`preparePayload`、`finishOutFile`（cipher 分派）、`encryptPayloadFileAes`、`SaveOptions.transformedKey`、`computeKeysV4` 消费、fs.write 修复 |
| `format/kdbx-header.ts` | `writeBinaryToFile` ProtectedValue 分支 fs.write 修复 |
| `format/kdbx-credentials.ts` | `hasChallengeResponse()` |
| `utils/xml-utils.ts` | `escapeText` / `escapeAttr` 导出 |
| `index.ts` | `SaveReadySplit` / `VarDictionaryAnyValue` / `ValueType` 导出 |
| `src/ohosTest/.../kdbx-save-to-file.test.ets` | 谓词 + AES 往返用例 |

**entry**

| 文件 | 改动 |
|---|---|
| `services/kdbx/KdbxSaveService.ets` | 产出切换（A 资格判定 / seed 会话表）、`saveDatabaseAsync` 签名、D 单点广播 |
| `workers/DatabaseSave.ets` | 快路径六重守卫、`saveSaveReadyContainer`、B 缓存/预取/代次守卫、`kdfParamsEqual` / `varValueEquals` / `cacheKeyOf` |
| `workers/DatabaseSaveWorkerParam.ets` | `prefetchKdfSaltHex` 消息字段 |
| `common/utils/KdbxUtils.ets` | `kdbxToSaveReadyContainer` |
| `pages/ChildDatabases.ets` / `EntryView.ets` | D：补订 DATABASE_RELOAD、移除重复 emit |
| `pages/EntryEdit.ets` / `Password.ets` / `setting/SettingDatabaseMeta.ets` / `services/TanService.ets` | D：移除重复 emit |
