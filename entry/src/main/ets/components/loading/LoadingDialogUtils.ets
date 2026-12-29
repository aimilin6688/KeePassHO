import { ResourceUtils } from '../../common/utils'
import { LoadingDialogGlobalSettings, loadingDialogGlobalSettings } from './LoadingDialogGlobalSettings'
import { LoadingSettings } from './LoadingSettings'
import { LoadingActionOptions, LoadingDialogBuilder, LoadingState } from './LoadingViews'
import { PromptActionUtils } from './PromptActionUtils'

export class LoadingDialogUtils {
  private timeoutMap: Map<string, number> = new Map();
  /** 防闪烁延时计时器（单实例合并：连续 showLoading 只保留最后一次文案与一个计时器） */
  private pendingLoadingTimer: number | undefined = undefined;
  /** 待延时展示的最新 loading 文案 */
  private pendingLoadingValue: ResourceStr | LoadingSettings | undefined = undefined;

  /**
   * 设置全局默认参数
   */
  setGlobalSettings(configs: (settings: LoadingDialogGlobalSettings) => void): void {
    configs(loadingDialogGlobalSettings)
  }

  /**
   * 显示 loading hud
   * @param value 可不传
   */
  async showLoading(value: ResourceStr | LoadingSettings = ''): Promise<void> {
    // 记录最新文案；已有待展示计时器时不重复调度（合并短时间内的多次调用，
    // 避免旧计时器弹出新入队文案 / 乱序覆盖导致文案闪烁或错误）
    this.pendingLoadingValue = value;
    if (this.pendingLoadingTimer !== undefined) {
      return;
    }
    // 延时100ms，避免loading闪烁
    this.pendingLoadingTimer = setTimeout(() => {
      this.pendingLoadingTimer = undefined;
      const param = this.pendingLoadingValue;
      this.pendingLoadingValue = undefined;
      if (param === undefined || param === '') {
        return;
      }
      let loading = new LoadingActionOptions(LoadingState.LOADING, param)
      if (PromptActionUtils.existsCustomDialog(LoadingState.LOADING)) {
        this.updateDialog(loading)
      } else {
        this.showDialog(loading)
      }
    }, 100);
  }


  /**
   * 隐藏 hud
   */
  async hideLoading(): Promise<void> {
    // 取消尚未触发的延时展示：否则 hide 之后计时器仍会补开一个没有关闭者的 HUD
    this.cancelPendingLoading();
    this.hide(LoadingState.LOADING).catch(() => {
      this.hideDialogDelay(LoadingState.LOADING, { hideDelay: 100 });
    })
  }

  /**
   * 取消待展示的 loading（清除计时器与暂存文案）
   */
  private cancelPendingLoading(): void {
    if (this.pendingLoadingTimer !== undefined) {
      clearTimeout(this.pendingLoadingTimer);
      this.pendingLoadingTimer = undefined;
    }
    this.pendingLoadingValue = undefined;
  }

