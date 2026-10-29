import { Kdbx } from './kdbx';
import { KdbxContext } from './kdbx-context';
import { KdbxCredentials } from './kdbx-credentials';
import { KdbxHeader } from './kdbx-header';
import {
    KdbxBinary,
    KdbxBinaryDiskRef,
    KdbxBinaryWithHash
} from './kdbx-binaries';
import { ProtectedValue } from '../crypto/protected-value';
import { ProtectSaltGenerator } from '../crypto/protect-salt-generator';
import { KdbxError } from '../errors/kdbx-error';
import { CrsAlgorithm, ErrorCodes } from '../defs/consts';
import { AttachmentStore } from '../utils/attachment-store';
import { BinaryStream } from '../utils/binary-stream';
import {
    arrayToBuffer,
    bytesToHex,
    hexToBytes,
    stringToBytes
} from '../utils/byte-utils';
import { ValueType } from '../utils/var-dictionary';
import {
    serializeVirtualSaveReadyChunked,
    serializeVirtualSnapshotChunked
} from '../utils/virtual-xml';
import { SaveFragmentCache, assembleSaveReadyXmlChunked } from '../utils/fragment-xml';
import { MemoryChunkReader, KdbxStreamingXmlLoader, SequentialByteReader, SequentialReaderChunkReader, XmlParseProgress } from '../utils/xml-pull-parser';

const SNAPSHOT_MAGIC_0 = 0x4b; // 'K'
const SNAPSHOT_MAGIC_1 = 0x50; // 'P'
const SNAPSHOT_MAGIC_2 = 0x53; // 'S'
const SNAPSHOT_MAGIC_3 = 0x4e; // 'N'
const SNAPSHOT_VERSION_1 = 1;
const SNAPSHOT_VERSION_2 = 2;
const SNAPSHOT_VERSION_3 = 3;
const SNAPSHOT_VERSION = SNAPSHOT_VERSION_2;
const FIXED_HEADER_LENGTH = 18;
/** v3 固定头长度：magic4 + version2 + flags4 + headerLen4 + innerInfoLen4 + poolCount4 + xmlLen4 */
const V3_FIXED_HEADER_LENGTH = 26;
const HASH_LENGTH = 32;
const POOL_ENTRY_HEADER_LENGTH = 4 + 1 + HASH_LENGTH;
const FLAG_PROTECTED = 1;
/** v2：池条目为磁盘引用，只携带 hash+长度，不携带附件字节（P7 治理） */
const FLAG_STORE_REF = 2;
/** v3 容器 flags bit0：xml 区为原始 inner XML（Protected 值为内层流密文，需 innerInfo 解密）；
 * 0 = 明文快照 XML（KPSN v1/v2 buildXml 语义，供合并产物复用） */
const FLAG_V3_RAW_XML = 1;

/**
 * P0：save-ready 片段缓存，按 Kdbx 实例身份隔离（WeakMap 随实例 GC 生灭，
 * 不污染模型字段）。多库天然隔离；轮次内串行化由既有保存队列保证。
 */
const fragmentCaches = new WeakMap<Kdbx, SaveFragmentCache>();

/** splitSaveReadyContainer 产物：成品落盘所需最小集合（无模型） */
export interface SaveReadySplit {
    /** 容器头已就位（crsAlgorithm/protectedStreamKey 经 innerInfo 恢复）、附件池已导入；无 XML、无分组 */
    kdbx: Kdbx;
    /** save-ready inner XML 区视图（零拷贝 view，savePrebuiltToFile 直接落盘） */
    xmlBytes: Uint8Array;
}

/**
 * KPSN binary snapshot: in-memory transfer format for passing a database
 * model across thread boundaries without XML/base64 attachment inflation.
 *
 * Layout (all integers little-endian):
 *   [0..4)    magic 'KPSN'
 *   [4..6)    format version (uint16, 1 or 2)
 *   [6..10)   header length (uint32)
 *   [10..14)  xml length (uint32)
 *   [14..18)  pool count (uint32)
 *   header blob: KdbxHeader.write output (version, kdf, cipher, salts)
 *   xml blob: entry tree, attachments as refs only, protected values
 *             as ProtectedInMemPlainXml plaintext (same as saveXml)
 *   pool entries (ordered, index = binary ref):
 *     uint32 dataLength, uint8 flags, 32B sha256, data
 *     flags bit0 = protected
 *     flags bit1 = storeRef (v2): 附件字节留在加密缓存中，
 *       dataLength 为附件字节长度，条目不携带 data
 */
export class KdbxSnapshot {
    static isSnapshot(data: ArrayBuffer): boolean {
        if (!(data instanceof ArrayBuffer) || data.byteLength < FIXED_HEADER_LENGTH) {
            return false;
        }
        const bytes = new Uint8Array(data, 0, 4);
        return (
            bytes[0] === SNAPSHOT_MAGIC_0 &&
            bytes[1] === SNAPSHOT_MAGIC_1 &&
            bytes[2] === SNAPSHOT_MAGIC_2 &&
            bytes[3] === SNAPSHOT_MAGIC_3
        );
    }

