import { ResourceManager } from '../../common/utils';
import { IMPORT_WIZARD_FLOATING_BAR_RESERVED_HEIGHT } from './ImportWizardLabels';
import { CsvPreviewTableView } from './CsvPreviewTableView';

/**
 * CSV 列映射向导 Step1 预览视图：
 * 顶部总行数 + 编码选择，下方表格式采样数据（列多时横向滚动）。
 * 编码切换由父页面处理（重新解码解析并回传新预览数据）。
 */
@Component
export struct ImportPreviewStepView {
  /** 预估总行数 */
  @Prop totalRowEstimate: number = 0;
  /** 表头（透传表格视图） */
  @Prop headers: string[] = [];
  /** 采样数据行（透传表格视图） */
  @Prop sampleRows: string[][] = [];
  /** 编码下拉选项文案 */
  @Prop encodingOptions: SelectOption[] = [];
  /** 编码下拉当前选中索引 */
  @Prop encodingSelectedIndex: number = 0;
  /** 编码下拉当前展示文案 */
  @Prop encodingValue: string = '';
  /** 编码选中回调（index 对应选项列表下标） */
  onEncodingSelected: (index: number) => void = (index: number) => {
  };

  build() {
    Column() {
      Row() {
        Text(ResourceManager.getString($r('app.string.import_wizard_total_rows'), this.totalRowEstimate))
          .fontSize(13)
          .layoutWeight(1)
          .fontColor($r('app.color.text_secondary'))

        Select(this.encodingOptions)
          .selected(this.encodingSelectedIndex)
          .value(this.encodingValue)
          .font({ size: 14 })
          .onSelect((index: number) => {
            this.onEncodingSelected(index);
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 12 })

      Scroll() {
        Column() {
          CsvPreviewTableView({ headers: this.headers, sampleRows: this.sampleRows })
        }
        .width('100%')
        .padding({ bottom: IMPORT_WIZARD_FLOATING_BAR_RESERVED_HEIGHT })
      }
      .layoutWeight(1)
      .width('100%')
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
      .align(Alignment.TopStart)
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }
}
