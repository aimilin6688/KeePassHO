import { FileService } from '../services/FileService';
import { SettingsService, UnlockAuthType } from '../services/SettingsService';
import { AuthType, DbFileParam } from '../services/TypeDefined';
import { AuthService, AuthServiceCallback } from '../services/AuthService';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { FocusController } from '@ohos.arkui.UIContext';
import { CommonUtils, NavigationManager, WindowUtils } from '../common/utils';
import { PageConstants } from '../common/constants/PageConstants';
import { common } from '@kit.AbilityKit';
import { LockScreenService } from '../services/LockScreenService';
import { EventBus } from '../services/EventBus';

// 导航参数接口
interface PasswordParam {
  filePath: string;
}

const DOMAIN = 0x0000;
const TAG = 'UnLockDatabase';

@Entry
@Component
struct UnLockDatabase {
  @State quickLockPasswordLength: number = SettingsService.KEY_SECURITY_QUICK_LOCK_PASSWORD_LENGTH_DEFAULT;
  @State defaultAuthType: UnlockAuthType = SettingsService.KEY_SECURITY_AUTH_DEFAULT_TYPE_DEFAULT;
  @State quickPassword: string = '';
  @State isKeyfileOnlyMode: boolean = false; // 是否为仅密钥文件模式
  private isLocked: boolean = false; // 是否为锁定状态（从锁定按钮进入）
  private dbFileParam: DbFileParam = FileService.getDbFileParam();
  private isFingerprintSupport: boolean = AuthService.isFingerprintSupportAndEnabled();
  private isFaceSupport: boolean = AuthService.isFaceSupportAndEnabled();
  private focusController: FocusController = new FocusController();

  aboutToAppear(): void {
    // 从 AppStorage 读取锁定标记，替代 router.getParams()
    this.isLocked = AppStorage.get<boolean>('lockIsManual') ?? false;
  }

  onPageShow(): void {
    this.initPageState();
  }

  /**
   * 拦截返回手势：锁屏状态下不允许返回
   */
  onBackPress(): boolean {
    return true;
  }

