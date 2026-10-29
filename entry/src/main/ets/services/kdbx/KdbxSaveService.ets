import { ErrorEvent, MessageEvents, worker } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { promptAction, ShowDialogSuccessResponse } from '@kit.ArkUI';
import { ByteUtils, CryptoEngine, Kdbx, KdbxCustomIcon, KdbxUuid } from 'kdbxweb';
import { Constants } from '../../common/constants/Constants';
import { CacheConstants } from '../../storage';
import { CommonUtils, KdbxUtils, ResourceManager, StringUtils } from '../../common/utils';
import { FileService } from '../../services/FileService';
import { LoadingDialog } from '../../components/loading/LoadingDialogUtils';
import { PromptActionUtils } from '../../components/loading/PromptActionUtils';
import { NfcSaveChallengeBuilder, NfcSaveChallengeOptions } from '../../components/yubikey/NfcSaveChallengeDialog';
import { YubiKeySlot } from '../otpkey/YubiKeyNfcService';
import { SaveDatabaseCallback } from '../../workers/callback/SaveDatabaseCallback';
import { ToastSaveDatabaseCallback } from '../../workers/callback/ToastSaveDatabaseCallback';
import { DatabaseSave } from '../../workers/DatabaseSave';
import { ConflictStrategy, SaveChallengePair, SaveDatabaseMessage } from '../../workers/DatabaseSaveWorkerParam';
import { DatabaseWorkerFactory } from '../../workers/DatabaseWorkerFactory';
import { LoadDatabase } from '../../workers/DatabaseLoadWorkerParam';
import KdbxLoadService from './KdbxLoadService';
import { LoadDispatchCache } from './LoadDispatchCache';
import { DbFileParam, RecentFile } from '../TypeDefined';
import { AuthType } from '../TypeDefined';
import { DatabaseRegistry } from './DatabaseRegistry';
import { RecentFilesService } from '../RecentFilesService';
import { ConflictMessage, LoadMessage, MessageType, ProgressMessage, SuccessMessage, WorkerMessage } from '../../workers/WorkerParam';
import { EventBus } from '../EventBus';

const DOMAIN = 0x0000;
const TAG = 'KdbxSaveService';

/**
 * 待执行保存请求槽位元素：目标库会话参数 + 保存回调 + 冲突处理策略
 */
class PendingSave {
  dbFileParam: DbFileParam;
  callback?: SaveDatabaseCallback;
  conflictStrategy: string;
  saveChallenge?: SaveChallengePair;

  constructor(dbFileParam: DbFileParam, callback: SaveDatabaseCallback | undefined,
    conflictStrategy: string, saveChallenge?: SaveChallengePair) {
    this.dbFileParam = dbFileParam;
    this.callback = callback;
    this.conflictStrategy = conflictStrategy;
    this.saveChallenge = saveChallenge;
  }
}

/**
 * 保存数据库服务类
 * 保存冲突时弹框让用户选择处理策略：合并（保留双方修改）/ 覆盖（丢弃远端修改）/ 重载（丢弃本地修改）
 */
export default class KdbxSaveService {
  private static databaseWorker: worker.ThreadWorker | null = null;
  /**
   * 保存进行中标志：true 时拒绝新请求立即执行，新请求进入 pendingSaves 排队
   */
  private static saving: boolean = false;
  /**
   * 待执行保存队列（按库 iocKey 分槽，FIFO 取出）：
   * 保存进行中到达的新请求按目标库登记——同一库的新请求整体替换旧槽位（静默合并，
   * 中间状态无需落盘——锁内取最新模型构造请求，最终状态等价）；
   * 不同库的请求各自排队（M3 多库：单一 Worker 仍串行执行）
   */
  private static pendingSaves: Map<string, PendingSave> = new Map<string, PendingSave>();
  /**
   * 待挑战保存请求（按库 iocKey 分槽，FIFO 消费；同一库新请求整体替换旧槽位——
   * 与 pendingSaves 同语义，旧回调不通知，最终状态由槽位取出时最新模型保证）
   */
  private static pendingChallenges: Map<string, PendingSave> = new Map<string, PendingSave>();
  /**
   * 保存挑战弹层是否打开（含关闭中）：防止重复开层；关闭完成后再消费下一槽位
   */
  private static challengeDialogOpen: boolean = false;
  /**
   * 保存挑战弹层 dialogId（PromptActionUtils 登记 / 关闭用）
   */
  private static readonly SAVE_CHALLENGE_DIALOG_ID: string = 'nfc_save_challenge';
  /**
   * B（argon2 预计算）会话表：fileKey → 下轮 saveReady 注入的 KDF seed（hex）。
   * 与 Worker 侧 transformedKeyCache 配对：seed 随请求下发预取派生密钥，
   * 下轮保存注入同一 seed 命中，跳过 argon2 关键路径
   */
  private static nextKdfSeeds: Map<string, string> = new Map<string, string>();

  /**
   * 保存数据库（当前库便捷入口）
   * 保存进行中时同一库的新请求仅保留最新一条（静默整体替换待执行槽位），中间请求直接丢弃、不通知旧回调；
   * 最终状态由槽位取出时取最新模型落盘保证
   * @param callback 回调
   * @param conflictStrategy 冲突处理策略，默认 AUTO（检测到冲突时弹框询问用户）
   */
  public static saveDatabase(callback?: SaveDatabaseCallback, conflictStrategy?: string): void {
    KdbxSaveService.saveDatabaseFor(FileService.getDbFileParam(), callback, conflictStrategy);
  }

