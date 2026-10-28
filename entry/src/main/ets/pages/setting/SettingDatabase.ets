import KdbxSaveService from '../../services/kdbx/KdbxSaveService';
import { KdbxUuid } from 'kdbxweb';
import { CipherId } from 'kdbxweb/src/main/ets/defs/consts';
import { NavigationManager, ResourceManager } from '../../common/utils';
import { PageConstants } from '../../common/constants/PageConstants';
import { FileService } from '../../services/FileService';
import { SettingsService } from '../../services/SettingsService';
import { DatabaseImportSection } from '../../components/DatabaseImportSection';
import { DatabaseExportSection } from '../../components/DatabaseExportSection';

// SettingDatabase页面的Builder函数
@Builder
export function SettingDatabaseBuilder(name: string, param: Object): void {
  SettingDatabasePage()
}

@Component
struct SettingDatabasePage {
  build() {
    NavDestination() {
      SettingDatabaseContent()
    }
    .title($r('app.string.Settings_database'))
    .backgroundColor($r('app.color.bg_primary'))
  }
}

@Component
struct SettingDatabaseContent {
  private navManager: NavigationManager = NavigationManager.getInstance();
  private navPathStack: NavPathStack = NavigationManager.getInstance().getNavPathStack()!;
  @State isDatabaseValid: boolean = false;
  @State algorithmType: ResourceStr = ResourceManager.getString($r("app.string.please_select"));

  aboutToAppear(): void {
    // 检查数据库是否有效
    const dbFileParam = FileService.getDbFileParam();
    this.isDatabaseValid = dbFileParam && dbFileParam.database !== undefined;
    if (this.isDatabaseValid) {
      this.algorithmType =
        this.algorithmOptions[this.algorithmOptions.findIndex((item) => item.type === dbFileParam.database.header.dataCipherUuid?.id)].value;
    }
  }

  // 重新加密算法
  private resetDatabaseAlgorithm(algorithmId: string) {
    FileService.getDatabase().header.dataCipherUuid = new KdbxUuid(algorithmId);
    // 保存数据库
    KdbxSaveService.saveDatabaseFromUi();
  }

  // 加密算法选项
  private algorithmOptions: Array<AlgorithmOptions> = [
    { value: $r('app.string.Settings_database_algorithm_aes'), type: CipherId.Aes },
    { value: $r('app.string.Settings_database_algorithm_chacha20'), type: CipherId.ChaCha20 }
  ];

