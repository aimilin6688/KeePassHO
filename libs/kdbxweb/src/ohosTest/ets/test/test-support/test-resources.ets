import { readFileToBuffer } from './file-utils';

/**
 * 测试资源统一入口（kdbxweb_test 模块 rawfile）。
 * 静态字段全部改为懒加载 getter：原实现模块加载期即读 rawfile，
 * 上下文解析到 entry HAP 且时机过早，未捕获异常直接导致 TestAbility
 * 模块加载崩溃（表现为 App died）。getter 首次访问（测试执行期）才读取并缓存，
 * 单个资源缺失只失败对应用例，不再拖垮整个测试进程。
 */
export class TestResources {
  private static cache: Map<string, ArrayBuffer> = new Map();

  private static load(name: string): ArrayBuffer {
    let buffer: ArrayBuffer | undefined = TestResources.cache.get(name);
    if (buffer === undefined) {
      buffer = readFileToBuffer(name);
      TestResources.cache.set(name, buffer);
    }
    return buffer;
  }

  public static readFile(name: string): ArrayBuffer {
    return TestResources.load(name);
  }

  public static get demoKdbx(): ArrayBuffer {
    return TestResources.load('demo.kdbx');
  }

  public static get demoKey(): ArrayBuffer {
    return TestResources.load('demo.key');
  }

  public static get demoXml(): ArrayBuffer {
    return TestResources.load('demo.xml');
  }

  public static get cyrillicKdbx(): ArrayBuffer {
    return TestResources.load('cyrillic.kdbx');
  }

  public static get binKeyKdbx(): ArrayBuffer {
    return TestResources.load('binkey.kdbx');
  }

  public static get binKeyKey(): ArrayBuffer {
    return TestResources.load('binkey.key');
  }

  public static get emptyPass(): ArrayBuffer {
    return TestResources.load('EmptyPass.kdbx');
  }

  public static get emptyPassWithKeyFile(): ArrayBuffer {
    return TestResources.load('EmptyPassWithKeyFile.kdbx');
  }

  public static get emptyPassWithKeyFileKey(): ArrayBuffer {
    return TestResources.load('EmptyPassWithKeyFile.key');
  }

  public static get noPassWithKeyFile(): ArrayBuffer {
    return TestResources.load('NoPassWithKeyFile.kdbx');
  }

  public static get noPassWithKeyFileKey(): ArrayBuffer {
    return TestResources.load('NoPassWithKeyFile.key');
  }

  public static get key32(): ArrayBuffer {
    return TestResources.load('Key32.kdbx');
  }

  public static get key32KeyFile(): ArrayBuffer {
    return TestResources.load('Key32.key');
  }

  public static get key64(): ArrayBuffer {
    return TestResources.load('Key64.kdbx');
  }

  public static get key64KeyFile(): ArrayBuffer {
    return TestResources.load('Key64.key');
  }

  public static get keyWithBom(): ArrayBuffer {
    return TestResources.load('KeyWithBom.kdbx');
  }

  public static get keyWithBomKeyFile(): ArrayBuffer {
    return TestResources.load('KeyWithBom.key');
  }

  public static get keyV2(): ArrayBuffer {
    return TestResources.load('KeyV2.kdbx');
  }

  public static get keyV2KeyFile(): ArrayBuffer {
    return TestResources.load('KeyV2.keyx');
  }

  public static get argon2(): ArrayBuffer {
    return TestResources.load('Argon2.kdbx');
  }

  public static get argon2id(): ArrayBuffer {
    return TestResources.load('Argon2id.kdbx');
  }

  public static get argon2ChaCha(): ArrayBuffer {
    return TestResources.load('Argon2ChaCha.kdbx');
  }

  public static get aesChaCha(): ArrayBuffer {
    return TestResources.load('AesChaCha.kdbx');
  }

  public static get aesKdfKdbx4(): ArrayBuffer {
    return TestResources.load('AesKdfKdbx4.kdbx');
  }

  public static get yubikey3(): ArrayBuffer {
    return TestResources.load('YubiKey3.kdbx');
  }

  public static get yubikey4(): ArrayBuffer {
    return TestResources.load('YubiKey4.kdbx');
  }

  public static get emptyUuidXml(): ArrayBuffer {
    return TestResources.load('empty-uuid.xml');
  }

  public static get kdbx41(): ArrayBuffer {
    return TestResources.load('KDBX4.1.kdbx');
  }

  public static get keepassXc(): ArrayBuffer {
    return TestResources.load('keepassXc.kdbx');
  }
}