    static save(kdbx: Kdbx, onProgress?: (percent: number) => void): Promise<ArrayBuffer> {
        return kdbx.credentials.ready.then(async () => {
            const ctx = new KdbxContext({ kdbx });
            ctx.exportXml = false;
            ctx.snapshot = true;
            // 主线程时间片让出：大库快照构建/序列化分块推进，规避 6s 冻结看门狗。
            // 延迟必须 ≥1ms：libuv uv__run_timers 以迭代开始的旧 loop->time 为基准，
            // delay=0 的新计时器在同一计时器相位内立即触发并无限链式执行，
            // 事件循环被饿死（真机 THREAD_BLOCK_6S 实证）；4ms 可靠退出相位。
            const yieldFn = (): Promise<void> => new Promise<void>((resolve) => {
                setTimeout(resolve, 4);
            });
            const buildStart = Date.now();
            const xml = await kdbx.buildVirtualXmlChunked(ctx, yieldFn, (done: number, total: number) => {
                if (onProgress) {
                    const percent = total > 0 ? Math.round((done / total) * 70) : 70;
                    onProgress(Math.min(70, percent));
                }
            });
            const buildElapsed = Math.max(Date.now() - buildStart, 1);
            // 融合反保护的虚拟树分块序列化：只读虚拟树，省去 unprotect/protect 两遍遍历；
            // 与 DOM 版 serializeUnprotectedToStringChunked 逐字节对齐；
            // 序列化进度以 buildXml 耗时为代理估算（两阶段节点规模同源）
            const serializeStart = Date.now();
            const serializeYield = (): Promise<void> => {
                if (onProgress) {
                    const elapsed = Date.now() - serializeStart;
                    const percent = 70 + Math.round((elapsed / Math.max(buildElapsed, 100)) * 27);
                    onProgress(Math.min(97, percent));
                }
                return yieldFn();
            };
            const xmlText = await serializeVirtualSnapshotChunked(xml, serializeYield);

            const headerStm = new BinaryStream();
            // header.write 校验要求 salts 存在（新建未落盘的模型没有），
            // 与 KdbxFormat.save/saveXml 保持同一语义；下次加密保存会重新生成，无保真影响
            kdbx.header.generateSalts();
            kdbx.header.write(headerStm);
            const headerData = headerStm.getWrittenBytes();
            const xmlData = arrayToBuffer(stringToBytes(xmlText));

            const pool = kdbx.binaries.getAllWithHashes();
            const payloads: Array<ArrayBuffer | undefined> = [];
            let totalLength = FIXED_HEADER_LENGTH + headerData.byteLength + xmlData.byteLength;
            for (const item of pool) {
                const payload = KdbxSnapshot.getPoolPayload(item.value, kdbx.binaries.store);
                payloads.push(payload);
                totalLength += POOL_ENTRY_HEADER_LENGTH + (payload ? payload.byteLength : 0);
            }

            const out = new ArrayBuffer(totalLength);
            const view = new DataView(out);
            const bytes = new Uint8Array(out);
            bytes[0] = SNAPSHOT_MAGIC_0;
            bytes[1] = SNAPSHOT_MAGIC_1;
            bytes[2] = SNAPSHOT_MAGIC_2;
            bytes[3] = SNAPSHOT_MAGIC_3;
            let pos = 4;
            view.setUint16(pos, SNAPSHOT_VERSION, true);
            pos += 2;
            view.setUint32(pos, headerData.byteLength, true);
            pos += 4;
            view.setUint32(pos, xmlData.byteLength, true);
            pos += 4;
            view.setUint32(pos, pool.length, true);
            pos += 4;
            bytes.set(new Uint8Array(headerData), pos);
            pos += headerData.byteLength;
            bytes.set(new Uint8Array(xmlData), pos);
            pos += xmlData.byteLength;
            for (let i = 0; i < pool.length; i++) {
                const hashBytes = hexToBytes(pool[i].hash);
                if (hashBytes.length !== HASH_LENGTH) {
                    throw new KdbxError(ErrorCodes.FileCorrupt, 'bad binary hash');
                }
                const value = pool[i].value;
                const payload = payloads[i];
                let flags = 0;
                let dataLength: number;
                if (payload === undefined) {
                    // 磁盘引用条目（v2）：不携带附件字节
                    flags |= FLAG_STORE_REF;
                    dataLength = (value as KdbxBinaryDiskRef).byteLength;
                } else {
                    dataLength = payload.byteLength;
                }
                if (value instanceof ProtectedValue) {
                    flags |= FLAG_PROTECTED;
                } else if (value instanceof KdbxBinaryDiskRef && value.isProtected) {
                    flags |= FLAG_PROTECTED;
                }
                view.setUint32(pos, dataLength, true);
                pos += 4;
                view.setUint8(pos, flags);
                pos += 1;
                bytes.set(hashBytes, pos);
                pos += HASH_LENGTH;
                if (payload !== undefined) {
                    bytes.set(new Uint8Array(payload), pos);
                    pos += payload.byteLength;
                }
            }
            if (onProgress) {
                onProgress(100);
            }
            return out;
        });
    }

