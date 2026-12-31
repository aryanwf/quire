// Unlocks synthetic files in every standard encryption revision.
// usage: unlock_test WORKDIR
#include <signal.h>
#include <sys/resource.h>
#include <sys/stat.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFEFStreamObjectHelper.hh>
#include <qpdf/QPDFEmbeddedFileDocumentHelper.hh>
#include <qpdf/QPDFFileSpecObjectHelper.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <qpdf/QPDFWriter.hh>
#include <qpdf/QUtil.hh>
#include <string>

#include "password.h"
#include "unlock.h"

namespace fs = std::filesystem;
using Object = QPDFObjectHandle;

static fs::path gDir;
static int gChecks = 0, gFailures = 0;

static bool check(bool ok, const std::string &what) {
  gChecks++;
  if (!ok) gFailures++, printf("FAILED %s\n", what.c_str());
  return ok;
}

static std::string slurp(const fs::path &p) {
  std::ifstream f(p, std::ios::binary);
  return {std::istreambuf_iterator<char>(f), {}};
}
static fs::path spill(const std::string &name, const std::string &bytes) {
  std::ofstream(gDir / name, std::ios::binary | std::ios::trunc) << bytes;
  return gDir / name;
}

// ---- Documents -------------------------------------------------------------

// The bytes have to outlive the document.
static void openBytes(QPDF &, std::string &&, const char * = nullptr) = delete;
static void openBytes(QPDF &pdf, const std::string &bytes, const char *password = nullptr) {
  pdf.setSuppressWarnings(true);
  pdf.processMemoryFile("test", bytes.data(), bytes.size(), password);
}

static std::string write(QPDF &pdf, const std::function<void(QPDFWriter &)> &setup = {}) {
  QPDFWriter w(pdf);
  w.setOutputMemory();
  if (setup) setup(w);
  w.write();
  auto b = w.getBufferSharedPointer();
  return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
}

// The same document always gives the same bytes, whatever its file looked like.
static std::string canonical(const std::string &bytes) {
  QPDF pdf;
  openBytes(pdf, bytes);
  return write(pdf, [](QPDFWriter &w) {
    w.setQDFMode(true);
    w.setStaticID(true);
    w.setSuppressOriginalObjectIDs(true);
    w.setObjectStreamMode(qpdf_o_disable);
    w.setPreserveEncryption(false);
    w.forcePDFVersion("1.7");
  });
}

// Two pages of text, an image, a form, a comment, a link, an outline, an
// attached file, XMP and Info. With `sign`, a signature field as well.
static std::string document(bool sign = false) {
  QPDF pdf;
  pdf.emptyPDF();
  auto add = [&](const std::string &s) { return pdf.makeIndirectObject(Object::parse(&pdf, s)); };
  auto ref = [](Object o) { return o.unparse(); };
  auto font = add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
  std::string pixels;
  for (int i = 0; i < 64 * 64 * 3; i++) pixels += char(i * 7 % 251);
  auto image = pdf.newStream(pixels);
  image.replaceDict(Object::parse("<< /Type /XObject /Subtype /Image /Width 64 /Height 64 /ColorSpace /DeviceRGB /BitsPerComponent 8 >>"));
  QPDFPageDocumentHelper pages(pdf);
  for (int i = 0; i < 2; i++) {
    auto content = pdf.newStream("BT /F1 24 Tf 72 700 Td (Unlock me, page " + std::to_string(i + 1) +
                                 ") Tj ET\n0.6 0 0 rg 72 640 200 20 re f\nq 128 0 0 128 72 480 cm /Im Do Q\n");
    pages.addPage(QPDFPageObjectHelper(add("<< /Type /Page /MediaBox [0 0 612 792] /Contents " + ref(content) +
                                           " /Resources << /Font << /F1 " + ref(font) + " >> /XObject << /Im " + ref(image) +
                                           " >> >> >>")),
                  false);
  }
  auto page = pages.getAllPages()[0].getObjectHandle();
  auto look = pdf.newStream("BT /F1 12 Tf 2 5 Td (filled in) Tj ET");
  look.replaceDict(Object::parse(&pdf, "<< /Type /XObject /Subtype /Form /BBox [0 0 200 20] /Resources << /Font << /F1 " + ref(font) + " >> >> >>"));
  auto field = add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /V (filled in) /F 4 /Rect [72 400 272 420] /P " + ref(page) +
                   " /AP << /N " + ref(look) + " >> >>");
  auto note = add("<< /Type /Annot /Subtype /Text /Contents (a comment) /Rect [300 700 320 720] >>");
  auto link = add("<< /Type /Annot /Subtype /Link /Border [0 0 1] /Rect [72 690 300 730] /A << /S /URI /URI (https://example.com/a?b=c) >> >>");
  std::string fields = ref(field), annots = ref(field) + " " + ref(note) + " " + ref(link);
  if (sign) {
    auto signature = add("<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 100 200 100] /Contents <" +
                         std::string(200, 'a') + "> /Name (Signer) >>");
    auto widget = add("<< /Type /Annot /Subtype /Widget /FT /Sig /T (sig) /F 132 /Rect [0 0 0 0] /V " + ref(signature) + " >>");
    fields += " " + ref(widget);
    annots += " " + ref(widget);
  }
  page.replaceKey("/Annots", Object::parse(&pdf, "[" + annots + "]"));
  auto root = pdf.getRoot();
  root.replaceKey("/AcroForm", add("<< /SigFlags " + std::string(sign ? "3" : "0") + " /Fields [" + fields + "] /DA (/F1 12 Tf) /DR << /Font << /F1 " + ref(font) + " >> >> >>"));
  auto outline = add("<< /Type /Outlines /Count 1 >>");
  auto entry = add("<< /Title (Chapter one) /Parent " + ref(outline) + " /Dest [" + ref(page) + " /Fit] >>");
  outline.replaceKey("/First", entry);
  outline.replaceKey("/Last", entry);
  root.replaceKey("/Outlines", outline);
  auto xmp = pdf.newStream("<?xpacket begin='' id='W5M0MpCehiHzreSzNTczkc9d'?><x:xmpmeta xmlns:x='adobe:ns:meta/'/><?xpacket end='w'?>");
  xmp.replaceDict(Object::parse("<< /Type /Metadata /Subtype /XML >>"));
  root.replaceKey("/Metadata", xmp);
  pdf.getTrailer().replaceKey("/Info", add("<< /Title (Caf\\351 menu) /Author (A. Writer) >>"));
  std::string blob = "attached data\n";
  for (int i = 0; i < 5000; i++) blob += char(i * i % 256);
  auto file = QPDFFileSpecObjectHelper::createFileSpec(pdf, "data.bin", QPDFEFStreamObjectHelper::createEFStream(pdf, blob));
  QPDFEmbeddedFileDocumentHelper(pdf).replaceEmbeddedFile("data.bin", file);
  return write(pdf, [](QPDFWriter &w) { w.setObjectStreamMode(qpdf_o_generate); });
}

