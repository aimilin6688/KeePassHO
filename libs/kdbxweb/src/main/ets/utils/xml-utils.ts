import { ungzip } from '@ohos/flate2';
import { KdbxError } from '../errors/kdbx-error';
import { ErrorCodes } from '../defs/consts';
import * as XmlNames from '../defs/xml-names';
import { arrayToBuffer, base64ToBytes, bytesToBase64 } from './byte-utils';
import { Int64 } from './int64';
import { KdbxUuid } from '../format/kdbx-uuid';
import { ProtectedValue } from '../crypto/protected-value';
import { ProtectSaltGenerator } from '../crypto/protect-salt-generator';
import { KdbxBinaries, KdbxBinaryDiskRef, KdbxBinaryOrRef } from '../format/kdbx-binaries';
import { Document, DOMParser, DOMParserOptions, Element, Node, XMLSerializer } from '@xmldom/xmldom';
import { fileIo as fs } from '@kit.CoreFileKit';
import { stringToBytes } from './byte-utils';


const DateRegex = /\.\d\d\d/;
const EpochSeconds = 62135596800;
const TagsSplitRegex = /\s*[;,:]\s*/;

function createDOMParser() {
  const parserArg: DOMParserOptions = {
    onError: (level, msg, context) => {
      throw new KdbxError(ErrorCodes.FileCorrupt, `bad xml level:${level}, msg${msg}`);
    }
  };
  return new DOMParser(parserArg);
}

function createXMLSerializer() {
  return new XMLSerializer();
}

export function parse(xml: string): Document {
  const parser = createDOMParser();

  let doc;
  // eslint-disable-next-line no-control-regex
  xml = xml.replace(/[\x00-\x09\x0B-\x0C\x0E-\x1F]/g, '');
  try {
    doc = parser.parseFromString(xml, 'application/xml');
  } catch (e) {
    const errMsg = e instanceof Error ? e.message : String(e);
    throw new KdbxError(ErrorCodes.FileCorrupt, `bad xml: ${errMsg}`);
  }
  if (!doc.documentElement) {
    throw new KdbxError(ErrorCodes.FileCorrupt, 'bad xml');
  }
  const parserError = doc.getElementsByTagName('parsererror')[0];
  if (parserError) {
    throw new KdbxError(ErrorCodes.FileCorrupt, `bad xml: ${parserError.textContent}`);
  }
  return doc;
}

export function serialize(doc: Document, prettyPrint = false): string {
  if (prettyPrint) {
    prettyPrintXmlNode(doc, 0);
  }
  let xml = createXMLSerializer().serializeToString(doc);
  if (prettyPrint && xml.startsWith('<?')) {
    xml = xml.replace(/^(<\?.*?\?>)</, '$1\n<');
  }
  return xml;
}

function prettyPrintXmlNode(node: Node, indentationLevel: number): void {
  const numChildNodes = node.childNodes.length;

  if (numChildNodes === 0) {
    return;
  }

  const formatStr = '\n' + '    '.repeat(indentationLevel);
  const prevFormatStr = indentationLevel > 0 ? '\n' + '    '.repeat(indentationLevel - 1) : '';
  const doc = node.ownerDocument || <Document> node;

  const childNodes = [];
  let childNode;

  for (let i = 0; i < numChildNodes; i++) {
    childNode = node.childNodes[i];
    if (
      childNode.nodeType !== doc.TEXT_NODE &&
        childNode.nodeType !== doc.PROCESSING_INSTRUCTION_NODE
    ) {
      childNodes.push(childNode);
    }
  }

  for (let j = 0; j < childNodes.length; j++) {
    childNode = childNodes[j];

    const isFirstDocumentNode = indentationLevel === 0 && j === 0;
    if (!isFirstDocumentNode) {
      const textNodeBefore = doc.createTextNode(formatStr);
      node.insertBefore(textNodeBefore, childNode);
    }

    if (!childNode.nextSibling && indentationLevel > 0) {
      const textNodeAfter = doc.createTextNode(prevFormatStr);
      node.appendChild(textNodeAfter);
    }

    prettyPrintXmlNode(childNode, indentationLevel + 1);
  }
}

export function create(rootNode: string): Document {
  return parse('<?xml version="1.0" encoding="utf-8" standalone="yes"?><' + rootNode + '/>');
}

export function getChildNode(node: Node | null, tagName: string): Node | null;

export function getChildNode(node: Node | null, tagName: string, errorMsgIfAbsent: string): Node;

