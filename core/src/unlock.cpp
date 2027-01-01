// Reports how a PDF is protected and writes unlocked copies.
#include "unlock.h"

#include <fcntl.h>
#include <fpdf_attachment.h>
#include <fpdfview.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <map>
#include <qpdf/Buffer.hh>
#include <qpdf/PDFVersion.hh>
#include <qpdf/Pl_Buffer.hh>
#include <qpdf/Pl_Discard.hh>
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFExc.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <qpdf/QPDFWriter.hh>
#include <random>
#include <set>

#include "lock.h"
#include "view.h"

using namespace qc;

namespace {

using Bytes = std::shared_ptr<const std::string>;
using Guard = std::lock_guard<std::recursive_mutex>;

using Failure = UnlockFailure;

void setText(char *to, size_t size, const std::string &s) {
  snprintf(to, size, "%s", s.c_str());
}

struct File {
  explicit File(int f) : fd(f) {}
  ~File() {
    if (fd >= 0) close(fd);
  }
  File(const File &) = delete;
  File &operator=(const File &) = delete;
  int fd;
};

Bytes readAll(const char *path) {
  // Without O_NONBLOCK, opening a pipe would wait for a writer.
  File file(open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK));
  const int fd = file.fd;
  if (fd < 0) return nullptr;
  auto out = std::make_shared<std::string>();
  struct stat st;
  bool ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode);
  if (ok) out->resize(size_t(st.st_size));
  for (size_t at = 0; ok && at < out->size();) {
    ssize_t n = read(fd, &(*out)[at], out->size() - at);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) ok = false;
    else at += size_t(n);
  }
  return ok ? out : nullptr;
}

// Some downloads carry junk after their end. qpdf looks for the end only in the
// last kilobyte, so leave out a long tail that holds no objects.
Bytes readPdf(const char *path) {
  Bytes b = readAll(path);
  size_t end = b ? b->rfind("%%EOF") : std::string::npos;
  if (end == std::string::npos || b->size() - end < 1000 || b->find("obj", end) != std::string::npos ||
      b->find("xref", end) != std::string::npos)
    return b;
  return std::make_shared<const std::string>(b->substr(0, end + 5) + "\n");
}

// ---- State -----------------------------------------------------------------

struct Opened {
  std::unique_ptr<QPDF> pdf = std::make_unique<QPDF>();
  bool open = false;
  qpdf_error_code_e error = qpdf_e_success;
};

// Why qpdf can't use this encryption, if neither password matched.
qpdf_error_code_e encryptionError(QPDF &pdf) {
  auto dict = pdf.getTrailer().getKey("/Encrypt");
  if (!dict.isDictionary()) return qpdf_e_damaged_pdf;
  if (!dict.getKey("/Filter").isNameAndEquals("/Standard")) return qpdf_e_unsupported;
  int r = 0, p = 0;
  pdf.isEncrypted(r, p);
  if (r) return qpdf_e_password;
  return dict.getKey("/R").isInteger() && dict.getKey("/V").isInteger() &&
                 (dict.getKey("/R").getIntValue() > 6 || dict.getKey("/V").getIntValue() > 5)
             ? qpdf_e_unsupported
             : qpdf_e_damaged_pdf;
}

Opened tryOpen(const Bytes &bytes, const char *password) {
  Opened o;
  o.pdf->setSuppressWarnings(true);
  try {
    o.pdf->processMemoryFile("document", bytes->data(), bytes->size(), password);
    o.open = true;
    // With enough data after its end, a file is repaired first, and qpdf then
    // ignores that the password was wrong.
    if (o.pdf->isEncrypted() && !o.pdf->userPasswordMatched() && !o.pdf->ownerPasswordMatched()) {
      o.open = false;
      o.error = encryptionError(*o.pdf);
    }
  } catch (QPDFExc &e) {
    o.error = e.getErrorCode();
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &) {
    o.error = qpdf_e_damaged_pdf;
  }
  return o;
}

std::string handlerName(QPDFObjectHandle name) {
  std::string out;
  if (name.isName())
    for (char c : name.getName().substr(1))
      if (out.size() < 60) out += isalnum(static_cast<unsigned char>(c)) || strchr("._-", c) ? c : '_';
  return out;
}

bool hasSignature(QPDF &pdf) {
  auto isSignature = [](QPDFObjectHandle v) { return v.isDictionary() && v.hasKey("/ByteRange"); };
  auto root = pdf.getRoot();
  auto perms = root.getKey("/Perms");
  if (perms.isDictionary())
    for (auto &k : perms.getKeys())
      if (isSignature(perms.getKey(k))) return true;
  auto form = root.getKey("/AcroForm");
  if (!form.isDictionary() || !form.getKey("/Fields").isArray()) return false;
  auto todo = form.getKey("/Fields").getArrayAsVector();
  std::set<QPDFObjGen> seen;
  while (!todo.empty()) {
    auto field = todo.back();
    todo.pop_back();
    if (!field.isDictionary() || (field.isIndirect() && !seen.insert(field.getObjGen()).second)) continue;
    if (isSignature(field.getKey("/V"))) return true;
    if (field.getKey("/Kids").isArray())
      for (auto &k : field.getKey("/Kids").getArrayAsVector()) todo.push_back(k);
  }
  return false;
}

