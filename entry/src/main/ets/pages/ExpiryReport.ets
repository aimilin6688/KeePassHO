import { Kdbx, KdbxEntry } from 'kdbxweb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { KdbxUtils, NavigationManager, ResourceManager } from '../common/utils';
import { PageConstants } from '../common/constants/PageConstants';
import { FileService } from '../services/FileService';
import { EntryParam } from '../services/TypeDefined';
import { ExpiryRemindResult, ExpiryRemindService } from '../services/ExpiryRemindService';
import { SettingsService } from '../services/SettingsService';

const DOMAIN = 0xFF00;
const TAG = 'ExpiryReport';

/**
 * 到期报表行视图模型（渲染所需字段全部在构建期预计算，避免 build 内重复解析）
 */
class ExpiryReportRow {
  entry: KdbxEntry;
  title: string = '';
  username: string = '';
  /** 剩余天数：正数=N 天内到期，0=今天到期，负数=已过期 N 天 */
  remainingDays: number = 0;
  /** 剩余天数本地化文案（加载时预生成，避免 build 内格式化） */
  remainingText: string = '';
  /** 预计算：条目图标（已过期用占位图标，否则按条目图标解析） */
  icon: ResourceStr;
  /** 预计算：是否已过期（图标与标题删除线共用） */
  isExpired: boolean;
  /** 预计算：前景色（条目 fgColor 或默认主文本色，标题与箭头共用） */
  fgColor: ResourceColor;
  /** 预计算：卡片背景色（条目 bgColor 或默认卡片色） */
  bgColor: ResourceColor;

  constructor(entry: KdbxEntry, title: string, username: string, remainingDays: number, remainingText: string,
    icon: ResourceStr, isExpired: boolean, fgColor: ResourceColor, bgColor: ResourceColor) {
    this.entry = entry;
    this.title = title;
    this.username = username;
    this.remainingDays = remainingDays;
    this.remainingText = remainingText;
    this.icon = icon;
    this.isExpired = isExpired;
    this.fgColor = fgColor;
    this.bgColor = bgColor;
  }
}

/**
 * 到期报表列表数据源（LazyForEach 懒加载）：按需创建 ListItem，
 * 避免大列表 ForEach 一次性创建全部组件节点导致的加载缓慢与内存占用
 */
class ExpiryReportDataSource implements IDataSource {
  private listeners: Array<DataChangeListener> = [];
  private rows: Array<ExpiryReportRow> = [];

  totalCount(): number {
    return this.rows.length;
  }

  getData(index: number): ExpiryReportRow {
    return this.rows[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }

  /**
   * 整体替换数据并通知 LazyForEach 重建（键值不变的项复用已有组件）
   */
  reload(rows: Array<ExpiryReportRow>): void {
    this.rows = rows;
    for (const listener of this.listeners) {
      listener.onDataReloaded();
    }
  }
}

@Builder
export function ExpiryReportBuilder(name: string, param: Object): void {
  NavDestination() {
    ExpiryReport()
  }
  .backgroundColor($r('app.color.bg_primary'))
  .hideTitleBar(true)
}

/**
 * 到期报表页（M1 条目到期提醒）：解锁横幅「查看」进入，
 * 分「已过期 / 即将到期」两段展示，按剩余天数排序，支持搜索过滤，
 * 点击条目跳转条目详情。条目卡片样式与边距对齐 TotpView。
 *
 * 加载性能：首帧先渲染 loading（setTimeout 让出首帧），行数据分批构建、
 * 批间让出主线程避免长任务掉帧；渲染字段（图标/颜色/删除线）构建期预计算；
 * 搜索输入防抖，减少逐键全量过滤。
 */
@Component
struct ExpiryReport {
  private static readonly DAY_MS: number = 24 * 60 * 60 * 1000;
  /** 行构建分批大小：批间 setTimeout(0) 让出主线程渲染帧 */
  private static readonly ROW_BATCH_SIZE: number = 150;
  /** 搜索防抖间隔（毫秒） */
  private static readonly SEARCH_DEBOUNCE_MS: number = 200;
  private navPathStack: NavPathStack = NavigationManager.getInstance().getNavPathStack()!;
  @State isLoading: boolean = true;
  @State isSearching: boolean = false;
  @State searchText: string = '';
  /** 0=已过期 1=即将到期 */
  @State activeTab: number = 0;
  @State expiredRows: Array<ExpiryReportRow> = [];
  @State expiringRows: Array<ExpiryReportRow> = [];
  /** 列表懒加载数据源（LazyForEach 按需创建，实例保持稳定不复用重建） */
  private dataSource: ExpiryReportDataSource = new ExpiryReportDataSource();
  /** 当前过滤后可见行数（驱动空态判断） */
  @State visibleCount: number = 0;
  @State expiredTabText: string = '';
  @State expiringTabText: string = '';
  private remindDays: number = SettingsService.KEY_SECURITY_EXPIRE_REMIND_DAYS_DEFAULT;
  /** 加载令牌：递增使旧的分批加载作废，避免页面卸载/重复加载后旧批次写入 */
  private loadToken: number = 0;
  private searchDebounceId: number = -1;

