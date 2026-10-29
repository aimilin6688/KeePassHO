import Argon2Test from './crypto/argon2.test';
import ChaCha20Test from './crypto/chacha20.test';
import CryptoEngineTest from './crypto/crypto-engine.test';
import HashedBlockTransformTest from './crypto/hashed-block-transform.test';
import HmacBlockTransformTest from './crypto/hmac-block-transform.test';
import StreamingCryptoTest from './crypto/streaming-crypto.test';
import KeyEncryptorAesTest from './crypto/key-encryptor-aes.test';
import KeyEncryptorKdfTest from './crypto/key-encryptor-kdf.test';
import ProtectSaltGeneratorTest from './crypto/protected-salt-generator.test';
import ProtectedValueTest from './crypto/protected-value.test';
import Salsa20Test from './crypto/salsa20.test';

import KdbxErrorTest from './errors/kdbx-error.test';


import KdbxMergeTest from './format/kdbx.merge.test';
import KdbxTest from './format/kdbx.test';
import KdbxLoadFromFileTest from './format/kdbx-load-from-file.test';
import KdbxStreamingLoadTest from './format/kdbx-streaming-load.test';
import KdbxSaveToFileTest from './format/kdbx-save-to-file.test';
import KdbxSaveKdfSaltTest from './format/kdbx-save-kdf-salt.test';
import KdbxSaveFragmentCacheTest from './format/kdbx-save-fragment-cache.test';
import KdbxXmlPullParserTest from './format/kdbx-xml-pull-parser.test';
import KdbxAttachmentStoreTest from './format/kdbx-attachment-store.test';
import KdbxBinariesTest from './format/kdbx-binaries.test';
import KdbxCredentialsTest from './format/kdbx-credentials.test';
import KdbxCustomDataTest from './format/kdbx-custom-data.test';
import KdbxHeaderTest from './format/kdbx-header.test';
import KdbxUuidTest from './format/kdbx-uuid.test';
import KdbxFieldReferenceTest from './format/kdbx-field-reference.test';


import BinaryStreamTest from './utils/binary-stream.test';
import ByteUtilsTest from './utils/byte-utils.test';
import Int64Test from './utils/int64.test';
import VarDictionaryTest from './utils/var-dictionary.test';
import XmlUtilsTest from './utils/xml-utils.test';
import FileUtilsTest from './utils/file-utils.test';


export default function testsuite() {
  // ------- crypto tests ----------------
  Argon2Test();
  ChaCha20Test();
  CryptoEngineTest();
  HashedBlockTransformTest();
  HmacBlockTransformTest();
  StreamingCryptoTest();
  KeyEncryptorAesTest();
  KeyEncryptorKdfTest();
  ProtectSaltGeneratorTest();
  ProtectedValueTest();
  Salsa20Test();

 //   ------- errors tests ----------------
  KdbxErrorTest();

  // ------- format tests ----------------
  KdbxMergeTest();
  KdbxTest();
  KdbxLoadFromFileTest();
  KdbxStreamingLoadTest();
  KdbxSaveToFileTest();
  KdbxSaveKdfSaltTest();
  KdbxSaveFragmentCacheTest();
  KdbxXmlPullParserTest();
  KdbxAttachmentStoreTest();
  KdbxBinariesTest();
  KdbxCredentialsTest();
  KdbxCustomDataTest();
  KdbxHeaderTest();
  KdbxUuidTest();
  KdbxFieldReferenceTest();

  // ------- utils tests ----------------
  BinaryStreamTest();
  ByteUtilsTest();
  Int64Test();
  VarDictionaryTest();
  XmlUtilsTest();
  FileUtilsTest();
}