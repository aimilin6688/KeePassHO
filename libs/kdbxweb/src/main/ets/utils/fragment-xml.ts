import { ProtectedValue } from '../crypto/protected-value';
import { ProtectSaltGenerator } from '../crypto/protect-salt-generator';
import * as XmlNames from '../defs/xml-names';
import { AutoTypeObfuscationOptions, Icons } from '../defs/consts';
import {
    KdbxBinaries,
    KdbxBinary,
    KdbxBinaryRef,
    KdbxBinaryWithHash
} from '../format/kdbx-binaries';
import { KdbxContext } from '../format/kdbx-context';
import { KdbxCustomDataMap } from '../format/kdbx-custom-data';
import { KdbxEntry } from '../format/kdbx-entry';
import { KdbxGroup } from '../format/kdbx-group';
import { KdbxTimes } from '../format/kdbx-times';
import { Kdbx } from '../format/kdbx';
import { KdbxUuid } from '../format/kdbx-uuid';
import { bytesToBase64 } from './byte-utils';
import { escapeAttr, escapeText, strToBoolean } from './xml-utils';
import { VirtualXmlDocument, VirtualXmlElement, XML_PROLOG } from './virtual-xml';
import { Element, Node } from '@xmldom/xmldom';

/**
 * save-ready 片段缓存增量序列化（P0，方案③：明文片段 + 内容摘要校验 + 每轮轻量重加密）。
 *
 * 核心思路：单条目编辑场景下，2059 个条目中 2058 个的序列化结果逐字节不变
 * （明文语义不变；密文随每轮新 protectedStreamKey 变化，故缓存明文语义片段，
 * 装配时按文档序对 protected 槽位重做 XOR+base64）。
 *
 * 字节一致性（硬验收）：
 * - 片段化序列化 emitElement* 与 serializeVirtualSaveReadyChunked 逐规则镜像
 *   （protected byteLength>0 → '>' + escapeText(base64(value^salt^newSalt)) + '</tag>'；
 *   byteLength=0 → '/>'；非 protected 无文本无子 → '/>'；有文本 → escapeText）。
 * - 装配顺序 = buildVirtualXmlChunked 任务队列产出的文档序（分组先于条目、
 *   各自保持原序，深度优先），gen.getSalt 按该序推进密钥流 —— 与全量路径
 *   逐位置相等。
 * - 摘要（FNV-1a）覆盖 write()/writeSelf() 的全部读取集合，miss 即重建片段，
 *   不依赖任何脏标记审计。
 */

/** 单个 protected 槽位：装配时位于其前后字符串段之间，按文档序重加密 */
export interface ProtectedSlot {
    /** 明文异或态字节（ProtectedValue.value，生成片段时的内存态） */
    value: Uint8Array;
    /** 内存盐（ProtectedValue.salt） */
    salt: Uint8Array;
    /** 槽位字节长度（getSalt 推进量，生成时固定） */
    byteLength: number;
}

/** 片段内容块：字符串段（已转义）或 protected 槽位，按文档序交错 */
export type FragmentChunk = string | ProtectedSlot;

/** 条目/分组级序列化片段（明文语义，跨轮可复用） */
export interface XmlFragment {
    /** 已转义的非保护文本段与 protected 槽位（文档序） */
    chunks: FragmentChunk[];
    /** 内容摘要（脏判定） */
    digest: number;
    /** 字符量估算（缓存内存上限管控） */
    chars: number;
}

/** 片段缓存内存上限（字符数）：超限禁用缓存，后续轮次回退全量路径 */
const MAX_CACHE_CHARS = 32 * 1024 * 1024;

/**
 * save-ready 片段缓存（按对象身份键控，随 Kdbx 实例生灭）。
 * 每轮 begin/end 旋转：prev 命中即晋升回 curr，未访问的条目（已删除/移出树）
 * 在 endRound 后自然淘汰。
 * disabled 后调用方应走全量路径（指纹变化时自动复位重新蓄热）。
 */