  aboutToAppear(): void {
    this.loadReport();
  }

  onPageShow(): void {
    // 从条目编辑页返回时刷新数据
    this.loadReport();
  }

  aboutToDisappear(): void {
    // 作废未完成的分批加载与防抖任务
    this.loadToken++;
    if (this.searchDebounceId >= 0) {
      clearTimeout(this.searchDebounceId);
      this.searchDebounceId = -1;
    }
  }

  /**
   * 加载到期报表数据：先让首帧渲染 loading，再执行扫描与行构建
   */
  private loadReport(): void {
    const token: number = ++this.loadToken;
    this.isLoading = true;
    setTimeout((): void => {
      this.doLoad(token);
    }, 0);
  }

  private doLoad(token: number): void {
    if (token !== this.loadToken) {
      return;
    }
    try {
      const dbFileParam = FileService.getInstance().getDbFileParam();
      const database: Kdbx | null = dbFileParam.database ?? null;
      if (!database) {
        hilog.warn(DOMAIN, TAG, 'Database unavailable, pop back');
        this.navPathStack.pop();
        return;
      }
      this.remindDays = SettingsService.getExpireRemindDays();
      const result: ExpiryRemindResult = ExpiryRemindService.collectExpiringEntries(database, this.remindDays);
      const now: number = Date.now();
      const expiredRows: Array<ExpiryReportRow> = [];
      const expiringRows: Array<ExpiryReportRow> = [];
      this.buildRowsChunked(token, result.expiredEntries, expiredRows, true, 0, now, (): void => {
        this.buildRowsChunked(token, result.expiringEntries, expiringRows, false, 0, now, (): void => {
          expiredRows.sort((a: ExpiryReportRow, b: ExpiryReportRow): number => a.remainingDays - b.remainingDays);
          expiringRows.sort((a: ExpiryReportRow, b: ExpiryReportRow): number => a.remainingDays - b.remainingDays);
          this.expiredRows = expiredRows;
          this.expiringRows = expiringRows;
          this.expiredTabText = ResourceManager.getString($r('app.string.expiry_report_tab_expired'), expiredRows.length);
          this.expiringTabText = ResourceManager.getString($r('app.string.expiry_report_tab_expiring'), expiringRows.length);
          this.applyFilter();
          this.isLoading = false;
          hilog.info(DOMAIN, TAG, 'Expiry report loaded: expired=%{public}d, expiring=%{public}d',
            expiredRows.length, expiringRows.length);
        });
      });
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'Failed to load expiry report: %{public}s', `${error}`);
      this.isLoading = false;
    }
  }

  /**
   * 分批构建行视图模型：每批 ROW_BATCH_SIZE 条，批间让出主线程，避免大库一次构建造成 UI 卡顿
   */
  private buildRowsChunked(token: number, source: KdbxEntry[], target: Array<ExpiryReportRow>, expired: boolean,
    index: number, now: number, done: () => void): void {
    if (token !== this.loadToken) {
      return;
    }
    const end: number = Math.min(index + ExpiryReport.ROW_BATCH_SIZE, source.length);
    for (let i: number = index; i < end; i++) {
      target.push(ExpiryReport.buildRow(source[i], now));
    }
    if (end < source.length) {
      setTimeout((): void => {
        this.buildRowsChunked(token, source, target, expired, end, now, done);
      }, 0);
    } else {
      done();
    }
  }

