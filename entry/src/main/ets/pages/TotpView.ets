import { Kdbx, KdbxEntry, KdbxGroup } from 'kdbxweb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ClipboardUtils, CommonUtils, DateUtils, KdbxUtils, NavigationManager, StringUtils, WindowUtils } from '../common/utils';
import { FileService } from '../services/FileService';
import { TotpPreviewComponent } from '../components/TotpPreviewComponent';
import { common } from '@kit.AbilityKit';
import { SortMode } from '../common/constants';
import { UIUtils } from '@kit.ArkUI';
import { PageConstants } from '../common/constants/PageConstants';
import { EntryParam } from '../services/TypeDefined';
import { EventBus } from '../services/EventBus';
import { emitter } from '@kit.BasicServicesKit';

const DOMAIN = 0xFF00;
const TAG = 'TotpView';

// TotpView页面的Builder函数
@Builder
export function TotpViewBuilder(name: string, param: Object): void {
  NavDestination() {
    TotpView()
  }
  .backgroundColor($r('app.color.bg_primary'))
  .hideTitleBar(true)
}

@Component
export struct TotpView {
  private navPathStack: NavPathStack = NavigationManager.getInstance().getNavPathStackByRoot('TotpView')!;
  @State resultEntries: Array<KdbxEntry> = [];
  @State searchText: string = ''; // 搜索文本
  @State isSearching: boolean = false; // 是否处于搜索状态
  @State reloadVersion: number = 0; // 列表重载版本号，用于强制 ForEach 刷新条目内容
  @State indexerSelected: number = 0; // AlphabetIndexer 选中索引
  @State indexerValues: string[] = []; // 索引字母数组
  @State indexerMap: Map<string, number> = new Map(); // 字母到列表索引的映射
  private totpEntries: Array<KdbxEntry> = []; // 过滤后的条目列表
  // P3：dirty/loaded 标记——同一数据库且模型未变更时切回 TotpView 不再全树重扫
  private loadedDatabase: Kdbx | undefined = undefined; // 已加载 TOTP 条目的数据库实例
  private totpDirty: boolean = true; // 模型变更标记（更新/重载事件置位）
  private listScroller: Scroller = new Scroller(); // List 滚动控制器
  private navManager: NavigationManager = NavigationManager.getInstance();

  /**
   * 根页面变化监听器
   */
  private rootPageChangeListener = (rootPage: string): void => {
    hilog.info(DOMAIN, TAG, 'Root page changed to: %{public}s', rootPage);
    if (rootPage === 'TotpView') {
      // 切换到 TotpView 时加载 TOTP 条目
      const database = FileService.getDatabase();
      if (database) {
        hilog.info(DOMAIN, TAG, 'Database available, loading TOTP entries');
        this.loadTotpEntries();
      } else {
        hilog.warn(DOMAIN, TAG, 'Database not loaded');
      }
    }
  };

  /**
   * 数据库更新事件回调（条目保存/删除后触发）
   */
  private onDatabaseUpdate: Callback<emitter.EventData> = (): void => {
    hilog.info(DOMAIN, TAG, 'Receive database update event, reloading TOTP entries');
    this.totpDirty = true;
    this.loadTotpEntries();
  };

  /**
   * 数据库重新加载事件回调
   */
  private onDatabaseReload: Callback<emitter.EventData> = (): void => {
    hilog.info(DOMAIN, TAG, 'Receive database reload event, reloading TOTP entries');
    this.totpDirty = true;
    this.loadTotpEntries();
  };

  aboutToAppear(): void {
    hilog.info(DOMAIN, TAG, 'TotpView aboutToAppear, navPathStack size: %{public}d', this.navPathStack.size());
    // 注册根页面变化监听
    this.navManager.addRootPageChangeListener(this.rootPageChangeListener);
    // 监听数据库更新事件，条目编辑保存后刷新缓存列表
    EventBus.on(EventBus.DATABASE_UPDATE, this.onDatabaseUpdate);
    EventBus.on(EventBus.DATABASE_RELOAD, this.onDatabaseReload);
    // 尝试加载数据（如果数据库已打开）
    this.loadTotpEntries();
  }

  aboutToDisappear() {
    // 移除根页面变化监听
    this.navManager.removeRootPageChangeListener(this.rootPageChangeListener);
    // 取消监听数据库更新事件
    EventBus.off(EventBus.DATABASE_UPDATE, this.onDatabaseUpdate);
    EventBus.off(EventBus.DATABASE_RELOAD, this.onDatabaseReload);
  }

