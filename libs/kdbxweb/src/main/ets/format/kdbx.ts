import * as XmlNames from '../defs/xml-names';
import * as XmlUtils from '../utils/xml-utils';
import { VirtualXmlDocument, VirtualXmlElement } from '../utils/virtual-xml';
import {
    KdbxBinaries,
    KdbxBinary,
    KdbxBinaryDiskRef,
    KdbxBinaryWithHash
} from './kdbx-binaries';
import { AttachmentStore } from '../utils/attachment-store';
import { KdbxDeletedObject } from './kdbx-deleted-object';
import { KdbxGroup } from './kdbx-group';
import { KdbxCustomDataMap } from './kdbx-custom-data';
import { KdbxMeta, KdbxMetaEditState } from './kdbx-meta';
import { KdbxCredentials } from './kdbx-credentials';
import { KdbxHeader } from './kdbx-header';
import { KdbxError } from '../errors/kdbx-error';
import { CipherId, Defaults, ErrorCodes, Icons } from '../defs/consts';
import { KdbxFormat, ContainerChunkWriter, SaveOptions } from './kdbx-format';
import { KdbxEntry, KdbxEntryEditState } from './kdbx-entry';
import { KdbxUuid } from './kdbx-uuid';
import { KdbxContext } from './kdbx-context';
import { KdbxSnapshot } from './kdbx-snapshot';
import { Document, Element , Node} from '@xmldom/xmldom';

interface BuildXmlTask {
    isGroup: boolean;
    group?: KdbxGroup;
    entry?: KdbxEntry;
    parent: Element;
}

interface VirtualBuildXmlTask {
    isGroup: boolean;
    group?: KdbxGroup;
    entry?: KdbxEntry;
    parent: VirtualXmlElement;
}

function countGroupItems(group: KdbxGroup): number {
    let count = 1 + group.entries.length;
    for (const sub of group.groups) {
        count += countGroupItems(sub);
    }
    return count;
}

export interface KdbxEditState {
    entries?: { [name: string]: KdbxEntryEditState };
    meta?: KdbxMetaEditState;
}

export interface MergeObjectMap {
    entries: Map<string, KdbxEntry>;
    groups: Map<string, KdbxGroup>;
    remoteEntries: Map<string, KdbxEntry>;
    remoteGroups: Map<string, KdbxGroup>;
    deleted: Map<string, Date>;
}

export class Kdbx {
    header = new KdbxHeader();
    credentials = new KdbxCredentials(null);
    meta = new KdbxMeta();
    xml: Document | undefined;
    binaries = new KdbxBinaries();
    groups: KdbxGroup[] = [];
    deletedObjects: KdbxDeletedObject[] = [];

    get versionMajor(): number {
        return this.header.versionMajor;
    }

    get versionMinor(): number {
        return this.header.versionMinor;
    }