// A readable cover file can carry the real document as an encrypted payload.
QPDFObjectHandle encryptedPayload(QPDF &pdf) {
  auto files = pdf.getRoot().getKey("/AF");
  if (files.isArray())
    for (auto &f : files.getArrayAsVector())
      if (f.isDictionary() && f.getKey("/AFRelationship").isNameAndEquals("/EncryptedPayload")) return f.getKey("/EP");
  return QPDFObjectHandle::newNull();
}

bool contentIsReadable(QPDF &pdf) {
  for (auto &page : QPDFPageDocumentHelper(pdf).getAllPages())
    for (auto &c : page.getPageContents()) {
      Pl_Discard sink;
      bool tried = false;
      if (c.isStream() && !c.pipeStreamData(&sink, &tried, 0, qpdf_dl_generalized, true)) return false;
    }
  return true;
}

// True if a file that seems plain was encrypted before it was damaged.
bool lostEncryption(const std::string &bytes, bool repaired) {
  if (repaired)
    for (const char *trace : {"/Encrypt", "/Filter /Standard", "/Filter/Standard", "/Adobe.PubSec"})
      if (bytes.find(trace) != std::string::npos) return true;
  // A trailer that refers to an encryption dictionary which isn't there.
  for (size_t at = bytes.find("/Encrypt "); at != std::string::npos; at = bytes.find("/Encrypt ", at + 1)) {
    int object, generation, end = 0;
    if (sscanf(bytes.substr(at + 9, 32).c_str(), "%d %d R%n", &object, &generation, &end) != 2 || !end) continue;
    const size_t from = at > 1000 ? at - 1000 : 0;
    const std::string before = bytes.substr(from, at - from);
    if (before.find("trailer") != std::string::npos || before.find("/XRef") != std::string::npos) return true;
  }
  return false;
}

void describe(qc_protection &p, qc_protection_state state, const std::string &message) {
  p.state = state;
  setText(p.message, sizeof p.message, message);
}

void readEncryption(QPDF &pdf, qc_protection &p) {
  int r = 0, perms = 0, v = 0;
  QPDF::encryption_method_e stream = QPDF::e_none, string = QPDF::e_none, file = QPDF::e_none;
  pdf.isEncrypted(r, perms, v, stream, string, file);
  p.revision = r;
  auto dict = pdf.getTrailer().getKey("/Encrypt");
  auto main = stream != QPDF::e_none ? stream : string != QPDF::e_none ? string : file;
  p.attachments_only = v >= 4 && stream == QPDF::e_none && string == QPDF::e_none;
  if (v >= 1 && v < 4) {
    auto length = dict.getKey("/Length");
    p.cipher = QC_CIPHER_RC4;
    long long bits = length.isInteger() ? length.getIntValue() : 128;
    // The same reading of odd values as in qpdf.
    p.key_bits = v == 1 ? 40 : bits % 8 || bits < 40 || bits > 128 ? 128 : int(bits);
  } else {
    p.cipher = main == QPDF::e_rc4                              ? QC_CIPHER_RC4
               : main == QPDF::e_aes || main == QPDF::e_aesv3   ? QC_CIPHER_AES
               : main == QPDF::e_none && !p.attachments_only    ? QC_CIPHER_NONE
                                                                : QC_CIPHER_UNKNOWN;
    p.key_bits = main == QPDF::e_aesv3 ? 256 : p.cipher == QC_CIPHER_UNKNOWN ? 0 : 128;
  }
  auto meta = dict.getKey("/EncryptMetadata");
  p.metadata_encrypted = !p.attachments_only && !(v >= 4 && meta.isBool() && !meta.getBoolValue());
  if (!pdf.allowPrintLowRes()) p.forbids |= QC_FORBIDS_PRINTING;
  if (!pdf.allowPrintHighRes()) p.forbids |= QC_FORBIDS_PRINTING_WELL;
  if (!pdf.allowModifyOther()) p.forbids |= QC_FORBIDS_CHANGES;
  if (!pdf.allowExtractAll()) p.forbids |= QC_FORBIDS_COPYING;
  if (!pdf.allowModifyAnnotation()) p.forbids |= QC_FORBIDS_COMMENTS;
  if (!pdf.allowModifyForm()) p.forbids |= QC_FORBIDS_FORMS;
  if (!pdf.allowModifyAssembly()) p.forbids |= QC_FORBIDS_PAGE_CHANGES;
}

// Every crypt filter that the file refers to has to be one qpdf can apply.
bool knownFilters(QPDF &pdf) {
  auto dict = pdf.getTrailer().getKey("/Encrypt");
  if (!dict.getKey("/CF").isDictionary()) return true;
  for (const char *key : {"/StmF", "/StrF", "/EFF"}) {
    auto name = dict.getKey(key);
    if (!name.isName() || name.isNameAndEquals("/Identity")) continue;
    auto filter = dict.getKey("/CF").getKey(name.getName());
    if (!filter.isDictionary()) return false;
    auto method = filter.getKey("/CFM");
    if (method.isName() && !method.isNameAndEquals("/V2") && !method.isNameAndEquals("/AESV2") &&
        !method.isNameAndEquals("/AESV3") && !method.isNameAndEquals("/None"))
      return false;
  }
  return true;
}