export function getChildNode(
  node: Node | null,
  tagName: string,
  errorMsgIfAbsent?: string
): Node | null {
  if (node && node.childNodes) {
    for (let i = 0, cn = node.childNodes, len = cn.length; i < len; i++) {
      if ((<Element> cn[i]).tagName === tagName) {
        return cn[i];
      }
    }
  }
  if (errorMsgIfAbsent) {
    throw new KdbxError(ErrorCodes.FileCorrupt, errorMsgIfAbsent);
  } else {
    return null;
  }
}

export function addChildNode(node: Node, tagName: string): Element {
  return node.appendChild((node.ownerDocument || <Document> node).createElement(tagName)) as Element;
}

export function getText(node: Node | null): string | undefined {
  if (!node?.childNodes) {
    return undefined;
  }
  return (node as any).protectedValue ? (node as any).protectedValue.getText() : (node.textContent ?? undefined);
}

export function setText(node: Node, text: string | undefined): void {
  node.textContent = text || '';
}

export function getTags(node: Node): string[] {
  const text = getText(node);
  if (!text) {
    return [];
  }
  return text
    .split(TagsSplitRegex)
    .map((t) => t.trim())
    .filter((s) => s);
}

export function setTags(node: Node, tags: string[]): void {
  setText(node, tags.join(', '));
}

export function getBytes(node: Node): ArrayBuffer | undefined {
  const text = getText(node);
  return text ? arrayToBuffer(base64ToBytes(text)) : undefined;
}

export function setBytes(node: Node, bytes: ArrayBuffer | Uint8Array | string | undefined): void {
  if (typeof bytes === 'string' && bytes !== '') {
    bytes = base64ToBytes(bytes);
  }
  if (bytes instanceof Uint8Array && bytes.length == 0) {
    setText(node, undefined);
    return;
  }
  setText(node, bytes ? bytesToBase64(arrayToBuffer(bytes)) : undefined);
}

export function getDate(node: Node): Date | undefined {
  const text = getText(node);
  if (!text) {
    return undefined;
  }
  if (text.indexOf(':') > 0) {
    return new Date(text);
  }
  const bytes = new DataView(arrayToBuffer(base64ToBytes(text)));
  const secondsFrom00 = new Int64(bytes.getUint32(0, true), bytes.getUint32(4, true)).value;
  const diff = (secondsFrom00 - EpochSeconds) * 1000;
  return new Date(diff);
}

export function setDate(node: Node, date: Date | undefined, binary = false): void {
  if (date) {
    if (binary) {
      const secondsFrom00 = Math.floor(date.getTime() / 1000) + EpochSeconds;
      const bytes = new DataView(new ArrayBuffer(8));
      const val64 = Int64.from(secondsFrom00);
      bytes.setUint32(0, val64.lo, true);
      bytes.setUint32(4, val64.hi, true);
      setText(node, bytesToBase64(bytes.buffer));
    } else {
      setText(node, date.toISOString().replace(DateRegex, ''));
    }
  } else {
    setText(node, '');
  }
}

export function getNumber(node: Node): number | undefined {
  const text = getText(node);
  return text ? +text : undefined;
}

export function setNumber(node: Node, number: number | undefined): void {
  setText(node, typeof number === 'number' && !isNaN(number) ? number.toString() : undefined);
}

export function getBoolean(node: Node): boolean | null | undefined {
  const text = getText(node);
  return text ? strToBoolean(text) : undefined;
}

export function setBoolean(node: Node, boolean: boolean | null | undefined): void {
  setText(
    node,
    boolean === undefined ? '' : boolean === null ? 'null' : boolean ? 'True' : 'False'
  );
}

export function strToBoolean(str: string | null | undefined): boolean | null | undefined {
  switch (str?.toLowerCase()) {
    case 'true':
      return true;
    case 'false':
      return false;
    case 'null':
      return null;
  }
  return undefined;
}

export function getUuid(node: Node): KdbxUuid | undefined {
  const bytes = getBytes(node);
  return bytes ? new KdbxUuid(bytes) : undefined;
}

export function setUuid(
  node: Node,
  uuid: KdbxUuid | ArrayBuffer | Uint8Array | string | undefined
): void {
  const uuidBytes = uuid instanceof KdbxUuid ? uuid.toBytes() : uuid;
  setBytes(node, uuidBytes);
}

export function getProtectedText(node: Node): ProtectedValue | string | undefined {
  return ((node as any).protectedValue || node.textContent) ?? undefined;
}

