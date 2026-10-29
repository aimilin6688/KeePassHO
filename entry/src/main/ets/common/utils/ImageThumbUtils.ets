import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'ImageThumbUtils';

/** 缩略图解码目标最长边（px）：覆盖 2~3 倍密度下约 160vp 高的卡片显示，控制峰值内存 */
const THUMB_MAX_EDGE: number = 512;

/**
 * 缩略图解码结果：位图 + 原始图片宽高（px）。
 * 原始尺寸供调用方判断"小图不放大"：原图不超过展示区时按原始尺寸 1:1 显示。
 */
export class ImageThumbnail {
  readonly pixelMap: image.PixelMap;
  readonly widthPx: number;
  readonly heightPx: number;

  constructor(pixelMap: image.PixelMap, widthPx: number, heightPx: number) {
    this.pixelMap = pixelMap;
    this.widthPx = widthPx;
    this.heightPx = heightPx;
  }
}

/**
 * 图片缩略图解码工具：
 * ArrayBuffer 经 Image Kit 按最长边降采样解码为 PixelMap（保持宽高比，防大图解码峰值内存过高），
 * 原图不超过目标边长时保持原始尺寸解码（小图不做任何放大处理）；
 * GIF 解码首帧作静态缩略图；解码失败返回 undefined，由调用方回退原展示样式。
 */
export class ImageThumbUtils {
  /**
   * 解码图片缓冲为缩略图（原图最长边超过 512px 时降采样，否则按原始尺寸解码）
   * @param buffer 图片二进制内容
   * @returns 缩略图及原始宽高；内容无效或解码失败返回 undefined
   */
  public static async decodeThumbnail(buffer: ArrayBuffer): Promise<ImageThumbnail | undefined> {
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
      const pixelMap = await imageSource.createPixelMap(decodingOptions);
      return new ImageThumbnail(pixelMap, width, height);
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