  onPageShow(): void {
    WindowUtils.onPageShow(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  private loadTotpEntries(): void {
    const kdbx = FileService.getDatabase();
    // P3：同库且模型未变更 → 免重扫（切回页面时命中）
    if (kdbx === this.loadedDatabase && !this.totpDirty) {
      hilog.debug(DOMAIN, TAG, 'TOTP entries already loaded and not dirty, skip reload');
      return;
    }
    this.totpDirty = false;
    this.loadedDatabase = kdbx;
    this.reloadVersion++;
    this.totpEntries = [];
    this.resultEntries = [];
    hilog.info(DOMAIN, TAG, 'loadTotpEntries: database is %{public}s', kdbx ? 'available' : 'null');
    if (!kdbx) {
      hilog.warn(DOMAIN, TAG, 'Database not loaded, cannot load TOTP entries');
      return;
    }
    // 递归收集所有含时间令牌的条目（兼容 otpauth URL、KeePass2、KeeOTP、KeeTrayTOTP 等格式）
    const totpEntries = this.collectTotpEntries(kdbx.getDefaultGroup(), kdbx);
    hilog.info(DOMAIN, TAG, 'Found %{public}d TOTP entries', totpEntries.length);

    // 按名称排序
    KdbxUtils.sortBy(totpEntries, SortMode.NAME);

    this.totpEntries.push(...totpEntries);
    this.resultEntries.push(...totpEntries);

    // 构建索引映射
    this.buildIndexerData();
  }

  /**
   * 递归收集分组中包含时间令牌（TOTP）的条目
   * 使用 KdbxUtils.getTotpUrl 兼容所有令牌格式，避免遗漏 KeeTrayTOTP、KeeOTP 等字段格式
   * @param group 分组
   * @param database 数据库对象（用于排除回收站）
   * @returns 包含时间令牌的条目列表
   */
  private collectTotpEntries(group: KdbxGroup | undefined, database: Kdbx): Array<KdbxEntry> {
    const result: Array<KdbxEntry> = [];
    if (!group) {
      return result;
    }
    for (const entry of group.entries) {
      if (!database.isInRecycleBin(entry) && KdbxUtils.getTotpUrl(entry).length > 0) {
        result.push(entry);
      }
    }
    for (const subGroup of group.groups) {
      result.push(...this.collectTotpEntries(subGroup, database));
    }
    return result;
  }

  /**
   * 构建索引数据
   */
  private buildIndexerData(): void {
    const indexer = KdbxUtils.buildIndexerData(UIUtils.getTarget(this.resultEntries));
    this.indexerValues = indexer.indexerValues;
    this.indexerMap = indexer.indexerMap;
  }

  /**
   * 显示搜索框
   */
  private showSearch() {
    this.isSearching = true;
    this.searchText = '';
  }

  /**
   * 执行搜索
   * @param value
   */
  private doSearch(value: string) {
    this.searchText = value;
    this.resultEntries.splice(0, this.resultEntries.length);
    // 清空重新添加
    if (!this.searchText || this.searchText.trim() === '') {
      this.resultEntries.push(...this.totpEntries);
    } else {
      this.resultEntries.push(...KdbxUtils.searchInEntries(this.totpEntries, this.searchText));
    }
    // 重新构建索引数据
    this.buildIndexerData();
    this.indexerSelected = 0;
  }

  build() {
    Stack() {
      Column() {
        // 顶部导航栏
        Row() {
          if (this.isSearching) {
            Column() {
              Row() {
                // 搜索框
                Search({ placeholder: $r('app.string.search_placeholder'), value: this.searchText })
                  .margin({ left: 16 })
                  .height(36)
                  .layoutWeight(1)
                  .flexShrink(1)
                  .searchIcon({
                    src: $r('sys.media.ohos_ic_public_search_filled')
                  })
                  .cancelButton({
                    style: CancelButtonStyle.CONSTANT,
                    icon: {
                      src: $r('sys.media.ohos_ic_public_cancel_filled')
                    },
                  })
                  .enterKeyType(EnterKeyType.Search)
                  .padding({ left: 10, right: 10 })
                  .onChange((value: string) => {
                    this.doSearch(value);
                  })
                  .onSubmit((value: string) => {
                    this.doSearch(value);
                  })
                Button($r('app.string.cancel_button_text'))
                  .width(70)
                  .height(36)
                  .fontSize(16)
                  .flexShrink(0)
                  .fontColor($r('app.color.text_primary'))
                  .backgroundColor($r("app.color.card_bg"))
                  .margin({ right: 16 })
                  .padding({ left: 5, right: 5 })
                  .onClick(() => {
                    this.isSearching = false;
                    this.doSearch('');
                  })
              }
              .width('100%')
            }
            .width('100%')
          } else {
            Image($r("app.media.ic_angle_left"))
              .width(28)
              .height(28)
              .margin({ left: 16 })
              .fillColor($r('app.color.text_primary'))
              .onClick(() => {
                // 返回到数据库视图
                NavigationManager.getInstance().navigateBackToRoot('DatabaseView');
              })
            Text($r("app.string.totp_title"))
              .fontSize(20)
              .fontWeight(FontWeight.Medium)
              .margin({ left: 16 })
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('55%')
            Blank()
            // 搜索按钮
            Image($r('app.media.ic_search'))
              .width(24)
              .height(24)
              .margin({ right: 16 })
              .onClick(() => {
                this.showSearch();
              })
          }
        }
        .width('100%')
        .height(40)

        // 数据库内容 - 使用 Stack 实现索引条悬浮
        Stack({ alignContent: Alignment.End }) {
          List({ space: 8, scroller: this.listScroller }) {
            if (!this.resultEntries || this.resultEntries.length == 0) {
              ListItem() {
                Column() {
                  Image($r('app.media.ic_empty'))
                    .width(100)
                    .height(100)
                    .margin({ bottom: 16 })
                    .fillColor(Color.Gray)
                  Text($r('app.string.no_recent_files'))
                    .fontSize(16)
                    .fontColor(Color.Gray)
                }
                .width('100%')
                .height('80%')
                .justifyContent(FlexAlign.Center)
              }
            } else {
              // 条目数据展示
              ForEach(this.resultEntries, (itemEntry: KdbxEntry) => {
                ListItem() {
                  Stack({ alignContent: Alignment.TopEnd }) {
                    Row() {
                      Image(DateUtils.isExpired(itemEntry.times.expires, itemEntry.times.expiryTime) ? $r('app.media.C45_Expired') :
                        KdbxUtils.getIcon(itemEntry.icon, itemEntry.customIcon, $r('app.media.ic_file')))
                        .width(36)
                        .height(36)
                        .margin({
                          left: 6,
                          right: 16,
                          top: 10,
                          bottom: 10
                        })
                        .borderRadius(4)
                      Column() {
                        Text(KdbxUtils.getFieldValueString(itemEntry.fields, KdbxUtils.FIELD_TITLE))
                          .fontSize(18)
                          .textAlign(TextAlign.Start)
                          .flexGrow(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .maxLines(1)
                          .fontColor(itemEntry.fgColor || $r('app.color.text_primary'))
                          .decoration({
                            type: (DateUtils.isExpired(itemEntry.times.expires, itemEntry.times.expiryTime) ? TextDecorationType.LineThrough :
                              TextDecorationType.None)
                          })
                        // TOTP 字段展示
                        ForEach(KdbxUtils.getTotpUrl(itemEntry), (totpUrl: string) => {
                          TotpPreviewComponent({
                            totpUrl: totpUrl, doClick: (value) => {
                              ClipboardUtils.copyAutoClear(value);
                              return false;
                            }
                          }).margin({ top: 6 })
                        });
                      }
                      .flexGrow(1)
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)

                      Image($r('app.media.ic_arrow_right'))
                        .width(28)
                        .height(28)
                        .margin({ right: 0 })
                        .fillColor(itemEntry.fgColor || $r('app.color.text_primary'))
                    }
                    .padding({ left: 2 })
                    .width('100%')

                    // 置顶标记
                    if (KdbxUtils.isPinned(itemEntry)) {
                      Polygon()
                        .points([[0, 0], [16, 0], [0, 16]])
                        .fill($r('app.color.button_bg_blue'))
                        .width(16)
                        .height(16)
                        .position({ x: 0, y: 0 })
                    }
                  }
                  .borderRadius(8)
                  .backgroundColor(itemEntry.bgColor || $r("app.color.card_bg"))
                  .padding({
                    left: 6,
                    right: 6,
                    top: 6,
                    bottom: 6
                  })
                  .onClick(() => {
                    // 在右侧内容区显示条目详情
                    const entryParam: EntryParam = {
                      entryId: itemEntry.uuid.id,
                      groupId: itemEntry.parentGroup?.uuid.id
                    };
                    this.navPathStack.pushPathByName(PageConstants.PAGE_ENTRY_VIEW, entryParam);
                  })
                }
              }, (item: KdbxEntry, index: number) => `${index}-${item.uuid.id}-${this.reloadVersion}`)
            }
          }
          .width('100%')
          .height('100%')
          .backgroundColor($r("app.color.bg_primary"))
          .padding({
            left: 12,
            right: 12,
            top: 4,
            bottom: 0
          })
          .scrollBar(BarState.Auto)
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
          // 索引条 - 悬浮在列表上方
          if (this.indexerValues.length > 0) {
            AlphabetIndexer({ arrayValue: this.indexerValues, selected: this.indexerSelected })
              .selectedColor($r('app.color.button_bg_blue'))
              .color($r('app.color.text_secondary'))
              .selectedBackgroundColor($r('app.color.bg_secondary'))
              .itemSize(20)
              .usingPopup(true)
              .popupColor($r('app.color.text_primary'))
              .popupBackground($r('app.color.card_bg'))
              .alignStyle(IndexerAlign.END, 12)
              .onSelect((index: number) => {
                this.indexerSelected = index;
                const letter = this.indexerValues[index];
                const listIndex = this.indexerMap.get(letter);
                if (listIndex !== undefined) {
                  this.listScroller.scrollToIndex(listIndex);
                }
              })
              .margin({ right: 8 })
              .height('70%')
          }
        }
        .width('100%')
        .layoutWeight(1)
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r("app.color.bg_primary"))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}