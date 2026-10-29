import { ResourceManager, UIUtils, DialogWindowHelper } from '../common/utils';
import { KdbxUtils } from '../common/utils/KdbxUtils';
import { SettingsService } from '../services/SettingsService';

/**
 * TAN 批量添加向导（对齐 KeePass TanWizardForm）：
 * - TAN 文本：多行粘贴，按"字符集字面量之外的字符"切分为多个 TAN（逐字符匹配，无正则，免疫元字符注入）
 * - 字符集：字面量字符列表，默认 KeePass TanCharacters（展开的字面量），修改后持久化
 * - 连续编号：开关控制是否写 UserName 序号（对齐 KeePass "Number TANs" 复选框），起始序号 [0, 65535]
 * - 实时预览将创建的 TAN 数量
 */
@CustomDialog
export struct TanWizardDialog {
  @State tanText: string = '';
  @State charset: string = '';
  @State startIndexText: string = '1';
  @State numberTans: boolean = true;
  @State tanCount: number = 0;
  @State dialogWidth: string | number = '100%';

  controller: CustomDialogController
  private windowHelper: DialogWindowHelper = new DialogWindowHelper();
  onConfirm: (tans: Array<string>, numberTans: boolean, startIndex: number) => void = () => {
  }
  onCancel: () => void = () => {
  }

  aboutToAppear(): void {
    // 注册窗口大小变化监听
    this.windowHelper.register(this.getUIContext(), () => {
      this.updateDialogWidth();
    });
    this.updateDialogWidth();
    this.charset = SettingsService.getSync(SettingsService.KEY_SECURITY_TAN_CHARSET,
      SettingsService.KEY_SECURITY_TAN_CHARSET_DEFAULT);
    this.refreshPreview();
  }

  aboutToDisappear(): void {
    this.windowHelper.unregister();
  }

  /**
   * 更新弹框宽度
   */
  private updateDialogWidth(): void {
    const widthConfig = UIUtils.calculateDialogWidth(this.getUIContext(), this.windowHelper.windowWidth);
    this.dialogWidth = widthConfig.width;
  }

  /**
   * 按字符集解析 TAN 片段（字面量逐字符匹配，对齐 KeePass TanWizardForm.ParseTans）
   */
  private parseTans(): Array<string> {
    return KdbxUtils.splitTanText(this.tanText, this.charset.trim());
  }

  /**
   * 解析起始序号（对齐 KeePass 数值控件 [0, 65535] 边界；非法输入回退 0）
   */
  private parseStartIndex(): number {
    const parsed = parseInt(this.startIndexText, 10);
    if (isNaN(parsed) || parsed < 0) {
      return 0;
    }
    return Math.min(parsed, 65535);
  }

  /**
   * 预览/错误提示文案
   */
  private getPreviewText(): Resource | string {
    if (this.tanCount <= 0) {
      return $r('app.string.tan_wizard_empty_error');
    }
    if (this.numberTans) {
      return ResourceManager.getString($r('app.string.tan_wizard_preview'), this.tanCount, this.parseStartIndex());
    }
    return ResourceManager.getString($r('app.string.tan_wizard_preview_no_index'), this.tanCount);
  }

  /**
   * 刷新预览计数
   */
  private refreshPreview(): void {
    this.tanCount = this.parseTans().length;
  }