  /**
   * 保存指定库：整个保存链路（排队 / 执行 / 回调 / 冲突处理 / 重载）持有并穿透
   * 入参 dbFileParam 引用（多库安全：回调时当前库可能已切换，不得重读当前库指针）
   * @param dbFileParam 目标库会话参数（调用时捕获，链路内不再重读）
   * @param callback 回调
   * @param conflictStrategy 冲突处理策略，默认 AUTO（检测到冲突时弹框询问用户）
   * @param saveChallenge XC 两阶段保存挑战对（可选）：携带时 XC 库放行两阶段保存，
   *        不携带时 XC 库保存被阻断（防 seed 漂移导致文件损坏）
   */
  private static saveDatabaseFor(dbFileParam: DbFileParam, callback?: SaveDatabaseCallback,
    conflictStrategy?: string, saveChallenge?: SaveChallengePair): void {
    const strategy: string = conflictStrategy ?? ConflictStrategy.AUTO;
    // 重载策略由服务层拦截：放弃本地修改，直接从远端重新加载数据库
    // （挑战对随本地修改一并放弃：远端 seed 未变，重载以原会话应答）
    if (strategy === ConflictStrategy.RELOAD) {
      KdbxSaveService.reloadFromRemote(dbFileParam, callback);
      return;
    }
    if (!dbFileParam.database) {
      hilog.error(DOMAIN, TAG, 'Database is null');
      if (callback && callback.onError) {
        callback.onError(ResourceManager.getString($r('app.string.invalid_database')));
      }
      return;
    }

    // 挑战-应答（XC）库两阶段保存：kdbxweb 保存时重新生成 KDF seed，解锁时的 YubiKey 应答
    // 仅对当前 seed 有效，直接保存将产生无法再次解锁的文件（数据损坏）。
    // 携带预挑战对（saveChallenge）时直接两阶段保存（保存内注入预挑战 salt + 新固定应答；
    // 冲突续走复用同一对）；无对时主线程预生成 KDF salt → 弹 NFC 贴卡层挑战 → 得对后保存
    // （RELOAD 远端重载不受影响：seed 未变、应答仍有效）
    if (dbFileParam.authType && AuthType.useChallengeResponseXc(dbFileParam.authType)
      && saveChallenge === undefined) {
      KdbxSaveService.challengeThenSave(dbFileParam, strategy, callback);
      return;
    }

    // 纵深防御：同时移除密码（切换仅密钥文件 newPassword=''）与密钥文件（notUseKeyFile）
    // 将产生无凭证数据库（对齐 KeePass2Android SetPasswordDialog error_nopass 硬拒）；
    // 拦截即清理待应用字段，恢复 F1 不变量（阻断的保存不残留改密意图）
    if (dbFileParam.newPassword === '' && dbFileParam.notUseKeyFile) {
      hilog.warn(DOMAIN, TAG, 'Save blocked: removing both password and key file');
      FileService.clearPendingCredentialChangesOf(dbFileParam);
      if (callback && callback.onError) {
        callback.onError(ResourceManager.getString($r('app.string.change_password_credential_required')));
      }
      return;
    }

    // 保存进行中：按目标库登记待执行槽位——同一库新请求整体替换旧槽位（回调与策略），
    // 旧请求直接丢弃，不通知旧回调；不同库各自排队。最终状态由后继保存取最新模型落盘保证
    if (KdbxSaveService.saving) {
      KdbxSaveService.pendingSaves.set(DatabaseRegistry.iocKeyOf(dbFileParam),
        new PendingSave(dbFileParam, callback, strategy, saveChallenge));
      hilog.info(DOMAIN, TAG, 'Save in progress, coalesced pending save (replaced)');
      return;
    }

    // 空闲：立即执行保存
    KdbxSaveService.executeSave(dbFileParam, callback, strategy, saveChallenge);
  }

  /**
   * 执行一次保存（从空闲态调用，或从 pendingSaves 队列取出后调用）
   * 保存终态后检查 pendingSaves 队列，有则继续执行下一轮
   * @param saveChallenge XC 两阶段保存挑战对（可选，队列槽位透传）
   */
  private static executeSave(dbFileParam: DbFileParam, callback: SaveDatabaseCallback | undefined,
    conflictStrategy: string, saveChallenge?: SaveChallengePair): void {
    KdbxSaveService.saving = true;
    if (!dbFileParam.database) {
      hilog.error(DOMAIN, TAG, 'Database is null in executeSave');
      if (callback && callback.onError) {
        callback.onError(ResourceManager.getString($r('app.string.invalid_database')));
      }
      KdbxSaveService.onSaveDone();
      return;
    }
    const saveDatabaseReq = new SaveDatabaseMessage(dbFileParam.database, dbFileParam, conflictStrategy,
      saveChallenge);
    // 一次性释放守卫：release 有多条触发路径（callbackWarp 终态 / 异常 catch 兜底 / Worker
    // onexit 等），重复触发会把进行中保存的 saving 提前置 false，导致下一请求并发保存，
    // 必须保证每轮保存仅推进一次 onSaveDone
    let released = false;
    const release = (): void => {
      if (released) {
        return;
      }
      released = true;
      KdbxSaveService.onSaveDone();
    };
    const callbackWarp = KdbxSaveService.callbackWarp(dbFileParam, callback, release, saveChallenge);
    if (Constants.ASYNC_SAVE_DATABASE) {
      KdbxSaveService.saveDatabaseAsync(dbFileParam, saveDatabaseReq, callbackWarp, release, saveChallenge);
    } else {
      new DatabaseSave(callbackWarp).handleSaveDatabase(saveDatabaseReq)
        .catch((error: Error) => {
          hilog.error(DOMAIN, TAG, 'Save database rejected: %{public}s', error?.message);
          callbackWarp.onError?.(error?.message ?? 'save failed');
        });
    }
  }

