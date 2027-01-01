// Continues files behind their end, signed ones too, and asks other programs what they think of the result.
// usage: append_test WORKDIR [SIGNED.pdf...]
#include <cstring>
#include <deque>
#include <set>

#include "append.h"
#include "quire_core.h"
#include "signing.h"

using namespace signing;
using Object = QPDFObjectHandle;
using std::to_string;

static std::filesystem::path gDir;
static int gChecks = 0, gFailures = 0;

static bool check(bool ok, const std::string &what) {
  gChecks++;
  if (!ok) gFailures++, printf("FAILED %s\n", what.c_str());
  return ok;
}

static std::unique_ptr<QPDF> open(const std::string &file) {
  // qpdf reads from there later on.
  static std::deque<std::string> kept;
  const std::string &bytes = kept.emplace_back(file);
  auto pdf = std::make_unique<QPDF>();
  pdf->setSuppressWarnings(true);
  pdf->processMemoryFile("test", bytes.data(), bytes.size());
  return pdf;
}

// Two pages and something in every place that can hold an object.
static std::string plain(Form form, const std::function<void(QPDF &)> &more = {}) {
  QPDF pdf;
  pdf.emptyPDF();
  auto add = [&](const std::string &s) { return pdf.makeIndirectObject(Object::parse(&pdf, s)); };
  for (int i = 0; i < 2; i++) {
    Object p = add("<< /Type /Page /MediaBox [0 0 200 200] /Resources << >> >>");
    p.replaceKey("/Contents", pdf.newStream(to_string(i) + " 0 1 rg 20 20 50 50 re f"));
    pdf.addPage(p, false);
  }
  pdf.getTrailer().replaceKey("/Info", add("<< /Title (Before) >>"));
  if (more) more(pdf);
  return write(pdf, form);
}

static void others(const std::string &what, const std::string &bytes) {
  spill(gDir / "now.pdf", bytes);
  const std::string file = "'" + (gDir / "now.pdf").string() + "'";
  int code = 0;
  std::string said;
  if (installed("qpdf")) said = run("qpdf --check " + file, &code), check(code == 0, what + ": qpdf says " + said);
  if (installed("mutool")) {
    said = run("mutool draw -q -F pgm -o /dev/null " + file + " 2>&1 | grep -v 'ICC support'", &code);
    check(said.empty(), what + ": mutool says " + said);
  }
  qc_doc *doc = nullptr;
  check(qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), nullptr, &doc) == QC_OK, what + ": opens in PDFium");
  qc_doc_free(doc);
}

// Everything that holds of each continued file.
static std::string continued(const std::string &what, const std::string &before, QPDF &pdf, const std::set<QPDFObjGen> &changed) {
  std::string why;
  auto out = qc::appendChanges(before, pdf, changed, why), again = qc::appendChanges(before, pdf, changed, why);
  if (!check(out && again, what + ": is written, " + why)) return before;
  check(*out == *again, what + ": the same every time");
  check(out->size() > before.size() && out->compare(0, before.size(), before) == 0, what + ": begins with the original");
  auto old = open(before), now = open(*out);
  now->getAllObjects();
  check(!now->anyWarnings(), what + ": no warnings");
  // Nothing is written that nobody asked for or that nothing leads to.
  std::set<QPDFObjGen> reachable;
  std::vector<Object> todo{now->getTrailer()};
  while (!todo.empty()) {
    Object o = todo.back();
    todo.pop_back();
    if (o.isIndirect() && !reachable.insert(o.getObjGen()).second) continue;
    if (o.isStream()) o = o.getDict();
    if (o.isDictionary())
      for (auto &[k, v] : o.getDictAsMap()) todo.push_back(v);
    if (o.isArray())
      for (auto &v : o.getArrayAsVector()) todo.push_back(v);
  }
  auto was = old->getXRefTable(), is = now->getXRefTable();
  for (auto &[id, entry] : is) {
    const bool isNew = entry.getType() == 1 && entry.getOffset() >= (long long)(before.size());
    if (!isNew) {
      check(was.count(id) && !changed.count(id), what + ": " + id.unparse() + " stays where it was");
      continue;
    }
    Object o = now->getObject(id);
    const bool isTable = o.isStream() && o.getDict().getKey("/Type").isNameAndEquals("/XRef");
    check(isTable || changed.count(id) || (!was.count(id) && reachable.count(id)), what + ": " + id.unparse() + " has a reason to be there");
  }
  for (auto &[id, entry] : was)
    if (!is.count(id)) check(changed.count(id) > 0, what + ": " + id.unparse() + " isn't lost");
  others(what, *out);
  return *out;
}