struct Scheme {
  const char *name;
  int revision;
  bool aes, clearMetadata;
  qc_cipher cipher;
  int bits;
};
static const Scheme kSchemes[] = {{"rc4-40-r2", 2, false, false, QC_CIPHER_RC4, 40},
                                  {"rc4-128-r3", 3, false, false, QC_CIPHER_RC4, 128},
                                  {"rc4-128-r4", 4, false, false, QC_CIPHER_RC4, 128},
                                  {"rc4-128-r4-clear-metadata", 4, false, true, QC_CIPHER_RC4, 128},
                                  {"aes-128-r4", 4, true, false, QC_CIPHER_AES, 128},
                                  {"aes-128-r4-clear-metadata", 4, true, true, QC_CIPHER_AES, 128},
                                  {"aes-256-r5", 5, true, false, QC_CIPHER_AES, 256},
                                  {"aes-256-r5-clear-metadata", 5, true, true, QC_CIPHER_AES, 256},
                                  {"aes-256-r6", 6, true, false, QC_CIPHER_AES, 256},
                                  {"aes-256-r6-clear-metadata", 6, true, true, QC_CIPHER_AES, 256}};

static std::string encrypt(const std::string &plain, const Scheme &s, const std::string &user, const std::string &owner) {
  QPDF pdf;
  openBytes(pdf, plain);
  const char *u = user.c_str(), *o = owner.c_str();
  // Printing is allowed; changes and copying are not.
  return write(pdf, [&](QPDFWriter &w) {
    w.setObjectStreamMode(qpdf_o_preserve);
    if (s.revision == 2) w.setR2EncryptionParametersInsecure(u, o, true, false, false, false);
    if (s.revision == 3) w.setR3EncryptionParametersInsecure(u, o, true, false, false, false, false, false, qpdf_r3p_full);
    if (s.revision == 4) w.setR4EncryptionParametersInsecure(u, o, true, false, false, false, false, false, qpdf_r3p_full, !s.clearMetadata, s.aes);
    if (s.revision == 5) w.setR5EncryptionParameters(u, o, true, false, false, false, false, false, qpdf_r3p_full, !s.clearMetadata);
    if (s.revision == 6) w.setR6EncryptionParameters(u, o, true, false, false, false, false, false, qpdf_r3p_full, !s.clearMetadata);
  });
}
static const Scheme &scheme(const std::string &name) {
  return *std::find_if(std::begin(kSchemes), std::end(kSchemes), [&](auto &s) { return name == s.name; });
}

// ---- Calls -----------------------------------------------------------------

static qc_unlock_result unlock(const fs::path &in, const fs::path &out, const std::string &password,
                               qc_unlock_progress progress = nullptr, void *context = nullptr) {
  qc_unlock_result r;
  qc_unlock_file(in.c_str(), out.c_str(), reinterpret_cast<const uint8_t *>(password.data()), password.size(), progress, context, &r);
  return r;
}
static qc_protection protection(const fs::path &p) {
  qc_protection out;
  if (qc_protection_read(p.c_str(), &out) != QC_OK) out.state = qc_protection_state(-1);
  return out;
}
static size_t filesIn(const fs::path &d) { return size_t(std::distance(fs::directory_iterator(d), {})); }

// Expects a failure that writes nothing and leaves the original alone.
static void refuses(const std::string &what, const fs::path &in, const std::string &password, qc_unlock_status want) {
  const std::string before = slurp(in);
  const size_t files = filesIn(gDir);
  auto r = unlock(in, gDir / "never.pdf", password);
  check(r.status == want, what + ": status " + std::to_string(r.status) + ", wanted " + std::to_string(want) + ": " + r.message);
  check(r.message[0] != 0, what + ": has a message");
  if (password.size() > 2) check(!strstr(r.message, password.c_str()), what + ": the message doesn't hold the password");
  check(filesIn(gDir) == files, what + ": left no file");
  check(slurp(in) == before, what + ": left the original alone");
}

