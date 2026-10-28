/**
 * 数据库导出区块组件
 * 结构：导出格式下拉 + 导出执行与结果提示
 * 从 SettingDatabase 页面拆分，导出逻辑自包含
 */
import { CommonUtils, NavigationManager, ResourceManager } from '../common/utils';
import { PageConstants } from '../common/constants/PageConstants';
import { ImportExportViewModel, registerDefaultHandlers, FormatInfo } from '../services/importExport';
import { LocationParam, LocationInfo, LocationMode } from '../services/beans/LocationParam';

@Component
export struct DatabaseExportSection {
  private navPathStack: NavPathStack = NavigationManager.getInstance().getNavPathStack()!;
  @State isLoading: boolean = false;
  @State exportFormats: FormatInfo[] = [];
  private viewModel: ImportExportViewModel = new ImportExportViewModel();

  aboutToAppear(): void {
    // 注册处理器（幂等）
    registerDefaultHandlers();

    // 获取支持的格式
    this.exportFormats = this.viewModel.getExportFormatOptions();
  }

  // 导出数据库
  private startExport(formatId: string): void {
    const fileName = this.viewModel.getExportFileName(formatId);

    LocationParam.of({
      mode: LocationMode.SAVE,
      fileName: fileName,
      onLocation: (location: LocationInfo) => this.doExport(formatId, location)
    });
    this.navPathStack.pushPathByName(PageConstants.PAGE_SELECT_LOCATION, null);
  }

  private async doExport(formatId: string, location: LocationInfo): Promise<void> {
    this.isLoading = true;

    const success = await this.viewModel.executeExport(formatId, location);

    this.isLoading = false;

    if (success) {
      CommonUtils.showToast(ResourceManager.getString($r('app.string.export_success')));
      this.navPathStack.pop();
    } else {
      CommonUtils.showToast(this.viewModel.errorMessage);
    }
  }

  build() {
    Row() {
      Text($r("app.string.Settings_database_export"))
        .fontSize(16)
        .flexGrow(1)
      Blank()
      Column() {
        Select(this.exportFormats.map((f: FormatInfo): SelectOption => ({ value: f.formatName })))
          .value($r("app.string.please_select"))
          .font({ size: 16 })
          .selectedOptionFont({ size: 16 })
          .optionFont({ size: 16 })
          .backgroundColor($r("app.color.card_bg"))
          .onSelect(async (index: number) => {
            this.startExport(this.exportFormats[index].formatId);
          })
          .padding({ right: 0 })
      }
      .width('70%')
      .alignItems(HorizontalAlign.End)
    }
    .width('100%')
    .padding({
      left: 16,
      right: 16,
      top: 9,
      bottom: 9
    })
  }
}