export function setProtectedText(node: Node, text: ProtectedValue | string): void {
  if (text instanceof ProtectedValue) {
    (node as any).protectedValue = text;
    (<Element> node).setAttribute(XmlNames.Attr.Protected, 'True');
  } else {
    setText(node, text);
  }
}

export function getProtectedBinary(node: Node): KdbxBinaryOrRef | undefined {
  try {
    if ((node as any).protectedValue) {
      return (node as any).protectedValue;
    }
    const text = node.textContent;
    const ref = (<Element> node).getAttribute(XmlNames.Attr.Ref);
    if (ref) {
      return { ref };
    }
    if (!text) {
      return undefined;
    }
    const compressed = strToBoolean((<Element> node).getAttribute(XmlNames.Attr.Compressed));
    let bytes = base64ToBytes(text);
    if (compressed) {
      bytes = ungzip(bytes);
    }
    return arrayToBuffer(bytes);
  } catch (error) {
    console.warn('skip undecodable entry binary: ' + (error as Error).message);
    return;
  }
}

export function setProtectedBinary(node: Node, binary: KdbxBinaryOrRef): void {
  if (binary instanceof ProtectedValue) {
    (node as any).protectedValue = binary;
    (<Element> node).setAttribute(XmlNames.Attr.Protected, 'True');
  } else if (KdbxBinaries.isKdbxBinaryRef(binary)) {
    (<Element> node).setAttribute(XmlNames.Attr.Ref, binary.ref);
  } else if (binary instanceof KdbxBinaryDiskRef) {
    // 磁盘引用必须先物化（save/saveXml 已保证），到达此处说明上游遗漏
    throw new KdbxError(ErrorCodes.InvalidState, 'disk binary ref must be materialized before xml write');
  } else {
    setBytes(node, binary);
  }
}

export function traverse(node: Node, callback: (node: Element) => void): void {
  callback(<Element> node);
  for (let i = 0, cn = node.childNodes, len = cn.length; i < len; i++) {
    const childNode = <Element> cn[i];
    if (childNode.tagName) {
      traverse(childNode, callback);
    }
  }
}

export function setProtectedValues(node: Node, protectSaltGenerator: ProtectSaltGenerator): void {
  traverse(node, (node) => {
    if (strToBoolean(node.getAttribute(XmlNames.Attr.Protected))) {
      try {
        const value = arrayToBuffer(base64ToBytes(node.textContent || ''));
        if (value.byteLength) {
          const salt = protectSaltGenerator.getSalt(value.byteLength);
          (node as any).protectedValue = new ProtectedValue(value, salt);
        }
      } catch (e) {
        throw new KdbxError(
          ErrorCodes.FileCorrupt,
          `bad protected value at line ${node.lineNumber}: ${e}`
        );
      }
    }
  });
}

export function updateProtectedValuesSalt(
  node: Node,
  protectSaltGenerator: ProtectSaltGenerator
): void {
  traverse(node, (node) => {
    if (strToBoolean(node.getAttribute(XmlNames.Attr.Protected)) && (node as any).protectedValue) {
      const newSalt = protectSaltGenerator.getSalt((node as any).protectedValue.byteLength);
      (node as any).protectedValue.setSalt(newSalt);
      node.textContent = (node as any).protectedValue.toString();
    }
  });
}

export function unprotectValues(node: Node): void {
  traverse(node, (node) => {
    if (strToBoolean(node.getAttribute(XmlNames.Attr.Protected)) && (node as any).protectedValue) {
      node.removeAttribute(XmlNames.Attr.Protected);
      node.setAttribute(XmlNames.Attr.ProtectedInMemPlainXml, 'True');
      if(node.nodeName === XmlNames.Elem.Binary) {
        node.textContent = (node as any).protectedValue.toBase64();
      }else{
        node.textContent = (node as any).protectedValue.getText();
      }
    }
  });
}

export function protectUnprotectedValues(node: Node): void {
  traverse(node, (node) => {
    if (
      strToBoolean(node.getAttribute(XmlNames.Attr.ProtectedInMemPlainXml)) &&
      (node as any).protectedValue
    ) {
      node.removeAttribute(XmlNames.Attr.ProtectedInMemPlainXml);
      node.setAttribute(XmlNames.Attr.Protected, 'True');
      node.textContent = (node as any).protectedValue.toString();
    }
  });
}

