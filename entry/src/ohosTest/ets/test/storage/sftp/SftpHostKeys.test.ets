import { afterEach, beforeAll, describe, expect, it } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { SshClient } from 'sftp-ohos';
import { SftpHostKeys } from '../../../../../main/ets/storage/ftp/SftpHostKeys';
import { CommonUtils } from '../../../../../main/ets/common/utils/CommonUtils';

const VALID_KEY: string = 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const OTHER_KEY: string = 'SHA256:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
const createdPaths: string[] = [];

function trackPath(host: string, port: number): string {
  const path = SftpHostKeys.recordPath(host, port);
  if (path.length > 0 && createdPaths.indexOf(path) < 0) {
    createdPaths.push(path);
  }
  return path;
}

function writeRecord(host: string, port: number, content: string): string {
  const path = trackPath(host, port);
  const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, content);
  } finally {
    fs.closeSync(file);
  }
  return path;
}

function expectRecordPathRejects(host: string, port: number): void {
  let threw = false;
  try {
    SftpHostKeys.recordPath(host, port);
  } catch (_) {
    threw = true;
  }
  expect(threw).assertTrue();
}

function cleanupRecords(): void {
  while (createdPaths.length > 0) {
    const path = createdPaths.pop();
    if (path !== undefined) {
      try {
        if (fs.accessSync(path)) {
          fs.unlinkSync(path);
        }
      } catch (_) {
        // ignore cleanup failure
      }
      try {
        if (fs.accessSync(path + '.tmp')) {
          fs.unlinkSync(path + '.tmp');
        }
      } catch (_) {
        // ignore cleanup failure
      }
    }
  }
}

export default function SftpHostKeysTest() {
  describe('SftpHostKeysTest', () => {
    let appContext: common.Context;

    beforeAll(() => {
      appContext = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
      CommonUtils.init(appContext as common.UIAbilityContext);
      CommonUtils.setWorkerPaths(appContext.filesDir, appContext.cacheDir);
    });

    afterEach(() => {
      CommonUtils.init(appContext as common.UIAbilityContext);
      cleanupRecords();
    });

    it('recordPath normalizes host case, whitespace and IPv6 brackets', 0, () => {
      const base = SftpHostKeys.recordPath('Example.COM', 2222);
      expect(base.length > 0).assertTrue();
      expect(SftpHostKeys.recordPath('  example.com  ', 2222)).assertEqual(base);
      expect(SftpHostKeys.recordPath('[::1]', 22)).assertEqual(SftpHostKeys.recordPath('::1', 22));
      expect(SftpHostKeys.recordPath('[FE80::1]', 22)).assertEqual(SftpHostKeys.recordPath('fe80::1', 22));
      expect(SftpHostKeys.recordPath('example.com', 2223) === base).assertFalse();
    });

    it('recordPath accepts IDN and bracketed IPv6 hosts', 0, () => {
      expect(SftpHostKeys.recordPath('münchen.example', 22).length > 0).assertTrue();
      expect(SftpHostKeys.recordPath('[2001:db8::1]', 22).length > 0).assertTrue();
    });

    it('normalizeHost trims and strips only matching brackets', 0, () => {
      expect(SftpHostKeys.normalizeHost('  example.com  ')).assertEqual('example.com');
      expect(SftpHostKeys.normalizeHost('[::1]')).assertEqual('::1');
      expect(SftpHostKeys.normalizeHost('[::1')).assertEqual('[::1');
      expect(SftpHostKeys.normalizeHost('::1]')).assertEqual('::1]');
      expect(SftpHostKeys.normalizeHost('[]')).assertEqual('');
    });

    it('recordPath rejects empty host and invalid ports', 0, () => {
      expectRecordPathRejects('', 22);
      expectRecordPathRejects('   ', 22);
      expectRecordPathRejects('[]', 22);
      expectRecordPathRejects('a'.repeat(256), 22);
      expectRecordPathRejects('example.com', 0);
      expectRecordPathRejects('example.com', 65536);
      expectRecordPathRejects('example.com', 22.5);
    });

    it('isCurrent returns false when record is missing', 0, () => {
      expect(SftpHostKeys.isCurrent('missing.example', 22, VALID_KEY)).assertFalse();
    });

    it('isCurrent returns true only for matching valid record', 0, () => {
      writeRecord('match.example', 22, VALID_KEY);
      expect(SftpHostKeys.isCurrent('match.example', 22, VALID_KEY)).assertTrue();
      expect(SftpHostKeys.isCurrent(' MATCH.EXAMPLE ', 22, VALID_KEY)).assertTrue();
      expect(SftpHostKeys.isCurrent('match.example', 22, OTHER_KEY)).assertFalse();
      expect(SftpHostKeys.isCurrent('match.example', 22, '')).assertFalse();
      expect(SftpHostKeys.isCurrent('match.example', 2222, VALID_KEY)).assertFalse();
    });

    it('isCurrent returns false for invalid fingerprint records', 0, () => {
      const corruptContents: string[] = [
        'garbage',
        'SHA256:',
        'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        VALID_KEY + '\n',
        'MD5:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
      ];
      for (let i = 0; i < corruptContents.length; i++) {
        const host = 'corrupt' + i + '.example';
        writeRecord(host, 22, corruptContents[i]);
        expect(SftpHostKeys.isCurrent(host, 22, VALID_KEY)).assertFalse();
      }
    });

    it('connect fails closed without UI context for missing or corrupt record', 0, async () => {
      const filesDir = appContext.filesDir;
      const cacheDir = appContext.cacheDir;
      writeRecord('worker-corrupt.example', 22, 'not-a-fingerprint');
      CommonUtils.clearContextForTest();
      CommonUtils.setWorkerPaths(filesDir, cacheDir);
      try {
        const missingClient = new SshClient();
        let missingMessage = '';
        try {
          await SftpHostKeys.connect(missingClient, { host: 'worker-missing.example', port: 22 });
        } catch (e) {
          if (e instanceof Error) {
            missingMessage = e.message;
          }
        } finally {
          missingClient.dispose();
        }
        expect(missingMessage.includes('[sftp:11]')).assertTrue();
        expect(missingMessage.includes('Verify the server key')).assertTrue();

        const corruptClient = new SshClient();
        let corruptMessage = '';
        try {
          await SftpHostKeys.connect(corruptClient, { host: 'worker-corrupt.example', port: 22 });
        } catch (e) {
          if (e instanceof Error) {
            corruptMessage = e.message;
          }
        } finally {
          corruptClient.dispose();
        }
        expect(corruptMessage.includes('[sftp:11]')).assertTrue();
        expect(corruptMessage.includes('Verify the server key')).assertTrue();
        expect(corruptMessage.includes('Cannot read saved')).assertFalse();
      } finally {
        CommonUtils.init(appContext as common.UIAbilityContext);
      }
    });

    it('review rejects invalid endpoint before connecting', 0, async () => {
      let threw = false;
      try {
        await SftpHostKeys.review('   ', 22);
      } catch (_) {
        threw = true;
      }
      expect(threw).assertTrue();

      let portThrew = false;
      try {
        await SftpHostKeys.review('example.com', 0);
      } catch (_) {
        portThrew = true;
      }
      expect(portThrew).assertTrue();
    });
  });
}
