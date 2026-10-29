import { describe, expect, it, beforeAll } from '@ohos/hypium';
import * as kdbxweb from '../../../../main/ets/index';
import { ohosArgon2 } from '../../../../main/ets/crypto/argon2-rs';
import {
    SaveFragmentCache,
    assembleSaveReadyXmlChunked,
    AssembleResult
} from '../../../../main/ets/utils/fragment-xml';
import { serializeVirtualSaveReadyChunked } from '../../../../main/ets/utils/virtual-xml';
import { fileIo as fs } from '@kit.CoreFileKit';

/**
 * P0 save-ready 片段缓存（fragment-xml）专项测试。
 *
 * 硬验收：增量装配产物与全量路径（buildVirtualXmlChunked + serializeVirtualSaveReadyChunked）
 * 逐字节一致——两路共用同一 protectedStreamKey 生成器（相同密钥流），protected 槽位
 * 密文逐位置相等，故 xmlText 可直接字符串比较。
 *
 * 覆盖：
 * - 冷缓存首装字节一致性（全 miss）
 * - 暖缓存命中且字节一致（含全量路径 writeSelf 颜色合并副作用后的等价视图）
 * - 敏感性：字段编辑/历史增长/分组 customData 变化/结构移动/新增条目/附件池变化
 *   均正确重建或跟随结构，产物仍与全量一致
 * - 指纹变化整缓存作废
 * - saveReady 集成冒烟：冷+暖两轮容器经 saveContainerToFile 落盘可被 Kdbx.load 加载
 */
function writeFile(path: string, data: ArrayBuffer): Promise<void> {
    return fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
        .then((file) => fs.write(file.fd, data).then(() => fs.fsync(file.fd).then(() => fs.close(file.fd))));
}

function readFile(path: string): Promise<ArrayBuffer> {
    return fs.open(path, fs.OpenMode.READ_ONLY).then((file) =>
        fs.stat(file.fd).then((stat) => {
            const buf = new ArrayBuffer(stat.size);
            return fs.read(file.fd, buf).then(() => fs.close(file.fd).then(() => buf));
        })
    );
}

function cleanup(paths: string[]): void {
    for (const p of paths) {
        try { fs.unlinkSync(p); } catch (e) { /* best effort */ }
    }
}

function yieldFn(): Promise<void> {
    return new Promise<void>((resolve) => setTimeout(resolve, 0));
}

/** 全量路径基准（saveReady 全量回退同构） */
async function buildFullXml(db: kdbxweb.Kdbx): Promise<string> {
    const ctx = new kdbxweb.KdbxContext({ kdbx: db });
    ctx.exportXml = false;
    ctx.snapshot = false;
    const xml = await db.buildVirtualXmlChunked(ctx, yieldFn);
    const streamKey = db.header.protectedStreamKey;
    const crsAlgorithm = db.header.crsAlgorithm;
    if (!streamKey || crsAlgorithm === undefined) {
        throw new Error('bad header parameters');
    }
    const gen = await kdbxweb.ProtectSaltGenerator.create(streamKey, crsAlgorithm);
    return serializeVirtualSaveReadyChunked(xml, gen, yieldFn);
}

/** 增量装配（saveReady 增量路径同构：begin/endRound + assembleSaveReadyXmlChunked） */
async function assembleIncremental(
    db: kdbxweb.Kdbx,
    cache: SaveFragmentCache,
    fingerprint?: string
): Promise<AssembleResult> {
    const ctx = new kdbxweb.KdbxContext({ kdbx: db });
    ctx.exportXml = false;
    ctx.snapshot = false;
    const streamKey = db.header.protectedStreamKey;
    const crsAlgorithm = db.header.crsAlgorithm;
    if (!streamKey || crsAlgorithm === undefined) {
        throw new Error('bad header parameters');
    }
    const gen = await kdbxweb.ProtectSaltGenerator.create(streamKey, crsAlgorithm);
    cache.beginRound(fingerprint ?? `false/${db.versionMajor}/${db.versionMinor}`);
    try {
        return await assembleSaveReadyXmlChunked(db, ctx, gen, cache, yieldFn);
    } finally {
        cache.endRound();
    }
}