export class SaveFragmentCache {
    private fingerprint = '';
    private currGroups = new Map<KdbxGroup, XmlFragment>();
    private currEntries = new Map<KdbxEntry, XmlFragment>();
    private prevGroups: Map<KdbxGroup, XmlFragment> | undefined;
    private prevEntries: Map<KdbxEntry, XmlFragment> | undefined;
    private currChars = 0;
    private prevChars = 0;
    /** 内存超限后置位：本轮继续用已缓存的片段，下一轮起调用方回退全量 */
    disabled = false;

    /**
     * 开始一轮装配。指纹（exportXml/versionMajor/versionMinor）变化 → 整缓存作废
     * （升级 minor 版本、上下文切换等场景），同时复位 disabled 重新蓄热。
     */
    beginRound(fingerprint: string): void {
        if (this.fingerprint !== fingerprint) {
            this.fingerprint = fingerprint;
            this.currGroups.clear();
            this.currEntries.clear();
            this.currChars = 0;
            this.disabled = false;
        }
        this.prevGroups = this.currGroups;
        this.prevEntries = this.currEntries;
        this.prevChars = this.currChars;
        this.currGroups = new Map<KdbxGroup, XmlFragment>();
        this.currEntries = new Map<KdbxEntry, XmlFragment>();
        this.currChars = 0;
    }

    /** 结束一轮装配：淘汰上一轮残留（未命中即已删除/已变更对象的旧片段） */
    endRound(): void {
        this.prevGroups = undefined;
        this.prevEntries = undefined;
        this.prevChars = 0;
    }

    getGroup(group: KdbxGroup, digest: number): XmlFragment | undefined {
        let fragment = this.currGroups.get(group);
        if (fragment === undefined) {
            fragment = this.promote(this.currGroups, this.prevGroups, group, digest);
        }
        return fragment !== undefined && fragment.digest === digest ? fragment : undefined;
    }

    getEntry(entry: KdbxEntry, digest: number): XmlFragment | undefined {
        let fragment = this.currEntries.get(entry);
        if (fragment === undefined) {
            fragment = this.promote(this.currEntries, this.prevEntries, entry, digest);
        }
        return fragment !== undefined && fragment.digest === digest ? fragment : undefined;
    }

    /**
     * 命中 prev 即晋升：片段迁入本轮 curr（字符账目随迁，不重复计入预算）。
     * 不晋升的话，未访问对象会在下一次旋转时整体丢失，导致冷暖交替（每两轮才命中一次）。
     */
    private promote<T extends object>(
        curr: Map<T, XmlFragment>,
        prev: Map<T, XmlFragment> | undefined,
        obj: T,
        digest: number
    ): XmlFragment | undefined {
        if (prev === undefined) {
            return undefined;
        }
        const fragment = prev.get(obj);
        if (fragment === undefined || fragment.digest !== digest) {
            return fragment === undefined ? undefined : fragment;
        }
        prev.delete(obj);
        this.prevChars -= fragment.chars;
        curr.set(obj, fragment);
        this.currChars += fragment.chars;
        return fragment;
    }

    putGroup(group: KdbxGroup, fragment: XmlFragment): void {
        if (this.disabled) {
            return;
        }
        const old = this.currGroups.get(group);
        if (old !== undefined) {
            this.currChars -= old.chars;
        }
        this.currGroups.set(group, fragment);
        this.currChars += fragment.chars;
        if (this.currChars + this.prevChars > MAX_CACHE_CHARS) {
            this.disabled = true;
        }
    }

    putEntry(entry: KdbxEntry, fragment: XmlFragment): void {
        if (this.disabled) {
            return;
        }
        const old = this.currEntries.get(entry);
        if (old !== undefined) {
            this.currChars -= old.chars;
        }
        this.currEntries.set(entry, fragment);
        this.currChars += fragment.chars;
        if (this.currChars + this.prevChars > MAX_CACHE_CHARS) {
            this.disabled = true;
        }
    }
}