static void unlocks(const std::string &what, const fs::path &in, const std::string &password, uint32_t matched,
                    const std::string &plain, uint32_t warnings = 0) {
  const std::string before = slurp(in);
  const size_t files = filesIn(gDir);
  const fs::path out = gDir / "out.pdf";
  auto r = unlock(in, out, password);
  if (check(r.status == QC_UNLOCK_OK, what + ": " + r.message)) {
    check(r.matched == matched, what + ": matched " + std::to_string(r.matched) + ", wanted " + std::to_string(matched));
    check(r.warnings == warnings, what + ": warnings " + std::to_string(r.warnings));
    check(r.pages_checked == 2 && r.attachments_checked == 1, what + ": pages and attachments checked");
    check(protection(out).state == QC_PROTECTION_NONE, what + ": the copy isn't encrypted");
    check(canonical(slurp(out)) == canonical(plain), what + ": the copy equals the file before encryption");
    fs::remove(out);
  }
  check(filesIn(gDir) == files, what + ": left no other file");
  check(slurp(in) == before, what + ": left the original alone");
}

// ---- Tests -----------------------------------------------------------------

static void everyScheme() {
  const std::string plain = document(), user = "open sesame", owner = "0wner-Secret";
  for (auto &s : kSchemes) {
    const std::string n = s.name;
    auto describes = [&](const fs::path &f, qc_protection_state state) {
      auto p = protection(f);
      check(p.state == state, n + ": state " + std::to_string(p.state));
      check(p.cipher == s.cipher && p.key_bits == s.bits && p.revision == s.revision, n + ": encryption type");
      check(p.metadata_encrypted == !s.clearMetadata, n + ": metadata flag");
      check((p.forbids & QC_FORBIDS_CHANGES) && (p.forbids & QC_FORBIDS_COPYING) && !(p.forbids & QC_FORBIDS_PRINTING), n + ": restrictions");
      check(p.page_count == (state == QC_PROTECTION_PASSWORD ? -1 : 2), n + ": page count");
      check(!p.needed_repair && !p.owner_password_empty, n + ": flags");
    };
    auto both = spill("both.pdf", encrypt(plain, s, user, owner));
    describes(both, QC_PROTECTION_PASSWORD);
    unlocks(n + " both, open password", both, user, QC_MATCHED_OPEN, plain);
    unlocks(n + " both, owner password", both, owner, QC_MATCHED_OWNER, plain);
    refuses(n + " both, wrong", both, "Open sesame", QC_UNLOCK_WRONG_PASSWORD);
    refuses(n + " both, empty", both, "", QC_UNLOCK_WRONG_PASSWORD);
    refuses(n + " both, longer", both, user + "x", QC_UNLOCK_WRONG_PASSWORD);

    auto openOnly = spill("open.pdf", encrypt(plain, s, user, user));
    describes(openOnly, QC_PROTECTION_PASSWORD);
    unlocks(n + " open only", openOnly, user, QC_MATCHED_OPEN | QC_MATCHED_OWNER, plain);
    refuses(n + " open only, wrong", openOnly, "nope", QC_UNLOCK_WRONG_PASSWORD);

    auto ownerOnly = spill("owner.pdf", encrypt(plain, s, "", owner));
    describes(ownerOnly, QC_PROTECTION_RESTRICTED);
    unlocks(n + " owner only", ownerOnly, owner, QC_MATCHED_OWNER, plain);
    refuses(n + " owner only, no password", ownerOnly, "", QC_UNLOCK_NEEDS_OWNER);
    refuses(n + " owner only, wrong", ownerOnly, "nope", QC_UNLOCK_WRONG_PASSWORD);

    auto none = spill("empty-owner.pdf", encrypt(plain, s, "", ""));
    check(protection(none).owner_password_empty, n + ": reports an empty owner password");
    unlocks(n + " empty owner password", none, "", QC_MATCHED_OPEN | QC_MATCHED_OWNER, plain);
    refuses(n + " empty owner password, wrong", none, "nope", QC_UNLOCK_WRONG_PASSWORD);
  }
}

static void unusualPasswords() {
  const std::string plain = document();
  const std::string umlaut = "p\u00E4ssw\u00F6rd", latin1 = "p\xE4ssw\xF6rd", decomposed = "pa\u0308sswo\u0308rd";
  const std::string euro = "\u20AC100", cyrillic = "\u043F\u0430\u0440\u043E\u043B\u044C", emoji = "key\U0001F511";
  struct {
    const char *scheme;
    std::string stored, typed;
    const char *what;
  } const good[] = {
      {"rc4-40-r2", latin1, umlaut, "Latin-1"},
      {"aes-128-r4", latin1, umlaut, "Latin-1"},
      {"aes-128-r4", latin1, decomposed, "Latin-1, typed as separate accents"},
      {"aes-128-r4", umlaut, umlaut, "UTF-8 in an old revision"},
      {"rc4-128-r3", "\xA0" "100", euro, "euro sign in PDFDocEncoding"},
      {"rc4-128-r3", "\x80" "100", euro, "euro sign in Windows-1252"},
      {"rc4-128-r3", "p\x8Assw\x9Ard", umlaut, "Mac Roman"},
      {"aes-128-r4", cyrillic, cyrillic, "Cyrillic as UTF-8"},
      {"aes-256-r5", umlaut, umlaut, "UTF-8"},
      {"aes-256-r6", umlaut, umlaut, "UTF-8"},
      {"aes-256-r6", umlaut, decomposed, "UTF-8, typed as separate accents"},
      {"aes-256-r6", decomposed, decomposed, "separate accents"},
      {"aes-256-r6", latin1, umlaut, "Latin-1 in a new revision"},
      {"aes-256-r6", cyrillic, cyrillic, "Cyrillic"},
      {"aes-256-r6", emoji, emoji, "emoji"},
      {"aes-256-r6", "a b", "a\u00A0b", "no-break space"},
      {"aes-256-r6", "abc", "\uFF41\uFF42\uFF43", "full-width letters"},
      {"aes-256-r6", "IX", "I\u00ADX", "soft hyphen"},
      {"rc4-128-r3", std::string(32, 'k'), std::string(32, 'k') + "ignored", "32 bytes count"},
      {"aes-256-r6", std::string(127, 'k'), std::string(127, 'k') + "ignored", "127 bytes count"},
      {"aes-256-r6", " spaces ", " spaces ", "outer spaces"},
      {"aes-256-r6", "\xE4\xF6", "\xE4\xF6", "bytes that aren't UTF-8"},
  };
  for (auto &t : good) {
    auto f = spill("odd.pdf", encrypt(plain, scheme(t.scheme), t.stored, "another"));
    unlocks(std::string(t.scheme) + " " + t.what, f, t.typed, QC_MATCHED_OPEN, plain);
    f = spill("odd.pdf", encrypt(plain, scheme(t.scheme), "", t.stored));
    unlocks(std::string(t.scheme) + " " + t.what + ", owner", f, t.typed, QC_MATCHED_OWNER, plain);
  }
  auto f = spill("odd.pdf", encrypt(plain, scheme("aes-256-r6"), umlaut, "another"));
  refuses("without accents", f, "passwoerd", QC_UNLOCK_WRONG_PASSWORD);
  refuses("other case", f, "P\u00C4ssw\u00F6rd", QC_UNLOCK_WRONG_PASSWORD);
  refuses("126 of 127 bytes", spill("odd.pdf", encrypt(plain, scheme("aes-256-r6"), std::string(127, 'k'), "o")),
          std::string(126, 'k'), QC_UNLOCK_WRONG_PASSWORD);
  refuses("a NUL after the password", spill("odd.pdf", encrypt(plain, scheme("aes-256-r6"), "abc", "o")),
          std::string("abc\0x", 5), QC_UNLOCK_WRONG_PASSWORD);
}

