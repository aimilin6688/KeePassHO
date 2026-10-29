import { ResourceManager } from '../../common/utils';
import { ColumnMappingItem } from '../../services/importExport/csvimport/CsvMappingModels';
import { CsvTargetField } from '../../services/importExport/csvimport/CsvImportModels';
import { IMPORT_WIZARD_FLOATING_BAR_RESERVED_HEIGHT, ImportWizardLabels } from './ImportWizardLabels';

/**
 * CSV 列映射向导 Step2 逐列映射视图：
 * 每个源列一行（源列名 + 目标字段下拉），目标为自定义字段时追加字段名输入框。
 * 选中与改名通过回调交由父页面更新映射项，保证单向数据流。
 */
@Component
export struct ImportMappingStepView {
  /** 全部源列映射项 */
  @Prop items: ColumnMappingItem[] = [];
  /** 目标字段选中回调（columnIndex = 源列下标，selectedIndex = 选项下标） */
  onTargetSelected: (columnIndex: number, selectedIndex: number) => void =
    (columnIndex: number, selectedIndex: number) => {
    };
  /** 自定义字段名变更回调 */
  onCustomNameChanged: (columnIndex: number, name: string) => void = (columnIndex: number, name: string) => {
  };

  build() {
    List({ space: 0 }) {
      ForEach(this.items, (item: ColumnMappingItem) => {
        ListItem() {
          Column({ space: 8 }) {
            Row() {
              Text(item.sourceColumnName)
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Select(ImportWizardLabels.targetSelectOptions())
                .selected(ImportWizardLabels.targetOptionIndex(item.targetField))
                .value(ImportWizardLabels.targetFieldLabel(item.targetField))
                .font({ size: 14 })
                .onSelect((index: number) => {
                  this.onTargetSelected(item.sourceColumnIndex, index);
                })
            }
            .width('100%')

            if (item.targetField === CsvTargetField.CUSTOM) {
              TextInput({
                text: item.customFieldName,
                placeholder: ResourceManager.getString($r('app.string.import_wizard_custom_field_name'))
              })
                .fontSize(14)
                .onChange((value: string) => {
                  this.onCustomNameChanged(item.sourceColumnIndex, value);
                })
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .border({ width: { bottom: 1 }, color: $r('app.color.divider') })
        }
      }, (item: ColumnMappingItem) => `${item.sourceColumnIndex}-${item.targetField}-${item.customFieldName}`)

      ListItem() {
        Column()
          .height(IMPORT_WIZARD_FLOATING_BAR_RESERVED_HEIGHT)
      }
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .backgroundColor($r('app.color.bg_primary'))
  }
}