// ==================== 摘要（脏判定，正确性基石） ====================

const FNV_OFFSET = 0x811c9dc5;
const FNV_PRIME = 0x01000193;

/**
 * FNV-1a 32 位滚动哈希。逐字段喂入 write() 读取的原始值：
 * - 字符串：长度前缀（3 字节小端）+ 逐字符（ASCII 单步；非 ASCII 以 0x80 标记 +
 *   低/高字节双步，标记字节与 ASCII 路径不冲突，解析无歧义）
 * - 字节数组：长度前缀 + 逐字节
 * - 各 write 辅助语义（setText 的 text||''、setBoolean 三态、setNumber NaN→''、
 *   setXmlDate 秒粒度）在对应方法内镜像
 * 分量间以唯一 marker 字节分隔，杜绝跨字段拼接歧义。
 */
class Fnv {
    private h: number = FNV_OFFSET;

    raw(b: number): void {
        this.h = Math.imul(this.h ^ (b & 0xff), FNV_PRIME);
    }

    /** 镜像 XmlUtils.setText：text || ''（undefined 与 '' 同构，与输出一致） */
    str(s: string | undefined): void {
        const t = s || '';
        const len = t.length;
        this.raw(len);
        this.raw(len >>> 8);
        this.raw(len >>> 16);
        for (let i = 0; i < len; i++) {
            const c = t.charCodeAt(i);
            if (c < 0x80) {
                this.raw(c);
            } else {
                this.raw(0x80);
                this.raw(c);
                this.raw(c >>> 8);
            }
        }
    }

    /** 镜像 XmlUtils.setNumber：typeof number && !isNaN → String(n)，否则 '' */
    num(n: number | undefined): void {
        this.str(typeof n === 'number' && !isNaN(n) ? n.toString() : undefined);
    }

    /** 镜像 XmlUtils.setBoolean 三态：undefined→''、null→'null'、true/false→'True'/'False' */
    bool(b: boolean | null | undefined): void {
        this.str(b === undefined ? '' : b === null ? 'null' : b ? 'True' : 'False');
    }

    /**
     * 镜像 ctx.setXmlDate（saveReady 恒 v4 + 非 export → 二进制日期）：
     * floor(getTime()/1000) 秒粒度 —— 与输出 base64(8B LE) 同粒度，
     * 亚秒差异不触发重建（正确而非侥幸：输出本就无亚秒信息）
     */
    date(d: Date | undefined): void {
        if (d) {
            this.num(Math.floor(d.getTime() / 1000));
        } else {
            this.str(undefined);
        }
    }

    /** 镜像 XmlUtils.setUuid → setBytes：发射文本 = uuid.id（base64），undefined → '' */
    uuid(u: KdbxUuid | undefined): void {
        this.str(u ? u.id : undefined);
    }

    /** protected 元素发射依赖 value/salt/byteLength（base64(value^salt^newSalt)），全量喂入 */
    pv(p: ProtectedValue): void {
        this.bytes(p.value);
        this.bytes(p.salt);
    }

    bytes(a: Uint8Array): void {
        const len = a.length;
        this.raw(len);
        this.raw(len >>> 8);
        this.raw(len >>> 16);
        for (let i = 0; i < len; i++) {
            this.raw(a[i]);
        }
    }

    value(): number {
        return this.h >>> 0;
    }
}

/**
 * 镜像 KdbxTimes.write 读取集合（发射顺序一致，无版本门控）：
 * Creation/LastMod/LastAccess/Expiry（setXmlDate）、Expires（三态）、
 * UsageCount（setNumber）、LocationChanged（setXmlDate）
 */