    /**
     * 是否为 save-ready v3 容器（saveReady 产物，FLAG_V3_RAW_XML 置位）：
     * Worker 据此走 saveContainerToFile 快路径（免 XML 解析/免模型重建），
     * 否则回退 KPSN v1/v2 快照 load 全模型路径。仅做定长头魔数/版本/flags 判定。
     */
    static isSaveReadyContainer(data: ArrayBuffer): boolean {
        if (!(data instanceof ArrayBuffer) || data.byteLength < V3_FIXED_HEADER_LENGTH) {
            return false;
        }
        const bytes = new Uint8Array(data);
        if (
            bytes[0] !== SNAPSHOT_MAGIC_0 || bytes[1] !== SNAPSHOT_MAGIC_1 ||
            bytes[2] !== SNAPSHOT_MAGIC_2 || bytes[3] !== SNAPSHOT_MAGIC_3
        ) {
            return false;
        }
        const version = bytes[4] | (bytes[5] << 8);
        if (version !== SNAPSHOT_VERSION_3) {
            return false;
        }
        const flags = bytes[6] | (bytes[7] << 8) | (bytes[8] << 16) | (bytes[9] << 24);
        return (flags & FLAG_V3_RAW_XML) !== 0;
    }

    /**
     * 产出 save-ready v3 容器（保存快路径 X0 产出侧）：
     * 布局 [26B 固定头][header blob][innerInfo][pool][save-ready inner XML]，
     * raw XML 模式（FLAG_V3_RAW_XML）——XML 区 Protected 值为内层流密文
     * （发射时以新 protectedStreamKey 的密钥流加密，非变异）。
     * Worker 侧经 splitSaveReadyContainer 拆分后免解析/免重建直接落盘
     * （KdbxFormat.savePrebuiltToFile）。
     * 头部定稿与 saveToFile 同序：upgradeMinorVersionIfNeeded → generateSalts →
     * kdfSalt 覆盖（XC 两阶段挑战盐 / B 预取 seed 注入），此后容器头即成品外层头。
     * XML 区经 P0 片段缓存增量装配（字节与全量路径一致；缓存内存超限回退全量）。
     * 门控：仅 v4 + ChaCha20/AES（canSavePrebuilt）。
     * @param onProgress 保存进度百分比回调（0-100，主线程 HUD 刷新）
     * @param opts kdfSalt：覆盖 KDF seed 'S'（32 字节）
     */
    static saveReady(
        kdbx: Kdbx,
        onProgress?: (percent: number) => void,
        opts?: { kdfSalt?: ArrayBuffer }
    ): Promise<ArrayBuffer> {
        return kdbx.credentials.ready.then(async () => {
            if (!kdbx.canSavePrebuilt()) {
                throw new KdbxError(
                    ErrorCodes.Unsupported,
                    'saveReady requires kdbx v4 + ChaCha20/AES'
                );
            }
            const ctx = new KdbxContext({ kdbx });
            ctx.exportXml = false;
            ctx.snapshot = false;
            // 主线程时间片让出（同 save：4ms 可靠退出计时器相位，规避 6s 冻结看门狗）
            const yieldFn = (): Promise<void> => new Promise<void>((resolve) => {
                setTimeout(resolve, 4);
            });
            // 头部定稿（saveToFile 同序）
            kdbx.upgradeMinorVersionIfNeeded();
            kdbx.header.generateSalts();
            const kdfSalt = opts?.kdfSalt;
            if (kdfSalt) {
                if (kdfSalt.byteLength !== 32) {
                    throw new KdbxError(ErrorCodes.InvalidArg, 'kdfSalt must be 32 bytes');
                }
                const kdfParameters = kdbx.header.kdfParameters;
                if (!kdfParameters) {
                    throw new KdbxError(ErrorCodes.InvalidState, 'no kdf params');
                }
                kdfParameters.set('S', ValueType.Bytes, kdfSalt);
            }
            const streamKey = kdbx.header.protectedStreamKey;
            const crsAlgorithm = kdbx.header.crsAlgorithm;
            if (!streamKey || crsAlgorithm === undefined) {
                throw new KdbxError(ErrorCodes.InvalidState, 'bad header parameters');
            }
            const gen = await ProtectSaltGenerator.create(streamKey, crsAlgorithm);

            // P0：save-ready 片段缓存增量装配（按 Kdbx 实例隔离，随实例生灭）；
            // 缓存内存超限（disabled）时回退全量路径
            let cache = fragmentCaches.get(kdbx);
            if (!cache) {
                cache = new SaveFragmentCache();
                fragmentCaches.set(kdbx, cache);
            }
            cache.beginRound(
                `${ctx.exportXml}/${kdbx.versionMajor}/${kdbx.versionMinor}`
            );
            let xmlText: string;
            try {
                if (cache.disabled) {
                    // 全量回退路径（Phase 0 计时：build/serialize 拆分）
                    const buildStart = Date.now();
                    const xml = await kdbx.buildVirtualXmlChunked(
                        ctx,
                        yieldFn,
                        (done: number, total: number) => {
                            if (onProgress) {
                                const percent = total > 0 ? Math.round((done / total) * 70) : 70;
                                onProgress(Math.min(70, percent));
                            }
                        }
                    );
                    const buildMs = Date.now() - buildStart;
                    const serializeStart = Date.now();
                    const serializeYield = (): Promise<void> => {
                        return yieldFn();
                    };
                    xmlText = await serializeVirtualSaveReadyChunked(xml, gen, serializeYield);
                    console.info(
                        'saveReady full path: build=' + buildMs +
                        'ms, serialize=' + (Date.now() - serializeStart) + 'ms'
                    );
                } else {
                    const assembled = await assembleSaveReadyXmlChunked(
                        kdbx,
                        ctx,
                        gen,
                        cache,
                        yieldFn,
                        (done: number, total: number) => {
                            if (onProgress) {
                                const percent = total > 0 ? Math.round((done / total) * 97) : 97;
                                onProgress(Math.min(97, percent));
                            }
                        }
                    );
                    xmlText = assembled.xmlText;
                    const stats = assembled.stats;
                    console.info(
                        'saveReady fragment cache: groupHit=' + stats.groupHits +
                        ', groupMiss=' + stats.groupMisses +
                        ', entryHit=' + stats.entryHits +
                        ', entryMiss=' + stats.entryMisses +
                        ', digest=' + stats.digestMs + 'ms' +
                        ', build=' + stats.buildMs + 'ms' +
                        ', assemble=' + stats.assembleMs + 'ms'
                    );
                }
            } finally {
                cache.endRound();
            }
            const encodeStart = Date.now();
            const xmlData = arrayToBuffer(stringToBytes(xmlText));
            console.info(
                'saveReady encode: ' + (Date.now() - encodeStart) +
                'ms, xmlChars=' + xmlText.length
            );
            const prefix = KdbxSnapshot.buildV3ContainerPrefix(
                kdbx, true, xmlData.byteLength
            );
            const out = new Uint8Array(prefix.byteLength + xmlData.byteLength);
            out.set(prefix, 0);
            out.set(new Uint8Array(xmlData), prefix.byteLength);
            if (onProgress) {
                onProgress(100);
            }
            return out.buffer;
        });
    }