  /**
   * 保存终态处理：检查 pendingSaves 队列（插入序 FIFO），有则继续执行下一轮保存；无则回到空闲态
   */
  private static onSaveDone(): void {
    let nextKey: string | null = null;
    for (const key of KdbxSaveService.pendingSaves.keys()) {
      nextKey = key;
      break;
    }
    if (nextKey !== null) {
      const pending: PendingSave | undefined = KdbxSaveService.pendingSaves.get(nextKey);
      KdbxSaveService.pendingSaves.delete(nextKey);
      if (pending !== undefined) {
        hilog.info(DOMAIN, TAG, 'Pending save found, executing next round');
        KdbxSaveService.executeSave(pending.dbFileParam, pending.callback, pending.conflictStrategy,
          pending.saveChallenge);
        return;
      }
    }
    KdbxSaveService.saving = false;
  }

  /**
   * XC 两阶段保存·阶段一：登记待挑战槽位并弹 NFC 贴卡层挑战。
   * 弹层已开（同库重复保存 / 异库并发保存）时不重复开层，槽位在弹层终态后按序消费；
   * 弹层打开失败（无 UI 上下文等）兜底报错并清理待应用改密字段（F1 不变量），不裸保存
   */
  private static challengeThenSave(dbFileParam: DbFileParam, strategy: string,
    callback?: SaveDatabaseCallback): void {
    KdbxSaveService.pendingChallenges.set(DatabaseRegistry.iocKeyOf(dbFileParam),
      new PendingSave(dbFileParam, callback, strategy));
    KdbxSaveService.openSaveChallenge();
  }

  /**
   * 取出最早登记的待挑战槽位（FIFO）并弹 NFC 贴卡层：
   * 主线程预生成 KDF salt（与 kdbxweb generateSalts 同源同强度：CryptoEngine.random），
   * 挑战应答 (salt, response) 原子成对，保存时注入 salt + 以固定应答消费
   */
  private static openSaveChallenge(): void {
    if (KdbxSaveService.challengeDialogOpen) {
      return;
    }
    let nextKey: string | null = null;
    for (const key of KdbxSaveService.pendingChallenges.keys()) {
      nextKey = key;
      break;
    }
    if (nextKey === null) {
      return;
    }
    const challengedKey: string = nextKey;
    const pending: PendingSave | undefined = KdbxSaveService.pendingChallenges.get(challengedKey);
    if (pending === undefined) {
      KdbxSaveService.pendingChallenges.delete(challengedKey);
      return;
    }
    // 阶段一：预生成 KDF salt 作为挑战原文
    const salt: Uint8Array = CryptoEngine.random(32);
    const saltHex: string = ByteUtils.bytesToHex(salt);
    const challenge: number[] = [];
    for (let i = 0; i < salt.length; i++) {
      challenge.push(salt[i]);
    }
    // 挑战槽位（缺失时默认槽位 2：挑战-应答惯用配置）
    const slot: YubiKeySlot = pending.dbFileParam.yubikeySlot === YubiKeySlot.SLOT_1
      ? YubiKeySlot.SLOT_1 : YubiKeySlot.SLOT_2;
    const options: NfcSaveChallengeOptions = new NfcSaveChallengeOptions(
      KdbxSaveService.SAVE_CHALLENGE_DIALOG_ID, challenge, slot,
      (responseHex: string) => {
        KdbxSaveService.onSaveChallengeResponse(challengedKey, saltHex, responseHex);
      },
      () => {
        KdbxSaveService.onSaveChallengeCancelled(challengedKey);
      });
    KdbxSaveService.challengeDialogOpen = true;
    PromptActionUtils.openCustomDialog<NfcSaveChallengeOptions>({
      builder: wrapBuilder(NfcSaveChallengeBuilder),
      params: options,
      options: {
        alignment: DialogAlignment.Center,
        hideOnTouchOutside: false,
        hideOnSystemBack: false,
        isModal: true
      }
    }).catch((error: Error) => {
      // 弹层打开失败（无 UI 上下文等）：兜底报错中止保存，不残留待应用改密字段（F1 不变量）
      hilog.error(DOMAIN, TAG, 'Open save challenge dialog failed: %{public}s', error?.message);
      KdbxSaveService.challengeDialogOpen = false;
      KdbxSaveService.finishSaveChallenge(challengedKey, (p: PendingSave) => {
        FileService.clearPendingCredentialChangesOf(p.dbFileParam);
        const fallbackMessage: string =
          ResourceManager.getString($r('app.string.error_challenge_response_save_unsupported'));
        if (p.callback && p.callback.onError) {
          p.callback.onError(fallbackMessage);
        } else {
          CommonUtils.showToast(fallbackMessage);
        }
      });
    });
  }

  /**
   * 挑战成功（阶段一完成）：组挑战对 → 关弹层 → 进入两阶段保存；继续消费后续槽位
   */
  private static async onSaveChallengeResponse(iocKey: string, saltHex: string,
    responseHex: string): Promise<void> {
    KdbxSaveService.challengeDialogOpen = false;
    await PromptActionUtils.closeCustomDialog(KdbxSaveService.SAVE_CHALLENGE_DIALOG_ID).catch(() => {
    });
    const pending: PendingSave | undefined = KdbxSaveService.pendingChallenges.get(iocKey);
    KdbxSaveService.pendingChallenges.delete(iocKey);
    if (pending !== undefined) {
      const pair: SaveChallengePair = { kdfSaltHex: saltHex, responseHex: responseHex };
      KdbxSaveService.saveDatabaseFor(pending.dbFileParam, pending.callback,
        pending.conflictStrategy, pair);
    }
    // 异库并发保存：继续弹出下一槽位的挑战
    KdbxSaveService.openSaveChallenge();
  }