static void normalForms() {
  auto forms = [](const std::string &s, int revision) {
    qc::Password p(s.size());
    p.add(s);
    std::vector<std::string> out;
    for (auto &f : qc::passwordForms(p, revision)) out.push_back(f->text());
    return out;
  };
  auto has = [&](const std::string &typed, const std::string &want) {
    auto f = forms(typed, 6);
    return std::find(f.begin(), f.end(), want) != f.end();
  };
  check(has("e\u0301", "\u00E9"), "one accent joins");
  check(has("a\u0323\u0302", "\u1EAD"), "two accents join");
  check(has("a\u0302\u0323", "\u1EAD"), "two accents in the other order join");
  check(has("\u1112\u1161\u11AB", "\uD55C"), "Hangul joins");
  check(has("\u212B", "\u00C5"), "the angstrom sign becomes a letter");
  check(has("\u00BD", "1\u20442"), "a fraction comes apart");
  check(forms("plain", 6).size() == 1 && forms("plain", 3).size() == 1, "ASCII has one form");
  check(forms("", 6).size() == 1, "empty has one form");
}

static void signedFile() {
  const std::string plain = document(true);
  auto f = spill("signed.pdf", encrypt(plain, scheme("aes-256-r6"), "", "o"));
  check(protection(f).is_signed == 1, "a readable file reports its signature");
  unlocks("signed", f, "o", QC_MATCHED_OWNER, plain, QC_UNLOCK_WARN_SIGNED);
  f = spill("signed.pdf", encrypt(plain, scheme("aes-128-r4"), "u", "o"));
  check(protection(f).is_signed == -1, "a locked file doesn't claim to know");
  unlocks("signed", f, "u", QC_MATCHED_OPEN, plain, QC_UNLOCK_WARN_SIGNED);
}

static std::string withEncrypt(const std::string &bytes, const std::string &from, const std::string &to) {
  std::string s = bytes;
  size_t at = s.find(from, s.find("/Filter /Standard") == std::string::npos ? 0 : s.rfind("<<", s.find("/Filter /Standard")));
  if (at == std::string::npos || from.size() != to.size()) throw std::runtime_error("can't change " + from);
  return s.replace(at, from.size(), to);
}

static void unsupportedFiles() {
  auto expect = [](const std::string &what, const fs::path &f, const std::string &handler) {
    auto p = protection(f);
    check(p.state == QC_PROTECTION_UNSUPPORTED, what + ": state " + std::to_string(p.state) + " " + p.message);
    check(p.handler == handler, what + ": handler " + p.handler);
    refuses(what, f, "u", QC_UNLOCK_UNSUPPORTED);
  };
  const std::string plain = document();
  auto custom = [&](const std::string &dict) {
    QPDF pdf;
    openBytes(pdf, plain);
    pdf.getRoot().replaceKey("/Marker", pdf.makeIndirectObject(Object::parse(dict)));
    std::string s = write(pdf, [](QPDFWriter &w) { w.setObjectStreamMode(qpdf_o_disable); });
    // Points the trailer at the marker as if it were the encryption dictionary.
    size_t m = s.find("/Marker ") + 8;
    std::string ref = s.substr(m, s.find('R', m) + 1 - m);
    return s.insert(s.rfind("trailer <<") + 10, " /Encrypt " + ref);
  };
  expect("certificate", spill("c.pdf", custom("<< /Filter /Adobe.PubSec /SubFilter /adbe.pkcs7.s4 /V 2 /Length 128 /P -44 /Recipients [<30>] >>")), "Adobe.PubSec");
  expect("rights management", spill("d.pdf", custom("<< /Filter /FOPN_fLock /V 1 /INFO (x) >>")), "FOPN_fLock");
  expect("strange name", spill("n.pdf", custom("<< /Filter /A#22#0a#5cb /V 1 >>")), "A___b");
  auto r6 = encrypt(plain, scheme("aes-256-r6"), "u", "o");
  expect("future revision", spill("r.pdf", withEncrypt(r6, "/R 6", "/R 7")), "Standard");
  expect("future cipher", spill("v.pdf", withEncrypt(r6, "/CFM /AESV3", "/CFM /AESV4")), "Standard");

  QPDF pdf;
  openBytes(pdf, plain);
  pdf.getRoot().replaceKey("/AF", Object::parse("[<< /Type /Filespec /F (real.pdf) /AFRelationship /EncryptedPayload /EP << /Type /EncryptedPayload /Subtype /MicrosoftIRMServices >> >>]"));
  auto wrapper = spill("w.pdf", write(pdf));
  check(protection(wrapper).state == QC_PROTECTION_UNSUPPORTED, "an encrypted payload in a cover file");
  refuses("cover file", wrapper, "u", QC_UNLOCK_UNSUPPORTED);
}

