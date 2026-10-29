import { SelectionModeBar } from './SelectionModeBar';
import { Kdbx } from 'kdbxweb';
import { KdbxUtils, ResourceManager } from '../common/utils';
import KdbxSaveService from '../services/kdbx/KdbxSaveService';
import { ToastSaveDatabaseCallback } from '../workers/callback/ToastSaveDatabaseCallback';

/**
 * 历史记录条目视图模型：
 * lastModTime 为历史条目稳定标识（tombstone/合并 CRDT 均以此为准），勾选与删除一律按它匹配，
 * 不依赖 entry.history 的数组位置（库实例保存/合并替换、KeePass 桌面版文件顺序差异都会使位置失效）；
 * index 仅用于「版本 N」展示标签
 */
export interface EntryHistoryView {
  index: number;
  lastModTime: number;
  date: string;
}

/**
 * EntryHistoryTab 对外控制器：
 * 页面标题栏的「管理/全选」图标持有本控制器驱动组件，实现图标在页面、逻辑在组件
 */
export interface EntryHistoryTabController {
  /** 顶部管理/全选图标点击：未进入选择模式 → 进入；已进入 → 全选 ⇄ 取消全选 */
  onManageIconClick: () => void;
  /** 退出选择模式（切换到其他 Tab 等场景由页面调用，恢复标题与图标非选择状态） */
  exitSelectMode: () => void;
}

/**
 * EntryView「历史记录」Tab 内容组件：
 * 批量删除相关状态与逻辑（选择模式、勾选、全选、确认、执行删除）全部内聚于此；
 * 普通模式点击条目查看历史详情；长按条目进入选择模式；
 * 页面标题栏图标经 controller 进入选择模式/全选，标题计数经 onSelectModeChanged 通知页面
 */
@Component
export struct EntryHistoryTab {
  /** 历史记录列表（倒序，最新在前；页面加载后整体替换） */
  @Prop historyEntries: EntryHistoryView[] = [];
  /** 是否处于批量选择模式（组件内部状态） */
  @State isSelectMode: boolean = false;
  /** 已选历史条目的 lastModTime 集合（稳定标识，与数组位置解耦；数组整体替换赋值触发刷新） */
  @State selectedHistoryTimes: Array<number> = [];
  /** 条目定位参数（执行批量删除时重新解析条目） */
  entryId: string = '';
  groupId: string = '';
  /** 实时获取数据库（保存合并等场景会替换库实例，不能以普通属性快照传入） */
  resolveDatabase: () => Kdbx | null = (): Kdbx | null => null;
  /** controller 就绪回调：页面在 aboutToAppear 前后持有并用于标题栏图标点击 */
  onControllerReady: (controller: EntryHistoryTabController) => void = () => {
  };
  /** 选择模式/选中数量/是否全选变化通知（页面据此切换标题文案与全选图标形态） */
  onSelectModeChanged: (isSelectMode: boolean, selectedCount: number, isAllSelected: boolean) => void = () => {
  };
  /** 点击历史条目查看详情（普通模式，页面负责导航） */
  onViewDetail: (index: number) => void = (index: number) => {
  };
  /** 批量删除执行完成回调（页面刷新条目与历史列表） */
  onHistoryDeleted: () => void = () => {
  };

  aboutToAppear(): void {
    const controller: EntryHistoryTabController = {
      onManageIconClick: () => {
        this.onManageIconClick();
      },
      exitSelectMode: () => {
        this.exitSelectMode();
      }
    };
    this.onControllerReady(controller);
  }

  /**
   * 选择模式切换动画参数（进入/退出选择模式、批量删除条目时经 animateTo 触发 TransitionEffect）
   */
  private readonly selectModeAnimParam: AnimateParam = { duration: 250, curve: Curve.EaseOut };

  /**
   * 进入选择模式（带动画：底部操作栏淡入、勾选框淡入）
   * @param lastModTime 可选的初始选中历史条目标识（长按进入时预选）
   */
  private enterSelectModeWithAnimation(lastModTime?: number): void {
    this.getUIContext().animateTo(this.selectModeAnimParam, () => {
      this.enterSelectMode(lastModTime);
    });
  }

  /**
   * 退出选择模式（带动画：底部操作栏淡出、标题恢复）
   */
  private exitSelectModeWithAnimation(): void {
    this.getUIContext().animateTo(this.selectModeAnimParam, () => {
      this.exitSelectMode();
    });
  }

