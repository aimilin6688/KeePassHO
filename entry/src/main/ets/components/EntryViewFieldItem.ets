import { PromptAction } from '@kit.ArkUI';
import { KdbxUtils, FileUtils, ResourceManager, CommonUtils, FilenameUtils, StringUtils, ImageThumbUtils, ImageThumbnail } from '../common/utils';
import { KdbxEntry, KdbxFieldReference } from 'kdbxweb';
import { image } from '@kit.ImageKit';

import { Icons } from '../services/TypeDefined';
import { SettingsService } from '../services/SettingsService';
import { common } from '@kit.AbilityKit';
import { TotpPreviewComponent } from './TotpPreviewComponent';
import { ClipboardUtils } from '../common/utils/ClipboardUtils';
import { FileService } from '../services/FileService';
import { UIUtils } from '@kit.ArkUI';
import { ImageViewerDialog } from './ImageViewerDialog';
import { TotpQrDialog } from './TotpQrDialog';
import { TanService } from '../services/TanService';

/** 图片附件缩略图卡片高度（vp）：大图 Cover 裁切显示；原图不超过此高度的按原始尺寸 1:1 显示 */
const ATTACH_THUMB_CARD_HEIGHT: number = 160;

/**
 * 构建字段项
 */
@Observed
export class FieldView {
  key: string;
  value: string;
  isProtected: boolean;
  isCopy: boolean;
  showPlanText: boolean;
  isDownload: boolean;
  binaryFile?: ArrayBuffer | undefined;
  isTotp: boolean = false;
  otpValue: string = '';
  fileSizeStr: string = '';
  isImageFile: boolean = false;
  /** 图片附件缩略图（解码成功后赋值，@Observed 赋值即刷新行内展示） */
  thumbPixelMap?: image.PixelMap | undefined;
  /** 原始图片宽度（px）：小图（不超过缩略图卡片）按原始尺寸 1:1 显示，不放大 */
  thumbWidthPx: number = 0;
  /** 原始图片高度（px） */
  thumbHeightPx: number = 0;
  /** 缩略图解码已发起（防同一附件重复解码；磁盘引用内容未就绪时不置位） */
  thumbRequested: boolean = false;
  /** 值下方补充提示文本（如到期剩余天数），空串不渲染 */
  warningText: string = '';
  /** 提示文本颜色（已过期红 error / 临期橙 warn / 普通次级 text_secondary） */
  warningColor: ResourceColor = $r('app.color.warn');

  constructor(key: string, value: string, isProtected: boolean, isCopy: boolean,
    binaryFile?: ArrayBuffer, fileSize?: number) {
    this.key = key;
    this.value = value;
    this.isProtected = isProtected;
    this.isCopy = isCopy;
    this.showPlanText = !this.isProtected;
    // 磁盘引用附件：binaryFile 延迟异步回读，先用 fileSize 占位展示
    this.isDownload = binaryFile !== undefined || fileSize !== undefined;
    this.binaryFile = binaryFile;
    this.isImageFile = this.isDownload && FilenameUtils.isImage(key);
    if (binaryFile) {
      this.fileSizeStr = StringUtils.formatFileSize(binaryFile.byteLength);
    } else if (fileSize !== undefined) {
      this.fileSizeStr = StringUtils.formatFileSize(fileSize);
    }
    // TOTP类型
    if (KdbxUtils.isTotpUrl(value)) {
      this.isTotp = true;
      this.otpValue = value;
      // 同步读取"条目显示TOTP字段"设置，关闭时不再显示令牌明文
      this.showPlanText = SettingsService.getSync(SettingsService.KEY_SECURITY_ITEM_SHOW_TOTP,
        SettingsService.KEY_SECURITY_ITEM_SHOW_TOTP_DEFAULT);
    }
  }

  /**
   * 请求解码图片附件缩略图：
   * 内容未就绪（磁盘引用未回读）时不置位 thumbRequested，待内容回读后再次调用；
   * 解码失败静默回退（保持原行样式，整行点击仍可进全屏预览）
   */
  requestThumbnail(): void {
    if (!this.isImageFile || this.thumbRequested) {
      return;
    }
    const buffer = this.binaryFile;
    if (!buffer || buffer.byteLength <= 0) {
      return;
    }
    this.thumbRequested = true;
    ImageThumbUtils.decodeThumbnail(buffer).then((thumbnail: ImageThumbnail | undefined) => {
      if (thumbnail) {
        this.thumbPixelMap = thumbnail.pixelMap;
        this.thumbWidthPx = thumbnail.widthPx;
        this.thumbHeightPx = thumbnail.heightPx;
      }
    });
  }

