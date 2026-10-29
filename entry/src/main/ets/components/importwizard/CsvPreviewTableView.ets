/** 预览表格单元格字符截断上限（超过 20 字符显示 ...） */
const PREVIEW_CELL_MAX_CHARS = 20;

/** 预览表格单列宽度（vp，列多时横向滚动） */
const PREVIEW_COL_WIDTH = 120;

/**
 * CSV 采样数据表格式预览（向导 Step1 专用视图）：
 * 第一行为标题（表头），列多时横向滚动，单元格超过 20 字符截断；
 * 列少时占满卡宽，列多时超出视口触发横向滚动。
 */
@Component
export struct CsvPreviewTableView {
  /** 表头（第一行） */
  @Prop headers: string[] = [];
  /** 采样数据行 */
  @Prop sampleRows: string[][] = [];

  /**
   * 预览单元格文案：超过 20 字符截断显示 ...
   */
  private truncateCell(cell: string): string {
    if (cell.length > PREVIEW_CELL_MAX_CHARS) {
      return cell.substring(0, PREVIEW_CELL_MAX_CHARS) + '...';
    }
    return cell;
  }

  /**
   * 预览表格内容宽度（列数 × 单列宽）
   */
  private previewTableWidth(): number {
    let columns: number = this.headers.length;
    for (const row of this.sampleRows) {
      if (row.length > columns) {
        columns = row.length;
      }
    }
    return columns * PREVIEW_COL_WIDTH;
  }

  build() {
    Scroll() {
      Column() {
        // 表头行
        Row() {
          ForEach(this.headers, (header: string, index: number) => {
            Text(this.truncateCell(header))
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .width(PREVIEW_COL_WIDTH)
              .padding({ left: 8, right: 8, top: 10, bottom: 10 })
          }, (header: string, index: number) => `${index}-${header}`)
        }
        .width('100%')
        .backgroundColor($r('app.color.table_header_bg'))

        // 采样数据行
        ForEach(this.sampleRows, (row: string[], rowIndex: number) => {
          Row() {
            ForEach(row, (cell: string, colIndex: number) => {
              Text(this.truncateCell(cell))
                .fontSize(14)
                .fontColor($r('app.color.text_primary'))
                .maxLines(1)
                .width(PREVIEW_COL_WIDTH)
                .padding({ left: 8, right: 8, top: 10, bottom: 10 })
            }, (cell: string, colIndex: number) => `${rowIndex}-${colIndex}-${cell}`)
          }
          .width('100%')
          .backgroundColor($r('app.color.card_bg'))
          .border({ width: { bottom: 1 }, color: $r('app.color.divider') })
        }, (row: string[], rowIndex: number) => `${rowIndex}`)
      }
      .constraintSize({ minWidth: '100%' })
      .width(this.previewTableWidth())
    }
    .scrollable(ScrollDirection.Horizontal)
    .width('100%')
    .backgroundColor($r('app.color.card_bg'))
    .borderRadius(12)
    .clipContent(ContentClipMode.SAFE_AREA)
  }
}
