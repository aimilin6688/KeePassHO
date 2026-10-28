/**
 * 数据库导入区块组件
 * 结构：导入格式下拉 + 帮助入口图标 + 支持格式摘要副标题 + 半模态帮助面板
 * 从 SettingDatabase 页面拆分，导入执行与结果提示逻辑自包含
 */
import { CommonUtils, NavigationManager, ResourceManager } from '../common/utils';
import { PageConstants } from '../common/constants/PageConstants';
import {
  ImportExportViewModel,
  registerDefaultHandlers,
  FormatInfo,
  ImportFormatGroupInfo,
  ImportSubFormatInfo,
  ImportExportErrorCode
} from '../services/importExport';
import { LocationParam, LocationInfo, LocationMode } from '../services/beans/LocationParam';

@Component
export struct DatabaseImportSection {
  private navPathStack: NavPathStack = NavigationManager.getInstance().getNavPathStack()!;
  @State isLoading: boolean = false;
  @State importFormats: FormatInfo[] = [];

  // 导入格式提示（单一数据源 catalog，见 docs/import-format-hints-design.md）
  @State importCatalog: ImportFormatGroupInfo[] = [];
  @State csvSourceCount: number = 0;
  @State jsonSourceCount: number = 0;
  @State showImportFormatHelp: boolean = false;
  private jsonFormatNames: string[] = [];
  private selectedImportFormatId: string = '';

  private promptAction = this.getUIContext().getPromptAction();
  private viewModel: ImportExportViewModel = new ImportExportViewModel();

  aboutToAppear(): void {
    // 注册处理器（幂等）
    registerDefaultHandlers();

    // 获取支持的格式
    this.importFormats = this.viewModel.getImportFormatOptions();

    // 导入格式清单（帮助面板 + 副标题摘要 + JSON 失败引导共用）
    this.importCatalog = this.viewModel.getImportFormatCatalog();
    const csvGroup = this.findCatalogGroup('CSV');
    if (csvGroup !== null) {
      let knownCount = 0;
      for (const format of csvGroup.formats) {
        if (format.formatId !== 'GENERIC_CSV') {
          knownCount++;
        }
      }
      this.csvSourceCount = knownCount;
    }
    const jsonGroup = this.findCatalogGroup('JSON');
    if (jsonGroup !== null) {
      this.jsonSourceCount = jsonGroup.formats.length;
      this.jsonFormatNames = [];
      for (const format of jsonGroup.formats) {
        this.jsonFormatNames.push(format.formatName);
      }
    }
  }

  /** 按分组标识查 catalog 分组 */
  private findCatalogGroup(groupId: string): ImportFormatGroupInfo | null {
    for (const group of this.importCatalog) {
      if (group.groupId === groupId) {
        return group;
      }
    }
    return null;
  }

  // 导入数据库
  private startImport(formatId: string): void {
    this.selectedImportFormatId = formatId;
    const extensions = this.viewModel.getFileExtensions(formatId);

    LocationParam.of({
      mode: LocationMode.SELECT,
      fileSuffix: extensions,
      onLocation: (location: LocationInfo) => this.doImport(location)
    });
    this.navPathStack.pushPathByName(PageConstants.PAGE_SELECT_LOCATION, null);
  }

  private async doImport(location: LocationInfo): Promise<void> {
    this.isLoading = true;

    const success = await this.viewModel.executeImport(location);

    this.isLoading = false;

    if (success) {
      if (this.viewModel.lastImportFormatName !== '') {
        CommonUtils.showToast(ResourceManager.getString(
          $r('app.string.import_success_with_format'),
          this.viewModel.lastImportFormatName,
          this.viewModel.lastImportedCount
        ));
      } else {
        CommonUtils.showToast(ResourceManager.getString(
          $r('app.string.import_success_no_format'),
          this.viewModel.lastImportedCount
        ));
      }
      this.navPathStack.pop();
    } else if (this.isJsonUnsupportedError()) {
      this.showJsonUnsupportedDialog();
    } else {
      CommonUtils.showToast(this.viewModel.errorMessage);
    }
  }

