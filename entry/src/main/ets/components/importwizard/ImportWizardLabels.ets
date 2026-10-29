import { ResourceManager } from '../../common/utils';
import { CsvTargetField } from '../../services/importExport/csvimport/CsvImportModels';
import { ColumnMappingItem } from '../../services/importExport/csvimport/CsvMappingModels';

/** 目标字段下拉可选项（与 CsvTargetField 一致） */
export const IMPORT_WIZARD_TARGET_OPTIONS: CsvTargetField[] = [
  CsvTargetField.SKIP,
  CsvTargetField.GROUP,
  CsvTargetField.TITLE,
  CsvTargetField.USERNAME,
  CsvTargetField.PASSWORD,
  CsvTargetField.URL,
  CsvTargetField.NOTES,
  CsvTargetField.TOTP,
  CsvTargetField.TAGS,
  CsvTargetField.ICON,
  CsvTargetField.EXPIRY_TIME,
  CsvTargetField.LAST_MODIFIED,
  CsvTargetField.CREATED,
  CsvTargetField.CUSTOM
];

/** 悬浮底栏预留高度（内容穿透底栏时保证末行可滚动至可见区，页面与各步骤视图共用） */
export const IMPORT_WIZARD_FLOATING_BAR_RESERVED_HEIGHT = 96;

/**
 * 向导共享文案工具：目标字段本地化标签（下拉选项与映射明细共用）。
 * 标签为纯静态资源文案，首次访问后按目标字段缓存，避免列表逐行渲染时重复查资源。
 */
export class ImportWizardLabels {
  private static labelCache: Record<string, string> = {};
  private static selectOptionsCache: SelectOption[] | null = null;

  /**
   * 目标字段本地化标签
   */
  static targetFieldLabel(target: CsvTargetField): string {
    const cached: string | undefined = ImportWizardLabels.labelCache[target];
    if (cached !== undefined) {
      return cached;
    }
    const label: string = ImportWizardLabels.loadTargetFieldLabel(target);
    ImportWizardLabels.labelCache[target] = label;
    return label;
  }

  private static loadTargetFieldLabel(target: CsvTargetField): string {
    switch (target) {
      case CsvTargetField.SKIP:
        return ResourceManager.getString($r('app.string.import_wizard_target_skip'));
      case CsvTargetField.GROUP:
        return ResourceManager.getString($r('app.string.import_wizard_target_group'));
      case CsvTargetField.TITLE:
        return ResourceManager.getString($r('app.string.import_wizard_target_title'));
      case CsvTargetField.USERNAME:
        return ResourceManager.getString($r('app.string.import_wizard_target_username'));
      case CsvTargetField.PASSWORD:
        return ResourceManager.getString($r('app.string.import_wizard_target_password'));
      case CsvTargetField.URL:
        return ResourceManager.getString($r('app.string.import_wizard_target_url'));
      case CsvTargetField.NOTES:
        return ResourceManager.getString($r('app.string.import_wizard_target_notes'));
      case CsvTargetField.TOTP:
        return ResourceManager.getString($r('app.string.import_wizard_target_totp'));
      case CsvTargetField.TAGS:
        return ResourceManager.getString($r('app.string.import_wizard_target_tags'));
      case CsvTargetField.ICON:
        return ResourceManager.getString($r('app.string.import_wizard_target_icon'));
      case CsvTargetField.EXPIRY_TIME:
        return ResourceManager.getString($r('app.string.import_wizard_target_expiry_time'));
      case CsvTargetField.LAST_MODIFIED:
        return ResourceManager.getString($r('app.string.import_wizard_target_last_modified'));
      case CsvTargetField.CREATED:
        return ResourceManager.getString($r('app.string.import_wizard_target_created'));
      case CsvTargetField.CUSTOM:
        return ResourceManager.getString($r('app.string.import_wizard_target_custom'));
      default:
        return target;
    }
  }

  /**
   * 映射明细目标侧文案：CUSTOM 显示自定义字段名（未填回退"自定义"标签）
   */
  static targetDisplayLabel(item: ColumnMappingItem): string {
    if (item.targetField === CsvTargetField.CUSTOM) {
      const customName: string = item.customFieldName.trim();
      return customName !== '' ? customName : ImportWizardLabels.targetFieldLabel(CsvTargetField.CUSTOM);
    }
    return ImportWizardLabels.targetFieldLabel(item.targetField);
  }

  /**
   * 目标字段下拉选项（懒构建 + 缓存，全部步骤共用同一份）
   */
  static targetSelectOptions(): SelectOption[] {
    if (ImportWizardLabels.selectOptionsCache === null) {
      const options: SelectOption[] = [];
      for (const target of IMPORT_WIZARD_TARGET_OPTIONS) {
        options.push({ value: ImportWizardLabels.targetFieldLabel(target) });
      }
      ImportWizardLabels.selectOptionsCache = options;
    }
    return ImportWizardLabels.selectOptionsCache;
  }

  /**
   * 目标字段在选项列表中的索引（不在时回退首项）
   */
  static targetOptionIndex(target: CsvTargetField): number {
    const index: number = IMPORT_WIZARD_TARGET_OPTIONS.indexOf(target);
    return index >= 0 ? index : 0;
  }
}
