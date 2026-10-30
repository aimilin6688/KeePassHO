import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'ImageThumbUtils';

/** 缩略图解码目标最长边（px）：覆盖 2~3 倍密度下约 160vp 高的卡片显示，控制峰值内存 */
const THUMB_MAX_EDGE: number = 512;

/**
 * 缩略图解码结果：位图 + 原始图片宽高（px，EXIF 转正后的视觉尺寸）。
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
 * 相机 JPG 的 EXIF Orientation 在解码后应用转正（与系统图库显示方向一致）；
 * GIF 解码首帧作静态缩略图；解码失败返回 undefined，由调用方回退原展示样式。
 */
export class ImageThumbUtils {
  /**
   * 读取图片 EXIF Orientation，换算为转正所需的顺时针旋转角。
   * 仅处理纯旋转值（90/180/270）；镜像类方向（2/4/5/7）及无 EXIF 格式（PNG/GIF 等）返回 0。
   * @param imageSource 图片源
   * @returns 顺时针旋转角（0/90/180/270）
   */
  public static async resolveExifRotateAngle(imageSource: image.ImageSource): Promise<number> {
    try {
      const orientation = await imageSource.getImageProperty(image.PropertyKey.ORIENTATION);
      // EXIF Orientation：6 "Right-top" 顺时针旋转90°；3 "Bottom-right" 旋转180°；8 "Left-bottom" 顺时针旋转270°
      if (orientation === 'Right-top' || orientation === '6') {
        return 90;
      }
      if (orientation === 'Bottom-right' || orientation === '3') {
        return 180;
      }
      if (orientation === 'Left-bottom' || orientation === '8') {
        return 270;
      }
    } catch (error) {
      // 无 EXIF 数据的图片格式（PNG/GIF 等）：无方向信息，保持 0
    }
    return 0;
  }

  /**
   * 解码图片缓冲为缩略图（原图最长边超过 512px 时降采样，否则按原始尺寸解码）
   * @param buffer 图片二进制内容
   * @returns 缩略图及原始宽高（EXIF 转正后的视觉尺寸）；内容无效或解码失败返回 undefined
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
      // EXIF Orientation 转正（相机竖拍 JPG 常见，未转正会显示为旋转 90°）
      const rotateAngle = await ImageThumbUtils.resolveExifRotateAngle(imageSource);
      if (rotateAngle > 0) {
        await pixelMap.rotate(rotateAngle);
      }
      // 转正后视觉尺寸：90°/270° 旋转交换宽高
      const visualWidth = (rotateAngle === 90 || rotateAngle === 270) ? height : width;
      const visualHeight = (rotateAngle === 90 || rotateAngle === 270) ? width : height;
      return new ImageThumbnail(pixelMap, visualWidth, visualHeight);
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