  /**
   * 挑战取消：中止本次保存（本地修改保留在内存中），继续消费后续槽位
   */
  private static async onSaveChallengeCancelled(iocKey: string): Promise<void> {
    KdbxSaveService.challengeDialogOpen = false;
    await PromptActionUtils.closeCustomDialog(KdbxSaveService.SAVE_CHALLENGE_DIALOG_ID).catch(() => {
    });
    KdbxSaveService.finishSaveChallenge(iocKey, (pending: PendingSave) => {
      // 中止的保存不得残留待应用改密字段（F1 不变量）
      FileService.clearPendingCredentialChangesOf(pending.dbFileParam);
      const cancelledMessage: string =
        ResourceManager.getString($r('app.string.challenge_response_save_cancelled'));
      if (pending.callback && pending.callback.onError) {
        pending.callback.onError(cancelledMessage);
      } else {
        CommonUtils.showToast(cancelledMessage);
      }
    });
    KdbxSaveService.openSaveChallenge();
  }

  /**
   * 终结指定槽位的待挑战保存（取出槽位并回调），供挑战取消 / 弹层打开失败兜底
   */
  private static finishSaveChallenge(iocKey: string, finish: (pending: PendingSave) => void): void {
    const pending: PendingSave | undefined = KdbxSaveService.pendingChallenges.get(iocKey);
    KdbxSaveService.pendingChallenges.delete(iocKey);
    if (pending !== undefined) {
      finish(pending);
    }
  }

  /**
   * 保存数据库（UI 便捷入口）：清空自定义图标显示缓存，未指定回调时以 Toast 提示结果
   * @param callback 回调
   * @param conflictStrategy 冲突处理策略，默认 AUTO（冲突时弹框询问用户）
   */
  public static saveDatabaseFromUi(callback?: SaveDatabaseCallback, conflictStrategy?: string): void {
    KdbxUtils.clearCustomIconMap();
    KdbxSaveService.saveDatabase(callback ?? new ToastSaveDatabaseCallback(), conflictStrategy);
  }

  /**
   * 添加自定义图标到数据库（仅写入内存库，不触发保存；由调用方在合适时机统一持久化）
   * 图标数据与库中已有自定义图标逐字节比较，相同则复用已有 UUID，不重复入库
   * @param database 数据库实例
   * @param base64Images base64编码的图像数据（格式：data:image/png;base64,...)
   * @returns 新增（或复用）图标的 UUID 列表，与入参一一对应；数据非法的项为空字符串
   */
  public static addCustomIcon(database: Kdbx, base64Images: string[]): string[] {
    const uuids: string[] = [];
    if (!database || !base64Images || base64Images.length === 0) {
      return uuids;
    }
    for (const base64Image of base64Images) {
      // 从base64字符串中提取实际的base64数据部分
      const base64Data = base64Image.split(',')[1];
      if (!base64Data) {
        uuids.push('');
        continue;
      }
      // 将base64转换为字节数组
      const iconData = ByteUtils.base64ToBytes(base64Data);
      // 去重：与已有图标逐字节比较，相同则复用已有 UUID
      const existingUuid = KdbxSaveService.findSameIconUuid(database, iconData);
      if (existingUuid !== undefined) {
        uuids.push(existingUuid);
        continue;
      }
      // 添加自定义图标到数据库
      const uuid = KdbxUuid.random();
      database.meta.customIcons.set(uuid.id, { data: iconData } as KdbxCustomIcon);
      uuids.push(uuid.id);
    }
    // 清除缓存，确保新图标可见
    KdbxUtils.clearCustomIconMap();
    return uuids;
  }

  /**
   * 在数据库已有自定义图标中查找与新数据逐字节相同的图标，返回其 UUID；未找到返回 undefined
   */
  private static findSameIconUuid(database: Kdbx, iconData: Uint8Array): string | undefined {
    let foundUuid: string | undefined = undefined;
    database.meta.customIcons.forEach((icon: KdbxCustomIcon, uuid: string) => {
      if (foundUuid === undefined && KdbxSaveService.isSameIconData(icon, iconData)) {
        foundUuid = uuid;
      }
    });
    return foundUuid;
  }

  /**
   * 比较已有图标数据与新图标数据是否逐字节相同
   * 已有图标 data 声明为 ArrayBuffer，运行时可能为 Uint8Array（历史写入路径），统一归一化后比较
   */
  private static isSameIconData(existing: KdbxCustomIcon, newData: Uint8Array): boolean {
    const data = existing.data;
    if (!data) {
      return false;
    }
    const existingBytes: Uint8Array = data instanceof Uint8Array ?
      new Uint8Array(data.buffer, data.byteOffset, data.length) : new Uint8Array(data);
    if (existingBytes.length !== newData.length) {
      return false;
    }
    for (let i = 0; i < existingBytes.length; i++) {
      if (existingBytes[i] !== newData[i]) {
        return false;
      }
    }
    return true;
  }

