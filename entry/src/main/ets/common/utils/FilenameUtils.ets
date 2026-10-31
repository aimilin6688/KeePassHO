import { DateUtils, StringUtils } from '.';

/**
 * 文件名工具类
 */
export class FilenameUtils {
  /**
   * 图片文件扩展名列表
   */
  private static IMAGE_EXTENSIONS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp', 'heic','svg', 'heif'];

  /**
   * 文本文件扩展名列表
   */
  private static TEXT_EXTENSIONS: string[] =
    ['txt', 'md', 'log', 'json', 'csv', 'tsv', 'ini', 'conf', 'config', 'properties', 'xml', 'html', 'htm', 'css',
      'js', 'ts', 'c', 'cpp', 'h', 'hpp', 'java', 'py', 'sh', 'bat', 'cmd', 'rb', 'go', 'php', 'sql', 'yml', 'yaml'];

  /**
   * 音频文件扩展名列表
   */
  private static AUDIO_EXTENSIONS: string[] =
    ['mp3', 'mp2', 'wav', 'aiff', 'au', 'm4a', 'ogg', 'flac', 'mid', 'amr', 'aac', 'alac', 'wma', 'mmf', 'ra'];

  /**
   * 视频文件扩展名列表
   */
  private static VIDEO_EXTENSIONS: string[] =
    ['mp4', 'flv', 'wmv', 'webm', 'm4v', '3gp', 'mkv', 'mov', 'mpeg', 'mpg', 'rm', 'rmvb', 'ogv', 'avi'];

  /**
   * 压缩包文件扩展名列表
   */
  private static COMPRESSED_EXTENSIONS: string[] =
    ['zip', '7z', 'lz', 'jar', 'tar', 'rar', 'gz', 'gzip', 'bzip', 'bz2', 'xz', 'cab', 'sfx', 'z', 'iso', 'dmg'];

  /**
   * 安装包文件扩展名列表
   */
  private static APK_EXTENSIONS: string[] = ['apk', 'hap'];

  /**
   * KeePass 数据库文件扩展名列表
   */
  private static KDBX_EXTENSIONS: string[] = ['kdbx', 'kdb', 'kdbp'];

  /**
   * PDF 文件扩展名列表
   */
  private static PDF_EXTENSIONS: string[] = ['pdf'];

  /**
   * Word 文档扩展名列表
   */
  private static WORD_EXTENSIONS: string[] =
    ['doc', 'docx', 'docm', 'dot', 'dotx', 'dotm', 'rtf', 'odt', 'fodt'];

  /**
   * Excel 表格扩展名列表
   */
  private static EXCEL_EXTENSIONS: string[] =
    ['xls', 'xlsx', 'xlsm', 'xlsb', 'xlt', 'xltx', 'xltm', 'ods', 'fods'];

  /**
   * PowerPoint 幻灯片扩展名列表
   */
  private static PPT_EXTENSIONS: string[] =
    ['ppt', 'pptx', 'pptm', 'pps', 'ppsx', 'ppsm', 'pot', 'potx', 'potm', 'odp', 'fodp'];

  /**
   * 获取文件名
   * @param filePath 文件路径
   */
  public static getFileName(filePath: string): string {
    if (!filePath) {
      return "";
    }
    const fileNameMatch = filePath.match(/[^/]+$/);
    return fileNameMatch ? decodeURIComponent(fileNameMatch[0]) : '';
  }

  /**
   * 替换文件名
   * @param url 文件路径
   * @param fileName 文件名
   * @returns 文件路径
   */
  public static replaceFileName(url: string, fileName: string): string {
    return url.replace(/[^/]+$/, fileName);
  }

  /**
   * 替换文件名后缀
   * @param fileName 文件名
   * @param ext 后缀
   * @returns 文件名
   */
  public static replaceExt(fileName: string, ext: string): string {
    if (!fileName) {
      return "";
    }
    // 如果文件名中没有后缀，或者最后一个字符是点，则去掉最后一个点并添加新后缀
    if (!fileName.includes('.') || fileName.endsWith('.')) {
      const trimmedFileName = fileName.endsWith('.') ? fileName.slice(0, -1) : fileName;
      return `${trimmedFileName}${ext}`;
    }
    // 替换文件名后缀为指定的后缀
    return fileName.replace(/\.[^.]+$/, ext);
  }

