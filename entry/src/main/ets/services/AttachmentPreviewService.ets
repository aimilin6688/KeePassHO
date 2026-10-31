import { filePreview } from '@kit.PreviewKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { FilenameUtils } from '../common/utils/FilenameUtils';

const DOMAIN = 0xFF00;
const TAG = 'AttachmentPreviewService';
/** 预览临时文件名前缀（cacheDir 内识别与清理标记） */
const PREVIEW_TEMP_PREFIX: string = 'preview_';
/** 临时文件名非法字符（Windows 风格 + 路径分隔符），替换为下划线 */
const UNSAFE_NAME_PATTERN: RegExp = /[\\/:*?"<>|\s]/g;

/**
 * 扩展名 → mimeType 映射（仅收录 Preview Kit 官方支持列表内的类型；
 * Office 文档预览由 WPS 提供，mimeType 必须与文件类型严格一致，否则无法打开）
 */
const MIME_MAP: Record<string, string> = {
  // 文本
  'txt': 'text/plain', 'cpp': 'text/x-c++src', 'c': 'text/x-csrc', 'h': 'text/x-chdr', 'java': 'text/x-java',
  'xhtml': 'application/xhtml+xml', 'xml': 'text/xml', 'html': 'text/html', 'htm': 'text/html',
  'md': 'text/plain', 'log': 'text/plain', 'csv': 'text/csv', 'json': 'text/plain',
  // 图片
  'jpg': 'image/jpeg', 'jpeg': 'image/jpeg', 'png': 'image/png', 'gif': 'image/gif',
  'webp': 'image/webp', 'bmp': 'image/bmp', 'svg': 'image/svg+xml',
  // 音频
  'mp3': 'audio/mpeg', 'm4a': 'audio/mp4a-latm', 'aac': 'audio/aac', 'ogg': 'audio/ogg', 'wav': 'audio/x-wav',
  // 视频
  'mp4': 'video/mp4', 'mkv': 'video/x-matroska', 'ts': 'video/mp2ts',
  // 文档
  'pdf': 'application/pdf',
  // Office
  'doc': 'application/msword',
  'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xls': 'application/vnd.ms-excel',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'ppt': 'application/vnd.ms-powerpoint',
  'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'ofd': 'general.ofd'
};

/** 预览失败原因：附件内容为空 */
export const ERR_EMPTY_ATTACHMENT: string = 'empty_attachment';
/** 预览失败原因：文件类型不支持预览 */
export const ERR_UNSUPPORTED_TYPE: string = 'unsupported_type';

/**
 * 附件预览服务：
 * 附件二进制写入应用沙箱缓存目录（cacheDir），经 Preview Kit（filePreview）拉起系统预览窗口查看，
 * 支持 txt/word/excel/ppt/pdf/图片/音视频/html 等类型（Office 由 WPS 提供，仅中国境内可用）。
 * 注意：必须写入应用级缓存目录（ApplicationContext.cacheDir，/data/storage/el2/base/cache）。
 * 不能写入 HAP 级目录（UIAbilityContext 的 tempDir/cacheDir，
 * /data/storage/el2/base/haps/entry/{temp,cache}，进程私有挂载路径）——
 * 预览服务（com.huawei.hmos.hipreview）是独立进程，经 URI 物理路径解析后读取不到
 * （file_api OpenByFileDataUri 报 13900002 ENOENT），会报"该文件可能已移动或者重命名"。
 * 临时文件为已解密的敏感内容：预览成功后清理历史临时文件（预览窗口单例，任意时刻至多保留一个）；
 * 页面销毁时若预览窗口已关闭，则全部清理。
 */
export class AttachmentPreviewService {

  /**
   * 预览附件（写入临时文件后拉起系统文件预览窗口）
   * @param context UIAbility 上下文
   * @param fileName 附件文件名（保留后缀供系统识别格式）
   * @param buffer 附件内容
   */
  public static async preview(context: common.UIAbilityContext, fileName: string, buffer: ArrayBuffer): Promise<void> {
    if (!buffer || buffer.byteLength <= 0) {
      return Promise.reject(new Error(ERR_EMPTY_ATTACHMENT));
    }
    const mimeType = AttachmentPreviewService.getMimeType(fileName);
    if (!mimeType) {
      return Promise.reject(new Error(ERR_UNSUPPORTED_TYPE));
    }
    const tempPath = AttachmentPreviewService.writeTempFile(context, fileName, buffer);
    const previewInfo: filePreview.PreviewInfo = {
      title: fileName,
      uri: fileUri.getUriFromPath(tempPath),
      mimeType: mimeType
    };
    try {
      await filePreview.openPreview(context, previewInfo);
      // 预览窗口已切换展示新文件，历史临时文件不再被引用，清理（保留本次文件）
      AttachmentPreviewService.cleanupHistoryTempFiles(context, tempPath);
    } catch (error) {
      AttachmentPreviewService.deleteTempFile(tempPath);
      const err = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'open preview failed: %{public}s', `code=${err?.code}, message=${err?.message}`);
      return Promise.reject(err);
    }
  }

  /**
   * 空闲时清理全部预览临时文件（预览窗口未展示时调用；窗口展示中的文件保留）
   */
  public static async cleanupIfIdle(context: common.UIAbilityContext): Promise<void> {
    try {
      const displaying = await filePreview.hasDisplayed(context);
      if (!displaying) {
        AttachmentPreviewService.cleanupHistoryTempFiles(context, '');
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'cleanup idle preview temp files failed: %{public}s', `${error}`);
    }
  }

  /**
   * 获取文件扩展名对应的 mimeType（仅返回 Preview Kit 支持的类型，未收录返回空串）
   */
  private static getMimeType(fileName: string): string {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return MIME_MAP[ext] ?? '';
  }

  /**
   * 预览临时文件目录：应用级缓存目录（ApplicationContext.cacheDir）
   */
  private static getPreviewDir(context: common.UIAbilityContext): string {
    return context.getApplicationContext().cacheDir;
  }

  /**
   * 写入预览临时文件（应用级 cacheDir 跨进程可见；时间戳前缀防冲突；文件名保留原始后缀供系统识别格式）
   */
  private static writeTempFile(context: common.UIAbilityContext, fileName: string, buffer: ArrayBuffer): string {
    const safeName = fileName.replace(UNSAFE_NAME_PATTERN, '_') || 'attachment';
    const tempPath = `${AttachmentPreviewService.getPreviewDir(context)}/${PREVIEW_TEMP_PREFIX}${Date.now()}_${safeName}`;
    try{
      const file = fs.openSync(tempPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, buffer);
      } finally {
        fs.closeSync(file);
      }
    } catch (err){
      hilog.error(DOMAIN, TAG, 'write temp file failed: %{public}s', `code=${err?.code}, message=${err?.message}`);
    }
    return tempPath;
  }

  /**
   * 清理应用级 cacheDir 内历史预览临时文件（保留 excludePath 指定的当前文件；传空串全部清理）
   */
  private static cleanupHistoryTempFiles(context: common.UIAbilityContext, excludePath: string): void {
    try {
      const cacheDir = AttachmentPreviewService.getPreviewDir(context);
      const names = fs.listFileSync(cacheDir);
      for (const name of names) {
        if (!name.startsWith(PREVIEW_TEMP_PREFIX)) {
          continue;
        }
        const path = `${cacheDir}/${name}`;
        if (path === excludePath) {
          continue;
        }
        AttachmentPreviewService.deleteTempFile(path);
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'cleanup history preview temp files failed: %{public}s', `${error}`);
    }
  }

  /**
   * 删除临时文件（不存在或删除失败仅记录日志，不影响预览流程）
   */
  private static deleteTempFile(path: string): void {
    try {
      if (path && fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'delete preview temp file failed: %{public}s', `${error}`);
    }
  }
}
