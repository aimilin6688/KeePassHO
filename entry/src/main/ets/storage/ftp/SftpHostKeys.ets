import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { ConnectOptions, SshClient } from 'sftp-ohos';
import { CommonUtils } from '../../common/utils/CommonUtils';
import { HashUtils } from '../../common/utils/HashUtils';
import { ResourceManager } from '../../common/utils/ResourceManager';

const FINGERPRINT_PATTERN: RegExp = /^SHA256:[A-Za-z0-9+/]{43}$/;

enum HostKeyRecordState {
  MISSING = 0,
  VALID = 1,
  INVALID = 2
}

interface HostKeyRecord {
  state: HostKeyRecordState;
  key: string;
}

export class SftpHostKeys {
  /**
   * 归一化主机地址：去除首尾空白与 IPv6 方括号。
   */
  public static normalizeHost(host: string): string {
    let normalized = host.trim();
    if (normalized.length > 1 && normalized.startsWith('[') && normalized.endsWith(']')) {
      normalized = normalized.substring(1, normalized.length - 1);
    }
    return normalized;
  }

  /**
   * 按 host:port 计算本地主机指纹记录文件路径（文件名使用 SHA-256，避免路径注入）。
   */
  public static recordPath(host: string, port: number): string {
    const normalized = SftpHostKeys.normalizeHost(host).toLowerCase();
    if (normalized.length === 0 || normalized.length > 255 || !Number.isInteger(port) ||
      port < 1 || port > 65535) {
      throw new Error('Invalid SFTP endpoint');
    }
    const dir = CommonUtils.getAppFilesDir();
    if (!dir) {
      return '';
    }
    const bytes = new util.TextEncoder().encodeInto('[' + normalized + ']:' + port);
    return dir + '/sftp-host-' + HashUtils.sha256Hex(bytes.buffer as ArrayBuffer);
  }

  private static readRecord(path: string): HostKeyRecord {
    if (!path) {
      return { state: HostKeyRecordState.MISSING, key: '' };
    }
    try {
      if (!fs.accessSync(path)) {
        return { state: HostKeyRecordState.MISSING, key: '' };
      }
    } catch (_) {
      return { state: HostKeyRecordState.INVALID, key: '' };
    }
    try {
      const key = fs.readTextSync(path);
      if (!FINGERPRINT_PATTERN.test(key)) {
        return { state: HostKeyRecordState.INVALID, key: '' };
      }
      return { state: HostKeyRecordState.VALID, key: key };
    } catch (_) {
      return { state: HostKeyRecordState.INVALID, key: '' };
    }
  }

  private static sameRecord(a: HostKeyRecord, b: HostKeyRecord): boolean {
    return a.state === b.state && a.key === b.key;
  }

  public static isCurrent(host: string, port: number, pin: string): boolean {
    if (pin.length === 0) {
      return false;
    }
    try {
      const record = SftpHostKeys.readRecord(SftpHostKeys.recordPath(host, port));
      return record.state === HostKeyRecordState.VALID && record.key === pin;
    } catch (_) {
      return false;
    }
  }

  private static save(path: string, fingerprint: string): void {
    if (!path) {
      throw new Error('[sftp:11] Cannot save SFTP host key');
    }
    const tmp = path + '.tmp';
    try {
      const file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        if (fs.writeSync(file.fd, fingerprint) !== fingerprint.length) {
          throw new Error('Failed to save SFTP host key');
        }
        fs.fsyncSync(file.fd);
      } finally {
        fs.closeSync(file);
      }
      fs.renameSync(tmp, path);
    } catch (error) {
      try {
        if (fs.accessSync(tmp)) {
          fs.unlinkSync(tmp);
        }
      } catch (_) {
        // 临时文件不会被当作受信指纹读取。
      }
      throw new Error('[sftp:11] Cannot save SFTP host key');
    }
  }

  private static async confirm(options: ConnectOptions, saved: string, seen: string,
    recordInvalid: boolean): Promise<void> {
    const endpoint = '[' + options.host + ']:' + options.port;
    let prompt: Resource;
    if (recordInvalid) {
      prompt = $r('app.string.sftp_invalid_record');
    } else if (saved) {
      prompt = $r('app.string.sftp_rotate_warning');
    } else {
      prompt = $r('app.string.sftp_first_use');
    }
    const previous = saved ? ResourceManager.getString($r('app.string.sftp_previous')) + '\n' + saved + '\n\n' : '';
    const decision = await CommonUtils.showDialog({
      title: $r('app.string.sftp_review'),
      message: endpoint + '\n\n' + ResourceManager.getString(prompt) + '\n\n' + previous +
        ResourceManager.getString($r('app.string.sftp_presented')) + '\n' + seen,
      buttons: [
        { text: $r('app.string.cancel_button_text'), color: $r('app.color.text_secondary') },
        { text: $r('app.string.sftp_confirm_key'), color: $r('app.color.button_bg_blue') }
      ]
    });
    if (decision.index !== 1) {
      throw new Error('[sftp:11] ' + ResourceManager.getString($r('app.string.auth_canceled')));
    }
  }

  public static async connect(client: SshClient, options: ConnectOptions, review: boolean = false): Promise<string> {
    const host = SftpHostKeys.normalizeHost(options.host);
    const normalizedOptions: ConnectOptions = {
      host: host,
      port: options.port,
      timeoutSec: options.timeoutSec,
      keepaliveSec: options.keepaliveSec
    };
    const path = SftpHostKeys.recordPath(host, options.port);
    if (!path) {
      throw new Error('[sftp:11] Verify the server key in SFTP settings first');
    }
    const initial = SftpHostKeys.readRecord(path);
    const saved = initial.state === HostKeyRecordState.VALID ? initial.key : '';
    let pin = saved;
    if (initial.state !== HostKeyRecordState.VALID || review) {
      if (!CommonUtils.hasContext()) {
        throw new Error('[sftp:11] Verify the server key in SFTP settings first');
      }
      const seen = await client.probeHostKey(normalizedOptions);
      if (!FINGERPRINT_PATTERN.test(seen)) {
        throw new Error('Invalid SFTP host key');
      }
      if (seen !== saved) {
        await SftpHostKeys.confirm(normalizedOptions, saved, seen,
          initial.state === HostKeyRecordState.INVALID);
        pin = seen;
      }
    }

    // 弹窗期间服务器可能换钥，正式握手必须再次验证。
    try {
      await client.connectPinned(normalizedOptions, pin);
    } catch (error) {
      if (error instanceof Error && error.message.includes('[sftp:11]')) {
        const warning = ResourceManager.getString($r('app.string.sftp_key_changed'));
        throw new Error('[sftp:11] ' + (warning || 'SFTP host key changed. Connection blocked.'));
      }
      throw error as Error;
    }
    if (!SftpHostKeys.sameRecord(SftpHostKeys.readRecord(path), initial)) {
      throw new Error('[sftp:11] SFTP host key updated during connection');
    }
    if (pin !== saved || initial.state === HostKeyRecordState.INVALID) {
      SftpHostKeys.save(path, pin);
    }
    return pin;
  }

  public static async review(host: string, port: number): Promise<string> {
    const client = new SshClient();
    try {
      return await SftpHostKeys.connect(client, { host: host, port: port }, true);
    } finally {
      client.dispose();
    }
  }
}
