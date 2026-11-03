import KdbxSaveService from '../services/kdbx/KdbxSaveService';
import { AddGroupDialog } from '../components/AddGroupDialog';
import { TanWizardDialog } from '../components/TanWizardDialog';
import { DatabaseShowParam, DbFileParam, EntryParam, Icons, MoveParam, TemplateEntryCreateParam } from '../services/TypeDefined';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { motion } from '@kit.MultimodalAwarenessKit';
import { ClipboardUtils, CommonUtils, DateUtils, KdbxUtils, NavigationManager, ResourceManager, ThemeManager, WindowUtils, StringUtils } from '../common/utils';
import { WindowService, WindowInfo } from '../common/utils/WindowService';
import { PageConstants } from '../common/constants/PageConstants';
import { NavigationConstants } from '../common/constants/NavigationConstants';
import { Kdbx, KdbxEntry, KdbxFieldReference, KdbxGroup, KdbxUuid } from 'kdbxweb';
import { FileService } from '../services/FileService';
import { LockScreenService } from '../services/LockScreenService';
import { SortMode } from '../common/constants/SortConstants';
import { SettingsService, BreadcrumbPosition } from '../services/SettingsService';
import { TanService } from '../services/TanService';
import { SupportService } from '../services/SupportService';
import { EventBus } from '../services/EventBus';
import KdbxLoadService from '../services/kdbx/KdbxLoadService';
import { LoadDatabase } from '../workers/DatabaseLoadWorkerParam';
import { LoadMessage, ProgressMessage, SuccessMessage } from '../workers/WorkerParam';
import { TotpPreviewComponent } from '../components/TotpPreviewComponent';
import { RecentFilesService } from '../services/RecentFilesService';
import { ToastSaveDatabaseCallback } from '../workers/callback/ToastSaveDatabaseCallback';
import { emitter } from '@kit.BasicServicesKit';
import display from '@ohos.display';
import { common } from '@kit.AbilityKit';
import { CacheConstants } from '../storage/cache/CacheConstants';
import { KdbxFileManager } from '../services/kdbx/KdbxFileManager';
import { FileInfo } from '../storage/IFileStorage';
import { TemplateSelectorDialog } from '../components/TemplateSelectorDialog';
import { DatabaseSwitcherSheet } from '../components/DatabaseSwitcherSheet';
import { ExpiryHintBar, ExpiryHintBarController } from '../components/ExpiryHintBar';
import { ChildDbHintBar, ChildDbHintBarController } from '../components/ChildDbHintBar';
import { BreadcrumbBar, NavigationPathItem } from '../components/BreadcrumbBar';
import { MoveModeBar } from '../components/MoveModeBar';
import { SelectionModeBar } from '../components/SelectionModeBar';
import { DraggableFabCluster } from '../components/DraggableFabCluster';
import { DatabaseRegistry } from '../services/kdbx/DatabaseRegistry';
import { ITemplate, isPresetTemplate, IPresetTemplate, IUserTemplate } from '../services/template/TemplateTypes';
import { UIUtils } from '@kit.ArkUI';
import window from '@ohos.window';

const DOMAIN = 0x0000;
const TAG = 'DatabaseView';

// DatabaseView页面的Builder函数
@Builder
export function DatabaseViewBuilder(name: string, param: Object): void {
  DatabaseView({ databaseShowParam: param as DatabaseShowParam })
}

/**
 * 下拉刷新早退探测：远端版本与内存基线一致（仅版本可信存储）时判定"无远端变更"。
 * 须在 setForceRefresh 之前调用：getInfoOrNull 会消费一次性的 force 标志；
 * 版本缺失/存储不支持/探测失败一律返回 false，交由正常刷新流程兜底
 */
async function probeRemoteUnchanged(): Promise<boolean> {
  const dbFileParam: DbFileParam = FileService.getDbFileParam();
  const baselineVersion: string | null = dbFileParam.version ?? null;
  if (!baselineVersion || !dbFileParam.database) {
    return false;
  }
  try {
    const fileManager: KdbxFileManager = new KdbxFileManager(dbFileParam.storageType, dbFileParam.storageConfig);
    if (!fileManager.supportsVersionFastPath()) {
      return false;
    }
    const info: FileInfo | null = await fileManager.getInfoOrNull(dbFileParam.filePath);
    const remoteVersion: string | null = info?.version ?? null;
    hilog.debug(DOMAIN, TAG, 'refresh early-exit probe: match=%{public}s', `${remoteVersion === baselineVersion}`);
    return remoteVersion !== null && remoteVersion === baselineVersion;
  } catch (error) {
    hilog.debug(DOMAIN, TAG, 'refresh early-exit probe failed: %{public}s', error?.message);
    return false;
  }
}

/**
 * DatabaseView 列表数据源（LazyForEach 按需加载）
 * 页面数据仍保存在 items/filteredItems，refreshList() 时整体替换并通知框架重建可见行
 */
class DbViewDataSource implements IDataSource {
  private listeners: DataChangeListener[] = [];
  private dataArray: Array<KdbxGroup | KdbxEntry> = [];

  totalCount(): number {
    return this.dataArray.length;
  }

  getData(index: number): Object {
    return this.dataArray[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const pos = this.listeners.indexOf(listener);
    if (pos >= 0) {
      this.listeners.splice(pos, 1);
    }
  }

  replaceAll(data: Array<KdbxGroup | KdbxEntry>): void {
    this.dataArray = data;
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataReloaded();
    });
  }

  /**
   * 定向移除指定索引的数据并通知 LazyForEach（在 animateTo 闭包内调用时，
   * 触发对应行按 transition 播放消失转场，其余行补位滑动）
   */
  removeAt(index: number): void {
    if (index < 0 || index >= this.dataArray.length) {
      return;
    }
    this.dataArray.splice(index, 1);
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataDelete(index);
    });
  }

  /**
   * 查找指定 UUID 在数据源中的索引，未找到返回 -1
   */
  indexOfUuid(uuid: string): number {
    return this.dataArray.findIndex(item => item.uuid.id === uuid);
  }
}

@Component
export struct DatabaseView {
  private navManager: NavigationManager = NavigationManager.getInstance();
  private navPathStack: NavPathStack = NavigationManager.getInstance().getNavPathStackByRoot('DatabaseView')!;
  private databaseShowParam: DatabaseShowParam | undefined = undefined;
  @State newGroupName: string | undefined = "";
  @State editingGroupIndex: number = -1;
  @State isLoading: boolean = false;
  @State isRefreshing: boolean = false;
  @State titleName: ResourceStr = '';
  @State items: Array<KdbxGroup | KdbxEntry> = []; // 合并后的条目和分组列表
  @State filteredItems: Array<KdbxGroup | KdbxEntry> = []; // 过滤后的条目和分组列表
  @State showBack: boolean = false;
  @State showAddButtons: boolean = false; // 控制是否显示添加分组和添加条目按钮
  @State searchText: string = ''; // 搜索文本
  @State isSearching: boolean = false; // 是否处于搜索状态
  @State sortBy: SortMode = SortMode.DEFAULT; // 排序方式：'default' | 'name' | 'modified' | 'created'
  @State moveParam: MoveParam | undefined = undefined; // 移动参数
  @State refreshText: ResourceStr = $r('app.string.refreshing_message');
  @State isPullToRefresh: boolean = SettingsService.KEY_SECURITY_PULL_REFRESH_DEFAULT;
  @State isListShowTotp: boolean = SettingsService.KEY_SECURITY_LIST_SHOW_TOTP_DEFAULT;
  @State isShowSearchHistory: boolean = SettingsService.KEY_SECURITY_SEARCH_HISTORY_ENABLE_DEFAULT;
  @State isHoldingHandEnable: boolean = SettingsService.KEY_APP_HOLDING_HAND_ENABLE_DEFAULT;
  @State searchHistory: Array<string> = [];
  @State currentGroup: KdbxGroup | undefined = undefined;
  // 使用 @StorageLink 持久化当前分组ID，用于从设置返回时恢复状态
  @StorageLink('databaseView_currentGroupId') currentGroupId: string = '';
  // 面包屑导航路径
  @State navigationPath: NavigationPathItem[] = []; // 导航路径：[{id: 'root', name: '/'}]
  @State isBreadcrumbVisible: boolean = SettingsService.KEY_APP_BREADCRUMB_VISIBLE_DEFAULT; // 面包屑导航可见性
  @State breadcrumbPosition: BreadcrumbPosition = SettingsService.KEY_APP_BREADCRUMB_POSITION_DEFAULT; // 面包屑导航位置
  @State isTanEntryEnabled: boolean = SettingsService.KEY_SECURITY_TAN_ENTRY_ENABLE_DEFAULT; // TAN 条目功能启用（P2-4 M3）
  @State headerHeight: number = 48;
  @State selectedItem: KdbxGroup | KdbxEntry | null = null; // 当前选中的条目或分组
  @State selectedItemIndex: number = -1; // 当前选中项的索引
  @State selectedEntryId: string = ''; // 分栏模式下当前右侧显示的条目ID
  @State showMoreMenu: boolean = false; // 是否显示更多操作菜单
  @State moreMenuX: number = 0; // 更多菜单X坐标
  @State moreMenuY: number = 0; // 更多菜单Y坐标
  @State moreMenuWidth: number = 0; // 更多菜单宽度（随按钮数量与可用宽度自适应）
  // 数据库切换面板（M3）：半模态显示状态 + 面板数据刷新节拍（每次展开自增）
  @State showDatabaseSwitcher: boolean = false;
  @State switcherRefreshTick: number = 0;
  @State isCurrentDbChild: boolean = false; // 当前库是否为子库（标题行显示子库标识图标）
  // 批量操作相关状态
  @State isSelectionMode: boolean = false; // 是否处于选择模式
  @State selectedItems: Map<string, KdbxGroup | KdbxEntry> = new Map(); // 选中的条目或分组
  @State moveSourceGroupId: string = ''; // 移动操作的源分组ID
  // AlphabetIndexer 相关状态
  @State indexerSelected: number = 0; // AlphabetIndexer 选中索引
  @State indexerValues: string[] = []; // 索引字母数组
  @State indexerMap: Map<string, number> = new Map(); // 字母到列表索引的映射
  // 拖拽组件
  @StorageLink("containerX") containerX: number = 0; // 容器X坐标
  @StorageLink("containerY") containerY: number = 0; // 容器Y坐标
  @StorageLink("navBarWidth") @Watch('onNavBarWidthChanged') currentNavBarWidth: number = NavigationConstants.DEFAULT_NAV_BAR_WIDTH; // 当前导航栏实际宽度
  // 订阅响应式窗口信息：分栏/单栏判定的单一事实来源（与 Navigation 显示模式保持一致）
  @State windowInfo: WindowInfo = WindowService.getInstance().info;
  @State maxX: number = 0; // 可移动x轴最大值（传入 DraggableFabCluster）
  @State maxY: number = 0; // 可移动y轴最大值（传入 DraggableFabCluster）
  // 分组切换过渡动画：列表内容平移偏移与透明度（进入子分组：旧内容左滑出、新内容右滑入；返回父分组相反）
  @State groupSwitchOffset: number = 0;
  @State groupSwitchOpacity: number = 1;
  private screenWidth: number = 360; // 屏幕宽度（默认值）
  private screenHeight: number = 640; // 屏幕高度（默认值）
  private containerWidth: number = 75; // 容器宽度
  private containerHeight: number = 135; // 容器高度
  // 其他参数
  private database: Kdbx | null = null;
  // P2：loadDatabase 去重——同一数据库实例 200ms 内重复触发（根页面切换 + 当前库变更
  // 事件可能相继到达）只执行一次，避免重复 initData 全列表重建
  private lastLoadedDatabase: Kdbx | null = null;
  private lastLoadedAt: number = 0;
  private filePath: string = '';
  private settingsService: SettingsService = SettingsService.getInstance();
  // 到期提醒条控制器（M1）：解锁完成后触发 ExpiryHintBar 评估
  private expiryHintBarController: ExpiryHintBarController = new ExpiryHintBarController();
  // 子数据库配置提示条控制器（M5）：分组切换/数据刷新后触发 ChildDbHintBar 重新判定
  private childDbHintBarController: ChildDbHintBarController = new ChildDbHintBarController();
  // 模板选择对话框控制器
  private templateSelectorController: CustomDialogController = new CustomDialogController({
    builder: TemplateSelectorDialog({
      database: this.database,
      showUserTemplates: true,
      onTemplateSelected: (template: ITemplate) => {
        this.handleTemplateSelected(template);
      }
    }),
    alignment: DialogAlignment.Bottom,
    customStyle: true,
    autoCancel: false,
    keyboardAvoidMode: KeyboardAvoidMode.NONE
  });
  private listScroller: ListScroller = new ListScroller();
  // 搜索防抖定时器：连续按键只在停顿后执行一次全库搜索
  private searchDebounceTimer: number = -1;
  // 分组滚动位置记忆：groupId -> 离开时的首个可见项索引（LazyForEach 重建后像素偏移会被已加载内容截断，统一按索引恢复）
  private groupFirstVisibleIndex: Map<string, number> = new Map();
  // 当前列表首个可见项索引（List.onScrollIndex 实时维护）
  private firstVisibleIndex: number = 0;
  // LazyForEach 数据源：条目/分组数据经 refreshList() 推入，按可视区按需创建行组件
  private listSource: DbViewDataSource = new DbViewDataSource();
  // 列表数据版本号：作为键值后缀，数据刷新时可见行整体重建（行内容直读模型字段，键值不变不会重刷）
  private listVersion: number = 0;
  // 根分组顶部前置的收藏项数量（addFavorite 装配时记录，索引器构建/定向删除后修正用）
  private favoritePrependCount: number = 0;
  // 删除动画参数：被删行淡出上移、其余行补位滑动（经 animateTo 触发 ListItem 的 TransitionEffect）
  private readonly deleteAnimParam: AnimateParam = { duration: 250, curve: Curve.EaseOut };
  private breadcrumbScroller: Scroller = new Scroller();
  private clearHistoryUrlPage: Array<string> = ["Password"];
  private windowClass: window.Window | undefined = undefined; // 窗口实例
  private dialogController: CustomDialogController = new CustomDialogController({
    builder: AddGroupDialog({
      newGroupName: this.newGroupName,
      editingGroupIndex: this.editingGroupIndex,
      selectedIconId: this.getSelectedGroupIcon(),
      initialFgColor: this.getSelectedGroupFgColor(),
      initialBgColor: this.getSelectedGroupBgColor(),
      onConfirm: (iconId: number | string, fgColor: string | undefined, bgColor: string | undefined): void => this.handleAddGroup(iconId, fgColor, bgColor),
      onCancel: (): void => {
        this.newGroupName = "";
        this.editingGroupIndex = -1;
      }
    }),
    alignment: DialogAlignment.Bottom,
    customStyle: true,
    autoCancel: true
  })
  // TAN 批量添加向导（P2-4 M3）
  private tanWizardDialogController: CustomDialogController = new CustomDialogController({
    builder: TanWizardDialog({
      onConfirm: (tans: Array<string>, numberTans: boolean, startIndex: number): void =>
        this.handleAddTan(tans, numberTans, startIndex)
    }),
    alignment: DialogAlignment.Bottom,
    customStyle: true,
    autoCancel: true
  })
  /**
   *  数据库重载事件
   */
  onDatabaseReload: Callback<emitter.EventData> = (eventData: emitter.EventData) => {
    this.reloadDatabase();
  }
  /**
   * 数据库更新事件
   */
  onDatabaseUpdate: Callback<emitter.EventData> = (eventData: emitter.EventData) => {
    hilog.debug(DOMAIN, TAG, 'Receive database update event');
    this.updateUI();
  }
  /**
   * 当前库变更事件（切换面板切换 / 添加模式打开新库 / 子库手动打开成功）：
   * 重置分组状态并重载新当前库内容
   */
  onCurrentDatabaseChanged: Callback<emitter.EventData> = (eventData: emitter.EventData) => {
    // 注册表空态（换库流程 FileService.init() 清表 / 锁定 / 关闭数据库）是瞬态中间过程：
    // 新库 setFileParam 入表后会再次广播本事件并重载；此处按空会话重载会误触
    // initData 的「无效的数据库」提示与返回，故跳过
    if (!FileService.hasOpenDatabase()) {
      hilog.info(DOMAIN, TAG, 'Current database cleared (switch/lock/close in progress), skip reload');
      return;
    }
    hilog.info(DOMAIN, TAG, 'Current database changed, reloading view');
    this.currentGroupId = '';
    this.currentGroup = undefined;
    this.navigationPath = [];
    this.loadDatabase();
  }
  /**
   * 根页面变化监听器
   */
  private rootPageChangeListener = (rootPage: string): void => {
    hilog.info(DOMAIN, TAG, 'Root page changed to: %{public}s', rootPage);
    if (rootPage === 'DatabaseView') {
      // 切换到 DatabaseView 时检查是否需要加载数据库
      const params = FileService.getDbFileParam();
      // 数据库已切换：FileService 中的实例与当前列表持有的实例不同（切换数据库后 Password 会写入新实例）
      const isDatabaseSwitched = this.database !== undefined && this.database !== null
        && this.database !== params.database;
      if (params.database && (!this.database || isDatabaseSwitched)) {
        // 数据库已切换时重置分组状态，避免旧分组 ID 在新库中无效
        if (isDatabaseSwitched) {
          this.currentGroupId = '';
          this.currentGroup = undefined;
          this.navigationPath = [];
        }
        // 数据库已打开但当前组件还未加载，重新加载
        hilog.info(DOMAIN, TAG, 'Database available, loading...');
        this.loadDatabase();
        // 显示支持弹框（每天首次进入数据库页面时）
        SupportService.showSupportDialog(this.getUIContext());
      } else {
        // 恢复分组状态
        this.restoreGroupState();
      }
    }
  };

