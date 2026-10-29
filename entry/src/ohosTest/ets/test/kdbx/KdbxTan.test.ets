import { beforeAll, describe, expect, it } from '@ohos/hypium';
import {
  Kdbx,
  KdbxCredentials,
  KdbxEntry,
  KdbxGroup,
  ProtectedValue
} from 'kdbxweb';
import { KdbxUtils } from '../../../../main/ets/common/utils/KdbxUtils';
import { SettingsService } from '../../../../main/ets/services/SettingsService';
import { KdbxModeTestHelper } from '../workers/KdbxModeTestHelper';

/** 测试主密码 */
const TEST_PASSWORD: string = 'Tan-Test-123';

/** 构造空测试库并返回根分组 */
function makeRootGroup(): [Kdbx, KdbxGroup] {
  const db = Kdbx.create(
    new KdbxCredentials(ProtectedValue.fromString(TEST_PASSWORD)),
    'TanDb'
  );
  return [db, db.getDefaultGroup()];
}

/** 构造 TAN 条目（Title 精确 '<TAN>'） */
function makeTanEntry(group: KdbxGroup, tanIndex: string, password: string): KdbxEntry {
  const entry = new KdbxEntry();
  entry.fields.set(KdbxUtils.FIELD_TITLE, KdbxUtils.TAN_TITLE);
  entry.fields.set(KdbxUtils.FIELD_USERNAME, tanIndex);
  entry.fields.set(KdbxUtils.FIELD_PASSWORD, password);
  group.entries.push(entry);
  return entry;
}

/**
 * P2-4 M3：TAN 支持（对齐 KeePass 2.61.1 源码评审结论）。
 *
 * 覆盖：
 * - isTanEntry：对齐 PwDefs.IsTanEntry（Title 精确等于 '<TAN>'，大小写敏感）
 * - splitTanText：对齐 TanWizardForm.ParseTans 的字面量逐字符匹配
 *   （正则元字符按字面量处理、字符集以 '\' 结尾不抛异常、连续分隔符不产生空片段）
 * - addTanEntries：对齐 TanWizardForm.AddTan
 *   （KdbxEntry.create：随机 UUID 唯一/非空、parentGroup 关联、times 完整；
 *   编号写入与自增同条件：numberTans=false 全批不编号、startIndex 0 是合法序号；
 *   字段保护跟随库 memoryProtection 配置）
 * - expireTanEntryOnUse：对齐 EntryUtil.ExpireTanEntryIfOption
 *   （开关关闭/非 TAN 不变更；首次过期推历史，已过期重复使用仅刷新时间不再推历史）
 * - parseEntryColor：#RRGGBB 校验与归一化（非法/空 → undefined）
 */