  /**
   * 显示加载 HUD 并等待其完成首帧渲染（供其后紧跟主线程重负载的场景）：
   * showLoading 内部有 100ms 防闪烁延时，且弹框打开 + 渲染需要事件循环让出；
   * 若显示后立即进入同步/微任务连续的重负载（如 m0 流式还原、KPSN 序列化），
   * 计时器/渲染队列被饿死，HUD 首帧实测被推迟 1.4s+（期间无任何提示）
   */
  async showLoadingRendered(value: ResourceStr | LoadingSettings = ''): Promise<void> {
    await this.showLoading(value);
    await new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, 200);
    });
  }


  /**
   * 显示 success hud
   * @param value 可不传
   */
  async showSuccess(value: ResourceStr | LoadingSettings = ''): Promise<void> {
    await this.showDialog(new LoadingActionOptions(LoadingState.SUCCESS, value))
    this.hideDialogDelay(LoadingState.SUCCESS, value)
  }

  /**
   * 显示 failure hud
   * @param value 可不传
   */
  async showError(value: ResourceStr | LoadingSettings = ''): Promise<void> {
    await this.showDialog(new LoadingActionOptions(LoadingState.ERROR, value))
    this.hideDialogDelay(LoadingState.ERROR, value)
  }

  /**
   * 显示 info hud
   * @param value 可不传
   */
  async showInfo(value: ResourceStr | LoadingSettings = ''): Promise<void> {
    await this.showDialog(new LoadingActionOptions(LoadingState.INFO, value))
    this.hideDialogDelay(LoadingState.INFO, value)
  }

  /**
   * 显示 warn hud
   * @param value
   */
  async showWarn(value: ResourceStr | LoadingSettings = ''): Promise<void> {
    await this.showDialog(new LoadingActionOptions(LoadingState.WARN, value))
    this.hideDialogDelay(LoadingState.WARN, value)
  }

  /**
   * 显示 toast hud
   * @param value
   */
  async showToast(value: ResourceStr | LoadingSettings = ''): Promise<void> {
    await this.showDialog(new LoadingActionOptions(LoadingState.TOAST, value))
    this.hideDialogDelay(LoadingState.TOAST, value)
  }

  /**
   * 显示 progress hud
   * @param value 可不传
   * @param progress 取值 0 ~ 100
   */
  async showProgress(value: ResourceStr | LoadingSettings = '', progress: number = 0): Promise<void> {
    let options = new LoadingActionOptions(LoadingState.PROGRESS, value, progress)
    if (PromptActionUtils.existsCustomDialog(LoadingState.PROGRESS)) {
      return this.updateDialog(options)
    } else {
      return await this.showDialog(options)
    }
  }

  /**
   * 显示线性进度 hud（数据库下载/上传等传输进度）
   * @param value 可不传
   * @param progress 取值 0 ~ 100
   */
  async showLinearProgress(value: ResourceStr | LoadingSettings = '', progress: number = 0): Promise<void> {
    let options = new LoadingActionOptions(LoadingState.LINEAR_PROGRESS, value, progress)
    if (PromptActionUtils.existsCustomDialog(LoadingState.LINEAR_PROGRESS)) {
      return this.updateDialog(options)
    } else {
      return await this.showDialog(options)
    }
  }

  /**
   * 关闭线性进度 HUD（未展示时无操作）：
   * 阶段切换时单独收口，避免各调用方直接操作 LoadingState
   */
  hideLinearProgress(): void {
    this.hide(LoadingState.LINEAR_PROGRESS).catch(() => {
    });
  }

  /**
   * 关闭加载 HUD 与线性进度 HUD（下载/上传/重载流程终态的统一收口）
   */
  async hideLoadingAndProgress(): Promise<void> {
    this.hideLinearProgress();
    await this.hideLoading();
  }

  /**
   * 刷新加载 HUD 文案（未打开时无操作）：
   * 供长耗时主线程任务（m0 容器还原等）在周期让出点上报进度，
   * 原地刷新已打开的弹窗，避免重开弹窗闪烁/丢失
   */
  updateLoading(value: ResourceStr | LoadingSettings): void {
    if (PromptActionUtils.existsCustomDialog(LoadingState.LOADING)) {
      PromptActionUtils.updateCustomDialog<LoadingActionOptions>(
        new LoadingActionOptions(LoadingState.LOADING, value));
    }
  }

  /**
   * 隐藏 hud
   */
  async hide(dialogId?: string): Promise<void> {
    return PromptActionUtils.closeCustomDialog(dialogId)
  }

  /////////////////////////////////  privates  /////////////////////////////////
  private async showDialog(options: LoadingActionOptions): Promise<void> {
    let settings: LoadingSettings = ResourceUtils.isResourceStr(options.value) ? {} : options.value as LoadingSettings;
    if (options.dialogId == LoadingState.PROGRESS || options.dialogId == LoadingState.LINEAR_PROGRESS) {
      settings.transition = TransitionEffect.IDENTITY
    } else {
      await this.hide(options.dialogId);
    }
    return PromptActionUtils.openCustomDialog<LoadingActionOptions>({
      builder: wrapBuilder(LoadingDialogBuilder),
      params: options,
      options: settings
    })
  }

  private updateDialog(options: LoadingActionOptions): void {
    PromptActionUtils.updateCustomDialog<LoadingActionOptions>(options)
  }

  private hideDialogDelay(dialogId?: string, value: ResourceStr | LoadingSettings = ''): void {
    let hideDelay: number
    if (ResourceUtils.isResourceStr(value)) {
      hideDelay = loadingDialogGlobalSettings.hideDelay
    } else {
      hideDelay = (value as LoadingSettings).hideDelay ?? loadingDialogGlobalSettings.hideDelay
    }
    if (dialogId && this.timeoutMap.has(dialogId)) {
      clearTimeout(this.timeoutMap.get(dialogId));
      this.timeoutMap.delete(dialogId);
    }
    const timeout = setTimeout(() => {
      this.hide(dialogId);
    }, hideDelay);

    if (dialogId) {
      this.timeoutMap.set(dialogId, timeout);
    }
  }
}

let LoadingDialog = new LoadingDialogUtils()

export { LoadingSettings, LoadingState, LoadingDialog };