static void perStreamFilters() {
  // A stream that opts out of encryption, with and without the optional entries.
  for (std::string parms : {"[<</Type/CryptFilterDecodeParms/Name/Identity>>]", "[<</Name/Identity>>]", "[null]", "null"}) {
    const std::string clear = "left in the clear, on purpose", room = "/Room /" + std::string(80, 'x');
    const std::string base = document();
    QPDF pdf;
    openBytes(pdf, base);
    auto xmp = pdf.getRoot().getKey("/Metadata");
    xmp.replaceStreamData(clear, Object::newNull(), Object::newNull());
    xmp.getDict().replaceKey("/Room", Object::newName("/" + std::string(80, 'x')));
    std::string s = encrypt(write(pdf), scheme("aes-256-r6-clear-metadata"), "u", "o");
    auto put = [&](const std::string &from, std::string to) {
      to.resize(from.size(), ' ');
      s = withEncrypt(s, from, to);
    };
    // The metadata is in the clear. Now only its own filter says so.
    std::string filter = "/Filter [/Crypt] /DecodeParms " + parms;
    filter.resize(room.size(), ' ');
    s.replace(s.find(room), room.size(), filter);
    put("/EncryptMetadata false", "/EncryptMetadata true");
    auto f = spill("crypt.pdf", s);
    const fs::path to = gDir / "crypt-out.pdf";
    auto r = unlock(f, to, "u");
    if (check(r.status == QC_UNLOCK_OK, "crypt filter " + parms + ": " + r.message)) {
      const std::string copy = slurp(to);
      QPDF out;
      openBytes(out, copy);
      auto b = out.getRoot().getKey("/Metadata").getStreamData();
      check(std::string(reinterpret_cast<char *>(b->getBuffer()), b->getSize()) == clear, "clear stream kept, " + parms);
      fs::remove(to);
    }
  }
}

// Data after the end of a file makes qpdf open it with any password.
static void trailingData() {
  const std::string plain = document();
  for (auto &s : kSchemes)
    for (size_t extra : {size_t(900), size_t(5000)}) {
      const std::string what = std::string(s.name) + " with " + std::to_string(extra) + " bytes after its end", tail(extra, '\0');
      auto f = spill("tail.pdf", encrypt(plain, s, "u", "o") + tail);
      check(protection(f).state == QC_PROTECTION_PASSWORD, what + ": state");
      unlocks(what, f, "u", QC_MATCHED_OPEN, plain);
      refuses(what, f, "nope", QC_UNLOCK_WRONG_PASSWORD);
      f = spill("tail.pdf", encrypt(plain, s, "", "o") + tail);
      check(protection(f).state == QC_PROTECTION_RESTRICTED, what + ": restricted state");
      unlocks(what, f, "o", QC_MATCHED_OWNER, plain);
      refuses(what, f, "", QC_UNLOCK_NEEDS_OWNER);
      refuses(what, f, "nope", QC_UNLOCK_WRONG_PASSWORD);
    }
  // A tail that may hold objects is kept, and qpdf repairs the file.
  for (auto &s : kSchemes) {
    QPDF pdf;
    openBytes(pdf, plain);
    const std::string classic = write(pdf, [](QPDFWriter &w) { w.setObjectStreamMode(qpdf_o_disable); });
    const std::string what = std::string(s.name) + " with a tail that may hold objects";
    auto f = spill("tail.pdf", encrypt(classic, s, "u", "o") + "\n% obj" + std::string(5000, ' '));
    check(protection(f).state == QC_PROTECTION_PASSWORD, what + ": state");
    unlocks(what, f, "u", QC_MATCHED_OPEN, plain, QC_UNLOCK_WARN_DAMAGED);
    refuses(what, f, "nope", QC_UNLOCK_WRONG_PASSWORD);
  }
  auto f = spill("tail.pdf", withEncrypt(encrypt(plain, scheme("aes-256-r6"), "u", "o"), "/R 6", "/R 7") + std::string(5000, '\0'));
  check(protection(f).state == QC_PROTECTION_UNSUPPORTED, "a future revision with data after its end");
  f = spill("tail.pdf", encrypt(plain, scheme("aes-256-r6"), "u", ""));
  check(protection(f).state == QC_PROTECTION_PASSWORD, "an open password with an empty owner password");
  unlocks("an open password with an empty owner password", f, "u", QC_MATCHED_OPEN, plain);
}