static std::string titleOf(QPDF &pdf) {
  Object info = pdf.getTrailer().getKey("/Info");
  return info.isDictionary() ? info.getKey("/Title").getUTF8Value() : "";
}

static void simple(Form form) {
  const std::string what = form == Form::Table ? "table" : "stream", before = plain(form);
  auto pdf = open(before);
  Object page = pdf->getAllPages()[1];
  page.replaceKey("/Annots", Object::newArray(std::vector<Object>{pdf->makeIndirectObject(Object::parse(
                                 pdf.get(), "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] /Contents (caf\\351 \\( \\000 x) /Odd#20Name 1.50 >>"))}));
  pdf->makeIndirectObject(Object::parse("(nobody needs me)"));
  const std::string after = continued(what, before, *pdf, {page.getObjGen()});
  check(after.find("nobody needs me") == std::string::npos, what + ": no orphans");
  check(after.find(form == Form::Table ? "\nxref\n" : "/Type /XRef", before.size() - 1) != std::string::npos, what + ": its table is of the same kind");
  auto now = open(after);
  Object note = now->getAllPages()[1].getKey("/Annots").getArrayItem(0);
  check(note.getKey("/Contents").getStringValue() == std::string("caf\351 ( \0 x", 10), what + ": the string survives");
  check(note.getKey("/Odd Name").unparse() == "1.50", what + ": names and numbers survive");
  check(titleOf(*now) == "Before", what + ": the trailer survives");
  Object x = pdf->getTrailer().getKey("/ID"), y = now->getTrailer().getKey("/ID");
  check(x.getArrayItem(0).getStringValue() == y.getArrayItem(0).getStringValue() && x.getArrayItem(1).getStringValue() != y.getArrayItem(1).getStringValue() &&
            y.getArrayItem(1).getStringValue().size() == 16, what + ": the second half of the ID changes");

  // Taking an object away, and an end without a line break.
  std::string bare = after;
  while (bare.back() == '\n') bare.pop_back();
  now = open(bare);
  page = now->getAllPages()[1];
  note = page.getKey("/Annots").getArrayItem(0);
  const QPDFObjGen id = note.getObjGen();
  page.getKey("/Annots").eraseItem(0);
  now->replaceObject(id, Object::newNull());
  const std::string without = continued(what + ", object taken away", bare, *now, {page.getObjGen(), id});
  auto last = open(without);
  check(last->getObject(id).isNull() && !last->getXRefTable().count(id), what + ": the object is gone");
  // Its number isn't used again.
  page = last->getAllPages()[0];
  page.replaceKey("/Thing", last->makeIndirectObject(Object::parse("<< /Here true >>")));
  last = open(continued(what + ", again", without, *last, {page.getObjGen()}));
  Object thing = last->getAllPages()[0].getKey("/Thing");
  check(thing.isDictionary() && thing.getObjGen() != id, what + ": a new number");
}