  /**
   * 处理保存冲突：弹框让用户选择处理策略
   * @param dbFileParam 冲突库的会话参数（捕获引用：弹框回调时不得重读当前库指针）
   * @param message 冲突信息
   * @param callback 原始回调（选择策略后继续保存时复用）
   * @param saveChallenge XC 两阶段保存挑战对（可选）：本次保存尚未写入，挑战对仍有效，
   *        合并/覆盖续走两阶段保存；重载放弃本地修改，挑战对随之作废
   */
  private static handleConflict(dbFileParam: DbFileParam, message: ConflictMessage,
    callback?: SaveDatabaseCallback, saveChallenge?: SaveChallengePair): void {
    // 按接口约定先通知调用方冲突已发生（等待上层决定处理策略），再走 AUTO 弹框流程
    callback?.onConflict?.(message);
    // 关闭保存过程的加载弹框与线性进度弹框，避免与冲突弹框叠加
    LoadingDialog.hideLoadingAndProgress();
    hilog.info(DOMAIN, TAG, 'Save conflict detected, remoteModifiedTime: %{public}d', message.remoteModifiedTime);
    const dialogOptions: promptAction.ShowDialogOptions = {
      title: $r('app.string.save_conflict_title'),
      message: $r('app.string.save_conflict_message'),
      buttons: [
        { text: $r('app.string.save_conflict_merge'), color: '#007dfe' },
        { text: $r('app.string.save_conflict_overwrite'), color: '#007dfe' },
        { text: $r('app.string.save_conflict_reload'), color: '#e84026' }
      ]
    };
    CommonUtils.showDialog(dialogOptions).then((response: ShowDialogSuccessResponse) => {
      if (response.index === 0) {
        // 合并：保留双方修改（挑战对仍有效，续走两阶段保存）
        KdbxSaveService.saveDatabaseFor(dbFileParam, callback, ConflictStrategy.MERGE, saveChallenge);
      } else if (response.index === 1) {
        // 覆盖：丢弃远端修改（挑战对仍有效，续走两阶段保存）
        KdbxSaveService.saveDatabaseFor(dbFileParam, callback, ConflictStrategy.OVERWRITE, saveChallenge);
      } else if (response.index === 2) {
        // 重载：丢弃本地修改，以远端为准（挑战对随本地修改一并放弃）
        KdbxSaveService.saveDatabaseFor(dbFileParam, callback, ConflictStrategy.RELOAD);
      }
    }).catch((error: Error) => {
      // 用户关闭弹框：放弃本次保存，本地修改保留在内存中（挑战对随之作废，下次保存重新挑战）
      hilog.warn(DOMAIN, TAG, 'Conflict dialog dismissed: %{public}s', error?.message);
      // 被放弃的保存若携带改密字段，同样必须清理，防止残留被后续保存静默应用（F1 回归）
      FileService.clearPendingCredentialChangesOf(dbFileParam);
      // 刷新列表以反映内存中保留的修改（新增条目在保存前已写入内存库，
      // 不刷新会导致列表与内存状态不一致，用户退回列表后看不到刚添加的条目）
      EventBus.emit<void>(EventBus.DATABASE_UPDATE);
    });
  }

  /**
   * 从远端重新加载指定库（丢弃本地未保存的修改）
   * @param dbFileParam 目标库会话参数（捕获引用：异步回调时不得重读当前库指针）
   * @param callback 原始回调，重载完成后回调 onSuccess/onError，保证调用方流程不挂起
   */
  private static reloadFromRemote(dbFileParam: DbFileParam, callback?: SaveDatabaseCallback): void {
    // F4：RELOAD 策略语义 = 放弃本地修改（含本次改密意图）。
    // 若本次保存携带改密字段，重载成功后不得回调 onSuccess（改密页会误报"改密成功"并跳转登录页，
    // 但远端密码并未变更，用户按新密码登录将失败），应回调 onError 提示改密已被放弃。
    const hadPendingCredentialChanges = FileService.hasPendingCredentialChangesOf(dbFileParam);
    // F1 回归：清理待应用凭证字段，防止残留的 newPassword 等被后续普通保存静默应用
    FileService.clearPendingCredentialChangesOf(dbFileParam);
    if (!dbFileParam.database) {
      hilog.error(DOMAIN, TAG, 'Database is null');
      if (callback && callback.onError) {
        callback.onError(ResourceManager.getString($r('app.string.invalid_database')));
      }
      return;
    }
    // 强制从远端刷新，忽略仅使用本地缓存的设置
    CacheConstants.setForceRefresh(true);
    const loadParam = LoadDatabase.byDbFileParam(dbFileParam);
    // 冲突弹框选择"重载"时原保存 HUD 已被 handleConflict 关闭：
    // 重载全程（下载/解析/主线程还原，大库可达数秒）重新点亮 HUD，阶段文案随 Worker 消息刷新
    LoadingDialog.showLoading(ResourceManager.getString($r('app.string.reloading_database')));
    // 线性进度 HUD 是否在展示（与 ToastLoadDatabaseCallback 同款切换守卫：
    // 首个进度事件关闭阶段加载弹框，阶段消息回切时关闭进度条，防两 HUD 叠加）
    let progressVisible: boolean = false;
    KdbxLoadService.loadDatabase(loadParam, {
      onLoadMessage: (message: LoadMessage) => {
        progressVisible = false;
        LoadingDialog.hideLinearProgress();
        LoadingDialog.showLoading(ResourceManager.getMessage(message.message));
      },
      onProgressMessage: (message: ProgressMessage) => {
        // 下载进度：关闭阶段加载弹框，切线性进度 HUD（与 ToastLoadDatabaseCallback 同款组合文案）
        if (!progressVisible) {
          LoadingDialog.hideLoading();
          progressVisible = true;
        }
        const stage: string = ResourceManager.getMessage('downloading');
        const text: string = message.totalBytes > 0
          ? `${stage} ${StringUtils.formatFileSize(message.transferredBytes)} / ${StringUtils.formatFileSize(message.totalBytes)}`
          : `${stage} ${message.percent}%`;
        LoadingDialog.showLinearProgress(text, message.percent);
      },
      onSuccessMessage: (message: SuccessMessage) => {
        LoadingDialog.hideLinearProgress();
        // 主线程 m0 还原前切"正在打开数据库"并等 HUD 上屏（微任务连续解析会饿死渲染队列）
        LoadingDialog.showLoadingRendered(ResourceManager.getString($r('app.string.opening_database')))
          .then(() => {
            // 还原期间解析器周期让出事件循环并回调进度，原地刷新 HUD 百分比
            const openingText: string = ResourceManager.getString($r('app.string.opening_database'));
            return KdbxUtils.successMessageToKdbx(message, loadParam, undefined, (percent: number) => {
              LoadingDialog.updateLoading(`${openingText} ${percent}%`);
            });
          })
          .then((database: Kdbx) => {
          LoadingDialog.hideLoading();
          // 就地更新捕获的会话参数（注册表中该库记录持有同一对象引用，多库安全：
          // 回调时当前库可能已切换，不得通过 resetDbFileParam 作用于当前库）
          dbFileParam.database = database;
          dbFileParam.modifiedTime = message.modifiedTime;
          dbFileParam.version = message.version ?? null;
          dbFileParam.contentHash = message.contentHash ?? null;
          EventBus.emit<void>(EventBus.DATABASE_RELOAD);
          if (hadPendingCredentialChanges) {
            // 改密意图随重载被放弃：通知 onError（改密页停留并提示），不误报成功
            const abandonedMessage: string =
              ResourceManager.getString($r('app.string.change_password_abandoned_by_reload'));
            if (callback && callback.onError) {
              callback.onError(abandonedMessage);
            } else {
              CommonUtils.showToast(abandonedMessage);
            }
          } else if (callback && callback.onSuccess) {
            callback.onSuccess(message);
          }
        }).catch((error: Error) => {
          LoadingDialog.hideLoading();
          hilog.error(DOMAIN, TAG, 'Reload database error: %{public}s', error?.message);
          if (callback && callback.onError) {
            callback.onError(error.message);
          } else {
            CommonUtils.showToast(error.message);
          }
        });
      },
      onErrorMessage: (message: LoadMessage) => {
        LoadingDialog.hideLoadingAndProgress();
        const errorMessage: string = ResourceManager.getMessage(message.message);
        if (callback && callback.onError) {
          callback.onError(errorMessage);
        } else {
          CommonUtils.showToast(errorMessage);
        }
      },
      onAllErrors: (err: ErrorEvent) => {
        LoadingDialog.hideLoadingAndProgress();
      },
      onexit: (e: number) => {
        LoadingDialog.hideLoadingAndProgress();
      }
    });
  }

