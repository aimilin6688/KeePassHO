import { ComponentContent, promptAction } from '@kit.ArkUI'
import { JSON, util } from '@kit.ArkTS'
import { LoadingSettings } from './LoadingSettings'
import { loadingDialogGlobalSettings } from './LoadingDialogGlobalSettings'

import { hilog } from '@kit.PerformanceAnalysisKit'
import { CommonUtils } from '../../common/utils/CommonUtils'

const DOMAIN = 0x0000;
const TAG = 'PromptActionUtils';

export interface PromptActionOptions<T extends PromptActionBean> {
  builder: WrappedBuilder<[T]>
  params: T,
  options?: LoadingSettings
}

export abstract class PromptActionBean {
  dialogId: string

  constructor(dialogId: string = '') {
    if (dialogId === '') {
      dialogId = util.generateRandomUUID()
    }
    this.dialogId = dialogId
  }
}

interface PromptActionInfo {
  dialogId: string
  componentContent: ComponentContent<object>,
  openPromise: Promise<void>
}

let promptActionInfos: PromptActionInfo[] = [];

function getPromptActionInfoByDialogId(dialogId: string): PromptActionInfo | undefined {
  return promptActionInfos.find(item => dialogId == item.dialogId)
}

export class PromptActionUtils {
  /**
   * 弹出自定义弹窗
   */
  static async openCustomDialog<T extends PromptActionBean>(value: PromptActionOptions<T>): Promise<void> {
    try {
      if (PromptActionUtils.existsCustomDialog(value.params.dialogId)) {
        return;
      }
      const uiContext = CommonUtils.getUiContext();
      const uiPromptAction = uiContext.getPromptAction()
      const componentContent = new ComponentContent(uiContext, value.builder, value.params)
      // 弹框实例身份：同一 dialogId 可能被先后重开（旧弹框关闭动画未结束、新弹框已登记），
      // 生命周期回调/失败清理只能摘除本次打开对应的登记，不能按 dialogId 误删新实例
      const info: PromptActionInfo = {
        dialogId: value.params.dialogId,
        componentContent: componentContent,
        openPromise: Promise.resolve()
      }

      let hideOnSystemBack = value.options?.hideOnSystemBack ?? loadingDialogGlobalSettings.hideOnSystemBack
      let hideOnTouchOutside = value.options?.hideOnTouchOutside ?? loadingDialogGlobalSettings.hideOnTouchOutside
      let options: promptAction.BaseDialogOptions = {
        alignment: value.options?.alignment ?? loadingDialogGlobalSettings.alignment,
        autoCancel: true,
        maskColor: value.options?.maskColor ?? loadingDialogGlobalSettings.maskColor,
        offset: value.options?.offset ?? loadingDialogGlobalSettings.offset,
        transition: value.options?.transition ?? loadingDialogGlobalSettings.transition,
        showInSubWindow: value.options?.showInSubWindow ?? loadingDialogGlobalSettings.showInSubWindow,
        keyboardAvoidMode: value.options?.keyboardAvoidMode ?? loadingDialogGlobalSettings.keyboardAvoidMode,
        isModal: value.options?.isModal ?? loadingDialogGlobalSettings.isModal,
        focusable: false,
        onWillDismiss: (action: DismissDialogAction) => {
          if (action.reason == DismissReason.PRESS_BACK && hideOnSystemBack) {
            action.dismiss()
          } else if (action.reason == DismissReason.TOUCH_OUTSIDE && hideOnTouchOutside) {
            action.dismiss()
          }
        },
        onWillDisappear: () => {
          PromptActionUtils.removeDialogInfo(info.dialogId, info.componentContent);
        }
      }
      // 注册表通道打开：closeCustomDialog(componentContent) 是与本接口配对的官方关闭通道，可到达实际渲染的弹窗；
      // controller 通道 (openCustomDialogWithController + DialogController.close) 实测在多次
      // componentContent.update() 刷新后 close() 静默失效（getState 恒为 APPEARED，无异常、无状态转换、重试无效），
      // 大库还原 HUD 永久悬挂，故弃用
      // 打开完成 promise 随信息登记：closeCustomDialog 需等待其完成，防 close 先于 open 到达的竞态
      const openPromise: Promise<void> = uiPromptAction.openCustomDialog(componentContent, options).catch((error: Error) => {
        hilog.error(DOMAIN, TAG, ` openCustomDialog dialogId: ${value.params.dialogId}, error = ${JSON.stringify(error)}`);
        PromptActionUtils.removeDialogInfo(info.dialogId, info.componentContent);
        return Promise.reject(error);
      });
      info.openPromise = openPromise;
      promptActionInfos.push(info);
      return openPromise;
    } catch (error) {
      hilog.error(DOMAIN, TAG, ` openCustomDialog dialogId: ${value.params.dialogId}, error = ${JSON.stringify(error)}`)
      return Promise.reject(error);
    }
  }

