import { beforeAll, describe, expect, it } from '@ohos/hypium';
import {
  AttachmentStore,
  ByteUtils,
  Consts,
  Kdbx,
  KdbxBinary,
  KdbxBinaries,
  KdbxBinaryDiskRef,
  KdbxCredentials,
  KdbxEntry,
  KdbxGroup,
  KdbxSnapshot,
  KdbxUuid,
  ProtectedValue
} from 'kdbxweb';
import { fileIo as fs } from '@kit.CoreFileKit';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { KdbxModeTestHelper } from '../workers/KdbxModeTestHelper';

/**
 * 附件保存/加载全链路专项单元测试（真实加密数据库 + 真实磁盘文件，无 mock）。
 *
 * 针对用户反馈的"跨条目附件丢失/串值"场景，覆盖既有测试缺失的边界：
 * - 多条目（含跨条目共享同哈希附件）编辑其中一条 → 保存/重载 → 其余条目逐字节不变
 * - 孤儿附件清理导致池索引位移 → 暖片段缓存下 saveReady 直存（Worker 快路径）→ 串值防护
 * - DiskRef 磁盘化 + EntryEdit 式编辑（add → maybeConvertToDiskRefs → rebind）→ saveReady 直存
 * - ≥4MB 大附件流式加载（readInnerHeaderFromFile → sha256FileRegion → store 落盘）跨条目保真
 * - merge（本地编辑 + 远端新增）后逐条目附件字节校验
 */

const DB_PASSWORD = 'Attach-Round-Trip-Pass-123';

/** 生成确定性测试数据（seed 区分不同附件，便于逐字节比对） */
function makePatternData(length: number, seed: number): ArrayBuffer {
  const arr = new Uint8Array(length);
  for (let i = 0; i < length; i++) {
    arr[i] = (i * 7 + seed * 13) % 251;
  }
  return arr.buffer;
}

/** 附件值规范化为 ArrayBuffer（ProtectedValue → 解码字节；DiskRef 视为异常） */
function binaryBytes(value: KdbxBinary): ArrayBuffer {
  if (value instanceof ProtectedValue) {
    return ByteUtils.arrayToBuffer(value.getBinary());
  }
  if (value instanceof ArrayBuffer) {
    return value;
  }
  throw new Error('unexpected KdbxBinaryDiskRef in memory-mode pool');
}

/** 按标题递归查找条目 */
function findEntryByTitle(database: Kdbx, title: string): KdbxEntry | null {
  return findEntryInGroup(database.getDefaultGroup(), title);
}

function findEntryInGroup(group: KdbxGroup, title: string): KdbxEntry | null {
  for (let i = 0; i < group.entries.length; i++) {
    if (group.entries[i].fields.get('Title') === title) {
      return group.entries[i];
    }
  }
  for (let i = 0; i < group.groups.length; i++) {
    const found = findEntryInGroup(group.groups[i], title);
    if (found !== null) {
      return found;
    }
  }
  return null;
}

/** 创建条目并设置标题 */
function makeEntry(db: Kdbx, title: string): KdbxEntry {
  const entry = db.createEntry(db.getDefaultGroup());
  entry.fields.set('Title', title);
  return entry;
}

/** 注册附件进池并挂到条目（EntryEdit.addAttachmentFiles 同款路径），返回哈希 */
async function addAttachment(db: Kdbx, entry: KdbxEntry, fileName: string, data: ArrayBuffer):
  Promise<string> {
  const binary = await db.binaries.add(data);
  entry.binaries.set(fileName, binary);
  return binary.hash;
}

/** 提取条目附件字节（兼容包装对象与原始值） */
function attachmentBytes(entry: KdbxEntry, fileName: string): ArrayBuffer {
  const value = entry.binaries.get(fileName);
  if (value === undefined) {
    throw new Error('attachment not found: ' + fileName);
  }
  if (KdbxBinaries.isKdbxBinaryWithHash(value)) {
    return binaryBytes(value.value);
  }
  return binaryBytes(value);
}