// Signature contents aren't encrypted, whatever the dictionary's type.
static void timestamps() {
  const std::string token = "0123456789abcdef0123456789ABCDEF0123456789abcdef";
  for (auto &s : kSchemes)
    for (const char *type : {"/Type /DocTimeStamp", "                   "}) {
      QPDF pdf;
      const std::string base = document();
      openBytes(pdf, base);
      auto stamp = pdf.makeIndirectObject(Object::parse("<< /Type /Sig /Filter /Adobe.PPKLite /ByteRange [1000000 2000000 3000000 4000000] /Zpad /xxxxxxxxxxxx /Contents <" + token + "> >>"));
      auto field = pdf.makeIndirectObject(Object::parse(&pdf, "<< /FT /Sig /T (stamp) /V " + stamp.unparse() + " >>"));
      pdf.getRoot().getKey("/AcroForm").getKey("/Fields").appendItem(field);
      std::string f = encrypt(write(pdf, [](QPDFWriter &w) { w.setObjectStreamMode(qpdf_o_disable); }), s, "u", "o");
      size_t range = f.find("[ 1000000 2000000 3000000 4000000 ]"), hex = f.rfind("/Contents <", range);
      if (hex == std::string::npos || range - hex > 500) hex = f.find("/Contents <", range);
      size_t from = hex + 10, to = f.find('>', from) + 1;
      char now[64];
      snprintf(now, sizeof now, "[ 0 %07zu %07zu %07zu ]", from, to, f.size() - to);
      std::string filled = now;
      filled.resize(35, ' ');
      f.replace(range, 35, filled);
      size_t sig = f.rfind("/Type /Sig", range + 200);
      f.replace(sig, 10, std::string(type)[1] == 'T' ? "/Type /DTS" : "          ");
      auto r = unlock(spill("stamp.pdf", f), gDir / "stamp-out.pdf", "u");
      const std::string what = std::string("timestamp in ") + s.name;
      if (!check(r.status == QC_UNLOCK_OK && (r.warnings & QC_UNLOCK_WARN_SIGNED), what + ": " + r.message)) continue;
      const std::string copy = slurp(gDir / "stamp-out.pdf");
      QPDF out;
      openBytes(out, copy);
      auto fields = out.getRoot().getKey("/AcroForm").getKey("/Fields");
      auto kept = fields.getArrayItem(fields.getArrayNItems() - 1).getKey("/V").getKey("/Contents").getStringValue();
      check(QUtil::hex_encode(kept) == "0123456789abcdef0123456789abcdef0123456789abcdef", what + ": contents kept");
      fs::remove(gDir / "stamp-out.pdf");
    }
}

// An attached file that names its own encryption, as when only attachments are
// protected. PDFium can't read those, so the engine needs other evidence.
static void ownFilterAttachment() {
  for (bool intact : {true, false}) {
    const std::string base = document();
    QPDF pdf;
    openBytes(pdf, base);
    auto file = QPDFEmbeddedFileDocumentHelper(pdf).getEmbeddedFile("data.bin")->getEmbeddedFileStream();
    const std::string room = "/Room /" + std::string(80, 'x');
    auto b = file.getStreamData();
    std::string data(reinterpret_cast<char *>(b->getBuffer()), b->getSize());
    file.replaceStreamData(data, Object::newNull(), Object::newNull());
    file.getDict().replaceKey("/Room", Object::newName("/" + std::string(80, 'x')));
    if (!intact) file.getDict().replaceKey("/Params", Object::parse("<< /Size 17 >>"));
    std::string s = write(pdf, [](QPDFWriter &w) {
      w.setCompressStreams(false);
      w.setObjectStreamMode(qpdf_o_disable);
      w.setR6EncryptionParameters("u", "o", true, true, true, true, true, true, qpdf_r3p_full, true);
    });
    std::string filter = "/Filter [/Crypt] /DecodeParms [<</Name/StdCF>>]";
    filter.resize(room.size(), ' ');
    s.replace(s.find(room), room.size(), filter);
    auto f = spill("own.pdf", s);
    if (!intact) {
      refuses("attached file of the wrong size", f, "u", QC_UNLOCK_CHECK_FAILED);
      continue;
    }
    auto r = unlock(f, gDir / "own-out.pdf", "u");
    if (check(r.status == QC_UNLOCK_OK, std::string("attached file with its own filter: ") + r.message)) {
      check(r.warnings == QC_UNLOCK_WARN_ATTACHMENTS && r.attachments_checked == 0, "says that only one reader checked it");
      const std::string copy = slurp(gDir / "own-out.pdf");
      QPDF out;
      openBytes(out, copy);
      auto c = QPDFEmbeddedFileDocumentHelper(out).getEmbeddedFile("data.bin")->getEmbeddedFileStream().getStreamData();
      check(std::string(reinterpret_cast<char *>(c->getBuffer()), c->getSize()) == data, "the attached file is the same");
      fs::remove(gDir / "own-out.pdf");
    }
  }
}

// The catalogue and the header can disagree about the version.
static void versions() {
  struct {
    const char *header, *base, *wantHeader;
    bool kept;
  } const cases[] = {{"1.3", "/1.7", "%PDF-1.7", true}, {"1.7", "/1.7", "%PDF-1.7", true}, {"2.0", "/1.7", "%PDF-2.0", false}};
  for (auto &c : cases) {
    const std::string base = document();
    QPDF pdf;
    openBytes(pdf, base);
    pdf.getRoot().replaceKey("/Extensions", Object::parse(std::string("<< /ADBE << /BaseVersion ") + c.base + " /ExtensionLevel 3 >> >>"));
    std::string s = write(pdf, [](QPDFWriter &w) {
      w.setObjectStreamMode(qpdf_o_disable);
      w.setR3EncryptionParametersInsecure("u", "o", true, true, true, true, true, true, qpdf_r3p_full);
      w.forcePDFVersion("1.7", 3);
    });
    s.replace(5, 3, c.header);
    auto r = unlock(spill("version.pdf", s), gDir / "version-out.pdf", "u");
    const std::string what = std::string("header ") + c.header;
    if (check(r.status == QC_UNLOCK_OK, what + ": " + r.message)) {
      const std::string out = slurp(gDir / "version-out.pdf");
      check(out.compare(0, 8, c.wantHeader) == 0, what + ": header of the copy");
      QPDF copy;
      openBytes(copy, out);
      check(copy.getRoot().hasKey("/Extensions") == c.kept, what + ": extension entry");
      fs::remove(gDir / "version-out.pdf");
    }
  }
}