void inspect(const Bytes &bytes, qc_protection &p) {
  p = {};
  p.is_signed = p.page_count = -1;
  Opened o = tryOpen(bytes, "");
  if (o.open && o.pdf->isEncrypted() && !o.pdf->userPasswordMatched()) {
    // Only the owner password is empty. Other readers still ask for the open password.
    o.open = false;
    o.error = qpdf_e_password;
  }
  const bool encrypted = o.pdf->isEncrypted();
  p.needed_repair = o.pdf->anyWarnings();
  if (encrypted) {
    auto dict = o.pdf->getTrailer().getKey("/Encrypt");
    std::string handler = dict.isDictionary() ? handlerName(dict.getKey("/Filter")) : "";
    setText(p.handler, sizeof p.handler, handler);
    if (o.error == qpdf_e_unsupported || (dict.isDictionary() && !handler.empty() && !knownFilters(*o.pdf))) {
      p.cipher = QC_CIPHER_UNKNOWN;
      bool certificate = handler == "Adobe.PubSec" || handler == "Adobe.PPKLite" || handler.rfind("Entrust", 0) == 0;
      return describe(p, QC_PROTECTION_UNSUPPORTED,
                      certificate ? "This file is protected with certificates, not a password. Quire can't unlock it."
                      : handler == "Standard"
                          ? "This file uses a kind of encryption Quire doesn't know."
                          : "This file is protected by rights management software. Quire can't unlock it.");
    }
    if (o.open || o.error == qpdf_e_password) readEncryption(*o.pdf, p);
    if (o.error == qpdf_e_password)
      return describe(p, QC_PROTECTION_PASSWORD,
                      p.attachments_only ? "The files attached to this document need a password."
                                         : "This file needs a password to open.");
  }
  try {
    if (o.open) {
      p.page_count = int(QPDFPageDocumentHelper(*o.pdf).getAllPages().size());
      p.is_signed = hasSignature(*o.pdf);
    }
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &) {
    p.page_count = 0;
  }
  if (!o.open || p.page_count <= 0) {
    p.page_count = p.is_signed = -1;
    return describe(p, QC_PROTECTION_DAMAGED, "This file is damaged or isn't a PDF.");
  }
  if (encrypted) {
    p.owner_password_empty = o.pdf->ownerPasswordMatched();
    return describe(p, QC_PROTECTION_RESTRICTED,
                    "This file opens without a password. Its owner password is needed to lift its restrictions.");
  }
  if (lostEncryption(*bytes, p.needed_repair) || (p.needed_repair && !contentIsReadable(*o.pdf))) {
    p.page_count = p.is_signed = -1;
    return describe(p, QC_PROTECTION_DAMAGED, "Part of this file is missing, so it can't be read.");
  }
  if (auto payload = encryptedPayload(*o.pdf); payload.isDictionary()) {
    setText(p.handler, sizeof p.handler, handlerName(payload.getKey("/Subtype")));
    p.cipher = QC_CIPHER_UNKNOWN;
    return describe(p, QC_PROTECTION_UNSUPPORTED,
                    "The real document is inside this file, protected by rights management software. "
                    "Quire can't unlock it.");
  }
  describe(p, QC_PROTECTION_NONE, "This file isn't encrypted.");
}

// ---- Writing ---------------------------------------------------------------

// A stream can name its own crypt filter. qpdf only honours the name when
// optional entries are present, and would otherwise decrypt with the wrong
// filter without a warning. Spell them out.
void spellOutCryptFilters(QPDF &pdf) {
  auto encrypt = pdf.getTrailer().getKey("/Encrypt");
  auto filters = encrypt.getKey("/CF");
  auto objects = pdf.getAllObjects();
  // Programs disagree on whether a separate filter for attached files applies
  // to those that don't name it.
  std::set<QPDFObjGen> attached;
  auto name = [&](const char *key) { return encrypt.getKey(key).isName() ? encrypt.getKey(key).getName() : "/Identity"; };
  const bool separate = encrypt.getKey("/EFF").isName() && name("/EFF") != name("/StmF");
  if (separate)
    for (auto &o : objects)
      if (o.isDictionary() && o.getKey("/EF").isDictionary())
        for (auto &k : o.getKey("/EF").getKeys()) attached.insert(o.getKey("/EF").getKey(k).getObjGen());
  for (auto &o : objects) {
    if (!o.isStream()) continue;
    auto dict = o.getDict();
    auto filter = dict.getKey("/Filter"), parms = dict.getKey("/DecodeParms");
    if (!filter.isOrHasName("/Crypt")) {
      if (separate && (attached.count(o.getObjGen()) || dict.getKey("/Type").isNameAndEquals("/EmbeddedFile")))
        throw Failure{QC_UNLOCK_UNSUPPORTED, "The files attached to this document are encrypted in a way Quire doesn't know."};
      continue;
    }
    auto names = filter.isArray() ? filter.getArrayAsVector() : std::vector{filter};
    auto each = parms.isArray() ? parms.getArrayAsVector() : std::vector{parms};
    each.resize(names.size(), QPDFObjectHandle::newNull());
    int count = 0;
    for (auto &n : names) count += n.isNameAndEquals("/Crypt");
    if (!names[0].isNameAndEquals("/Crypt") || count != 1)
      throw Failure{QC_UNLOCK_UNSUPPORTED, "Part of this file is encrypted in a way Quire doesn't know."};
    auto name = each[0].isDictionary() ? each[0].getKey("/Name") : QPDFObjectHandle::newNull();
    if (!name.isName()) name = QPDFObjectHandle::newName("/Identity");
    if (!name.isNameAndEquals("/Identity")) {
      auto method = filters.isDictionary() ? filters.getKey(name.getName()) : filters;
      method = method.isDictionary() ? method.getKey("/CFM") : method;
      if (!method.isNameAndEquals("/V2") && !method.isNameAndEquals("/AESV2") && !method.isNameAndEquals("/AESV3"))
        throw Failure{QC_UNLOCK_UNSUPPORTED, "Part of this file is encrypted in a way Quire doesn't know."};
    }
    each[0] = QPDFObjectHandle::newDictionary(
        {{"/Type", QPDFObjectHandle::newName("/CryptFilterDecodeParms")}, {"/Name", name}});
    dict.replaceKey("/Filter", QPDFObjectHandle::newArray(names));
    dict.replaceKey("/DecodeParms", QPDFObjectHandle::newArray(each));
  }
}