export default function KdbxTanTest() {
  describe('KdbxTanTest', () => {
    beforeAll(() => {
      KdbxModeTestHelper.initContext();
    });

    it('isTanEntry matches exact <TAN> title case-sensitively', 0, () => {
      const tuple = makeRootGroup();
      const root = tuple[1];
      // 精确匹配
      const tanEntry = makeTanEntry(root, '1', 'TANCODE1');
      expect(KdbxUtils.isTanEntry(tanEntry)).assertTrue();
      // 大小写敏感 / 无尖括号 / 普通标题
      const lowerEntry = new KdbxEntry();
      lowerEntry.fields.set(KdbxUtils.FIELD_TITLE, '<tan>');
      expect(KdbxUtils.isTanEntry(lowerEntry)).assertFalse();
      const plainEntry = new KdbxEntry();
      plainEntry.fields.set(KdbxUtils.FIELD_TITLE, 'TAN');
      expect(KdbxUtils.isTanEntry(plainEntry)).assertFalse();
      const normalEntry = new KdbxEntry();
      normalEntry.fields.set(KdbxUtils.FIELD_TITLE, '普通条目');
      expect(KdbxUtils.isTanEntry(normalEntry)).assertFalse();
      // 空标题
      const emptyEntry = new KdbxEntry();
      emptyEntry.fields.set(KdbxUtils.FIELD_TITLE, '');
      expect(KdbxUtils.isTanEntry(emptyEntry)).assertFalse();
    });

    it('getTanIndex reads UserName field', 0, () => {
      const tuple = makeRootGroup();
      const root = tuple[1];
      const tanEntry = makeTanEntry(root, '42', 'TANCODE');
      expect(KdbxUtils.getTanIndex(tanEntry)).assertEqual('42');
    });

    it('splitTanText splits by literal charset chars like KeePass ParseTans', 0, () => {
      // 基本切分：字符集外字符为分隔符，连续分隔符不产生空片段（KeePass 默认字符集含大小写）
      const parts = KdbxUtils.splitTanText('AB12-3, CD4\nEF5',
        'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-');
      expect(parts.length).assertEqual(3);
      expect(parts[0]).assertEqual('AB12-3');
      expect(parts[1]).assertEqual('CD4');
      expect(parts[2]).assertEqual('EF5');
      // 正则元字符按字面量处理（旧正则实现会崩溃/语义错乱的用例）
      const metaParts = KdbxUtils.splitTanText('a^b]c\\d-e', '^]\\-');
      expect(metaParts.length).assertEqual(4);
      expect(metaParts[0]).assertEqual('^');
      expect(metaParts[1]).assertEqual(']');
      expect(metaParts[2]).assertEqual('\\');
      expect(metaParts[3]).assertEqual('-');
      // 字符集以 '\' 结尾不抛异常（旧正则实现 SyntaxError）
      const backslashParts = KdbxUtils.splitTanText('12\\34 56', '0123456789\\');
      expect(backslashParts.length).assertEqual(2);
      expect(backslashParts[0]).assertEqual('12\\34');
      expect(backslashParts[1]).assertEqual('56');
      // 空字符集 / 空文本
      expect(KdbxUtils.splitTanText('abc', '').length).assertEqual(0);
      expect(KdbxUtils.splitTanText('', 'abc').length).assertEqual(0);
      // 全部分隔符 → 无有效片段
      expect(KdbxUtils.splitTanText(',,,', 'abc').length).assertEqual(0);
    });

    it('addTanEntries creates entries with unique uuid, parentGroup and complete times', 0, () => {
      const tuple = makeRootGroup();
      const db = tuple[0];
      const root = tuple[1];
      const before = root.entries.length;
      const created = KdbxUtils.addTanEntries(db, root, ['A1', '', 'B2'], true, 5);
      expect(created).assertEqual(2);
      expect(root.entries.length).assertEqual(before + 2);
      const first = root.entries[before];
      // UUID 非空且唯一（旧实现 new KdbxEntry() 为全零 UUID，同批重复）
      expect(first.uuid.empty).assertFalse();
      const second = root.entries[before + 1];
      expect(second.uuid.empty).assertFalse();
      expect(first.uuid.id === second.uuid.id).assertFalse();
      // parentGroup 关联（旧实现为 undefined）
      expect(first.parentGroup === root).assertTrue();
      expect(second.parentGroup === root).assertTrue();
      // times 完整（KdbxEntry.create → KdbxTimes.create）
      expect(first.times.creationTime !== undefined).assertTrue();
      expect(first.times.expires === false).assertTrue();
      // 字段：Title/UserName/Password
      expect(KdbxUtils.getFieldValueString(first.fields, KdbxUtils.FIELD_TITLE))
        .assertEqual(KdbxUtils.TAN_TITLE);
      expect(KdbxUtils.getFieldValueString(first.fields, KdbxUtils.FIELD_USERNAME))
        .assertEqual('5');
      expect(KdbxUtils.getFieldValueString(first.fields, KdbxUtils.FIELD_PASSWORD))
        .assertEqual('A1');
      expect(KdbxUtils.getFieldValueString(second.fields, KdbxUtils.FIELD_USERNAME))
        .assertEqual('6');
      expect(KdbxUtils.getFieldValueString(second.fields, KdbxUtils.FIELD_PASSWORD))
        .assertEqual('B2');
    });

    it('addTanEntries numbers all-or-none, index 0 is a valid start', 0, () => {
      const tuple = makeRootGroup();
      const db = tuple[0];
      const root = tuple[1];
      // numberTans=true 且起始序号 0：0 也是合法序号，连续编号 0,1,2（对齐 KeePass nTanIndex >= 0）
      KdbxUtils.addTanEntries(db, root, ['A', 'B', 'C'], true, 0);
      expect(KdbxUtils.getFieldValueString(root.entries[0].fields, KdbxUtils.FIELD_USERNAME))
        .assertEqual('0');
      expect(KdbxUtils.getFieldValueString(root.entries[1].fields, KdbxUtils.FIELD_USERNAME))
        .assertEqual('1');
      expect(KdbxUtils.getFieldValueString(root.entries[2].fields, KdbxUtils.FIELD_USERNAME))
        .assertEqual('2');
      // numberTans=false：整批不编号（不再出现旧实现"首条无序号、后续 1,2,3"的混合状态）
      KdbxUtils.addTanEntries(db, root, ['D', 'E'], false, 7);
      const third = root.entries[3];
      const fourth = root.entries[4];
      expect(KdbxUtils.getFieldValueString(third.fields, KdbxUtils.FIELD_USERNAME))
        .assertEqual('');
      expect(KdbxUtils.getFieldValueString(fourth.fields, KdbxUtils.FIELD_USERNAME))
        .assertEqual('');
      expect(KdbxUtils.getFieldValueString(third.fields, KdbxUtils.FIELD_PASSWORD))
        .assertEqual('D');
      expect(KdbxUtils.getFieldValueString(fourth.fields, KdbxUtils.FIELD_PASSWORD))
        .assertEqual('E');
    });

    it('addTanEntries follows database memoryProtection config', 0, () => {
      const tuple = makeRootGroup();
      const db = tuple[0];
      const root = tuple[1];
      // 默认配置（KdbxMeta.create：password=true 对齐 KeePass ProtectPassword，title=false）
      KdbxUtils.addTanEntries(db, root, ['A1'], true, 1);
      const defaultEntry = root.entries[0];
      expect(defaultEntry.fields.get(KdbxUtils.FIELD_PASSWORD) instanceof ProtectedValue).assertTrue();
      expect(defaultEntry.fields.get(KdbxUtils.FIELD_TITLE) instanceof ProtectedValue).assertFalse();
      expect(KdbxUtils.getFieldValueString(defaultEntry.fields, KdbxUtils.FIELD_PASSWORD))
        .assertEqual('A1');
      // 关闭密码保护：Password 为明文（对齐 KeePass ImportUtil.Add 按库配置保护）
      db.meta.memoryProtection.password = false;
      KdbxUtils.addTanEntries(db, root, ['A2'], true, 2);
      const plainEntry = root.entries[1];
      expect(plainEntry.fields.get(KdbxUtils.FIELD_PASSWORD) instanceof ProtectedValue).assertFalse();
      // 开启密码 + 标题保护：均为 ProtectedValue
      db.meta.memoryProtection.password = true;
      db.meta.memoryProtection.title = true;
      KdbxUtils.addTanEntries(db, root, ['B2'], true, 3);
      const protectedEntry = root.entries[2];
      expect(protectedEntry.fields.get(KdbxUtils.FIELD_PASSWORD) instanceof ProtectedValue).assertTrue();
      expect(protectedEntry.fields.get(KdbxUtils.FIELD_TITLE) instanceof ProtectedValue).assertTrue();
      expect(KdbxUtils.getFieldValueString(protectedEntry.fields, KdbxUtils.FIELD_PASSWORD))
        .assertEqual('B2');
    });

    it('expireTanEntryOnUse expires TAN entry, repeat use refreshes time without extra history', 0, () => {
      const tuple = makeRootGroup();
      const root = tuple[1];
      const tanEntry = makeTanEntry(root, '7', 'TANCODE7');
      const historyBefore = tanEntry.history.length;
      const before = Date.now();
      // 开关开启 + TAN → 过期（首次：推入历史快照）
      const changed = KdbxUtils.expireTanEntryOnUse(tanEntry, true);
      expect(changed).assertTrue();
      expect(tanEntry.times.expires === true).assertTrue();
      expect(tanEntry.times.expiryTime !== undefined).assertTrue();
      const expiryDelta = (tanEntry.times.expiryTime as Date).getTime() - before;
      expect(expiryDelta >= 0 && expiryDelta < 60000).assertTrue();
      expect(tanEntry.history.length).assertEqual(historyBefore + 1);
      // 变更前推入历史：历史快照仍是未过期状态
      expect(tanEntry.history[historyBefore].times.expires === true).assertFalse();
      // 重复使用（已过期）：仍视为变更（刷新过期时间，对齐 KeePass），但不再推历史（避免无限增长）
      const firstExpiry = (tanEntry.times.expiryTime as Date).getTime();
      const changedAgain = KdbxUtils.expireTanEntryOnUse(tanEntry, true);
      expect(changedAgain).assertTrue();
      expect(tanEntry.times.expires === true).assertTrue();
      expect((tanEntry.times.expiryTime as Date).getTime() >= firstExpiry).assertTrue();
      expect(tanEntry.history.length).assertEqual(historyBefore + 1);
    });

    it('expireTanEntryOnUse keeps entry unchanged when disabled or not TAN', 0, () => {
      const tuple = makeRootGroup();
      const root = tuple[1];
      // 开关关闭 → 不变更
      const tanEntry = makeTanEntry(root, '1', 'TANCODE');
      expect(KdbxUtils.expireTanEntryOnUse(tanEntry, false)).assertFalse();
      expect(tanEntry.times.expires === true).assertFalse();
      expect(tanEntry.history.length).assertEqual(0);
      // 非 TAN → 不变更
      const normalEntry = new KdbxEntry();
      normalEntry.fields.set(KdbxUtils.FIELD_TITLE, '普通条目');
      normalEntry.fields.set(KdbxUtils.FIELD_PASSWORD, 'pwd');
      root.entries.push(normalEntry);
      expect(KdbxUtils.expireTanEntryOnUse(normalEntry, true)).assertFalse();
      expect(normalEntry.times.expires === true).assertFalse();
      expect(normalEntry.history.length).assertEqual(0);
    });

    it('settings expose TAN charset default as literal char list aligned with KeePass', 0, () => {
      // KeePass AceDefaults.TanCharacters：字面量字符列表（非正则字符类）
      expect(SettingsService.KEY_SECURITY_TAN_CHARSET_DEFAULT)
        .assertEqual('abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-');
      // 默认字符集可完整切分示例 TAN 文本
      const parts = KdbxUtils.splitTanText('AB12-3, CD4', SettingsService.KEY_SECURITY_TAN_CHARSET_DEFAULT);
      expect(parts.length).assertEqual(2);
      expect(parts[0]).assertEqual('AB12-3');
      expect(parts[1]).assertEqual('CD4');
    });

    it('parseEntryColor validates and normalizes #RRGGBB colors', 0, () => {
      expect(KdbxUtils.parseEntryColor('#AABBCC')).assertEqual('#AABBCC');
      // 小写归一化为大写（KeePass 写出格式）
      expect(KdbxUtils.parseEntryColor('#a1b2c3')).assertEqual('#A1B2C3');
      // 3 位 hex / 颜色名 / 空 / undefined → undefined（继承默认色）
      expect(KdbxUtils.parseEntryColor('#abc')).assertUndefined();
      expect(KdbxUtils.parseEntryColor('red')).assertUndefined();
      expect(KdbxUtils.parseEntryColor('')).assertUndefined();
      expect(KdbxUtils.parseEntryColor(undefined)).assertUndefined();
      // 7 位但非 hex → undefined
      expect(KdbxUtils.parseEntryColor('#GGHHII')).assertUndefined();
      expect(KdbxUtils.parseEntryColor('AABBCC')).assertUndefined();
    });
  });
}