function digestTimes(d: Fnv, times: KdbxTimes): void {
    d.raw(1);
    d.date(times.creationTime);
    d.raw(2);
    d.date(times.lastModTime);
    d.raw(3);
    d.date(times.lastAccessTime);
    d.raw(4);
    d.date(times.expiryTime);
    d.raw(5);
    d.bool(times.expires);
    d.raw(6);
    d.num(times.usageCount);
    d.raw(7);
    d.date(times.locationChanged);
}

/**
 * 镜像 KdbxCustomData.write 读取集合：仅 truthy value 的条目发射
 * （key + value；lastModified 且 v4.1 时附带）。
 * customData 为 undefined → 无 <CustomData> 元素（不发射 marker 8）；
 * 定义但为空 Map → 发射自闭合 <CustomData/>（marker 8 + count 0）——两者区分。
 */
function digestCustomData(
    d: Fnv,
    customData: KdbxCustomDataMap | undefined,
    v41: boolean
): void {
    if (!customData) {
        return;
    }
    let count = 0;
    for (const item of customData.values()) {
        if (item && item.value) {
            count++;
        }
    }
    d.raw(8);
    d.num(count);
    for (const [key, item] of customData) {
        if (item && item.value) {
            d.raw(9);
            d.str(key);
            d.str(item.value);
            if (item.lastModified && v41) {
                d.raw(10);
                d.date(item.lastModified);
            }
        }
    }
}

/**
 * 镜像 KdbxEntry.write 读取集合（含 writeFields/writeBinaries/writeAutoType/
 * writeCustomData/writeHistory/times.write），逐字段对齐发射条件与顺序：
 * - icon 以 `this.icon || Icons.Key` 语义（0 → Icons.Key）
 * - qualityCheck 仅 typeof boolean 且 v4.1
 * - previousParentGroup 仅 defined 且 v4.1
 * - fields：跳过 null/undefined 值，Map 插入序
 * - binaries：WithHash → 解析池 ref（ref 缺失则整元素跳过）；其余镜像
 *   setProtectedBinary（ProtectedValue / Ref / ArrayBuffer 内联值）
 * - autoType：obfuscation 以 `|| None` 语义；defaultSequence truthy 才发射
 * - history：write 内联（父标签非 History 时），递归摘要（不含嵌套 history）
 */
export function entryDigest(
    entry: KdbxEntry,
    v41: boolean,
    binaries: KdbxBinaries,
    includeHistory: boolean
): number {
    const d = new Fnv();
    d.raw(11);
    d.uuid(entry.uuid);
    d.raw(12);
    d.num(entry.icon || Icons.Key);
    if (entry.customIcon) {
        d.raw(13);
        d.uuid(entry.customIcon);
    }
    d.raw(14);
    d.str(entry.fgColor);
    d.raw(15);
    d.str(entry.bgColor);
    d.raw(16);
    d.str(entry.overrideUrl);
    d.raw(17);
    d.str(entry.tags.join(', '));
    if (typeof entry.qualityCheck === 'boolean' && v41) {
        d.raw(18);
        d.bool(entry.qualityCheck);
    }
    if (entry.previousParentGroup !== undefined && v41) {
        d.raw(19);
        d.uuid(entry.previousParentGroup);
    }
    d.raw(20);
    digestTimes(d, entry.times);
    let fieldCount = 0;
    for (const value of entry.fields.values()) {
        if (value !== undefined && value !== null) {
            fieldCount++;
        }
    }
    d.raw(21);
    d.num(fieldCount);
    for (const [field, value] of entry.fields) {
        if (value !== undefined && value !== null) {
            d.raw(22);
            d.str(field);
            if (value instanceof ProtectedValue) {
                d.raw(23);
                d.pv(value);
            } else {
                d.raw(24);
                d.str(value);
            }
        }
    }
    let binCount = 0;
    for (const data of entry.binaries.values()) {
        if (KdbxBinaries.isKdbxBinaryWithHash(data)) {
            if (binaries.getRefByHash(data.hash)) {
                binCount++;
            }
        } else {
            binCount++;
        }
    }
    d.raw(25);
    d.num(binCount);
    for (const [id, data] of entry.binaries) {
        if (KdbxBinaries.isKdbxBinaryWithHash(data)) {
            const ref = binaries.getRefByHash(data.hash);
            if (!ref) {
                continue;
            }
            d.raw(26);
            d.str(id);
            d.str(ref.ref);
        } else if (data instanceof ProtectedValue) {
            d.raw(27);
            d.str(id);
            d.pv(data);
        } else if (KdbxBinaries.isKdbxBinaryRef(data)) {
            d.raw(28);
            d.str(id);
            d.str((data as KdbxBinaryRef).ref);
        } else {
            // ArrayBuffer 内联值：setBytes → base64（DiskRef 在全量路径会抛错，不可达）
            d.raw(29);
            d.str(id);
            d.bytes(new Uint8Array(data as ArrayBuffer));
        }
    }
    d.raw(30);
    d.bool(entry.autoType.enabled);
    d.raw(31);
    d.num(entry.autoType.obfuscation || AutoTypeObfuscationOptions.None);
    if (entry.autoType.defaultSequence) {
        d.raw(32);
        d.str(entry.autoType.defaultSequence);
    }
    d.raw(33);
    d.num(entry.autoType.items.length);
    for (const item of entry.autoType.items) {
        d.raw(34);
        d.str(item.window);
        d.str(item.keystrokeSequence);
    }
    d.raw(35);
    digestCustomData(d, entry.customData, v41);
    if (includeHistory) {
        d.raw(36);
        d.num(entry.history.length);
        for (const historyEntry of entry.history) {
            d.raw(37);
            d.num(entryDigest(historyEntry, v41, binaries, false));
        }
    }
    return d.value();
}

