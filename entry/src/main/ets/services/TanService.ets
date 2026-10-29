import { KdbxEntry } from 'kdbxweb';
import { KdbxUtils } from '../common/utils/KdbxUtils';
import { SettingsService } from './SettingsService';
import KdbxSaveService from './kdbx/KdbxSaveService';
import { ToastSaveDatabaseCallback } from '../workers/callback/ToastSaveDatabaseCallback';
import { EventBus } from './EventBus';

/**
 * TAN 服务（P2-4 M3）：统一"复制 TAN 密码后按设置将条目置为过期"的触发入口，
 * 避免列表（DatabaseView）与详情字段（EntryViewFieldItem）各维护一份逻辑导致行为漂移。
 * 对齐 KeePass MainForm.OnEntryCopyPassword：过期动作先于/伴随复制发生，
 * 变更则保存数据库并广播 DATABASE_UPDATE 通知各处刷新（DatabaseView 已订阅该事件）。
 */
export class TanService {
  /**
   * 复制 TAN 密码后按设置将条目置为过期：
   * 非 TAN 条目或"TAN 使用后过期"开关关闭时不变更、不触发保存；
   * 发生变更则保存库并在成功后广播 DATABASE_UPDATE（失败由 ToastSaveDatabaseCallback 提示，
   * 内存态保持过期，下次保存成功时落盘）。
   * @param entry 被复制密码的条目
   */
  public static expireTanEntryAfterCopy(entry: KdbxEntry | undefined): void {
    if (!entry || !KdbxUtils.isTanEntry(entry)) {
      return;
    }
    const expiresOnUse = SettingsService.getSync(SettingsService.KEY_SECURITY_TAN_EXPIRES_ON_USE,
      SettingsService.KEY_SECURITY_TAN_EXPIRES_ON_USE_DEFAULT);
    if (!KdbxUtils.expireTanEntryOnUse(entry, expiresOnUse)) {
      return;
    }
    KdbxSaveService.saveDatabaseFromUi(ToastSaveDatabaseCallback.wrap({
      onSuccess: () => {
        EventBus.emit<void>(EventBus.DATABASE_UPDATE);
      }
    }));
  }
}