// The raw data of a stream stays as it is, whatever its filter.
static void streams(Form form) {
  const std::string before = plain(form);
  auto pdf = open(before);
  Object page = pdf->getAllPages()[0], contents = page.getKey("/Contents");
  auto rawOf = [](Object o) {
    auto b = o.getRawStreamData();
    return std::string(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
  };
  const std::string raw = rawOf(contents);
  contents.getDict().replaceKey("/Mine", Object::newInteger(7));
  Object hex = pdf->newStream("30203120302072672032302032302035302035302072652066>");
  hex.getDict().replaceKey("/Filter", Object::newName("/ASCIIHexDecode"));
  Object empty = pdf->newStream(std::string());
  page.replaceKey("/Contents", Object::newArray(std::vector<Object>{contents, hex, empty}));
  auto now = open(continued("streams", before, *pdf, {page.getObjGen(), contents.getObjGen()}));
  Object all = now->getAllPages()[0].getKey("/Contents");
  check(rawOf(all.getArrayItem(0)) == raw && all.getArrayItem(0).getDict().getKey("/Mine").getIntValue() == 7, "an old stream with a new dictionary");
  check(rawOf(all.getArrayItem(1)) == rawOf(hex), "a new stream with a filter");
  check(rawOf(all.getArrayItem(2)).empty(), "a new stream without data");
}

// The catalogue, the form, its fields, their widgets and looks, pages and /Info in one go; then once more.
static void form(Form kind, bool directForm) {
  const std::string what = std::string(kind == Form::Table ? "table" : "stream") + (directForm ? ", direct form" : ", indirect form");
  constexpr int kFields = 200;
  std::string bytes = plain(kind, [&](QPDF &pdf) {
    auto pages = pdf.getAllPages();
    std::vector<Object> fields, annots;
    for (int i = 0; i < kFields; i++) {
      Object f = pdf.makeIndirectObject(Object::parse(&pdf, "<< /FT /Tx /T (field" + to_string(i) + ") /V (old) /DA (/Helv 0 Tf 0 g) >>"));
      Object w = pdf.makeIndirectObject(Object::parse(&pdf, "<< /Type /Annot /Subtype /Widget /F 4 /Rect [" + to_string(i % 20 * 10) + " " + to_string(i / 20 * 10) + " " +
                                                                to_string(i % 20 * 10 + 9) + " " + to_string(i / 20 * 10 + 9) + "] >>"));
      w.replaceKey("/Parent", f);
      f.replaceKey("/Kids", Object::newArray(std::vector<Object>{w}));
      fields.push_back(f);
      annots.push_back(w);
    }
    pages[0].replaceKey("/Annots", Object::newArray(annots));
    Object f = Object::newDictionary({{"/Fields", Object::newArray(fields)}, {"/NeedAppearances", Object::newBool(true)}});
    pdf.getRoot().replaceKey("/AcroForm", directForm ? f : pdf.makeIndirectObject(f));
  });
  if (kind == Form::Stream) check(open(bytes)->getXRefTable().at(open(bytes)->getRoot().getObjGen()).getType() == 2, what + ": the catalogue sits in an object stream");
  for (int round = 1; round <= 3; round++) {
    auto pdf = open(bytes);
    const std::string word = "round " + to_string(round);
    std::set<QPDFObjGen> changed{pdf->getRoot().getObjGen()};
    Object form = pdf->getRoot().getKey("/AcroForm"), info = pdf->getTrailer().getKey("/Info");
    form.removeKey("/NeedAppearances");
    form.replaceKey("/DR", Object::parse(pdf.get(), "<< /Font << >> >>"));
    form.getKey("/DR").getKey("/Font").replaceKey("/Helv", pdf->makeIndirectObject(Object::parse("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")));
    if (!directForm) changed.insert(form.getObjGen());
    pdf->getRoot().replaceKey("/Lang", Object::newUnicodeString(word));
    info.replaceKey("/Title", Object::newUnicodeString(word));
    changed.insert(info.getObjGen());
    for (Object p : pdf->getAllPages()) p.replaceKey("/Tabs", Object::newName("/S")), changed.insert(p.getObjGen());
    for (auto &f : form.getKey("/Fields").getArrayAsVector()) {
      Object w = f.getKey("/Kids").getArrayItem(0);
      f.replaceKey("/V", Object::newUnicodeString(word));
      Object look = pdf->newStream("0 1 0 rg 0 0 " + to_string(round) + " 9 re f");
      look.replaceDict(Object::parse("<< /Type /XObject /Subtype /Form /BBox [0 0 9 9] /Resources << >> >>"));
      w.replaceKey("/AP", Object::newDictionary({{"/N", look}}));
      changed.insert(f.getObjGen());
      changed.insert(w.getObjGen());
    }
    bytes = continued(what + ", " + word, bytes, *pdf, changed);
    auto now = open(bytes);
    check(titleOf(*now) == word && now->getRoot().getKey("/Lang").getUTF8Value() == word, what + ": catalogue and title of " + word);
    auto fields = now->getRoot().getKey("/AcroForm").getKey("/Fields").getArrayAsVector();
    int right = 0;
    for (auto &f : fields)
      right += f.getKey("/V").getUTF8Value() == word && f.getKey("/Kids").getArrayItem(0).getKey("/AP").getKey("/N").isStream();
    check(right == kFields && fields.size() == kFields, what + ": all fields of " + word);
    // PDFium draws the newest looks: each round paints a wider strip.
    qc_doc *doc = nullptr;
    std::vector<uint8_t> px(200 * 200 * 4);
    qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), nullptr, &doc);
    check(doc && qc_page_draw(doc, 0, 200, 200, 0, 0, px.data(), 200, 200, 800, nullptr, nullptr) == QC_OK, what + ": is drawn");
    int green = 0;
    for (size_t i = 0; i < px.size(); i += 4) green += px[i] == 0 && px[i + 1] == 255 && px[i + 2] == 0;
    check(green == kFields * round * 9, what + ": PDFium shows the looks of " + word + ", " + to_string(green));
    qc_doc_free(doc);
  }
}