static void damagedFiles() {
  const std::string plain = document();
  for (const char *name : {"rc4-128-r3", "aes-128-r4", "aes-256-r6"}) {
    const std::string whole = encrypt(plain, scheme(name), "u", "o");
    int opened = 0;
    for (int part = 0; part < 20; part++) {
      auto f = spill("cut.pdf", whole.substr(0, whole.size() * size_t(part) / 20));
      auto p = protection(f);
      const std::string what = std::string(name) + " cut to " + std::to_string(part * 5) + "%";
      check(p.state == QC_PROTECTION_DAMAGED || (p.state == QC_PROTECTION_PASSWORD && p.needed_repair), what + ": state " + std::to_string(p.state));
      auto r = unlock(f, gDir / "cut-out.pdf", "u");
      if (r.status == QC_UNLOCK_OK) {
        opened++;
        check(r.warnings & QC_UNLOCK_WARN_DAMAGED, what + ": unlocked without a warning");
        fs::remove(gDir / "cut-out.pdf");
      } else {
        check(!fs::exists(gDir / "cut-out.pdf"), what + ": left a file");
      }
    }
    printf("  %s: %d of 20 truncated files could still be unlocked, with a warning\n", name, opened);

    // One changed byte in the encrypted content of page 1.
    int silent = 0, ok = 0, tried = 0;
    for (size_t at = 40; at + 40 < whole.size(); at += whole.size() / 60) {
      std::string s = whole;
      s[at] = char(s[at] ^ 0x55);
      auto f = spill("bad.pdf", s);
      auto r = unlock(f, gDir / "bad-out.pdf", "u");
      tried++;
      if (r.status == QC_UNLOCK_OK) {
        ok++;
        if (!(r.warnings & QC_UNLOCK_WARN_DAMAGED) && canonical(slurp(gDir / "bad-out.pdf")) != canonical(plain)) silent++;
        fs::remove(gDir / "bad-out.pdf");
      }
      check(!fs::exists(gDir / "bad-out.pdf"), std::string(name) + ": a damaged file left a copy");
    }
    printf("  %s: %d files with one changed byte: %d unlocked, %d of them with damage that can't be detected\n", name, tried, ok, silent);
  }
  auto state = [](const fs::path &f) { return protection(f).state; };
  {
    QPDF pdf;
    openBytes(pdf, plain);
    const std::string classic = write(pdf, [](QPDFWriter &w) { w.setObjectStreamMode(qpdf_o_disable), w.setCompressStreams(false); });
    std::string locked = encrypt(classic, scheme("rc4-128-r3"), "u", "o");
    check(state(spill("x0.pdf", locked.substr(0, locked.rfind("trailer")))) == QC_PROTECTION_DAMAGED, "a locked file without its trailer");
    size_t at = locked.rfind("/Encrypt ") + 9;
    locked[at] = '9', locked[at + 1] = '9';
    check(state(spill("x0.pdf", locked)) == QC_PROTECTION_DAMAGED, "a trailer that points to no encryption dictionary");
  }
  check(state(spill("x1.pdf", "")) == QC_PROTECTION_DAMAGED, "an empty file");
  check(state(spill("x2.pdf", "hello, not a PDF")) == QC_PROTECTION_DAMAGED, "a text file");
  refuses("a text file", gDir / "x2.pdf", "u", QC_UNLOCK_DAMAGED);
  check(state(spill("x3.pdf", plain)) == QC_PROTECTION_NONE, "a plain file");
  refuses("a plain file", gDir / "x3.pdf", "u", QC_UNLOCK_NOT_ENCRYPTED);
  auto r = unlock(gDir / "missing.pdf", gDir / "y.pdf", "u");
  check(r.status == QC_UNLOCK_CANT_READ, "a missing file");
  check(unlock(gDir, gDir / "y.pdf", "u").status == QC_UNLOCK_CANT_READ, "a directory");
}

static void outputs() {
  auto in = spill("in.pdf", encrypt(document(), scheme("aes-256-r6"), "u", "o"));
  const std::string before = slurp(in);
  auto taken = spill("taken.pdf", "precious");
  check(unlock(in, taken, "u").status == QC_UNLOCK_OUTPUT_EXISTS && slurp(taken) == "precious", "an existing file is kept");
  check(unlock(in, in, "u").status == QC_UNLOCK_OUTPUT_EXISTS && slurp(in) == before, "the original can't be the output");
  fs::create_symlink(gDir / "nowhere", gDir / "dangling.pdf");
  check(unlock(in, gDir / "dangling.pdf", "u").status == QC_UNLOCK_OUTPUT_EXISTS && !fs::exists(gDir / "nowhere"), "a link isn't followed");
  check(unlock(in, gDir / "no/such/place.pdf", "u").status == QC_UNLOCK_CANT_WRITE, "a missing folder");

  const size_t files = filesIn(gDir);
  auto stop = [](void *seen, int done, int) { return *static_cast<int *>(seen) = done, 1; };
  int seen = 0;
  check(unlock(in, gDir / "stopped.pdf", "u", stop, &seen).status == QC_UNLOCK_CANCELLED && seen == 1, "cancelling");
  // A file size limit stands in for a disk that fills up half way.
  signal(SIGXFSZ, SIG_IGN);
  rlimit old, small;
  getrlimit(RLIMIT_FSIZE, &old);
  small = old;
  small.rlim_cur = 3000;
  setrlimit(RLIMIT_FSIZE, &small);
  auto r = unlock(in, gDir / "stopped.pdf", "u");
  setrlimit(RLIMIT_FSIZE, &old);
  check(r.status == QC_UNLOCK_CANT_WRITE, std::string("a write that fails half way: ") + r.message);
  check(filesIn(gDir) == files, "failures leave nothing behind");

  check(unlock(in, gDir / "ok.pdf", "u").status == QC_UNLOCK_OK, "the same call then succeeds");
  struct stat st;
  check(stat((gDir / "ok.pdf").c_str(), &st) == 0 && (st.st_mode & 077) == 0, "only the user can read the copy");
  qc_unlock_result res;
  check(qc_unlock_file(nullptr, "x", nullptr, 0, nullptr, nullptr, &res) == QC_UNLOCK_ARGUMENT, "no path");
  check(qc_unlock_file(in.c_str(), "x", nullptr, 3, nullptr, nullptr, &res) == QC_UNLOCK_ARGUMENT, "no password pointer");
}