int hexDigit(char c) {
  return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
}

// Signature contents are never encrypted, but qpdf only knows that when the
// dictionary says /Type /Sig, which timestamps don't. Decrypting destroys them.
// /ByteRange tells where they are in the file, so take them from there.
void restoreSignature(QPDFObjectHandle dict, const Bytes &bytes) {
  if (!dict.isDictionary() || dict.isDictionaryOfType("/Sig") || !dict.getKey("/Contents").isString()) return;
  auto range = dict.getKey("/ByteRange");
  if (!range.isArray() || range.getArrayNItems() != 4) return;
  long long v[4];
  for (int i = 0; i < 4; i++) {
    auto n = range.getArrayItem(i);
    if (!n.isInteger() || n.getIntValue() < 0 || n.getIntValue() > (long long)(bytes->size())) return;
    v[i] = n.getIntValue();
  }
  size_t from = size_t(v[0] + v[1]), to = size_t(v[2]);
  if (to > bytes->size() || from + 2 > to || (*bytes)[from] != '<' || (*bytes)[to - 1] != '>') return;
  std::string raw;
  int high = -1;
  for (size_t i = from + 1; i < to - 1; i++) {
    int d = hexDigit((*bytes)[i]);
    if (d < 0 && isspace(static_cast<unsigned char>((*bytes)[i]))) continue;
    if (d < 0) return;
    if (high < 0) high = d;
    else raw += char(high << 4 | d), high = -1;
  }
  if (high >= 0) raw += char(high << 4);
  dict.replaceKey("/Contents", QPDFObjectHandle::newString(raw));
}

void restoreSignatures(QPDF &pdf, const Bytes &bytes) {
  for (auto &o : pdf.getAllObjects()) {
    if (!o.isDictionary()) continue;
    restoreSignature(o, bytes);
    if (auto v = o.getKey("/V"); !v.isIndirect()) restoreSignature(v, bytes);
  }
}

// The version and level of Adobe's extensions that the catalogue announces.
PDFVersion announcedVersion(QPDF &pdf) {
  auto extensions = pdf.getRoot().getKey("/Extensions");
  auto adobe = extensions.isDictionary() ? extensions.getKey("/ADBE") : extensions;
  auto base = adobe.isDictionary() ? adobe.getKey("/BaseVersion") : adobe;
  int major = 0, minor = 0;
  if (!base.isName() || sscanf(base.getName().c_str(), "/%d.%d", &major, &minor) != 2) return {0, 0};
  return {major, minor, pdf.getExtensionLevel()};
}

// qpdf rewrites that entry when it doesn't match the file's header. A newer
// header makes it redundant, so it goes; writeUnlocked raises an older header.
void dropRedundantExtension(QPDF &pdf) {
  auto extensions = pdf.getRoot().getKey("/Extensions");
  if (!extensions.isDictionary() || !extensions.hasKey("/ADBE")) return;
  auto announced = announcedVersion(pdf), header = pdf.getVersionAsPDFVersion();
  // PDF 2.0 also allows a list here, which qpdf can't keep.
  if (announced.getMajor() > 0 && !(announced < PDFVersion(header.getMajor(), header.getMinor()))) return;
  extensions.removeKey("/ADBE");
  if (extensions.getKeys().empty()) pdf.getRoot().removeKey("/Extensions");
}

std::unique_ptr<QPDF> openSource(const Bytes &bytes, const Password &password) {
  Opened o = tryOpen(bytes, password.text().c_str());
  if (!o.open) throw Failure{QC_UNLOCK_INTERNAL, "The file couldn't be opened a second time."};
  spellOutCryptFilters(*o.pdf);
  dropRedundantExtension(*o.pdf);
  restoreSignatures(*o.pdf, bytes);
  return std::move(o.pdf);
}

