import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'ImageThumbUtils';

/** 缩略图解码目标最长边（px）：覆盖 2~3 倍密度下约 160vp 高的卡片显示，控制峰值内存 */
const THUMB_MAX_EDGE: number = 512;

/**
 * 图片缩略图解码工具：
 * ArrayBuffer 经 Image Kit 按最长边降采样解码为 PixelMap（保持宽高比，防大图解码峰值内存过高），
 * GIF 解码首帧作静态缩略图；解码失败返回 undefined，由调用方回退原展示样式。
 */
export class ImageThumbUtils {
  /**
   * 解码图片缓冲为缩略图 PixelMap（最长边超过 512px 时降采样）
   * @param buffer 图片二进制内容
   * @returns 缩略图；内容无效或解码失败返回 undefined
   */
  public static async decodeThumbnail(buffer: ArrayBuffer): Promise<image.PixelMap | undefined> {
    const imageSource = image.createImageSource(buffer);
    try {
      const sourceInfo = await imageSource.getImageInfo();
      const width = sourceInfo.size.width;
      const height = sourceInfo.size.height;
      if (width <= 0 || height <= 0) {
        hilog.warn(DOMAIN, TAG, 'invalid image size: %{public}d x %{public}d', width, height);
        return undefined;
      }
      const decodingOptions: image.DecodingOptions = {};
      const maxEdge = Math.max(width, height);
      if (maxEdge > THUMB_MAX_EDGE) {
        const scale = THUMB_MAX_EDGE / maxEdge;
        decodingOptions.desiredSize = {
          width: Math.round(width * scale),
          height: Math.round(height * scale)
        };
      }
      return await imageSource.createPixelMap(decodingOptions);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'decode thumbnail failed: %{public}s', `${error}`);
      return undefined;
    } finally {
      imageSource.release().catch((error: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'release image source failed: %{public}s', error.message);
      });
    }
  }
}