    static load(data: ArrayBuffer, credentials: KdbxCredentials,
        maxDecompressedBytes?: number, attachmentStore?: AttachmentStore): Promise<Kdbx> {
        if (!KdbxSnapshot.isSnapshot(data)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'data'));
        }
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        kdbx.binaries.store = attachmentStore;
        const ctx = new KdbxContext({ kdbx });
        return kdbx.credentials.ready.then(() => {
            try {
                const stm = new BinaryStream(data);
                stm.readBytes(4);
                const version = stm.getUint16(true);
                if (version === SNAPSHOT_VERSION_3) {
                    // v3 直传/save-ready 容器（Worker merge/改密回退需要全模型时）
                    return KdbxSnapshot.loadV3Container(
                        stm, data, kdbx, ctx, maxDecompressedBytes, attachmentStore
                    );
                }
                if (version !== SNAPSHOT_VERSION_1 && version !== SNAPSHOT_VERSION_2) {
                    throw new KdbxError(ErrorCodes.InvalidVersion, 'bad snapshot version');
                }
                const headerLength = stm.getUint32(true);
                const xmlLength = stm.getUint32(true);
                if (maxDecompressedBytes !== undefined && xmlLength > maxDecompressedBytes) {
                    throw new KdbxError(
                        ErrorCodes.DecompressedTooLarge,
                        `snapshot xml ${xmlLength} exceeds limit ${maxDecompressedBytes}`
                    );
                }
                const poolCount = stm.getUint32(true);
                const minPoolBytes = poolCount * POOL_ENTRY_HEADER_LENGTH;
                if (
                    FIXED_HEADER_LENGTH + headerLength + xmlLength + minPoolBytes >
                    data.byteLength
                ) {
                    throw new KdbxError(ErrorCodes.FileCorrupt, 'bad snapshot layout');
                }
                const headerData = stm.readBytes(headerLength);
                kdbx.header = KdbxHeader.read(new BinaryStream(headerData), ctx);
                // crsAlgorithm 属 v4 内层头字段（InnerRandomStreamID），不在外层头序列化输出中，
                // 快照无法携带；恢复为库默认值，后续 save() 的内层头会原样写入
                if (kdbx.header.versionMajor >= 4 && kdbx.header.crsAlgorithm === undefined) {
                    kdbx.header.crsAlgorithm = CrsAlgorithm.ChaCha20;
                }
                const xmlData = stm.readBytes(xmlLength);

                const pool = KdbxSnapshot.readPoolFromStream(stm, poolCount, attachmentStore);
                kdbx.binaries.importPool(pool);

                const reader = new MemoryChunkReader(xmlData);
                return KdbxStreamingXmlLoader.load(kdbx, ctx, reader).then(() => {
                    kdbx.xml = undefined;
                    return kdbx;
                });
            } catch (error) {
                if (error instanceof KdbxError) {
                    throw error;
                }
                throw new KdbxError(ErrorCodes.FileCorrupt, `bad snapshot: ${error}`);
            }
        });
    }

    /**
     * v3 容器内存加载（load() 的 v3 分支）：布局 [26B 固定头][header][innerInfo][pool][xml]。
     * raw XML（save-ready 容器）经 applyInnerInfo 恢复 crsAlgorithm/protectedStreamKey
     * 后由 KdbxStreamingXmlLoader 边解析边解密 Protected 值；非 raw（明文快照 XML）
     * 与 v1/v2 语义一致。
     */
    private static loadV3Container(
        stm: BinaryStream,
        data: ArrayBuffer,
        kdbx: Kdbx,
        ctx: KdbxContext,
        maxDecompressedBytes: number | undefined,
        attachmentStore: AttachmentStore | undefined
    ): Promise<Kdbx> {
        const flags = stm.getUint32(true);
        const rawXml = (flags & FLAG_V3_RAW_XML) !== 0;
        const headerLength = stm.getUint32(true);
        const innerInfoLength = stm.getUint32(true);
        const poolCount = stm.getUint32(true);
        const xmlLength = stm.getUint32(true);
        if (maxDecompressedBytes !== undefined && xmlLength > maxDecompressedBytes) {
            throw new KdbxError(
                ErrorCodes.DecompressedTooLarge,
                `container xml ${xmlLength} exceeds limit ${maxDecompressedBytes}`
            );
        }
        const minPoolBytes = poolCount * POOL_ENTRY_HEADER_LENGTH;
        if (
            V3_FIXED_HEADER_LENGTH + headerLength + innerInfoLength + minPoolBytes + xmlLength >
            data.byteLength
        ) {
            throw new KdbxError(ErrorCodes.FileCorrupt, 'bad container layout');
        }
        kdbx.header = KdbxHeader.read(
            new BinaryStream(stm.readBytes(headerLength)), ctx
        );
        if (rawXml) {
            KdbxSnapshot.applyInnerInfo(kdbx, new Uint8Array(stm.readBytes(innerInfoLength)));
        } else {
            stm.readBytes(innerInfoLength);
            if (kdbx.header.versionMajor >= 4 && kdbx.header.crsAlgorithm === undefined) {
                kdbx.header.crsAlgorithm = CrsAlgorithm.ChaCha20;
            }
        }
        const pool = KdbxSnapshot.readPoolFromStream(stm, poolCount, attachmentStore);
        kdbx.binaries.importPool(pool);
        const xmlData = stm.readBytes(xmlLength);
        const reader = new MemoryChunkReader(xmlData);
        return KdbxStreamingXmlLoader.load(kdbx, ctx, reader).then(() => {
            kdbx.xml = undefined;
            return kdbx;
        });
    }

    /**
     * 从 BinaryStream 顺序读取池条目（v1/v2/v3 共用编码：
     * uint32 dataLength, uint8 flags, 32B sha256, [data]）
     */
    private static readPoolFromStream(
        stm: BinaryStream,
        poolCount: number,
        attachmentStore: AttachmentStore | undefined
    ): KdbxBinaryWithHash[] {
        const pool: KdbxBinaryWithHash[] = [];
        for (let i = 0; i < poolCount; i++) {
            const dataLength = stm.getUint32(true);
            const flags = stm.getUint8();
            const hashBytes = stm.readBytes(HASH_LENGTH);
            const hash = bytesToHex(hashBytes);
            let value: KdbxBinary;
            if ((flags & FLAG_STORE_REF) !== 0) {
                // 磁盘引用：附件字节留在加密缓存，仅在内存保留元信息
                if (!attachmentStore) {
                    throw new KdbxError(
                        ErrorCodes.InvalidState,
                        'snapshot has disk-ref attachments but no attachment store'
                    );
                }
                value = new KdbxBinaryDiskRef(
                    hash, dataLength, (flags & FLAG_PROTECTED) !== 0
                );
            } else {
                const payload = stm.readBytes(dataLength);
                value = (flags & FLAG_PROTECTED) !== 0
                    ? ProtectedValue.fromBinary(payload)
                    : payload;
            }
            pool.push({ hash, value });
        }
        return pool;
    }

    /**
     * 计算池条目载荷：
     * - 磁盘引用且 store 可用 → undefined（条目只携带 hash+长度）
     * - 磁盘引用但 store 缺失 → 拒绝（无法恢复字节）
     * - 其余 → 序列化字节
     */
    private static getPoolPayload(
        value: KdbxBinary,
        store: AttachmentStore | undefined
    ): ArrayBuffer | undefined {
        if (value instanceof KdbxBinaryDiskRef) {
            if (!store) {
                throw new KdbxError(
                    ErrorCodes.InvalidState,
                    'disk-ref attachments require an attachment store'
                );
            }
            return undefined;
        }
        if (value instanceof ProtectedValue) {
            return arrayToBuffer(value.getBinary());
        }
        return value.slice(0);
    }

    // ==================== v3 直传容器（Worker→主线程原始 XML 直传） ====================

    /**
     * 构建 v3 容器前缀（Worker 产容器时调用）：[fixed 26B][header blob][innerInfo][pool entries]。
     * XML 区不在此构建——由调用方从 inner 明文文件流式拷贝追加（内存窗口与文件大小解耦）。
     * 前置条件：kdbx.header 已完成 readInnerHeaderFromFile（含 crsAlgorithm/protectedStreamKey）、
     * binaries 已 computeHashes（池条目 hash 就绪）
     * @param kdbx 已解析外层头 + inner header 的宿主对象
     * @param rawXml true=xml 区为原始 inner XML（需 innerInfo）；false=明文快照 XML
     * @param xmlLength XML 区字节数（CP2' 已由调用方检查）
     */
    static buildV3ContainerPrefix(kdbx: Kdbx, rawXml: boolean, xmlLength: number): Uint8Array {
        const headerStm = new BinaryStream();
        // 不 generateSalts：保留文件真实头（与 v1/v2 快照"新库补盐"语义不同，v3 直传保真）
        kdbx.header.write(headerStm);
        const headerData = headerStm.getWrittenBytes();

        let innerInfoData: ArrayBuffer = new ArrayBuffer(0);
        if (rawXml) {
            const streamKey = kdbx.header.protectedStreamKey;
            const crsAlgorithm = kdbx.header.crsAlgorithm;
            if (!streamKey || crsAlgorithm === undefined) {
                throw new KdbxError(
                    ErrorCodes.FileCorrupt,
                    'missing inner stream info for raw-xml container'
                );
            }
            const keyBytes = new Uint8Array(streamKey);
            const innerStm = new BinaryStream();
            innerStm.setUint8(crsAlgorithm);
            innerStm.setUint32(keyBytes.length, true);
            innerStm.writeBytes(keyBytes);
            innerInfoData = innerStm.getWrittenBytes();
        }

        const pool = kdbx.binaries.getAllWithHashes();
        const store = kdbx.binaries.store;
        const out = new BinaryStream();
        out.setUint8(SNAPSHOT_MAGIC_0);
        out.setUint8(SNAPSHOT_MAGIC_1);
        out.setUint8(SNAPSHOT_MAGIC_2);
        out.setUint8(SNAPSHOT_MAGIC_3);
        out.setUint16(SNAPSHOT_VERSION_3, true);
        out.setUint32(rawXml ? FLAG_V3_RAW_XML : 0, true);
        out.setUint32(headerData.byteLength, true);
        out.setUint32(innerInfoData.byteLength, true);
        out.setUint32(pool.length, true);
        out.setUint32(xmlLength, true);
        out.writeBytes(headerData);
        out.writeBytes(innerInfoData);
        for (let i = 0; i < pool.length; i++) {
            const hashBytes = hexToBytes(pool[i].hash);
            if (hashBytes.length !== HASH_LENGTH) {
                throw new KdbxError(ErrorCodes.FileCorrupt, 'bad binary hash');
            }
            const value = pool[i].value;
            const payload = KdbxSnapshot.getPoolPayload(value, store);
            let flags = 0;
            let dataLength: number;
            if (payload === undefined) {
                flags |= FLAG_STORE_REF;
                dataLength = (value as KdbxBinaryDiskRef).byteLength;
            } else {
                dataLength = payload.byteLength;
            }
            if (value instanceof ProtectedValue) {
                flags |= FLAG_PROTECTED;
            } else if (value instanceof KdbxBinaryDiskRef && value.isProtected) {
                flags |= FLAG_PROTECTED;
            }
            out.setUint32(dataLength, true);
            out.setUint8(flags);
            out.writeBytes(hashBytes);
            if (payload !== undefined) {
                out.writeBytes(payload);
            }
        }
        return new Uint8Array(out.getWrittenBytes());
    }

    /**
     * 从顺序字节流加载 v3 直传容器（主线程消费：会话解包 Reader 边解包边协作解析）。
     * 布局见 buildV3ContainerPrefix；RAW_XML 模式携带 innerInfo（crsAlgorithm +
     * protectedStreamKey），KdbxStreamingXmlLoader 边解析边解密 Protected 值。
     * v1/v2 内存快照仍走 load()
     */
    static loadFromReader(
        reader: SequentialByteReader,
        credentials: KdbxCredentials,
        options?: {
            maxDecompressedBytes?: number;
            attachmentStore?: AttachmentStore;
            /** XML 解析进度上报（宿主刷新 HUD；传入后解析器周期让出事件循环） */
            onXmlProgress?: (percent: number) => void;
        }
    ): Promise<Kdbx> {
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        kdbx.binaries.store = options?.attachmentStore;
        const ctx = new KdbxContext({ kdbx });
        return kdbx.credentials.ready.then(() => {
            const started = Date.now();
            return KdbxSnapshot.readExact(reader, V3_FIXED_HEADER_LENGTH).then((fixedBytes) => {
                const fixedView = new DataView(arrayToBuffer(fixedBytes));
                if (
                    fixedBytes[0] !== SNAPSHOT_MAGIC_0 || fixedBytes[1] !== SNAPSHOT_MAGIC_1 ||
                    fixedBytes[2] !== SNAPSHOT_MAGIC_2 || fixedBytes[3] !== SNAPSHOT_MAGIC_3
                ) {
                    throw new KdbxError(ErrorCodes.FileCorrupt, 'bad v3 container magic');
                }
                const version = fixedView.getUint16(4, true);
                if (version !== SNAPSHOT_VERSION_3) {
                    throw new KdbxError(ErrorCodes.InvalidVersion, 'bad container version');
                }
                const rawXml = (fixedView.getUint32(6, true) & FLAG_V3_RAW_XML) !== 0;
                const headerLength = fixedView.getUint32(10, true);
                const innerInfoLength = fixedView.getUint32(14, true);
                const poolCount = fixedView.getUint32(18, true);
                const xmlLength = fixedView.getUint32(22, true);
                if (options?.maxDecompressedBytes !== undefined &&
                    xmlLength > options.maxDecompressedBytes) {
                    throw new KdbxError(
                        ErrorCodes.DecompressedTooLarge,
                        `container xml ${xmlLength} exceeds limit ${options.maxDecompressedBytes}`
                    );
                }
                console.info(
                    'v3 restore stage: fixed header=' + (Date.now() - started) +
                    'ms, xmlLength=' + xmlLength + ', poolCount=' + poolCount
                );
                const headerStart = Date.now();
                return KdbxSnapshot.readExact(reader, headerLength).then((headerBytes) => {
                    kdbx.header = KdbxHeader.read(new BinaryStream(arrayToBuffer(headerBytes)), ctx);
                    console.info('v3 restore stage: header=' + (Date.now() - headerStart) + 'ms');
                    return KdbxSnapshot.readExact(reader, innerInfoLength).then((innerBytes) => {
                        if (rawXml) {
                            KdbxSnapshot.applyInnerInfo(kdbx, innerBytes);
                        }
                        const poolStart = Date.now();
                        return KdbxSnapshot.readPoolFromReader(reader, poolCount,
                            options?.attachmentStore).then((pool) => {
                            console.info(
                                'v3 restore stage: pool=' + (Date.now() - poolStart) +
                                'ms, entries=' + pool.length
                            );
                            kdbx.binaries.importPool(pool);
                            const chunkReader = new SequentialReaderChunkReader(reader, xmlLength);
                            const progress: XmlParseProgress | undefined =
                                options?.onXmlProgress === undefined
                                    ? undefined
                                    : {
                                        onProgress: options.onXmlProgress,
                                        totalBytes: xmlLength,
                                        intervalMs: 150
                                    };
                            return KdbxStreamingXmlLoader.load(kdbx, ctx, chunkReader, progress).then(() => {
                                kdbx.xml = undefined;
                                console.info(
                                    'v3 restore total: ' + (Date.now() - started) +
                                    'ms, xmlLength=' + xmlLength
                                );
                                return kdbx;
                            });
                        });
                    });
                });
            }).catch((error) => {
                if (error instanceof KdbxError) {
                    throw error;
                }
                throw new KdbxError(ErrorCodes.FileCorrupt, `bad v3 container: ${error}`);
            });
        });
    }

    /**
     * 顺序读满 n 字节（流式 Reader 单次 read 可能短读——仅返回当前解密块内
     * 可用字节，循环拉取凑满；EOF/无法凑满视为损坏）
     */
    private static readExact(reader: SequentialByteReader, n: number): Promise<Uint8Array> {
        if (n === 0) {
            return Promise.resolve(new Uint8Array(0));
        }
        const parts: Uint8Array[] = [];
        let received = 0;
        const pull = (): Promise<Uint8Array> => {
            return reader.read(n - received).then((bytes: Uint8Array | null) => {
                if (bytes === null || bytes.length === 0) {
                    throw new KdbxError(ErrorCodes.FileCorrupt, `container short read: ${n}`);
                }
                parts.push(bytes);
                received += bytes.length;
                if (received >= n) {
                    const out = new Uint8Array(n);
                    let offset = 0;
                    for (const part of parts) {
                        out.set(part, offset);
                        offset += part.length;
                    }
                    return out;
                }
                return pull();
            });
        };
        return pull();
    }

    /**
     * 应用 innerInfo blob：[uint8 crsAlgorithm][uint32 keyLen][key bytes]
     * （RAW_XML 模式的 Protected 值解密参数，保真优于 v1/v2 的默认补 ChaCha20）
     */
    private static applyInnerInfo(kdbx: Kdbx, innerBytes: Uint8Array): void {
        if (innerBytes.length < 5) {
            throw new KdbxError(ErrorCodes.FileCorrupt, 'bad innerInfo length');
        }
        const view = new DataView(arrayToBuffer(innerBytes));
        const crsAlgorithm = view.getUint8(0);
        const keyLength = view.getUint32(1, true);
        if (5 + keyLength !== innerBytes.length) {
            throw new KdbxError(ErrorCodes.FileCorrupt, 'bad innerInfo key length');
        }
        kdbx.header.crsAlgorithm = crsAlgorithm;
        kdbx.header.protectedStreamKey = arrayToBuffer(innerBytes.subarray(5));
    }

    /**
     * 从顺序流读取池条目（编码与 v1/v2 load 完全同构）
     */
    private static readPoolFromReader(
        reader: SequentialByteReader,
        poolCount: number,
        attachmentStore: AttachmentStore | undefined
    ): Promise<KdbxBinaryWithHash[]> {
        const pool: KdbxBinaryWithHash[] = [];
        const next = (index: number): Promise<KdbxBinaryWithHash[]> => {
            if (index >= poolCount) {
                return Promise.resolve(pool);
            }
            return KdbxSnapshot.readExact(reader, POOL_ENTRY_HEADER_LENGTH).then((entryHead) => {
                const headView = new DataView(arrayToBuffer(entryHead));
                const dataLength = headView.getUint32(0, true);
                const flags = headView.getUint8(4);
                const hash = bytesToHex(entryHead.subarray(5));
                let value: KdbxBinary;
                if ((flags & FLAG_STORE_REF) !== 0) {
                    if (!attachmentStore) {
                        throw new KdbxError(
                            ErrorCodes.InvalidState,
                            'container has disk-ref attachments but no attachment store'
                        );
                    }
                    value = new KdbxBinaryDiskRef(hash, dataLength, (flags & FLAG_PROTECTED) !== 0);
                    pool.push({ hash, value });
                    return next(index + 1);
                }
                return KdbxSnapshot.readExact(reader, dataLength).then((payload) => {
                    value = (flags & FLAG_PROTECTED) !== 0
                        ? ProtectedValue.fromBinary(arrayToBuffer(payload))
                        : arrayToBuffer(payload);
                    pool.push({ hash, value });
                    return next(index + 1);
                });
            });
        };
        return next(0);
    }

    /**
     * 拆分 save-ready v3 容器（Worker 快路径消费侧）：
     * 解析固定头/header/innerInfo/池并导入，XML 区以零拷贝视图返回——
     * 全程不解析 XML、不构建模型（对照 load()/loadV3Container 的全模型路径，
     * 供 merge/改密等回退场景使用）。
     * 仅接受 raw XML 容器（saveReady 产出，FLAG_V3_RAW_XML 置位）；
     * 池序 = XML Ref 序（buildV3ContainerPrefix 同源保证）。
     */
    static splitSaveReadyContainer(
        data: ArrayBuffer,
        credentials: KdbxCredentials,
        options?: {
            maxDecompressedBytes?: number;
            attachmentStore?: AttachmentStore;
        }
    ): Promise<SaveReadySplit> {
        if (!KdbxSnapshot.isSnapshot(data)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'data'));
        }
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        kdbx.binaries.store = options?.attachmentStore;
        const ctx = new KdbxContext({ kdbx });
        return kdbx.credentials.ready.then(() => {
            try {
                const stm = new BinaryStream(data);
                stm.readBytes(4);
                const version = stm.getUint16(true);
                if (version !== SNAPSHOT_VERSION_3) {
                    throw new KdbxError(
                        ErrorCodes.InvalidVersion,
                        'save-ready container must be v3'
                    );
                }
                const flags = stm.getUint32(true);
                if ((flags & FLAG_V3_RAW_XML) === 0) {
                    throw new KdbxError(
                        ErrorCodes.InvalidArg,
                        'container is not save-ready (raw xml required)'
                    );
                }
                const headerLength = stm.getUint32(true);
                const innerInfoLength = stm.getUint32(true);
                const poolCount = stm.getUint32(true);
                const xmlLength = stm.getUint32(true);
                if (
                    options?.maxDecompressedBytes !== undefined &&
                    xmlLength > options.maxDecompressedBytes
                ) {
                    throw new KdbxError(
                        ErrorCodes.DecompressedTooLarge,
                        `container xml ${xmlLength} exceeds limit ${options.maxDecompressedBytes}`
                    );
                }
                const minPoolBytes = poolCount * POOL_ENTRY_HEADER_LENGTH;
                if (
                    V3_FIXED_HEADER_LENGTH + headerLength + innerInfoLength +
                    minPoolBytes + xmlLength > data.byteLength
                ) {
                    throw new KdbxError(ErrorCodes.FileCorrupt, 'bad container layout');
                }
                kdbx.header = KdbxHeader.read(
                    new BinaryStream(stm.readBytes(headerLength)), ctx
                );
                if (kdbx.header.versionMajor !== 4) {
                    throw new KdbxError(
                        ErrorCodes.InvalidVersion,
                        'save-ready container requires kdbx v4'
                    );
                }
                KdbxSnapshot.applyInnerInfo(kdbx, new Uint8Array(stm.readBytes(innerInfoLength)));
                const pool = KdbxSnapshot.readPoolFromStream(
                    stm, poolCount, options?.attachmentStore
                );
                kdbx.binaries.importPool(pool);
                const xmlBytes = new Uint8Array(data, stm.pos, xmlLength);
                return { kdbx: kdbx, xmlBytes: xmlBytes };
            } catch (error) {
                if (error instanceof KdbxError) {
                    throw error;
                }
                throw new KdbxError(ErrorCodes.FileCorrupt, `bad save-ready container: ${error}`);
            }
        });
    }
}