  /**
   * 系统返回键的上下文处理器。
   *
   * DatabaseView 内部进入子分组是「原位切换」（更新 currentGroup/items），
   * 并未压入 NavDestination 路由栈，因此系统返回无法被 Navigation 消费而被带到 Ability 层。
   * 这里在根页面为 DatabaseView 且处于子分组（存在父分组）时消费返回事件：向上返回一层分组。
   * 处于根分组、锁屏、或非 DatabaseView 根页面时返回 false：
   *   - 根分组：由 EntryAbility.onBackPressed 统一将应用切入后台（最小化）而非退出；
   *   - 非 DatabaseView 根页面（如 Settings/TotpView）：交由 NavigationManager.handleSystemBack
   *     的二级逻辑回到上一个根页面，避免直接退出应用。
   */
  private systemBackHandler: () => boolean = (): boolean => {
    if (this.navManager.getCurrentRootPage() !== PageConstants.PAGE_DATABASE_VIEW) {
      return false;
    }
    if (AppStorage.get<boolean>('isLocked')) {
      return false;
    }
    if (this.currentGroup && this.currentGroup.parentGroup) {
      this.navigateToParentGroup();
      return true;
    }
    return false;
  };

  aboutToAppear() {
    this.clearUrl();
    this.initSettings();
    // 注册数据库事件
    this.registerDatabaseEvent();
    // 注册根页面变化监听
    this.navManager.addRootPageChangeListener(this.rootPageChangeListener);
    // 注册系统返回键的上下文处理器（处理子分组原位导航的系统返回）
    this.navManager.setSystemBackHandler(this.systemBackHandler);
    // 不在这里调用 loadDatabase()，因为此时数据库可能还没打开
    // 数据库加载会在 rootPageChangeListener 中触发
    // 监听主题变化
    ThemeManager.getInstance().addThemeChangeListener(() => {
      this.onThemeChanged();
    });
    // 监听排序方式变化
    this.settingsService.registerObserver(this.onSettingChanged);
    // 初始化窗口大小并注册监听器（支持小窗模式）
    this.initWindowAndListener();
  }

  aboutToDisappear() {
    EventBus.off(EventBus.DATABASE_RELOAD, this.onDatabaseReload);
    EventBus.off(EventBus.DATABASE_UPDATE, this.onDatabaseUpdate);
    EventBus.off(DatabaseRegistry.EVENT_CURRENT_DATABASE_CHANGED, this.onCurrentDatabaseChanged);
    // 移除根页面变化监听
    this.navManager.removeRootPageChangeListener(this.rootPageChangeListener);
    // 注销系统返回键的上下文处理器
    this.navManager.setSystemBackHandler(null);
    // 移除主题监听器
    ThemeManager.getInstance().removeThemeChangeListenerAll();
    // 移除配置监听器
    this.settingsService.unregisterObserver(this.onSettingChanged);
    this.unBindHoldingHandChange();
    this.cancelPendingSearch();
    // 取消窗口大小变化监听
    this.unregisterWindowListener();
  }