  /**
   * 顶部管理/全选图标点击：
   * 未进入选择模式 → 进入选择模式；已进入 → 全选 ⇄ 取消全选
   */
  private onManageIconClick(): void {
    if (this.isSelectMode) {
      if (this.isAllSelected()) {
        this.deselectAll();
      } else {
        this.selectAll();
      }
    } else {
      this.enterSelectModeWithAnimation();
    }
  }

  /**
   * 切换历史记录勾选状态
   */
  private toggleSelection(lastModTime: number): void {
    if (this.selectedHistoryTimes.includes(lastModTime)) {
      this.selectedHistoryTimes = this.selectedHistoryTimes.filter((time: number): boolean => time !== lastModTime);
    } else {
      this.selectedHistoryTimes = this.selectedHistoryTimes.concat([lastModTime]);
    }
    this.notifySelectModeChanged();
  }

  /**
   * 进入选择模式
   * @param lastModTime 可选的初始选中历史条目标识（长按进入时预选）
   */
  private enterSelectMode(lastModTime?: number): void {
    this.selectedHistoryTimes = lastModTime !== undefined ? [lastModTime] : [];
    this.isSelectMode = true;
    this.notifySelectModeChanged();
  }

  /**
   * 退出选择模式
   */
  private exitSelectMode(): void {
    this.selectedHistoryTimes = [];
    this.isSelectMode = false;
    this.notifySelectModeChanged();
  }

  /**
   * 是否全选历史记录
   */
  private isAllSelected(): boolean {
    return this.historyEntries.length > 0 && this.selectedHistoryTimes.length === this.historyEntries.length;
  }

  /**
   * 全选历史记录
   */
  private selectAll(): void {
    this.selectedHistoryTimes = this.historyEntries.map((item: EntryHistoryView): number => item.lastModTime);
    this.notifySelectModeChanged();
  }

  /**
   * 取消全选历史记录
   */
  private deselectAll(): void {
    this.selectedHistoryTimes = [];
    this.notifySelectModeChanged();
  }

  /**
   * 通知页面选择模式、选中数量与全选状态变化
   */
  private notifySelectModeChanged(): void {
    this.onSelectModeChanged(this.isSelectMode, this.selectedHistoryTimes.length, this.isAllSelected());
  }

  /**
   * 确认批量删除历史记录
   */
  private confirmBatchDeleteHistory(): void {
    if (this.selectedHistoryTimes.length === 0) {
      return;
    }
    const count = this.selectedHistoryTimes.length;
    this.getUIContext().showAlertDialog({
      title: $r("app.string.dialog_confirm_title"),
      message: ResourceManager.getString($r('app.string.history_batch_delete_confirm_message'), count),
      primaryButton: {
        value: $r('app.string.cancel_button_text'),
        action: () => {
        }
      },
      secondaryButton: {
        value: $r("app.string.delete_button_text"),
        action: () => {
          this.executeBatchDeleteHistory();
        }
      }
    });
  }

  /**
   * 执行批量删除历史记录：
   * 按稳定标识 lastModTime 匹配选中项的实时位置，降序逐个 removeHistory
   * （必须走 removeHistory 以写入 tombstone，禁止直接清空 history 数组），
   * 随后清理孤儿附件 → 退出选择模式 → 通知页面刷新条目 → 保存数据库
   */
  private executeBatchDeleteHistory(): void {
    const database = this.resolveDatabase();
    if (!database) {
      return;
    }
    const entry = KdbxUtils.getEntry(database, this.groupId, this.entryId);
    if (!entry) {
      return;
    }

    // 按稳定标识 lastModTime 在当前 entry.history 中匹配选中项，
    // 收集实时位置索引（降序删除避免位移）；即使库实例被替换、数组被合并重排，仍删除所选快照
    const selectedTimes = this.selectedHistoryTimes;
    const indexes: number[] = [];
    for (let i = 0; i < entry.history.length; i++) {
      if (selectedTimes.includes(entry.history[i].lastModTime)) {
        indexes.push(i);
      }
    }
    if (indexes.length === 0) {
      return;
    }
    indexes.sort((a: number, b: number): number => b - a);
    indexes.forEach((index: number) => {
      entry.removeHistory(index);
    });

    // 删除历史后清理孤儿附件
    KdbxUtils.cleanupOrphanedBinaries(database);

    // 退出选择模式与页面刷新置于同一动画闭包：
    // 被删条目按 ListItem 的 TransitionEffect 淡出上移，底部操作栏淡出，标题恢复
    this.getUIContext().animateTo(this.selectModeAnimParam, () => {
      this.exitSelectMode();
      this.onHistoryDeleted();
    });

    // 保存数据库（原地刷新，不 pop 页面）
    KdbxSaveService.saveDatabaseFromUi(ToastSaveDatabaseCallback.wrap());
  }