Bytes writeUnlocked(QPDF &pdf) {
  // qpdf unpacks this one by itself otherwise.
  if (auto metadata = pdf.getRoot().getKey("/Metadata"); metadata.isStream()) metadata.setFilterOnWrite(false);
  QPDFWriter w(pdf);
  w.setOutputMemory();
  w.setPreserveEncryption(false);
  w.setDecodeLevel(qpdf_dl_none);
  w.setCompressStreams(false);
  w.setObjectStreamMode(qpdf_o_preserve);
  if (auto v = announcedVersion(pdf); v.getMajor() > 0) w.setMinimumPDFVersion(v);
  w.write();
  auto b = w.getBufferSharedPointer();
  return std::make_shared<const std::string>(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
}

// ---- Checking --------------------------------------------------------------

[[noreturn]] void differs(const std::string &what) {
  throw Failure{QC_UNLOCK_CHECK_FAILED, "The unlocked copy was dropped because " + what + "."};
}

// Walks both documents side by side: every object has to be the same.
class SameObjects {
 public:
  SameObjects(QPDF &a, QPDF &b) : source_(a) {
    auto ta = a.getTrailer(), tb = b.getTrailer();
    static const std::set<std::string> own = {"/Encrypt", "/ID",     "/Size", "/Prev",   "/XRefStm",    "/Type",
                                              "/Index",   "/W",      "/Length", "/Filter", "/DecodeParms"};
    dictionary(ta, tb, own);
    auto ia = ta.getKey("/ID"), ib = tb.getKey("/ID");
    if (ia.isArray() && ia.getArrayNItems() == 2 && ia.getArrayItem(0).isString() &&
        (!ib.isArray() || ib.getArrayNItems() != 2 ||
         ia.getArrayItem(0).getStringValue() != ib.getArrayItem(0).getStringValue()))
      differs("its document ID changed");
    while (!todo_.empty()) {
      auto [x, y] = todo_.back();
      todo_.pop_back();
      compare(x, y);
    }
  }
  int objects = 0, damaged = 0;
  int ownFilter = 0;  // streams that name their own decryption, such as attached files

 private:
  void push(QPDFObjectHandle a, QPDFObjectHandle b) {
    if (a.isIndirect()) {
      // Shared objects have to stay shared.
      if (!b.isIndirect() && !a.isNull()) differs("an object moved inside another");
      auto [it, fresh] = twin_.emplace(a.getObjGen(), b.getObjGen());
      if (!fresh && it->second != b.getObjGen() && !a.isNull()) differs("a shared object was split");
      if (!fresh) return;
      objects++;
    }
    todo_.emplace_back(a, b);
  }

  void compare(QPDFObjectHandle a, QPDFObjectHandle b) {
    if (a.getTypeCode() != b.getTypeCode()) differs("an object changed its type");
    if (a.isStream()) {
      stream(a, b);
    } else if (a.isDictionary()) {
      dictionary(a, b, {});
    } else if (a.isArray()) {
      int n = a.getArrayNItems();
      if (n != b.getArrayNItems()) differs("a list changed");
      for (int i = 0; i < n; i++) push(a.getArrayItem(i), b.getArrayItem(i));
    } else if (a.isString()) {
      if (a.getStringValue() != b.getStringValue()) differs("a string changed");
    } else if (a.unparseResolved() != b.unparseResolved()) {
      differs("a value changed");
    }
  }

  void dictionary(QPDFObjectHandle a, QPDFObjectHandle b, const std::set<std::string> &skip) {
    std::set<std::string> keys = a.getKeys();
    for (auto &k : b.getKeys()) keys.insert(k);
    for (auto &k : keys)
      if (!skip.count(k)) push(a.getKey(k), b.getKey(k));
  }

  void stream(QPDFObjectHandle a, QPDFObjectHandle b) {
    auto da = a.getDict(), db = b.getDict();
    std::set<std::string> skip = {"/Length"};
    if (da.getKey("/Filter").isOrHasName("/Crypt")) {
      // The copy has the same filters without the crypt filter, which comes first.
      skip.insert({"/Filter", "/DecodeParms"});
      for (const char *key : {"/Filter", "/DecodeParms"}) {
        auto x = da.getKey(key), y = db.getKey(key);
        int n = x.getArrayNItems(), m = y.isArray() ? y.getArrayNItems() : 0;
        if (m != n - 1 && !(n == 1 && y.isNull())) differs("a filter changed");
        for (int i = 0; i < m; i++) push(x.getArrayItem(i + 1), y.getArrayItem(i));
      }
    } else if (da.getKey("/DecodeParms").isArray() && da.getKey("/DecodeParms").getArrayNItems() == 0) {
      skip.insert("/DecodeParms");
    }
    auto x = a.getRawStreamData(), y = b.getRawStreamData();
    // qpdf drops the filters of a stream without data.
    if (x->getSize() == 0) skip.insert({"/Filter", "/DecodeParms"});
    dictionary(da, db, skip);
    if (x->getSize() != y->getSize() || memcmp(x->getBuffer(), y->getBuffer(), x->getSize()) != 0)
      differs("a data stream changed");
    const bool broken = isDamaged(a, x->getSize());
    damaged += broken;
    if (da.getKey("/Filter").isOrHasName("/Crypt") &&
        !da.getKey("/DecodeParms").getArrayItem(0).getKey("/Name").isNameAndEquals("/Identity")) {
      ownFilter++;
      if (broken || !provenPlain(a, x->getSize())) differs("part of the original, such as an attached file, couldn't be decrypted reliably");
    }
  }

  // PDFium can't read streams with their own crypt filter, so a wrong result has
  // to show here: in the recorded size, a further filter or the AES padding.
  static bool provenPlain(QPDFObjectHandle a, size_t plain) {
    auto dict = a.getDict();
    Pl_Buffer sink("unpacked");
    bool decoded = false;
    if (!a.pipeStreamData(&sink, &decoded, 0, qpdf_dl_generalized, true)) return false;
    auto parms = dict.getKey("/Params");
    auto size = parms.isDictionary() ? parms.getKey("/Size") : parms;
    if (decoded && size.isInteger()) return size.getUIntValue() == sink.getString().size();
    if (decoded && dict.getKey("/Filter").getArrayNItems() > 1) return true;
    auto length = dict.getKey("/Length");
    return length.isInteger() && size_t(length.getIntValue()) % 16 == 0 && plain + 16 + 4 <= size_t(length.getIntValue());
  }

  // Encryption hides damage: a broken stream still decrypts, to nonsense.
  bool isDamaged(QPDFObjectHandle a, size_t plain) {
    int r, p, v;
    QPDF::encryption_method_e stream, string, file;
    source_.isEncrypted(r, p, v, stream, string, file);
    auto length = a.getDict().getKey("/Length");
    if (v >= 4 && length.isInteger()) {
      // AES adds a 16-byte start value and 1 to 16 bytes of padding.
      size_t n = size_t(length.getIntValue());
      if (plain != n && (n % 16 || plain + 16 >= n)) return true;
    }
    Pl_Discard sink;
    bool tried = false;
    return !a.pipeStreamData(&sink, &tried, 0, qpdf_dl_generalized, true);
  }

  QPDF &source_;
  std::map<QPDFObjGen, QPDFObjGen> twin_;
  std::vector<std::pair<QPDFObjectHandle, QPDFObjectHandle>> todo_;
};

// Both files opened in PDFium, which decrypts the original with its own code.
class SamePages {
 public:
  SamePages(const Bytes &before, const Password &password, const Bytes &after, bool readAttachments) {
    Guard g(engineLock());
    try {
      a_ = std::make_unique<View>(before, password.text());
      b_ = std::make_unique<View>(after, "");
      if (!b_->ok()) differs("PDFium can't open it without a password");
      if (!a_->ok())
        throw Failure{QC_UNLOCK_CHECK_FAILED, "PDFium can't open the original, so a copy couldn't be checked."};
      pages = a_->pageCount();
      if (pages <= 0) throw Failure{QC_UNLOCK_DAMAGED, "This file has no readable pages."};
      if (b_->pageCount() != pages) differs("the number of pages changed");
      attachments = sameAttachments(before, password, after, readAttachments);
    } catch (...) {
      // The members would be closed only after the lock is released.
      a_.reset();
      b_.reset();
      throw;
    }
  }
  ~SamePages() {
    Guard g(engineLock());
    a_.reset();
    b_.reset();
  }

  void check(int page) {
    Guard g(engineLock());
    const std::string name = "page " + std::to_string(page + 1);
    double w = 0, h = 0, w2 = 0, h2 = 0;
    if (!a_->pageSize(page, w, h) || !(w > 0) || !(h > 0))
      throw Failure{QC_UNLOCK_DAMAGED, "The original's " + name + " can't be drawn, so a copy couldn't be checked."};
    if (!b_->pageSize(page, w2, h2) || w != w2 || h != h2) differs(name + " changed its size");
    auto x = a_->chars(page), y = b_->chars(page);
    if (x.size() != y.size()) differs("the text of " + name + " changed");
    for (size_t i = 0; i < x.size(); i++)
      if (x[i].text != y[i].text || x[i].origin.x != y[i].origin.x || x[i].origin.y != y[i].origin.y ||
          x[i].color != y[i].color)
        differs("the text of " + name + " changed");
    // 108 dots per inch, less for posters.
    double scale = std::min(1.5, std::sqrt(kMaxPixels / (w * h)));
    int pw = int(std::clamp(std::ceil(w * scale), 1.0, 16384.0)), ph = int(std::clamp(std::ceil(h * scale), 1.0, 16384.0));
    Image p = a_->render(page, scale, 0, 0, pw, ph, true), q = b_->render(page, scale, 0, 0, pw, ph, true);
    if (p.px.empty())
      throw Failure{QC_UNLOCK_DAMAGED, "The original's " + name + " can't be drawn, so a copy couldn't be checked."};
    if (p.px != q.px) differs(name + " looks different");
  }
  int pages = 0, attachments = 0;

 private:
  static constexpr double kMaxPixels = 4e6;

  struct Doc {
    Doc(const Bytes &b, const char *password) : d(FPDF_LoadMemDocument64(b->data(), b->size(), password)) {}
    ~Doc() {
      if (d) FPDF_CloseDocument(d);
    }
    FPDF_DOCUMENT d;
  };

  static bool attachment(FPDF_DOCUMENT d, int i, std::string &name, std::string &data) {
    FPDF_ATTACHMENT a = FPDFDoc_GetAttachment(d, i);
    if (!a) return false;
    name.resize(FPDFAttachment_GetName(a, nullptr, 0) + 1);
    FPDFAttachment_GetName(a, reinterpret_cast<FPDF_WCHAR *>(name.data()), name.size());
    unsigned long n = 0;
    if (!FPDFAttachment_GetFile(a, nullptr, 0, &n)) return false;
    data.resize(n);
    return n == 0 || FPDFAttachment_GetFile(a, data.data(), n, &n);
  }

  static int sameAttachments(const Bytes &before, const Password &password, const Bytes &after, bool readable) {
    Doc a(before, password.text().c_str()), b(after, nullptr);
    if (!a.d || !b.d) differs("PDFium can't open it without a password");
    if (FPDF_GetSecurityHandlerRevision(b.d) != -1) differs("it is still encrypted");
    int n = FPDFDoc_GetAttachmentCount(a.d), checked = 0;
    if (FPDFDoc_GetAttachmentCount(b.d) != n) differs("the number of attached files changed");
    for (int i = 0; i < n; i++) {
      std::string nameA, nameB, dataA, dataB;
      bool readA = attachment(a.d, i, nameA, dataA), readB = attachment(b.d, i, nameB, dataB);
      if (readA != readB || nameA != nameB || (readable && dataA != dataB)) differs("an attached file changed");
      checked += readA && readable;
    }
    return checked;
  }

  std::unique_ptr<View> a_, b_;
};

}  // namespace