/**
 * 镜像 KdbxGroup.writeSelf 读取集合（含颜色合并语义）。
 * writeSelf 会将 fgColor/bgColor 合并进 customData（写时变异模型）——此处取
 * 合并后的等价视图（合并幂等，无论模型是否已被变异，视图一致）：
 * - 既有键原位换值（保留 lastModified），新键尾部追加（fg 先于 bg），清除则删除
 * - 合并后为空且非既有 customData → 视为 undefined（不发射 <CustomData>）
 */
export function groupDigest(group: KdbxGroup, v41: boolean): number {
    const d = new Fnv();
    d.raw(40);
    d.uuid(group.uuid);
    d.raw(41);
    d.str(group.name);
    d.raw(42);
    d.str(group.notes);
    d.raw(43);
    d.num(group.icon);
    if (group.tags.length && v41) {
        d.raw(44);
        d.str(group.tags.join(', '));
    }
    if (group.customIcon) {
        d.raw(45);
        d.uuid(group.customIcon);
    }
    if (group.previousParentGroup !== undefined && v41) {
        d.raw(46);
        d.uuid(group.previousParentGroup);
    }
    d.raw(47);
    digestEffectiveCustomData(d, group, v41);
    d.raw(48);
    digestTimes(d, group.times);
    d.raw(49);
    d.bool(group.expanded);
    d.raw(50);
    d.str(group.defaultAutoTypeSeq);
    d.raw(51);
    d.bool(group.enableAutoType);
    d.raw(52);
    d.bool(group.enableSearching);
    d.raw(53);
    d.uuid(group.lastTopVisibleEntry);
    return d.value();
}