  /**
   * 释放缩略图位图（字段列表重建/页面销毁时调用，防 PixelMap 原生内存泄漏）
   */
  releaseThumbnail(): void {
    if (this.thumbPixelMap) {
      const pixelMap = this.thumbPixelMap;
      this.thumbPixelMap = undefined;
      pixelMap.release().catch(() => {
        // 释放失败无需处理，交由系统回收
      });
    }
  }
}


@Component
export struct EntryViewFieldItem {
  @ObjectLink field: FieldView;
  @State entry: KdbxEntry | null = null;
  @State autoClearClipboardTime: number = SettingsService.KEY_SECURITY_CLEAR_PASTEBOARD_TIME_DEFAULT;
  @State isItemShowTotp: boolean = SettingsService.KEY_SECURITY_ITEM_SHOW_TOTP_DEFAULT;
  // TOTP 二维码明文分享（关闭时隐藏二维码导出入口）
  @State isTotpQrPlaintext: boolean = SettingsService.KEY_SECURITY_TOTP_QR_PLAINTEXT_DEFAULT;
  private promptAction: PromptAction = this.getUIContext().getPromptAction();
  private context = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private imageViewerDialogController: CustomDialogController = new CustomDialogController({
    builder: ImageViewerDialog({
      binaryFile: this.field?.binaryFile ?? null,
      binaryFileName: this.field?.key ?? '',
      // 磁盘引用附件异步回读：弹窗打开时才读取当前内容
      binaryFileProvider: () => this.field?.binaryFile ?? null
    }),
    alignment: DialogAlignment.Bottom,
    customStyle: true,
    autoCancel: true
  });
  // TOTP 二维码导出弹窗（otpValue 构造期固化，多 TOTP 条目每行独立）
  private totpQrDialogController: CustomDialogController = new CustomDialogController({
    builder: TotpQrDialog({
      otpAuthUrl: this.field?.otpValue ?? '',
      entryTitle: this.entry ? KdbxUtils.getFieldValueString(this.entry.fields, KdbxUtils.FIELD_TITLE) : ''
    }),
    alignment: DialogAlignment.Bottom,
    customStyle: true,
    autoCancel: true
  });

  aboutToAppear(): void {
    this.initSettings();
    // 监听排序方式变化
    SettingsService.registerObserver(this.initSettings);
  }

  aboutToDisappear(): void {
    SettingsService.unregisterObserver(this.initSettings);
  }

  /**
   * 初始化系统配置参数
   */
  private initSettings = (key?: string) => {
    // 自动清理剪切板时间
    if (!key || key === SettingsService.KEY_SECURITY_CLEAR_PASTEBOARD_TIME) {
      SettingsService.get(SettingsService.KEY_SECURITY_CLEAR_PASTEBOARD_TIME, this.autoClearClipboardTime, (value) => {
        this.autoClearClipboardTime = value;
      });
    }
    // 条目是否显示TOTP字段
    if (!key || key === SettingsService.KEY_SECURITY_ITEM_SHOW_TOTP) {
      this.isItemShowTotp = SettingsService.getSync(SettingsService.KEY_SECURITY_ITEM_SHOW_TOTP,
        SettingsService.KEY_SECURITY_ITEM_SHOW_TOTP_DEFAULT);
      // 同步到字段对象，保证数据与展示一致
      if (this.field && this.field.isTotp) {
        this.field.showPlanText = this.isItemShowTotp;
      }
    }
    // TOTP 二维码明文分享：关闭时隐藏二维码导出入口
    if (!key || key === SettingsService.KEY_SECURITY_TOTP_QR_PLAINTEXT) {
      this.isTotpQrPlaintext = SettingsService.getSync(SettingsService.KEY_SECURITY_TOTP_QR_PLAINTEXT,
        SettingsService.KEY_SECURITY_TOTP_QR_PLAINTEXT_DEFAULT);
    }
  }

