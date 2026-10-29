import { ProtectedValue } from '../crypto/protected-value';
import { ProtectSaltGenerator } from '../crypto/protect-salt-generator';
import * as XmlNames from '../defs/xml-names';
import { escapeAttr, escapeText, strToBoolean } from './xml-utils';
import { bytesToBase64 } from './byte-utils';

export const XML_PROLOG = '<?xml version="1.0" encoding="utf-8" standalone="yes"?>';

export interface VirtualXmlAttribute {
    name: string;
    value: string;
}

/**
 * 虚拟 XML 元素：KDBX 写路径专用轻量树节点（绕开 xmldom DOM 开销）。
 * 语义与 xmldom 实测行为对齐（@xmldom/xmldom node 实测验证）：
 * - textContent 赋值清空全部子节点；'' → 无子节点（序列化为自闭合），
 *   非空 → 单文本子（hasText 标记承载，避免独立文本节点对象）
 * - setAttribute 已存在则原位替换（保序），新属性追加尾部
 * - getAttribute 缺失返回 null（与 xmldom 一致，strToBoolean(null) → undefined）
 * 写入方（KdbxMeta/Group/Entry/Times/CustomData/DeletedObject write*）均为
 * 纯构建路径：只 appendChild/setAttribute/setText，不回读子树，
 * 因此无需实现兄弟/遍历等完整 DOM API。
 */
export class VirtualXmlElement {
    tagName: string;
    attributes: VirtualXmlAttribute[];
    childNodes: VirtualXmlElement[];
    protectedValue: ProtectedValue | undefined;
    hasText: boolean;
    textValue: string;
    ownerDocument: VirtualXmlDocument | null;
    parentNode: VirtualXmlElement | null;
    nodeType: number;

    constructor(tagName: string, ownerDocument: VirtualXmlDocument | null) {
        this.tagName = tagName;
        this.attributes = [];
        this.childNodes = [];
        this.protectedValue = undefined;
        this.hasText = false;
        this.textValue = '';
        this.ownerDocument = ownerDocument;
        this.parentNode = null;
        this.nodeType = 1; // ELEMENT_NODE
    }

    get nodeName(): string {
        return this.tagName;
    }

    appendChild(child: VirtualXmlElement): VirtualXmlElement {
        child.parentNode = this;
        this.childNodes.push(child);
        return child;
    }

    setAttribute(name: string, value: string): void {
        for (let i = 0; i < this.attributes.length; i++) {
            if (this.attributes[i].name === name) {
                this.attributes[i].value = value;
                return;
            }
        }
        this.attributes.push({ name: name, value: value });
    }

    getAttribute(name: string): string | null {
        for (let i = 0; i < this.attributes.length; i++) {
            if (this.attributes[i].name === name) {
                return this.attributes[i].value;
            }
        }
        return null;
    }

    removeAttribute(name: string): void {
        for (let i = 0; i < this.attributes.length; i++) {
            if (this.attributes[i].name === name) {
                this.attributes.splice(i, 1);
                return;
            }
        }
    }

    get textContent(): string {
        // 写路径只设叶子文本（hasText ⇒ childNodes 为空），元素子树拼接文本
        // 仅作读取兜底；与 xmldom 语义等价（写入方可达状态集内）
        let text = this.hasText ? this.textValue : '';
        for (let i = 0; i < this.childNodes.length; i++) {
            text += this.childNodes[i].textContent;
        }
        return text;
    }

    set textContent(text: string) {
        this.hasText = text !== '';
        this.textValue = text;
        this.childNodes = [];
    }
}

/** 虚拟 XML 文档：单根元素树容器 */
export class VirtualXmlDocument {
    documentElement: VirtualXmlElement;
    nodeType: number;

    constructor(rootTagName: string) {
        this.documentElement = new VirtualXmlElement(rootTagName, this);
        this.nodeType = 9; // DOCUMENT_NODE
    }

    createElement(tagName: string): VirtualXmlElement {
        return new VirtualXmlElement(tagName, this);
    }
}

/**
 * 虚拟树 → KPSN v1/v2 快照 XML（明文快照语义，主线程产 v2 快照路径）。
 * 与 XmlUtils.serializeUnprotectedToStringChunked（DOM 版）逐字节对齐：
 * - Protected 属性跳过，尾部追加 ProtectInMemory="True"
 * - Binary → pv.toBase64()；其余 → pv.getText()
 * - 空文本 → 自闭合
 * 迭代显式栈 + 每 256 节点且距上次 ≥50ms 时时间片让出（字符串哨兵不计数）。
 */