  private static buildRow(entry: KdbxEntry, now: number): ExpiryReportRow {
    const title: string = KdbxUtils.getFieldValueString(entry.fields, KdbxUtils.FIELD_TITLE);
    const username: string = KdbxUtils.getFieldValueString(entry.fields, KdbxUtils.FIELD_USERNAME);
    const expiryTime: Date | undefined = entry.times.expiryTime;
    let remainingDays: number = 0;
    if (expiryTime) {
      remainingDays = Math.ceil((expiryTime.getTime() - now) / ExpiryReport.DAY_MS);
    }
    const isExpired: boolean = entry.times.expires === true && expiryTime !== undefined && expiryTime.getTime() <= now;
    let remainingText: string = '';
    if (isExpired) {
      remainingText = ResourceManager.getString($r('app.string.expiry_report_expired_days'), Math.max(1, -remainingDays));
    } else if (remainingDays <= 0) {
      remainingText = ResourceManager.getString($r('app.string.expiry_report_expires_today'));
    } else {
      remainingText = ResourceManager.getString($r('app.string.expiry_report_expiring_days'), remainingDays);
    }
    const icon: ResourceStr = isExpired ? $r('app.media.C45_Expired') :
      KdbxUtils.getIcon(entry.icon, entry.customIcon, $r('app.media.ic_file'));
    const fgColor: ResourceColor = entry.fgColor || $r('app.color.text_primary');
    const bgColor: ResourceColor = entry.bgColor || $r('app.color.card_bg');
    return new ExpiryReportRow(entry, title, username, remainingDays, remainingText, icon, isExpired, fgColor, bgColor);
  }

  /**
   * 按当前页签与搜索词过滤行，结果写入懒加载数据源（整体 reload，键值不变项复用组件）
   */
  private applyFilter(): void {
    const keyword: string = this.searchText.trim().toLowerCase();
    const source: Array<ExpiryReportRow> = this.activeTab === 0 ? this.expiredRows : this.expiringRows;
    let visible: Array<ExpiryReportRow>;
    if (keyword.length === 0) {
      visible = source;
    } else {
      visible = source.filter((row: ExpiryReportRow): boolean => {
        return row.title.toLowerCase().includes(keyword) || row.username.toLowerCase().includes(keyword);
      });
    }
    this.dataSource.reload(visible);
    this.visibleCount = visible.length;
  }

  /**
   * 搜索防抖：输入停顿后统一过滤，避免逐键全量过滤造成输入卡顿
   */
  private scheduleFilter(): void {
    if (this.searchDebounceId >= 0) {
      clearTimeout(this.searchDebounceId);
    }
    this.searchDebounceId = setTimeout((): void => {
      this.searchDebounceId = -1;
      this.applyFilter();
    }, ExpiryReport.SEARCH_DEBOUNCE_MS);
  }

  /**
   * 立即过滤（取消待执行的防抖任务）
   */
  private applyFilterNow(): void {
    if (this.searchDebounceId >= 0) {
      clearTimeout(this.searchDebounceId);
      this.searchDebounceId = -1;
    }
    this.applyFilter();
  }

  /**
   * 打开条目详情
   */
  private openEntry(row: ExpiryReportRow): void {
    const entryParam: EntryParam = { entryId: row.entry.uuid.id, groupId: row.entry.parentGroup?.uuid.id };
    this.navPathStack.pushPathByName(PageConstants.PAGE_ENTRY_VIEW, entryParam);
  }