// An object stream that only readers of PDF 1.5 look into, listed beside a table for older ones. That may name the
// object as free, as InDesign does, or not at all, as Word does.
static std::string hybrid(bool isNamed) {
  std::string s = "%PDF-1.5\n";
  std::vector<size_t> at(8);
  auto object = [&](int n, const std::string &body) { at[size_t(n)] = s.size(), s += to_string(n) + " 0 obj\n" + body + "\nendobj\n"; };
  object(1, "<< /Type /Catalog /Pages 2 0 R /Hidden 5 0 R >>");
  object(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
  object(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << >> >>");
  object(4, "<< /Type /ObjStm /N 1 /First 4 /Length 22 >>\nstream\n5 0 << /Was /Inside >>\nendstream");
  const std::string rows{2, 0, 4, 0};
  object(6, "<< /Type /XRef /Size 7 /W [1 2 1] /Index [5 1] /Length 4 >>\nstream\n" + rows + "\nendstream");
  const size_t table = s.size();
  s += std::string("xref\n0 ") + (isNamed ? "7" : "5") + "\n0000000000 65535 f \n";
  for (size_t n = 1; n < 7; n++) {
    char line[32];
    snprintf(line, sizeof line, "%010zu %s \n", at[n], n == 5 ? "65535 f" : "00000 n");
    if (n == 5 && !isNamed) s += "6 1\n";
    else s += line;
  }
  return s + "trailer\n<< /Size 7 /Root 1 0 R /XRefStm " + to_string(at[6]) + " >>\nstartxref\n" + to_string(table) + "\n%%EOF\n";
}

static void hybrids() {
  const std::string before = hybrid(false);
  auto pdf = open(before);
  Object root = pdf->getRoot(), inside = root.getKey("/Hidden");
  if (!check(inside.isDictionary() && !pdf->anyWarnings(), "a hybrid file reads well")) return;
  inside.replaceKey("/Was", Object::newName("/Changed"));
  const std::string after = continued("hybrid", before, *pdf, {inside.getObjGen()});
  check(after.find("/XRefStm", before.size()) == std::string::npos, "hybrid: the old stream isn't named twice");
  check(open(after)->getRoot().getKey("/Hidden").getKey("/Was").isNameAndEquals("/Changed"), "hybrid: the new object counts");

  const std::string named = hybrid(true);
  pdf = open(named);
  std::string why;
  check(!qc::appendChanges(named, *pdf, {pdf->getRoot().getObjGen()}, why) && !why.empty(), "a file with objects that qpdf can't see is refused");
}

static void refusals() {
  const std::string before = plain(Form::Table);
  auto refused = [&](const std::string &what, const std::string &bytes) {
    auto pdf = open(bytes);
    std::string why;
    check(!qc::appendChanges(bytes, *pdf, {pdf->getRoot().getObjGen()}, why) && !why.empty(), what + " is refused");
  };
  refused("junk before the file", "junk\n" + before);
  std::string broken = before;
  broken.replace(broken.rfind("startxref") + 10, 3, "999");
  refused("a wrong startxref", broken);
  auto written = [&](const std::function<void(QPDFWriter &)> &setup) {
    auto pdf = open(before);
    QPDFWriter w(*pdf);
    w.setOutputMemory();
    setup(w);
    w.write();
    auto b = w.getBufferSharedPointer();
    return std::string(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
  };
  refused("an encrypted file", written([](QPDFWriter &w) { w.setR6EncryptionParameters("", "owner", true, true, true, true, true, true, qpdf_r3p_full, true); }));
  const std::string linear = written([](QPDFWriter &w) { w.setLinearization(true); });
  auto pdf = open(linear);
  pdf->getRoot().replaceKey("/Lang", Object::newString("x"));
  continued("linearized", linear, *pdf, {pdf->getRoot().getObjGen()});
}

struct Signed {
  std::string perms, lock, reference;
  Form form = Form::Table;
  bool usage = false, kid = false;
};
static std::string signedFile(const Signed &s) {
  return sign(plain(s.form, [&](QPDF &pdf) {
    Object value = blank(pdf, s.reference);
    if (s.usage) return pdf.getRoot().replaceKey("/Perms", Object::newDictionary({{"/UR3", value}}));
    Object f = pdf.makeIndirectObject(Object::parse("<< /FT /Sig /T (Signature) /Type /Annot /Subtype /Widget /F 132 /Rect [0 0 0 0] " + s.lock + " >>"));
    f.replaceKey("/V", value);
    Object page = pdf.getAllPages()[0];
    page.replaceKey("/Annots", Object::newArray(std::vector<Object>{f}));
    if (s.kid) {
      Object parent = pdf.makeIndirectObject(Object::parse("<< /T (Above) >>"));
      parent.replaceKey("/Kids", Object::newArray(std::vector<Object>{f, parent}));  // and a loop
      f.replaceKey("/Parent", parent);
      f = parent;
    }
    pdf.getRoot().replaceKey("/AcroForm", Object::newDictionary({{"/Fields", Object::newArray(std::vector<Object>{f})}, {"/SigFlags", Object::newInteger(3)}}));
    if (!s.perms.empty()) pdf.getRoot().replaceKey("/Perms", Object::newDictionary({{s.perms, value}}));
  }), gDir);
}

static void signatures() {
  auto read = [](const std::string &bytes) { return qc::readSignatures(*open(bytes), bytes); };
  auto expect = [&](const std::string &what, const std::string &bytes, bool any, bool forms, bool marks, bool rights = false) {
    const auto s = read(bytes);
    check(s.any == any && s.allowsForms == forms && s.allowsMarks == marks && s.rights == rights && s.why.empty() == (forms && marks), what + ": " + s.why);
  };
  expect("unsigned", plain(Form::Table), false, true, true);
  for (Form f : {Form::Table, Form::Stream}) {
    Signed s;
    s.form = f;
    expect("approval", signedFile(s), true, true, true);
    s.kid = true;
    expect("in a kid of a field", signedFile(s), true, true, true);
    s.kid = false;
    s.perms = "/DocMDP";
    for (int p = 1; p <= 3; p++) {
      s.reference = certification("/P " + to_string(p));
      expect("certified " + to_string(p), signedFile(s), true, p >= 2, p == 3);
    }
    s.reference = certification("");
    expect("certified, default", signedFile(s), true, true, false);
    s.reference = certification("/P 3"), s.lock = "/Lock << /Type /SigFieldLock /Action /All /P 2 >>";
    expect("certified 3, lock 2", signedFile(s), true, false, false);
    s.perms = s.reference = "", s.lock = "/Lock << /Type /SigFieldLock /Action /All /P 1 >>";
    expect("lock 1", signedFile(s), true, false, false);
    s.lock = "/Lock << /Type /SigFieldLock /Action /All >>";
    expect("locked fields", signedFile(s), true, false, true);
    Signed u;
    u.form = f, u.usage = true;
    auto rights = [](const std::string &r) { return "/Reference [<< /TransformMethod /UR3 /TransformParams << /V /2.2 " + r + " >> >>]"; };
    u.reference = rights("/Annots [/Create /Delete /Modify /Copy] /Form [/FillIn]");
    expect("usage rights", signedFile(u), true, true, true, true);
    u.reference = rights("/Form [/FillIn /Import]");
    expect("usage rights for forms", signedFile(u), true, true, false, true);
    u.reference = rights("/Annots [/Create /Delete /Modify]");
    expect("usage rights for marks", signedFile(u), true, false, true, true);

    // Written behind it, twice.
    std::string bytes = signedFile({});
    if (f == Form::Stream) bytes = signedFile(s);
    check(isValid(bytes, gDir), "the fixture is really signed");
    for (int round = 0; round < 2; round++) {
      auto pdf = open(bytes);
      Object page = pdf->getAllPages()[0];
      page.getKey("/Annots").appendItem(pdf->makeIndirectObject(Object::parse("<< /Type /Annot /Subtype /Text /Rect [5 5 25 25] /Contents (added) >>")));
      bytes = continued("signed, round " + to_string(round), bytes, *pdf, {page.getObjGen()});
      check(isValid(bytes, gDir), "the signature stays valid");
      check(read(bytes).any, "and still counts");
    }
    if (const size_t at = bytes.find("Before"); at != std::string::npos && installed("openssl") && installed("pdfsig")) {
      std::string spoiled = bytes;
      spoiled[at] = 'X';
      check(!isValid(spoiled, gDir), "pdfsig notices a change");
    }
  }
  // Ranges that can't be right.
  const std::string good = signedFile({});
  const size_t at = good.find("/ByteRange [ 0 ") + 13;
  auto ranges = [&](const std::string &r) {
    std::string s = good, padded = r;
    padded.resize(s.find(']', at) - at, ' ');
    return s.replace(at, padded.size(), padded);
  };
  long long a = 0, b = 0, c = 0;
  sscanf(good.c_str() + at, "%*d %lld %lld %lld", &a, &b, &c);
  auto four = [](long long p, long long q, long long r, long long s) { return to_string(p) + " " + to_string(q) + " " + to_string(r) + " " + to_string(s); };
  expect("the right ranges", ranges(four(0, a, b, c)), true, true, true);
  for (auto &[what, r] : std::initializer_list<std::pair<const char *, std::string>>{
           {"not from the start", four(1, a - 1, b, c)}, {"a wider gap", four(0, a - 1, b, c)}, {"a narrower gap", four(0, a + 1, b, c)}, {"a gap at the end", four(0, a, b + 1, c - 1)},
           {"beyond the end", four(0, a, b, c + 1)}, {"overlapping", four(0, b, a, c)}, {"huge", "0 1 9223372036854775807 9223372036854775807"}, {"negative", "0 -5 10 5"},
           {"three numbers", four(0, a, b, c).substr(0, 8)}, {"words", "/a /b /c /d"}})
    expect(what, ranges(r), false, true, true);
  auto pdf = open(good);
  expect("written anew", write(*pdf, Form::Table), false, true, true);
}

static void real(const std::string &path) {
  const std::string bytes = slurp(path);
  auto pdf = open(bytes);
  const auto s = qc::readSignatures(*pdf, bytes);
  printf("%s: signature %d, forms %d, marks %d. %s\n", std::filesystem::path(path).filename().c_str(), s.any, s.allowsForms, s.allowsMarks, s.why.c_str());
  check(s.any, path + " is signed");
  if (pdf->isEncrypted()) {
    std::string why;
    check(!qc::appendChanges(bytes, *pdf, {pdf->getRoot().getObjGen()}, why), path + " can't be continued: " + why);
    return;
  }
  Object page = pdf->getAllPages()[0], list = page.getKey("/Annots");
  if (!list.isArray()) page.replaceKey("/Annots", list = Object::newArray());
  list.appendItem(pdf->makeIndirectObject(Object::parse("<< /Type /Annot /Subtype /Text /Rect [5 5 25 25] /Contents (added) >>")));
  check(isValid(continued(path, bytes, *pdf, {list.isIndirect() ? list.getObjGen() : page.getObjGen()}), gDir), path + " stays valid");
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  setvbuf(stdout, nullptr, _IOLBF, 0);
  gDir = argv[1];
  std::filesystem::remove_all(gDir);
  std::filesystem::create_directories(gDir);
  for (Form f : {Form::Table, Form::Stream}) {
    simple(f);
    streams(f);
    for (bool direct : {true, false}) form(f, direct);
  }
  hybrids();
  refusals();
  signatures();
  for (int i = 2; i < argc; i++) real(argv[i]);
  printf("%d checks, %d failed\n", gChecks, gFailures);
  return gFailures ? 1 : 0;
}