/** 断言条目附件与期望内容逐字节一致 */
function expectAttachment(entry: KdbxEntry, fileName: string, expected: ArrayBuffer): void {
  expect(ByteUtils.arrayBufferEquals(attachmentBytes(entry, fileName), expected))
    .assertTrue();
}

/** 收集条目 binaries 引用的附件哈希（镜像 KdbxUtils.collectUsedBinaryHashes） */
function collectUsedHashes(entry: KdbxEntry, used: Set<string>): void {
  for (const value of entry.binaries.values()) {
    if (KdbxBinaries.isKdbxBinaryWithHash(value)) {
      used.add(value.hash);
    }
  }
}

/** 清理孤儿附件（镜像 KdbxUtils.cleanupOrphanedBinaries：扫描条目+历史，删除池中无引用项） */
function cleanupOrphanedBinaries(db: Kdbx): number {
  const used = new Set<string>();
  const items = db.getDefaultGroup().allGroupsAndEntries();
  for (const item of items) {
    if (item instanceof KdbxEntry) {
      collectUsedHashes(item, used);
      for (const historyEntry of item.history) {
        collectUsedHashes(historyEntry, used);
      }
    }
  }
  let deleted = 0;
  const all = db.binaries.getAllWithHashes();
  for (const binary of all) {
    if (!used.has(binary.hash)) {
      db.binaries.deleteWithHash(binary.hash);
      deleted++;
    }
  }
  return deleted;
}

/** 清空目录内全部文件（store 密钥随机化导致文件名跨执行不同，需清理保证用例幂等） */
function cleanDir(path: string): void {
  try {
    const names = fs.listFileSync(path);
    for (let i = 0; i < names.length; i++) {
      try {
        fs.unlinkSync(`${path}/${names[i]}`);
      } catch (e) {
        // best effort
      }
    }
  } catch (e) {
    // 目录不存在
  }
}

/** 独立子目录 store，避免用例间文件污染 */
function makeStore(baseDir: string, sub: string): AttachmentStore {
  const dir = `${baseDir}/${sub}`;
  cleanDir(dir);
  return new AttachmentStore(dir, ByteUtils.randomData(32));
}

function ensureDir(path: string): void {
  try {
    if (!fs.accessSync(path, fs.AccessModeType.EXIST)) {
      fs.mkdirSync(path, true);
    }
  } catch (e) {
    // 目录已存在
  }
}

function writeBufferToFile(path: string, data: ArrayBuffer): void {
  const file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, data);
  } finally {
    fs.closeSync(file);
  }
}

/**
 * 镜像 App 保存快路径：saveReady（主线程）→ saveContainerToFile
 * （splitSaveReadyContainer → KdbxFormat.savePrebuiltToFile，Worker 直存同款）
 */
async function saveReadyToFile(db: Kdbx, credentials: KdbxCredentials, outPath: string,
  x1Path: string, x2Path: string, store?: AttachmentStore): Promise<void> {
  const container = await KdbxSnapshot.saveReady(db);
  if (store) {
    await Kdbx.saveContainerToFile(container, credentials, outPath,
      { x1Path: x1Path, x2Path: x2Path, attachmentStore: store });
  } else {
    await Kdbx.saveContainerToFile(container, credentials, outPath,
      { x1Path: x1Path, x2Path: x2Path });
  }
}