void qc::checkUnlocked(const Bytes &original, const Password &password, const Bytes &copy, qc_unlock_progress progress,
                       void *context, qc_unlock_result &out) {
  bool ownFilter = false;
  {
    auto source = openSource(original, password);
    Opened unlocked = tryOpen(copy, nullptr);
    if (!unlocked.open) differs("it doesn't open without a password");
    if (unlocked.pdf->isEncrypted() || unlocked.pdf->getTrailer().hasKey("/Encrypt")) differs("it is still encrypted");
    SameObjects same(*source, *unlocked.pdf);
    if (unlocked.pdf->anyWarnings()) differs("it isn't a well-formed file");
    out.objects_checked = same.objects;
    if (same.damaged || source->anyWarnings()) out.warnings |= QC_UNLOCK_WARN_DAMAGED;
    ownFilter = same.ownFilter > 0;
    if (ownFilter) out.warnings |= QC_UNLOCK_WARN_ATTACHMENTS;
  }
  SamePages same(original, password, copy, !ownFilter);
  out.attachments_checked = same.attachments;
  for (int i = 0; i < same.pages; i++) {
    same.check(i);
    out.pages_checked = i + 1;
    if (progress && progress(context, i + 1, same.pages)) throw Failure{QC_UNLOCK_CANCELLED, "Unlocking was cancelled."};
  }
}