  build() {
    Column() {
      // 顶部标题栏
      Row() {
        Text($r('app.string.tan_wizard_title'))
          .fontSize(20)
          .fontWeight(FontWeight.Medium)

        Blank()

        Button() {
          Image($r('sys.media.ohos_ic_public_cancel_filled'))
            .width(24)
            .height(24)
            .fillColor('#666666')
        }
        .type(ButtonType.Circle)
        .backgroundColor('transparent')
        .onClick(() => {
          this.controller.close()
          if (this.onCancel) {
            this.onCancel()
          }
        })
      }
      .width('100%')
      .height(56)
      .padding({ left: 24, right: 16 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor($r("app.color.bg_primary"))
      .borderRadius({ topLeft: 16, topRight: 16 })

      // 输入区域
      Scroll() {
        Column() {
          // TAN 文本
          Column() {
            Text($r('app.string.tan_wizard_text_label'))
              .fontSize(14)
              .fontColor($r("app.color.text_secondary"))
              .width('100%')
              .margin({ bottom: 8 })
            TextArea({ placeholder: $r('app.string.tan_wizard_text_placeholder'), text: this.tanText })
              .width('100%')
              .height(120)
              .padding(12)
              .fontSize(16)
              .backgroundColor($r("app.color.card_bg"))
              .borderRadius(12)
              .onChange((value: string) => {
                this.tanText = value;
                this.refreshPreview();
              })
          }
          .width('100%')
          .margin({ bottom: 16 })

          // 字符集
          Column() {
            Text($r('app.string.tan_wizard_charset_label'))
              .fontSize(14)
              .fontColor($r("app.color.text_secondary"))
              .width('100%')
              .margin({ bottom: 8 })
            TextInput({ text: this.charset })
              .width('100%')
              .height(48)
              .padding({ left: 12, right: 12 })
              .fontSize(16)
              .backgroundColor($r("app.color.card_bg"))
              .borderRadius(12)
              .onChange((value: string) => {
                this.charset = value.trim();
                // 持久化字符集（对齐 KeePass OnFormClosed 写回 TanCharacters）
                SettingsService.put(SettingsService.KEY_SECURITY_TAN_CHARSET, this.charset).catch(() => {
                });
                this.refreshPreview();
              })
          }
          .width('100%')
          .margin({ bottom: 16 })

          // 连续编号开关 + 起始序号
          Column() {
            Row() {
              Text($r('app.string.tan_wizard_number_tans_label'))
                .fontSize(14)
                .fontColor($r("app.color.text_secondary"))
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.numberTans })
                .selectedColor('#007DFF')
                .switchPointColor('#FFFFFF')
                .onChange((isOn: boolean) => {
                  this.numberTans = isOn;
                })
            }
            .width('100%')

            Text($r('app.string.tan_wizard_start_index_label'))
              .fontSize(14)
              .fontColor($r("app.color.text_secondary"))
              .width('100%')
              .margin({ top: 12, bottom: 8 })
            TextInput({ text: this.startIndexText })
              .width('100%')
              .height(48)
              .padding({ left: 12, right: 12 })
              .fontSize(16)
              .backgroundColor($r("app.color.card_bg"))
              .borderRadius(12)
              .type(InputType.Number)
              .enabled(this.numberTans)
              .opacity(this.numberTans ? 1 : 0.4)
              .onChange((value: string) => {
                this.startIndexText = value.trim();
              })
          }
          .width('100%')

          // 预览 / 错误提示
          Text(this.getPreviewText())
            .fontSize(14)
            .fontColor(this.tanCount > 0 ? $r("app.color.text_secondary") : $r("app.color.error"))
            .width('100%')
            .margin({ top: 12 })
        }
        .width('100%')
        .padding({ left: 24, right: 24, top: 16 })
      }
      .layoutWeight(1)
      .constraintSize({ maxHeight: 360 })
      .scrollBar(BarState.Auto)
      .width('100%')
      .backgroundColor($r("app.color.bg_primary"))

      // 底部按钮
      Row() {
        Button($r('app.string.cancel_button_text'))
          .onClick(() => {
            this.controller.close()
            if (this.onCancel) {
              this.onCancel()
            }
          })
          .backgroundColor(Color.Gray)
          .fontColor(Color.White)
          .width('45%')
          .height(40)
          .borderRadius(20)

        Button($r("app.string.confirm_button_text"))
          .enabled(this.tanCount > 0)
          .onClick(() => {
            const tans = this.parseTans();
            if (tans.length === 0) {
              return;
            }
            this.controller.close()
            this.onConfirm(tans, this.numberTans, this.parseStartIndex())
          })
          .backgroundColor(this.tanCount > 0 ? $r("app.color.button_bg_blue") : $r("app.color.button_bg_disabled"))
          .fontColor($r('app.color.button_text'))
          .width('45%')
          .height(40)
          .borderRadius(20)
      }
      .width('100%')
      .padding({
        left: 24,
        right: 24,
        top: 16,
        bottom: 30
      })
      .justifyContent(FlexAlign.SpaceBetween)
      .backgroundColor($r("app.color.bg_primary"))
    }
    .width(this.dialogWidth)
    .backgroundColor($r("app.color.bg_primary"))
    .borderRadius(16)
    .shadow(ShadowStyle.OUTER_DEFAULT_MD)
  }
}
