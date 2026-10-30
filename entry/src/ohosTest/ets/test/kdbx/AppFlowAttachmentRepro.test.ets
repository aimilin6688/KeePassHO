import { beforeAll, describe, expect, it } from '@ohos/hypium';
import {
  AttachmentStore,
  ByteUtils,
  Consts,
  ContainerChunkWriter,
  Kdbx,
  KdbxBinary,
  KdbxBinaries,
  KdbxBinaryDiskRef,
  KdbxBinaryWithHash,
  KdbxCredentials,
  KdbxEntry,
  KdbxGroup,
  KdbxSnapshot,
  KdbxUuid,
  ProtectedValue,
  SequentialByteReader
} from 'kdbxweb';
import { fileIo as fs } from '@kit.CoreFileKit';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { KdbxModeTestHelper } from '../workers/KdbxModeTestHelper';
import { Constants } from '../../../../main/ets/common/constants/Constants';

/**
 * 真实 App 加载/保存链路附件复现专项测试（M0 v3 直传容器 + saveReady 直存，无 mock）。
 *
 * 与 AttachmentRoundTrip（Kdbx.load/loadFromFile 全模型路径）互补，本套件覆盖
 * DatabaseLoadWorker 真实运输链（此前所有测试均未覆盖）：
 *   加载：Kdbx.loadToContainerFile（Worker：解密→解压→inner header 文件解析→
 *         buildV3ContainerPrefix（池=getAllWithHashes）+ XML 区原样拷贝）
 *         → 主线程 KdbxSnapshot.loadFromReader（readPoolFromReader + importPool
 *         池下标当 Ref id + KdbxStreamingXmlLoader 协作解析）
 *   保存：KdbxSnapshot.saveReady（主线程片段缓存装配）
 *         → Kdbx.saveContainerToFile（splitSaveReadyContainer → savePrebuiltToFile）
 *
 * 复现用户反馈场景：条目已有附件 → 编辑某条目保存成功 → 再次打开数据库 →
 * 未编辑条目附件错乱（字节错乱/引用错乱）。六个用例分别覆盖：
 * - 字段-only 编辑（含同实例连续两次保存 = 暖片段缓存）→ 未编辑条目逐字节不变
 * - 附件增删编辑（EntryEdit 舞步 + 跨条目共享哈希 + 仅历史引用附件）
 * - ProtectedValue 附件（内层流不 XOR 自洽路径）全链保真
 * - ≥4MB 大附件流式磁盘化（DiskRef + AttachmentStore）跨 M0 链往返
 * - 混合池多交错排序（protected/plain 双向相邻、多个 protected 项）
 * - AES-CBC v4 算法变体（CBC 链式流解密 + savePrebuiltToFile AES 分支）
 */

const DB_PASSWORD = 'App-Flow-Repro-Pass-123';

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

/** 解析条目附件字节（兼容包装对象 / 原始值 / DiskRef（经 store 解密读取）） */
async function resolveAttachmentBytes(entry: KdbxEntry, fileName: string,
  store?: AttachmentStore): Promise<ArrayBuffer> {
  const value = entry.binaries.get(fileName);
  if (value === undefined) {
    throw new Error('attachment not found: ' + fileName);
  }
  let inner: KdbxBinary;
  if (KdbxBinaries.isKdbxBinaryWithHash(value)) {
    inner = value.value;
  } else {
    inner = value;
  }
  if (inner instanceof KdbxBinaryDiskRef) {
    if (!store) {
      throw new Error('disk-ref attachment but no store provided');
    }
    return store.get(inner.hash);
  }
  return binaryBytes(inner);
}