/** writeSelf 颜色合并的等价视图摘要（见 groupDigest 注释） */
function digestEffectiveCustomData(d: Fnv, group: KdbxGroup, v41: boolean): void {
    const hasFgColor = group.fgColor !== undefined;
    const hasBgColor = group.bgColor !== undefined;
    const customData = group.customData;
    const hadCustomData = customData !== undefined;
    const hadFgColor = customData?.has('fgColor') ?? false;
    const hadBgColor = customData?.has('bgColor') ?? false;
    if (!(hasFgColor || hasBgColor || hadFgColor || hadBgColor)) {
        digestCustomData(d, customData, v41);
        return;
    }
    const items: Array<{ key: string; value: string | undefined; lastModified?: Date }> = [];
    if (customData) {
        for (const [key, item] of customData) {
            if (key === 'fgColor') {
                if (hasFgColor) {
                    items.push({ key: key, value: group.fgColor, lastModified: item?.lastModified });
                }
            } else if (key === 'bgColor') {
                if (hasBgColor) {
                    items.push({ key: key, value: group.bgColor, lastModified: item?.lastModified });
                }
            } else {
                items.push({ key: key, value: item?.value, lastModified: item?.lastModified });
            }
        }
    }
    if (hasFgColor && !hadFgColor) {
        items.push({ key: 'fgColor', value: group.fgColor });
    }
    if (hasBgColor && !hadBgColor) {
        items.push({ key: 'bgColor', value: group.bgColor });
    }
    if (items.length === 0 && !hadCustomData) {
        return;
    }
    let count = 0;
    for (const item of items) {
        if (item.value) {
            count++;
        }
    }
    d.raw(8);
    d.num(count);
    for (const item of items) {
        if (item.value) {
            d.raw(9);
            d.str(item.key);
            d.str(item.value);
            if (item.lastModified && v41) {
                d.raw(10);
                d.date(item.lastModified);
            }
        }
    }
}

// ==================== 片段化序列化（镜像 serializeVirtualSaveReadyChunked） ====================

/**
 * 虚拟元素子树 → 片段块序列。发射规则与 serializeVirtualSaveReadyChunked
 * 逐规则镜像，差异仅在输出形态：protected 值不内联密文，记录为槽位
 * （byteLength 生成时固定；装配时按文档序 gen.getSalt 重加密）。
 * includeClose=false 供分组开片段（子分组/条目片段装配时插入，'</Group>' 由装配方追加）。
 */
function emitElementInner(
    el: VirtualXmlElement,
    out: FragmentChunk[],
    includeClose: boolean
): void {
    const pv = el.protectedValue;
    if (pv !== undefined && strToBoolean(el.getAttribute(XmlNames.Attr.Protected))) {
        let open = '<' + el.tagName;
        for (let i = 0; i < el.attributes.length; i++) {
            const attr = el.attributes[i];
            open += ' ' + attr.name + '="' + escapeAttr(attr.value) + '"';
        }
        const byteLength = pv.byteLength;
        if (byteLength > 0) {
            out.push(open + '>');
            out.push({ value: pv.value, salt: pv.salt, byteLength: byteLength });
            if (includeClose) {
                out.push('</' + el.tagName + '>');
            }
        } else {
            out.push(open + '/>');
        }
        return;
    }
    let open = '<' + el.tagName;
    for (let i = 0; i < el.attributes.length; i++) {
        const attr = el.attributes[i];
        open += ' ' + attr.name + '="' + escapeAttr(attr.value) + '"';
    }
    if (!el.hasText && el.childNodes.length === 0) {
        out.push(open + '/>');
        return;
    }
    out.push(open + '>');
    if (el.hasText) {
        out.push(escapeText(el.textValue));
    }
    for (let i = 0; i < el.childNodes.length; i++) {
        emitElementInner(el.childNodes[i], out, true);
    }
    if (includeClose) {
        out.push('</' + el.tagName + '>');
    }
}

function countChars(chunks: FragmentChunk[]): number {
    let chars = 0;
    for (let i = 0; i < chunks.length; i++) {
        const chunk = chunks[i];
        if (typeof chunk === 'string') {
            chars += chunk.length;
        } else {
            chars += Math.ceil((chunk.byteLength * 4) / 3) + 4;
        }
    }
    return chars;
}