export default function AttachmentRoundTripTest() {
  describe('AttachmentRoundTrip', () => {
    let credentials: KdbxCredentials;
    let baseDir: string;
    let outPath: string;
    let x1Path: string;
    let x2Path: string;
    let t1Path: string;
    let t2Path: string;

    beforeAll(() => {
      const appContext = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
      KdbxModeTestHelper.initContext();
      credentials = new KdbxCredentials(ProtectedValue.fromString(DB_PASSWORD));
      baseDir = `${appContext.filesDir}/attach-roundtrip-test`;
      ensureDir(baseDir);
      outPath = `${baseDir}/roundtrip.kdbx`;
      x1Path = `${baseDir}/tmp-x1.bin`;
      x2Path = `${baseDir}/tmp-x2.bin`;
      t1Path = `${baseDir}/load-t1.bin`;
      t2Path = `${baseDir}/load-t2.bin`;
    });

    /**
     * 场景一：多条目各带附件（含跨条目共享同哈希附件），EntryEdit 式编辑其中两条
     * （pushHistory + 删旧 + 加新 + 孤儿清理）→ 保存 → 重载，
     * 其余条目与共享附件、历史版本附件必须逐字节不变。
     */
    it('multiEntryEditKeepsOtherEntriesAttachmentsByteExact', 0, async () => {
      const db = Kdbx.create(credentials, 'MultiEditDb');
      const aData1 = makePatternData(32 * 1024, 1);
      const bData1 = makePatternData(64 * 1024, 2);
      const cData = makePatternData(16 * 1024, 3);
      const aData2 = makePatternData(48 * 1024, 4);
      const bData2 = makePatternData(24 * 1024, 5);

      const entryA = makeEntry(db, 'A');
      await addAttachment(db, entryA, 'a.bin', aData1);
      const entryB = makeEntry(db, 'B');
      await addAttachment(db, entryB, 'b.bin', bData1);
      const entryC = makeEntry(db, 'C');
      await addAttachment(db, entryC, 'c.bin', cData);
      // D 与 A 共享同哈希附件（同内容同长度 → 池内同键）
      const entryD = makeEntry(db, 'D');
      await addAttachment(db, entryD, 'shared.bin', aData1);

      // 共享去重：池内仅 3 个二进制
      expect(db.binaries.getAllWithHashes().length).assertEqual(3);

      const loaded = await Kdbx.load(await db.save(), credentials);
      const aLoaded = findEntryByTitle(loaded, 'A');
      const bLoaded = findEntryByTitle(loaded, 'B');
      const cLoaded = findEntryByTitle(loaded, 'C');
      const dLoaded = findEntryByTitle(loaded, 'D');
      expect(aLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      expect(cLoaded !== null).assertTrue();
      expect(dLoaded !== null).assertTrue();
      if (aLoaded === null || bLoaded === null || cLoaded === null || dLoaded === null) {
        return;
      }
      expectAttachment(aLoaded, 'a.bin', aData1);
      expectAttachment(bLoaded, 'b.bin', bData1);
      expectAttachment(cLoaded, 'c.bin', cData);
      expectAttachment(dLoaded, 'shared.bin', aData1);

      // EntryEdit 式编辑 A、B：pushHistory（历史保留旧附件）→ 删旧 → 加新
      aLoaded.pushHistory();
      aLoaded.maintainHistory(loaded.meta.historyMaxItems, loaded.meta.historyMaxSize);
      aLoaded.binaries.delete('a.bin');
      await addAttachment(loaded, aLoaded, 'a2.bin', aData2);

      bLoaded.pushHistory();
      bLoaded.maintainHistory(loaded.meta.historyMaxItems, loaded.meta.historyMaxSize);
      bLoaded.binaries.delete('b.bin');
      await addAttachment(loaded, bLoaded, 'b2.bin', bData2);

      // 孤儿清理：a1 被 D 与 A 历史引用、b1 被 B 历史引用 → 零删除
      const deleted = cleanupOrphanedBinaries(loaded);
      expect(deleted).assertEqual(0);
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(5);

      const final = await Kdbx.load(await loaded.save(), credentials);
      const aFinal = findEntryByTitle(final, 'A');
      const bFinal = findEntryByTitle(final, 'B');
      const cFinal = findEntryByTitle(final, 'C');
      const dFinal = findEntryByTitle(final, 'D');
      expect(aFinal !== null).assertTrue();
      expect(bFinal !== null).assertTrue();
      expect(cFinal !== null).assertTrue();
      expect(dFinal !== null).assertTrue();
      if (aFinal === null || bFinal === null || cFinal === null || dFinal === null) {
        return;
      }

      // A：当前仅 a2，历史保留 a1
      expect(aFinal.binaries.has('a.bin')).assertFalse();
      expectAttachment(aFinal, 'a2.bin', aData2);
      expect(aFinal.history.length).assertEqual(1);
      expectAttachment(aFinal.history[0], 'a.bin', aData1);

      // B：当前仅 b2，历史保留 b1
      expect(bFinal.binaries.has('b.bin')).assertFalse();
      expectAttachment(bFinal, 'b2.bin', bData2);
      expect(bFinal.history.length).assertEqual(1);
      expectAttachment(bFinal.history[0], 'b.bin', bData1);

      // C 未编辑、D 共享附件：逐字节不变
      expectAttachment(cFinal, 'c.bin', cData);
      expectAttachment(dFinal, 'shared.bin', aData1);
      expect(final.binaries.getAllWithHashes().length).assertEqual(5);
    });

    /**
     * 场景二：孤儿清理触发池索引位移 + 同实例暖片段缓存下多轮 saveReady 直存。
     * 池删除中间项后其余附件 Ref 索引前移，片段缓存 digest 必须感知索引变化并重建，
     * 否则 XML 残留旧 Ref → 跨条目串值/丢附件。
     */
    it('orphanCleanupIndexShiftWithWarmFragmentCacheStaysCorrect', 0, async () => {
      const db = Kdbx.create(credentials, 'OrphanShiftDb');
      const wData = makePatternData(8 * 1024, 10);
      const xData = makePatternData(12 * 1024, 11);
      const yData = makePatternData(16 * 1024, 12);
      const zData = makePatternData(20 * 1024, 13);

      const entryW = makeEntry(db, 'W');
      await addAttachment(db, entryW, 'w.bin', wData);
      const entryX = makeEntry(db, 'X');
      await addAttachment(db, entryX, 'x.bin', xData);
      const entryY = makeEntry(db, 'Y');
      await addAttachment(db, entryY, 'y.bin', yData);
      const entryZ = makeEntry(db, 'Z');
      await addAttachment(db, entryZ, 'z.bin', zData);

      // 第 1 轮：saveReady 直存（片段缓存冷启动）
      await saveReadyToFile(db, credentials, outPath, x1Path, x2Path);
      const loaded1 = await Kdbx.loadFromFile(outPath, credentials,
        { t1Path: t1Path, t2Path: t2Path });
      expect(loaded1.binaries.getAllWithHashes().length).assertEqual(4);
      const w1 = findEntryByTitle(loaded1, 'W');
      const x1 = findEntryByTitle(loaded1, 'X');
      const y1 = findEntryByTitle(loaded1, 'Y');
      const z1 = findEntryByTitle(loaded1, 'Z');
      expect(w1 !== null).assertTrue();
      expect(x1 !== null).assertTrue();
      expect(y1 !== null).assertTrue();
      expect(z1 !== null).assertTrue();
      if (w1 === null || x1 === null || y1 === null || z1 === null) {
        return;
      }
      expectAttachment(w1, 'w.bin', wData);
      expectAttachment(x1, 'x.bin', xData);
      expectAttachment(y1, 'y.bin', yData);
      expectAttachment(z1, 'z.bin', zData);

      // 孤儿化 w1：W 无历史，清空其附件 → 池删除 w1，x/y/z 索引前移一位
      entryW.binaries.clear();
      const deleted = cleanupOrphanedBinaries(db);
      expect(deleted).assertEqual(1);
      expect(db.binaries.getAllWithHashes().length).assertEqual(3);

      // 第 2 轮：同实例暖片段缓存 + 池索引位移，saveReady 直存
      await saveReadyToFile(db, credentials, outPath, x1Path, x2Path);
      const loaded2 = await Kdbx.loadFromFile(outPath, credentials,
        { t1Path: t1Path, t2Path: t2Path });
      expect(loaded2.binaries.getAllWithHashes().length).assertEqual(3);
      const w2 = findEntryByTitle(loaded2, 'W');
      const x2 = findEntryByTitle(loaded2, 'X');
      const y2 = findEntryByTitle(loaded2, 'Y');
      const z2 = findEntryByTitle(loaded2, 'Z');
      expect(w2 !== null).assertTrue();
      expect(x2 !== null).assertTrue();
      expect(y2 !== null).assertTrue();
      expect(z2 !== null).assertTrue();
      if (w2 === null || x2 === null || y2 === null || z2 === null) {
        return;
      }
      expect(w2.binaries.size).assertEqual(0);
      expectAttachment(x2, 'x.bin', xData);
      expectAttachment(y2, 'y.bin', yData);
      expectAttachment(z2, 'z.bin', zData);

      // 第 3 轮：稳态全命中缓存，再次直存仍正确
      await saveReadyToFile(db, credentials, outPath, x1Path, x2Path);
      const loaded3 = await Kdbx.loadFromFile(outPath, credentials,
        { t1Path: t1Path, t2Path: t2Path });
      expect(loaded3.binaries.getAllWithHashes().length).assertEqual(3);
      const x3 = findEntryByTitle(loaded3, 'X');
      const y3 = findEntryByTitle(loaded3, 'Y');
      const z3 = findEntryByTitle(loaded3, 'Z');
      expect(x3 !== null).assertTrue();
      expect(y3 !== null).assertTrue();
      expect(z3 !== null).assertTrue();
      if (x3 === null || y3 === null || z3 === null) {
        return;
      }
      expectAttachment(x3, 'x.bin', xData);
      expectAttachment(y3, 'y.bin', yData);
      expectAttachment(z3, 'z.bin', zData);
    });

    /**
     * 场景三：DiskRef 磁盘化 + EntryEdit 式编辑（add → maybeConvertToDiskRefs → rebind）
     * → 暖缓存 saveReady 直存 → 重载，跨条目附件逐字节校验。
     */
    it('diskRefEditCrossEntrySaveReadyRoundTrip', 0, async () => {
      const store = makeStore(baseDir, 'diskref-edit');
      const db = Kdbx.create(credentials, 'DiskRefEditDb');
      db.binaries.store = store;
      const aData1 = makePatternData(200 * 1024, 20);
      const bData = makePatternData(100 * 1024, 21);
      const cData = makePatternData(4 * 1024, 22);
      const aData2 = makePatternData(300 * 1024, 23);

      const entryA = makeEntry(db, 'A');
      await addAttachment(db, entryA, 'a.bin', aData1);
      const entryB = makeEntry(db, 'B');
      await addAttachment(db, entryB, 'b.bin', bData);
      const entryC = makeEntry(db, 'C');
      await addAttachment(db, entryC, 'c.bin', cData);

      // 模拟加载侧阈值磁盘化 + 条目重绑
      const converted = await db.binaries.maybeConvertToDiskRefs(1);
      expect(converted).assertTrue();
      db.rebindEntryBinaries();
      expect(db.binaries.hasDiskRefs()).assertTrue();

      // 第 1 轮：saveReady 直存（带 store）
      await saveReadyToFile(db, credentials, outPath, x1Path, x2Path, store);
      const loaded1 = await Kdbx.loadFromFile(outPath, credentials,
        { t1Path: t1Path, t2Path: t2Path });
      const a1 = findEntryByTitle(loaded1, 'A');
      const b1 = findEntryByTitle(loaded1, 'B');
      const c1 = findEntryByTitle(loaded1, 'C');
      expect(a1 !== null).assertTrue();
      expect(b1 !== null).assertTrue();
      expect(c1 !== null).assertTrue();
      if (a1 === null || b1 === null || c1 === null) {
        return;
      }
      expectAttachment(a1, 'a.bin', aData1);
      expectAttachment(b1, 'b.bin', bData);
      expectAttachment(c1, 'c.bin', cData);

      // 同实例 EntryEdit 式编辑 A：pushHistory → 删旧 → 加新 → 阈值磁盘化 → 重绑
      entryA.pushHistory();
      entryA.maintainHistory(db.meta.historyMaxItems, db.meta.historyMaxSize);
      entryA.binaries.delete('a.bin');
      await addAttachment(db, entryA, 'a2.bin', aData2);
      await db.binaries.maybeConvertToDiskRefs(1);
      db.rebindEntryBinaries();

      // a1 被 A 历史引用 → 孤儿清理零删除
      const deleted = cleanupOrphanedBinaries(db);
      expect(deleted).assertEqual(0);
      expect(db.binaries.getAllWithHashes().length).assertEqual(4);

      // 第 2 轮：暖缓存 saveReady 直存
      await saveReadyToFile(db, credentials, outPath, x1Path, x2Path, store);
      const loaded2 = await Kdbx.loadFromFile(outPath, credentials,
        { t1Path: t1Path, t2Path: t2Path });
      const a2 = findEntryByTitle(loaded2, 'A');
      const b2 = findEntryByTitle(loaded2, 'B');
      const c2 = findEntryByTitle(loaded2, 'C');
      expect(a2 !== null).assertTrue();
      expect(b2 !== null).assertTrue();
      expect(c2 !== null).assertTrue();
      if (a2 === null || b2 === null || c2 === null) {
        return;
      }

      // A：当前仅 a2，历史保留 a1
      expect(a2.binaries.has('a.bin')).assertFalse();
      expectAttachment(a2, 'a2.bin', aData2);
      expect(a2.history.length).assertEqual(1);
      expectAttachment(a2.history[0], 'a.bin', aData1);

      // B / C 未编辑：逐字节不变
      expectAttachment(b2, 'b.bin', bData);
      expectAttachment(c2, 'c.bin', cData);
      expect(loaded2.binaries.getAllWithHashes().length).assertEqual(4);
    });

    /**
     * 场景四：≥4MB 大附件触发流式加载路径
     * （readInnerHeaderFromFile → sha256FileRegion → store 分块落盘 → DiskRef），
     * 与小附件混合跨条目校验；再经 saveReady 直存 + 纯内存重载复核。
     * 注意：S5 流式加载仅支持 ChaCha20（AES 走整缓冲回退路径），
     * 因此这里显式设置 ChaCha20 以覆盖流式路径。
     */
    it('largeBinaryStreamingLoadRoundTripCrossEntry', 0, async () => {
      const store = makeStore(baseDir, 'large-stream');
      const dbPath = `${baseDir}/large-stream.kdbx`;
      const db = Kdbx.create(credentials, 'LargeStreamDb');
      db.header.dataCipherUuid = new KdbxUuid(Consts.CipherId.ChaCha20);
      const bigData = makePatternData(4 * 1024 * 1024 + 512 * 1024, 30);
      const smallData = makePatternData(64 * 1024, 31);

      const entryBig = makeEntry(db, 'Big');
      const bigHash = await addAttachment(db, entryBig, 'big.bin', bigData);
      const entrySmall = makeEntry(db, 'Small');
      const smallHash = await addAttachment(db, entrySmall, 'small.bin', smallData);

      writeBufferToFile(dbPath, await db.save());

      // 流式加载：t1 解密 + t2 解压 + 大附件分块落盘
      const loaded = await Kdbx.loadFromFile(dbPath, credentials,
        { t1Path: t1Path, t2Path: t2Path, attachmentStore: store });
      const bigPoolValue = loaded.binaries.getValueByHash(bigHash);
      const smallPoolValue = loaded.binaries.getValueByHash(smallHash);
      expect(bigPoolValue !== undefined).assertTrue();
      expect(smallPoolValue !== undefined).assertTrue();
      if (bigPoolValue === undefined || smallPoolValue === undefined) {
        return;
      }
      // 大附件（≥4MB）转 DiskRef，小附件保持内存
      expect(bigPoolValue instanceof KdbxBinaryDiskRef).assertTrue();
      expect(smallPoolValue instanceof KdbxBinaryDiskRef).assertFalse();
      // store 内容与原文逐字节一致（含 sha256FileRegion 校验）
      const stored = await store.get(bigHash);
      expect(ByteUtils.arrayBufferEquals(stored, bigData)).assertTrue();

      // saveReady 直存（DiskRef 经 store 读回写入 inner header）+ 纯内存重载校验
      await saveReadyToFile(loaded, credentials, outPath, x1Path, x2Path, store);
      const reloaded = await Kdbx.loadFromFile(outPath, credentials,
        { t1Path: t1Path, t2Path: t2Path });
      const bigReloaded = findEntryByTitle(reloaded, 'Big');
      const smallReloaded = findEntryByTitle(reloaded, 'Small');
      expect(bigReloaded !== null).assertTrue();
      expect(smallReloaded !== null).assertTrue();
      if (bigReloaded === null || smallReloaded === null) {
        return;
      }
      expectAttachment(bigReloaded, 'big.bin', bigData);
      expectAttachment(smallReloaded, 'small.bin', smallData);
    });

    /**
     * 场景五：merge（本地编辑 A 附件 + 远端新增条目 F）→ 保存 → 重载，
     * 各条目附件（含历史版本）逐字节校验。
     */
    it('mergeWithAttachmentsCrossEntryByteExact', 0, async () => {
      const db = Kdbx.create(credentials, 'MergeAttachDb');
      const aData1 = makePatternData(32 * 1024, 40);
      const bData = makePatternData(16 * 1024, 41);
      const cData = makePatternData(8 * 1024, 42);
      const fData = makePatternData(24 * 1024, 43);
      const aData2 = makePatternData(48 * 1024, 44);

      const entryA = makeEntry(db, 'A');
      await addAttachment(db, entryA, 'a.bin', aData1);
      const entryB = makeEntry(db, 'B');
      await addAttachment(db, entryB, 'b.bin', bData);
      const entryC = makeEntry(db, 'C');
      await addAttachment(db, entryC, 'c.bin', cData);

      const base = await db.save();

      // 远端：基于 base 新增 F(f1) 并保存（模拟另一设备写回）
      const remote = await Kdbx.load(base, credentials);
      const entryF = makeEntry(remote, 'F');
      await addAttachment(remote, entryF, 'f.bin', fData);
      const remoteSaved = await remote.save();

      // 本地：基于 base 编辑 A（pushHistory + 删旧 + 加新）
      const local = await Kdbx.load(base, credentials);
      const aLocal = findEntryByTitle(local, 'A');
      expect(aLocal !== null).assertTrue();
      if (aLocal === null) {
        return;
      }
      aLocal.pushHistory();
      aLocal.maintainHistory(local.meta.historyMaxItems, local.meta.historyMaxSize);
      aLocal.binaries.delete('a.bin');
      await addAttachment(local, aLocal, 'a2.bin', aData2);
      const deleted = cleanupOrphanedBinaries(local);
      expect(deleted).assertEqual(0);

      // merge：远端载入后并入本地（镜像 DatabaseSave merge 路径）
      const remoteKdbx = await Kdbx.load(remoteSaved, credentials);
      local.merge(remoteKdbx);
      const merged = await Kdbx.load(await local.save(), credentials);

      const aMerged = findEntryByTitle(merged, 'A');
      const bMerged = findEntryByTitle(merged, 'B');
      const cMerged = findEntryByTitle(merged, 'C');
      const fMerged = findEntryByTitle(merged, 'F');
      expect(aMerged !== null).assertTrue();
      expect(bMerged !== null).assertTrue();
      expect(cMerged !== null).assertTrue();
      expect(fMerged !== null).assertTrue();
      if (aMerged === null || bMerged === null || cMerged === null || fMerged === null) {
        return;
      }

      // A：本地编辑胜出（当前 a2 + 历史 a1），F：远端新增附件完整并入
      expect(aMerged.binaries.has('a.bin')).assertFalse();
      expectAttachment(aMerged, 'a2.bin', aData2);
      expect(aMerged.history.length).assertEqual(1);
      expectAttachment(aMerged.history[0], 'a.bin', aData1);
      expectAttachment(bMerged, 'b.bin', bData);
      expectAttachment(cMerged, 'c.bin', cData);
      expectAttachment(fMerged, 'f.bin', fData);
      expect(merged.binaries.getAllWithHashes().length).assertEqual(5);
    });
  });
}
