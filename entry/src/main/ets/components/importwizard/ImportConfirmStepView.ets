import { ResourceManager } from '../../common/utils';
import { ColumnMappingItem } from '../../services/importExport/csvimport/CsvMappingModels';
import { CsvTargetField } from '../../services/importExport/csvimport/CsvImportModels';
import { IMPORT_WIZARD_FLOATING_BAR_RESERVED_HEIGHT, ImportWizardLabels } from './ImportWizardLabels';

/**
 * CSV 列映射向导 Step4 确认视图：
 * 已映射列数汇总 → 映射明细（源列 → 目标字段，含跳过列）→ 冲突提示。
 * 汇总与冲突文案由父页面预格式化传入，视图保持纯展示。
 */
@Component
export struct ImportConfirmStepView {
  /** 已映射汇总文案（含列数） */
  @Prop summaryText: string = '';
  /** 全部源列映射项 */
  @Prop items: ColumnMappingItem[] = [];
  /** 冲突提示文案列表（已按冲突格式化） */
  @Prop conflictTexts: string[] = [];

  build() {
    Scroll() {
      Column() {
        Text(this.summaryText)
          .fontSize(14)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
          .padding(16)

        // 映射明细：源列 → 目标字段（含跳过列，完整呈现映射关系）
        Column() {
          ForEach(this.items, (item: ColumnMappingItem) => {
            Row() {
              Text(item.sourceColumnName)
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              Text('→')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
                .margin({ left: 8, right: 8 })
              Text(ImportWizardLabels.targetDisplayLabel(item))
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor(item.targetField === CsvTargetField.SKIP
                  ? $r('app.color.text_secondary')
                  : $r('app.color.text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 10, bottom: 10 })
            .border({ width: { bottom: 1 }, color: $r('app.color.divider') })
          }, (item: ColumnMappingItem) => `${item.sourceColumnIndex}-${item.targetField}-${item.customFieldName}`)
        }
        .width('100%')
        .backgroundColor($r('app.color.card_bg'))
        .borderRadius(12)
        .margin({ left: 12, right: 12 })
        .clip(true)

        ForEach(this.conflictTexts, (conflictText: string) => {
          Text(conflictText)
            .fontSize(13)
            .fontColor($r('app.color.warn'))
            .width('100%')
            .padding({ left: 16, right: 16, top: 8 })
        }, (conflictText: string) => conflictText)
      }
      .width('100%')
      .padding({ bottom: IMPORT_WIZARD_FLOATING_BAR_RESERVED_HEIGHT })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .align(Alignment.TopStart)
  }
}
