import { ResourceManager } from '../../common/utils';

/**
 * CSV 列映射向导 Step3 选项视图：导入目标分组名输入（空 = 根分组）。
 * 输入通过回调交由父页面持有，页面确认时写入映射档案。
 */
@Component
export struct ImportOptionsStepView {
  /** 导入目标分组名 */
  @Prop targetGroupName: string = '';
  /** 分组名变更回调 */
  onTargetGroupNameChanged: (value: string) => void = (value: string) => {
  };

  build() {
    Scroll() {
      Column({ space: 8 }) {
        Text(ResourceManager.getString($r('app.string.import_wizard_target_group_name')))
          .fontSize(14)
          .fontColor($r('app.color.text_primary'))
        TextInput({
          text: this.targetGroupName,
          placeholder: ResourceManager.getString($r('app.string.import_wizard_target_group_placeholder'))
        })
          .fontSize(14)
          .onChange((value: string) => {
            this.onTargetGroupNameChanged(value);
          })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding(16)
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .align(Alignment.TopStart)
  }
}
