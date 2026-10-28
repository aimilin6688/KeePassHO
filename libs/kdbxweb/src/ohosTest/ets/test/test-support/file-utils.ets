/**
 * Utility class for file operations in tests
 */
import { ByteUtils } from '../../../../main/ets/index';
import { abilityDelegatorRegistry } from '@kit.TestKit';

/**
 * Read file content as base64 round-trip ArrayBuffer
 * @param filePath - Path to the file
 * @returns ArrayBuffer - File content
 * @throws Error if file cannot be read
 */
export function readFileToBase64(fileName: string): ArrayBuffer {
  const content = readFileToBuffer(fileName);
  // 转换为base64
  const base64Str: string = ByteUtils.bytesToBase64(content);
  return ByteUtils.arrayToBuffer(ByteUtils.base64ToBytes(base64Str));
}

/**
 * Read file content as String
 * @param filePath - Path to the file
 * @returns String - File content
 * @throws Error if file cannot be read
 */
export function readFileToString(fileName: string): String {
  return ByteUtils.bytesToString(readFileToBuffer(fileName));
}

/**
 * Read kdbxweb_test 模块 rawfile 内容为 ArrayBuffer。
 * 注意：ApplicationContext 直读 rawfile 会解析到 entry HAP（不含本模块测试资源），
 * 必须显式 createModuleContext('kdbxweb_test')；同时禁止在模块加载期调用
 * （静态初始化时机过早，未捕获异常会直接杀死测试进程，表现为 App died）。
 * @param filePath - Path to the file
 * @returns ArrayBuffer - File content
 * @throws Error if file cannot be read
 */
export function readFileToBuffer(fileName: string): ArrayBuffer {
  const appContext = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
  let moduleContext = appContext;
  try {
    moduleContext = appContext.createModuleContext('kdbxweb_test');
  } catch {
    moduleContext = appContext;
  }
  // 获取测试资源管理器并读取文件内容
  const testResourceManager = moduleContext.resourceManager;
  const rawFile = testResourceManager.getRawFileContentSync(fileName);
  return rawFile.buffer.slice(0);
}