  /**
   * 异步方式 - 保存数据库
   * 常驻池化（POOL_DATABASE_WORKER = true）：复用常驻 Worker；
   * false 时保留旧行为（每操作 terminate + 重建）
   * @param dbFileParam 目标库会话参数（捕获引用：Worker 异常 / 退出兜底清理时使用）
   * @param req
   * @param callback
   * @param release 保存锁释放函数（终态回调，异常路径必须调用，否则后续保存永久排队）
   * @param saveChallenge XC 两阶段保存挑战对（可选）：携带时走模型路径
   */
  static async saveDatabaseAsync(dbFileParam: DbFileParam, req: SaveDatabaseMessage,
    callback?: SaveDatabaseCallback, release?: () => void, saveChallenge?: SaveChallengePair) {
    // 旧行为：释放之前的异步线程（互斥锁保证此时上一个 Worker 已空闲，terminate 仅做清理）
    if (!Constants.POOL_DATABASE_WORKER && KdbxSaveService.databaseWorker) {
      try {
        KdbxSaveService.databaseWorker.terminate();
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'Save database worker terminate error: %{public}s', error.message);
      }
      KdbxSaveService.databaseWorker = null;
      hilog.info(DOMAIN, TAG, 'Database save worker terminated');
    }

    // 缓存策略随任务注入（常驻模式下 INIT 快照会过期；须先于 Worker 创建，
    // 使任务消息携带的 forceRefresh 覆盖 INIT 快照中被消费的值）
    DatabaseWorkerFactory.attachCachePolicy(req);