/**
 * 构造覆盖面尽可能广的测试库：
 * 非 ASCII/特殊字符、空 protected 值、history、tags、autoType（含 items）、
 * 附件池、entry/group customData、qualityCheck、fgColor/bgColor（writeSelf 颜色合并路径）、
 * 三态布尔、times、deletedObjects、嵌套分组。
 */
async function createRichDb(name: string): Promise<kdbxweb.Kdbx> {
    const cred = new kdbxweb.KdbxCredentials(kdbxweb.ProtectedValue.fromString('frag-cache'));
    const db = kdbxweb.Kdbx.create(cred, name);
    const root = db.getDefaultGroup();

    const g1 = db.createGroup(root, 'Group 一 <&>');
    g1.notes = '组备注 & "quotes"';
    g1.icon = 48;
    g1.enableSearching = true;
    g1.enableAutoType = null;
    g1.times.creationTime = new Date(2020, 0, 2, 3, 4, 5);
    g1.times.expires = false;
    g1.customData = new Map<string, kdbxweb.KdbxCustomDataItem>();
    g1.customData.set('gk', { value: 'gv' });

    const e1 = db.createEntry(g1);
    e1.fields.set('Title', '条目 <一> & "引号"');
    e1.fields.set('UserName', 'user@example.com');
    e1.fields.set('URL', 'https://example.com/?a=1&b=2#frag');
    e1.fields.set('Notes', 'multi\nline\n备注');
    e1.icon = 12;
    e1.tags = ['tag-a', '标签<b>'];
    e1.fgColor = '#FF0000';
    e1.overrideUrl = 'https://override';
    e1.times.creationTime = new Date(2021, 5, 6, 7, 8, 9);
    e1.times.expires = true;
    e1.times.expiryTime = new Date(2030, 0, 1);
    e1.times.usageCount = 7;
    e1.autoType.defaultSequence = '{USERNAME}{TAB}{PASSWORD}';
    e1.autoType.items.push({ window: 'Win*"&<>', keystrokeSequence: '{TITLE}' });
    e1.customData = new Map<string, kdbxweb.KdbxCustomDataItem>();
    e1.customData.set('ek', { value: 'ev' });
    e1.qualityCheck = false;
    e1.fields.set('Password', kdbxweb.ProtectedValue.fromString('旧密码 v1'));
    e1.pushHistory();
    e1.fields.set('Password', kdbxweb.ProtectedValue.fromString('秘密密码 p@ss"wörd&<>'));

    const e2 = db.createEntry(g1);
    e2.fields.set('Title', 'empty-protected');
    e2.fields.set('Password', kdbxweb.ProtectedValue.fromString(''));
    const attach = kdbxweb.ByteUtils.stringToBuffer('附件数据 attach-payload');
    const binary = await db.binaries.add(attach);
    e2.binaries.set('f.bin', binary);

    const g2 = db.createGroup(g1, 'Sub 组');
    g2.fgColor = '#00FF00';
    g2.bgColor = '#0000FF';
    const e3 = db.createEntry(g2);
    e3.fields.set('Title', 'sub-entry');
    e3.fields.set('Password', kdbxweb.ProtectedValue.fromString('sub-secret'));

    db.addDeletedObject(new kdbxweb.KdbxUuid(), new Date(2022, 2, 2, 2, 2, 2));
    db.upgradeMinorVersionIfNeeded();
    db.header.generateSalts();
    return db;
}

