import { NavigationManager, ResourceManager } from '../../common/utils';
import { ImportWizardBridge } from '../../services/importExport/wizard/ImportWizardBridge';
import {
  ColumnMappingItem,
  ColumnMappingProfile,
  CsvMappingPreview,
  WizardMappingConflict,
  WizardValidationResult
} from '../../services/importExport/csvimport/CsvMappingModels';
import { CsvEncoding, CsvEncodingUtils } from '../../services/importExport/csvimport/CsvEncodingUtils';
import { CsvParser } from '../../services/importExport/csvimport/CsvParser';
import { CsvTargetField } from '../../services/importExport/csvimport/CsvImportModels';
import { IMPORT_WIZARD_TARGET_OPTIONS } from '../../components/importwizard/ImportWizardLabels';
import { ImportPreviewStepView } from '../../components/importwizard/ImportPreviewStepView';
import { ImportMappingStepView } from '../../components/importwizard/ImportMappingStepView';
import { ImportOptionsStepView } from '../../components/importwizard/ImportOptionsStepView';
import { ImportConfirmStepView } from '../../components/importwizard/ImportConfirmStepView';

/** 向导总步数（预览 → 映射 → 选项 → 确认） */
const WIZARD_STEP_COUNT = 4;

/** 编码下拉可选项（AUTO = 跟随自动检测结果） */
const ENCODING_OPTIONS: string[] = [CsvEncoding.AUTO, CsvEncoding.UTF8, CsvEncoding.GBK];

@Builder
export function ColumnMappingWizardBuilder(name: string, param: Object): void {
  NavDestination() {
    ColumnMappingWizard()
  }
  .title($r('app.string.import_wizard_title'))
  .backgroundColor($r('app.color.bg_primary'))
}

/**
 * CSV 列映射向导页（M2-4，§5.1 四步流程）
 * 由 ImportWizardBridge 在 CSV 未知来源（或强制预览）时推入：
 * Step1 预览（识别结果 + 表格式采样数据）→ Step2 逐列映射（目标下拉 + 自定义字段名）
 * → Step3 选项（导入目标分组）→ Step4 校验确认（冲突提示 + 映射明细）。
 * 页面持有状态与流程编排，四步内容拆分为独立视图组件
 * （ImportPreviewStepView / ImportMappingStepView / ImportOptionsStepView / ImportConfirmStepView，
 * 表格预览复用 CsvPreviewTableView），通过回调单向回传用户操作。
 * 标准标题栏（含返回键）+ Tabs 步骤条；底部操作栏悬浮（内容可穿透滚动）。
 * 确认后经 bridge.notifyComplete(profile) 回传；取消/页面销毁 notifyCancelled 兜底防挂起。
 */
@Component
struct ColumnMappingWizard {
  private navPathStack: NavPathStack | null = NavigationManager.getInstance().getNavPathStack();
  private bridge: ImportWizardBridge = ImportWizardBridge.getInstance();
  @State hasPreview: boolean = false;
  @State step: number = 0;
  @State headers: string[] = [];
  @State sampleRows: string[][] = [];
  @State items: ColumnMappingItem[] = [];
  @State targetGroupName: string = '';
  @State detectedFormatName: string = '';
  @State totalRowEstimate: number = 0;
  @State selectedEncoding: string = CsvEncoding.AUTO;
  @State detectedEncoding: string = '';

  aboutToAppear(): void {
    const preview: CsvMappingPreview | null = this.bridge.getPendingPreview();
    if (preview === null) {
      this.hasPreview = false;
      return;
    }
    this.hasPreview = true;
    this.headers = preview.headers;
    this.sampleRows = preview.sampleRows;
    this.items = preview.suggestedItems;
    this.detectedFormatName = preview.detectedFormatName;
    this.totalRowEstimate = preview.totalRowEstimate;
    this.detectedEncoding = preview.detectedEncoding;
    this.selectedEncoding = CsvEncoding.AUTO;
  }

  aboutToDisappear(): void {
    // 兜底：页面销毁而未提交结果时取消挂起请求，防止桥 Promise 永久挂起（无 pending 时为空操作）
    this.bridge.notifyCancelled();
  }

  /**
   * 构建当前确认后的映射档案
   */
  private buildProfile(): ColumnMappingProfile {
    return new ColumnMappingProfile(this.items, this.targetGroupName.trim(), this.selectedEncoding);
  }

  /**
   * 校验结果（Step4 展示与按钮可用性）
   */
  private validateProfile(): WizardValidationResult {
    return this.buildProfile().validate();
  }