    try {
      // 主线程序列化已分块化：构建/序列化按时间片宏任务让出（规避 6s 冻结看门狗），
      // HUD 随 onProgress 更新保存百分比
      await LoadingDialog.showLoadingRendered(ResourceManager.getString($r('app.string.save_preparing')));
      const preparingText = ResourceManager.getString($r('app.string.save_preparing'));
      if (req.data instanceof Kdbx
        && KdbxSaveService.isSaveReadyEligible(req.data, dbFileParam, saveChallenge)) {
        // A+C 快路径：save-ready v3 容器产出（主线程虚拟 XML，免 DOM 构建/序列化）；
        // B：注入 Worker 上轮预取 seed（无则 saveReady 内 generateSalts 随机），
        // 并为本库生成下轮 seed 随请求下发，Worker 保存后预计算 argon2 派生密钥
        const fileKey: string = KdbxSaveService.kdfCacheKeyOf(dbFileParam);
        const containerSeedHex: string | undefined = KdbxSaveService.nextKdfSeeds.get(fileKey);
        const prefetchSeedHex: string = ByteUtils.bytesToHex(CryptoEngine.random(32));
        KdbxSaveService.nextKdfSeeds.set(fileKey, prefetchSeedHex);
        req.prefetchKdfSaltHex = prefetchSeedHex;
        req.data = await KdbxUtils.kdbxToSaveReadyContainer(req.data, containerSeedHex,
          (percent: number) => {
            LoadingDialog.updateLoading(preparingText + ' ' + percent + '%');
          });
      } else {
        // 回退路径：清理 B 会话 seed（Worker 缓存凭据比对自然失配，下轮自动重建）
        KdbxSaveService.nextKdfSeeds.delete(KdbxSaveService.kdfCacheKeyOf(dbFileParam));
        req.data = await KdbxUtils.kdbxToArrayBuffer(req.data, (percent: number) => {
          LoadingDialog.updateLoading(preparingText + ' ' + percent + '%');
        });
      }
      LoadingDialog.hideLoading();
      KdbxSaveService.saveDatabaseWorker(dbFileParam, req, callback, release);
    } catch (error) {
      LoadingDialog.hideLoading();
      hilog.error(DOMAIN, TAG, 'Save database serialize error: %{public}s', error?.message);
      if (callback && callback.onError) {
        callback.onError(error?.message ?? 'save failed');
      } else {
        CommonUtils.showToast(error?.message ?? 'save failed');
      }
      release?.();
    }
  }

  /**
   * save-ready 快路径产出资格：v4 + ChaCha20/AES（canSavePrebuilt）且
   * 无待应用凭证变更（改密走模型路径）、非 XC 两阶段保存（挑战应答注入需模型凭证）
   */
  private static isSaveReadyEligible(database: Kdbx, dbFileParam: DbFileParam,
    saveChallenge: SaveChallengePair | undefined): boolean {
    if (saveChallenge !== undefined) {
      return false;
    }
    if (FileService.hasPendingCredentialChangesOf(dbFileParam)) {
      return false;
    }
    return database.canSavePrebuilt();
  }

  /**
   * B 会话键：存储类型 + 文件路径（与 Worker 侧 DatabaseSave.cacheKeyOf 同源同构）
   */
  private static kdfCacheKeyOf(dbFileParam: DbFileParam): string {
    return dbFileParam.storageType + '|' + dbFileParam.filePath;
  }

  /**
   * 保存数据库线程
   * @param dbFileParam 目标库会话参数（捕获引用：Worker 外部终止时清理该库待应用改密字段）
   * @param req
   * @param callback
   * @param release 保存锁释放函数
   */
  private static saveDatabaseWorker(dbFileParam: DbFileParam, req: SaveDatabaseMessage,
    callback?: SaveDatabaseCallback, release?: () => void): void {
    // 懒创建常驻 Worker（旧行为下上方已置空，必新建；保存锁保证无并发保存）
    if (KdbxSaveService.databaseWorker === null) {
      KdbxSaveService.databaseWorker = DatabaseWorkerFactory.createSaveWorker();
    }
    try {
      KdbxSaveService.databaseWorker.postMessage(req, [req.data as ArrayBuffer]);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Save database worker error: %{public}s', err.message);
      KdbxSaveService.databaseWorker = null;
      if (callback && callback.onError) {
        callback.onError(err.message);
      } else {
        CommonUtils.showToast(err.message);
      }
      release?.();
      return;
    }
    // work 线程中执行
    KdbxSaveService.databaseWorker.onmessage = (e: MessageEvents) => {
      let data = e.data as WorkerMessage;
      switch (data.type) {
        // 提示消息
        case MessageType.MESSAGE:
          KdbxSaveService.onMessage(data as LoadMessage, callback);
          return;
        case MessageType.SUCCESS:
          KdbxSaveService.onSuccess(data as SuccessMessage, callback);
          return;
        case MessageType.PROGRESS:
          KdbxSaveService.onProgress(data as ProgressMessage, callback);
          return;
        case MessageType.CONFLICT:
          KdbxSaveService.onConflict(data as ConflictMessage, callback);
          return;
        case MessageType.ERROR:
          KdbxSaveService.onError(data as LoadMessage, callback);
          return;
      }
    }

    // 注册onerror回调，当Worker线程发生异常时被调用，在宿主线程执行
    KdbxSaveService.databaseWorker.onAllErrors = (err: ErrorEvent) => {
      // 忽略NativeCustomSpan和ViewV2错误
      if (err.message.indexOf('NativeCustomSpan') != -1 || err.message.indexOf('ViewV2') != -1) {
        hilog.debug(DOMAIN, TAG, 'Load database error: %{public}s', err.message);
        return;
      }

      // 打印错误日志
      hilog.error(DOMAIN, TAG, 'Save database error: %{public}s', err.message);
      // 常驻 isolate 异常：终止并置空引用，下次操作重建（崩溃自愈）
      try {
        KdbxSaveService.databaseWorker?.terminate();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'Terminate broken save worker error: %{public}s', e.message);
      }
      KdbxSaveService.databaseWorker = null;
      if (callback && callback.onError) {
        callback.onError(err.message);
      }
      release?.();
    }

    // 注册onexit回调：Worker 销毁时释放保存锁，防止常驻 Worker 被外部终止
    // （应用恢复重置 / 紧急清理）时后续保存永久排队
    KdbxSaveService.databaseWorker.onexit = (code: number) => {
      hilog.info(DOMAIN, TAG, 'Database save worker exit: %{public}d', code);
      KdbxSaveService.databaseWorker = null;
      // 在途保存被外部终止：改密未完成，清理该库待应用凭证字段（F1 回归）
      FileService.clearPendingCredentialChangesOf(dbFileParam);
      release?.();
    }
  }

  /**
   * 终止常驻保存 Worker。
   * 常驻池化下不再被业务例行调用，仅供紧急清理 / 应用恢复（Ability 重建）
   * 时重置 Worker 池使用；在途保存由 onexit 兜底释放互斥锁。
   */
  public static stopWorker(): void {
    if (KdbxSaveService.databaseWorker) {
      try {
        KdbxSaveService.databaseWorker.terminate();
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'Save database worker terminate error: %{public}s', error.message);
      }
      KdbxSaveService.databaseWorker = null;
      hilog.info(DOMAIN, TAG, 'Database save worker terminated');
    }
  }

  static callbackWarp(dbFileParam: DbFileParam, callback?: SaveDatabaseCallback,
    release?: () => void, saveChallenge?: SaveChallengePair): SaveDatabaseCallback {
    return {
      onSuccess: (message: SuccessMessage) => {
        KdbxSaveService.handleSuccess(dbFileParam, message, callback, release, saveChallenge);
      },
      onError: (message: string) => {
        // 保存失败：清理该库待应用的改密凭证字段（F1 回归），
        // 防止残留的 newPassword/newKeyLocation/notUseKeyFile 被后续普通保存静默应用（锁定风险）
        // （XC 挑战对不落会话字段，失败即作废，下次保存重新挑战）
        FileService.clearPendingCredentialChangesOf(dbFileParam);
        callback?.onError?.(message);
        release?.();
      },
      onMessage: (message: string) => {
        callback?.onMessage?.(message);
      },
      onProgress: (message: ProgressMessage) => {
        callback?.onProgress?.(message);
      },
      onConflict: (message: ConflictMessage) => {
        KdbxSaveService.handleConflict(dbFileParam, message, callback, saveChallenge);
        release?.();
      }
    }
  }

  static handleSuccess(dbFileParam: DbFileParam, message: SuccessMessage, callback?: SaveDatabaseCallback,
    release?: () => void, saveChallenge?: SaveChallengePair) {
    // XC 两阶段保存成功：文件 KDF seed 已变为预挑战 salt，会话应答单点更新为新应答
    // （关键新增不变量：后续 RELOAD / 下一轮保存的 MERGE 远端加载均以新应答解新 seed，
    // 否则文件 seed 已漂移而会话应答仍旧值，重载将报 InvalidKey）
    if (saveChallenge !== undefined) {
      dbFileParam.challengeResponseHex = saveChallenge.responseHex;
    }
    // 数据库保存成功：更新该库版本基线（modifiedTime + version + contentHash），供下次保存做冲突检测
    // （多库安全：更新捕获的会话参数——注册表中该库记录持有同一对象引用，不依赖当前库指针）
    dbFileParam.modifiedTime = message.modifiedTime;
    dbFileParam.version = message.version ?? null;
    dbFileParam.contentHash = message.contentHash ?? null;
    // 保存后库大小可能剧增（附件等）：回填加载调度尺寸事实（进程内存 + 最近文件持久化快照），
    // 避免下次加载按旧尺寸误判"小库"派发主线程（大库解密+解析阻塞 UI）
    KdbxSaveService.refreshSizeCache(dbFileParam.filePath, message.fileSize);
    if (message.isMerge) {
      // §7.4：合并模型走 M0 会话文件解包裹还原（仅路径跨线程），缺失时回退消息内 data；
      // 主线程还原大库可达数秒，HUD 切到"正在打开数据库"并等其上屏（流式解析以微任务连续
      // 执行会饿死渲染队列，不等首帧 HUD 会迟到 1.4s+），还原完成后再经回调报成功
      LoadingDialog.showLoadingRendered(ResourceManager.getString($r('app.string.opening_database')))
        .then(() => {
          // 还原期间解析器周期让出事件循环并回调进度，原地刷新 HUD 百分比
          const openingText: string = ResourceManager.getString($r('app.string.opening_database'));
          return KdbxUtils.successMessageToKdbx(message, dbFileParam, undefined, (percent: number) => {
            LoadingDialog.updateLoading(`${openingText} ${percent}%`);
          });
        })
        .then((kdbx: Kdbx) => {
        LoadingDialog.hideLoading();
        dbFileParam.database = kdbx;
        EventBus.emit<void>(EventBus.DATABASE_RELOAD);
        if (callback && callback.onSuccess) {
          callback.onSuccess(message);
        }
        release?.();
      }).catch((error: Error) => {
        LoadingDialog.hideLoading();
        hilog.error(DOMAIN, TAG, 'Save database error: %{public}s, %{public}s', error?.message, error?.stack);
        if (callback && callback.onError) {
          callback.onError(error.message);
        } else {
          CommonUtils.showToast(error.message);
        }
        release?.();
      });
    } else {
      EventBus.emit<void>(EventBus.DATABASE_UPDATE);
      if (callback && callback.onSuccess) {
        callback.onSuccess(message);
      }
      release?.();
    }
  }

  /**
   * 保存成功后回填尺寸调度事实：分级加载尺寸解析链的 ① 调度缓存（进程内存）与
   * ② 最近文件持久化快照（RecentFile.fileSize）两级来源同步更新。
   * best-effort：失败仅记日志，不影响保存主流程
   * @param filePath 远端文件路径
   * @param fileSize 保存后的新尺寸（字节），无效值忽略
   */
  private static refreshSizeCache(filePath: string, fileSize: number | undefined): void {
    if (fileSize === undefined || fileSize <= 0) {
      return;
    }
    LoadDispatchCache.put(filePath, fileSize);
    RecentFilesService.getRecentFile(filePath).then((recentFile: RecentFile | null) => {
      if (recentFile === null) {
        return;
      }
      recentFile.fileSize = fileSize;
      RecentFilesService.addRecentFile(recentFile).catch((error: Error) => {
        hilog.warn(DOMAIN, TAG, 'Refresh recent file size failed: %{public}s', error.message);
      });
    }).catch((error: Error) => {
      hilog.warn(DOMAIN, TAG, 'Read recent file for size refresh failed: %{public}s', error.message);
    });
  }

  static onSuccess(message: SuccessMessage, callback?: SaveDatabaseCallback) {
    if (!callback) {
      return;
    }
    if (callback.onSuccess) {
      callback.onSuccess(message);
    }
  }

  static onConflict(message: ConflictMessage, callback?: SaveDatabaseCallback) {
    if (!callback) {
      return;
    }
    if (callback.onConflict) {
      callback.onConflict(message);
    }
  }

  static onMessage(data: LoadMessage, callback?: SaveDatabaseCallback) {
    if (!callback) {
      return;
    }
    if (callback.onMessage) {
      callback.onMessage(ResourceManager.getMessage(data.message));
    }
  }

  static onProgress(data: ProgressMessage, callback?: SaveDatabaseCallback) {
    if (!callback) {
      return;
    }
    if (callback.onProgress) {
      callback.onProgress(data);
    }
  }

  static onError(data: LoadMessage, callback?: SaveDatabaseCallback) {
    if (!callback) {
      return;
    }
    if (callback.onError) {
      const prefix: string = ResourceManager.getMessage(data.message);
      callback.onError(data.detail ? `${prefix}: ${data.detail}` : prefix);
    }
  }
}