  /**
   * 复制文本到剪贴板
   */
  private copyToClipboard(text: string) {
    ClipboardUtils.copy(KdbxFieldReference.resolveFieldRefsInText(text, FileService.getDatabase(), UIUtils.getTarget(this.entry) as KdbxEntry), this.autoClearClipboardTime);
    this.expireTanEntryAfterCopy();
  }

  /**
   * 复制 TAN 密码后按设置将条目置为过期（P2-4 M3，统一走 TanService）
   */
  private expireTanEntryAfterCopy(): void {
    const entry = this.entry;
    if (!entry || this.field.key !== KdbxUtils.FIELD_PASSWORD) {
      return;
    }
    TanService.expireTanEntryAfterCopy(entry);
  }

  /**
   * 获取字段对应的图标
   */
  private getFieldIcon(fieldView: FieldView): ResourceStr {
    if (fieldView.isDownload) {
      return $r("app.media.ic_color_paperclip");
    }
    if (fieldView.isTotp) {
      return $r("app.media.ic_color_totp");
    }
    const key = fieldView.key;
    switch (key) {
      case KdbxUtils.FIELD_TITLE:
        return $r("app.media.ic_color_title");
      case KdbxUtils.FIELD_USERNAME:
        return $r("app.media.ic_color_user");
      case KdbxUtils.FIELD_PASSWORD:
        return $r("app.media.ic_color_password");
      case KdbxUtils.FIELD_URL:
        return $r("app.media.ic_color_url");
      case KdbxUtils.FIELD_NOTES:
        return $r("app.media.ic_color_notes");
      case KdbxUtils.FIELD_TAGS:
        return $r("app.media.ic_color_tag");
      case KdbxUtils.GROUP_NAME:
        return this.getGroupIcon();
      case KdbxUtils.FIELD_CREATION_TIME:
        return $r("app.media.ic_color_clock");
      case KdbxUtils.FIELD_LASTMOD_TIME:
        return $r("app.media.ic_color_clock");
      case KdbxUtils.FIELD_EXPIRY_TIME:
        return $r("app.media.C45_Expired");
      default:
        return $r("app.media.ic_color_note");
    }
  }

  /**
   * 获取分组图标
   */
  private getGroupIcon(): ResourceStr {
    // 如果有自定义图标，返回自定义图标
    if (this.entry?.parentGroup) {
      let group = this.entry?.parentGroup;
      return KdbxUtils.getIcon(group.icon, group.customIcon, $r('app.media.ic_folder'));
    }
    // 否则返回默认分组图标
    return KdbxUtils.getIcon(Icons.Folder, undefined, $r('app.media.ic_folder'));
  }

  /**
   * 下载附件信息
   * @param fieldView
   */
  private downloadFile(fieldView: FieldView) {
    if (!fieldView.binaryFile || fieldView.binaryFile.byteLength <= 0) {
      CommonUtils.showToast({ message: $r("app.string.invalid_binary_file"), duration: 2000 });
      return;
    }
    FileUtils.saveLocalFile(fieldView.key, () => {
      return new Promise((resolve, reject) => {
        if (!fieldView.binaryFile) {
          return reject(ResourceManager.getString('app.string.invalid_binary_file'));
        }
        return resolve(fieldView.binaryFile);
      });
    });
  }