namespace {

// ---- Saving ----------------------------------------------------------------

[[noreturn]] void cantWrite(int error) {
  if (error == ENOSPC || error == EDQUOT) throw Failure{QC_UNLOCK_DISK_FULL, "There isn't enough free space for the copy."};
  if (error == EEXIST) throw Failure{QC_UNLOCK_OUTPUT_EXISTS, "A file with that name already exists."};
  throw Failure{QC_UNLOCK_CANT_WRITE, "The copy couldn't be written."};
}

// Moves a file without ever replacing another one.
int moveNew(const std::string &from, const std::string &to) {
#if defined(__APPLE__)
  if (renamex_np(from.c_str(), to.c_str(), RENAME_EXCL) == 0) return 0;
#elif defined(RENAME_NOREPLACE)
  if (renameat2(AT_FDCWD, from.c_str(), AT_FDCWD, to.c_str(), RENAME_NOREPLACE) == 0) return 0;
#else
  errno = ENOTSUP;
#endif
  if (errno != ENOTSUP && errno != EINVAL && errno != ENOSYS) return errno;
  // Some file systems can't do that in one step.
  struct stat st;
  if (lstat(to.c_str(), &st) == 0) return EEXIST;
  return rename(from.c_str(), to.c_str()) == 0 ? 0 : errno;
}

void saveNew(const std::string &path, const Bytes &bytes) {
  size_t slash = path.rfind('/');
  const std::string dir = slash == std::string::npos ? "." : slash == 0 ? "/" : path.substr(0, slash);
  std::random_device random;
  std::string temp;
  int fd = -1;
  for (int tries = 0; fd < 0 && tries < 16; tries++) {
    char name[48];
    snprintf(name, sizeof name, "/.quire-unlock-%08x%08x", random(), random());
    temp = dir + name;
    fd = open(temp.c_str(), O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0 && errno != EEXIST) cantWrite(errno);
  }
  if (fd < 0) throw Failure{QC_UNLOCK_CANT_WRITE, "The copy couldn't be written."};
  struct Remover {
    const std::string &path;
    bool armed = true;
    ~Remover() {
      if (armed) unlink(path.c_str());
    }
  } remover{temp};
  {
    File file(fd);
    for (size_t at = 0; at < bytes->size();) {
      ssize_t n = write(fd, bytes->data() + at, std::min(bytes->size() - at, size_t(1) << 20));
      if (n >= 0) at += size_t(n);
      else if (errno != EINTR) cantWrite(errno);
    }
    if (fsync(fd) != 0) cantWrite(errno);
    std::vector<char> back(1 << 16);
    size_t at = 0;
    for (;;) {
      ssize_t n = pread(fd, back.data(), back.size(), off_t(at));
      if (n < 0 && errno == EINTR) continue;
      if (n < 0 || size_t(n) > bytes->size() - at || memcmp(back.data(), bytes->data() + at, size_t(n)) != 0) cantWrite(EIO);
      if (n == 0) break;
      at += size_t(n);
    }
    if (at != bytes->size()) cantWrite(EIO);
    file.fd = -1;
    if (close(fd) != 0) cantWrite(errno);
  }
  if (int error = moveNew(temp, path)) cantWrite(error);
  remover.armed = false;
  // Best effort: makes the new name survive a power cut.
  if (int d = open(dir.c_str(), O_RDONLY | O_CLOEXEC); d >= 0) {
    fsync(d);
    close(d);
  }
}

// ---- Unlocking -------------------------------------------------------------

std::unique_ptr<Password> matchPassword(const Bytes &bytes, const qc_protection &p, const Password &given,
                                        uint32_t &matched) {
  for (auto &form : passwordForms(given, p.revision)) {
    Opened o = tryOpen(bytes, form->text().c_str());
    if (!o.open) {
      if (o.error == qpdf_e_password) continue;
      throw Failure{QC_UNLOCK_DAMAGED, "This file is damaged and can't be unlocked."};
    }
    uint32_t m = (o.pdf->userPasswordMatched() ? QC_MATCHED_OPEN : 0) |
                 (o.pdf->ownerPasswordMatched() ? QC_MATCHED_OWNER : 0);
    matched |= m;
    if (p.state == QC_PROTECTION_PASSWORD || (m & QC_MATCHED_OWNER)) return std::move(form);
  }
  if (matched)
    throw Failure{QC_UNLOCK_NEEDS_OWNER,
                  "That password only opens the file. Its owner password is needed to lift its restrictions."};
  throw Failure{QC_UNLOCK_WRONG_PASSWORD, p.state == QC_PROTECTION_RESTRICTED
                                              ? "That isn't the owner password of this file. Try again."
                                              : "That isn't the password of this file. Try again."};
}

std::string successMessage(uint32_t warnings) {
  std::string m = "The unlocked copy was saved and checked.";
  if (warnings & QC_UNLOCK_WARN_SIGNED) m += " Digital signatures in the copy are no longer valid.";
  if (warnings & QC_UNLOCK_WARN_DAMAGED) m += " The original is damaged or needed repair, so the copy may have the same faults.";
  if (warnings & QC_UNLOCK_WARN_ATTACHMENTS) m += " Some parts, such as attached files, couldn't be checked twice. Open them to make sure.";
  return m;
}

void unlock(const char *path, const char *outputPath, const Password &given, qc_unlock_progress progress,
            void *context, qc_unlock_result &out) {
  struct stat st;
  if (lstat(outputPath, &st) == 0) cantWrite(EEXIST);
  Bytes before = readPdf(path);
  if (!before) throw Failure{QC_UNLOCK_CANT_READ, "The file couldn't be read."};
  qc_protection p;
  inspect(before, p);
  if (p.state == QC_PROTECTION_NONE) throw Failure{QC_UNLOCK_NOT_ENCRYPTED, p.message};
  if (p.state == QC_PROTECTION_UNSUPPORTED) throw Failure{QC_UNLOCK_UNSUPPORTED, p.message};
  if (p.state == QC_PROTECTION_DAMAGED) throw Failure{QC_UNLOCK_DAMAGED, p.message};
  auto password = matchPassword(before, p, given, out.matched);

  Bytes after;
  {
    auto source = openSource(before, *password);
    if (hasSignature(*source)) out.warnings |= QC_UNLOCK_WARN_SIGNED;
    after = writeUnlocked(*source);
  }
  if (p.needed_repair) out.warnings |= QC_UNLOCK_WARN_DAMAGED;
  checkUnlocked(before, *password, after, progress, context, out);
  saveNew(outputPath, after);
}

}  // namespace