/** 断言条目附件与期望内容逐字节一致（异步版：支持 DiskRef 经 store 解析） */
async function expectAttachmentAsync(entry: KdbxEntry, fileName: string,
  expected: ArrayBuffer, store?: AttachmentStore): Promise<void> {
  const actual = await resolveAttachmentBytes(entry, fileName, store);
  expect(ByteUtils.arrayBufferEquals(actual, expected)).assertTrue();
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

/**
 * 注册 ProtectedValue 附件进池并挂到条目。注意：fromBinary 接管输入缓冲所有权
 * （原地 XOR 加盐销毁内容），调用方必须另行生成独立的期望值副本。
 */
async function addProtectedAttachment(db: Kdbx, entry: KdbxEntry, fileName: string,
  data: ArrayBuffer): Promise<string> {
  const binary = await db.binaries.add(ProtectedValue.fromBinary(data));
  entry.binaries.set(fileName, binary);
  return binary.hash;
}

/** 断言池内指定哈希的值类型（protected → ProtectedValue；plain → ArrayBuffer） */
function expectPoolType(db: Kdbx, hash: string, protectedExpected: boolean): void {
  const value = db.binaries.getValueByHash(hash);
  expect(value !== undefined).assertTrue();
  if (value === undefined) {
    throw new Error('pool value missing: ' + hash);
  }
  if (protectedExpected) {
    expect(value instanceof ProtectedValue).assertTrue();
  } else {
    expect(value instanceof ArrayBuffer).assertTrue();
  }
}

/** 混合池用例的附件描述（条目/文件名 + 期望内容 + 池身份 + 类型标记） */
interface MixedAttachmentSpec {
  entryTitle: string;
  fileName: string;
  expected: ArrayBuffer;
  hash: string;
  isProtected: boolean;
}

/** 逐项校验混合池：条目附件逐字节一致 + 池值类型正确 */
async function verifyMixedAttachments(db: Kdbx, specs: MixedAttachmentSpec[],
  store?: AttachmentStore): Promise<void> {
  for (const spec of specs) {
    const entry = findEntryByTitle(db, spec.entryTitle);
    expect(entry !== null).assertTrue();
    if (entry === null) {
      throw new Error('entry missing: ' + spec.entryTitle);
    }
    await expectAttachmentAsync(entry, spec.fileName, spec.expected, store);
    expectPoolType(db, spec.hash, spec.isProtected);
  }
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

type BinaryMap = Map<string, KdbxBinary | KdbxBinaryWithHash>;

/** 打开编辑页时刻的附件快照（镜像 EntryEdit.aboutToAppear originalBinaries 捕获） */
function snapshotBinaries(entry: KdbxEntry): BinaryMap {
  const snapshot: BinaryMap = new Map();
  entry.binaries.forEach((value: KdbxBinary | KdbxBinaryWithHash, key: string) => {
    snapshot.set(key, value);
  });
  return snapshot;
}

/** 镜像 EntryEdit.pushEntryToHistory：还原原始附件 → pushHistory → maintainHistory → 恢复编辑后附件 */
function pushEntryToHistoryLikeEntryEdit(db: Kdbx, entry: KdbxEntry,
  originalBinaries: BinaryMap): void {
  const currentBinaries: BinaryMap = new Map();
  entry.binaries.forEach((value: KdbxBinary | KdbxBinaryWithHash, key: string) => {
    currentBinaries.set(key, value);
  });
  entry.binaries.clear();
  originalBinaries.forEach((value: KdbxBinary | KdbxBinaryWithHash, key: string) => {
    entry.binaries.set(key, value);
  });
  entry.pushHistory();
  entry.maintainHistory(db.meta.historyMaxItems, db.meta.historyMaxSize);
  entry.binaries.clear();
  currentBinaries.forEach((value: KdbxBinary | KdbxBinaryWithHash, key: string) => {
    entry.binaries.set(key, value);
  });
}

/** 内存容器分块收集器（替代 Worker 侧 SessionWrapWriter，收集 M0 容器全部分块） */
class MemoryChunkCollector implements ContainerChunkWriter {
  private chunks: Uint8Array[] = [];

  writeChunk(data: Uint8Array): Promise<void> {
    this.chunks.push(new Uint8Array(data));
    return Promise.resolve();
  }

  toBuffer(): ArrayBuffer {
    let total = 0;
    for (const chunk of this.chunks) {
      total += chunk.byteLength;
    }
    const out = new Uint8Array(total);
    let offset = 0;
    for (const chunk of this.chunks) {
      out.set(chunk, offset);
      offset += chunk.byteLength;
    }
    return out.buffer;
  }
}

/** 内存顺序字节读取器（替代主线程 SessionFileService 解包 Reader） */
class MemorySequentialReader implements SequentialByteReader {
  private readonly data: Uint8Array;
  private pos: number = 0;

  constructor(data: Uint8Array) {
    this.data = data;
  }

  read(n: number): Promise<Uint8Array | null> {
    if (this.pos >= this.data.length) {
      return Promise.resolve(null);
    }
    const take = Math.min(n, this.data.length - this.pos);
    const out = this.data.subarray(this.pos, this.pos + take);
    this.pos += take;
    return Promise.resolve(out);
  }
}

/**
 * 真实 App 加载链：Worker M0 v3 直传（loadToContainerFile：解密→解压→
 * inner header 文件解析→容器前缀+XML 拷贝）→ 主线程 loadFromReader
 * （readPoolFromReader → importPool 池下标当 Ref → 流式 XML 协作解析）
 */
async function appLoadChain(dbPath: string, credentials: KdbxCredentials, t1Path: string,
  t2Path: string, store?: AttachmentStore): Promise<Kdbx> {
  const writer = new MemoryChunkCollector();
  await Kdbx.loadToContainerFile(dbPath, credentials, {
    t1Path: t1Path,
    t2Path: t2Path,
    containerWriter: writer,
    attachmentStore: store
  });
  const reader = new MemorySequentialReader(new Uint8Array(writer.toBuffer()));
  if (store) {
    return KdbxSnapshot.loadFromReader(reader, credentials, { attachmentStore: store });
  }
  return KdbxSnapshot.loadFromReader(reader, credentials);
}

/**
 * 真实 App 保存链：主线程 saveReady（片段缓存装配 v3 容器）
 * → saveContainerToFile（splitSaveReadyContainer → savePrebuiltToFile 落盘）
 */
async function appSaveChain(db: Kdbx, credentials: KdbxCredentials, outPath: string,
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

/** 镜像 EntryEdit.saveEntry 编辑模式完整舞步：pushHistory 舞步 → 字段更新 → 时间戳 */
function editEntryLikeEntryEdit(db: Kdbx, entry: KdbxEntry, originalBinaries: BinaryMap,
  notes: string): void {
  pushEntryToHistoryLikeEntryEdit(db, entry, originalBinaries);
  entry.fields.set('Notes', notes);
  entry.times.update();
}

export default function AppFlowAttachmentReproTest() {
  describe('AppFlowAttachmentRepro', () => {
    let credentials: KdbxCredentials;
    let baseDir: string;
    let x1Path: string;
    let x2Path: string;
    let t1Path: string;
    let t2Path: string;

    beforeAll(() => {
      const appContext = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
      KdbxModeTestHelper.initContext();
      credentials = new KdbxCredentials(ProtectedValue.fromString(DB_PASSWORD));
      baseDir = `${appContext.filesDir}/app-flow-repro-test`;
      ensureDir(baseDir);
      x1Path = `${baseDir}/tmp-x1.bin`;
      x2Path = `${baseDir}/tmp-x2.bin`;
      t1Path = `${baseDir}/load-t1.bin`;
      t2Path = `${baseDir}/load-t2.bin`;
    });

    /**
     * 用例一（用户主场景最小复现）：A/B/C 条目（B/C 持附件，含跨条目共享同哈希附件
     * 与 ProtectedValue 密码字段），仅编辑 A 的字段并保存，重新打开数据库后
     * B/C 附件必须逐字节不变；同实例再编辑一次保存（暖片段缓存）再验证。
     */
    it('fieldOnlyEditTwiceViaAppChain', 0, async () => {
      const store = makeStore(baseDir, 'field-only');
      const dbPath = `${baseDir}/field-only.kdbx`;
      const db = Kdbx.create(credentials, 'FieldOnlyDb');
      db.header.dataCipherUuid = new KdbxUuid(Consts.CipherId.ChaCha20);

      const bData = makePatternData(48 * 1024, 1);
      const cData = makePatternData(32 * 1024, 2);
      const sharedData = makePatternData(64 * 1024, 3);

      const entryA = makeEntry(db, 'A');
      entryA.fields.set('Notes', 'note-v1');
      const entryB = makeEntry(db, 'B');
      entryB.fields.set('Password', ProtectedValue.fromString('b-secret-1'));
      await addAttachment(db, entryB, 'b.bin', bData);
      await addAttachment(db, entryB, 'shared-b.bin', sharedData);
      const entryC = makeEntry(db, 'C');
      await addAttachment(db, entryC, 'c.bin', cData);
      await addAttachment(db, entryC, 'shared-c.bin', sharedData);
      expect(db.binaries.getAllWithHashes().length).assertEqual(3);

      // 初始保存（App 保存快路径）
      await appSaveChain(db, credentials, dbPath, x1Path, x2Path, store);

      // 第一次打开数据库（Worker M0 + 主线程 loadFromReader）
      let loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      let aLoaded = findEntryByTitle(loaded, 'A');
      let bLoaded = findEntryByTitle(loaded, 'B');
      let cLoaded = findEntryByTitle(loaded, 'C');
      expect(aLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      expect(cLoaded !== null).assertTrue();
      if (aLoaded === null || bLoaded === null || cLoaded === null) {
        return;
      }
      await expectAttachmentAsync(bLoaded, 'b.bin', bData, store);
      await expectAttachmentAsync(bLoaded, 'shared-b.bin', sharedData, store);
      await expectAttachmentAsync(cLoaded, 'c.bin', cData, store);
      await expectAttachmentAsync(cLoaded, 'shared-c.bin', sharedData, store);

      // 编辑 A（仅字段，EntryEdit 舞步镜像）→ 孤儿清理 → 保存
      const aOriginals = snapshotBinaries(aLoaded);
      editEntryLikeEntryEdit(loaded, aLoaded, aOriginals, 'note-v2');
      const deleted1 = cleanupOrphanedBinaries(loaded);
      expect(deleted1).assertEqual(0);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      // 用户"再次打开数据库"：未编辑条目附件逐字节校验
      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      aLoaded = findEntryByTitle(loaded, 'A');
      bLoaded = findEntryByTitle(loaded, 'B');
      cLoaded = findEntryByTitle(loaded, 'C');
      expect(aLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      expect(cLoaded !== null).assertTrue();
      if (aLoaded === null || bLoaded === null || cLoaded === null) {
        return;
      }
      expect(aLoaded.fields.get('Notes')).assertEqual('note-v2');
      expect(aLoaded.history.length).assertEqual(1);
      await expectAttachmentAsync(bLoaded, 'b.bin', bData, store);
      await expectAttachmentAsync(bLoaded, 'shared-b.bin', sharedData, store);
      expect(bLoaded.fields.get('Password') instanceof ProtectedValue).assertTrue();
      const bPassword = bLoaded.fields.get('Password');
      if (bPassword instanceof ProtectedValue) {
        expect(bPassword.getText()).assertEqual('b-secret-1');
      }
      await expectAttachmentAsync(cLoaded, 'c.bin', cData, store);
      await expectAttachmentAsync(cLoaded, 'shared-c.bin', sharedData, store);

      // 同实例连续第二次编辑保存（saveReady 暖片段缓存 = 用户连续编辑场景）
      const aOriginals2 = snapshotBinaries(aLoaded);
      editEntryLikeEntryEdit(loaded, aLoaded, aOriginals2, 'note-v3');
      const deleted2 = cleanupOrphanedBinaries(loaded);
      expect(deleted2).assertEqual(0);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      aLoaded = findEntryByTitle(loaded, 'A');
      bLoaded = findEntryByTitle(loaded, 'B');
      cLoaded = findEntryByTitle(loaded, 'C');
      expect(aLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      expect(cLoaded !== null).assertTrue();
      if (aLoaded === null || bLoaded === null || cLoaded === null) {
        return;
      }
      expect(aLoaded.fields.get('Notes')).assertEqual('note-v3');
      expect(aLoaded.history.length).assertEqual(2);
      await expectAttachmentAsync(bLoaded, 'b.bin', bData, store);
      await expectAttachmentAsync(bLoaded, 'shared-b.bin', sharedData, store);
      await expectAttachmentAsync(cLoaded, 'c.bin', cData, store);
      await expectAttachmentAsync(cLoaded, 'shared-c.bin', sharedData, store);
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(3);
    });

    /**
     * 用例二：附件增删编辑（EntryEdit 完整舞步：快照 → 删旧 → 加新 →
     * maybeConvertToDiskRefs → rebind → pushHistory 舞步 → 清理 → 保存），
     * 旧附件内容与未编辑条目 C 共享同哈希且被 B 历史引用，
     * 保存重载后：B 当前新附件/历史旧附件、C 与 A 逐字节不变。
     */
    it('attachmentAddRemoveEditAppChain', 0, async () => {
      const store = makeStore(baseDir, 'attach-edit');
      const dbPath = `${baseDir}/attach-edit.kdbx`;
      const db = Kdbx.create(credentials, 'AttachEditDb');
      db.header.dataCipherUuid = new KdbxUuid(Consts.CipherId.ChaCha20);

      const bOldData = makePatternData(40 * 1024, 10);
      const bNewData = makePatternData(56 * 1024, 11);
      const cData = makePatternData(24 * 1024, 12);
      const aData = makePatternData(16 * 1024, 13);

      const entryA = makeEntry(db, 'A');
      await addAttachment(db, entryA, 'a.bin', aData);
      const entryB = makeEntry(db, 'B');
      await addAttachment(db, entryB, 'b-old.bin', bOldData);
      const entryC = makeEntry(db, 'C');
      await addAttachment(db, entryC, 'c.bin', cData);
      // C 与 B 共享同哈希附件（池内同键）
      await addAttachment(db, entryC, 'shared-c.bin', bOldData);
      expect(db.binaries.getAllWithHashes().length).assertEqual(3);

      await appSaveChain(db, credentials, dbPath, x1Path, x2Path, store);

      let loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      let aLoaded = findEntryByTitle(loaded, 'A');
      let bLoaded = findEntryByTitle(loaded, 'B');
      let cLoaded = findEntryByTitle(loaded, 'C');
      expect(aLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      expect(cLoaded !== null).assertTrue();
      if (aLoaded === null || bLoaded === null || cLoaded === null) {
        return;
      }

      // 打开 B 编辑页：快照原始附件
      const bOriginals = snapshotBinaries(bLoaded);
      // 用户删旧加新（EntryEdit.addAttachmentFiles 镜像：binaries.add → set →
      // maybeConvertToDiskRefs → rebindEntryBinaries）
      bLoaded.binaries.delete('b-old.bin');
      const newBinary = await loaded.binaries.add(bNewData);
      bLoaded.binaries.set('b-new.bin', newBinary);
      const converted = await loaded.binaries.maybeConvertToDiskRefs(
        Constants.ATTACH_DISK_THRESHOLD_BYTES);
      if (converted) {
        loaded.rebindEntryBinaries();
      }
      // 保存舞步：pushHistory（历史含 b-old）→ 字段 → 清理 → 保存
      editEntryLikeEntryEdit(loaded, bLoaded, bOriginals, 'b-note-v2');
      const deleted = cleanupOrphanedBinaries(loaded);
      expect(deleted).assertEqual(0);
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(4);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      // 重新打开数据库
      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      aLoaded = findEntryByTitle(loaded, 'A');
      bLoaded = findEntryByTitle(loaded, 'B');
      cLoaded = findEntryByTitle(loaded, 'C');
      expect(aLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      expect(cLoaded !== null).assertTrue();
      if (aLoaded === null || bLoaded === null || cLoaded === null) {
        return;
      }

      // B：当前仅 b-new，历史保留 b-old
      expect(bLoaded.binaries.has('b-old.bin')).assertFalse();
      await expectAttachmentAsync(bLoaded, 'b-new.bin', bNewData, store);
      expect(bLoaded.history.length).assertEqual(1);
      expect(bLoaded.fields.get('Notes')).assertEqual('b-note-v2');
      await expectAttachmentAsync(bLoaded.history[0], 'b-old.bin', bOldData, store);

      // A / C 未编辑：逐字节不变
      await expectAttachmentAsync(aLoaded, 'a.bin', aData, store);
      await expectAttachmentAsync(cLoaded, 'c.bin', cData, store);
      await expectAttachmentAsync(cLoaded, 'shared-c.bin', bOldData, store);
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(4);
    });

    /**
     * 用例三：ProtectedValue 附件（池内 protected 项，读写两侧均不做内层流 XOR）
     * 全链保真：加载后池类型仍为 ProtectedValue，编辑其他条目保存重载后
     * 字节内容与池类型均不变。
     */
    it('protectedAttachmentAppChain', 0, async () => {
      const store = makeStore(baseDir, 'protected');
      const dbPath = `${baseDir}/protected.kdbx`;
      const db = Kdbx.create(credentials, 'ProtectedDb');
      db.header.dataCipherUuid = new KdbxUuid(Consts.CipherId.ChaCha20);

      // fromBinary 接管输入缓冲所有权（原地 XOR 加盐销毁内容），期望值需独立副本
      const pData = makePatternData(32 * 1024, 20);
      const pExpected = makePatternData(32 * 1024, 20);
      const qData = makePatternData(16 * 1024, 21);

      const entryP = makeEntry(db, 'P');
      const pBinary = await db.binaries.add(ProtectedValue.fromBinary(pData));
      entryP.binaries.set('p.bin', pBinary);
      const entryQ = makeEntry(db, 'Q');
      await addAttachment(db, entryQ, 'q.bin', qData);
      expect(db.binaries.getAllWithHashes().length).assertEqual(2);

      await appSaveChain(db, credentials, dbPath, x1Path, x2Path, store);

      let loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      let pLoaded = findEntryByTitle(loaded, 'P');
      let qLoaded = findEntryByTitle(loaded, 'Q');
      expect(pLoaded !== null).assertTrue();
      expect(qLoaded !== null).assertTrue();
      if (pLoaded === null || qLoaded === null) {
        return;
      }
      await expectAttachmentAsync(pLoaded, 'p.bin', pExpected, store);
      await expectAttachmentAsync(qLoaded, 'q.bin', qData, store);
      const pPoolValue = loaded.binaries.getValueByHash(pBinary.hash);
      expect(pPoolValue !== undefined).assertTrue();
      if (pPoolValue !== undefined) {
        expect(pPoolValue instanceof ProtectedValue).assertTrue();
      }

      // 编辑 Q（字段-only）→ 保存 → 重载
      const qOriginals = snapshotBinaries(qLoaded);
      editEntryLikeEntryEdit(loaded, qLoaded, qOriginals, 'q-note-v2');
      const deleted = cleanupOrphanedBinaries(loaded);
      expect(deleted).assertEqual(0);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      pLoaded = findEntryByTitle(loaded, 'P');
      qLoaded = findEntryByTitle(loaded, 'Q');
      expect(pLoaded !== null).assertTrue();
      expect(qLoaded !== null).assertTrue();
      if (pLoaded === null || qLoaded === null) {
        return;
      }
      await expectAttachmentAsync(pLoaded, 'p.bin', pExpected, store);
      await expectAttachmentAsync(qLoaded, 'q.bin', qData, store);
      expect(qLoaded.fields.get('Notes')).assertEqual('q-note-v2');
      const pPoolValue2 = loaded.binaries.getValueByHash(pBinary.hash);
      expect(pPoolValue2 !== undefined).assertTrue();
      if (pPoolValue2 !== undefined) {
        expect(pPoolValue2 instanceof ProtectedValue).assertTrue();
      }
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(2);
    });

    /**
     * 用例四：≥4MB 大附件触发 Worker 侧流式磁盘化（readInnerHeaderFromFile →
     * sha256FileRegion → store 落盘 → DiskRef），M0 容器池以 FLAG_STORE_REF
     * 直传（无载荷），主线程 importPool 还原 DiskRef；保存侧经 store 读回写入
     * inner header。编辑其他条目（含暖缓存二次保存）跨两轮全链校验。
     */
    it('largeAttachmentDiskRefAppChain', 0, async () => {
      const store = makeStore(baseDir, 'large-m0');
      const dbPath = `${baseDir}/large-m0.kdbx`;
      const db = Kdbx.create(credentials, 'LargeM0Db');
      db.header.dataCipherUuid = new KdbxUuid(Consts.CipherId.ChaCha20);

      const bigData = makePatternData(4 * 1024 * 1024 + 512 * 1024, 30);
      const smallData = makePatternData(64 * 1024, 31);
      const bData = makePatternData(96 * 1024, 32);

      const entryBig = makeEntry(db, 'Big');
      const bigHash = await addAttachment(db, entryBig, 'big.bin', bigData);
      const entrySmall = makeEntry(db, 'Small');
      await addAttachment(db, entrySmall, 'small.bin', smallData);
      const entryB = makeEntry(db, 'B');
      await addAttachment(db, entryB, 'b.bin', bData);

      await appSaveChain(db, credentials, dbPath, x1Path, x2Path, store);

      // 第一轮：M0 加载 → 大附件 DiskRef + store 内容校验
      let loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      let bigLoaded = findEntryByTitle(loaded, 'Big');
      let smallLoaded = findEntryByTitle(loaded, 'Small');
      let bLoaded = findEntryByTitle(loaded, 'B');
      expect(bigLoaded !== null).assertTrue();
      expect(smallLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      if (bigLoaded === null || smallLoaded === null || bLoaded === null) {
        return;
      }
      const bigPoolValue = loaded.binaries.getValueByHash(bigHash);
      expect(bigPoolValue !== undefined).assertTrue();
      if (bigPoolValue !== undefined) {
        expect(bigPoolValue instanceof KdbxBinaryDiskRef).assertTrue();
      }
      const stored = await store.get(bigHash);
      expect(ByteUtils.arrayBufferEquals(stored, bigData)).assertTrue();
      await expectAttachmentAsync(bigLoaded, 'big.bin', bigData, store);
      await expectAttachmentAsync(smallLoaded, 'small.bin', smallData, store);
      await expectAttachmentAsync(bLoaded, 'b.bin', bData, store);

      // 编辑 B（字段-only）→ 保存（big 经 store 读回写 inner header）→ 重载
      const bOriginals = snapshotBinaries(bLoaded);
      editEntryLikeEntryEdit(loaded, bLoaded, bOriginals, 'b-note-v2');
      const deleted1 = cleanupOrphanedBinaries(loaded);
      expect(deleted1).assertEqual(0);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      bigLoaded = findEntryByTitle(loaded, 'Big');
      smallLoaded = findEntryByTitle(loaded, 'Small');
      bLoaded = findEntryByTitle(loaded, 'B');
      expect(bigLoaded !== null).assertTrue();
      expect(smallLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      if (bigLoaded === null || smallLoaded === null || bLoaded === null) {
        return;
      }
      await expectAttachmentAsync(bigLoaded, 'big.bin', bigData, store);
      await expectAttachmentAsync(smallLoaded, 'small.bin', smallData, store);
      await expectAttachmentAsync(bLoaded, 'b.bin', bData, store);
      expect(bLoaded.fields.get('Notes')).assertEqual('b-note-v2');

      // 同实例二次编辑保存（暖片段缓存）→ 重载 → 逐字节复核
      const bOriginals2 = snapshotBinaries(bLoaded);
      editEntryLikeEntryEdit(loaded, bLoaded, bOriginals2, 'b-note-v3');
      const deleted2 = cleanupOrphanedBinaries(loaded);
      expect(deleted2).assertEqual(0);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      bigLoaded = findEntryByTitle(loaded, 'Big');
      smallLoaded = findEntryByTitle(loaded, 'Small');
      bLoaded = findEntryByTitle(loaded, 'B');
      expect(bigLoaded !== null).assertTrue();
      expect(smallLoaded !== null).assertTrue();
      expect(bLoaded !== null).assertTrue();
      if (bigLoaded === null || smallLoaded === null || bLoaded === null) {
        return;
      }
      await expectAttachmentAsync(bigLoaded, 'big.bin', bigData, store);
      await expectAttachmentAsync(smallLoaded, 'small.bin', smallData, store);
      await expectAttachmentAsync(bLoaded, 'b.bin', bData, store);
      expect(bLoaded.fields.get('Notes')).assertEqual('b-note-v3');
      expect(bLoaded.history.length).assertEqual(2);
    });

    /**
     * 用例五：3 条目混合池多交错排序。computeHashes 顺序保真需覆盖两个邻接
     * 方向：[protected → plain]（原倒置方向）与 [plain → protected]；
     * 池序 [p, plain, plain, p, p, plain, p]，多个 protected 项并存。
     * 编辑任一条目保存重载后，全部附件逐字节不变、池类型不变。
     */
    it('interleavedMixedPoolAppChain', 0, async () => {
      const store = makeStore(baseDir, 'interleaved');
      const dbPath = `${baseDir}/interleaved.kdbx`;
      const db = Kdbx.create(credentials, 'InterleavedDb');
      db.header.dataCipherUuid = new KdbxUuid(Consts.CipherId.ChaCha20);

      const e1 = makeEntry(db, 'E1');
      const e2 = makeEntry(db, 'E2');
      const e3 = makeEntry(db, 'E3');
      const specs: MixedAttachmentSpec[] = [];
      // protected 项的输入缓冲被 fromBinary 原地销毁，期望值独立生成
      const hashA1 = await addProtectedAttachment(db, e1, 'a1.bin', makePatternData(12 * 1024, 40));
      specs.push({ entryTitle: 'E1', fileName: 'a1.bin',
        expected: makePatternData(12 * 1024, 40), hash: hashA1, isProtected: true });
      const hashA2 = await addAttachment(db, e1, 'a2.bin', makePatternData(20 * 1024, 41));
      specs.push({ entryTitle: 'E1', fileName: 'a2.bin',
        expected: makePatternData(20 * 1024, 41), hash: hashA2, isProtected: false });
      const hashB1 = await addAttachment(db, e2, 'b1.bin', makePatternData(28 * 1024, 42));
      specs.push({ entryTitle: 'E2', fileName: 'b1.bin',
        expected: makePatternData(28 * 1024, 42), hash: hashB1, isProtected: false });
      const hashB2 = await addProtectedAttachment(db, e2, 'b2.bin', makePatternData(36 * 1024, 43));
      specs.push({ entryTitle: 'E2', fileName: 'b2.bin',
        expected: makePatternData(36 * 1024, 43), hash: hashB2, isProtected: true });
      const hashC1 = await addProtectedAttachment(db, e3, 'c1.bin', makePatternData(44 * 1024, 44));
      specs.push({ entryTitle: 'E3', fileName: 'c1.bin',
        expected: makePatternData(44 * 1024, 44), hash: hashC1, isProtected: true });
      const hashC2 = await addAttachment(db, e3, 'c2.bin', makePatternData(52 * 1024, 45));
      specs.push({ entryTitle: 'E3', fileName: 'c2.bin',
        expected: makePatternData(52 * 1024, 45), hash: hashC2, isProtected: false });
      const hashC3 = await addProtectedAttachment(db, e3, 'c3.bin', makePatternData(60 * 1024, 46));
      specs.push({ entryTitle: 'E3', fileName: 'c3.bin',
        expected: makePatternData(60 * 1024, 46), hash: hashC3, isProtected: true });
      expect(db.binaries.getAllWithHashes().length).assertEqual(7);

      await appSaveChain(db, credentials, dbPath, x1Path, x2Path, store);

      let loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      await verifyMixedAttachments(loaded, specs, store);
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(7);

      // 编辑 E3（字段-only，E3 持 2 个 protected 附件）→ 保存 → 重载
      let e3Loaded = findEntryByTitle(loaded, 'E3');
      expect(e3Loaded !== null).assertTrue();
      if (e3Loaded === null) {
        return;
      }
      const e3Originals = snapshotBinaries(e3Loaded);
      editEntryLikeEntryEdit(loaded, e3Loaded, e3Originals, 'e3-note-v2');
      const deleted = cleanupOrphanedBinaries(loaded);
      expect(deleted).assertEqual(0);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      await verifyMixedAttachments(loaded, specs, store);
      e3Loaded = findEntryByTitle(loaded, 'E3');
      expect(e3Loaded !== null).assertTrue();
      if (e3Loaded !== null) {
        expect(e3Loaded.fields.get('Notes')).assertEqual('e3-note-v2');
        expect(e3Loaded.history.length).assertEqual(1);
      }
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(7);
    });

    /**
     * 用例六：AES-CBC v4 算法变体。M0 直传加载的 CBC 链式流解密
     * （aesPadded + PKCS#7 剥离）与 savePrebuiltToFile 的 AES 分支均为
     * 独立于 ChaCha20 的代码路径，用混合池（protected + plain）验证
     * 其顺序/字节保真与 ChaCha20 一致，防止不同算法各自引入差异。
     */
    it('aesCipherMixedPoolAppChain', 0, async () => {
      const store = makeStore(baseDir, 'aes-mixed');
      const dbPath = `${baseDir}/aes-mixed.kdbx`;
      const db = Kdbx.create(credentials, 'AesMixedDb');
      db.header.dataCipherUuid = new KdbxUuid(Consts.CipherId.Aes);

      // fromBinary 接管输入缓冲所有权（原地 XOR 加盐销毁内容），期望值需独立副本
      const pData = makePatternData(32 * 1024, 50);
      const pExpected = makePatternData(32 * 1024, 50);
      const qData = makePatternData(16 * 1024, 51);

      const entryP = makeEntry(db, 'P');
      const pBinary = await db.binaries.add(ProtectedValue.fromBinary(pData));
      entryP.binaries.set('p.bin', pBinary);
      const entryQ = makeEntry(db, 'Q');
      await addAttachment(db, entryQ, 'q.bin', qData);
      expect(db.binaries.getAllWithHashes().length).assertEqual(2);

      await appSaveChain(db, credentials, dbPath, x1Path, x2Path, store);

      let loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      let pLoaded = findEntryByTitle(loaded, 'P');
      let qLoaded = findEntryByTitle(loaded, 'Q');
      expect(pLoaded !== null).assertTrue();
      expect(qLoaded !== null).assertTrue();
      if (pLoaded === null || qLoaded === null) {
        return;
      }
      await expectAttachmentAsync(pLoaded, 'p.bin', pExpected, store);
      await expectAttachmentAsync(qLoaded, 'q.bin', qData, store);
      expectPoolType(loaded, pBinary.hash, true);

      // 编辑 Q（字段-only）→ 保存 → 重载
      const qOriginals = snapshotBinaries(qLoaded);
      editEntryLikeEntryEdit(loaded, qLoaded, qOriginals, 'q-note-v2');
      const deleted = cleanupOrphanedBinaries(loaded);
      expect(deleted).assertEqual(0);
      await appSaveChain(loaded, credentials, dbPath, x1Path, x2Path, store);

      loaded = await appLoadChain(dbPath, credentials, t1Path, t2Path, store);
      pLoaded = findEntryByTitle(loaded, 'P');
      qLoaded = findEntryByTitle(loaded, 'Q');
      expect(pLoaded !== null).assertTrue();
      expect(qLoaded !== null).assertTrue();
      if (pLoaded === null || qLoaded === null) {
        return;
      }
      await expectAttachmentAsync(pLoaded, 'p.bin', pExpected, store);
      await expectAttachmentAsync(qLoaded, 'q.bin', qData, store);
      expect(qLoaded.fields.get('Notes')).assertEqual('q-note-v2');
      expectPoolType(loaded, pBinary.hash, true);
      expect(loaded.binaries.getAllWithHashes().length).assertEqual(2);
    });
  });
}