  /**
   * 关闭自定义弹窗
   */
  static async closeCustomDialog(dialogId?: string): Promise<void> {
    try {
      hilog.debug(DOMAIN, TAG, `closeCustomDialog dialogId = ${dialogId}`);
      const uiPromptAction = CommonUtils.getUiContext().getPromptAction();
      let info: PromptActionInfo | undefined = undefined
      if (dialogId) {
        info = getPromptActionInfoByDialogId(dialogId)
      } else {
        info = promptActionInfos.length > 0 ? promptActionInfos[promptActionInfos.length - 1] : undefined
      }
      if (!info) {
        hilog.debug(DOMAIN, TAG, `closeCustomDialog ${dialogId} is not found`);
        return;
      }
      // 发起关闭即同步摘除登记：existsCustomDialog/openCustomDialog 守卫立刻一致，
      // 否则关闭动画期间旧登记仍"存活"，紧跟的新 showLoading 会走 updateDialog
      // 刷新到正在消失的弹窗上（HUD 永久丢失，实测还原期无任何提示）
      PromptActionUtils.removeDialogInfo(info.dialogId, info.componentContent);
      // 等待打开完成后再关闭：快任务（小文件下载）中 close 可能先于 open 完成到达，
      // 双通道 close 均会失败且异常被上层吞掉，弹窗随后完成打开将永久悬挂
      await info.openPromise.catch(() => {});
      // 注册表通道关闭：与 openCustomDialog 配对，可到达实际渲染的弹窗；
      // 对"已关闭"弹窗报 103303 属预期幂等，吞掉即可
      try {
        await uiPromptAction.closeCustomDialog(info.componentContent);
      } catch (error) {
        hilog.debug(DOMAIN, TAG, `closeCustomDialog skipped, dialogId: ${dialogId}, error = ${JSON.stringify(error)}`);
      }
    } catch (error) {
      hilog.info(DOMAIN, TAG, `closeCustomDialog dialogId: ${dialogId}, error = ${JSON.stringify(error)}`);
      return Promise.reject(error);
    }
  }

  /**
   * 刷新自定义弹窗
   */
  static updateCustomDialog<T extends PromptActionBean>(params: T) {
    let promptActionInfo: PromptActionInfo | undefined = getPromptActionInfoByDialogId(params.dialogId)
    if (promptActionInfo) {
      promptActionInfo.componentContent.update(params)
    }
  }

  /**
   * 是否存在自定义弹窗
   */
  static existsCustomDialog(dialogId: string): boolean {
    let info = getPromptActionInfoByDialogId(dialogId)
    return info != undefined
  }

  /**
   * 移除弹窗信息
   * @param dialogId 逻辑弹窗 ID
   * @param componentContent 可选：仅移除该内容实例对应的登记（防旧实例延迟回调误删新实例）
   */
  private static removeDialogInfo(dialogId?: string, componentContent?: ComponentContent<object>) {
    if (!dialogId) {
      return;
    }
    const index = componentContent !== undefined
      ? promptActionInfos.findIndex(item => item.dialogId == dialogId && item.componentContent === componentContent)
      : promptActionInfos.findIndex(item => item.dialogId == dialogId)
    if (index >= 0) {
      promptActionInfos.splice(index, 1)
    }
  }
}