  /**
   * 构建历史记录项：
   * 普通模式点击跳转详情；选择模式左侧勾选框 + 点击切换勾选；长按进入选择模式并预选
   */
  @Builder
  HistoryItem(item: EntryHistoryView) {
    Row() {
      // 批量选择模式下的勾选框
      if (this.isSelectMode) {
        Checkbox({ name: 'history_' + item.lastModTime })
          .select(this.selectedHistoryTimes.includes(item.lastModTime))
          .selectedColor($r('app.color.button_bg_blue'))
          .width(20)
          .height(20)
          .margin({ right: 12 })
          .onClick(() => {
            this.toggleSelection(item.lastModTime);
          })
      }

      // 左侧图标
      Image($r("app.media.ic_clock"))
        .width(40)
        .height(40)
        .margin({ right: 12 })
        .fillColor($r('app.color.text_primary'))

      // 中间内容区域
      Column() {
        // 版本号
        Text($r('app.string.history_version', item.index + 1))
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
          .textAlign(TextAlign.Start)
          .margin({ bottom: 4 })

        // 修改日期
        Text(item.date)
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .textAlign(TextAlign.Start)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      // 右侧箭头（选择模式下隐藏）
      if (!this.isSelectMode) {
        Image($r('app.media.ic_arrow_right'))
          .width(24)
          .height(24)
          .fillColor($r('app.color.text_secondary'))
      }
    }
    .width('100%')
    .backgroundColor($r("app.color.card_bg"))
    .borderRadius(8)
    .padding(12)
    .margin({ bottom: 8 })
    .onClick(() => {
      if (this.isSelectMode) {
        this.toggleSelection(item.lastModTime);
      } else {
        this.onViewDetail(item.index);
      }
    })
    .gesture(
      LongPressGesture()
        .onAction(() => {
          if (!this.isSelectMode) {
            this.enterSelectModeWithAnimation(item.lastModTime);
          }
        })
    )
  }

  build() {
    Column() {
      if (this.historyEntries.length > 0) {
        List() {
          ForEach(this.historyEntries, (item: EntryHistoryView) => {
            ListItem() {
              this.HistoryItem(item)
            }
            // 消失转场（批量删除时淡出上移，动画参数取自触发处的 animateTo）；
            // 出现侧为 IDENTITY：页面加载/刷新插入条目时不播动画
            .transition(
              TransitionEffect.asymmetric(
                TransitionEffect.IDENTITY,
                TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -16 }))
              )
            )
          }, (item: EntryHistoryView) => 'history_' + item.lastModTime)
          // 底部留白：选择模式下加高，保证最后一项能滚动到悬浮操作栏上方
          if (this.isSelectMode) {
            ListItem() {
            }
            .height(76)
          } else {
            ListItem() {
            }
            .height(40)
          }
        }
        .height('100%')
        .width('100%')
        .padding({
          left: 16,
          right: 16,
        })
        .layoutWeight(1)
        .backgroundColor($r('app.color.bg_primary'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
      } else {
        Column() {
          Image($r("app.media.ic_clock"))
            .width(80)
            .height(80)
            .fillColor($r('app.color.text_secondary'))
            .opacity(0.5)

          Text($r('app.string.no_history'))
            .fontSize(16)
            .fontColor($r('app.color.text_secondary'))
            .margin({ top: 16 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.bg_primary'))
      }

      // 批量选择模式下的底部操作栏（悬浮贴底，留 16vp 间隙避开手势指示条，与列表 76vp 底部留白对应）
      if (this.isSelectMode) {
        SelectionModeBar({
          showMove: false,
          hasSelection: this.selectedHistoryTimes.length > 0,
          onBatchMove: () => {
          },
          onBatchDelete: () => {
            this.confirmBatchDeleteHistory();
          },
          onCancel: () => {
            this.exitSelectModeWithAnimation();
          }
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