  build() {
    Column() {
      // 设置内容（弹框中显示，无需导航栏）

      List() {
        // 密码相关功能
        if (this.isDatabaseValid) {
          ListItemGroup() {
            // 修改主密码
            ListItem() {
              Row() {
                Text($r("app.string.change_password"))
                  .fontSize(16)
                  .flexGrow(1)
                Image($r('app.media.ic_arrow_right'))
                  .width(20)
                  .height(20)
                  .fillColor($r('app.color.text_primary'))
              }
              .width('100%')
              .padding(16)
              .onClick(() => {
                // 导航到修改主密码页面（右侧分栏展示）
                this.navPathStack.pushPathByName(PageConstants.PAGE_CHANGE_PASSWORD, null);
              })
            }

            // 数据库算法
            ListItem() {
              Row() {
                Text($r("app.string.Settings_database_algorithm"))
                  .fontSize(16)
                  .flexGrow(1)
                Blank()
                Column() {
                  Select(this.algorithmOptions)
                    .value(this.algorithmType)
                    .font({ size: 16 })
                    .selectedOptionFont({ size: 16 })
                    .optionFont({ size: 16 })
                    .backgroundColor($r("app.color.card_bg"))
                    .onSelect(async (index: number) => {
                      this.resetDatabaseAlgorithm(this.algorithmOptions[index].type);
                    })
                    .padding({ right: 0 })
                }.width('70%')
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

            // 密钥派生函数
            ListItem() {
              Row() {
                Text($r("app.string.Settings_database_encryption_key"))
                  .fontSize(16)
                  .flexGrow(1)
                Image($r('app.media.ic_arrow_right'))
                  .width(20)
                  .height(20)
                  .fillColor($r('app.color.text_primary'))
              }
              .width('100%')
              .padding(16)
              .onClick(() => {
                // 与修改主密码一致：导航到独立页面而非弹框
                this.navManager.navigateTo(PageConstants.PAGE_SETTING_DATABASE_KEY_FUNCTION);
              })
            }
          }
          .margin({ top: 12, bottom: 12 })
          .backgroundColor($r("app.color.card_bg"))
          .borderRadius(12)
          .divider({
            strokeWidth: 1,
            color: $r('app.color.divider'),
          })

          // 数据库元数据设置
          ListItemGroup() {
            ListItem() {
              Row() {
                Text($r("app.string.Settings_database_metadata"))
                  .fontSize(16)
                  .flexGrow(1)
                Image($r('app.media.ic_arrow_right'))
                  .width(20)
                  .height(20)
                  .fillColor($r('app.color.text_primary'))
              }
              .width('100%')
              .padding(16)
              .onClick(() => {
                // 导航到数据库元数据设置页面（右侧分栏展示）
                this.navPathStack.pushPathByName(PageConstants.PAGE_SETTING_DATABASE_META, null);
              })
            }

            // 自定义图标
            ListItem() {
              Row() {
                Text($r("app.string.Settings_custom_icons"))
                  .fontSize(16)
                  .flexGrow(1)
                Image($r('app.media.ic_arrow_right'))
                  .width(20)
                  .height(20)
                  .fillColor($r('app.color.text_primary'))
              }
              .width('100%')
              .padding(16)
              .onClick(() => {
                // 导航到自定义图标管理页面（右侧分栏展示）
                this.navPathStack.pushPathByName(PageConstants.PAGE_SETTING_CUSTOM_ICONS, null);
              })
            }

            // 默认保护字段
            ListItem() {
              Row() {
                Text($r("app.string.Settings_default_protected_field"))
                  .fontSize(16)
                  .flexGrow(1)
                Image($r('app.media.ic_arrow_right'))
                  .width(20)
                  .height(20)
                  .fillColor($r('app.color.text_primary'))
              }
              .width('100%')
              .padding(16)
              .onClick(() => {
                // 导航到默认保护字段设置页面（右侧分栏展示）
                this.navPathStack.pushPathByName(PageConstants.PAGE_SETTING_DATABASE_PROTECTED_FIELD, null);
              })
            }

            // 清理数据库
            ListItem() {
              Row() {
                Text($r("app.string.Settings_clean_database"))
                  .fontSize(16)
                  .flexGrow(1)
                Image($r('app.media.ic_arrow_right'))
                  .width(20)
                  .height(20)
                  .fillColor($r('app.color.text_primary'))
              }
              .width('100%')
              .padding(16)
              .onClick(() => {
                // 导航到清理数据库页面（右侧分栏展示）
                this.navPathStack.pushPathByName(PageConstants.PAGE_SETTING_DATABASE_CLEAN, null);
              })
            }

            // 子数据库管理（子数据库功能禁用时隐藏）
            if (SettingsService.isChildDbEnable()) {
              ListItem() {
                Row() {
                  Text($r("app.string.child_dbs_title"))
                    .fontSize(16)
                    .flexGrow(1)
                  Image($r('app.media.ic_arrow_right'))
                    .width(20)
                    .height(20)
                    .fillColor($r('app.color.text_primary'))
                }
                .width('100%')
                .padding(16)
                .onClick(() => {
                  // 导航到子数据库管理页面（右侧分栏展示）
                  this.navPathStack.pushPathByName(PageConstants.PAGE_CHILD_DATABASES, null);
                })
              }
            }
          }
          .margin({ top: 12, bottom: 12 })
          .backgroundColor($r("app.color.card_bg"))
          .borderRadius(12)
          .divider({
            strokeWidth: 1,
            color: $r('app.color.divider'),
          })


          // 数据库导出
          ListItemGroup() {
            ListItem() {
              DatabaseImportSection()
            }

            ListItem() {
              DatabaseExportSection()
            }
          }
          .margin({ top: 12, bottom: 12 })
          .backgroundColor($r("app.color.card_bg"))
          .borderRadius(12)
          .divider({ strokeWidth: 1, color: $r('app.color.divider') })
        } else {
          ListItem() {
            Text($r('app.string.database_not_opened'))
              .fontSize(16)
              .margin({ top: 20, bottom: 12 })
              .textAlign(TextAlign.Center)
              .width('100%')
              .fontColor($r('app.color.text_secondary'))
          }
        }
      }
      .width('100%')
      .height('auto')
      .layoutWeight(1)
      .padding({ left: 12, right: 12, top: 4 })
      .clipContent(ContentClipMode.SAFE_AREA)
    }
      .width('100%')
      .height('100%')
      .backgroundColor($r("app.color.bg_primary"))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}

export interface AlgorithmOptions {
  value: ResourceStr;
  type: string;
}