  build() {
    Stack() {
      Column() {
        // 顶部导航栏：返回 + 标题 + 搜索（对齐 TotpView）
        Row() {
          if (this.isSearching) {
            Row() {
              Search({ placeholder: $r('app.string.expiry_report_search_hint'), value: this.searchText })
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
                  this.searchText = value;
                  this.scheduleFilter();
                })
              Button($r('app.string.cancel_button_text'))
                .width(70)
                .height(36)
                .fontSize(16)
                .flexShrink(0)
                .fontColor($r('app.color.text_primary'))
                .backgroundColor($r('app.color.card_bg'))
                .margin({ right: 16 })
                .padding({ left: 5, right: 5 })
                .onClick(() => {
                  this.isSearching = false;
                  this.searchText = '';
                  this.applyFilterNow();
                })
            }
            .width('100%')
          } else {
            Image($r('app.media.ic_angle_left'))
              .width(28)
              .height(28)
              .margin({ left: 16 })
              .fillColor($r('app.color.text_primary'))
              .onClick(() => {
                this.navPathStack.pop();
              })
            Text($r('app.string.expiry_report_title'))
              .fontSize(20)
              .fontWeight(FontWeight.Medium)
              .margin({ left: 16 })
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('55%')
            Blank()
            Image($r('app.media.ic_search'))
              .width(24)
              .height(24)
              .margin({ right: 16 })
              .onClick(() => {
                this.isSearching = true;
              })
          }
        }
        .width('100%')
        .height(40)

        // 分段切换：已过期 / 即将到期（边距对齐列表内容区）
        Row({ space: 8 }) {
          Text(this.expiredTabText)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.activeTab === 0 ? Color.White : $r('app.color.text_primary'))
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .height(36)
            .borderRadius(8)
            .backgroundColor(this.activeTab === 0 ? $r('app.color.button_bg_blue') : $r('app.color.bg_secondary'))
            .onClick(() => {
              this.activeTab = 0;
              this.applyFilterNow();
            })
          Text(this.expiringTabText)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.activeTab === 1 ? Color.White : $r('app.color.text_primary'))
            .textAlign(TextAlign.Center)
            .layoutWeight(1)
            .height(36)
            .borderRadius(8)
            .backgroundColor(this.activeTab === 1 ? $r('app.color.button_bg_blue') : $r('app.color.bg_secondary'))
            .onClick(() => {
              this.activeTab = 1;
              this.applyFilterNow();
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 4 })

        // 加载中 / 空态 / 列表
        if (this.isLoading) {
          Column() {
            LoadingProgress()
              .width(50)
              .height(50)
              .color($r('app.color.primary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.visibleCount === 0) {
          Column() {
            Image($r('app.media.ic_empty'))
              .width(100)
              .height(100)
              .margin({ bottom: 16 })
              .fillColor(Color.Gray)
            Text($r('app.string.expiry_report_empty'))
              .fontSize(16)
              .fontColor(Color.Gray)
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List({ space: 8 }) {
            LazyForEach(this.dataSource, (row: ExpiryReportRow) => {
              ListItem() {
                Stack({ alignContent: Alignment.TopEnd }) {
                  Row() {
                    Image(row.icon)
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
                      Text(row.title)
                        .fontSize(18)
                        .textAlign(TextAlign.Start)
                        .flexGrow(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .maxLines(1)
                        .fontColor(row.fgColor)
                        .decoration({
                          type: (row.isExpired ? TextDecorationType.LineThrough : TextDecorationType.None)
                        })
                      if (row.username.length > 0) {
                        Text(row.username)
                          .fontSize(12)
                          .fontColor($r('app.color.text_secondary'))
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .margin({ top: 2 })
                          .width('100%')
                      }
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    Text(row.remainingText)
                      .fontSize(12)
                      .fontColor(this.activeTab === 0 ? $r('app.color.error') : $r('app.color.warn'))
                      .margin({ right: 4 })

                    Image($r('app.media.ic_arrow_right'))
                      .width(28)
                      .height(28)
                      .fillColor(row.fgColor)
                  }
                  .padding({ left: 2 })
                  .width('100%')
                }
                .borderRadius(8)
                .backgroundColor(row.bgColor)
                .padding({
                  left: 6,
                  right: 6,
                  top: 6,
                  bottom: 6
                })
                .onClick(() => {
                  this.openEntry(row);
                })
              }
            }, (row: ExpiryReportRow) => row.entry.uuid.id)
          }
          .width('100%')
          .layoutWeight(1)
          .backgroundColor($r('app.color.bg_primary'))
          .cachedCount(5)
          .padding({
            left: 12,
            right: 12,
            top: 4,
            bottom: 0
          })
          .scrollBar(BarState.Auto)
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
        }
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_primary'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