  onPageShow(): void {
    this.moveParam = MoveParam.getInstance();
    // 页面显示时刷新设置，保证与最新配置一致
    this.initSettings();
    WindowUtils.onPageShow(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  // 获取选中的分组图标
  private getSelectedGroupIcon(): number | string {
    return this.editingGroupIndex >= 0 && this.editingGroupIndex < this.items.length &&
      this.items[this.editingGroupIndex] instanceof KdbxGroup
      ? (this.items[this.editingGroupIndex] as KdbxGroup).customIcon?.toString() ||
      (this.items[this.editingGroupIndex] as KdbxGroup).icon || Icons.Folder : Icons.Folder;
  }

  // 获取选中的分组前景色
  private getSelectedGroupFgColor(): string | undefined {
    return this.editingGroupIndex >= 0 && this.editingGroupIndex < this.items.length &&
      this.items[this.editingGroupIndex] instanceof KdbxGroup
      ? (this.items[this.editingGroupIndex] as KdbxGroup).fgColor : undefined;
  }

  // 获取选中的分组背景色
  private getSelectedGroupBgColor(): string | undefined {
    return this.editingGroupIndex >= 0 && this.editingGroupIndex < this.items.length &&
      this.items[this.editingGroupIndex] instanceof KdbxGroup
      ? (this.items[this.editingGroupIndex] as KdbxGroup).bgColor : undefined;
  }

  /**
   * 更新窗口尺寸和按钮位置
   * @param width 窗口宽度（px）
   * @param height 窗口高度（px）
   * @param isFirstInit 是否为第一次初始化
   */
  private updateWindowBounds(width: number, height: number, isFirstInit: boolean = false) {
    // 将px转换为vp
    this.screenWidth = this.getUIContext().px2vp(width);
    this.screenHeight = this.getUIContext().px2vp(height);

    // 在分栏模式下，按钮应该在左侧导航栏范围内定位
    // 判断是否处于分栏模式（与 Navigation 显示模式同源，见 WindowService）
    const isSplitMode = this.windowInfo.isSplitMode;

    // 计算按钮可移动的最大边界
    // 分栏模式下：限制在导航栏宽度范围内（使用实际宽度或默认宽度）
    // 非分栏模式下：限制在整个屏幕宽度范围内
    // 注意：在分栏模式下，导航栏宽度可能在 [240, 700] 范围内动态变化
    // 这里使用 currentNavBarWidth（通过 StorageLink 共享），如果没有设置则使用默认值
    const availableWidth = isSplitMode ? this.currentNavBarWidth : this.screenWidth;

    this.maxX = availableWidth - this.containerWidth;
    this.maxY = this.screenHeight - this.containerHeight - 16; // 距离底部保留16vp的安全距离

    // 首次初始化：设置默认位置（如果按钮未被移动过）
    if (isFirstInit && this.containerX === 0) {
      this.containerX = this.maxX - 22;
      this.containerY = this.maxY - 32;
    }

    // 窗口大小变化或导航栏宽度变化时：确保按钮在边界内
    if (!isFirstInit) {
      // 确保 X 坐标在有效范围内
      if (this.containerX > this.maxX) {
        this.containerX = Math.max(0, this.maxX - 22);
      } else if (this.containerX < 0) {
        this.containerX = 22;
      }
      // 确保 Y 坐标在有效范围内
      if (this.containerY > this.maxY) {
        this.containerY = Math.max(0, this.maxY - 32);
      } else if (this.containerY < 0) {
        this.containerY = 32;
      }
    }
  }

  /**
   * 初始化窗口大小并注册监听器（统一处理初始化和窗口变化）
   */
  private initWindowAndListener() {
    try {
      // 获取当前窗口实例
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.windowClass = context.windowStage.getMainWindowSync();

      if (this.windowClass) {
        // 获取当前窗口尺寸（支持小窗模式）
        const windowSize = this.windowClass.getWindowProperties().windowRect;
        
        // 第一次初始化窗口大小
        this.updateWindowBounds(windowSize.width, windowSize.height, true);

        // 注册窗口大小变化监听器
        this.windowClass.on('windowSizeChange', (size: window.Size) => {
          hilog.debug(DOMAIN, TAG, `Window size changed: ${size.width}x${size.height}`);
          // 窗口大小变化时更新边界
          this.updateWindowBounds(size.width, size.height, false);
        });
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, `初始化窗口失败: ${error?.code}, ${error?.message}`);
      // 降级方案：使用屏幕尺寸
      try {
        const displayInfo = display.getDefaultDisplaySync();
        this.updateWindowBounds(displayInfo.width, displayInfo.height, true);
      } catch (displayError) {
        hilog.error(DOMAIN, TAG, `获取屏幕尺寸失败: ${displayError?.code}, ${displayError?.message}`);
      }
    }

    // 初始化握持手感知
    this.onHoldingHandChange();
  }

  /**
   * 取消监听窗口大小变化
   */
  private unregisterWindowListener() {
    try {
      if (this.windowClass) {
        this.windowClass.off('windowSizeChange');
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, `取消窗口监听失败: ${error?.code}, ${error?.message}`);
    }
  }

  /**
   * 订阅握持手感知
   */
  private onHoldingHandChange() {
    //订阅握持手感知
    try {
      if (!this.isHoldingHandEnable) {
        return;
      }
      if (canIUse("SystemCapability.MultimodalAwareness.Motion")) {
        motion.on('holdingHandChanged', (status: motion.HoldingHandStatus) => {
          // 检测到左手
          if (motion.HoldingHandStatus.LEFT_HAND_HELD == status) {
            this.containerX = 0 + 22;
          }
          // 检测到右手
          else if (motion.HoldingHandStatus.RIGHT_HAND_HELD == status) {
            this.containerX = this.maxX - 22;
          }
        });
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, `订阅握持手感知失败: ${err?.code}, ${err?.message}`);
    }
  }

  /**
   * 取消订阅握持手感知
   */
  private unBindHoldingHandChange() {
    try {
      if (canIUse("SystemCapability.MultimodalAwareness.Motion")) {
        motion.off('holdingHandChanged');
      }
    } catch (error) {
      hilog.info(DOMAIN, TAG, `取消订阅握持手感知失败: ${error?.code}, ${error?.message}`);
    }
  }

  /**
   * 监听数据库变化
   */
  private registerDatabaseEvent() {
    EventBus.on(EventBus.DATABASE_RELOAD, this.onDatabaseReload);
    EventBus.on(EventBus.DATABASE_UPDATE, this.onDatabaseUpdate);
    EventBus.on(DatabaseRegistry.EVENT_CURRENT_DATABASE_CHANGED, this.onCurrentDatabaseChanged);
  }

  /**
   * 初始化配置参数
   */
  private initSettings() {
    // 下拉刷新
    this.settingsService.get(SettingsService.KEY_SECURITY_PULL_REFRESH, SettingsService.KEY_SECURITY_PULL_REFRESH_DEFAULT).then(result => {
      this.isPullToRefresh = result;
      this.refreshText = result ? $r('app.string.refreshing_message') : $r('app.string.refreshing_disable');
    })
    // 列表显示TOTP（同步读取，避免异步回调晚于首帧渲染导致短暂显示）
    this.isListShowTotp = this.settingsService.getSync(
      SettingsService.KEY_SECURITY_LIST_SHOW_TOTP,
      SettingsService.KEY_SECURITY_LIST_SHOW_TOTP_DEFAULT
    );
    // 搜索历史改变
    this.settingsService.get(SettingsService.KEY_SECURITY_SEARCH_HISTORY_ENABLE, SettingsService.KEY_SECURITY_SEARCH_HISTORY_ENABLE_DEFAULT)
      .then(result => {
        this.isShowSearchHistory = result;
      });
    // 智感握姿
    this.settingsService.get(SettingsService.KEY_APP_HOLDING_HAND_ENABLE, SettingsService.KEY_APP_HOLDING_HAND_ENABLE_DEFAULT).then(result => {
      this.isHoldingHandEnable = result;
      this.unBindHoldingHandChange();
      this.onHoldingHandChange();
    });
    // 面包屑导航可见性
    this.isBreadcrumbVisible = this.settingsService.getSync(
      SettingsService.KEY_APP_BREADCRUMB_VISIBLE,
      SettingsService.KEY_APP_BREADCRUMB_VISIBLE_DEFAULT
    );
    // 面包屑导航位置
    this.breadcrumbPosition = this.settingsService.getSync(
      SettingsService.KEY_APP_BREADCRUMB_POSITION,
      SettingsService.KEY_APP_BREADCRUMB_POSITION_DEFAULT
    );
    // TAN 条目功能启用（P2-4 M3）：关闭时隐藏悬浮按钮组的「添加 TAN」入口
    this.isTanEntryEnabled = this.settingsService.getSync(
      SettingsService.KEY_SECURITY_TAN_ENTRY_ENABLE,
      SettingsService.KEY_SECURITY_TAN_ENTRY_ENABLE_DEFAULT
    );
  }

  /**
   * 重新加载数据库信息
   */
  private getGroupTitle(group: KdbxGroup | undefined): ResourceStr {
    if (!group) return '';
    if (!group.parentGroup) return this.database?.meta.name || 'Root';
    return KdbxUtils.getFieldName(group.name) || '';
  }

  /**
   * 标题当前是否展示数据库名称（默认分组/根分组视图）：
   * 仅此时子库标题使用链接蓝色，进入子分组后恢复默认颜色
   */
  private isShowingDatabaseName(): boolean {
    return this.currentGroup !== undefined && this.currentGroup.parentGroup === undefined;
  }

  private reloadDatabase() {
    hilog.debug(DOMAIN, TAG, 'Receive reload database event');
    this.loadDatabase().then(() => {
      this.updateUI();
    });

  }

  /**
   * 加载数据库信息
   */
  private loadDatabase(): Promise<void> {
    // 获取从Password页面传递的参数
    const params = FileService.getDbFileParam();
    const nextDatabase = params.database ?? null;
    // P2：同库实例 200ms 时间窗内去重（rootPageChangeListener 与当前库变更事件可能相继触发）
    const now = Date.now();
    if (nextDatabase !== null && nextDatabase === this.lastLoadedDatabase && now - this.lastLoadedAt < 200) {
      hilog.debug(DOMAIN, TAG, 'loadDatabase deduplicated (same database within 200ms)');
      return Promise.resolve();
    }
    this.lastLoadedDatabase = nextDatabase;
    this.lastLoadedAt = now;
    this.database = nextDatabase;
    this.filePath = params.filePath ?? '';

    // 当前库是否为子库：注册表 isChild 标记（母库不显示标识）
    const registry = FileService.getRegistry();
    const currentIocKey = registry.getCurrentKey();
    this.isCurrentDbChild = currentIocKey !== null && registry.isChild(currentIocKey);

    // 重新读取设置：组件在应用启动阶段即创建，此时 SettingsService 可能尚未初始化完成，
    // 首次 initSettings 读到的可能是默认值，打开数据库时再次读取确保使用真实配置
    this.initSettings();

    // 获取排序方式
    return this.settingsService.getSortBy().then((sortBy: SortMode): void => {
      this.sortBy = sortBy;
      return this.initData(this.databaseShowParam);
    }).then((): void => {
      // 条目到期提醒（M1）：解锁完成后评估一次（防打扰判定仅在此触发）
      this.expiryHintBarController.evaluateExpiry();
    });
  }

  /**
   * 如果从 Password 页面过来直接清空历史记录
   */
  private clearUrl() {
    // 在 Navigation 系统中,如果需要清空历史,可以调用 navPathStack.clear()
    // 暂时保留此方法的接口,具体逻辑需要根据业务需求调整
    // this.navPathStack.clear();
  }

  /**
   * 监听主题变化
   */
  private onSettingChanged = (key: string) => {
    hilog.info(DOMAIN, TAG, '%{public}s', `Configuration changed: ${key}`);
    if (key == SettingsService.KEY_SORT_BY) {
      SettingsService.getInstance().getSortBy().then((sortBy: SortMode) => {
        this.sortBy = sortBy;
        this.updateUI();
      });
    }
    this.initSettings();
  }

  /**
   * 监听导航栏宽度变化
   * 当用户拖拽调整分栏宽度时，更新按钮边界
   */
  private onNavBarWidthChanged() {
    hilog.info(DOMAIN, TAG, 'Navigation bar width changed to: %{public}d', this.currentNavBarWidth);

    // currentNavBarWidth 已是实际可用宽度（分栏=导航栏宽，单列=屏宽），直接计算边界
    this.maxX = this.currentNavBarWidth - this.containerWidth;

    // 确保按钮在新边界内
    if (this.containerX > this.maxX) {
      this.containerX = Math.max(0, this.maxX - 22);
    }
  }

  private initData(dbShowParam: DatabaseShowParam | undefined) {
    if (!this.database) {
      CommonUtils.showToast({
        message: $r('app.string.invalid_database'),
        duration: 2000
      });
      this.routerBack();
      return;
    }
    if (this.isLoading == true) {
      return;
    }

    // 读取面包屑导航可见性设置
    this.isBreadcrumbVisible = this.settingsService.getSync(
      SettingsService.KEY_APP_BREADCRUMB_VISIBLE,
      SettingsService.KEY_APP_BREADCRUMB_VISIBLE_DEFAULT
    );
    // 读取面包屑导航位置设置
    this.breadcrumbPosition = this.settingsService.getSync(
      SettingsService.KEY_APP_BREADCRUMB_POSITION,
      SettingsService.KEY_APP_BREADCRUMB_POSITION_DEFAULT
    );

    this.isLoading = true;
    try {
      // 优先使用保存的分组ID（从设置返回时恢复状态）
      if (this.currentGroupId && !dbShowParam?.groupId) {
        const savedGroup = this.database.getGroup(this.currentGroupId);
        if (savedGroup) {
          this.currentGroup = savedGroup;
          this.titleName = this.getGroupTitle(savedGroup);
          this.showBack = savedGroup.parentGroup !== undefined &&
            savedGroup.uuid.id !== this.database.getDefaultGroup()?.uuid.id;
          hilog.info(DOMAIN, TAG, 'Restored group from saved state: %{public}s', this.currentGroupId);
        } else {
          // 保存的分组ID无效，使用根分组
          this.currentGroup = this.database.getDefaultGroup();
          this.titleName = this.getGroupTitle(this.currentGroup);
          this.showBack = false;
          this.currentGroupId = '';
        }
      } else if (dbShowParam && dbShowParam.groupId) {
        this.currentGroup = this.database.getGroup(dbShowParam.groupId);
        this.titleName = this.getGroupTitle(this.currentGroup);
        this.showBack = true;
        // 保存分组ID
        this.currentGroupId = this.currentGroup?.uuid.id || '';
      } else {
        // 获取根分组下的所有子分组
        this.currentGroup = this.database.getDefaultGroup();
        this.titleName = this.getGroupTitle(this.currentGroup);
        this.showBack = false;
        // 清空保存的分组ID
        this.currentGroupId = '';
      }

      // 判断分组是否有效
      if (this.currentGroup === undefined) {
        hilog.info(DOMAIN, TAG, '%{public}s', `Invalid group: ${dbShowParam?.groupId}`)
        CommonUtils.showToast({ message: $r('app.string.invalid_group'), duration: 2000 });
        return;
      }

      // 初始化面包屑导航
      this.updateBreadcrumb(this.currentGroup);

      // 合并分组和条目到一个数组
      this.items = [...this.currentGroup.groups, ...this.currentGroup.entries];
      KdbxUtils.sortBy(this.items, this.sortBy);
      this.addFavorite();
      this.childDbHintBarController.updateHint();
      hilog.info(DOMAIN, TAG, '%{public}s', `Loaded ${this.items.length} items`);
    } catch (error) {
      hilog.error(DOMAIN, TAG, '%{public}s', `Failed to process database: ${error}`);
      CommonUtils.showToast({ message: $r("app.string.load_database_failed"), duration: 2000 });
      // 返回到密码输入页面
      setTimeout(() => {
        this.routerBack();
      }, 2000);
    } finally {
      this.isLoading = false;
    }
  }

  /**
   * 导航到指定分组
   * 在分栏模式下，直接更新左侧列表内容
   */
  /**
   * 记录当前分组的滚动位置（进入子分组/条目/编辑前调用）
   */
  private saveCurrentScrollState(): void {
    if (this.currentGroup) {
      this.groupFirstVisibleIndex.set(this.currentGroup.uuid.id, this.firstVisibleIndex);
    }
  }

  /**
   * 按首可见项索引恢复列表滚动位置
   * LazyForEach 重建后像素偏移会被已加载内容截断，scrollToIndex 可直接跳转未加载项
   * @param targetIndex 首个可见项索引
   */
  private restoreListScroll(targetIndex: number): void {
    setTimeout(() => {
      const maxIndex: number = Math.max(0, this.listSource.totalCount() - 1);
      this.listScroller.scrollToIndex(Math.min(targetIndex, maxIndex));
    }, 50);
  }

  /**
   * 判断 ancestor 是否为 child 的祖先分组（或同一分组）
   * @param ancestor 疑似祖先的分组
   * @param child 起点分组（沿父链向上查找）
   */
  private isAncestorGroup(ancestor: KdbxGroup, child: KdbxGroup | undefined): boolean {
    let current: KdbxGroup | undefined = child;
    while (current) {
      if (current.uuid.id === ancestor.uuid.id) {
        return true;
      }
      current = current.parentGroup;
    }
    return false;
  }

  /**
   * 分组切换过渡动画
   * 进入子分组（isPush）：旧内容向左滑出淡出，新内容自右侧滑入淡入
   * 返回父分组（!isPush）：旧内容向右滑出淡出，新内容自左侧滑入淡入
   * @param isPush 是否为进入子分组方向
   * @param applySwitch 实际执行分组数据切换的回调
   */
  private animateGroupSwitch(isPush: boolean, applySwitch: () => void): void {
    const translateDistance: number = 56;
    const exitDuration: number = 120;
    const enterDuration: number = 220;
    const exitOffset: number = isPush ? -translateDistance : translateDistance;
    const enterOffset: number = isPush ? translateDistance : -translateDistance;
    // 阶段一：当前内容沿切换方向滑出并淡出
    this.getUIContext().animateTo({
      duration: exitDuration,
      curve: Curve.EaseIn,
      onFinish: () => {
        // 滑出完成后切换分组数据，并瞬移到入场起点（下一帧生效）
        applySwitch();
        this.groupSwitchOffset = enterOffset;
        this.groupSwitchOpacity = 0;
        // 阶段二：等待一帧确保入场起点已渲染，新内容从相反方向滑入并淡入
        setTimeout(() => {
          this.getUIContext().animateTo({
            duration: enterDuration,
            curve: Curve.Friction
          }, () => {
            this.groupSwitchOffset = 0;
            this.groupSwitchOpacity = 1;
          });
        }, 20);
      }
    }, () => {
      this.groupSwitchOffset = exitOffset;
      this.groupSwitchOpacity = 0;
    });
  }

  /**
   * 导航到指定分组
   * @param group 目标分组
   * @param updateBreadcrumb 是否更新面包屑导航（收藏条目点击不更新）
   */
  private navigateToGroup(group: KdbxGroup, updateBreadcrumb: boolean = true) {
    hilog.info(DOMAIN, TAG, `Navigate to group: ${group.uuid.id}`);
    // 切换分组时自动关闭长按弹出的操作按钮组，避免浮层残留到新分组
    this.hideMoreMenu();
    this.saveCurrentScrollState();
    // 数据重建会重置 List 滚动，切换前先捕获目标分组记忆的滚动位置
    const savedIndex: number = this.groupFirstVisibleIndex.get(group.uuid.id) ?? 0;
    // 判断是否为根分组（没有父分组）
    const isRootGroup = !group.parentGroup;
    // 目标是当前分组的祖先 → 返回上级（反向动画）；否则 → 进入子分组（正向动画）
    const isPush: boolean = !this.isAncestorGroup(group, this.currentGroup);
    const applySwitch = (): void => {
      this.currentGroup = group;
      this.titleName = this.getGroupTitle(group);
      this.showBack = !isRootGroup;

      // 保存分组ID以支持状态恢复
      this.currentGroupId = isRootGroup ? '' : group.uuid.id;
      this.items = [...group.groups, ...group.entries];
      KdbxUtils.sortBy(this.items, this.sortBy);
      this.addFavorite();
      // 清除选中状态
      this.selectedItem = null;
      this.selectedItemIndex = -1;
      this.selectedEntryId = ''; // 清除选中的条目ID
      // 退出选择模式
      this.isSelectionMode = false;
      this.selectedItems.clear();

      // 更新面包屑导航
      if (updateBreadcrumb) {
        this.updateBreadcrumb(group);
      }
      this.childDbHintBarController.updateHint();
      // 恢复目标分组记忆的滚动位置
      this.restoreListScroll(savedIndex);
    };
    this.animateGroupSwitch(isPush, applySwitch);
  }

  /**
   * 更新面包屑导航路径
   * @param group 当前分组
   */
  private updateBreadcrumb(group: KdbxGroup) {
    const path: NavigationPathItem[] = [];
    let current: KdbxGroup | undefined = group;

    while (current) {
      const groupName = current.name;
      const nameStr = groupName || '';

      if (!current.parentGroup) {
        const rootName = nameStr || this.database?.meta.name || 'Root';
        path.unshift({ id: current.uuid.id, name: rootName });
      } else {
        path.unshift({ id: current.uuid.id, name: nameStr });
      }

      current = current.parentGroup;
    }

    this.navigationPath = path;
    hilog.debug(DOMAIN, TAG, `Breadcrumb updated: ${path.length} levels`);

    setTimeout(() => {
      this.breadcrumbScroller.scrollEdge(Edge.End);
    }, 50);
  }

  /**
   * 从面包屑导航到指定分组
   * @param groupId 分组ID
   */
  private navigateToBreadcrumb(groupId: string) {
    // 导航到指定分组
    if (this.database) {
      const group = this.database.getGroup(groupId);
      if (group) {
        this.navigateToGroup(group);
      }
    }
  }

  /**
   * 恢复分组状态
   * 从设置返回时恢复之前浏览的分组
   */
  private restoreGroupState() {
    if (!this.database) {
      return;
    }
    // 如果有保存的分组ID且当前不在该分组
    if (this.currentGroupId) {
      const savedGroup = this.database.getGroup(this.currentGroupId);
      if (savedGroup && this.currentGroup?.uuid.id !== this.currentGroupId) {
        hilog.info(DOMAIN, TAG, 'Restoring group from saved state: %{public}s', this.currentGroupId);
        this.currentGroup = savedGroup;
        this.titleName = this.getGroupTitle(savedGroup);
        this.showBack = savedGroup.parentGroup !== undefined &&
          savedGroup.uuid.id !== this.database.getDefaultGroup()?.uuid.id;
        this.items = [...savedGroup.groups, ...savedGroup.entries];
        KdbxUtils.sortBy(this.items, this.sortBy);
        this.addFavorite();
        this.childDbHintBarController.updateHint();
      }
    }
  }

  /**
   * 返回到父分组
   * 在分栏模式下，左侧列表返回到上一级分组
   */
  private navigateToParentGroup() {
    hilog.info(DOMAIN, TAG, `Navigate to parent group`);
    // 系统返回/标题栏返回上一个分组时自动关闭长按弹出的操作按钮组
    this.hideMoreMenu();
    this.saveCurrentScrollState();
    const applySwitch = (): void => {
      if (this.currentGroup && this.currentGroup.parentGroup) {
        // 记录父分组
        const parentGroup = this.currentGroup.parentGroup;
        // 判断父分组是否是根分组
        const isRootGroup = !parentGroup.parentGroup || parentGroup.uuid.id === this.database?.getDefaultGroup()?.uuid.id;
        // 数据重建会重置 List 滚动，切换前先捕获父分组记忆的滚动位置
        const savedIndex: number = this.groupFirstVisibleIndex.get(parentGroup.uuid.id) ?? 0;

        this.currentGroup = parentGroup;
        this.titleName = this.getGroupTitle(parentGroup);
        this.showBack = !isRootGroup;
        // 保存分组ID以支持状态恢复
        this.currentGroupId = parentGroup.uuid.id;
        this.items = [...parentGroup.groups, ...parentGroup.entries];
        KdbxUtils.sortBy(this.items, this.sortBy);
        this.addFavorite();

        // 更新面包屑导航
        this.updateBreadcrumb(parentGroup);
        this.childDbHintBarController.updateHint();
        // 恢复父分组记忆的滚动位置
        this.restoreListScroll(savedIndex);
      } else {
        // 没有父分组，返回到根分组
        const rootGroup = this.database?.getDefaultGroup();
        if (rootGroup) {
          // 数据重建会重置 List 滚动，切换前先捕获根分组记忆的滚动位置
          const savedIndex: number = this.groupFirstVisibleIndex.get(rootGroup.uuid.id) ?? 0;
          this.currentGroup = rootGroup;
          this.titleName = this.getGroupTitle(rootGroup);
          this.showBack = false;
          this.currentGroupId = '';
          this.items = [...rootGroup.groups, ...rootGroup.entries];
          KdbxUtils.sortBy(this.items, this.sortBy);
          this.addFavorite();

          // 更新面包屑导航
          this.updateBreadcrumb(rootGroup);
          this.childDbHintBarController.updateHint();
          // 恢复根分组记忆的滚动位置
          this.restoreListScroll(savedIndex);
        }
      }
    };
    this.animateGroupSwitch(false, applySwitch);
  }

  /**
   * 关闭所有条目左滑操作按钮
   */
  private closeAllSwipeActions() {
    try {
      this.listScroller.closeAllSwipeActions();
    } catch (error) {
      hilog.error(DOMAIN, TAG, '%{public}s', `Failed to close all swipe actions: ${error}`);
    }
  }

  /**
   * 条目左滑操作按钮
   */
  @Builder
  EntrySwipeActionButtons(index: number, item: KdbxEntry) {
    Row() {
      // 复制用户名按钮
      if (KdbxUtils.getFieldValueString(item.fields, KdbxUtils.FIELD_USERNAME) !== '') {
        Button() {
          Text($r('app.string.copy_username'))
            .fontSize(14)
            .fontColor(Color.White)
            .maxLines(2)
            .textAlign(TextAlign.Center)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width(80)
        .height('100%')
        .backgroundColor($r("app.color.button_bg_blue"))
        .borderRadius(0)
        .onClick(() => {
          this.copyUsername(item);
          this.closeAllSwipeActions();
        })
      }

      // 复制密码按钮
      if (KdbxUtils.getFieldValueString(item.fields, KdbxUtils.FIELD_PASSWORD) !== '') {
        Button() {
          Text($r('app.string.copy_password'))
            .fontSize(14)
            .fontColor(Color.White)
            .maxLines(2)
            .textAlign(TextAlign.Center)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width(80)
        .height('100%')
        .backgroundColor($r("app.color.error"))
        .borderRadius(0)
        .onClick(() => {
          this.copyPassword(item);
          this.closeAllSwipeActions();
        })
      }

      // 更多按钮
      Button($r('app.string.more_button_text'), { type: ButtonType.Normal })
        .width(80)
        .height('100%')
        .backgroundColor($r("app.color.warn"))
        .fontSize(14)
        .onClick((event: ClickEvent) => {
          this.closeAllSwipeActions();
          this.showMoreActions(item, index, event);
        })
    }
    .height('100%')
  }

  /**
   * 分组左滑操作按钮
   */
  @Builder
  GroupSwipeActionButtons(index: number, item: KdbxGroup) {
    Row() {
      // 复制分组名按钮
      Button() {
        Text($r('app.string.copy_group_name'))
          .fontSize(14)
          .fontColor(Color.White)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
      }
      .width(80)
      .height('100%')
      .backgroundColor($r("app.color.button_bg_blue"))
      .borderRadius(0)
      .onClick(() => {
        this.copyGroupName(item);
        this.closeAllSwipeActions();
      })

      // 更多按钮
      Button($r('app.string.more_button_text'), { type: ButtonType.Normal })
        .width(80)
        .height('100%')
        .backgroundColor($r("app.color.warn"))
        .fontSize(14)
        .onClick((event: ClickEvent) => {
          this.closeAllSwipeActions();
          this.showMoreActions(item, index, event);
        })
    }
    .height('100%')
  }

  /**
   * 条目右键菜单（分栏模式下使用）
   */
  @Builder
  EntryContextMenu(item: KdbxEntry) {
    Menu() {
      // 复制用户名
      if (KdbxUtils.getFieldValueString(item.fields, KdbxUtils.FIELD_USERNAME) !== '') {
        MenuItem({
          startIcon: $r('app.media.ic_copy'),
          content: $r('app.string.menu_copy_username'),
        }).onClick(() => {
          this.copyUsername(item);
        })
      }

      // 复制密码
      if (KdbxUtils.getFieldValueString(item.fields, KdbxUtils.FIELD_PASSWORD) !== '') {
        MenuItem({
          startIcon: $r('app.media.ic_copy'),
          content: $r('app.string.menu_copy_password'),
        }).onClick(() => {
          this.copyPassword(item);
        })
      }

      // 收藏/取消收藏
      MenuItem({
        startIcon: $r('app.media.ic_favorite'),
        content: KdbxUtils.isFavorite(item) ? $r('app.string.unfavorite_button_text') : $r('app.string.favorite_button_text'),
      }).onClick(() => {
        this.selectedItem = item;
        this.toggleFavorite();
      })

      // 置顶/取消置顶
      MenuItem({
        startIcon: $r('app.media.ic_top'),
        content: KdbxUtils.isPinned(item) ? $r('app.string.unpin_button_text') : $r('app.string.pin_button_text'),
      }).onClick(() => {
        this.selectedItem = item;
        this.togglePin();
      })

      // 编辑
      MenuItem({
        startIcon: $r('app.media.ic_edit'),
        content: $r('app.string.edit_button_text'),
      }).onClick(() => {
        this.editEntry(item);
      })

      // 恢复到原位置（仅回收站内且可恢复时显示）
      if (this.canRestoreItem(item)) {
        MenuItem({
          startIcon: $r('app.media.ic_rollback'),
          content: $r('app.string.restore_to_original_location'),
        }).onClick(() => {
          this.restoreItem(item);
        })
      }

      // 选择
      MenuItem({
        startIcon: $r('app.media.ic_check'),
        content: $r('app.string.select_button'),
      }).onClick(() => {
        this.selectedItem = item;
        this.enterSelectionMode(item);
      })

      // 删除
      MenuItem({
        startIcon: $r('app.media.ic_delete'),
        content: $r('app.string.delete_button_text'),
      }).onClick(() => {
        this.selectedItem = item;
        this.deleteItem(item);
      })
    }
    .backgroundColor($r("app.color.card_bg"))
    .fontColor($r('app.color.text_primary'))
  }

  /**
   * 分组右键菜单（分栏模式下使用）
   */
  @Builder
  GroupContextMenu(item: KdbxGroup) {
    Menu() {
      // 复制分组名
      MenuItem({
        startIcon: $r('app.media.ic_copy'),
        content: $r('app.string.menu_copy_group_name'),
      }).onClick(() => {
        this.copyGroupName(item);
      })

      // 收藏/取消收藏
      MenuItem({
        startIcon: $r('app.media.ic_favorite'),
        content: KdbxUtils.isFavorite(item) ? $r('app.string.unfavorite_button_text') : $r('app.string.favorite_button_text'),
      }).onClick(() => {
        this.selectedItem = item;
        this.toggleFavorite();
      })

      // 置顶/取消置顶
      MenuItem({
        startIcon: $r('app.media.ic_top'),
        content: KdbxUtils.isPinned(item) ? $r('app.string.unpin_button_text') : $r('app.string.pin_button_text'),
      }).onClick(() => {
        this.selectedItem = item;
        this.togglePin();
      })

      // 编辑
      MenuItem({
        startIcon: $r('app.media.ic_edit'),
        content: $r('app.string.edit_button_text'),
      }).onClick(() => {
        this.editGroup(item);
      })

      // 恢复到原位置（仅回收站内且可恢复时显示）
      if (this.canRestoreItem(item)) {
        MenuItem({
          startIcon: $r('app.media.ic_rollback'),
          content: $r('app.string.restore_to_original_location'),
        }).onClick(() => {
          this.restoreItem(item);
        })
      }

      // 选择
      MenuItem({
        startIcon: $r('app.media.ic_check'),
        content: $r('app.string.select_button'),
      }).onClick(() => {
        this.selectedItem = item;
        this.enterSelectionMode(item);
      })

      // 删除
      MenuItem({
        startIcon: $r('app.media.ic_delete'),
        content: $r('app.string.delete_button_text'),
      }).onClick(() => {
        this.selectedItem = item;
        this.deleteItem(item);
      })
    }
    .backgroundColor($r("app.color.card_bg"))
    .fontColor($r('app.color.text_primary'))
  }

  /**
   * 显示更多操作菜单
   * @param item 条目或分组
   * @param index 索引
   * @param event 手势事件或点击事件（用于获取长按时的触摸位置）
   */
  private showMoreActions(item: KdbxGroup | KdbxEntry, index: number, event?: ClickEvent | GestureEvent) {
    this.selectedItem = item;
    this.selectedItemIndex = index;

    // 计算菜单宽度（右对齐）：实际宽度随按钮数变化，回收站内可恢复时多一个"恢复"按钮，
    // 宽度 = 按钮数×48 + 按钮间距×2 + 左右内边距8（4×2），须与 MoreActionsMenu 布局参数保持一致
    const buttonCount = 5 + (this.canRestoreItem(item) ? 1 : 0);
    let menuWidth = buttonCount * 48 + (buttonCount - 1) * 2 + 8;
    // 判断是否处于分栏模式
    const isSplitMode = this.windowInfo.isSplitMode;
    // 在分栏模式下使用导航栏宽度，非分栏模式下使用屏幕宽度
    const availableWidth = isSplitMode ? this.currentNavBarWidth : this.screenWidth;
    // 可用宽度不足时压缩菜单宽度（内部按钮经 layoutWeight 等比收窄），两侧各保留 8vp 边距
    menuWidth = Math.min(menuWidth, Math.max(0, availableWidth - 16));
    this.moreMenuWidth = menuWidth;
    // 右对齐，确保不超出可用宽度边界
    this.moreMenuX = Math.max(8, availableWidth - menuWidth - 8);

    // 计算菜单垂直位置
    let itemTopY: number = this.headerHeight + 12 + index * (70 + 8);

    if (event && (event as GestureEvent).fingerList && (event as GestureEvent).fingerList.length > 0) {
      itemTopY = (event as GestureEvent).fingerList[0].globalY;
    } else if (event && (event as ClickEvent).windowY) {
      itemTopY = (event as ClickEvent).windowY;
    }

    const menuHeight = 100; // 菜单高度（图标+文字）
    // 始终显示在条目正上方，留出10px间距
    this.moreMenuY = itemTopY - menuHeight - 60;
    // 确保不超出顶部
    if (this.moreMenuY < this.headerHeight + 10) {
      this.moreMenuY = this.headerHeight + 10;
    }
    this.showMoreMenu = true;
  }

  /**
   * 隐藏更多操作菜单
   */
  private hideMoreMenu() {
    this.showMoreMenu = false;
    this.selectedItem = null;
    this.selectedItemIndex = -1;
  }

  /**
   * 列表条目标题（TAN 条目显示 "TAN 序号"，无序号回退 <TAN>，P2-4 M3）
   */
  private getListItemTitle(item: KdbxEntry): string {
    if (KdbxUtils.isTanEntry(item)) {
      const tanIndex = KdbxUtils.getTanIndex(item);
      return tanIndex ? ResourceManager.getString($r('app.string.tan_list_title'), tanIndex) : KdbxUtils.TAN_TITLE;
    }
    return KdbxUtils.getFieldValueString(item.fields, KdbxUtils.FIELD_TITLE);
  }

  /**
   * 列表条目副标题（TAN 条目显示密码掩码，P2-4 M3）
   */
  private getListItemSubtitle(item: KdbxEntry): string {
    if (KdbxUtils.isTanEntry(item)) {
      const password = KdbxUtils.getFieldValueString(item.fields, KdbxUtils.FIELD_PASSWORD);
      return password ? '••••••' : '';
    }
    return KdbxUtils.getFieldValueString(item.fields, KdbxUtils.FIELD_USERNAME);
  }

  /**
   * 复制用户名
   */
  private copyUsername(entry: KdbxEntry) {
    const username = KdbxUtils.getFieldValueString(entry.fields, KdbxUtils.FIELD_USERNAME);
    if (username) {
      ClipboardUtils.copyAutoClear(KdbxFieldReference.resolveFieldRefsInText(username, FileService.getDatabase(), entry));
    }
  }

  /**
   * 复制密码
   */
  private copyPassword(entry: KdbxEntry) {
    const password = KdbxUtils.getFieldValueString(entry.fields, KdbxUtils.FIELD_PASSWORD);
    if (password) {
      ClipboardUtils.copyAutoClear(KdbxFieldReference.resolveFieldRefsInText(password, FileService.getDatabase(), entry));
      TanService.expireTanEntryAfterCopy(entry);
    }
  }

  /**
   * 复制分组名
   */
  private copyGroupName(group: KdbxGroup) {
    const groupName = KdbxUtils.getFieldName(group.name);
    if (groupName && typeof groupName === 'string') {
      ClipboardUtils.copyAutoClear(groupName);
    }
  }

  /**
   * 编辑条目
   */
  private editEntry(entry: KdbxEntry) {
    // 记录当前分组滚动位置（覆盖页面触发的数据重建可能重置滚动）
    this.saveCurrentScrollState();
    const entryParam: EntryParam = {
      groupId: entry.parentGroup?.uuid.id,
      entryId: entry.uuid.id
    };
    this.navPathStack.pushPathByName(PageConstants.PAGE_ENTRY_EDIT, entryParam);
    this.hideMoreMenu();
  }

  /**
   * 编辑分组
   * @param group 要编辑的分组对象
   */
  private editGroup(group: KdbxGroup) {
    // 通过 UUID 在 items 中找到索引
    this.editingGroupIndex = this.items.findIndex(i => i.uuid.id === group.uuid.id);
    this.newGroupName = group.name;
    this.dialogController.open();
    this.hideMoreMenu();
  }

  // ==================== 批量操作相关方法 ====================

  /**
   * 进入选择模式
   * @param item 可选的初始选中项
   */
  private enterSelectionMode(item?: KdbxGroup | KdbxEntry): void {
    const newMap = new Map<string, KdbxGroup | KdbxEntry>();
    if (item) {
      newMap.set(item.uuid.id, item);
    }
    this.selectedItems = newMap;
    this.isSelectionMode = true;
    this.hideMoreMenu();
  }

  /**
   * 退出选择模式
   */
  private exitSelectionMode(): void {
    this.selectedItems = new Map();
    this.isSelectionMode = false;
    this.moveSourceGroupId = '';
  }

  /**
   * 切换选中状态
   */
  private toggleSelection(item: KdbxGroup | KdbxEntry): void {
    const uuid = item.uuid.id;
    const newMap = new Map(this.selectedItems);
    if (newMap.has(uuid)) {
      newMap.delete(uuid);
    } else {
      newMap.set(uuid, item);
    }
    this.selectedItems = newMap;
  }

  /**
   * 全选当前列表
   */
  private selectAll(): void {
    const newMap = new Map<string, KdbxGroup | KdbxEntry>();
    this.items.forEach((item: KdbxGroup | KdbxEntry) => {
      newMap.set(item.uuid.id, item);
    });
    this.selectedItems = newMap;
  }

  /**
   * 取消全选
   */
  private deselectAll(): void {
    this.selectedItems = new Map();
  }

  /**
   * 是否全选
   */
  private isAllSelected(): boolean {
    return this.items.length > 0 && this.selectedItems.size === this.items.length;
  }

  /**
   * 获取选中的条目列表
   */
  private getSelectedEntries(): KdbxEntry[] {
    const entries: KdbxEntry[] = [];
    this.selectedItems.forEach((item: KdbxGroup | KdbxEntry, key: string) => {
      if (item instanceof KdbxEntry) {
        entries.push(item);
      }
    });
    return entries;
  }

  /**
   * 获取选中的分组列表
   */
  private getSelectedGroups(): KdbxGroup[] {
    const groups: KdbxGroup[] = [];
    this.selectedItems.forEach((item: KdbxGroup | KdbxEntry, key: string) => {
      if (item instanceof KdbxGroup) {
        groups.push(item);
      }
    });
    return groups;
  }

  /**
   * 开始批量移动
   * 保存源分组ID，导航到目标分组选择页面
   */
  private startBatchMove(): void {
    if (this.selectedItems.size === 0) {
      return;
    }
    // 保存源分组ID
    this.moveSourceGroupId = this.currentGroup?.uuid.id || '';
    // 创建批量移动参数
    const entries = this.getSelectedEntries();
    const groups = this.getSelectedGroups();

    if (entries.length > 0 || groups.length > 0) {
      this.moveParam = MoveParam.create(
        entries.map(e => e.uuid.id),
        groups.map(g => g.uuid.id),
        this.moveSourceGroupId
      );
    }

    // 清除选择状态并退出选择模式
    this.selectedItems = new Map();
    this.isSelectionMode = false;

    // 就地导航到根分组让用户选择目标（列表仍在当前页面，底部出现"移动到此处"栏）
    // 注意：不能往 databaseNavPathStack 再 push 一个 DatabaseView——宽屏分栏下它会
    // 被塞进右侧内容区，且新实例的数据库加载依赖 rootPageChangeListener（不会触发），
    // moveParam 也依赖 router 时代的 onPageShow 生命周期（NavDestination 下不回调），只会得到空白页
    if (this.database) {
      const rootGroup = this.database.getDefaultGroup();
      this.navigateToGroup(rootGroup);
    }
  }

  /**
   * 退出移动模式并返回源分组
   * 完成"移动到此处"或取消移动后调用，视图回到发起移动的分组
   */
  private exitMoveMode() {
    const sourceGroupId = this.moveSourceGroupId;
    this.cancelMoving();
    this.moveSourceGroupId = '';
    if (sourceGroupId && this.database) {
      const sourceGroup = this.database.getGroup(sourceGroupId);
      if (sourceGroup) {
        this.navigateToGroup(sourceGroup);
      }
    }
  }

  /**
   * 确认批量删除
   * 显示确认对话框
   */
  private confirmBatchDelete(): void {
    if (this.selectedItems.size === 0) {
      return;
    }

    const count = this.selectedItems.size;
    this.getUIContext().showAlertDialog({
      title: $r("app.string.dialog_confirm_title"),
      message: $r('app.string.batch_delete_confirm_message', count),
      primaryButton: {
        value: $r('app.string.cancel_button_text'),
        action: () => {}
      },
      secondaryButton: {
        value: $r("app.string.delete_button_text"),
        action: () => {
          this.executeBatchDelete();
        }
      }
    });
  }

  /**
   * 执行批量删除
   */
  private executeBatchDelete(): void {
    if (this.database === null) {
      return;
    }
    
    const entries = this.getSelectedEntries();
    const groups = this.getSelectedGroups();
    
    // 检查是否存在永久删除（已在回收站中的项将被永久删除）
    let hasPermanentDelete = false;
    entries.forEach(entry => {
      if (this.database!.isInRecycleBin(entry)) {
        hasPermanentDelete = true;
      }
      this.database!.remove(entry);
    });
    groups.forEach(group => {
      if (this.database!.isInRecycleBin(group)) {
        hasPermanentDelete = true;
      }
      this.database!.remove(group);
    });

    // 永久删除时清理孤儿附件
    if (hasPermanentDelete) {
      KdbxUtils.cleanupOrphanedBinaries(this.database!);
    }

    // 保存数据库
    this.saveDatabase();

    // 批量删除转场：同一 animateTo 闭包内逐项定向移除，被删行淡出上移，底部操作栏淡出
    const deletedUuids: string[] = Array.from(this.selectedItems.keys());
    this.getUIContext().animateTo(this.deleteAnimParam, () => {
      let allRemoved = true;
      deletedUuids.forEach((uuid: string) => {
        if (!this.removeDisplayedItem(uuid)) {
          allRemoved = false;
        }
      });
      if (!allRemoved) {
        // 未全部命中展示列表（数据已过期），回退整体重建
        if (this.currentGroup) {
          this.currentGroup = this.database?.getGroup(this.currentGroup.uuid);
          this.items = [...this.currentGroup?.groups || [], ...this.currentGroup?.entries || []];
          KdbxUtils.sortBy(this.items, this.sortBy);
          this.addFavorite();
        }
      }
      // 退出选择模式
      this.exitSelectionMode();
    });
  }

  /**
   * 当前视图是否为回收站分组（回收站本身或其子分组）
   */
  private isViewingRecycleBin(): boolean {
    const db = this.database;
    const group = this.currentGroup;
    if (!db || !group) {
      return false;
    }
    const recycleBinUuid = db.meta.recycleBinUuid;
    if (recycleBinUuid && group.uuid.equals(recycleBinUuid)) {
      return true;
    }
    return db.isInRecycleBin(group);
  }

  /**
   * 批量恢复到原位置（回收站内，逐项 restoreToPreviousLocation，统计成功/跳过数）
   */
  private executeBatchRestore(): void {
    const db = this.database;
    if (!db) {
      return;
    }
    const entries = this.getSelectedEntries();
    const groups = this.getSelectedGroups();

    let restoredCount = 0;
    let skippedCount = 0;
    entries.forEach(entry => {
      if (KdbxUtils.restoreToPreviousLocation(db, entry)) {
        restoredCount++;
      } else {
        skippedCount++;
      }
    });
    groups.forEach(group => {
      if (KdbxUtils.restoreToPreviousLocation(db, group)) {
        restoredCount++;
      } else {
        skippedCount++;
      }
    });

    if (restoredCount > 0) {
      this.saveDatabase();
    }
    CommonUtils.showToast({
      message: $r('app.string.batch_restore_result_message', restoredCount, skippedCount)
    });

    // 刷新列表数据
    if (this.currentGroup) {
      this.currentGroup = db.getGroup(this.currentGroup.uuid);
      this.items = [...this.currentGroup?.groups || [], ...this.currentGroup?.entries || []];
      KdbxUtils.sortBy(this.items, this.sortBy);
      this.addFavorite();
    }

    // 退出选择模式
    this.exitSelectionMode();
  }

  /**
   * 删除条目或分组 - 直接删除
   * @param item 要删除的条目或分组对象（使用对象引用而非索引，避免搜索模式下索引错位）
   */
  private deleteItem(item: KdbxGroup | KdbxEntry) {
    if (this.database === null) {
      return;
    }

    const deleteObj = item;
    const deleteUuid = item.uuid.id;
    const isPermanentDelete = this.database.isInRecycleBin(deleteObj);

    const msg = isPermanentDelete ? $r("app.string.dialog_delete_confirm_message_in_recycle_bin") : $r("app.string.dialog_delete_confirm_message");

    this.getUIContext().showAlertDialog({
      title: $r("app.string.dialog_confirm_title"),
      message: msg,
      primaryButton: {
        value: $r('app.string.cancel_button_text'),
        action: () => {
        }
      },
      secondaryButton: {
        value: $r("app.string.delete_button_text"),
        action: () => {
          if (deleteObj && this.database) {
            // 从数据库中删除
            this.database.remove(deleteObj);

            // 永久删除时清理孤儿附件
            if (isPermanentDelete) {
              KdbxUtils.cleanupOrphanedBinaries(this.database);
            }

            // animateTo 闭包内定向移除：被删行按 ListItem 转场淡出上移，其余行补位滑动
            this.getUIContext().animateTo(this.deleteAnimParam, () => {
              if (!this.removeDisplayedItem(deleteUuid)) {
                // 未命中当前展示列表（数据已过期），回退整表刷新
                this.refreshList();
              }
            });

            this.saveDatabase();
            this.hideMoreMenu();
          } else {
            CommonUtils.showToast($r("app.string.please_refresh_data_first"));
          }
        }
      }
    });
  }

  /**
   * 更多操作菜单弹框（类似微信风格）
   */
  @Builder
  MoreActionsMenu() {
    Stack() {
      // 点击背景隐藏菜单
      Column()
        .width('100%')
        .height('100%')
        // .backgroundColor(Color.Black.opacity(0.3))
        .onClick(() => {
          this.hideMoreMenu();
        })

      // 菜单内容（横向排列）
      Row({ space: 2 }) {
        // 收藏按钮
        Column({ space: 8 }) {
          Button() {
            Column() {
              Image($r('app.media.ic_favorite'))
                .width(28)
                .height(28)
                .fillColor(this.selectedItem && KdbxUtils.isFavorite(this.selectedItem) ? $r('app.color.warn') : $r('app.color.text_primary'))
              Text(this.selectedItem && KdbxUtils.isFavorite(this.selectedItem) ? $r('app.string.unfavorite_button_text') : $r('app.string.favorite_button_text'))
                .fontSize(12)
                .fontColor($r('app.color.text_primary'))
                .margin({ top: 4 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Center)
          }
          .height(48)
          .width('100%')
          .backgroundColor(Color.Transparent)
          .borderRadius(8)
          .onClick(() => {
            this.toggleFavorite();
          })
        }
        .layoutWeight(1)

        // 置顶按钮
        Column({ space: 8 }) {
          Button() {
            Column() {
              Image($r('app.media.ic_top'))
                .width(28)
                .height(28)
                .fillColor(this.selectedItem && KdbxUtils.isPinned(this.selectedItem) ? $r('app.color.button_bg_blue') : $r('app.color.text_primary'))
              Text(this.selectedItem && KdbxUtils.isPinned(this.selectedItem) ? $r('app.string.unpin_button_text') : $r('app.string.pin_button_text'))
                .fontSize(12)
                .fontColor($r('app.color.text_primary'))
                .margin({ top: 4 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Center)
          }
          .height(48)
          .width('100%')
          .backgroundColor(Color.Transparent)
          .borderRadius(8)
          .onClick(() => {
            this.togglePin();
          })
        }
        .layoutWeight(1)

        // 编辑按钮
        Column({ space: 8 }) {
          Button() {
            Column() {
              Image($r('app.media.ic_edit'))
                .width(28)
                .height(28)
                .fillColor($r('app.color.text_primary'))
              Text($r('app.string.edit_button_text'))
                .fontSize(12)
                .fontColor($r('app.color.text_primary'))
                .margin({ top: 4 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Center)
          }
          .height(48)
          .width('100%')
          .backgroundColor(Color.Transparent)
          .borderRadius(8)
          .onClick(() => {
            if (this.selectedItem instanceof KdbxEntry) {
              this.editEntry(this.selectedItem as KdbxEntry);
            } else if (this.selectedItem instanceof KdbxGroup) {
              this.editGroup(this.selectedItem as KdbxGroup);
            }
          })
        }
        .layoutWeight(1)

        // 选择按钮
        Column({ space: 8 }) {
          Button() {
            Column() {
              Image($r('app.media.ic_check'))
                .width(28)
                .height(28)
                .fillColor($r('app.color.text_primary'))
              Text($r('app.string.select_button'))
                .fontSize(12)
                .fontColor($r('app.color.text_primary'))
                .margin({ top: 4 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Center)
          }
          .height(48)
          .width('100%')
          .backgroundColor(Color.Transparent)
          .borderRadius(8)
          .onClick(() => {
            if (this.selectedItem) {
              this.enterSelectionMode(this.selectedItem);
            }
          })
        }
        .layoutWeight(1)

        // 恢复到原位置按钮（回收站内且可恢复时显示）
        if (this.canRestoreItem(this.selectedItem)) {
          Column({ space: 8 }) {
            Button() {
              Column() {
                Image($r('app.media.ic_rollback'))
                  .width(28)
                  .height(28)
                  .fillColor($r('app.color.text_primary'))
                Text($r('app.string.restore_button_text'))
                  .fontSize(12)
                  .fontColor($r('app.color.text_primary'))
                  .margin({ top: 4 })
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Center)
            }
            .height(48)
            .width('100%')
            .backgroundColor(Color.Transparent)
            .borderRadius(8)
            .onClick(() => {
              if (this.selectedItem) {
                this.restoreItem(this.selectedItem);
              }
            })
          }
          .layoutWeight(1)
        }

        // 删除按钮
        Column({ space: 8 }) {
          Button() {
            Column() {
              Image($r('app.media.ic_delete'))
                .width(28)
                .height(28)
                .fillColor($r('app.color.text_primary'))
              Text($r('app.string.delete_button_text'))
                .fontSize(12)
                .fontColor($r('app.color.text_primary'))
                .margin({ top: 4 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Center)
          }
          .height(48)
          .width('100%')
          .backgroundColor(Color.Transparent)
          .borderRadius(8)
          .onClick(() => {
            if (this.selectedItem) {
              this.deleteItem(this.selectedItem);
            }
          })
        }
        .layoutWeight(1)
      }
      .width(this.moreMenuWidth)
      .height('auto')
      .borderRadius(12)
      .backgroundColor($r("app.color.card_bg"))
      .padding({ left: 4, right: 4, top: 12, bottom: 12 })
      .borderColor($r("app.color.toast_bg"))
      .shadow(ShadowStyle.OUTER_DEFAULT_MD)
      .position({
        x: this.moreMenuX,
        y: this.moreMenuY
      })
    }
    .width('100%')
    .height('100%')
    .position({ x: 0, y: 0 })
    .zIndex(1000)
  }

  /**
   * 下拉刷新（与远端比对，不一致才下载）
   * 早退探测先行：版本可信存储且远端版本与内存基线一致 → 无远端变更，
   * 跳过下载+解析+建模（大库秒级完成），保留内存中的模型；
   * 否则置 force_refresh 忽略"仅使用本地缓存"，再走版本快速路径：
   * 远端 version+size 与本地缓存元数据一致 → 直接复用本地副本（零下载）；
   * 不一致才全量下载。语义仍是"拉最新"，只是内容未变时不再重复传输/解析
   */
  private refreshDatabase() {
    // 会话守卫：database 缺失说明数据库会话已关闭（如修改主密码后 FileService.close()
    // 已置空 param、尚未重新登录），当前界面只是陈旧的内存渲染。带空参强刷会把
    // undefined 密码一路传进 worker（stringToBytes 直接抛错），必须在此拦截
    if (!FileService.getDbFileParam().database) {
      this.refreshText = $r('app.string.refreshing_message');
      CommonUtils.showToast({ message: $r('app.string.refresh_session_closed') });
      this.isRefreshing = false;
      return;
    }
    this.isRefreshing = true;
    this.refreshText = $r('app.string.refreshing_message');
    probeRemoteUnchanged().then((unchanged: boolean) => {
      if (unchanged) {
        // 远端无变更：保留内存模型，仅结束刷新态
        this.refreshText = $r('app.string.refresh_already_latest');
        this.isRefreshing = false;
        setTimeout(() =>{
          this.refreshText = $r('app.string.refreshing_message');
        }, 100);
        return;
      }
      this.startForceRefreshLoad();
    });
  }

  /**
   * 强制刷新加载：忽略仅缓存设置，走完整下载+解析流程
   */
  private startForceRefreshLoad() {
    // 设置强制从远端刷新标志，忽略仅使用本地缓存的设置
    CacheConstants.setForceRefresh(true);

    let loadParam = LoadDatabase.byDbFileParam(FileService.getDbFileParam());
    KdbxLoadService.loadDatabase(loadParam, {
      onSuccessMessage: (successMessage: SuccessMessage) => {
        // 主线程 m0 还原（大库可达数秒）：刷新条停留在"加载完成"会误导，切到"正在打开数据库"；
        // 先让文案渲染再进入还原（流式解析以微任务连续执行会饿死渲染队列，文案否则迟到 1.4s）
        const openingText: string = ResourceManager.getString($r('app.string.opening_database'));
        this.refreshText = openingText;
        setTimeout(() => {
          // 还原期间解析器周期让出事件循环并回调进度，刷新条实时显示百分比
          KdbxUtils.successMessageToKdbx(successMessage, loadParam, undefined, (percent: number) => {
            this.refreshText = `${openingText} ${percent}%`;
          }).then((database: Kdbx) => {
            FileService.resetDbFileParam(database, successMessage.modifiedTime, successMessage.version ?? null,
              successMessage.contentHash ?? null);
            this.refreshText = $r('app.string.refreshing_message');
            EventBus.emit<void>(EventBus.DATABASE_RELOAD);
            CommonUtils.showToast({ message: $r('app.string.refresh_success') });
            this.isRefreshing = false;
          }).catch((error: Error) => {
            this.refreshText = error.message;
            CommonUtils.showToast({ message: this.refreshText });
            this.isRefreshing = false;
          });
        }, 200);
      },
      onLoadMessage: (message: LoadMessage) => {
        this.refreshText = ResourceManager.getMessage(message.message);
      },
      onProgressMessage: (message: ProgressMessage) => {
        // 下载进度：阶段文案 + 字节明细（尺寸未知时仅百分比）
        const stage: string = ResourceManager.getMessage('downloading');
        if (message.totalBytes > 0) {
          this.refreshText = `${stage} ${StringUtils.formatFileSize(message.transferredBytes)} / ${StringUtils.formatFileSize(message.totalBytes)}`;
        } else {
          this.refreshText = `${stage} ${message.percent}%`;
        }
      },
      onErrorMessage: (message: LoadMessage) => {
        this.refreshText = ResourceManager.getMessage(message.message);
        CommonUtils.showToast({ message: this.refreshText });
        this.isRefreshing = false;
      },
    });
  }

  /**
   * 保存数据库
   */
  private saveDatabase() {
    if (this.database) {
      KdbxSaveService.saveDatabaseFromUi(ToastSaveDatabaseCallback.wrap({
        onSuccess: () => {
          this.updateUI();
        }
      }));
    }
  }

  /**
   * 置顶或取消置顶条目/分组
   */
  private togglePin() {
    if (!this.selectedItem || !this.database) {
      return;
    }
    // 切换置顶状态
    KdbxUtils.togglePinned(this.selectedItem);
    // 更新时间戳
    this.selectedItem.times.update();
    // 隐藏菜单
    this.hideMoreMenu();
    // 保存数据库
    this.saveDatabase();
  }

  /**
   * 收藏或取消收藏条目/分组
   */
  private toggleFavorite() {
    if (!this.selectedItem || !this.database) {
      return;
    }
    // 切换收藏状态
    KdbxUtils.toggleFavorite(this.selectedItem);
    // 更新时间戳
    this.selectedItem.times.update();
    // 隐藏菜单
    this.hideMoreMenu();
    // 保存数据库
    this.saveDatabase();
  }

  /**
   * 条目/分组是否可恢复到原位置（回收站内且 PreviousParentGroup 可用，
   * 设计文档 §6.2，对齐 KeePass 菜单可见性规则）
   */
  private canRestoreItem(item: KdbxGroup | KdbxEntry | null): boolean {
    const db = this.database;
    if (!db || !item) {
      return false;
    }
    if (!db.isInRecycleBin(item)) {
      return false;
    }
    return KdbxUtils.getPreviousParentGroupSafe(db, item) !== undefined;
  }

  /**
   * 恢复条目/分组到原位置（回收站 PreviousParentGroup 消费）
   * 成功：Toast 目标分组名 + 保存；不可恢复：Toast 失败文案
   */
  private restoreItem(item: KdbxGroup | KdbxEntry): void {
    const db = this.database;
    if (!db) {
      return;
    }
    const target = KdbxUtils.getPreviousParentGroupSafe(db, item);
    if (!target || !KdbxUtils.restoreToPreviousLocation(db, item)) {
      CommonUtils.showToast({ message: $r('app.string.restore_failed_message') });
      return;
    }
    CommonUtils.showToast({ message: $r('app.string.restore_success_message', target.name ?? '') });
    // 从列表中移除（通过 UUID 匹配，恢复后不再属于当前分组）
    const restoredUuid = item.uuid.id;
    const itemsIndex = this.items.findIndex(i => i.uuid.id === restoredUuid);
    if (itemsIndex >= 0) {
      this.items.splice(itemsIndex, 1);
    }
    const filteredIndex = this.filteredItems.findIndex(i => i.uuid.id === restoredUuid);
    if (filteredIndex >= 0) {
      this.filteredItems.splice(filteredIndex, 1);
    }
    this.refreshList();
    this.hideMoreMenu();
    this.saveDatabase();
  }


  /**
   * 打开模板选择器
   */
  private openTemplateSelector() {
    this.templateSelectorController.open();
  }

  /**
   * 处理模板选择
   */
  private handleTemplateSelected(template: ITemplate) {
    if (!this.currentGroup) {
      return;
    }
    // 跳转到模板创建页面
    const templateId = isPresetTemplate(template) ? (template as IPresetTemplate).id : (template as IUserTemplate).uuid.id;
    const isPreset = isPresetTemplate(template);

    const templateParam: TemplateEntryCreateParam = {
      groupId: this.currentGroup.uuid.id,
      templateId: templateId,
      isPreset: isPreset
    };
    this.navPathStack.pushPathByName(PageConstants.PAGE_TEMPLATE_ENTRY_CREATE, templateParam);
  }

  /**
   * 添加收藏数据
   */
  private addFavorite() {
    let startIndex = 0;
    // 如果是默认分组，添加收藏的数据到最上方
    if (this.database && !this.showBack) {
      const favoriteItems = KdbxUtils.getFavoriteItems(this.database);
      // 过滤掉当前分组中已有的收藏项，避免重复
      const currentItemsUuid = new Set(this.items.map(item => item.uuid.id));
      const uniqueFavoriteItems = favoriteItems.filter(item => !currentItemsUuid.has(item.uuid.id));
      // 将收藏项添加到列表最前面
      this.items = [...uniqueFavoriteItems, ...this.items];
      startIndex = uniqueFavoriteItems.length;
    }
    // 记录前置收藏数量（索引器从非收藏区起建；定向删除命中前置区时递减）
    this.favoritePrependCount = startIndex;
    this.buildIndexerData(startIndex);
    // 数据装配完成，推入 LazyForEach 数据源重建可见行
    this.refreshList();
  }

  private handleAddGroup(iconId?: number | string, fgColor?: string, bgColor?: string) {
    if (this.newGroupName === undefined || !this.newGroupName.trim()) {
      return;
    }
    if (!this.database) {
      CommonUtils.showToast({
        message: $r("app.string.invalid_database")
      });
      return;
    }

    let group: KdbxGroup;
    // 编辑现有分组
    if (this.editingGroupIndex >= 0 && this.editingGroupIndex < this.items.length && this.items[this.editingGroupIndex] instanceof KdbxGroup) {
      group = this.items[this.editingGroupIndex] as KdbxGroup;
      group.name = this.newGroupName.trim();
      group.times.update();
    } else {
      // 添加新分组
      group = this.database.createGroup(this.currentGroup, this.newGroupName.trim());
    }

    // 设置分组图标
    if (typeof iconId === 'string' && iconId.length > 0) {
      group.customIcon = new KdbxUuid(iconId);
      group.icon = undefined;
    } else {
      group.icon = iconId as number;
      group.customIcon = undefined;
    }

    // 设置分组颜色
    group.fgColor = fgColor;
    group.bgColor = bgColor;

    // 保存数据库
    this.saveDatabase();
    this.updateUI();
    // 重置状态
    this.newGroupName = "";
    this.editingGroupIndex = -1;
  }

  /**
   * 批量添加 TAN 条目（P2-4 M3）：写入当前分组并保存刷新
   */
  private handleAddTan(tans: Array<string>, numberTans: boolean, startIndex: number) {
    if (!this.database || !this.currentGroup || tans.length === 0) {
      CommonUtils.showToast({
        message: $r('app.string.operation_failed'),
        duration: 2000
      });
      return;
    }
    const created = KdbxUtils.addTanEntries(this.database, this.currentGroup, tans, numberTans, startIndex);
    if (created === 0) {
      CommonUtils.showToast({
        message: $r('app.string.operation_failed'),
        duration: 2000
      });
      return;
    }
    this.saveDatabase();
    this.updateUI();
    CommonUtils.showToast({
      message: ResourceManager.getString($r('app.string.tan_created_message'), created),
      duration: 2000
    });
  }

  // 强制组件刷新以应用新主题
  onThemeChanged() {
    this.updateUI();
  }

  /**
   * 移动条目/分组到当前分组
   */
  private moveItemToCurrentGroup() {
    if (!this.database || !this.currentGroup || !this.moveParam) {
      CommonUtils.showToast({
        message: $r('app.string.operation_failed'),
        duration: 2000
      });
      this.cancelMoving();
      return;
    }

    try {
      // 移动条目
      this.moveParam.entryIds.forEach((entryId: string) => {
        const entry = KdbxUtils.getEntry(this.database!, this.moveParam!.sourceGroupId, entryId);
        if (entry) {
          this.database!.move(entry, this.currentGroup!);
        }
      });
      // 移动分组
      this.moveParam.groupIds.forEach((groupId: string) => {
        const group = this.database!.getGroup(groupId);
        if (group) {
          // 检查是否移动到自己或子分组
          if (this.currentGroup!.uuid.id !== group.uuid.id && !KdbxUtils.isChildGroup(group, this.currentGroup!)) {
            this.database!.move(group, this.currentGroup!);
          }
        }
      });
      // 保存数据库
      this.saveDatabase();
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'Failed to move item: %{public}s', error.message);
      CommonUtils.showToast({
        message: $r('app.string.operation_failed'),
        duration: 2000
      });
    } finally {
      // 取消移动模式并返回源分组
      this.exitMoveMode();
    }
  }

  /**
   * 取消移动操作
   */
  private cancelMoving() {
    this.moveParam = undefined;
    MoveParam.clearInstance();
  }

  /**
   * 将当前展示列表（搜索态=filteredItems，否则=items）推入 LazyForEach 数据源
   * 版本号自增使键值变化，确保数据刷新时可见行重建
   */
  private refreshList(): void {
    this.listVersion++;
    const displayItems = this.isSearching ? this.filteredItems : this.items;
    this.listSource.replaceAll(displayItems);
    hilog.debug(DOMAIN, TAG, 'refreshList: %{public}d items, version %{public}d', displayItems.length, this.listVersion);
  }

  /**
   * 定向移除当前展示列表中的指定条目/分组并通知 LazyForEach 播放消失转场。
   * 须在 animateTo 闭包内调用；不移除数据源中不存在的项（返回 false 由调用方回退整表刷新）。
   * 数据源与 items/filteredItems 同引用（refreshList 直接推入），removeAt 的 splice 同步生效，
   * 非同引用的另一份快照数组另行同步清理。
   */
  private removeDisplayedItem(uuid: string): boolean {
    const sourceIndex = this.listSource.indexOfUuid(uuid);
    if (sourceIndex < 0) {
      return false;
    }
    // 先记录 items/filteredItems 中的位置（removeAt 可能因同引用 splice 掉目标，之后索引失效）
    const itemsIndex = this.items.findIndex(i => i.uuid.id === uuid);
    const filteredIndex = this.filteredItems.findIndex(i => i.uuid.id === uuid);
    // 定向移除并通知 LazyForEach（触发被删行转场与后续行补位动画）
    this.listSource.removeAt(sourceIndex);
    // 数据源与数组非同引用（如搜索态下 items 为独立快照）时补齐手动移除
    if (itemsIndex >= 0 && itemsIndex < this.items.length && this.items[itemsIndex].uuid.id === uuid) {
      this.items.splice(itemsIndex, 1);
      if (itemsIndex < this.favoritePrependCount) {
        this.favoritePrependCount--;
      }
    }
    if (filteredIndex >= 0 && filteredIndex < this.filteredItems.length && this.filteredItems[filteredIndex].uuid.id === uuid) {
      this.filteredItems.splice(filteredIndex, 1);
    }
    // 同步删除后的 items/filteredItems 快照与数据源一致，重建字母索引器
    this.buildIndexerData(this.favoritePrependCount);
    return true;
  }

  /**
   * 强制组件刷新
   */
  private updateUI() {
    hilog.debug(DOMAIN, TAG, 'Execute updateUI');
    // 保存当前首个可见项索引（LazyForEach 重建后像素偏移会被已加载内容截断，索引恢复更可靠）
    const savedIndex: number = this.firstVisibleIndex;
    // 重新更新当前分组
    if (this.currentGroup) {
      this.currentGroup = this.database?.getGroup(this.currentGroup.uuid);
    }
    // 合并分组和条目到一个数组
    this.items = [...this.currentGroup?.groups || [], ...this.currentGroup?.entries || []];
    KdbxUtils.sortBy(this.items, this.sortBy);
    // 如果在搜索状态，更新搜索结果
    if (this.isSearching && this.searchText.length > 0) {
      this.performSearch();
    } else if (this.isSearching) {
      this.filteredItems = [...this.items];
      this.refreshList();
    } else {
      // 非搜索状态，添加收藏数据（内部触发 refreshList）
      this.addFavorite();
    }
    this.childDbHintBarController.updateHint();
    // 恢复滚动位置
    this.restoreListScroll(savedIndex);
  }

  /**
   * 执行搜索
   */
  private performSearch() {
    if (!this.searchText || this.searchText.trim() === '') {
      // 如果搜索文本为空，显示所有分组和条目
      this.filteredItems = [...this.items];
      this.refreshList();
      return;
    }
    if (this.isSearching) {
      // 全局搜索模式：搜索整个数据库（排除回收站中的内容）
      this.filteredItems = [];

      if (this.database) {
        let result = KdbxUtils.searchInGroup(this.database.getDefaultGroup(), this.searchText, this.database, false);
        // 合并搜索结果：分组在前，条目在后
        this.filteredItems.push(...result.filteredGroups, ...result.filteredEntries);
        KdbxUtils.sortBy(this.filteredItems, this.sortBy);
      }
      this.refreshList();
    }
  }

  /**
   * 取消待执行的防抖搜索
   */
  private cancelPendingSearch(): void {
    if (this.searchDebounceTimer !== -1) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = -1;
    }
  }

  /**
   * 防抖搜索：全库搜索+排序+列表重建开销大，连续输入时仅在停顿 delay 毫秒后执行最后一次
   * @param delay 防抖延迟毫秒数
   */
  private scheduleSearch(delay: number): void {
    this.cancelPendingSearch();
    this.searchDebounceTimer = setTimeout(() => {
      this.searchDebounceTimer = -1;
      const startTime = Date.now();
      this.performSearch();
      hilog.debug(DOMAIN, TAG, 'debounced search "%{public}s": %{public}d results in %{public}d ms',
        this.searchText, this.filteredItems.length, Date.now() - startTime);
    }, delay);
  }

  /**
   * 获取分组下的条目数量
   * @param kdbxGroup 分组
   * @returns 分组下的条目数量
   */
  private groupItemCount(kdbxGroup: KdbxGroup) {
    if (!kdbxGroup) {
      return 0;
    }
    return kdbxGroup.groups.length + kdbxGroup.entries.length;
  }

  /**
   * 构建索引数据，快速定位条目开始索引
   */
  private buildIndexerData(startIndex?:number): void {
    this.indexerValues = [];
    this.indexerMap.clear();

    if (this.items.length === 0 || this.sortBy !== SortMode.NAME || this.isSearching) {
      return;
    }
    // 构建索引数据
    const indexer = KdbxUtils.buildIndexerData(UIUtils.getTarget(this.items), startIndex);
    this.indexerValues = indexer.indexerValues;
    this.indexerMap = indexer.indexerMap;
  }

  /**
   * 锁定数据库
   */
  private lockDatabase() {
    LockScreenService.showLockWindow(true);
  }

  /**
   * 执行搜索
   */
  private showSearch() {
    this.isSearching = true;
    this.searchText = '';
    this.filteredItems = [...this.items];
    this.refreshList();
    // 获取搜索历史
    this.loadSearchHistory();
    this.showSearchAnimate();
  }

  /**
   * 显示搜索动画
   */
  private showSearchAnimate() {
    this.getUIContext().animateTo({ curve: Curve.Ease, duration: 200 }, () => {
      if (this.isShowHistory()) {
        this.headerHeight = 108;
      } else {
        this.headerHeight = 48;
      }
    });
  }

  /**
   * 取消搜索，退出搜索状态并清空搜索结果
   */
  private cancelSearch() {
    this.cancelPendingSearch();
    this.isSearching = false;
    this.showSearchAnimate();
    this.searchText = '';
    this.filteredItems = [];
    this.refreshList();
  }

  /**
   * 添加搜索历史
   */
  private addAndGetSearchHistory() {
    if (!this.searchText) {
      return;
    }
    RecentFilesService.addSearchHistory(this.filePath, this.searchText).then(result => {
      this.loadSearchHistory();
    });
  }

  /**
   * 获取搜索历史
   */
  private loadSearchHistory() {
    if (this.isShowSearchHistory) {
      RecentFilesService.getSearchHistory(this.filePath).then(history => {
        this.searchHistory = history;
      });
    }
  }

  /**
   * 清空搜索历史
   */
  private clearSearchHistory() {
    if (!this.searchHistory) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.dialog_confirm_title'),
      message: $r('app.string.dialog_delete_confirm_message'),
      primaryButton: {
        value: $r('app.string.cancel_button_text'),
        action: () => {
        }
      },
      secondaryButton: {
        value: $r('app.string.confirm_button_text'),
        action: () => {
          RecentFilesService.clearSearchHistory(this.filePath).then(result => {
            this.searchHistory = [];
          });
        }
      }
    });
  }

  private isShowHistory(): boolean {
    return this.isSearching && this.isShowSearchHistory;
  }

  private routerBack() {
    // 在 Navigation 系统中,可以直接 pop
    this.navPathStack.pop();
  }

  /**
   * 数据库切换面板首选弹窗样式：
   * 窗口宽度 ≥600vp 时显式指定居中弹窗（带蒙层，点击蒙层默认关闭半模态）。
   * 宽度 ≥840vp 的默认样式为跟手弹窗（POPUP，允许窗外交互、无蒙层），
   * 点击空白区域事件会穿透到下层页面导致面板无法关闭，故需覆盖。
   */
  private switcherSheetPreferType(): SheetType {
    return this.windowInfo.windowWidthVp >= 600 ? SheetType.CENTER : SheetType.BOTTOM;
  }

  /**
   * 数据库切换面板内容（M3）：bindSheet 半模态
   */
  @Builder
  DatabaseSwitcherBuilder() {
    DatabaseSwitcherSheet({
      refreshTick: this.switcherRefreshTick,
      onRequestClose: () => {
        this.showDatabaseSwitcher = false;
      }
    })
  }

  build() {
    // alignContent: Bottom——悬浮提示条（未定位子节点）自动贴容器底部，免手动定位
    Stack({ alignContent: Alignment.Bottom }) {
      // 更多操作菜单
      if (this.showMoreMenu) {
        this.MoreActionsMenu()
      }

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
                  .id('input_search')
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
                    // 空文本立即恢复全量列表；非空防抖，避免每个按键触发一次全库搜索+排序+列表重建
                    if (value.trim() === '') {
                      this.cancelPendingSearch();
                      this.performSearch();
                    } else {
                      this.scheduleSearch(300);
                    }
                  })
                  .onSubmit((value: string) => {
                    this.cancelPendingSearch();
                    this.searchText = value;
                    this.performSearch();
                    this.addAndGetSearchHistory();
                  })
                  .onAppear(() => {
                    try {
                      this.getUIContext().getFocusController().requestFocus('input_search');
                    } catch (error) {
                      hilog.error(DOMAIN, TAG, 'Search input can not get focus: %{public}s', error?.message);
                    }
                  })
                  .onBlur(() => {
                    this.addAndGetSearchHistory();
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
                    this.cancelSearch();
                  })
              }
              .width('100%')

              // 显示搜索历史
              if (this.isShowHistory()) {
                Row() {
                  RelativeContainer() {
                    List() {
                      ForEach(this.searchHistory, (searchItem: string, index: number) => {
                        ListItem() {
                          Button(searchItem)
                            .height(34)
                            .fontSize(16)
                            .fontColor($r('app.color.text_primary'))
                            .backgroundColor($r("app.color.card_bg"))
                            .padding({ left: 10, right: 10 })
                            .onClick(() => {
                              this.searchText = searchItem;
                              this.performSearch();
                            })
                        }
                       }, (searchItem: string) => searchItem)
                    }
                    .padding({
                      left: 10,
                      right: 10,
                      top: 10,
                      bottom: 6
                    })
                    .listDirection(Axis.Horizontal)
                    .scrollBar(BarState.Off)
                    .width('100%')
                    .height('auto')

                    // 清空历史记录图标
                    Image($r('app.media.ic_delete'))
                      .width(22)
                      .height(22)
                      .margin({ right: 32, top: 16 })
                      .fillColor($r('app.color.button_bg_disabled'))
                      .borderRadius(4)
                      .alignRules({
                        middle: { anchor: "__container__", align: HorizontalAlign.End },
                        top: { anchor: "__container__", align: VerticalAlign.Top }
                      })
                      .onClick(() => {
                        this.clearSearchHistory();
                      })
                  }
                  .margin({ top: 4 })
                  .width('100%')
                  .backgroundColor($r("app.color.card_bg"))
                  .height(58)
                  .borderRadius(8)
                }.width('100%')
                .padding({ left: 12, right: 12 })
              }
            }
            .margin({ top: 4 })
            .width('100%')
          } else {
            Row() {
              Row() {
                if (this.showBack) {
                  Image($r("app.media.ic_angle_left"))
                    .width(28)
                    .height(28)
                    .margin({ left: 16 })
                    .fillColor($r('app.color.text_primary'))
                    .onClick(() => {
                      // 左侧返回按钮：返回到父分组
                      this.navigateToParentGroup();
                    })
                }
                // 数据库切换面板入口（M3）：标题与下拉箭头整体可点击，展开已打开库/子库切换半模态
                if (!this.isSelectionMode) {
                  Row() {
                    Text(this.titleName)
                      .fontSize(22)
                      .fontWeight(FontWeight.Medium)
                      .margin({ left: 16 })
                      .fontColor($r('app.color.text_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })

                    if(this.isShowingDatabaseName()){
                      Image($r('app.media.ic_angle_down'))
                        .width(24)
                        .height(24)
                        .fillColor(this.isCurrentDbChild ? $r('app.color.button_bg_blue') : $r('app.color.text_secondary'))
                        .margin({ left: 4 })
                        .id('btn_database_switcher')
                    }
                  }
                  .alignItems(VerticalAlign.Center)
                  .padding({ top: 6, bottom: 6 })
                  .onClick(() => {
                    if(this.isShowingDatabaseName()){
                      this.showDatabaseSwitcher = true;
                    }
                  })
                } else {
                  // 选择模式下显示已选数量
                  Text(`${this.titleName}(${this.selectedItems.size})`)
                    .fontSize(22)
                    .fontWeight(FontWeight.Medium)
                    .margin({ left: 16 })
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }
              .margin({ right: 25 })
              .layoutWeight(1)
              .flexShrink(1)
              .bindSheet($$this.showDatabaseSwitcher, this.DatabaseSwitcherBuilder(), {
                height: SheetSize.FIT_CONTENT,
                preferType: this.switcherSheetPreferType(),
                showClose: false,
                dragBar: true,
                onAppear: () => {
                  this.switcherRefreshTick++;
                }
              })

              // 选择模式下显示全选/取消全选按钮，否则显示常规按钮
              if (this.isSelectionMode) {
                Button(this.isAllSelected() ? $r('app.string.deselect_all_button') : $r('app.string.select_all_button'))
                  .height(32)
                  .fontSize(14)
                  .backgroundColor($r('app.color.card_bg'))
                  .fontColor($r('app.color.text_primary'))
                  .margin({ right: 16 })
                  .onClick(() => {
                    if (this.isAllSelected()) {
                      this.deselectAll();
                    } else {
                      this.selectAll();
                    }
                  })
              } else {
                Row() {
                  // 搜索按钮
                  Image($r('app.media.ic_search'))
                    .width(24)
                    .height(24)
                    .margin({ right: 12 })
                    .onClick(() => {
                      this.showSearch();
                    })
                  // 锁定数据库
                  Image($r('app.media.ic_lock'))
                    .width(24)
                    .height(24)
                    .margin({ right: 12 })
                    .fillColor($r('app.color.text_primary'))
                    .id('btn_lock_database')
                    .onClick(() => {
                      this.lockDatabase();
                    })
                  Image($r('app.media.ic_settings'))
                    .width(24)
                    .height(24)
                    .margin({ right: 16 })
                    .onClick(() => {
                       NavigationManager.getInstance().navigateBackToRoot('Settings');
                     })
                }
                .flexShrink(0)
                .width(112)
              }
            }
            .alignItems(VerticalAlign.Center)
            .width('100%')
            .layoutWeight(1)
          }
        }
        .width('100%')
        .height(this.headerHeight)

        // 顶部面包屑导航条（进入布局流，内容区自动下移，不遮挡条目）
        if (this.isBreadcrumbVisible && this.breadcrumbPosition === BreadcrumbPosition.TOP
          && !this.moveParam && !this.isSelectionMode) {
          BreadcrumbBar({
            navigationPath: this.navigationPath,
            scroller: this.breadcrumbScroller,
            onNavigate: (groupId: string) => {
              this.navigateToBreadcrumb(groupId);
            }
          })
        }

        if (this.isLoading) {
          // 加载中状态
          Column() {
            LoadingProgress()
              .width(50)
              .height(50)
              .color($r('app.color.primary'))

            Text($r("app.string.loading_message"))
              .fontSize(16)
              .margin({ top: 16 })
              .fontColor($r('app.color.text_primary'))
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r("app.color.bg_primary"))
        } else {
          // 使用 Stack 包裹以支持 AlphabetIndexer 悬浮
          Stack({ alignContent: Alignment.End }) {
            Refresh({ refreshing: $$this.isRefreshing, promptText: this.refreshText }) {
              // 数据库内容
              List({ space: 8, scroller: this.listScroller }) {
              // 没有数据
              if (this.items.length === 0) {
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
                // 分组信息显示（LazyForEach 按需加载：仅创建可视区+cachedCount 数量的行组件）
                LazyForEach(this.listSource, (item: KdbxGroup | KdbxEntry, index: number) => {
                  if (item instanceof KdbxGroup) {
                    ListItem() {
                      Stack({ alignContent: Alignment.TopEnd }) {
                        Row() {
                          Image(KdbxUtils.getIcon(item.icon, item.customIcon, $r('app.media.ic_folder_open')))
                            .width(36)
                            .height(36)
                            .margin(10)
                            // .fillColor(item.fgColor ? item.fgColor : undefined)
                          Column() {
                            Text(KdbxUtils.getFieldName(item.name))
                              .fontSize(18)
                              .textAlign(TextAlign.Start)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .flexGrow(1)
                              .maxLines(1)
                              .fontColor(item.fgColor || $r('app.color.text_primary'))
                            Text($r("app.string.group_items_message", this.groupItemCount(item)))
                              .fontSize(12)
                              .textAlign(TextAlign.Start)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .flexGrow(1)
                              .margin({ top: 4 })
                              .maxLines(1)
                              .fontColor(item.fgColor || $r('app.color.text_secondary'))
                          }
                          .flexGrow(1)
                          .alignItems(HorizontalAlign.Start)
                          .layoutWeight(1)

                          Image($r('app.media.ic_arrow_right'))
                            .width(28)
                            .height(28)
                            .margin({ right: 0 })
                            .fillColor(item.fgColor || $r('app.color.text_primary'))
                        }
                        .padding({ left: 2 })
                        .width('100%')

                        // 置顶标记
                        if (KdbxUtils.isPinned(item)) {
                          Polygon()
                            .points([[0, 0], [16, 0], [0, 16]])
                            .fill($r('app.color.button_bg_blue'))
                            .width(16)
                            .height(16)
                            .position({ x: 0, y: 6 })
                        }
                        // 收藏标记
                        if (KdbxUtils.isFavorite(item)) {
                          Image($r('app.media.ic_favorite'))
                            .width(16)
                            .height(16)
                            .fillColor($r('app.color.warn'))
                            .position({ x: -2, y: 24 })
                        }
                      }
                      .borderRadius(8)
                      .backgroundColor(this.selectedItems.has(item.uuid.id) ? $r("app.color.button_bg_blue") :
                        (item.bgColor || $r("app.color.card_bg")))
                      .padding({
                        left: 6,
                        right: 6,
                        top: 6,
                        bottom: 6
                      })
                      .onClick(() => {
                        if (this.isSelectionMode) {
                          this.toggleSelection(item);
                        } else {
                          if(this.isSearching){
                            this.cancelSearch();
                          }
                          // 判断是否是收藏项
                          const isFavorite = KdbxUtils.isFavorite(item);
                          // 点击分组时，直接在左侧列表中展开该分组
                          // 收藏的分组需要更新面包屑，收藏的条目不更新
                          this.navigateToGroup(item as KdbxGroup, !isFavorite || (item as KdbxGroup).parentGroup?.uuid.id !== this.currentGroup?.uuid.id);
                        }
                      })
                      // 长按弹出功能按钮组（收藏/置顶/编辑/选择/恢复/删除），选择模式下禁用
                      .gesture(
                        LongPressGesture()
                          .onAction((event: GestureEvent) => {
                            if (!this.isSelectionMode) {
                              this.showMoreActions(item, index, event);
                            }
                          })
                      )
                      .bindContextMenu(this.GroupContextMenu(item), ResponseType.RightClick)
                    }
                    .swipeAction({
                      end: {
                        builder: () => this.GroupSwipeActionButtons(index, item)
                      }
                    })
                    // 删除消失转场（定向删除时淡出上移，动画参数取自触发处的 animateTo）；
                    // 出现侧为 IDENTITY：整表刷新插入行时不播动画
                    .transition(
                      TransitionEffect.asymmetric(
                        TransitionEffect.IDENTITY,
                        TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -16 }))
                      )
                    )
                  } else {
                    ListItem() {
                      Stack({ alignContent: Alignment.TopEnd }) {
                        Row() {
                          Image(DateUtils.isExpired(item.times.expires, item.times.expiryTime) ? $r('app.media.C45_Expired') :
                            KdbxUtils.getIcon(item.icon, item.customIcon, $r('app.media.ic_file')))
                            .width(36)
                            .height(36)
                            .margin(10)
                            // .fillColor(item.fgColor ? item.fgColor : undefined)
                          Column() {
                            Text(this.getListItemTitle(item))
                              .fontSize(18)
                              .textAlign(TextAlign.Start)
                              .flexGrow(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .maxLines(1)
                              .fontColor(item.fgColor || $r('app.color.text_primary'))
                              .decoration({
                                type: (DateUtils.isExpired(item.times.expires, item.times.expiryTime) ? TextDecorationType.LineThrough :
                                  TextDecorationType.None)
                              })
                            Text(this.getListItemSubtitle(item))
                              .fontSize(12)
                              .textAlign(TextAlign.Start)
                              .flexGrow(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .maxLines(1)
                              .margin({ top: 4 })
                              .fontColor(item.fgColor || $r('app.color.text_secondary'))
                              .decoration({
                                type: (DateUtils.isExpired(item.times.expires, item.times.expiryTime) ? TextDecorationType.LineThrough :
                                  TextDecorationType.None)
                              })
                            // TOTP 字段展示
                            if (this.isListShowTotp) {
                              ForEach(KdbxUtils.getTotpUrl(item), (totpUrl: string, index: number) => {
                                TotpPreviewComponent({
                                  totpUrl: totpUrl,
                                  doClick: (value) => {
                                    ClipboardUtils.copyAutoClear(value);
                                    return false;
                                  }
                                })
                              });
                            }
                          }
                          .flexGrow(1)
                          .alignItems(HorizontalAlign.Start)
                          .layoutWeight(1)

                          Image($r('app.media.ic_arrow_right'))
                            .width(28)
                            .height(28)
                            .margin({ right: 0 })
                            .fillColor(item.fgColor || $r('app.color.text_primary'))
                        }
                        .padding({ left: 2 })
                        .width('100%')

                        // 置顶标记
                        if (KdbxUtils.isPinned(item)) {
                          Polygon()
                            .points([[0, 0], [16, 0], [0, 16]])
                            .fill($r('app.color.button_bg_blue'))
                            .width(16)
                            .height(16)
                            .position({ x: 0, y: 0 })
                        }
                        // 收藏标记
                        if (KdbxUtils.isFavorite(item)) {
                          Image($r('app.media.ic_favorite'))
                            .width(16)
                            .height(16)
                            .fillColor($r('app.color.warn'))
                            .position({ x: -2, y: 18 })
                        }
                      }
                      .borderRadius(8)
                      .backgroundColor(this.selectedItems.has(item.uuid.id) ? $r("app.color.button_bg_blue") :
                        (item.bgColor || $r("app.color.card_bg")))
                      .padding({
                        left: 6,
                        right: 6,
                        top: 6,
                        bottom: 6
                      })
                      .onClick(() => {
                        if (this.isSelectionMode) {
                          this.toggleSelection(item);
                        } else {
                          // 分栏模式下，判断右侧是否已显示当前条目
                          const isSplitMode = this.windowInfo.isSplitMode;
                          if (isSplitMode && this.selectedEntryId === item.uuid.id) {
                            // 右侧已显示当前条目，不重复添加
                            return;
                          }
                          // 更新选中的条目ID并导航
                          this.selectedEntryId = item.uuid.id;
                          // 记录当前分组滚动位置（覆盖页面触发的数据重建可能重置滚动）
                          this.saveCurrentScrollState();
                          const entryParam: EntryParam = { entryId: item.uuid.id, groupId: item.parentGroup?.uuid.id };
                          this.navPathStack.pushPathByName(PageConstants.PAGE_ENTRY_VIEW, entryParam);
                        }
                      })
                      // 长按弹出功能按钮组（收藏/置顶/编辑/选择/恢复/删除），选择模式下禁用
                      .gesture(
                        LongPressGesture()
                          .onAction((event: GestureEvent) => {
                            if (!this.isSelectionMode) {
                              this.showMoreActions(item, index, event);
                            }
                          })
                      )
                      .bindContextMenu(this.EntryContextMenu(item), ResponseType.RightClick)
                    }
                    .swipeAction({
                      end: {
                        builder: () => this.EntrySwipeActionButtons(index, item)
                      }
                    })
                    // 删除消失转场（定向删除时淡出上移，动画参数取自触发处的 animateTo）；
                    // 出现侧为 IDENTITY：整表刷新插入行时不播动画
                    .transition(
                      TransitionEffect.asymmetric(
                        TransitionEffect.IDENTITY,
                        TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -16 }))
                      )
                    )
                  }

                }, (item: KdbxGroup | KdbxEntry) => `${item.uuid.id}_${this.listVersion}`)
              }
              ListItem() {
                Row()
                  .height(60)
                  .width('100%')
                  .backgroundColor(Color.Transparent)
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
            .cachedCount(5)
            .onScrollIndex((firstIndex: number) => {
              // 实时维护首个可见项索引，供滚动位置记忆/恢复使用
              this.firstVisibleIndex = firstIndex;
            })
            .clipContent(ContentClipMode.SAFE_AREA)
            // 分组切换过渡动画：列表整体平移+淡入淡出
            .translate({ x: this.groupSwitchOffset })
            .opacity(this.groupSwitchOpacity)
          }
          .backgroundColor($r("app.color.bg_primary"))
          .refreshOffset(90)
          .pullToRefresh(this.isPullToRefresh)
          .onRefreshing(() => {
            this.refreshDatabase();
          })
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])

            // 索引条 - 悬浮在列表上方（仅名称排序且非搜索状态时显示）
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
                  const listIndex = this.indexerMap.get(this.indexerValues[index]);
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
      }
      .width('100%')
      .height('100%')
      .onAreaChange((oldArea: Area, newArea: Area) => {
        // 监听左侧导航栏区域变化
        // 在分栏模式下，当用户拖拽调整导航栏宽度时，这个回调会被触发
        const newWidth = Number(newArea.width);
        const newHeight = Number(newArea.height);
        let needUpdateBounds = false;

        if (newWidth > 0 && newWidth !== this.currentNavBarWidth) {
          // 更新当前导航栏宽度
          this.currentNavBarWidth = newWidth;

          // newWidth 已是实际可用宽度（分栏=导航栏宽，单列=屏宽），直接计算边界
          this.maxX = this.currentNavBarWidth - this.containerWidth;

          // 确保按钮在新边界内
          if (this.containerX > this.maxX) {
            this.containerX = Math.max(0, this.maxX - 22);
          }
        }

        // 监听高度变化，更新Y边界
        if (newHeight > 0 && newHeight !== this.screenHeight) {
          this.screenHeight = newHeight;
          this.maxY = this.screenHeight - this.containerHeight - 16; // 距离底部保留16vp的安全距离

          // 确保按钮在新边界内
          if (this.containerY > this.maxY) {
            this.containerY = Math.max(0, this.maxY - 32);
          } else if (this.containerY < 0) {
            this.containerY = 32;
          }
        }
      })

      // 底部提示条浮层（M1 到期提醒 + M5 子数据库配置提示条）
      // 未定位子节点 + 根 Stack alignContent: Bottom → 贴容器底部悬浮，不占布局：
      // 列表满高、经 expandSafeArea 延伸到安全区，条目从提示条后方穿过；
      // 面包屑在底部时整体上移 36vp 避让
      Column({ space: 8 }) {
        // 条目到期提醒条（M1）：评估/显示/隐藏逻辑均封装在组件内
        ExpiryHintBar({
          controller: this.expiryHintBarController,
          currentGroup: this.currentGroup,
          moveMode: this.moveParam !== undefined,
          selectionMode: this.isSelectionMode
        })

        // 子数据库配置提示条（M5）：判定/显示/隐藏逻辑均封装在组件内
        ChildDbHintBar({
          controller: this.childDbHintBarController,
          currentGroup: this.currentGroup,
          moveMode: this.moveParam !== undefined,
          selectionMode: this.isSelectionMode
        })
      }
      .width('100%')
      .translate({
        y: this.isBreadcrumbVisible && this.breadcrumbPosition === BreadcrumbPosition.BOTTOM ? -36 : 0
      })
      // 高于 DraggableFabCluster 的 zIndex(999)：提示条弹出时「查看」等操作按钮不被悬浮按钮遮挡
      .zIndex(1000)

      // 点击空白区域隐藏添加按钮
      Column()
        .width('100%')
        .height('100%')
        .onClick(() => {
          this.showAddButtons = false;
        })
        .visibility(this.showAddButtons ? Visibility.Visible : Visibility.None)

      // 可拖拽的悬浮按钮组（拖拽/展开状态封装在组件内）
      DraggableFabCluster({
        showAddButtons: this.showAddButtons,
        maxX: this.maxX,
        maxY: this.maxY,
        visible: !this.moveParam && !this.isSelectionMode,
        isLoading: this.isLoading,
        isTanEntryEnabled: this.isTanEntryEnabled,
        onAddGroup: () => {
          this.editingGroupIndex = -1;
          this.newGroupName = "";
          this.dialogController.open();
        },
        onAddEntry: () => {
          // 使用 Navigation 导航，在分栏模式下会在右侧内容区显示
          const entryParam: EntryParam = {
            groupId: this.currentGroup?.uuid.id
          };
          this.navPathStack.pushPathByName(PageConstants.PAGE_ENTRY_EDIT, entryParam);
        },
        onCreateFromTemplate: () => {
          this.openTemplateSelector();
        },
        onAddTan: () => {
          this.tanWizardDialogController.open();
        },
        onShowTotp: () => {
          // 清空 TotpView 的导航栈，确保右侧分栏为空
          const totpNavPathStack = NavigationManager.getInstance().getNavPathStackByRoot('TotpView');
          if (totpNavPathStack) {
            totpNavPathStack.clear();
          }
          // 切换到 TOTP 根页面
          NavigationManager.getInstance().navigateBackToRoot('TotpView');
        }
      })

      // 底部面包屑导航条（绝对定位浮层，贴容器底部上方 36vp，不影响内容区起点）
      if (this.isBreadcrumbVisible && this.breadcrumbPosition === BreadcrumbPosition.BOTTOM) {
        BreadcrumbBar({
          navigationPath: this.navigationPath,
          scroller: this.breadcrumbScroller,
          onNavigate: (groupId: string) => {
            this.navigateToBreadcrumb(groupId);
          }
        })
        .position({ x: 0, y: '100%' })
        .translate({ y: -36 })
        .visibility((this.moveParam || this.isSelectionMode) ? Visibility.None : Visibility.Visible)
      }

      // 移动模式下的底部浮动按钮
      if (this.moveParam) {
        MoveModeBar({
          onMoveHere: () => {
            this.moveItemToCurrentGroup();
          },
          onCancel: () => {
            // 取消移动模式并返回源分组
            this.exitMoveMode();
          }
        })
      }

      // 批量选择模式下的底部操作栏
      if (this.isSelectionMode) {
        SelectionModeBar({
          hasSelection: this.selectedItems.size > 0,
          showRestore: this.isViewingRecycleBin(),
          onBatchRestore: () => {
            this.executeBatchRestore();
          },
          onBatchMove: () => {
            this.startBatchMove();
          },
          onBatchDelete: () => {
            this.confirmBatchDelete();
          },
          onCancel: () => {
            this.exitSelectionMode();
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r("app.color.bg_primary"))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