/** 条目完整片段（'<Entry>…</Entry>'，含内联 history） */
export function buildEntryFragment(
    entry: KdbxEntry,
    ctx: KdbxContext,
    scratch: VirtualXmlDocument,
    digest: number
): XmlFragment {
    // 父标签须非 'History'（entry.write 以此判定是否内联 history）
    const parent = scratch.createElement(XmlNames.Elem.Group);
    entry.write(parent as unknown as Element, ctx);
    const node = parent.childNodes[parent.childNodes.length - 1];
    const chunks: FragmentChunk[] = [];
    emitElementInner(node, chunks, true);
    return { chunks: chunks, digest: digest, chars: countChars(chunks) };
}

/** 分组开片段（'<Group>…自身字段'，不含闭合标签；writeSelf 有颜色合并变异，幂等安全） */
export function buildGroupFragment(
    group: KdbxGroup,
    ctx: KdbxContext,
    scratch: VirtualXmlDocument,
    digest: number
): XmlFragment {
    const parent = scratch.createElement(XmlNames.Elem.Group);
    const node = group.writeSelf(parent as unknown as Node, ctx) as unknown as VirtualXmlElement;
    const chunks: FragmentChunk[] = [];
    emitElementInner(node, chunks, false);
    return { chunks: chunks, digest: digest, chars: countChars(chunks) };
}

/**
 * 装配片段块到输出 parts：字符串段直推；槽位按 gen 密钥流重加密
 * （XOR + base64 + escapeText，与 serializeVirtualSaveReadyChunked 内联逻辑一致）
 */
function appendChunks(
    chunks: FragmentChunk[],
    parts: string[],
    gen: ProtectSaltGenerator
): void {
    for (let i = 0; i < chunks.length; i++) {
        const chunk = chunks[i];
        if (typeof chunk === 'string') {
            parts.push(chunk);
        } else {
            const newSalt = new Uint8Array(gen.getSalt(chunk.byteLength));
            const value = chunk.value;
            const salt = chunk.salt;
            const enc = new Uint8Array(chunk.byteLength);
            for (let j = 0; j < chunk.byteLength; j++) {
                enc[j] = value[j] ^ salt[j] ^ newSalt[j];
            }
            parts.push(escapeText(bytesToBase64(enc)));
        }
    }
}

// ==================== 增量装配主流程 ====================

export interface AssembleStats {
    groupHits: number;
    groupMisses: number;
    entryHits: number;
    entryMisses: number;
    digestMs: number;
    buildMs: number;
    assembleMs: number;
}

export interface AssembleResult {
    xmlText: string;
    stats: AssembleStats;
}

function countGroupItems(group: KdbxGroup): number {
    let count = 1 + group.entries.length;
    for (const sub of group.groups) {
        count += countGroupItems(sub);
    }
    return count;
}

/**
 * save-ready 内层 XML 增量装配（替换全量 build+serialize 段）：
 * 1. meta：每轮全量重建（规模小，且 meta.write 存在 generator 赋值等变异性，不缓存）
 * 2. 按文档序遍历 groups 树（分组先于条目、各自原序——与 buildVirtualXmlChunked
 *    任务队列产出的文档序一致）：摘要校验 → miss 则重建片段 → 装配
 * 3. deletedObjects：每轮全量重建（不缓存）
 * 结构调整（条目移动/增删）免失效：片段粒度=单条目自身内容，装配跟随模型现结构。
 * 每 64 项且距上次 ≥50ms 时间片让出（4ms 定时器，规避 6s 冻结看门狗）。
 */