  /**
   * 冲突展示文案：目标（列1、列2）
   */
  private formatConflictLabel(conflict: WizardMappingConflict): string {
    return `${conflict.targetLabel} (${conflict.columnNames.join(', ')})`;
  }

  /**
   * Step4 汇总文案：已映射 X / 共 Y 列
   */
  private buildSummaryText(): string {
    let mappedCount = 0;
    for (const item of this.items) {
      if (item.targetField !== CsvTargetField.SKIP) {
        mappedCount++;
      }
    }
    return ResourceManager.getString($r('app.string.import_wizard_mapped_summary'), mappedCount, this.items.length);
  }

  /**
   * Step4 冲突提示文案列表（预格式化，视图纯展示）
   */
  private buildConflictTexts(): string[] {
    const conflicts = this.validateProfile().conflicts;
    const texts: string[] = [];
    for (const conflict of conflicts) {
      texts.push(ResourceManager.getString(
        $r('app.string.import_wizard_conflict_warning'),
        this.formatConflictLabel(conflict)
      ));
    }
    return texts;
  }

  private onTargetSelected(columnIndex: number, selectedIndex: number): void {
    const target: CsvTargetField = IMPORT_WIZARD_TARGET_OPTIONS[selectedIndex];
    const next: ColumnMappingItem[] = [];
    for (const item of this.items) {
      if (item.sourceColumnIndex === columnIndex) {
        next.push(new ColumnMappingItem(item.sourceColumnIndex, item.sourceColumnName, target, item.customFieldName));
      } else {
        next.push(item);
      }
    }
    this.items = next;
  }

  private onCustomNameChanged(columnIndex: number, name: string): void {
    const next: ColumnMappingItem[] = [];
    for (const item of this.items) {
      if (item.sourceColumnIndex === columnIndex) {
        next.push(new ColumnMappingItem(item.sourceColumnIndex, item.sourceColumnName, item.targetField, name));
      } else {
        next.push(item);
      }
    }
    this.items = next;
  }

  /**
   * 编码下拉当前选中索引
   */
  private encodingOptionIndex(): number {
    const index = ENCODING_OPTIONS.indexOf(this.selectedEncoding);
    return index >= 0 ? index : 0;
  }

  /**
   * 编码下拉选项文案：AUTO 显示「自动（检测结果）」，其余显示编码名
   */
  private encodingOptionLabel(encoding: string): string {
    if (encoding === CsvEncoding.UTF8) {
      return 'UTF-8';
    }
    if (encoding === CsvEncoding.GBK) {
      return 'GBK';
    }
    const autoLabel = ResourceManager.getString($r('app.string.import_wizard_encoding_auto'));
    if (this.detectedEncoding === CsvEncoding.GBK) {
      return `${autoLabel}（GBK）`;
    }
    if (this.detectedEncoding === CsvEncoding.UTF8) {
      return `${autoLabel}（UTF-8）`;
    }
    return autoLabel;
  }

  private buildEncodingOptions(): SelectOption[] {
    const options: SelectOption[] = [];
    for (const encoding of ENCODING_OPTIONS) {
      options.push({ value: this.encodingOptionLabel(encoding) });
    }
    return options;
  }

  private onEncodingSelected(index: number): void {
    const encoding = ENCODING_OPTIONS[index];
    if (encoding === this.selectedEncoding) {
      return;
    }
    this.selectedEncoding = encoding;
    this.reparseWithEncoding(encoding);
  }

  /**
   * 切换编码后重新解码解析并刷新预览（表头/采样/建议映射随新编码重建）
   */
  private reparseWithEncoding(encoding: string): void {
    const preview: CsvMappingPreview | null = this.bridge.getPendingPreview();
    if (preview === null || preview.sourceContent.byteLength === 0) {
      return;
    }
    const effective = encoding !== CsvEncoding.AUTO ? encoding : preview.detectedEncoding;
    if (effective === '') {
      return;
    }
    const text = CsvEncodingUtils.decode(new Uint8Array(preview.sourceContent), effective);
    const reparsed = new CsvParser().parse(text);
    if (reparsed.rows.length === 0) {
      return;
    }
    const rebuilt = ImportWizardBridge.buildPreview(
      reparsed.rows,
      preview.detectedFormatName,
      preview.sourceContent,
      preview.detectedEncoding
    );
    this.headers = rebuilt.headers;
    this.sampleRows = rebuilt.sampleRows;
    this.items = rebuilt.suggestedItems;
    this.totalRowEstimate = rebuilt.totalRowEstimate;
  }

  private goToStep(step: number): void {
    if (step >= 0 && step < WIZARD_STEP_COUNT) {
      this.step = step;
    }
  }