extern "C" {

qc_status qc_protection_read(const char *path, qc_protection *out) {
  if (!path || !out) return QC_ERR_ARGUMENT;
  *out = {};
  try {
    Bytes b = readPdf(path);
    if (!b) return QC_ERR_FILE;
    inspect(b, *out);
    return QC_OK;
  } catch (...) {
    *out = {};
    out->is_signed = out->page_count = -1;
    describe(*out, QC_PROTECTION_DAMAGED, "This file couldn't be examined.");
    return QC_ERR_INTERNAL;
  }
}

qc_unlock_status qc_unlock_file(const char *path, const char *output_path, const uint8_t *password, size_t length,
                                qc_unlock_progress progress, void *context, qc_unlock_result *out) {
  if (!out) return QC_UNLOCK_ARGUMENT;
  *out = {};
  auto finish = [&](qc_unlock_status s, const std::string &message) {
    setText(out->message, sizeof out->message, message);
    return out->status = s;
  };
  try {
    if (!path || !output_path || !*output_path || (!password && length))
      return finish(QC_UNLOCK_ARGUMENT, "Wrong argument.");
    if (length > 4096 || (length && memchr(password, 0, length)))
      return finish(QC_UNLOCK_WRONG_PASSWORD, "That isn't the password of this file. Try again.");
    Password given(length);
    for (size_t i = 0; i < length; i++) given.add(char(password[i]));
    unlock(path, output_path, given, progress, context, *out);
    return finish(QC_UNLOCK_OK, successMessage(out->warnings));
  } catch (Failure &f) {
    return finish(f.status, f.message);
  } catch (std::bad_alloc &) {
    return finish(QC_UNLOCK_INTERNAL, "There isn't enough memory to unlock this file.");
  } catch (std::exception &) {
    return finish(QC_UNLOCK_CHECK_FAILED, "The unlocked copy couldn't be made or checked, so it was dropped.");
  } catch (...) {
    // PDFium brings its own operator new, whose exception has a type of its own.
    return finish(QC_UNLOCK_INTERNAL, "There may not be enough memory to unlock this file.");
  }
}

}  // extern "C"
