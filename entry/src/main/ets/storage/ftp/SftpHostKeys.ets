import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { ConnectOptions, SshClient } from 'sftp-ohos';
import { CommonUtils } from '../../common/utils/CommonUtils';
import { HashUtils } from '../../common/utils/HashUtils';
import { ResourceManager } from '../../common/utils/ResourceManager';

export class SftpHostKeys {
  private static path(options: ConnectOptions): string {
    const host = options.host;
    if (!/^[a-zA-Z0-9._:%-]+$/.test(host) || !Number.isInteger(options.port) ||
      options.port < 1 || options.port > 65535) {
      throw new Error('Invalid SFTP endpoint');
    }
    const dir = CommonUtils.getAppFilesDir();
    if (!dir) {
      return '';
    }
    const name = host.includes(':') ? host : host.toLowerCase();
    const bytes = new util.TextEncoder().encodeInto('[' + name + ']:' + options.port);
    return dir + '/sftp-host-' + HashUtils.sha256Hex(bytes.buffer as ArrayBuffer);
  }

  private static read(path: string): string {
    try {
      if (!path || !fs.accessSync(path)) {
        return '';
      }
      const key = fs.readTextSync(path);
      if (!/^SHA256:[A-Za-z0-9+/]{43}$/.test(key)) {
        throw new Error('Invalid saved SFTP host key');
      }
      return key;
    } catch (error) {
      throw new Error('[sftp:11] Cannot read saved SFTP host key');
    }
  }

  public static isCurrent(host: string, port: number, pin: string): boolean {
    try {
      return pin.length > 0 && SftpHostKeys.read(SftpHostKeys.path({ host: host, port: port })) === pin;
    } catch (_) {
      return false;
    }
  }

  private static save(path: string, fingerprint: string): void {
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

  private static async confirm(options: ConnectOptions, saved: string, seen: string): Promise<void> {
    const endpoint = '[' + options.host + ']:' + options.port;
    const prompt = saved ? $r('app.string.sftp_rotate_warning') : $r('app.string.sftp_first_use');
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
    const path = SftpHostKeys.path(options);
    const saved = SftpHostKeys.read(path);
    let pin = saved;
    if (!saved || review) {
      const seen = await client.probeHostKey(options);
      if (!/^SHA256:[A-Za-z0-9+/]{43}$/.test(seen)) {
        throw new Error('Invalid SFTP host key');
      }
      if (!path || !CommonUtils.hasContext()) {
        throw new Error('[sftp:11] Verify the server key in SFTP settings first');
      }
      if (seen !== saved) {
        await SftpHostKeys.confirm(options, saved, seen);
        pin = seen;
      }
    }

    // 弹窗期间服务器可能换钥，正式握手必须再次验证。
    try {
      await client.connectPinned(options, pin);
    } catch (error) {
      if (error instanceof Error && error.message.includes('[sftp:11]')) {
        const warning = ResourceManager.getString($r('app.string.sftp_key_changed'));
        throw new Error('[sftp:11] ' + (warning || 'SFTP host key changed. Connection blocked.'));
      }
      throw error as Error;
    }
    if (SftpHostKeys.read(path) !== saved) {
      throw new Error('[sftp:11] SFTP host key updated during connection');
    }
    if (pin !== saved) {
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