  build() {
    Row() {
      // 左侧图标
      Image(this.getFieldIcon(this.field))
        .width(36)
        .height(36)
        .margin({ right: 12 })
      // 中间内容区域
      Column() {
        // 左上角小标题显示标签提示信息（附件类型突出文件名）
        Text(KdbxUtils.getFieldName(this.field.key))
          .fontSize(this.field.isDownload ? 16 : 14)
          .fontColor(this.field.isDownload ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
          .width('100%')
          .textAlign(TextAlign.Start)
          .margin({ bottom: 4 })

        // 如果是Otp，则显示token码
        if (this.field.isTotp) {
          TotpPreviewComponent({
            isShow: this.isItemShowTotp,
            totpUrl: this.field.otpValue, onChange: (value) => {
              // 仅在允许显示时回写令牌，避免关闭后明文仍被复制
              if (this.isItemShowTotp) {
                this.field.value = value;
              }
            }
          })
            .width('100%')
        } else {
          // 左下角显示具体的值（附件类型优先显示文件大小，样式弱化）
          Text(this.field.isDownload && this.field.fileSizeStr ? this.field.fileSizeStr :
            (this.field.showPlanText ? this.field.value : '******'))
            .fontSize(this.field.isDownload ? 14 : 16)
            .fontColor(this.field.isDownload ? $r('app.color.text_secondary') : $r('app.color.text_primary'))
            .width('100%')
            .copyOption(this.field.showPlanText ? CopyOptions.LocalDevice : CopyOptions.None)
            .textAlign(TextAlign.Start)
            .enableDataDetector(this.field.isProtected ? false : true)
        }

        // 到期剩余天数提示（M2）：已过期红色 / 临期橙色 / 远期次级色
        if (this.field.warningText !== '') {
          Text(this.field.warningText)
            .fontSize(14)
            .fontColor(this.field.warningColor)
            .width('100%')
            .textAlign(TextAlign.Start)
            .margin({ top: 2 })
        }

        // 图片附件缩略图：直接展示图片内容，点击整行进全屏预览。
        // 小图（原图不超过缩略图卡片高度）按原始尺寸 1:1 显示，不放大；
        // 大图固定 160vp 卡片（Cover 裁切防多图撑爆页面）
        if (this.field.isImageFile && this.field.thumbPixelMap) {
          if (this.field.thumbWidthPx > 0 && this.field.thumbHeightPx > 0 &&
            this.field.thumbHeightPx <= this.getUIContext().vp2px(ATTACH_THUMB_CARD_HEIGHT)) {
            // 小图：原始尺寸显示（宽度超限时 constraintSize 兜底等比收缩）
            Image(this.field.thumbPixelMap)
              .objectFit(ImageFit.Contain)
              .width(this.getUIContext().px2vp(this.field.thumbWidthPx))
              .height(this.getUIContext().px2vp(this.field.thumbHeightPx))
              .constraintSize({ maxWidth: '100%' })
              .borderRadius(4)
              .margin({ top: 8 })
          } else {
            // 大图：160vp Cover 卡片
            Image(this.field.thumbPixelMap)
              .objectFit(ImageFit.Cover)
              .width('100%')
              .height(ATTACH_THUMB_CARD_HEIGHT)
              .borderRadius(8)
              .margin({ top: 8 })
          }
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      // 右侧显示眼镜图标
      if (this.field.value && this.field.isProtected) {
        Image(this.field.showPlanText ? $r('app.media.ic_eye_off') : $r('app.media.ic_eye'))
          .width(24)
          .height(24)
          .fillColor($r('app.color.text_primary'))
          .margin({ left: 8, right: 8 })
          .onClick((event) => {
            this.field.showPlanText = !this.field.showPlanText;
            return false;
          })
      }

      // 右侧TOTP二维码导出按钮（安全设置关闭明文分享时隐藏）
      if (this.field.isTotp && this.isTotpQrPlaintext) {
        Image($r('app.media.ic_qrcode'))
          .width(24)
          .height(24)
          .fillColor($r('app.color.text_primary'))
          .margin({ left: 8, right: 8 })
          .onClick((event) => {
            this.totpQrDialogController.open();
            return false;
          })
      }

      // 右侧复制按钮
      if (this.field.value && this.field.isCopy) {
        Image($r('app.media.ic_copy'))
          .width(24)
          .height(24)
          .fillColor($r('app.color.text_primary'))
          .onClick((event) => {
            this.copyToClipboard(this.field.value);
            return false;
          })
      }

      // 右侧下载按钮
      if (this.field.isDownload) {
        Image($r('app.media.ic_download'))
          .width(24)
          .height(24)
          .fillColor($r('app.color.text_primary'))
          .onClick((event) => {
            this.downloadFile(this.field);
            return false;
          })
      }
    }
    .width('100%')
    .backgroundColor($r("app.color.card_bg"))
    .borderRadius(8)
    .padding(12)
    .margin({ bottom: 8 })
    // 图片附件整行可点击预览
    .onClick(() => {
      if (this.field.isImageFile) {
        this.imageViewerDialogController.open();
      }
    })
  }
}