  private submit(): void {
    this.bridge.notifyComplete(this.buildProfile());
    this.navPathStack?.pop();
  }

  private cancelWizard(): void {
    this.bridge.notifyCancelled();
    this.navPathStack?.pop();
  }

  @Builder
  private bottomBar() {
    // 悬浮底栏（DatabaseView MoveModeBar 布局）：Stack alignContent Bottom 定位，内容可穿透滚动
    Row({ space: 12 }) {
      Button(ResourceManager.getString($r('app.string.import_wizard_cancel_button')), { type: ButtonType.Normal })
        .height(40)
        .borderRadius(20)
        .layoutWeight(1)
        .backgroundColor($r('app.color.card_bg'))
        .fontColor($r('app.color.text_primary'))
        .onClick(() => {
          this.cancelWizard();
        })

      if (this.step > 0) {
        Button(ResourceManager.getString($r('app.string.import_wizard_prev_button')), { type: ButtonType.Normal })
          .height(40)
          .borderRadius(20)
          .layoutWeight(1)
          .backgroundColor($r('app.color.card_bg'))
          .fontColor($r('app.color.text_primary'))
          .onClick(() => {
            this.goToStep(this.step - 1);
          })
      }

      if (this.step < WIZARD_STEP_COUNT - 1) {
        Button(ResourceManager.getString($r('app.string.import_wizard_next_button')), { type: ButtonType.Normal })
          .height(40)
          .borderRadius(20)
          .layoutWeight(1)
          .backgroundColor($r('app.color.button_bg_blue'))
          .fontColor($r('app.color.button_text_blue'))
          .onClick(() => {
            this.goToStep(this.step + 1);
          })
      } else {
        Button(ResourceManager.getString($r('app.string.import_wizard_confirm_button')), { type: ButtonType.Normal })
          .height(40)
          .borderRadius(20)
          .layoutWeight(1)
          .backgroundColor($r('app.color.button_bg_blue'))
          .fontColor($r('app.color.button_text_blue'))
          .enabled(this.validateProfile().isValid)
          .onClick(() => {
            this.submit();
          })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 0 })
  }

  build() {
    // alignContent: Bottom——悬浮底栏（未定位子节点）自动贴容器底部，内容可穿透滚动（同 DatabaseView）
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        if (!this.hasPreview) {
          Column() {
            Text(ResourceManager.getString($r('app.string.import_wizard_no_pending_request')))
              .fontSize(15)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
        } else {
          Tabs({ index: this.step, barPosition: BarPosition.Start }) {
            TabContent() {
              ImportPreviewStepView({
                totalRowEstimate: this.totalRowEstimate,
                headers: this.headers,
                sampleRows: this.sampleRows,
                encodingOptions: this.buildEncodingOptions(),
                encodingSelectedIndex: this.encodingOptionIndex(),
                encodingValue: this.encodingOptionLabel(this.selectedEncoding),
                onEncodingSelected: (index: number): void => {
                  this.onEncodingSelected(index);
                }
              })
            }
            .tabBar(new SubTabBarStyle(ResourceManager.getString($r('app.string.import_wizard_step_preview'))))
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

            TabContent() {
              ImportMappingStepView({
                items: this.items,
                onTargetSelected: (columnIndex: number, selectedIndex: number): void => {
                  this.onTargetSelected(columnIndex, selectedIndex);
                },
                onCustomNameChanged: (columnIndex: number, name: string): void => {
                  this.onCustomNameChanged(columnIndex, name);
                }
              })
            }
            .tabBar(new SubTabBarStyle(ResourceManager.getString($r('app.string.import_wizard_step_mapping'))))
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

            TabContent() {
              ImportOptionsStepView({
                targetGroupName: this.targetGroupName,
                onTargetGroupNameChanged: (value: string): void => {
                  this.targetGroupName = value;
                }
              })
            }
            .tabBar(new SubTabBarStyle(ResourceManager.getString($r('app.string.import_wizard_step_options'))))
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

            TabContent() {
              ImportConfirmStepView({
                summaryText: this.buildSummaryText(),
                items: this.items,
                conflictTexts: this.buildConflictTexts()
              })
            }
            .tabBar(new SubTabBarStyle(ResourceManager.getString($r('app.string.import_wizard_step_confirm'))))
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
          }
          .onChange((index: number) => {
            this.step = index;
          })
          .layoutWeight(1)
          .width('100%')
        }
      }
      .width('100%')
      .height('100%')
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])

      if (this.hasPreview) {
        this.bottomBar()
      }
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .backgroundColor($r('app.color.bg_primary'))
  }
}