  /**
   * 页面显示处理（挂载时及应用切前台时触发）
   */
  private initPageState(): void {
    // 判断是否为仅密钥文件模式
    this.isKeyfileOnlyMode = AuthType.isKeyfileOnly(this.dbFileParam.authType);
    // 原有密码模式逻辑
    SettingsService.get(SettingsService.KEY_SECURITY_QUICK_LOCK_PASSWORD_LENGTH, this.quickLockPasswordLength, (value) => {
      this.quickLockPasswordLength = value;
    });
    // 默认认证方式
    SettingsService.get(SettingsService.KEY_SECURITY_AUTH_DEFAULT_TYPE, this.defaultAuthType, (value) => {
      this.defaultAuthType = value;
      // 如果是锁定状态，跳过自动认证，等待用户主动触发
      if (!this.isLocked) {
        this.startAuth();
      }
    });
    WindowUtils.onPageShow(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  /**
   * 解锁成功后导航。
   * 通过 EventBus 通知 LockScreenService 销毁锁屏子窗口，恢复主窗口
   */
  private navigateAfterUnlock(): void {
    EventBus.emit(LockScreenService.EVENT_LOCK_ACTION, 'unlock');
  }

  /**
   * 快速解锁
   */
  private quickUnlock() {
    if (this.isKeyfileOnlyMode) {
      this.startAuth();
      return;
    }
    if (!this.quickPassword) {
      CommonUtils.showToast({ message: $r('app.string.password_placeholder') });
      return
    }
    let password = this.dbFileParam.password;
    // 检查密码是否存在
    if (!password) {
      hilog.warn(DOMAIN, TAG, 'Password is null or undefined');
      CommonUtils.showToast({ message: $r('app.string.password_error') });
      return;
    }
    // 密码长度 <= 快速解锁密码要求长度
    if (password.length <= this.quickLockPasswordLength) {
      if (password.lastIndexOf(this.quickPassword) != -1) {
        return this.navigateAfterUnlock();
      } else {
        CommonUtils.showToast({ message: $r('app.string.password_error') });
        return;
      }
    }
    // 密码长度 > 快速解锁密码要求长度
    if (this.quickPassword.length < this.quickLockPasswordLength) {
      CommonUtils.showToast({ message: $r('app.string.password_length_error') });
      return;
    }
    if (password.lastIndexOf(this.quickPassword) != -1) {
      return this.navigateAfterUnlock();
    } else {
      CommonUtils.showToast({ message: $r('app.string.password_error') });
      return;
    }
  }

  private closeDatabase() {
    FileService.close();
    EventBus.emit(LockScreenService.EVENT_LOCK_ACTION, 'close_database');
  }

  /**
   * 开始认证
   */
  private startAuth() {
    // 是否支持指纹验证
    if (this.defaultAuthType === UnlockAuthType.FINGERPRINT) {
      this.startFingerprintAuth();
    }
    // 是否支持人脸验证
    if (this.defaultAuthType === UnlockAuthType.FACE) {
      this.startFaceAuth();
    }
    // 默认密码解锁
    if (this.defaultAuthType === UnlockAuthType.PASSWORD) {
      this.startPasswordAuth();
    }
  }

  /**
   * 开始指纹验证
   */
  private startFingerprintAuth() {
    if (SettingsService.isFingerprintAuthEnable()) {
      AuthService.startFingerprintAuth(this.authServiceCallback());
    } else {
      this.passwordInputFocus();
    }
  }

  /**
   * 开始人脸认证
   */
  private startFaceAuth() {
    if (SettingsService.isFaceAuthEnable()) {
      AuthService.startFaceAuth(this.authServiceCallback());
    } else {
      this.passwordInputFocus();
    }
  }

  /**
   * 开始密码认证
   */
  private startPasswordAuth() {
    // 仅密钥文件模式，直接跳转到密码页面
    if (this.isKeyfileOnlyMode) {
      const passwordParam: PasswordParam = { filePath: this.dbFileParam.filePath };
      NavigationManager.getInstance().getNavPathStack()?.pushPathByName(PageConstants.PAGE_PASSWORD, passwordParam);
    } else {
      this.passwordInputFocus();
    }
  }

  private authServiceCallback() {
    return {
      onSuccess: (result) => {
        this.navigateAfterUnlock();
      },
      onError: (error) => {
        hilog.info(DOMAIN, TAG, 'Fingerprint auth error: ' + error.message);
      }
    } as AuthServiceCallback;
  }

  /**
   * 密码输入框获取焦点
   */
  private passwordInputFocus() {
    // 仅密钥文件模式下快速密码输入框未挂载，跳过焦点请求
    if (this.isKeyfileOnlyMode) {
      return;
    }
    try {
      this.focusController.requestFocus('input_quick_password');
    } catch (error) {
      hilog.info(DOMAIN, TAG, 'FocusController quickPasswordInput error: ' + error.message);
    }
  }

  build() {
    Column() {
      // 参考 Password 页断点栅格：小屏全屏展示，大屏（PC）居中窄栏
      GridRow({
        columns: { xs: 2, sm: 5, md: 8, lg: 12, xl: 12, xxl: 12 },
        breakpoints: {
          value: ['320vp', '600vp', '840vp'],
          reference: BreakpointsReference.WindowSize
        }
      }) {
        GridCol({
          span: { xs: 2, sm: 5, md: 6, lg: 6, xl: 4, xxl: 4 },
          offset: { xs: 0, sm: 0, md: 1, lg: 3, xl: 4, xxl: 4 }
        }) {
          Column() {
            // 主要内容区域
            Column() {
              // Logo或应用图标
              Image($r('app.media.startIcon'))
                .width(90)
                .height(90)
                .margin({ top: 60, bottom: 40 })

              Text($r('app.string.quick_unlock'))
                .fontSize(22)
                .width('100%')
                .fontColor($r('app.color.text_primary'))

              Text(this.dbFileParam.fileName)
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')
                .margin({ top: 8 })

              // 非仅密钥文件模式，显示快速解锁密码输入框
              if (!this.isKeyfileOnlyMode) {
                Column() {
                  Text($r('app.string.input_quick_unlock_password', this.quickLockPasswordLength))
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .margin({ bottom: 8 })
                    .alignSelf(ItemAlign.Start)

                  TextInput({ text: this.quickPassword })
                    .width('100%')
                    .id('input_quick_password')
                    .type(InputType.Password)
                    .fontSize(16)
                    .enableAutoFill(false)
                    .fontColor($r('app.color.text_primary'))
                    .borderRadius(8)
                    .onChange((value) => {
                      this.quickPassword = value;
                    })
                    .onSubmit(() => {
                      this.quickUnlock();
                    })
                }
                .width('100%')
                .margin({ top: 16 })
              }
            }
            .width('90%')
            .justifyContent(FlexAlign.Start)
            .layoutWeight(1)
            // 底部留出悬浮按钮栏等高空间，防止最后的内容被按钮遮挡
            .padding({ left: 16, right: 16, bottom: 70 })

            Row() {
              if (this.isFingerprintSupport) {
                Text($r('app.string.auth_by_fingerprint'))
                  .fontSize(16)
                  .fontColor($r('app.color.button_bg_blue'))
                  .margin({ bottom: 8, left: 8, right: 8 })
                  .decoration({
                    type: TextDecorationType.Underline,
                    color: $r('app.color.button_bg_blue')
                  })
                  .onClick(() => {
                    this.startFingerprintAuth();
                  })
              }

              if (this.isFaceSupport) {
                Text($r('app.string.auth_by_face'))
                  .fontSize(16)
                  .fontColor($r('app.color.button_bg_blue'))
                  .margin({ bottom: 8, left: 8, right: 8 })
                  .decoration({
                    type: TextDecorationType.Underline,
                    color: $r('app.color.button_bg_blue')
                  })
                  .onClick(() => {
                    this.startFaceAuth();
                  })
              }
            }
            .justifyContent(FlexAlign.Center)
            .width('90%')
            .position({ x: '5%', y: '100%' })
            .translate({ y: -100 }) // 调整位置，确保正确显示

            // 操作按钮
            Row() {
              // 关闭数据库
              Button() {
                Row() {
                  Image($r('sys.media.ohos_ic_public_cancel_filled'))
                    .width(20)
                    .height(20)
                    .fillColor($r('app.color.button_text'))
                    .margin({ right: 8 })

                  Text($r('app.string.close_button_text'))
                    .fontSize(16)
                    .fontColor($r('app.color.button_text'))
                }
                .width('100%')
                .justifyContent(FlexAlign.Center)
              }
              .width('45%')
              .height(40)
              .borderRadius(20)
              .backgroundColor(Color.Gray)
              .id('btn_close_database')
              .onClick(() => {
                this.closeDatabase();
              })

              Blank()
              // 解锁按钮
              Button() {
                Row() {
                  Image($r('app.media.ic_check'))
                    .width(20)
                    .height(20)
                    .fillColor($r('app.color.button_text'))
                    .margin({ right: 8 })

                  Text($r('app.string.unlock'))
                    .fontSize(16)
                    .fontColor($r('app.color.button_text'))
                }
                .width('100%')
                .justifyContent(FlexAlign.Center)
              }
              .width('45%')
              .height(40)
              .borderRadius(20)
              .backgroundColor($r('app.color.button_bg_blue'))
              .id('btn_quick_unlock')
              .onClick(() => {
                this.quickUnlock();
              })
            }
            .width('90%')
            .height(60)
            .backgroundColor(Color.Transparent)
            .padding({
              top: 8,
              bottom: 8,
              left: 16,
              right: 16
            })
            // 脱离文档流悬浮，上移量 = 自身高度 60 + 底部留白 16
            .position({ x: '5%', y: '100%' })
            .translate({ y: -70 })
          }
          .width('100%')
          .height('100%')
        }
        .height('100%')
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