// The comparison has to notice every kind of difference.
static void checkerNotices() {
  const std::string locked = encrypt(document(), scheme("aes-256-r6"), "u", "o");
  unlock(spill("locked.pdf", locked), gDir / "copy.pdf", "u");
  const std::string plain = slurp(gDir / "copy.pdf");
  qc::Password password(1);
  password.add('u');
  auto verdict = [&](const std::string &copy) {
    qc_unlock_result r{};
    try {
      qc::checkUnlocked(std::make_shared<const std::string>(locked), password, std::make_shared<const std::string>(copy), nullptr, nullptr, r);
      return std::string();
    } catch (qc::UnlockFailure &f) {
      return f.message;
    }
  };
  auto changed = [&](const std::function<void(QPDF &)> &change) {
    QPDF pdf;
    openBytes(pdf, plain);
    pdf.getRoot().getKey("/Metadata").setFilterOnWrite(false);
    change(pdf);
    return write(pdf, [](QPDFWriter &w) {
      w.setDecodeLevel(qpdf_dl_none);
      w.setCompressStreams(false);
    });
  };
  auto page = [](QPDF &pdf) { return QPDFPageDocumentHelper(pdf).getAllPages()[0].getObjectHandle(); };
  check(verdict(changed([](QPDF &) {})).empty(), "an equal copy passes: " + verdict(changed([](QPDF &) {})));
  const std::pair<const char *, std::function<void(QPDF &)>> changes[] = {
      {"text", [&](QPDF &p) { page(p).getKey("/Contents").replaceStreamData("BT ET", Object::newNull(), Object::newNull()); }},
      {"image", [&](QPDF &p) { page(p).getKey("/Resources").getKey("/XObject").getKey("/Im").replaceStreamData(std::string(64 * 64 * 3, 'x'), Object::newNull(), Object::newNull()); }},
      {"comment", [&](QPDF &p) { page(p).getKey("/Annots").getArrayItem(1).replaceKey("/Contents", Object::newString("b comment")); }},
      {"link", [&](QPDF &p) { page(p).getKey("/Annots").getArrayItem(2).removeKey("/A"); }},
      {"form value", [&](QPDF &p) { page(p).getKey("/Annots").getArrayItem(0).replaceKey("/V", Object::newString("other")); }},
      {"outline", [&](QPDF &p) { p.getRoot().removeKey("/Outlines"); }},
      {"metadata", [&](QPDF &p) { p.getRoot().getKey("/Metadata").replaceStreamData("<x/>", Object::newNull(), Object::newNull()); }},
      {"info", [&](QPDF &p) { p.getTrailer().getKey("/Info").removeKey("/Title"); }},
      {"attachment", [&](QPDF &p) { QPDFEmbeddedFileDocumentHelper(p).removeEmbeddedFile("data.bin"); }},
      {"page", [&](QPDF &p) { QPDFPageDocumentHelper(p).removePage(QPDFPageDocumentHelper(p).getAllPages()[1]); }},
      {"page size", [&](QPDF &p) { page(p).replaceKey("/MediaBox", Object::parse("[0 0 600 792]")); }},
      {"extra entry", [&](QPDF &p) { p.getRoot().replaceKey("/OpenAction", Object::parse("[0 /Fit]")); }},
  };
  for (auto &[what, change] : changes) check(!verdict(changed(change)).empty(), std::string("a changed copy is noticed: ") + what);
  check(!verdict(locked).empty(), "a copy that is still locked is noticed");
  check(!verdict(encrypt(plain, scheme("aes-256-r6"), "", "o")).empty(), "a copy that is still encrypted is noticed");
  check(!verdict(plain.substr(0, plain.size() / 2)).empty(), "a truncated copy is noticed");
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;
  gDir = argv[1];
  fs::remove_all(gDir);
  fs::create_directories(gDir);
  const std::pair<const char *, void (*)()> groups[] = {
      {"every scheme", everyScheme},       {"unusual passwords", unusualPasswords}, {"normal forms", normalForms},
      {"signed file", signedFile},         {"unsupported files", unsupportedFiles}, {"per-stream filters", perStreamFilters},
      {"data after the end", trailingData}, {"timestamps", timestamps},
      {"attached files", ownFilterAttachment}, {"versions", versions},              {"damaged files", damagedFiles},     {"outputs", outputs},                    {"the check itself", checkerNotices}};
  for (auto &[name, run] : groups) {
    int checks = gChecks, failures = gFailures;
    try {
      run();
    } catch (std::exception &e) {
      check(false, std::string(name) + " stopped: " + e.what());
    }
    printf("%s: %d checks, %d failed\n", name, gChecks - checks, gFailures - failures);
  }
  printf("%d checks, %d failed\n", gChecks, gFailures);
  return gFailures ? 1 : 0;
}