export async function assembleSaveReadyXmlChunked(
    kdbx: Kdbx,
    ctx: KdbxContext,
    gen: ProtectSaltGenerator,
    cache: SaveFragmentCache,
    yieldFn: () => Promise<void>,
    onProgress?: (done: number, total: number) => void
): Promise<AssembleResult> {
    const assembleStart = Date.now();
    const stats: AssembleStats = {
        groupHits: 0,
        groupMisses: 0,
        entryHits: 0,
        entryMisses: 0,
        digestMs: 0,
        buildMs: 0,
        assembleMs: 0
    };
    const parts: string[] = [XML_PROLOG, '<' + XmlNames.Elem.DocNode + '>'];
    const scratch = new VirtualXmlDocument(XmlNames.Elem.DocNode);
    const v41 = kdbx.versionIsAtLeast(4, 1);
    let total = 2; // meta + deletedObjects
    for (const g of kdbx.groups) {
        total += countGroupItems(g);
    }
    let done = 0;
    let lastYield = Date.now();
    const maybeYield = async (): Promise<void> => {
        done++;
        if ((done & 63) === 0 && Date.now() - lastYield >= 50) {
            lastYield = Date.now();
            if (onProgress) {
                onProgress(done, total);
            }
            await yieldFn();
        }
    };

    // 1. meta（每轮全量重建）
    const metaHolder = scratch.createElement(XmlNames.Elem.DocNode);
    kdbx.meta.write(metaHolder as unknown as Node, ctx);
    for (let i = 0; i < metaHolder.childNodes.length; i++) {
        const chunks: FragmentChunk[] = [];
        emitElementInner(metaHolder.childNodes[i], chunks, true);
        appendChunks(chunks, parts, gen);
    }
    await maybeYield();

    // 2. groups 树按文档序装配
    parts.push('<' + XmlNames.Elem.Root + '>');

    async function assembleEntry(entry: KdbxEntry): Promise<void> {
        let t = Date.now();
        const digest = entryDigest(entry, v41, kdbx.binaries, true);
        stats.digestMs += Date.now() - t;
        let fragment = cache.getEntry(entry, digest);
        if (fragment === undefined) {
            stats.entryMisses++;
            t = Date.now();
            fragment = buildEntryFragment(entry, ctx, scratch, digest);
            stats.buildMs += Date.now() - t;
            cache.putEntry(entry, fragment);
        } else {
            stats.entryHits++;
        }
        appendChunks(fragment.chunks, parts, gen);
        await maybeYield();
    }

    async function assembleGroup(group: KdbxGroup): Promise<void> {
        let t = Date.now();
        const digest = groupDigest(group, v41);
        stats.digestMs += Date.now() - t;
        let fragment = cache.getGroup(group, digest);
        if (fragment === undefined) {
            stats.groupMisses++;
            t = Date.now();
            fragment = buildGroupFragment(group, ctx, scratch, digest);
            stats.buildMs += Date.now() - t;
            cache.putGroup(group, fragment);
        } else {
            stats.groupHits++;
        }
        appendChunks(fragment.chunks, parts, gen);
        for (const sub of group.groups) {
            await assembleGroup(sub);
        }
        for (const entry of group.entries) {
            await assembleEntry(entry);
        }
        parts.push('</' + XmlNames.Elem.Group + '>');
        await maybeYield();
    }

    for (const g of kdbx.groups) {
        await assembleGroup(g);
    }

    // 3. deletedObjects（每轮全量重建）
    parts.push('<' + XmlNames.Elem.DeletedObjects + '>');
    for (const deletedObject of kdbx.deletedObjects) {
        const holder = scratch.createElement(XmlNames.Elem.Root);
        deletedObject.write(holder as unknown as Node, ctx);
        if (holder.childNodes.length > 0) {
            const chunks: FragmentChunk[] = [];
            emitElementInner(holder.childNodes[0], chunks, true);
            appendChunks(chunks, parts, gen);
        }
    }
    parts.push('</' + XmlNames.Elem.DeletedObjects + '>');
    await maybeYield();

    parts.push('</' + XmlNames.Elem.Root + '>');
    parts.push('</' + XmlNames.Elem.DocNode + '>');
    const xmlText = parts.join('');
    stats.assembleMs = Date.now() - assembleStart;
    if (onProgress) {
        onProgress(total, total);
    }
    return { xmlText: xmlText, stats: stats };
}