export default function KdbxSaveFragmentCacheTest() {
    describe('KdbxSaveFragmentCache', () => {
        let testDir: string;

        beforeAll(() => {
            kdbxweb.CryptoEngine.setArgon2Impl(ohosArgon2);
            testDir = '/data/storage/el2/base/haps/entry/files/save-fragment-cache-test';
            try {
                if (!fs.accessSync(testDir, fs.AccessModeType.EXIST)) {
                    fs.mkdirSync(testDir, true);
                }
            } catch (e) {
                // 目录可能已存在
            }
        });

        /**
         * 冷缓存首装：产物与全量路径逐字节一致，全部 miss
         */
        it('cold-cache assembly matches full path byte-for-byte', 0, async () => {
            const db = await createRichDb('ColdDb');
            const full = await buildFullXml(db);
            const cache = new SaveFragmentCache();
            const inc = await assembleIncremental(db, cache);
            expect(inc.xmlText).assertEqual(full);
            expect(inc.stats.groupMisses).assertLarger(0);
            expect(inc.stats.entryMisses).assertLarger(0);
            expect(inc.stats.groupHits).assertEqual(0);
            expect(inc.stats.entryHits).assertEqual(0);
        });

        /**
         * 暖缓存：第二轮全部命中且字节一致。
         * 中间穿插一次全量路径（触发 writeSelf 颜色合并副作用），
         * 验证摘要等价视图对合并前/后两种模型状态产生相同哈希（命中而非错失）。
         */
        it('warm cache hits and stays byte-identical across full-path side effects', 0, async () => {
            const db = await createRichDb('WarmDb');
            const cache = new SaveFragmentCache();
            const first = await assembleIncremental(db, cache);
            const full = await buildFullXml(db);
            const second = await assembleIncremental(db, cache);
            expect(first.xmlText).assertEqual(full);
            expect(second.xmlText).assertEqual(full);
            expect(second.stats.groupHits).assertLarger(0);
            expect(second.stats.entryHits).assertLarger(0);
            expect(second.stats.groupMisses).assertEqual(0);
            expect(second.stats.entryMisses).assertEqual(0);
        });

        /**
         * 连续三轮无变化：第二、三轮都必须全命中（回归：prev 命中不晋升会导致
         * 暖→冷→暖交替，每两轮才命中一次），产物逐字节一致
         */
        it('consecutive warm rounds keep hitting (promotion regression)', 0, async () => {
            const db = await createRichDb('Warm3Db');
            const cache = new SaveFragmentCache();
            const first = await assembleIncremental(db, cache);
            const second = await assembleIncremental(db, cache);
            const third = await assembleIncremental(db, cache);
            const full = await buildFullXml(db);
            expect(first.xmlText).assertEqual(full);
            expect(second.xmlText).assertEqual(full);
            expect(third.xmlText).assertEqual(full);
            expect(second.stats.groupMisses).assertEqual(0);
            expect(second.stats.entryMisses).assertEqual(0);
            expect(third.stats.groupMisses).assertEqual(0);
            expect(third.stats.entryMisses).assertEqual(0);
            expect(third.stats.groupHits).assertLarger(0);
            expect(third.stats.entryHits).assertLarger(0);
        });

        /**
         * 敏感性：暖缓存后施加六类变化，增量产物仍与全量一致
         * （字段编辑/历史增长/分组 customData/结构移动/新增条目/附件池引用）
         */
        it('mutations invalidate fragments and output matches full path', 0, async () => {
            const db = await createRichDb('MutDb');
            const cache = new SaveFragmentCache();
            await assembleIncremental(db, cache);
            await buildFullXml(db); // 同步 writeSelf 颜色合并副作用，避免对拍歧义

            const root = db.getDefaultGroup();
            // 注意：Kdbx.create 会先在 root 下建回收站，root.groups[0] 是回收站而非 g1
            const g1 = root.groups.find((g: kdbxweb.KdbxGroup) => g.name === 'Group 一 <&>');
            if (!g1) {
                throw new Error('g1 not found');
            }
            const g2 = g1.groups[0];
            const e1 = g1.entries[0];
            const e2 = g1.entries[1];

            // 1. 字段编辑（protected 值变化）
            e1.fields.set('Password', kdbxweb.ProtectedValue.fromString('changed-after-warm'));
            // 2. 历史增长
            e1.pushHistory();
            // 3. 分组 customData 变化
            if (g1.customData) {
                g1.customData.set('gk', { value: 'gv-mutated' });
            }
            // 4. 结构移动：e2 从 g1 移到 g2（片段级免失效，装配跟随现结构）
            g1.entries.splice(g1.entries.indexOf(e2), 1);
            g2.entries.push(e2);
            // 5. 新增条目
            const e4 = db.createEntry(g2);
            e4.fields.set('Title', 'new-after-warm');
            e4.fields.set('Password', kdbxweb.ProtectedValue.fromString('new-secret'));
            // 6. 附件池引用变化
            const attach2 = kdbxweb.ByteUtils.stringToBuffer('second-attachment');
            const binary2 = await db.binaries.add(attach2);
            e2.binaries.set('g.bin', binary2);

            const full = await buildFullXml(db);
            const inc = await assembleIncremental(db, cache);
            expect(inc.xmlText).assertEqual(full);
            expect(inc.stats.entryMisses).assertLarger(0);
            expect(inc.stats.groupMisses).assertLarger(0);
        });

        /**
         * 指纹变化（exportXml/版本变化代理）整缓存作废：全 miss，产物仍字节一致
         */
        it('fingerprint change clears cache but output stays byte-identical', 0, async () => {
            const db = await createRichDb('FpDb');
            const cache = new SaveFragmentCache();
            await assembleIncremental(db, cache);
            await buildFullXml(db);
            const inc = await assembleIncremental(db, cache, 'mismatched/9/9');
            const full = await buildFullXml(db);
            expect(inc.xmlText).assertEqual(full);
            expect(inc.stats.groupHits).assertEqual(0);
            expect(inc.stats.entryHits).assertEqual(0);
            expect(inc.stats.groupMisses).assertLarger(0);
        });

        /**
         * saveReady 集成冒烟：冷+暖两轮（WeakMap 缓存）产物经 saveContainerToFile
         * 落盘可被 Kdbx.load 加载，条目/ProtectedValue 保真
         */
        it('saveReady incremental round-trip loads (integration smoke)', 0, async () => {
            const cred = new kdbxweb.KdbxCredentials(kdbxweb.ProtectedValue.fromString('demo'));
            const db = kdbxweb.Kdbx.create(cred, 'FragSmokeDb');
            const entry = db.createEntry(db.getDefaultGroup());
            entry.fields.set('Title', 'frag-smoke-entry');
            entry.fields.set('Password', kdbxweb.ProtectedValue.fromString('frag-secret-123'));

            await kdbxweb.KdbxSnapshot.saveReady(db); // 第一轮：冷缓存
            const container = await kdbxweb.KdbxSnapshot.saveReady(db); // 第二轮：暖缓存

            const outPath = testDir + '/frag-smoke.kdbx';
            const x1 = testDir + '/frag-smoke-x1.tmp';
            const x2 = testDir + '/frag-smoke-x2.tmp';
            await kdbxweb.Kdbx.saveContainerToFile(container, cred, outPath, { x1Path: x1, x2Path: x2 });
            const loaded = await kdbxweb.Kdbx.load(await readFile(outPath), cred);

            expect(loaded.meta.name).assertEqual('FragSmokeDb');
            const loadedEntry = loaded.getDefaultGroup().entries[0];
            expect(loadedEntry.fields.get('Title')).assertEqual('frag-smoke-entry');
            const pwd = loadedEntry.fields.get('Password');
            expect(pwd instanceof kdbxweb.ProtectedValue).assertTrue();
            const pwdVal = pwd as kdbxweb.ProtectedValue;
            expect(kdbxweb.ByteUtils.bytesToString(pwdVal.getBinary())).assertEqual('frag-secret-123');
            cleanup([outPath, x1, x2]);
        });
    });
}
