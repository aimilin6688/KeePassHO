import util from '@ohos.util';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

const textEncoder = new util.TextEncoder();
const textDecoder = new util.TextDecoder();
const base64 = new util.Base64Helper();

type ArrayBufferOrArray = ArrayBuffer | Uint8Array;

export function arrayBufferEquals(ab1: ArrayBuffer, ab2: ArrayBuffer): boolean {
  if (ab1.byteLength !== ab2.byteLength) {
    return false;
  }
  const arr1 = new Uint8Array(ab1);
  const arr2 = new Uint8Array(ab2);
  for (let i = 0, len = arr1.length; i < len; i++) {
    if (arr1[i] !== arr2[i]) {
      return false;
    }
  }
  return true;
}

export function bytesToString(arr: ArrayBufferOrArray): string {
  let bytes: Uint8Array = arr instanceof ArrayBuffer ? new Uint8Array(arr) : arr;
  return textDecoder.decodeToString(bytes);
}

export function stringToBytes(str: string): Uint8Array {
  if (str === null || str.length === 0) {
    return new Uint8Array(0);
  }
  return textEncoder.encodeInto(str);
}

/**
 * 规范化 base64 输入：兼容上游 atob 的 forgiving-base64 语义（容忍空白字符）；
 * OHOS util decodeSync 为严格模式，含空白/换行时抛"unsupported characters"。
 * 长度非 4 的整数倍时在末尾补齐 =
 */
function normalizeBase64Input(str: string): string {
  let input: string = str;
  if (/\s/.test(input)) {
    input = input.replace(/\s+/g, '');
  }
  if (input.length % 4 !== 0) {
    input += '='.repeat(4 - input.length % 4);
  }
  return input;
}

/**
 * 解码失败诊断：定位首个非法字符的位置、码点与邻域码点序列，
 * 用于区分内容问题（空白/异物字符）与管道损坏（截断/乱码/U+FFFD）
 */
function describeBase64Failure(input: string, cause: Error): Error {
  const match: RegExpExecArray | null = /[^A-Za-z0-9+/=]/.exec(input);
  if (match !== null) {
    const badIndex: number = match.index;
    const from: number = Math.max(0, badIndex - 8);
    const to: number = Math.min(input.length, badIndex + 9);
    const context: string[] = [];
    for (let i: number = from; i < to; i++) {
      context.push('0x' + input.charCodeAt(i).toString(16));
    }
    return new Error(`${cause.message} [len=${input.length}, firstBad@${badIndex}` +
      ` U+${match[0].charCodeAt(0).toString(16)}, ctx=${context.join(' ')}]`);
  }
  return new Error(`${cause.message} [len=${input.length}]`);
}

export function base64ToBytes(str: string): Uint8Array {
  if (str === null || str.length === 0) {
    return new Uint8Array(0);
  }
  const input: string = normalizeBase64Input(str);
  try {
    return base64.decodeSync(input);
  } catch (error) {
    throw describeBase64Failure(input, error as Error);
  }
}

export function stringToBase64(str: string): string {
  if (str === null || str.length === 0) {
    return '';
  }
  return bytesToString(base64.encodeSync(textEncoder.encodeInto(str)));
}

export function base64ToString(str: string): string {
  if (str === null || str.length === 0) {
    return '';
  }
  const input: string = normalizeBase64Input(str);
  try {
    return textDecoder.decodeToString(base64.decodeSync(input));
  } catch (error) {
    throw describeBase64Failure(input, error as Error);
  }
}


export function bytesToBase64(arr: ArrayBufferOrArray): string {
  const intArr = arr instanceof ArrayBuffer ? new Uint8Array(arr) : arr;
  if (intArr.length === 0) {
    return '';
  }
  return bytesToString(base64.encodeSync(intArr));
}

export function hexToBytes(hex: string): Uint8Array {
  const arr = new Uint8Array(Math.ceil(hex.length / 2));
  for (let i = 0; i < arr.length; i++) {
    arr[i] = parseInt(hex.substr(i * 2, 2), 16);
  }
  return arr;
}

export function bytesToHex(arr: ArrayBufferOrArray): string {
  const intArr = arr instanceof ArrayBuffer ? new Uint8Array(arr) : arr;
  let str = '';
  for (let i = 0; i < intArr.length; i++) {
    const byte = intArr[i].toString(16);
    if (byte.length === 1) {
      str += '0';
    }
    str += byte;
  }
  return str;
}

export function bytesToBuffer(arr: ArrayBufferOrArray): ArrayBuffer {
  return arrayToBuffer(arr);
}

export function bufferToBytes(arr: ArrayBufferOrArray): Uint8Array {
  if (arr instanceof Uint8Array) {
    return arr;
  }
  return new Uint8Array(arr);
}

export function arrayToBuffer(arr: ArrayBufferOrArray): ArrayBuffer {
  if (arr instanceof ArrayBuffer) {
    return arr;
  }
  const ab = arr.buffer;
  if (arr.byteOffset === 0 && arr.byteLength === ab.byteLength) {
    return ab;
  }
  return arr.buffer.slice(arr.byteOffset, arr.byteOffset + arr.byteLength);
}

export function stringToBuffer(str: string): ArrayBuffer {
  return stringToBytes(str).buffer;
}

export function zeroBuffer(arr: ArrayBufferOrArray): void {
  const intArr = arr instanceof ArrayBuffer ? new Uint8Array(arr) : arr;
  intArr.fill(0);
}

export function randomData(length: number): Uint8Array {
  try {
    return cryptoFramework.createRandom().generateRandomSync(length).data;
  } catch (error) {
    const arr = new Uint8Array(length);
    for (let i = 0; i < length; i++) {
      arr[i] = Math.floor(Math.random() * 256);
    }
    return arr;
  }
}