    /**
     * Creates a new database
     */
    static create(credentials: KdbxCredentials, name: string): Kdbx {
        if (!(credentials instanceof KdbxCredentials)) {
            throw new KdbxError(ErrorCodes.InvalidArg, 'credentials');
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        kdbx.header = KdbxHeader.create();
        kdbx.meta = KdbxMeta.create();
        kdbx.meta._name = name;
        kdbx.createDefaultGroup();
        kdbx.createRecycleBin();
        kdbx.meta._lastSelectedGroup = kdbx.getDefaultGroup().uuid;
        kdbx.meta._lastTopVisibleGroup = kdbx.getDefaultGroup().uuid;
        return kdbx;
    }

    /**
     * Load a kdbx file
     * If there was an error loading file, throws an exception
     */
    static load(
        data: ArrayBuffer,
        credentials: KdbxCredentials,
        options?: {
            preserveXml?: boolean,
            maxDecompressedBytes?: number,
            attachmentStore?: AttachmentStore,
            attachmentsDiskThreshold?: number
        }
    ): Promise<Kdbx> {
        if (!(data instanceof ArrayBuffer)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'data'));
        }
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        kdbx.binaries.store = options?.attachmentStore;
        const format = new KdbxFormat(kdbx);
        format.preserveXml = options?.preserveXml || false;
        format.maxDecompressedBytes = options?.maxDecompressedBytes;
        format.attachmentsDiskThreshold = options?.attachmentsDiskThreshold;
        return format.load(data);
    }

    /**
     * Import database from an xml file
     * If there was an error loading file, throws an exception
     */
    static loadXml(data: string, credentials: KdbxCredentials): Promise<Kdbx> {
        if (typeof data !== 'string') {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'data'));
        }
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        const format = new KdbxFormat(kdbx);
        return format.loadXml(data);
    }

    /**
     * Save the db to ArrayBuffer
     * @param opts 保存选项：kdfSalt（XC 两阶段保存注入，见 KdbxFormat.SaveOptions）
     */
    save(opts?: SaveOptions): Promise<ArrayBuffer> {
        const format = new KdbxFormat(this);
        return format.save(opts);
    }

    /**
     * S6 保存管道文件版（设计文档 §2.3）：v4 + ChaCha20 全链路落盘，
     * 内存窗口与库大小解耦。调用方需先 canSaveToFile() 判定，不支持则回退 save()。
     * @param outPath X3 成品 KDBX 文件路径（调用方管理生命周期）
     * @param options x1Path / x2Path 临时文件路径（调用方管理）；
     *                kdfSalt（XC 两阶段保存注入，可选）
     */
    saveToFile(outPath: string, options: { x1Path: string, x2Path: string, kdfSalt?: ArrayBuffer }): Promise<void> {
        if (!outPath || !options?.x1Path || !options?.x2Path) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'outPath/x1Path/x2Path required'));
        }
        const format = new KdbxFormat(this);
        return format.saveToFile(outPath, options.x1Path, options.x2Path, { kdfSalt: options.kdfSalt });
    }

    /**
     * 是否可走 saveToFile 流式管道（v4 + ChaCha20）；否则调用方回退 save() 整缓冲
     */
    canSaveToFile(): boolean {
        const cipherId = this.header?.dataCipherUuid;
        return this.versionMajor === 4 && !!cipherId && cipherId.toString() === CipherId.ChaCha20;
    }

    /**
     * 是否可走 save-ready 容器直存（A 快路径，v4 + ChaCha20/AES）；
     * merge 模型流式仍以 canSaveToFile 判定
     */
    canSavePrebuilt(): boolean {
        const cipherId = this.header?.dataCipherUuid;
        if (this.versionMajor !== 4 || !cipherId) {
            return false;
        }
        const cipher = cipherId.toString();
        return cipher === CipherId.ChaCha20 || cipher === CipherId.Aes;
    }

    /**
     * save-ready 容器直存（Worker 快路径，A 优化）：拆分容器（免 XML 解析/免
     * 模型构建）→ KdbxFormat.savePrebuiltToFile 落盘。容器由主线程
     * KdbxSnapshot.saveReady 产出（canSavePrebuilt 门控），头部已定稿。
     * merge/改密/凭证变更等需全模型的场景请回退 loadSnapshot + saveToFile。
     * @param container save-ready v3 容器（KdbxSnapshot.saveReady 产物）
     * @param transformedKey B 预计算派生密钥（可选；与容器 kdf 'S' 配对时命中跳过 argon2）
     */
    static saveContainerToFile(
        container: ArrayBuffer,
        credentials: KdbxCredentials,
        outPath: string,
        options: {
            x1Path: string;
            x2Path: string;
            maxDecompressedBytes?: number;
            attachmentStore?: AttachmentStore;
            transformedKey?: ArrayBuffer;
        }
    ): Promise<void> {
        if (!(container instanceof ArrayBuffer)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'container'));
        }
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        if (!outPath || !options?.x1Path || !options?.x2Path) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'outPath/x1Path/x2Path required'));
        }
        return KdbxSnapshot.splitSaveReadyContainer(
            container,
            credentials,
            {
                maxDecompressedBytes: options.maxDecompressedBytes,
                attachmentStore: options.attachmentStore
            }
        ).then((split) => {
            const format = new KdbxFormat(split.kdbx);
            return format.savePrebuiltToFile(
                outPath,
                options.x1Path,
                options.x2Path,
                split.xmlBytes,
                { transformedKey: options.transformedKey }
            );
        });
    }

    /**
     * Save the db as XML string
     */
    saveXml(prettyPrint = false, writeBinaries=true): Promise<string> {
        const format = new KdbxFormat(this);
        return format.saveXml(prettyPrint, writeBinaries);
    }

    /**
     * Save the db as a KPSN binary snapshot (cross-thread transfer format)
     * @param onProgress 保存进度百分比回调（0-100，主线程 HUD 刷新）
     */
    saveSnapshot(onProgress?: (percent: number) => void): Promise<ArrayBuffer> {
        return KdbxSnapshot.save(this, onProgress);
    }

    /**
     * Load a db from a KPSN binary snapshot
     */
    static loadSnapshot(
        data: ArrayBuffer,
        credentials: KdbxCredentials,
        options?: { maxDecompressedBytes?: number, attachmentStore?: AttachmentStore }
    ): Promise<Kdbx> {
        return KdbxSnapshot.load(
            data,
            credentials,
            options?.maxDecompressedBytes,
            options?.attachmentStore
        );
    }

    /**
     * 从文件流式加载（S4 T0→T1 流式解密管道，S5 T1→T2 流式解压）
     * ChaCha20 v4 用 decryptFromFile 逐块流式解密到 t1Path，不持有整缓冲；
     * t2Path 提供时进一步流式解压并按文件解析 inner header、大附件落盘；
     * AES-CBC v4 / v3 退化为整缓冲读入内存
     * @param filePath KDBX 文件路径
     * @param credentials 凭证
     * @param options preserveXml / maxDecompressedBytes / t1Path（解密后 gz 临时文件，调用方管理）
     *                t2Path（解压后 inner 明文临时文件，S5 流式路径，可选）
     *                attachmentStore / attachmentsDiskThreshold（S4 附件磁盘化）
     */
    static loadFromFile(
        filePath: string,
        credentials: KdbxCredentials,
        options?: {
            preserveXml?: boolean,
            maxDecompressedBytes?: number,
            t1Path?: string,
            t2Path?: string,
            attachmentStore?: AttachmentStore,
            attachmentsDiskThreshold?: number
        }
    ): Promise<Kdbx> {
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        if (!options?.t1Path) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 't1Path required'));
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        kdbx.binaries.store = options?.attachmentStore;
        const format = new KdbxFormat(kdbx);
        format.preserveXml = options?.preserveXml || false;
        format.maxDecompressedBytes = options?.maxDecompressedBytes;
        format.attachmentsDiskThreshold = options?.attachmentsDiskThreshold;
        return format.loadFromFile(filePath, options.t1Path, options.t2Path);
    }

    /**
     * v3 直传容器产出（Worker 快路径，M0 直传改造）：
     * 流式解密/解压 + inner header 解析后不构建模型，直接把
     * 容器前缀 + 原始 XML 区写入 containerWriter（会话密钥分块包裹流）。
     * 主线程以 KdbxSnapshot.loadFromReader 协作解析，模型只构建一次。
     * 仅 v4 + ChaCha20；其余格式抛 Unsupported（调用方回退全模型路径）
     */
    static loadToContainerFile(
        filePath: string,
        credentials: KdbxCredentials,
        options: {
            t1Path: string,
            t2Path: string,
            containerWriter: ContainerChunkWriter,
            maxDecompressedBytes?: number,
            attachmentStore?: AttachmentStore,
            attachmentsDiskThreshold?: number
        }
    ): Promise<void> {
        if (!(credentials instanceof KdbxCredentials)) {
            return Promise.reject(new KdbxError(ErrorCodes.InvalidArg, 'credentials'));
        }
        const kdbx = new Kdbx();
        kdbx.credentials = credentials;
        kdbx.binaries.store = options?.attachmentStore;
        const format = new KdbxFormat(kdbx);
        format.maxDecompressedBytes = options?.maxDecompressedBytes;
        format.attachmentsDiskThreshold = options?.attachmentsDiskThreshold;
        return format.loadToContainerFile(
            filePath, options.t1Path, options.t2Path, options.containerWriter
        );
    }

    /**
     * Creates a default group, if it's not yet created
     */
    createDefaultGroup(): void {
        if (this.groups.length) {
            return;
        }
        const defaultGroup = KdbxGroup.create(this.meta.name || '');
        defaultGroup.icon = Icons.FolderOpen;
        defaultGroup.expanded = true;
        this.groups.push(defaultGroup);
    }

    /**
     * Creates a recycle bin group, if it's not yet created
     */
    createRecycleBin(): void {
        this.meta.recycleBinEnabled = true;
        if (this.meta.recycleBinUuid && this.getGroup(this.meta.recycleBinUuid)) {
            return;
        }
        const defGrp = this.getDefaultGroup();
        const recycleBin = KdbxGroup.create(Defaults.RecycleBinName, defGrp);
        recycleBin.icon = Icons.TrashBin;
        recycleBin.enableAutoType = false;
        recycleBin.enableSearching = false;
        this.meta.recycleBinUuid = recycleBin.uuid;
        defGrp.groups.push(recycleBin);
    }

    /**
     * Adds a new group to an existing group
     */
    createGroup(group: KdbxGroup, name: string): KdbxGroup {
        const subGroup = KdbxGroup.create(name, group);
        group.groups.push(subGroup);
        return subGroup;
    }

    /**
     * Adds a new entry to a group
     */
    createEntry(group: KdbxGroup): KdbxEntry {
        const entry = KdbxEntry.create(this.meta, group);
        group.entries.push(entry);
        return entry;
    }

    /**
     * Gets the default group
     */
    getDefaultGroup(): KdbxGroup {
        if (!this.groups[0]) {
            throw new KdbxError(ErrorCodes.InvalidState, 'empty default group');
        }
        return this.groups[0];
    }

    /**
     * Get a group by uuid, returns undefined if it's not found
     */
    getGroup(uuid: KdbxUuid | string, parentGroup?: KdbxGroup): KdbxGroup | undefined {
        const groups = parentGroup ? parentGroup.groups : this.groups;
        for (const group of groups) {
            if (group.uuid.equals(uuid)) {
                return group;
            }
            const res = this.getGroup(uuid, group);
            if (res) {
                return res;
            }
        }
    }

    /**
     * Move an object from one group to another
     * @param object - object to be moved
     * @param toGroup - target parent group
     * @param atIndex - index in target group (by default, insert to the end of the group)
     */
    move<T extends KdbxEntry | KdbxGroup>(
        object: T,
        toGroup: KdbxGroup | undefined | null,
        atIndex?: number
    ): void {
        const containerProp = object instanceof KdbxGroup ? 'groups' : 'entries';
        const fromContainer = <T[]>object.parentGroup?.[containerProp];
        const ix = fromContainer?.indexOf(object);
        if (typeof ix !== 'number' || ix < 0) {
            return;
        }
        fromContainer.splice(ix, 1);
        if (toGroup) {
            const toContainer = <T[]>toGroup[containerProp];
            if (typeof atIndex === 'number' && atIndex >= 0) {
                toContainer.splice(atIndex, 0, object);
            } else {
                toContainer.push(object);
            }
        } else {
            const now = new Date();
            if (object instanceof KdbxGroup) {
                for (const item of object.allGroupsAndEntries()) {
                    const uuid = item.uuid;
                    this.addDeletedObject(uuid, now);
                }
            } else {
                if (object.uuid) {
                    this.addDeletedObject(object.uuid, now);
                }
            }
        }
        object.previousParentGroup = object.parentGroup?.uuid;
        object.parentGroup = toGroup ?? undefined;
        object.times.locationChanged = new Date();
    }

    /**
     * Adds a so-called deleted object, this is used to keep track of objects during merging
     * @param uuid - object uuid
     * @param dt - deletion date
     */
    addDeletedObject(uuid: KdbxUuid, dt: Date): void {
        const deletedObject = new KdbxDeletedObject();
        deletedObject.uuid = uuid;
        deletedObject.deletionTime = dt;
        this.deletedObjects.push(deletedObject);
    }

    /**
     * Check if an entry or group is in the recycle bin
     * @param object - entry or group to check
     * @returns true if the object is in the recycle bin, false otherwise
     */
    isInRecycleBin(object: KdbxEntry | KdbxGroup): boolean {
        const recycleBinUuid = this.meta.recycleBinUuid;
        if (!recycleBinUuid) {
            return false;
        }
        let parentGroup: KdbxGroup | undefined = object.parentGroup;
        while (parentGroup) {
            if (parentGroup.uuid.equals(recycleBinUuid)) {
                return true;
            }
            parentGroup = parentGroup.parentGroup;
        }
        return false;
    }

    /**
     * Delete an entry or a group
     * Depending on settings, removes either to trash, or completely
     */
    remove<T extends KdbxEntry | KdbxGroup>(object: T): void {
        let toGroup = undefined;
        if (this.meta.recycleBinEnabled && this.meta.recycleBinUuid) {
            this.createRecycleBin();
            toGroup = this.getGroup(this.meta.recycleBinUuid);
        }
        if (this.isInRecycleBin(object)) {
            toGroup = undefined;
        }
        this.move(object, toGroup);
    }

    /**
     * Creates a binary in the db and returns an object that can be put to entry.binaries
     */
    createBinary(value: KdbxBinary): Promise<KdbxBinaryWithHash> {
        return this.binaries.add(value);
    }

    /**
     * Import an entry from another file
     * It's up to caller to decide what should happen to the original entry in the source file
     * Returns the new entry
     * @param entry - entry to be imported
     * @param group - target parent group
     * @param file - the source file containing the group
     */
    importEntry(entry: KdbxEntry, group: KdbxGroup, file: Kdbx): KdbxEntry {
        const newEntry = new KdbxEntry();
        const uuid = KdbxUuid.random();

        newEntry.copyFrom(entry);
        newEntry.uuid = uuid;

        for (const historyEntry of entry.history) {
            const newHistoryEntry = new KdbxEntry();
            newHistoryEntry.copyFrom(historyEntry);
            newHistoryEntry.uuid = uuid;
            newEntry.history.push(newHistoryEntry);
        }

        const binaries = new Map<string, KdbxBinaryWithHash>();
        const customIcons = new Set<string>();
        for (const e of newEntry.history.concat(newEntry)) {
            if (e.customIcon) {
                customIcons.add(e.customIcon.id);
            }
            for (const binary of e.binaries.values()) {
                if (KdbxBinaries.isKdbxBinaryWithHash(binary)) {
                    binaries.set(binary.hash, binary);
                }
            }
        }

        for (const binary of binaries.values()) {
            const fileBinary = file.binaries.getValueByHash(binary.hash);
            if (fileBinary && !this.binaries.getValueByHash(binary.hash)) {
                this.binaries.addWithHash(binary);
            }
        }

        for (const customIconId of customIcons) {
            const customIcon = file.meta.customIcons.get(customIconId);
            if (customIcon) {
                this.meta.customIcons.set(customIconId, customIcon);
            }
        }

        group.entries.push(newEntry);

        newEntry.parentGroup = group;
        newEntry.times.update();

        return newEntry;
    }

    /**
     * Perform database cleanup
     * @param settings.historyRules - remove extra history, it it doesn't match defined rules, e.g. records number
     * @param settings.customIcons - remove unused custom icons
     * @param settings.binaries - remove unused binaries
     */
    cleanup(settings?: {
        historyRules?: boolean;
        customIcons?: boolean;
        binaries?: boolean;
    }): void {
        const now = new Date();
        const historyMaxItems =
            settings?.historyRules &&
            typeof this.meta.historyMaxItems === 'number' &&
            this.meta.historyMaxItems >= 0
                ? this.meta.historyMaxItems
                : undefined;
        const historyMaxSize =
            settings?.historyRules &&
            typeof this.meta.historyMaxSize === 'number' &&
            this.meta.historyMaxSize >= 0
                ? this.meta.historyMaxSize
                : undefined;

        const usedCustomIcons = new Set<string>();
        const usedBinaries = new Set<string>();

        const processEntry = (entry: KdbxEntry) => {
            if (entry.customIcon) {
                usedCustomIcons.add(entry.customIcon.id);
            }
            for (const binary of entry.binaries.values()) {
                if (KdbxBinaries.isKdbxBinaryWithHash(binary)) {
                    usedBinaries.add(binary.hash);
                }
            }
        };
        for (const item of this.getDefaultGroup().allGroupsAndEntries()) {
            if (item instanceof KdbxEntry) {
                item.maintainHistory(historyMaxItems, historyMaxSize);
                processEntry(item);
                if (item.history) {
                    for (const historyEntry of item.history) {
                        processEntry(historyEntry);
                    }
                }
            } else {
                if (item.customIcon) {
                    usedCustomIcons.add(item.customIcon.id);
                }
            }
        }

        if (settings?.customIcons) {
            for (const customIcon of this.meta.customIcons.keys()) {
                if (!usedCustomIcons.has(customIcon)) {
                    const uuid = new KdbxUuid(customIcon);
                    this.addDeletedObject(uuid, now);
                    this.meta.customIcons.delete(customIcon);
                }
            }
        }
        if (settings?.binaries) {
            for (const binary of this.binaries.getAllWithHashes()) {
                if (!usedBinaries.has(binary.hash)) {
                    this.binaries.deleteWithHash(binary.hash);
                }
            }
        }
    }

    /**
     * 附件池与 entry.binaries 的值同步（S4 附件磁盘化）：
     * 附件池转换为磁盘引用或物化回内存后，entry 仍持有旧的共享值对象，
     * 需要把每个 entry（含历史记录）的附件值替换为池中的当前值，
     * 否则内存附件不会被 GC 回收 / 保存语义不一致。
     */
    rebindEntryBinaries(): void {
        const processEntry = (entry: KdbxEntry) => {
            for (const [key, binary] of entry.binaries) {
                if (!KdbxBinaries.isKdbxBinaryWithHash(binary)) {
                    continue;
                }
                const value = this.binaries.getValueByHash(binary.hash);
                if (value !== undefined && value !== binary.value) {
                    entry.binaries.set(key, { hash: binary.hash, value });
                }
            }
        };
        for (const item of this.getDefaultGroup().allGroupsAndEntries()) {
            if (item instanceof KdbxEntry) {
                processEntry(item);
                for (const historyEntry of item.history) {
                    processEntry(historyEntry);
                }
            }
        }
    }

    /**
     * Merge the db with another db
     * Some parts of the remote DB are copied by reference, so it should NOT be modified after merge
     * Suggested use case:
     * - open the local db
     * - get a remote db somehow and open in
     * - merge the remote db into the local db: local.merge(remote)
     * - close the remote db
     * @param remote - database to merge in
     */
    merge(remote: Kdbx): void {
        const root = this.getDefaultGroup();
        const remoteRoot = remote.getDefaultGroup();

        if (!root || !remoteRoot) {
            throw new KdbxError(ErrorCodes.MergeError, 'no default group');
        }
        if (!root.uuid.equals(remoteRoot.uuid)) {
            throw new KdbxError(ErrorCodes.MergeError, 'default group is different');
        }

        const objectMap = this.getObjectMap();
        for (const rem of remote.deletedObjects) {
            if (rem.uuid && rem.deletionTime && !objectMap.deleted.has(rem.uuid.id)) {
                this.deletedObjects.push(rem);
                objectMap.deleted.set(rem.uuid.id, rem.deletionTime);
            }
        }
        for (const remoteBinary of remote.binaries.getAllWithHashes()) {
            if (!this.binaries.getValueByHash(remoteBinary.hash)) {
                this.binaries.addWithHash(remoteBinary);
            }
        }

        const remoteObjectMap = remote.getObjectMap();
        objectMap.remoteEntries = remoteObjectMap.entries;
        objectMap.remoteGroups = remoteObjectMap.groups;

        this.meta.merge(remote.meta, objectMap);
        root.merge(objectMap);

        this.cleanup({ historyRules: true, customIcons: true, binaries: true });
    }

    /**
     * Gets editing state tombstones (for successful merge)
     * The replica must save this state with the db, assign in on opening the db,
     * and call removeLocalEditState on successful upstream push.
     * This state is JSON serializable.
     */
    getLocalEditState(): KdbxEditState {
        const editingState: KdbxEditState = {
            entries: {}
        };
        for (const entry of this.getDefaultGroup().allEntries()) {
            if (entry._editState && entry.uuid && editingState.entries) {
                editingState.entries[entry.uuid.id] = entry._editState;
            }
        }
        if (this.meta._editState) {
            editingState.meta = this.meta._editState;
        }
        return editingState;
    }

    /**
     * Sets editing state tombstones returned previously by getLocalEditState
     * The replica must call this method on opening the db to the state returned previously on getLocalEditState.
     * @param editingState - result of getLocalEditState invoked before on saving the db
     */
    setLocalEditState(editingState: KdbxEditState): void {
        for (const entry of this.getDefaultGroup().allEntries()) {
            if (editingState.entries?.[entry.uuid.id]) {
                entry._editState = editingState.entries[entry.uuid.id];
            }
        }
        if (editingState.meta) {
            this.meta._editState = editingState.meta;
        }
    }

    /**
     * Removes editing state tombstones
     * Immediately after successful upstream push the replica must:
     * - call this method
     * - discard any previous state obtained by getLocalEditState call before
     */
    removeLocalEditState(): void {
        for (const entry of this.getDefaultGroup().allEntries()) {
            entry._editState = undefined;
        }
        this.meta._editState = undefined;
    }

    /**
     * Upgrade the file to latest version
     */
    upgrade(): void {
        this.setVersion(KdbxHeader.MaxFileVersion);
    }

    /**
     * Set the file version to a specified number
     */
    setVersion(version: 3 | 4): void {
        this.meta.headerHash = undefined;
        this.meta.settingsChanged = new Date();
        this.header.setVersion(version);
    }

    /**
     * Set file key derivation function
     * @param kdf - KDF id, from KdfId
     */
    setKdf(kdf: string): void {
        this.meta.headerHash = undefined;
        this.meta.settingsChanged = new Date();
        this.header.setKdf(kdf);
    }

    private getObjectMap(): MergeObjectMap {
        const objectMap: MergeObjectMap = {
            entries: new Map<string, KdbxEntry>(),
            groups: new Map<string, KdbxGroup>(),
            remoteEntries: new Map<string, KdbxEntry>(),
            remoteGroups: new Map<string, KdbxGroup>(),
            deleted: new Map<string, Date>()
        };
        for (const item of this.getDefaultGroup().allGroupsAndEntries()) {
            if (objectMap.entries.has(item.uuid.id)) {
                throw new KdbxError(ErrorCodes.MergeError, `duplicate: ${item.uuid}`);
            }
            if (item instanceof KdbxEntry) {
                objectMap.entries.set(item.uuid.id, item);
            } else {
                objectMap.groups.set(item.uuid.id, item);
            }
        }
        for (const deletedObject of this.deletedObjects) {
            if (deletedObject.uuid && deletedObject.deletionTime) {
                objectMap.deleted.set(deletedObject.uuid.id, deletedObject.deletionTime);
            }
        }
        return objectMap;
    }

    loadFromXml(ctx: KdbxContext): Promise<Kdbx> {
        if (!this.xml) {
            throw new KdbxError(ErrorCodes.InvalidState, 'xml is not set');
        }
        const doc = this.xml.documentElement;
        if (doc.tagName !== XmlNames.Elem.DocNode) {
            throw new KdbxError(ErrorCodes.FileCorrupt, 'bad xml root');
        }
        this.parseMeta(ctx);
        return this.binaries.computeHashes().then(() => {
            this.parseRoot(ctx);
            return this;
        });
    }

    private parseMeta(ctx: KdbxContext): void {
        if (!this.xml) {
            throw new KdbxError(ErrorCodes.InvalidState, 'xml is not set');
        }
        const node = XmlUtils.getChildNode(
            this.xml.documentElement,
            XmlNames.Elem.Meta,
            'no meta node'
        );
        this.meta = KdbxMeta.read(node, ctx);
    }

    private parseRoot(ctx: KdbxContext): void {
        if (!this.xml) {
            throw new KdbxError(ErrorCodes.InvalidState, 'xml is not set');
        }
        this.groups = [];
        this.deletedObjects = [];
        const node = XmlUtils.getChildNode(
            this.xml.documentElement,
            XmlNames.Elem.Root,
            'no root node'
        );
        for (let i = 0, cn = node.childNodes, len = cn.length; i < len; i++) {
            const childNode = <Element>cn[i];
            switch (childNode.tagName) {
                case XmlNames.Elem.Group:
                    this.readGroup(childNode, ctx);
                    break;
                case XmlNames.Elem.DeletedObjects:
                    this.readDeletedObjects(childNode);
                    break;
            }
        }
    }

    private readDeletedObjects(node: Node): void {
        for (let i = 0, cn = node.childNodes, len = cn.length; i < len; i++) {
            const childNode = <Element>cn[i];
            switch (childNode.tagName) {
                case XmlNames.Elem.DeletedObject:
                    this.deletedObjects.push(KdbxDeletedObject.read(childNode));
                    break;
            }
        }
    }

    private readGroup(node: Node, ctx: KdbxContext): void {
        this.groups.push(KdbxGroup.read(node, ctx));
    }

    buildXml(ctx: KdbxContext): void {
        const xml = XmlUtils.create(XmlNames.Elem.DocNode);
        this.meta.write(xml.documentElement, ctx);
        const rootNode = XmlUtils.addChildNode(xml.documentElement, XmlNames.Elem.Root);
        for (const g of this.groups) {
            g.write(rootNode, ctx);
        }
        const delObjNode = XmlUtils.addChildNode(rootNode, XmlNames.Elem.DeletedObjects);
        for (const d of this.deletedObjects) {
            d.write(delObjNode, ctx);
        }
        this.xml = xml;
    }

    /**
     * 分块构建 XML（主线程 KPSN 快照路径）：工作队列逐分组/条目写出 + 时间片
     * 宏任务让出，避免大库 buildXml 主线程 6s 阻塞冻结。
     * 每个父节点下子节点追加顺序与 buildXml 一致（分组先于条目，各自保持原序），
     * 产出的文档树与 buildXml 完全一致。
     */
    async buildXmlChunked(
        ctx: KdbxContext,
        yieldFn: () => Promise<void>,
        onProgress?: (done: number, total: number) => void
    ): Promise<void> {
        const xml = XmlUtils.create(XmlNames.Elem.DocNode);
        this.meta.write(xml.documentElement, ctx);
        const rootNode = XmlUtils.addChildNode(xml.documentElement, XmlNames.Elem.Root);
        let total = 0;
        for (const g of this.groups) {
            total += countGroupItems(g);
        }
        const tasks: BuildXmlTask[] = [];
        for (const g of this.groups) {
            tasks.push({ isGroup: true, group: g, parent: rootNode });
        }
        let cursor = 0;
        let done = 0;
        let lastYield = Date.now();
        while (cursor < tasks.length) {
            const task = tasks[cursor];
            cursor++;
            if (task.isGroup && task.group) {
                const group = task.group;
                const node = group.writeSelf(task.parent, ctx);
                for (const sub of group.groups) {
                    tasks.push({ isGroup: true, group: sub, parent: node });
                }
                for (const entry of group.entries) {
                    tasks.push({ isGroup: false, entry: entry, parent: node });
                }
            } else if (!task.isGroup && task.entry) {
                task.entry.write(task.parent, ctx);
            }
            done++;
            if ((done & 63) === 0 && Date.now() - lastYield >= 50) {
                lastYield = Date.now();
                if (onProgress) {
                    onProgress(done, total);
                }
                await yieldFn();
            }
        }
        const delObjNode = XmlUtils.addChildNode(rootNode, XmlNames.Elem.DeletedObjects);
        for (const d of this.deletedObjects) {
            d.write(delObjNode, ctx);
        }
        if (onProgress) {
            onProgress(total, total);
        }
        this.xml = xml;
    }

    /**
     * 分块构建虚拟 XML 树（免 DOM：save-ready 容器产出 / v2 快照产出路径）。
     * 任务队列结构与 buildXmlChunked 完全一致（分组先于条目、各自保持原序），
     * 写函数经类型桥接作用于 VirtualXmlElement；不触碰 this.xml。
     * @returns 虚拟文档（调用方接 serializeVirtual*Chunked 序列化后即弃）
     */
    async buildVirtualXmlChunked(
        ctx: KdbxContext,
        yieldFn: () => Promise<void>,
        onProgress?: (done: number, total: number) => void
    ): Promise<VirtualXmlDocument> {
        const xml = new VirtualXmlDocument(XmlNames.Elem.DocNode);
        this.meta.write(xml.documentElement as unknown as Node, ctx);
        const rootNode = xml.documentElement.appendChild(
            xml.createElement(XmlNames.Elem.Root)
        );
        let total = 0;
        for (const g of this.groups) {
            total += countGroupItems(g);
        }
        const tasks: VirtualBuildXmlTask[] = [];
        for (const g of this.groups) {
            tasks.push({ isGroup: true, group: g, parent: rootNode });
        }
        let cursor = 0;
        let done = 0;
        let lastYield = Date.now();
        while (cursor < tasks.length) {
            const task = tasks[cursor];
            cursor++;
            if (task.isGroup && task.group) {
                const group = task.group;
                const node = group.writeSelf(
                    task.parent as unknown as Node, ctx
                ) as unknown as VirtualXmlElement;
                for (const sub of group.groups) {
                    tasks.push({ isGroup: true, group: sub, parent: node });
                }
                for (const entry of group.entries) {
                    tasks.push({ isGroup: false, entry: entry, parent: node });
                }
            } else if (!task.isGroup && task.entry) {
                task.entry.write(task.parent as unknown as Element, ctx);
            }
            done++;
            if ((done & 63) === 0 && Date.now() - lastYield >= 50) {
                lastYield = Date.now();
                if (onProgress) {
                    onProgress(done, total);
                }
                await yieldFn();
            }
        }
        const delObjNode = rootNode.appendChild(
            xml.createElement(XmlNames.Elem.DeletedObjects)
        );
        for (const d of this.deletedObjects) {
            d.write(delObjNode as unknown as Node, ctx);
        }
        if (onProgress) {
            onProgress(total, total);
        }
        return xml;
    }

    versionIsAtLeast(major: number, minor: number): boolean {
        return (
            this.versionMajor > major || (this.versionMajor === major && this.versionMinor >= minor)
        );
    }

    /**
     * P2-4 M1：评估库内是否使用了 KDBX 4.1 特性。
     * 对齐 KeePass GetMinKdbxVersion（KdbxFile.cs，保存时按实际特性计算最低版本）
     * 与 KeePassXC kdbxVersionRequired：
     * - 分组 Tags、条目 QualityCheck（仅 4.1 写出）
     * - PreviousParentGroup（本应用以其为回收站恢复原位置依据，KeePassXC 亦计入）
     * - CustomData 项 LastModificationTime（meta/条目/分组）
     * - 自定义图标 Name / LastModificationTime
     */
    uses41Features(): boolean {
        for (const icon of this.meta.customIcons.values()) {
            if (icon && (icon.name !== undefined || icon.lastModified !== undefined)) {
                return true;
            }
        }
        if (Kdbx.customDataHasLastModified(this.meta.customData)) {
            return true;
        }
        if (!this.groups.length) {
            return false;
        }
        for (const item of this.getDefaultGroup().allGroupsAndEntries()) {
            if (item instanceof KdbxGroup) {
                if (
                    item.tags.length > 0 ||
                    item.previousParentGroup !== undefined ||
                    Kdbx.customDataHasLastModified(item.customData)
                ) {
                    return true;
                }
            } else if (
                item.qualityCheck !== undefined ||
                item.previousParentGroup !== undefined ||
                Kdbx.customDataHasLastModified(item.customData)
            ) {
                return true;
            }
        }
        return false;
    }

    private static customDataHasLastModified(customData: KdbxCustomDataMap | undefined): boolean {
        if (!customData) {
            return false;
        }
        for (const item of customData.values()) {
            if (item && item.lastModified !== undefined) {
                return true;
            }
        }
        return false;
    }

    /**
     * P2-4 M1：保存前自动升级次版本（KeePass GetMinKdbxVersion 语义）。
     * 仅 4.0 → 4.1：次版本升级无加密/头部结构变更，KeePass 2.x 打开即静默升级；
     * 3.x 不自动升级（涉及加密结构变更，须用户显式 upgrade()）。
     */
    upgradeMinorVersionIfNeeded(): void {
        if (this.versionMajor === 4 && this.versionMinor === 0 && this.uses41Features()) {
            this.header.versionMinor = 1;
        }
    }
}