export function protectPlainValues(node: Node): void {
  traverse(node, (node) => {
    if (strToBoolean(node.getAttribute(XmlNames.Attr.ProtectedInMemPlainXml))) {
      if(node.nodeName === XmlNames.Elem.Binary) {
        (node as any).protectedValue = ProtectedValue.fromBase64(node.textContent || '');
      }else{
        (node as any).protectedValue = ProtectedValue.fromString(node.textContent || '');
      }
      node.textContent = (node as any).protectedValue.toString();
      node.removeAttribute(XmlNames.Attr.ProtectedInMemPlainXml);
      node.setAttribute(XmlNames.Attr.Protected, 'True');
    }
  });
}

/**
 * XML 文本转义（元素文本：< → &lt; > → &gt; & → &amp;）
 */
export function escapeText(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

/**
 * XML 属性值转义（< → &lt; > → &gt; & → &amp; " → &quot; ' → &apos;）
 */
export function escapeAttr(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&apos;');
}

/**
 * 共享 DOM 遍历序列化：递归遍历节点树，通过同步 append 回调输出 XML 文本。
 * serializeToStringFast（内存）与 serializeToFile（文件，自维护异步 flush）共用此逻辑。
 */
function appendNodeSerialized(node: Node, append: (s: string) => void): void {
  const nodeType = node.nodeType;
  // Document node: 序列化子节点
  if (nodeType === 9 /* DOCUMENT_NODE */) {
    for (let i = 0; i < node.childNodes.length; i++) {
      appendNodeSerialized(node.childNodes[i], append);
    }
    return;
  }
  // Element node
  if (nodeType === 1 /* ELEMENT_NODE */) {
    const el = node as Element;
    append('<' + el.tagName);
    const attrs = el.attributes;
    for (let i = 0; i < attrs.length; i++) {
      const attr = attrs[i];
      append(' ' + attr.name + '="' + escapeAttr(attr.value) + '"');
    }
    const hasChildren = el.childNodes.length > 0;
    if (!hasChildren) {
      append('/>');
      return;
    }
    append('>');
    for (let i = 0; i < el.childNodes.length; i++) {
      appendNodeSerialized(el.childNodes[i], append);
    }
    append('</' + el.tagName + '>');
    return;
  }
  // Text node
  if (nodeType === 3 /* TEXT_NODE */) {
    append(escapeText(node.textContent || ''));
    return;
  }
  // Comment / other: 跳过（KDBX XML 不含注释）
}

/**
 * DOM→字符串序列化器（内存版，绕开 xmldom XMLSerializer 的纯 JS 递归开销）。
 * 用 string[] 分块累积 + join，O(n) 拼接；产出与 serialize(doc) 语义等价。
 * 调用方须先 updateProtectedValuesSalt（ProtectedValue textContent 已设为 base64）。
 */
export function serializeToStringFast(doc: Document): string {
  const chunks: string[] = ['<?xml version="1.0" encoding="utf-8" standalone="yes"?>'];
  const append = (s: string): void => { chunks.push(s); };
  appendNodeSerialized(doc, append);
  return chunks.join('');
}

/**
 * DOM→字符串分块序列化器（KPSN 快照主线程路径）。
 * 融合 unprotectValues 语义：Protected 节点直接输出 ProtectedInMemPlainXml
 * 明文（属性位次序与 unprotectValues+serializeToStringFast 逐字节一致），
 * 只读不改 DOM，省去独立反保护/重保护两遍遍历（快照文档序列化后即弃）。
 * 迭代显式栈消除递归，时间片周期宏任务让出，避免大库主线程 6s 阻塞冻结。
 */
export function serializeUnprotectedToStringChunked(
  doc: Document,
  yieldFn: () => Promise<void>
): Promise<string> {
  const chunks: string[] = ['<?xml version="1.0" encoding="utf-8" standalone="yes"?>'];
  // 栈元素：Node=待访问节点；string=直推输出（闭合标签哨兵）
  const stack: Array<Node | string> = [doc];
  let processed = 0;
  let lastYield = Date.now();

  const step = (): Promise<string> => {
    while (stack.length > 0) {
      const item = stack.pop() as Node | string;
      if (typeof item === 'string') {
        chunks.push(item);
        continue;
      }
      const node: Node = item;
      const nodeType = node.nodeType;
      if (nodeType === 1 /* ELEMENT_NODE */) {
        const el = node as Element;
        const pv = (el as any).protectedValue as ProtectedValue | undefined;
        if (pv !== undefined && strToBoolean(el.getAttribute(XmlNames.Attr.Protected))) {
          chunks.push('<' + el.tagName);
          const attrs = el.attributes;
          for (let i = 0; i < attrs.length; i++) {
            const attr = attrs[i];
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
          const attrs = el.attributes;
          for (let i = 0; i < attrs.length; i++) {
            const attr = attrs[i];
            chunks.push(' ' + attr.name + '="' + escapeAttr(attr.value) + '"');
          }
          if (el.childNodes.length === 0) {
            chunks.push('/>');
          } else {
            chunks.push('>');
            stack.push('</' + el.tagName + '>');
            for (let i = el.childNodes.length - 1; i >= 0; i--) {
              stack.push(el.childNodes[i]);
            }
          }
        }
      } else if (nodeType === 9 /* DOCUMENT_NODE */) {
        for (let i = node.childNodes.length - 1; i >= 0; i--) {
          stack.push(node.childNodes[i]);
        }
      } else if (nodeType === 3 /* TEXT_NODE */) {
        chunks.push(escapeText(node.textContent || ''));
      }
      // Comment / other: 跳过（KDBX XML 不含注释）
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
 * DOM→文件分块序列化器（S6-f：消除 XML 字符串峰值 ③b/③c）
 * 8MB 缓冲 flush，递归遍历 DOM 写 UTF-8 字节到 fd；
 * 产出与 serialize(doc) 语义等价（Kdbx.load 可解析），非字节相同。
 * 调用方须先 updateProtectedValuesSalt（ProtectedValue textContent 已设为 base64）。
 * @param doc DOM 文档
 * @param fd 目标文件描述符
 * @param yieldBetweenFlushes 每次 flush 后强制宏任务让出（setTimeout(≥1ms)，供主线程
 *        协作式渲染；Worker 侧保持 false 免付无谓延迟。当前调用点均在保存 Worker，
 *        供二期 X0 直传（主线程产 XML）启用）
 */
export function serializeToFile(doc: Document, fd: number, yieldBetweenFlushes = false): Promise<void> {
  const FLUSH_THRESHOLD = 8 * 1024 * 1024;
  let pending: string = '';

  const yieldToEventLoop = (): Promise<void> => {
    if (!yieldBetweenFlushes) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, 4);
    });
};

const flush = (): Promise<void> => {
    if (pending.length === 0) {
      return Promise.resolve();
    }
    const bytes = arrayToBuffer(stringToBytes(pending));
    pending = '';
    return fs.write(fd, bytes).then(() => yieldToEventLoop());
  };

  const write = (s: string): Promise<void> => {
    pending += s;
    if (pending.length >= FLUSH_THRESHOLD) {
      return flush();
    }
    return Promise.resolve();
  };

  const serializeNode = (node: Node): Promise<void> => {
    const nodeType = node.nodeType;
    // Document node: 序列化子节点
    if (nodeType === 9 /* DOCUMENT_NODE */) {
      let chain: Promise<void> = Promise.resolve();
      for (let i = 0; i < node.childNodes.length; i++) {
        const child = node.childNodes[i];
        chain = chain.then(() => serializeNode(child));
      }
      return chain;
    }
    // Element node
    if (nodeType === 1 /* ELEMENT_NODE */) {
      const el = node as Element;
      let chain: Promise<void> = write('<' + el.tagName);
      // 属性
      const attrs = el.attributes;
      for (let i = 0; i < attrs.length; i++) {
        const attr = attrs[i];
        chain = chain.then(() =>
          write(' ' + attr.name + '="' + escapeAttr(attr.value) + '"'));
      }
      const hasChildren = el.childNodes.length > 0;
      if (!hasChildren) {
        return chain.then(() => write('/>'));
      }
      chain = chain.then(() => write('>'));
      // 子节点
      for (let i = 0; i < el.childNodes.length; i++) {
        const child = el.childNodes[i];
        chain = chain.then(() => serializeNode(child));
      }
      return chain.then(() => write('</' + el.tagName + '>'));
    }
    // Text node
    if (nodeType === 3 /* TEXT_NODE */) {
      return write(escapeText(node.textContent || ''));
    }
    // Comment / other: 跳过（KDBX XML 不含注释）
    return Promise.resolve();
  };

  // XML 声明（与 create() 一致）
  let chain: Promise<void> = write('<?xml version="1.0" encoding="utf-8" standalone="yes"?>');
  chain = chain.then(() => serializeNode(doc));
  return chain.then(() => flush());
}