  /**
   * 文件名追加日期
   * @param fileName 文件名
   * @returns 添加日期后的文件名
   */
  public static fileNameAppendDate(fileName: string): string {
    if (!fileName) {
      return DateUtils.getCurrentDate();
    }
    const currentDate = DateUtils.getCurrentDate();
    const lastDotIndex = fileName.lastIndexOf('.');
    if (lastDotIndex === -1) {
      return FilenameUtils.replaceDateIfExists(fileName, currentDate);
    }

    const namePart = fileName.substring(0, lastDotIndex);
    const extPart = fileName.substring(lastDotIndex);
    return FilenameUtils.replaceDateIfExists(namePart, currentDate) + extPart;
  }

  /**
   * 替换字符串末尾的日期为指定日期
   * @param str 字符串
   * @param newDate 新日期
   * @returns 替换后的字符串
   */
  private static replaceDateIfExists(str: string, newDate: string): string {
    // 检查字符串是否以日期格式结尾 (yyyyMMdd)
    const datePattern = /(\d{4})(0[1-9]|1[0-2])(0[1-9]|[12]\d|3[01])$/;
    const match = str.match(datePattern);
    if (match) {
      // 如果是日期结尾，替换为新日期
      return str.substring(0, match.index) + newDate;
    }
    return `${str}_${newDate}`;
  }

  /**
   * 文件名是否有指定后缀
   * @param fileName 文件名
   * @param suffixArray 后缀数组
   * @returns 是否有指定后缀
   */
  public static hasSuffix(fileName: string, suffixArray: Array<string> | undefined) {
    if (!suffixArray || suffixArray.length === 0 || !fileName) {
      return true;
    }
    for (const suffix of suffixArray) {
      if (fileName.endsWith(suffix)) {
        return true;
      }
    }
    return false;
  }

  /**
   * 获取文件后缀
   * @param fileName 文件名
   * @returns 文件后缀
   */
  public static getFileExt(fileName: string): string {
    if (!fileName) {
      return '';
    }
    const lastDotIndex = fileName.lastIndexOf('.');
    if (lastDotIndex === -1) {
      return '';
    }
    return fileName.substring(lastDotIndex + 1);
  }

  /**
   * 判断文件是否为图片格式
   * @param fileName 文件名
   * @returns 是否为图片
   */
  public static isImage(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.IMAGE_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为文本格式
   * @param fileName 文件名
   * @returns 是否为文本
   */
  public static isTextFile(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.TEXT_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为音频格式
   * @param fileName 文件名
   * @returns 是否为音频
   */
  public static isAudio(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.AUDIO_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为视频格式
   * @param fileName 文件名
   * @returns 是否为视频
   */
  public static isVideo(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.VIDEO_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为压缩包格式
   * @param fileName 文件名
   * @returns 是否为压缩包
   */
  public static isCompressed(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.COMPRESSED_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为安装包格式（apk/hap）
   * @param fileName 文件名
   * @returns 是否为安装包
   */
  public static isApk(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.APK_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为 KeePass 数据库格式
   * @param fileName 文件名
   * @returns 是否为 KeePass 数据库
   */
  public static isKdbx(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.KDBX_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为 PDF 格式
   * @param fileName 文件名
   * @returns 是否为 PDF
   */
  public static isPdf(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.PDF_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为 Word 文档格式
   * @param fileName 文件名
   * @returns 是否为 Word 文档
   */
  public static isWord(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.WORD_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为 Excel 表格格式
   * @param fileName 文件名
   * @returns 是否为 Excel 表格
   */
  public static isExcel(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.EXCEL_EXTENSIONS.includes(ext);
  }

  /**
   * 判断文件是否为 PowerPoint 幻灯片格式
   * @param fileName 文件名
   * @returns 是否为 PowerPoint 幻灯片
   */
  public static isPpt(fileName: string): boolean {
    const ext = FilenameUtils.getFileExt(fileName).toLowerCase();
    return FilenameUtils.PPT_EXTENSIONS.includes(ext);
  }

  /**
   * 获取文件路径，将给定的多个字符串组合成路径
   */
  public static getFilePath(...paths: string[]): string {
    // 如果是空字符串，则返回空字符串
    if (paths.length === 0) {
      return '';
    }
    // 如果字符串 以 / 开头需要去掉
    paths = paths.map(path => {
      if (!path) {
        return '';
      }
      path = path.startsWith('/') ? path.substring(1) : path;
      path = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
      return path;
    }).filter(path => StringUtils.isNotBlank(path));
    return paths.join('/');
  }
}