  /** JSON 导入未识别结构（用户所选顶层格式 + 错误码联合判定，见设计文档 §4.3） */
  private isJsonUnsupportedError(): boolean {
    return this.selectedImportFormatId === 'JSON'
      && (this.viewModel.lastErrorCode === ImportExportErrorCode.INVALID_FILE_FORMAT
        || this.viewModel.lastErrorCode === ImportExportErrorCode.INVALID_JSON_FORMAT);
  }

  /** JSON 未识别引导弹窗：内嵌支持清单（格式名从 catalog 动态取，不硬编码） */
  private showJsonUnsupportedDialog(): void {
    const firstName = this.jsonFormatNames.length > 0 ? this.jsonFormatNames[0] : 'Bitwarden JSON';
    const secondName = this.jsonFormatNames.length > 1 ? this.jsonFormatNames[1] : 'Proton Pass JSON';
    this.promptAction.showDialog({
      title: ResourceManager.getString($r('app.string.import_json_unsupported_title')),
      message: ResourceManager.getString(
        $r('app.string.import_json_unsupported_message'),
        firstName,
        secondName
      ),
      buttons: [
        {
          text: ResourceManager.getString($r('app.string.import_json_unsupported_confirm')),
          color: $r('app.color.button_bg_blue')
        }
      ]
    }).catch((error: Error) => {
      CommonUtils.showToast(error?.message);
    });
  }

  /** 「支持的导入格式」帮助面板（半模态，数据全部来自 catalog，见设计文档 §4.1） */
  @Builder
  private importFormatHelpBuilder() {
    Scroll() {
      Column({ space: 12 }) {
        ForEach(this.importCatalog, (group: ImportFormatGroupInfo) => {
          Column({ space: 8 }) {
            Text(group.groupLabel)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
            Text(group.description)
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(group.formats, (format: ImportSubFormatInfo) => {
                Text(format.formatName)
                  .fontSize(13)
                  .fontColor($r('app.color.text_primary'))
                  .backgroundColor($r('app.color.bg_primary'))
                  .borderRadius(14)
                  .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                  .margin({ right: 8, bottom: 8 })
              }, (format: ImportSubFormatInfo) => format.formatId)
            }
            .width('100%')

            // 补充说明（通用 CSV 兜底条目）
            ForEach(group.formats, (format: ImportSubFormatInfo) => {
              if (format.note !== '') {
                Text(format.note)
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
                  .width('100%')
              }
            }, (format: ImportSubFormatInfo) => `note-${format.formatId}`)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .backgroundColor($r('app.color.card_bg'))
          .borderRadius(12)
          .padding(16)
        }, (group: ImportFormatGroupInfo) => group.groupId)
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .align(Alignment.TopStart)
    .backgroundColor($r('app.color.bg_primary'))
  }

  build() {
    Column() {
      Row() {
        Text($r("app.string.Settings_database_import"))
          .fontSize(16)
          .flexGrow(1)
        Image($r('app.media.ic_help_outline'))
          .width(18)
          .height(18)
          .fillColor($r('app.color.text_secondary'))
          .margin({ right: 8 })
          .onClick(() => {
            this.showImportFormatHelp = true;
          })
        Column() {
          Select(this.importFormats.map((f: FormatInfo): SelectOption => ({
            value: this.viewModel.displayImportFormatLabel(f.formatId)
          })))
            .value($r("app.string.please_select"))
            .font({ size: 16 })
            .selectedOptionFont({ size: 16 })
            .optionFont({ size: 16 })
            .backgroundColor($r("app.color.card_bg"))
            .onSelect(async (index: number) => {
              this.startImport(this.importFormats[index].formatId);
            })
            .padding({ right: 0 })
        }
        .width('60%')
        .alignItems(HorizontalAlign.End)
      }
      .width('100%')
      .padding({
        left: 16,
        right: 16,
        top: 9,
        bottom: 9
      })

      // 副标题：支持格式摘要（数量从 catalog 动态统计）
      Text(ResourceManager.getString(
        $r('app.string.import_entry_format_hint'),
        this.csvSourceCount,
        this.jsonSourceCount
      ))
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 12 })
    }
    .width('100%')
    .bindSheet($$this.showImportFormatHelp, this.importFormatHelpBuilder(), {
      title: { title: ResourceManager.getString($r('app.string.import_format_help_title')) },
      height: SheetSize.MEDIUM,
      dragBar: true,
      showClose: true
    })
  }
}