export function serializeVirtualSnapshotChunked(
    doc: VirtualXmlDocument,
    yieldFn: () => Promise<void>
): Promise<string> {
    const chunks: string[] = [XML_PROLOG];
    // 栈元素：元素=待访问；string=直推输出（闭合标签哨兵）
    const stack: Array<VirtualXmlElement | string> = [doc.documentElement];
    let processed = 0;
    let lastYield = Date.now();

    const step = (): Promise<string> => {
        while (stack.length > 0) {
            const item = stack.pop() as VirtualXmlElement | string;
            if (typeof item === 'string') {
                chunks.push(item);
                continue;
            }
            const el = item;
            const pv = el.protectedValue;
            if (pv !== undefined && strToBoolean(el.getAttribute(XmlNames.Attr.Protected))) {
                chunks.push('<' + el.tagName);
                for (let i = 0; i < el.attributes.length; i++) {
                    const attr = el.attributes[i];
                    if (attr.name !== XmlNames.Attr.Protected) {
                        chunks.push(' ' + attr.name + '="' + escapeAttr(attr.value) + '"');
                    }
                }
                chunks.push(' ' + XmlNames.Attr.ProtectedInMemPlainXml + '="True"');
                const text = el.nodeName === XmlNames.Elem.Binary ? pv.toBase64() : pv.getText();
                if (text) {
                    chunks.push('>' + escapeText(text) + '</' + el.tagName + '>');
                } else {
                    chunks.push('/>');
                }
            } else {
                chunks.push('<' + el.tagName);
                for (let i = 0; i < el.attributes.length; i++) {
                    const attr = el.attributes[i];
                    chunks.push(' ' + attr.name + '="' + escapeAttr(attr.value) + '"');
                }
                if (!el.hasText && el.childNodes.length === 0) {
                    chunks.push('/>');
                } else {
                    chunks.push('>');
                    if (el.hasText) {
                        chunks.push(escapeText(el.textValue));
                    }
                    stack.push('</' + el.tagName + '>');
                    for (let i = el.childNodes.length - 1; i >= 0; i--) {
                        stack.push(el.childNodes[i]);
                    }
                }
            }
            processed++;
            if ((processed & 255) === 0 && Date.now() - lastYield >= 50) {
                lastYield = Date.now();
                return yieldFn().then(() => step());
            }
        }
        return Promise.resolve(chunks.join(''));
    };
    return step();
}

/**
 * 虚拟树 → save-ready 内层 XML（v3 save-ready 容器 XML 区，主线程产容器路径）。
 * 与 DOM 路径 updateProtectedValuesSalt+serializeToFile 逐字节对齐（非变异发射）：
 * - 全部属性原样输出（含 Protected="True"）
 * - Protected 值文本 = base64(value^salt^newSalt) = base64(plain^newSalt)
 *   （内层流密文；getSalt 按文档序推进密钥流，调用序与 updateProtectedValuesSalt
 *   遍历序完全一致 ⇒ 密钥流位置逐值相等）
 * - byteLength 0：DOM 路径 getSalt(0) 为 no-op（流位置不变），此处直接自闭合
 * ProtectedValue 本体不变异（value/salt 保持内存态，DOM 路径的 setSalt 变异
 * 作用于即弃树——此处等效而非复刻变异）
 */
export function serializeVirtualSaveReadyChunked(
    doc: VirtualXmlDocument,
    gen: ProtectSaltGenerator,
    yieldFn: () => Promise<void>
): Promise<string> {
    const chunks: string[] = [XML_PROLOG];
    const stack: Array<VirtualXmlElement | string> = [doc.documentElement];
    let processed = 0;
    let lastYield = Date.now();

    const step = (): Promise<string> => {
        while (stack.length > 0) {
            const item = stack.pop() as VirtualXmlElement | string;
            if (typeof item === 'string') {
                chunks.push(item);
                continue;
            }
            const el = item;
            const pv = el.protectedValue;
            if (pv !== undefined && strToBoolean(el.getAttribute(XmlNames.Attr.Protected))) {
                chunks.push('<' + el.tagName);
                for (let i = 0; i < el.attributes.length; i++) {
                    const attr = el.attributes[i];
                    chunks.push(' ' + attr.name + '="' + escapeAttr(attr.value) + '"');
                }
                const byteLength = pv.byteLength;
                if (byteLength > 0) {
                    const newSalt = new Uint8Array(gen.getSalt(byteLength));
                    const value = pv.value;
                    const salt = pv.salt;
                    const enc = new Uint8Array(byteLength);
                    for (let i = 0; i < byteLength; i++) {
                        enc[i] = value[i] ^ salt[i] ^ newSalt[i];
                    }
                    const text = bytesToBase64(enc);
                    chunks.push('>' + escapeText(text) + '</' + el.tagName + '>');
                } else {
                    chunks.push('/>');
                }
            } else {
                chunks.push('<' + el.tagName);
                for (let i = 0; i < el.attributes.length; i++) {
                    const attr = el.attributes[i];
                    chunks.push(' ' + attr.name + '="' + escapeAttr(attr.value) + '"');
                }
                if (!el.hasText && el.childNodes.length === 0) {
                    chunks.push('/>');
                } else {
                    chunks.push('>');
                    if (el.hasText) {
                        chunks.push(escapeText(el.textValue));
                    }
                    stack.push('</' + el.tagName + '>');
                    for (let i = el.childNodes.length - 1; i >= 0; i--) {
                        stack.push(el.childNodes[i]);
                    }
                }
            }
            processed++;
            if ((processed & 255) === 0 && Date.now() - lastYield >= 50) {
                lastYield = Date.now();
                return yieldFn().then(() => step());
            }
        }
        return Promise.resolve(chunks.join(''));
    };
    return step();
}
