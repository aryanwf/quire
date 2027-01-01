// Marks made-up documents, looks at the result in every way, and tries to break it.
// usage: marks_test WORKDIR [--only GROUP] [--fuzz COUNT [--seed FIRST] [--corpus FOLDER]]
#include <signal.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <deque>
#include <map>
#include <random>
#include <set>

#include <jpeglib.h>

#include "append.h"
#include "quire_marks.h"
#include "signing.h"
#include "smooth.h"

using namespace signing;
namespace fs = std::filesystem;
using Object = QPDFObjectHandle;
using Objects = std::vector<Object>;
using std::to_string;
using Points = std::vector<qc_point>;

static fs::path gDir;
static int gChecks = 0, gFailures = 0;
static char gNow[200];

static bool check(bool ok, const std::string &what) {
  gChecks++;
  if (!ok) gFailures++, printf("FAILED %s\n", what.c_str());
  return ok;
}
static bool near(double a, double b, double by = 0.01) { return std::fabs(a - b) <= by; }

// Lets a test damage a file while it is written, without a hook in the engine.
static std::function<void(QPDF &)> gSaboteur;
static std::function<void(std::string &)> gSpoiler;
#ifdef CAN_SABOTAGE
#define WRITE _ZN2qc15writeRepeatablyB5cxx11ER4QPDFm
#define APPEND _ZN2qc13appendChangesERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEER4QPDFRKSt3setI10QPDFObjGenSt4lessISB_ESaISB_EERS5_
#define JOIN2(a, b) a##b
#define JOIN(a, b) JOIN2(a, b)
extern "C" std::string JOIN(__real_, WRITE)(QPDF &pdf, uint64_t seed);
extern "C" std::string JOIN(__wrap_, WRITE)(QPDF &pdf, uint64_t seed) {
  if (gSaboteur) gSaboteur(pdf);
  std::string s = JOIN(__real_, WRITE)(pdf, seed);
  if (gSpoiler) gSpoiler(s);
  return s;
}
using Appended = std::shared_ptr<const std::string>;
extern "C" Appended JOIN(__real_, APPEND)(const std::string &original, QPDF &pdf, const std::set<QPDFObjGen> &changed, std::string &why);
extern "C" Appended JOIN(__wrap_, APPEND)(const std::string &original, QPDF &pdf, const std::set<QPDFObjGen> &changed, std::string &why) {
  if (gSaboteur && !changed.empty()) gSaboteur(pdf);
  Appended out = JOIN(__real_, APPEND)(original, pdf, changed, why);
  if (!out || !gSpoiler || changed.empty()) return out;
  std::string s = *out;
  gSpoiler(s);
  return std::make_shared<const std::string>(s);
}
#endif

// ---- Making documents and marks --------------------------------------------

static std::unique_ptr<QPDF> openPdf(const std::string &file) {
  static std::deque<std::string> kept;  // qpdf reads from there later on
  if (kept.size() > 64) kept.pop_front();
  const std::string &bytes = kept.emplace_back(file);
  auto pdf = std::make_unique<QPDF>();
  pdf->setSuppressWarnings(true);
  pdf->processMemoryFile("test", bytes.data(), bytes.size());
  return pdf;
}

// In PDF source, $0, $1 ... stand for the given objects.
struct Maker {
  QPDF pdf;
  Objects pages;
  Object font, root;
  Maker() {
    pdf.emptyPDF();
    root = pdf.getRoot();
    font = add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
  }
  Object val(std::string s, const Objects &args = {}) {
    for (size_t i = args.size(); i-- > 0;)
      for (size_t at; (at = s.find("$" + to_string(i))) != std::string::npos;) s.replace(at, 1 + to_string(i).size(), Object(args[i]).unparse());
    return Object::parse(&pdf, s);
  }
  Object add(const std::string &s, const Objects &args = {}) { return pdf.makeIndirectObject(val(s, args)); }
  Object form(const std::string &data, const std::string &extra = "/BBox [0 0 40 20]") {
    Object s = pdf.newStream(data);
    s.replaceDict(val("<< /Type /XObject /Subtype /Form /Resources << >> " + extra + " >>"));
    return s;
  }
  // Grey stripes and words, so that there is something to cover.
  Object page(const std::string &extra = "/MediaBox [0 0 300 400]") {
    std::string data = "0.8 g ";
    for (int i = 0; i < 12; i++) data += to_string(i * 50 - 100) + " -100 25 900 re f ";
    data += "0 g BT /F1 20 Tf ";
    for (int i = 0; i < 30; i++) data += "1 0 0 1 -50 " + to_string(i * 30 - 100) + " Tm (Marks on words, words, words and words) Tj ";
    Object p = val("<< /Type /Page " + extra + " >>");
    p.replaceKey("/Resources", val("<< /Font << /F1 $0 >> >>", {font}));
    p.replaceKey("/Contents", pdf.newStream(data + "ET"));
    pages.push_back(pdf.makeIndirectObject(p));
    return pages.back();
  }
  Object annotate(Object page, const std::string &s, const Objects &args = {}) {
    Object a = add("<< /Type /Annot " + s + " >>", args);
    if (!page.hasKey("/Annots")) page.replaceKey("/Annots", Object::newArray());
    page.getKey("/Annots").appendItem(a);
    return a;
  }
  std::string bytes(Form f = Form::Table) {
    Object tree = root.getKey("/Pages");
    for (auto &p : pages) p.replaceKey("/Parent", tree);
    tree.replaceKey("/Kids", Object::newArray(pages));
    tree.replaceKey("/Count", Object::newInteger((long long)(pages.size())));
    return write(pdf, f);
  }
};
static std::string plain(const std::string &extra = "/MediaBox [0 0 300 400]") {
  Maker m;
  m.page(extra);
  return m.bytes();
}

// A description that owns what it points to.
struct M {
  qc_mark m{};
  std::string id, text, author;
  Points points;
  std::vector<int> lengths;
  std::vector<qc_ink_step> steps;
  std::string image;
  M(qc_mark_kind kind, const std::string &name, Points p, uint32_t color = 0xE03020, double width = 2) : id(name), points(std::move(p)) {
    m.kind = kind, m.color = color << 8, m.width = width, m.opacity = 1;
    if (kind == QC_MARK_INK) lengths = {int(points.size())};
  }
  M &strokes(std::vector<int> l) { return lengths = std::move(l), *this; }
  M &opacity(double o) { return m.opacity = o, *this; }
  M &multiply() { return m.multiply = 1, *this; }
  M &says(const std::string &s) { return text = s, *this; }
  M &by(const std::string &s, double t = 0) { return author = s, m.modified = t, *this; }
  M &shape(std::vector<qc_ink_step> s, double w, double h) { return steps = std::move(s), m.box_width = w, m.box_height = h, *this; }
  M &picture(std::string bytes, int w = 0, int h = 0) { return image = std::move(bytes), m.image_width = w, m.image_height = h, *this; }
  const qc_mark &get() {
    m.id = id.c_str(), m.text = text.c_str(), m.author = author.c_str();
    m.points = points.data(), m.point_count = int(points.size());
    m.lengths = lengths.data(), m.length_count = int(lengths.size());
    m.steps = steps.data(), m.step_count = int(steps.size());
    m.image = image.empty() ? nullptr : reinterpret_cast<const uint8_t *>(image.data()), m.image_size = image.size();
    return m;
  }
};
struct Change {
  qc_mark_action action;
  int page;
  M mark;
  uint32_t fields = 0;
};
static Change add(M m, int page = 0) { return {QC_MARK_ADD, page, std::move(m), 0}; }
static Change change(M m, uint32_t fields, int page = 0) { return {QC_MARK_CHANGE, page, std::move(m), fields}; }
static Change drop(const std::string &id, int page = 0) { return {QC_MARK_REMOVE, page, M(QC_MARK_OTHER, id, {}), 0}; }

static Points quad(double l, double t, double r, double b) { return {{l, t}, {r, t}, {r, b}, {l, b}}; }
static std::vector<qc_ink_step> triangle() { return {qc::moveTo({0, 10}), qc::lineTo({10, 0}), qc::lineTo({20, 10}), qc::closePath()}; }
static Points wave(double x, double y, int n = 40, double step = 3) {
  Points p;
  for (int i = 0; i < n; i++) p.push_back({x + i * step, y + 12 * std::sin(i * 0.4)});
  return p;
}

struct Info {
  qc_mark_kind kind;
  std::string id, subtype, text, author;
  Points points;
  std::vector<int> lengths;
  uint32_t color;
  double opacity, width, modified;
  bool multiply, move, resize, recolor, write, del, isReply;
  qc_rect bounds;
  int replies;
};

struct Doc {
  qc_doc *d = nullptr;
  qc_marks_result r{};
  explicit Doc(const std::string &bytes, const char *password = nullptr) {
    const qc_status s = qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), password, &d);
    if (s != QC_OK) throw std::runtime_error("the document doesn't open, " + to_string(s));
  }
  ~Doc() { qc_doc_free(d); }
  Doc(const Doc &) = delete;
  qc_status apply(std::vector<Change> list, uint32_t consent = 0) {
    std::vector<qc_mark_change> c;
    for (auto &x : list) c.push_back({x.action, x.page, x.fields, x.mark.get()});
    return qc_marks_apply(d, c.data(), int(c.size()), consent, &r);
  }
  bool works(const std::string &what, std::vector<Change> list, uint32_t consent = 0) {
    const qc_status s = apply(std::move(list), consent);
    return check(s == QC_OK && r.status == s && r.pixels_outside == 0 && r.failed_change == -1, what + ": " + to_string(s) + " " + r.message);
  }
  bool refuses(const std::string &what, std::vector<Change> list, qc_status want, int failed = -2, uint32_t consent = 0) {
    const std::string before = bytes();
    const qc_status s = apply(std::move(list), consent);
    return check(s == want && r.message[0] && (failed == -2 || r.failed_change == failed), what + ": got " + to_string(s) + " at " + to_string(r.failed_change) + ", " + r.message) &
           check(bytes() == before, what + ": nothing changed");
  }
  std::string bytes() const {
    const uint8_t *data = nullptr;
    size_t size = 0;
    qc_doc_get_bytes(d, &data, &size);
    return {reinterpret_cast<const char *>(data), size};
  }
  std::vector<Info> marks(int page = 0) const {
    std::vector<Info> out;
    qc_marks *list = nullptr;
    if (!check(qc_marks_open(d, page, &list) == QC_OK, "marks can be read")) return out;
    for (int i = 0; i < qc_marks_count(list); i++) {
      qc_mark_info m;
      qc_marks_get(list, i, &m);
      out.push_back({m.mark.kind, m.mark.id, m.subtype, m.mark.text, m.mark.author, Points(m.mark.points, m.mark.points + m.mark.point_count),
                     std::vector<int>(m.mark.lengths, m.mark.lengths + m.mark.length_count), m.mark.color >> 8, m.mark.opacity, m.mark.width, m.mark.modified,
                     m.mark.multiply != 0, m.can_move != 0, m.can_resize != 0, m.can_recolor != 0, m.can_write != 0, m.can_delete != 0, m.is_reply != 0, m.bounds, m.reply_count});
    }
    qc_marks_free(list);
    return out;
  }
  Info mark(const std::string &id, int page = 0) const {
    for (auto &m : marks(page))
      if (m.id == id) return m;
    check(false, "there is a mark called " + id);
    return {};
  }
  std::vector<std::string> ids(int page = 0) const {
    std::vector<std::string> out;
    for (auto &m : marks(page)) out.push_back(m.id);
    return out;
  }
  // What the app shows, with fields: 0xRRGGBB at a displayed point.
  struct Picture {
    int w = 0, h = 0;
    double scale = 1;
    std::vector<uint8_t> px;
    uint32_t at(double x, double y) const {
      const int u = int(x * scale), v = int(y * scale);
      if (u < 0 || v < 0 || u >= w || v >= h) return 0xFF000000;
      const uint8_t *p = &px[(size_t(v) * size_t(w) + size_t(u)) * 4];
      return uint32_t(p[2] << 16 | p[1] << 8 | p[0]);
    }
  };
  Picture draw(int page = 0, double scale = 2) const {
    Picture p;
    double w = 0, h = 0;
    qc_page_size(d, page, &w, &h, nullptr);
    p.scale = scale, p.w = int(w * scale), p.h = int(h * scale);
    p.px.resize(size_t(p.w) * size_t(p.h) * 4);
    check(qc_page_draw(d, page, p.w, p.h, 0, 0, p.px.data(), p.w, p.h, p.w * 4, nullptr, nullptr) == QC_OK, "the page can be drawn");
    return p;
  }
};

static bool alike(uint32_t a, uint32_t b, int by = 4) {
  for (int s : {0, 8, 16})
    if (std::abs(int(a >> s & 255) - int(b >> s & 255)) > by) return false;
  return true;
}
static std::string hex(uint32_t c) {
  char s[16];
  snprintf(s, sizeof s, "%06X", c);
  return s;
}
static void valid(const std::string &what, const std::string &bytes) {
  spill(gDir / "now.pdf", bytes);
  const std::string file = "'" + (gDir / "now.pdf").string() + "'";
  int code = 0;
  std::string said;
  if (installed("qpdf")) said = run("qpdf --check " + file, &code), check(code == 0, what + ": qpdf says " + said);
  if (installed("mutool")) said = run("mutool draw -q -F pgm -o /dev/null " + file + " 2>&1 | grep -v 'ICC support\\|cannot create appearance\\|repeated'"), check(said.empty(), what + ": mutool says " + said);
  if (installed("pdftoppm")) said = run("pdftoppm -r 40 " + file + " '" + (gDir / "now").string() + "'"), check(said.empty(), what + ": poppler says " + said);
}
static Object annot(QPDF &pdf, int index, int page = 0) { return Object(pdf.getAllPages().at(size_t(page))).getKey("/Annots").getArrayItem(index); }
static std::string rawLook(Object a) {
  auto b = a.getKey("/AP").getKey("/N").getRawStreamData();
  return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
}

static std::string rgba(int w, int h, const std::function<uint32_t(int, int)> &color) {
  std::string s;
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      const uint32_t c = color(x, y);
      for (int k : {24, 16, 8, 0}) s += char(c >> k & 255);
    }
  return s;
}
static std::string jpeg(int w, int h, bool gray = false, bool withNote = false) {
  jpeg_compress_struct c;
  jpeg_error_mgr e;
  c.err = jpeg_std_error(&e);
  jpeg_create_compress(&c);
  unsigned char *data = nullptr;
  unsigned long size = 0;
  jpeg_mem_dest(&c, &data, &size);
  c.image_width = unsigned(w), c.image_height = unsigned(h), c.input_components = gray ? 1 : 3, c.in_color_space = gray ? JCS_GRAYSCALE : JCS_RGB;
  jpeg_set_defaults(&c);
  jpeg_start_compress(&c, TRUE);
  if (withNote) jpeg_write_marker(&c, JPEG_APP0 + 1, reinterpret_cast<const JOCTET *>("Exif  GPS of my house"), 21);
  std::vector<uint8_t> row(size_t(w) * 3);
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w * c.input_components; x++) row[size_t(x)] = uint8_t(gray ? x * 255 / w : x % 3 == 0 ? x / 3 * 255 / w : x % 3 == 1 ? y * 255 / h : 90);
    JSAMPROW p = row.data();
    jpeg_write_scanlines(&c, &p, 1);
  }
  jpeg_finish_compress(&c);
  std::string out(reinterpret_cast<char *>(data), size);
  jpeg_destroy_compress(&c);
  free(data);
  return out;
}

// One of everything.
static std::vector<M> everything() {
  std::vector<M> all;
  Points two = quad(20, 20, 200, 40);
  for (auto &p : quad(20, 42, 120, 60)) two.push_back(p);
  all.push_back(M(QC_MARK_HIGHLIGHT, "highlight", two, 0xFFE14D).says("a comment"));
  all.push_back(M(QC_MARK_UNDERLINE, "underline", quad(20, 70, 200, 90), 0xE03020, 1.5));
  all.push_back(M(QC_MARK_STRIKEOUT, "strikeout", quad(20, 100, 200, 120), 0xE03020, 1));
  all.push_back(M(QC_MARK_SQUIGGLY, "squiggly", quad(20, 130, 200, 150), 0x208020, 1));
  Points ink = wave(20, 180);
  ink.push_back({160, 190});
  for (auto &p : Points{{170, 180}, {190, 200}}) ink.push_back(p);
  all.push_back(M(QC_MARK_INK, "ink", ink, 0x1F4FD8, 2.5).strokes({40, 1, 2}));
  all.push_back(M(QC_MARK_INK, "marker", wave(20, 220), 0xFF7A00, 14).opacity(0.6).multiply());
  all.push_back(M(QC_MARK_LINE, "line", {{20, 250}, {100, 280}}, 0x000000, 0.5));
  all.push_back(M(QC_MARK_ARROW, "arrow", {{120, 280}, {200, 250}}, 0xC01060, 2.5));
  all.push_back(M(QC_MARK_RECTANGLE, "rectangle", {{20, 300}, {80, 340}}, 0x008080, 2));
  all.push_back(M(QC_MARK_ELLIPSE, "ellipse", {{100, 300}, {180, 340}}, 0x8020C0, 3).opacity(0.5));
  all.push_back(M(QC_MARK_NOTE, "note", {{220, 300}}, 0xFFD60A).says("K\u00e4se \U0001F600\nsecond line").by("J\u00f6rg", 1700000000));
  all.push_back(M(QC_MARK_STAMP, "stamp", {{220, 40}, {280, 60}, {270, 90}, {210, 70}}, 0x102080).shape(triangle(), 20, 10));
  all.push_back(M(QC_MARK_STAMP, "picture", quad(220, 120, 280, 180)).picture(rgba(30, 30, [](int x, int y) { return uint32_t(x * 8) << 24 | uint32_t(y * 8) << 16 | 0x4000 | (x < 15 ? 255 : 128); }), 30, 30));
  all.push_back(M(QC_MARK_STAMP, "photo", quad(220, 200, 280, 260)).picture(jpeg(64, 64)).opacity(0.8));
  return all;
}

static void sameAs(const std::string &what, const Info &is, M &want) {
  const qc_mark &w = want.get();
  check(is.kind == w.kind, what + ": its kind");
  bool same = is.points.size() == want.points.size();
  for (size_t i = 0; same && i < is.points.size(); i++) same = near(is.points[i].x, want.points[i].x) && near(is.points[i].y, want.points[i].y);
  check(same, what + ": its points");
  check(w.kind != QC_MARK_INK || is.lengths == want.lengths, what + ": its strokes");
  check(want.image.size() || is.color == w.color >> 8, what + ": its colour " + hex(is.color));
  check(near(is.opacity, w.opacity, 0.001) && is.multiply == (w.multiply || w.kind == QC_MARK_HIGHLIGHT), what + ": its opacity");
  if (w.kind != QC_MARK_HIGHLIGHT && w.kind != QC_MARK_NOTE && w.kind != QC_MARK_STAMP) check(near(is.width, w.width, 0.001), what + ": its width " + to_string(is.width));
  check(is.text == want.text && is.author == want.author && is.modified == w.modified, what + ": its words");
}

// ---- Tests -----------------------------------------------------------------

static void kinds() {
  for (Form f : {Form::Table, Form::Stream}) {
    Maker m;
    m.page();
    Doc doc(m.bytes(f));
    std::vector<Change> all;
    for (auto &k : everything()) all.push_back(add(k));
    if (!doc.works("one of everything", all)) return;
    check(doc.r.marks_checked == int(all.size()) && doc.r.pages_compared == 1, "all were checked");
    auto read = doc.marks();
    check(read.size() == all.size(), "all are there");
    for (size_t i = 0; i < read.size(); i++) {
      sameAs(read[i].id, read[i], all[i].mark);
      const Info &k = read[i];
      check(k.id == all[i].mark.id && k.move && k.del && k.write && k.resize == (k.kind != QC_MARK_NOTE) && k.recolor == (k.kind != QC_MARK_STAMP) && !k.isReply && !k.replies, k.id + ": what can be done");
    }
    valid("one of everything", doc.bytes());
    auto pdf = openPdf(doc.bytes());
    for (size_t i = 0; i < all.size(); i++) {
      Object a = annot(*pdf, int(i));
      check(a.getKey("/F").getIntValue() == 4 && a.getKey("/NM").getUTF8Value() == all[i].mark.id && a.getKey("/AP").getKey("/N").isStream() && a.getKey("/P").getObjGen() == pdf->getAllPages()[0].getObjGen(),
            all[i].mark.id + ": a complete annotation");
    }
    Object h = annot(*pdf, 0).getKey("/QuadPoints");
    auto value = [&](int i) { return h.getArrayItem(i).getNumericValue(); };
    check(value(0) == 20 && value(1) == 380 && value(2) == 200 && value(3) == 380 && value(4) == 20 && value(5) == 360 && value(6) == 200 && value(7) == 360, "corners go row by row");
    check(annot(*pdf, 7).getKey("/LE").unparse() == "[ /None /OpenArrow ]", "the arrow has its head at the end");
    // Each one alone, and removed again: the page looks as before and nothing stays behind.
    Doc single(m.bytes(f));
    const auto before = single.draw();
    for (auto &k : everything()) {
      if (!single.works(k.id + " alone", {add(k)})) continue;
      check(single.draw().px != before.px, k.id + " shows");
      if (!single.works(k.id + " removed", {drop(k.id)})) continue;
      check(single.draw().px == before.px && single.marks().empty(), k.id + " is gone");
    }
  }
  // The preview has the steps of the file.
  for (auto &k : everything()) {
    std::vector<qc_ink_step> steps(5000);
    double width = -1;
    const int n = qc_mark_get_path(&k.get(), steps.data(), int(steps.size()), &width);
    if (!k.image.empty()) {
      check(n == 0, k.id + ": a picture has no path");
      continue;
    }
    check(n > 1 && n < 5000 && steps[0].verb == QC_INK_MOVE && qc_mark_get_path(&k.get(), nullptr, 0, nullptr) == n, k.id + " has a path");
    check((width == 0) == (k.m.kind == QC_MARK_HIGHLIGHT || k.m.kind == QC_MARK_STAMP), k.id + ": stroked or filled");
    Doc doc(plain());
    doc.works(k.id, {add(k)});
    auto pdf = openPdf(doc.bytes());
    Object look = annot(*pdf, 0).getKey("/AP").getKey("/N");
    if (k.m.multiply) look = look.getDict().getKey("/Resources").getKey("/XObject").getKey("/X");
    auto data = look.getStreamData();
    std::istringstream in(std::string(reinterpret_cast<const char *>(data->getBuffer()), data->getSize()));
    std::vector<double> numbers;
    std::vector<qc_ink_step> found;
    for (std::string w; in >> w;) {
      const size_t verb = std::string("m l c h ").find(w + " ");
      if (w.size() == 1 && verb != std::string::npos) {
        qc_ink_step s{};
        s.verb = qc_ink_verb(verb / 2);
        for (size_t i = 0; i < numbers.size() / 2; i++) s.x[i] = numbers[2 * i], s.y[i] = 400 - numbers[2 * i + 1];
        found.push_back(s);
        numbers.clear();
      } else if (isdigit((unsigned char)(w.back()))) {
        numbers.push_back(atof(w.c_str()));
      } else {
        numbers.clear();
      }
    }
    if (k.m.kind == QC_MARK_STAMP) continue;  // in a space of its own
    if (k.id == "marker") {
      // Its narrow bends are cut into pieces in the file. They have to lie on the same line, and cover all of it.
      const qc::Path shown(steps.begin(), steps.begin() + n);
      auto farthest = [](const qc::Path &from, const qc::Path &to) {
        double most = 0;
        qc::flatten(from, 0.01, false, [&](qc::Point, qc::Point p) {
          double least = 1e9;
          qc::flatten(to, 0.01, false, [&](qc::Point a, qc::Point b) {
            const double l = qc::distance(a, b), t = l > 0 ? std::clamp(((p.x - a.x) * (b.x - a.x) + (p.y - a.y) * (b.y - a.y)) / (l * l), 0.0, 1.0) : 0;
            least = std::min(least, qc::distance(p, qc::mix(a, b, t)));
          });
          most = std::max(most, least);
        });
        return most;
      };
      check(found.size() > shown.size() && farthest(found, shown) < 0.06 && farthest(shown, found) < 0.06, "marker: preview and file are the same line");
      continue;
    }
    bool same = int(found.size()) >= n;
    for (int i = 0; same && i < n; i++) {
      const auto &p = steps[size_t(i)], &q = found[found.size() - size_t(n) + size_t(i)];
      same = p.verb == q.verb;
      for (int c = 0; same && c < qc::pointsOf(p.verb); c++) same = near(p.x[c], q.x[c], 0.001) && near(p.y[c], q.y[c], 0.001);
    }
    check(same, k.id + ": preview and file are the same");
  }
}

static void places() {
  for (const char *box : {"/MediaBox [0 0 300 400]", "/MediaBox [-50 -70 250 330]", "/MediaBox [1000 2000 1300.5 2400.25]", "/MediaBox [0 0 500 600] /CropBox [60 50 361 451]",
                          "/MediaBox [0 0 300 400] /UserUnit 2", "/MediaBox [300 400 0 0]"})
    for (int turn : {0, 90, 180, 270, -90, 450}) {
      const std::string what = std::string(box) + " turned " + to_string(turn);
      snprintf(gNow, sizeof gNow, "%s", what.c_str());
      Doc doc(plain(std::string(box) + " /Rotate " + to_string(turn)));
      std::vector<Change> all;
      // Within 300 by 300, which fits either way.
      for (auto k : everything()) {
        for (auto &p : k.points) p.y *= 0.8;
        if (k.m.kind == QC_MARK_NOTE) k.points = {{230, 250}};
        all.push_back(add(k));
      }
      if (!doc.works(what, all)) continue;
      auto read = doc.marks();
      for (size_t i = 0; i < read.size(); i++) sameAs(what + ", " + read[i].id, read[i], all[i].mark);
      const auto p = doc.draw();
      check(alike(p.at(235.5, 255.5), 0xFFD60A) || alike(p.at(240, 256.5), 0xFFD60A), what + ": the note is where it should be, " + hex(p.at(240, 256.5)));
      check(alike(p.at(20, 256), 0x008080) && alike(p.at(50, 240), 0x008080), what + ": the rectangle too");
      // The note is upright: its lines go across.
      check(p.at(238, 260.2) == p.at(241, 260.2) && p.at(238, 260.2) != p.at(238, 257), what + ": the note is upright");
      // Moved, turned about and recoloured.
      M note(QC_MARK_NOTE, "note", {{100, 200}}), stamp(QC_MARK_STAMP, "stamp", {{60, 20}, {60, 80}, {30, 80}, {30, 20}}), ink(QC_MARK_INK, "ink", {}, 0x00AA00);
      if (!doc.works(what + ", changed", {change(note, QC_MARK_SHAPE), change(stamp, QC_MARK_SHAPE), change(ink, QC_MARK_COLOR)})) continue;
      check(near(doc.mark("note").points[0].x, 100) && near(doc.mark("stamp").points[2].x, 30) && doc.mark("ink").color == 0x00AA00, what + ": changes read back");
    }
}

static void limits() {
  Doc doc(plain());
  auto nonsense = [&](const std::string &what, M m) { doc.refuses(what, {add(M(QC_MARK_LINE, "fine", {{1, 1}, {50, 50}})), add(std::move(m))}, QC_ERR_ARGUMENT, 1); };
  for (double v : {double(NAN), double(INFINITY), -double(INFINITY), 1e7, -1e300}) {
    nonsense("a line to nowhere", M(QC_MARK_LINE, "x", {{0, 0}, {v, 10}}));
    nonsense("a width", M(QC_MARK_LINE, "x", {{0, 0}, {10, 10}}, 0, v));
    nonsense("an opacity", M(QC_MARK_LINE, "x", {{0, 0}, {10, 10}}).opacity(v));
    M m = M(QC_MARK_STAMP, "x", quad(0, 0, 10, 10)).shape(triangle(), 20, 10);
    m.steps[1].x[0] = v;
    nonsense("a shape", m);
    m = M(QC_MARK_STAMP, "x", quad(0, 0, 10, 10)).shape(triangle(), v, 10);
    nonsense("a box", m);
  }
  nonsense("no opacity", M(QC_MARK_LINE, "x", {{0, 0}, {10, 10}}).opacity(0));
  nonsense("no width", M(QC_MARK_LINE, "x", {{0, 0}, {10, 10}}, 0, 0));
  nonsense("no points", M(QC_MARK_INK, "x", {}));
  nonsense("no length", M(QC_MARK_LINE, "x", {{5, 5}, {5, 5}}));
  nonsense("three corners", M(QC_MARK_HIGHLIGHT, "x", {{0, 0}, {10, 0}, {10, 10}}));
  nonsense("a flat highlight", M(QC_MARK_HIGHLIGHT, "x", quad(10, 10, 50, 10)));
  nonsense("wrong strokes", M(QC_MARK_INK, "x", wave(10, 10)).strokes({5, 5}));
  nonsense("an empty stroke", M(QC_MARK_INK, "x", wave(10, 10)).strokes({40, 0}));
  nonsense("a negative stroke", M(QC_MARK_INK, "x", wave(10, 10)).strokes({80, -40}));
  nonsense("too many points", M(QC_MARK_INK, "x", Points(200001, qc_point{5, 5})));
  nonsense("a crooked stamp", M(QC_MARK_STAMP, "x", {{0, 0}, {50, 0}, {60, 40}, {0, 20}}).shape(triangle(), 20, 10));
  nonsense("a flat stamp", M(QC_MARK_STAMP, "x", {{0, 0}, {50, 0}, {70, 0}, {20, 0}}).shape(triangle(), 20, 10));
  nonsense("an empty stamp", M(QC_MARK_STAMP, "x", quad(0, 0, 50, 50)));
  nonsense("a shape that is too large", M(QC_MARK_STAMP, "x", quad(0, 0, 50, 50)).shape(triangle(), 15, 10));
  nonsense("a shape without a beginning", M(QC_MARK_STAMP, "x", quad(0, 0, 50, 50)).shape({qc::lineTo({1, 1})}, 15, 10));
  nonsense("a kind that isn't made", M(QC_MARK_OTHER, "x", {{0, 0}, {5, 5}}));
  nonsense("an unknown kind", M(qc_mark_kind(99), "x", {{0, 0}, {5, 5}}));
  nonsense("no name", M(QC_MARK_LINE, "", {{0, 0}, {10, 10}}));
  nonsense("a name with a space", M(QC_MARK_LINE, "a b", {{0, 0}, {10, 10}}));
  nonsense("a long name", M(QC_MARK_LINE, std::string(200, 'x'), {{0, 0}, {10, 10}}));
  nonsense("broken text", M(QC_MARK_LINE, "x", {{0, 0}, {10, 10}}).says("\xFF\xFE"));
  const std::string photo = jpeg(64, 64);
  auto picture = [&](const std::string &what, const std::string &bytes, int w = 0, int h = 0) { nonsense(what, M(QC_MARK_STAMP, "x", quad(0, 0, 50, 50)).picture(bytes, w, h)); };
  picture("rows of another size", rgba(5, 5, [](int, int) { return 0xFFu; }), 5, 6);
  picture("no size", rgba(5, 5, [](int, int) { return 0xFFu; }));
  picture("a negative size", rgba(5, 5, [](int, int) { return 0xFFu; }), -5, -5);
  picture("a huge size", "1234", 1 << 30, 1 << 30);
  picture("another size than the photo's", photo, 64, 65);
  picture("half a photo", photo.substr(0, photo.size() / 2));
  picture("the beginning of a photo", photo.substr(0, 30));
  for (size_t at = 20; at < photo.size(); at += 37) {
    std::string bad = photo;
    bad[at] = char(~bad[at]);
    M m = M(QC_MARK_STAMP, "x", quad(10, 10, 60, 60)).picture(bad);
    Doc other(plain());
    const qc_status s = other.apply({add(m)});
    check(s == QC_OK || s == QC_ERR_ARGUMENT || s == QC_ERR_VERIFY, "a damaged photo is taken or refused, " + to_string(s) + " " + other.r.message);
  }
  M both = M(QC_MARK_STAMP, "x", quad(0, 0, 50, 50)).shape(triangle(), 20, 10).picture(photo);
  nonsense("a shape and a picture", both);
  doc.refuses("outside the page", {add(M(QC_MARK_LINE, "x", {{-50, 10}, {-20, 10}}))}, QC_ERR_REFUSED, 0);
  doc.refuses("outside the page", {add(M(QC_MARK_NOTE, "x", {{301, 10}}))}, QC_ERR_REFUSED, 0);
  doc.refuses("no such page", {add(M(QC_MARK_NOTE, "x", {{30, 10}}), 1)}, QC_ERR_ARGUMENT, 0);
  doc.refuses("the same name twice", {add(M(QC_MARK_NOTE, "x", {{30, 10}})), add(M(QC_MARK_NOTE, "x", {{60, 10}}))}, QC_ERR_REFUSED, 1);
  doc.refuses("nobody", {drop("nobody")}, QC_ERR_REFUSED, 0);
  doc.refuses("nothing", {}, QC_ERR_ARGUMENT);
  doc.works("partly outside", {add(M(QC_MARK_ELLIPSE, "half", {{-40, -40}, {40, 40}})), add(M(QC_MARK_NOTE, "corner", {{290, 390}})), add(M(QC_MARK_HIGHLIGHT, "wide", quad(-100, 100, 900, 130), 0xFFFF00))});
  doc.refuses("moved away", {change(M(QC_MARK_NOTE, "corner", {{500, 390}}), QC_MARK_SHAPE)}, QC_ERR_REFUSED, 0);
  doc.refuses("no field", {change(M(QC_MARK_NOTE, "corner", {{50, 390}}), 0)}, QC_ERR_ARGUMENT, 0);
  doc.refuses("the width of a note", {change(M(QC_MARK_NOTE, "corner", {{50, 390}}), QC_MARK_WIDTH)}, QC_ERR_REFUSED, 0);
  check(qc_marks_apply(nullptr, nullptr, 0, 0, &doc.r) == QC_ERR_ARGUMENT && qc_marks_apply(doc.d, nullptr, 1, 0, nullptr) == QC_ERR_ARGUMENT, "null");
  // Marks in the colour of their ground are fine.
  Maker white;
  white.pages.push_back(white.add("<< /Type /Page /MediaBox [0 0 300 300] /Resources << >> >>"));
  Doc blank(white.bytes());
  blank.works("white on white", {add(M(QC_MARK_INK, "white", wave(20, 50), 0xFFFFFF, 6)), add(M(QC_MARK_HIGHLIGHT, "pale", quad(10, 100, 200, 120), 0xFFFFFF))});
  blank.works("very thin and very wide", {add(M(QC_MARK_INK, "thin", wave(10, 150, 90), 0x000000, 0.05)), add(M(QC_MARK_LINE, "thick", {{50, 200}, {250, 250}}, 0xFF0000, 90))});
  const std::string noisy = jpeg(64, 64, false, true);
  blank.works("a photo", {add(M(QC_MARK_STAMP, "photo", quad(10, 10, 100, 100)).picture(noisy)), add(M(QC_MARK_STAMP, "grey", quad(110, 10, 200, 100)).picture(jpeg(50, 20, true)))});
  check(noisy.find("GPS of my house") != std::string::npos && blank.bytes().find("GPS of my house") == std::string::npos, "where a photo was taken isn't written");
}

static void sequences() {
  auto build = [] {
    Maker m;
    m.page(), m.page(), m.page();
    return m.bytes();
  };
  Doc doc(build());
  M line(QC_MARK_LINE, "a", {{10, 10}, {100, 50}});
  if (!doc.works("several steps", {add(line), add(M(QC_MARK_NOTE, "b", {{50, 50}})), change(M(QC_MARK_LINE, "a", {{20, 20}, {110, 60}}), QC_MARK_SHAPE), drop("b"),
                                  add(M(QC_MARK_NOTE, "b", {{80, 80}}).says("new")), change(M(QC_MARK_LINE, "a", {}, 0x00FF00, 5), QC_MARK_COLOR | QC_MARK_WIDTH), add(M(QC_MARK_ELLIPSE, "c", {{10, 10}, {50, 90}}), 2)}))
    return;
  check(doc.ids() == std::vector<std::string>{"a", "b"} && doc.ids(1).empty() && doc.ids(2) == std::vector<std::string>{"c"}, "the right ones remain");
  const Info a = doc.mark("a");
  check(a.color == 0x00FF00 && a.width == 5 && near(a.points[0].x, 20) && doc.mark("b").text == "new", "with the last changes");
  check(doc.r.pages_compared == 2, "two pages were compared");
  doc.refuses("all or nothing", {add(M(QC_MARK_NOTE, "d", {{50, 50}})), drop("a"), drop("a")}, QC_ERR_REFUSED, 2);
  check(doc.ids() == std::vector<std::string>{"a", "b"}, "nothing was done");
  // The same again is the same file; undo and redo lead through the states.
  auto script = [](Doc &d) {
    d.works("first", {add(M(QC_MARK_INK, "i", wave(20, 100)).by("me", 1700000000))});
    d.works("second", {change(M(QC_MARK_INK, "i", {}, 0x112233), QC_MARK_COLOR), add(M(QC_MARK_STAMP, "s", quad(10, 200, 60, 250)).picture(jpeg(40, 40)), 1)});
    d.works("third", {drop("i")});
    return d.bytes();
  };
  Doc x(build()), y(build());
  const std::string end = script(x);
  check(end == script(y), "the same changes give the same file");
  check(qc_doc_undo(x.d) == QC_OK && x.ids() == std::vector<std::string>{"i"} && x.mark("i").color == 0x112233, "undo");
  check(qc_doc_undo(x.d) == QC_OK && x.mark("i").color == 0xE03020 && x.ids(1).empty(), "undo twice");
  check(qc_doc_undo(x.d) == QC_OK && x.marks().empty() && x.bytes() == build(), "undo to the start");
  for (int i = 0; i < 3; i++) qc_doc_redo(x.d);
  check(x.bytes() == end, "redo");
  // Many at once.
  std::vector<Change> many;
  for (int i = 0; i < 300; i++) many.push_back(add(M(QC_MARK_LINE, "m" + to_string(i), {{10.0 + i % 20 * 14, 10.0 + i / 20 * 20}, {18.0 + i % 20 * 14, 22.0 + i / 20 * 20}}, 0x0000FF, 1)));
  x.works("three hundred", many);
  many.clear();
  for (int i = 0; i < 300; i += 2) many.push_back(drop("m" + to_string(i)));
  x.works("every second one removed", many);
  check(x.marks().size() == 150, "half of them remain");
}

// Marks of other programs, with things this one knows nothing about.
static void foreign() {
  Maker m;
  Object page = m.page(), look = m.form("1 0 0 RG 3 w 2 2 36 16 re S 0 0 1 rg 10 5 10 5 re f");
  auto with = [&](const std::string &s, Object ap) { return m.annotate(page, s + " /F 4 /AP << /N $0 >> /Mine << /Secret [1.50 (x) /Y] >>", {ap}); };
  with("/Subtype /Highlight /Rect [20 340 140 360] /C [1 1 0] /QuadPoints [20 360 140 360 20 340 140 340] /NM (other-1) /Contents (old words) /RC (<p>old words</p>) /T (Someone)",
       m.form("/G gs 1 1 0 rg 20 340 120 20 re f", "/BBox [20 340 140 360] /Resources << /ExtGState << /G << /BM /Multiply >> >> >>"));
  with("/Subtype /FreeText /Rect [20 300 60 320] /DA (0 g) /Contents (visible) /CL [10 290 15 295 20 300]", look);
  with("/Subtype /Stamp /Rect [100 300 140 320]", look);
  with("/Subtype /Polygon /Rect [160 300 200 320] /Vertices [162 302 198 302 180 318] /IC [1 0 0]", look);
  with("/Subtype /Square /Rect [20 260 60 280] /C [1 0 0] /IC [0 1 0] /RD [2 2 2 2]", look);
  with("/Subtype /Text /Rect [100 260 120 280] /C [1 1 0] /Contents (note)", look);
  with("/Subtype /Ink /Rect [160 260 200 280] /C [0 0 1] /InkList [[162 262 180 278 198 262]] /BS << /W 2 >>", look);
  m.annotate(page, "/Subtype /Squiggly /Rect [20 220 140 240] /F 4 /C [1 0 0] /QuadPoints [20 220 140 220 140 240 20 240]");  // around, and without a look
  m.annotate(page, "/Subtype /Weird /Rect [200 200 220 220]");
  m.annotate(page, "/Subtype /Link /Rect [0 0 50 50]");
  m.annotate(page, "/Subtype /Text /F 2 /Rect [0 0 50 50] /Contents (hidden)");
  m.annotate(page, "/Rect [0 0 50 50] /Contents (without a kind)");
  for (auto [name, flags] : {std::pair{"locked", 132}, {"readonly", 68}, {"words", 516}})
    m.annotate(page, "/Subtype /Square /Rect [20 20 60 40] /C [1 0 0] /NM (" + std::string(name) + ") /F " + to_string(flags));
  page.getKey("/Annots").appendItem(Object::newNull());
  page.getKey("/Annots").appendItem(Object::newInteger(7));
  page.getKey("/Annots").appendItem(m.val("<< /Subtype /Circle /Rect [100 20 140 40] /C [0 0 1] /Contents (direct) >>"));
  const std::string before = m.bytes();
  Doc doc(before);
  auto all = doc.marks();
  if (!check(all.size() == 13, "13 marks are listed, " + to_string(all.size()))) return;
  const std::vector<qc_mark_kind> want = {QC_MARK_HIGHLIGHT, QC_MARK_OTHER, QC_MARK_STAMP, QC_MARK_OTHER, QC_MARK_OTHER, QC_MARK_NOTE, QC_MARK_INK, QC_MARK_SQUIGGLY, QC_MARK_OTHER, QC_MARK_RECTANGLE, QC_MARK_RECTANGLE, QC_MARK_RECTANGLE, QC_MARK_ELLIPSE};
  for (size_t i = 0; i < all.size(); i++) check(all[i].kind == want[i], "kind of " + to_string(i) + ", " + all[i].subtype);
  check(all[0].id == "other-1" && all[0].author == "Someone" && all[0].text == "old words" && near(all[0].points[0].y, 40) && near(all[0].points[2].x, 140), "a foreign highlight reads well");
  check(near(all[7].points[0].x, 20) && near(all[7].points[0].y, 160) && near(all[7].points[1].x, 140) && near(all[7].points[3].y, 180), "corners that go around");
  check(!all[1].write && all[1].move && all[1].resize && !all[1].recolor, "free text");
  check(!all[8].move && !all[8].del, "an unknown kind stays as it is");
  check(!all[9].move && !all[9].write && !all[9].del && !all[10].move && !all[10].write && all[11].move && !all[11].write, "flags are respected");
  std::set<std::string> ids;
  for (auto &k : all) ids.insert(k.id);
  check(ids.size() == all.size(), "every mark has its own name");

  // The names outlive a new numbering and changes to others.
  {
    auto pdf = openPdf(before);
    pdf->getRoot().replaceKey("/New", pdf->makeIndirectObject(Object::newDictionary()));
    for (int i = 0; i < 7; i++) pdf->makeIndirectObject(Object::newInteger(i));
    QPDFWriter w(*pdf);
    w.setOutputMemory();
    w.setLinearization(true);
    w.write();
    auto b = w.getBufferSharedPointer();
    Doc again({reinterpret_cast<const char *>(b->getBuffer()), b->getSize()});
    check(again.ids() == doc.ids(), "names outlive new numbers");
  }
  auto was = openPdf(before);
  auto sameBut = [&](const std::string &what, Object a, Object b, std::set<std::string> keys) {
    keys.insert("/NM");
    std::set<std::string> both = a.getKeys();
    for (auto &k : b.getKeys()) both.insert(k);
    for (auto &k : both)
      if (!keys.count(k)) check(k == "/AP" ? rawLook(a) == rawLook(b) : a.getKey(k).unparseResolved() == b.getKey(k).unparseResolved(), what + ": " + k + " stays");
  };
  // Moved.
  std::vector<Change> moves;
  for (int i : {0, 1, 2, 3, 4, 5, 6, 7, 12}) {
    M k(want[size_t(i)], all[size_t(i)].id, all[size_t(i)].points);
    for (auto &p : k.points) p.x += 11.5, p.y += 7.25;
    k.lengths = all[size_t(i)].lengths;
    moves.push_back(change(k, QC_MARK_SHAPE));
  }
  if (!doc.works("moved", moves)) return;
  auto now = doc.marks();
  auto pdf = openPdf(doc.bytes());
  for (size_t i = 0; i < all.size(); i++) check(now[i].id == all[i].id, "the name of " + all[i].subtype + " stays");
  for (int i : {0, 1, 2, 3, 4, 5, 6, 7, 12}) {
    const size_t k = size_t(i);
    check(near(now[k].bounds.x0, all[k].bounds.x0 + 11.5) && near(now[k].bounds.y1, all[k].bounds.y1 + 7.25), all[k].subtype + " moved");
    if (i < 12) sameBut("moved " + all[k].subtype, annot(*was, i), annot(*pdf, i), {"/Rect", "/QuadPoints", "/InkList", "/Vertices", "/CL", "/M"});
  }
  check(annot(*pdf, 1).getKey("/CL").getArrayItem(0).getNumericValue() == 21.5 && annot(*pdf, 3).getKey("/Vertices").getArrayItem(1).getNumericValue() == 294.75, "everything it names moved along");
  check(annot(*pdf, 17).isIndirect() && annot(*pdf, 15).isNull() && annot(*pdf, 16).isInteger(), "odd entries stay in their place");

  // Resized.
  doc.works("stretched", {change(M(QC_MARK_OTHER, all[3].id, {{150, 60}, {230, 120}}), QC_MARK_SHAPE), change(M(QC_MARK_STAMP, all[2].id, quad(20, 200, 100, 240)), QC_MARK_SHAPE),
                         change(M(QC_MARK_INK, all[6].id, {{150, 150}, {170, 190}, {200, 150}}), QC_MARK_SHAPE)});
  now = doc.marks();
  pdf = openPdf(doc.bytes());
  check(near(now[3].bounds.x1, 230) && near(annot(*pdf, 3).getKey("/Vertices").getArrayItem(0).getNumericValue(), 154), "a polygon is stretched");
  check(rawLook(annot(*pdf, 2)) == rawLook(annot(*was, 2)) && rawLook(annot(*pdf, 6)) != rawLook(annot(*was, 6)), "a stamp keeps its picture, ink is drawn anew");
  sameBut("other free text", annot(*openPdf(doc.bytes()), 1), annot(*pdf, 1), {});
  doc.refuses("a note isn't resized", {change(M(QC_MARK_HIGHLIGHT, "other-1", {{1, 1}}), QC_MARK_SHAPE)}, QC_ERR_ARGUMENT, 0);

  // Recoloured and rewritten.
  doc.works("recoloured", {change(M(QC_MARK_HIGHLIGHT, "other-1", {}, 0x80FF80), QC_MARK_COLOR), change(M(QC_MARK_NOTE, all[5].id, {}, 0xFF8080), QC_MARK_COLOR), change(M(QC_MARK_INK, all[6].id, {}, 0, 5), QC_MARK_WIDTH)});
  doc.works("rewritten", {change(M(QC_MARK_HIGHLIGHT, "other-1", {}).says("new words"), QC_MARK_TEXT)});
  pdf = openPdf(doc.bytes());
  check(annot(*pdf, 0).getKey("/Contents").getUTF8Value() == "new words" && !annot(*pdf, 0).hasKey("/RC") && doc.bytes().find("old words") == std::string::npos, "old words are gone");
  check(annot(*pdf, 0).getKey("/Mine").unparseResolved() == annot(*was, 0).getKey("/Mine").unparseResolved() && doc.mark("other-1").color == 0x80FF80, "and its own keys stay");
  for (const char *id : {"locked", "readonly"}) {
    doc.refuses("locked", {change(M(QC_MARK_RECTANGLE, id, {{1, 1}, {50, 50}}), QC_MARK_SHAPE)}, QC_ERR_REFUSED, 0);
    doc.refuses("locked", {drop(id)}, QC_ERR_REFUSED, 0);
    doc.refuses("locked", {change(M(QC_MARK_RECTANGLE, id, {}).says("x"), QC_MARK_TEXT)}, QC_ERR_REFUSED, 0);
  }
  doc.refuses("locked words", {change(M(QC_MARK_RECTANGLE, "words", {}).says("x"), QC_MARK_TEXT)}, QC_ERR_REFUSED, 0);
  doc.refuses("free text", {change(M(QC_MARK_OTHER, all[1].id, {}).says("x"), QC_MARK_TEXT)}, QC_ERR_REFUSED, 0);
  std::vector<Change> drops;
  for (int i : {0, 1, 2, 3, 4, 5, 6, 7, 12}) drops.push_back(drop(all[size_t(i)].id));
  doc.works("all removed", drops);
  check(doc.marks().size() == 4, "the rest stays");
  valid("foreign marks", doc.bytes());

  // Twins without names, and one of them changed.
  Maker t;
  page = t.page();
  for (int i = 0; i < 3; i++) t.annotate(page, "/Subtype /Circle /Rect [100 100 140 140] /C [1 0 0]");
  t.annotate(page, "/Subtype /Circle /Rect [200 100 240 140] /C [1 0 0] /NM (same)");
  t.annotate(page, "/Subtype /Circle /Rect [200 200 240 240] /C [1 0 0] /NM (same)");
  Doc twins(t.bytes());
  auto names = twins.ids();
  check(std::set<std::string>(names.begin(), names.end()).size() == 5 && names[3] == "same" && names[4] != "same", "twins have names");
  twins.works("one twin", {change(M(QC_MARK_ELLIPSE, names[1], {}, 0x0000FF), QC_MARK_COLOR), change(M(QC_MARK_ELLIPSE, names[4], {}, 0x00FF00), QC_MARK_COLOR)});
  check(twins.ids() == names && twins.marks()[1].color == 0x0000FF && twins.marks()[4].color == 0x00FF00, "twins keep their names");
}

static int count(const std::string &s, const std::string &what) {
  int n = 0;
  for (size_t at = 0; (at = s.find(what, at)) != std::string::npos; at++) n++;
  return n;
}

// A note with answers, windows and tags, and everything that says something about it.
static void removal() {
  for (Form form : {Form::Table, Form::Stream}) {
    Maker m;
    Object page = m.page(), other = m.page();
    Object note = m.annotate(page, "/Subtype /Text /Rect [20 350 40 370] /Contents (SECRETnote) /NM (note) /StructParent 5"), window = m.annotate(page, "/Subtype /Popup /Rect [200 300 280 380] /Parent $0", {note});
    note.replaceKey("/Popup", window);
    Object yes = m.annotate(page, "/Subtype /Text /F 30 /Rect [20 350 40 370] /Contents (SECRETyes) /IRT $0", {note});
    Object no = m.annotate(page, "/Subtype /Text /Rect [20 350 40 370] /Contents (SECRETno) /IRT $0 /Popup $1", {yes, m.add("<< /Type /Annot /Subtype /Popup /Rect [0 0 9 9] /Contents (SECRETwindow) >>")});
    note.replaceKey("/IRT", no);  // and round again
    m.annotate(page, "/Subtype /Text /Rect [20 350 40 370] /Contents (SECRETstate) /IRT $0 /State (Accepted) /StateModel (Review)", {note});
    m.annotate(page, "/Subtype /Text /Rect [60 350 80 370] /Contents (stays) /NM (stays) /StructParent 6");
    Object stays = page.getKey("/Annots").getArrayItem(5);
    m.annotate(other, "/Subtype /Text /Rect [60 350 80 370] /Contents (elsewhere) /IRT $0", {note});
    Object tree = m.add("<< /Type /StructTreeRoot >>"), doc = m.add("<< /Type /StructElem /S /Document /P $0 >>", {tree});
    Object about = m.add("<< /Type /StructElem /S /Annot /P $0 /Alt (SECRETalt) /K << /Type /OBJR /Obj $1 >> >>", {doc, note});
    Object shared = m.add("<< /Type /StructElem /S /P /P $0 /K [0 << /Type /OBJR /Obj $1 >>] /Pg $2 >>", {doc, stays, page});
    doc.replaceKey("/K", m.val("[$0 $1]", {about, shared}));
    tree.replaceKey("/K", doc);
    tree.replaceKey("/ParentTree", m.add("<< /Nums [5 $0 6 $1] >>", {about, shared}));
    tree.replaceKey("/IDTree", m.add("<< /Names [(a) $0] >>", {about}));
    m.root.replaceKey("/StructTreeRoot", tree);
    Doc d(m.bytes(form));
    check(d.mark("note").replies == 2 && d.mark("stays").replies == 0, "answers are counted, " + to_string(d.mark("note").replies));
    int answers = 0;
    for (auto &k : d.marks()) answers += k.isReply;
    check(answers >= 2, "answers are listed");
    if (!d.works("a note with answers", {drop("note")})) return;
    check(d.r.replies_removed == 3 && d.ids() == std::vector<std::string>{"stays"}, "its answers go too, " + to_string(d.r.replies_removed));
    // Everything in the file, unpacked.
    auto pdf = openPdf(d.bytes());
    std::string inside;
    for (auto &o : pdf->getAllObjects()) inside += o.isStream() ? o.getDict().unparseResolved() : o.unparseResolved();
    check(count(inside, "SECRET") == 0 && count(d.bytes(), "SECRET") == 0 && inside.find("stays") != std::string::npos && inside.find("elsewhere") != std::string::npos, "nothing of it stays in the file");
    Object top = pdf->getRoot().getKey("/StructTreeRoot");
    check(top.getKey("/K").getKey("/K").getArrayNItems() == 1 && top.getKey("/ParentTree").getKey("/Nums").getArrayNItems() == 2, "the tags are shorter");
    valid("after a removal", d.bytes());
    d.works("a tagged note", {drop("stays")});
    pdf = openPdf(d.bytes());
    top = pdf->getRoot().getKey("/StructTreeRoot").getKey("/K").getKey("/K").getArrayItem(0);
    check(top.getKey("/K").getArrayNItems() == 1 && top.getKey("/K").getArrayItem(0).isInteger(), "its paragraph stays");
  }

  // Windows move along, lose old words and go with their mark, whichever of the two knows about the other.
  for (int turn : {0, 90})
    for (bool knows : {true, false}) {
      Maker w;
      Object page = w.page("/MediaBox [0 0 300 400] /Rotate " + to_string(turn));
      Object note = w.annotate(page, "/Subtype /Text /Rect [20 350 40 370] /Contents (oldwords) /NM (n)"), other = w.annotate(page, "/Subtype /Text /Rect [60 350 80 370] /NM (o)");
      Object window = knows ? w.add("<< /Type /Annot /Subtype /Popup /Rect [150 200 280 300] /Contents (oldwords) >>") : w.annotate(page, "/Subtype /Popup /Rect [150 200 280 300] /Contents (oldwords) /Parent $0", {note});
      if (knows) note.replaceKey("/Popup", window);
      w.annotate(page, "/Subtype /Popup /Rect [10 10 50 50] /Parent $0", {other});
      Doc d(w.bytes());
      auto windows = [&] {
        std::vector<std::string> out;
        auto pdf = openPdf(d.bytes());
        for (auto &o : pdf->getAllObjects())
          if (o.isDictionary() && o.getKey("/Subtype").isNameAndEquals("/Popup")) out.push_back(o.getKey("/Rect").unparse() + (o.hasKey("/Contents") ? "!" : ""));
        std::sort(out.begin(), out.end());
        return out;
      };
      M k(QC_MARK_NOTE, "n", d.mark("n").points);
      k.points[0].x += 15, k.points[0].y += 10;
      d.works("a note with a window", {change(k, QC_MARK_SHAPE)});
      const std::string beside = "[ 10 10 50 50 ]", went = turn ? "[ 160 215 290 315 ]" : "[ 165 190 295 290 ]";
      check(windows() == std::vector<std::string>{beside, went + "!"}, "its window moves along: " + windows().back());
      (turn ? k.points[0].y : k.points[0].x) += 100;
      d.works("far away", {change(k, QC_MARK_SHAPE)});
      check(windows().back() == (turn ? "[ 170 215 300 315 ]!" : "[ 170 190 300 290 ]!"), "but not off the page: " + windows().back());
      d.works("new words", {change(k.says("new"), QC_MARK_TEXT)});
      check(windows().back().back() == ']' && d.bytes().find("oldwords") == std::string::npos, "no old words in the window");
      d.works("removed with its window", {drop("n")});
      check(windows() == std::vector<std::string>{beside} && d.ids() == std::vector<std::string>{"o"}, "the window goes with its note");
      d.works("moved and removed at once", {change(M(QC_MARK_NOTE, "o", {{100, 100}}), QC_MARK_SHAPE), drop("o")});
      check(windows().empty() && d.marks().empty(), "nothing is left");
    }

  // One list for two pages, and one mark on two pages.
  Maker s;
  Object a = s.page(), b = s.page(), c = s.page();
  Object both = s.add("<< /Type /Annot /Subtype /Circle /Rect [100 100 140 140] /C [1 0 0] /NM (both) >>"), list = s.add("[$0 $1]", {both, s.add("<< /Type /Annot /Subtype /Square /Rect [200 100 240 140] /C [1 0 0] /NM (listed) >>")});
  a.replaceKey("/Annots", list), b.replaceKey("/Annots", list);
  c.replaceKey("/Annots", s.val("[$0 $0]", {both}));
  Doc shared(s.bytes());
  check(!shared.mark("both").move && shared.mark("both").del && !shared.mark("listed").recolor && shared.marks(2).size() == 1, "marks on several pages can only be removed");
  shared.refuses("shared", {change(M(QC_MARK_ELLIPSE, "both", {}, 0x0000FF), QC_MARK_COLOR)}, QC_ERR_REFUSED, 0);
  shared.works("added to one page", {add(M(QC_MARK_NOTE, "mine", {{20, 20}}))});
  check(shared.marks(0).size() == 3 && shared.marks(1).size() == 2, "the other page doesn't get it");
  shared.works("removed from one page", {drop("both", 1), drop("both", 2)});
  check(shared.marks(0).size() == 3 && shared.marks(1).size() == 1 && shared.marks(2).empty(), "the other page keeps it");
  shared.works("removed from the last page", {drop("both", 0)});
  check(shared.bytes().find("(both)") == std::string::npos, "now it is gone");
  // Listed twice on one page.
  Maker d2;
  Object twice = d2.page();
  Object circle = d2.add("<< /Type /Annot /Subtype /Circle /Rect [100 100 140 140] /C [1 0 0] /NM (c) >>");
  twice.replaceKey("/Annots", d2.val("[$0 $0 $1 $0]", {circle, d2.add("<< /Type /Annot /Subtype /Circle /Rect [10 10 40 40] /C [1 0 0] /NM (d) >>")}));
  Doc repeated(d2.bytes());
  repeated.works("a mark that is listed twice", {change(M(QC_MARK_ELLIPSE, "c", {}, 0x0000FF), QC_MARK_COLOR)});
  check(repeated.ids() == std::vector<std::string>{"c", "d"} && openPdf(repeated.bytes())->getAllPages()[0].getKey("/Annots").getArrayNItems() == 2, "is listed once then");
  // An indirect list of one page.
  Maker i;
  i.page().replaceKey("/Annots", i.add("[]"));
  Doc indirect(i.bytes());
  indirect.works("an empty list", {add(M(QC_MARK_NOTE, "n", {{20, 20}}))});
}

static void showing() {
  Maker m;
  Object page = m.page();
  Object field = m.annotate(page, "/Subtype /Widget /F 4 /FT /Tx /T (name) /Rect [200 20 280 60] /AP << /N $0 >>", {m.form("0 0.5 0 rg 0 0 80 40 re f", "/BBox [0 0 80 40]")});
  m.root.replaceKey("/AcroForm", m.val("<< /Fields [$0] >>", {field}));
  for (bool withForm : {true, false}) {
    Doc doc(withForm ? m.bytes() : plain());
    const auto before = doc.draw();
    if (withForm) check(alike(before.at(240, 360), 0x008000), "the field shows");
    if (!doc.works("on a page with a form", {add(M(QC_MARK_RECTANGLE, "under", {{190, 330}, {290, 390}}, 0xFF0000, 30)), add(M(QC_MARK_HIGHLIGHT, "h", quad(20, 20, 120, 50), 0xFFFF00)), add(M(QC_MARK_INK, "i", wave(20, 100)))})) continue;
    const auto with = doc.draw();
    if (withForm) check(alike(with.at(240, 360), 0x008000) && alike(with.at(195, 340), 0xFF0000), "fields lie on top of marks");
    const char *ids[] = {"under", "h", "i", "nobody"};
    check(qc_marks_hide(doc.d, 0, ids, 4) == QC_OK && doc.draw().px == before.px, "all are hidden");
    check(qc_marks_hide(doc.d, 0, ids + 1, 1) == QC_OK && doc.draw().px != before.px && doc.draw().px != with.px && !alike(doc.draw().at(118, 48), 0xFFFF00), "one is hidden");
    check(qc_marks_hide(doc.d, 0, nullptr, 0) == QC_OK && doc.draw().px == with.px, "none is hidden");
    qc_marks_hide(doc.d, 0, ids, 2);
    doc.works("with hidden ones", {add(M(QC_MARK_NOTE, "n", {{100, 200}}))});
    check(alike(doc.draw().at(195, 340), 0xFF0000) == true, "a change shows them again");
    // One alone.
    const Info h = doc.mark("h");
    const int w = int((h.bounds.x1 - h.bounds.x0) * 2), t = int((h.bounds.y1 - h.bounds.y0) * 2);
    std::vector<uint8_t> px(size_t(w) * size_t(t) * 4, 77);
    check(qc_mark_draw(doc.d, 0, "h", px.data(), w, t, w * 4) == QC_OK, "one alone is drawn");
    const uint8_t *middle = &px[(size_t(t / 2) * size_t(w) + size_t(w / 2)) * 4];
    check(middle[0] == 0 && middle[1] == 255 && middle[2] == 255 && middle[3] == 255 && px[3] < 60, "in its colour, on nothing");
    doc.works("half", {add(M(QC_MARK_INK, "half", {{50, 300}, {150, 300}}, 0xFF0000, 20).opacity(0.5))});
    px.assign(size_t(122) * 22 * 4, 0);
    check(qc_mark_draw(doc.d, 0, "half", px.data(), 122, 22, 122 * 4) == QC_OK, "one that shines through");
    middle = &px[(11 * 122 + 61) * 4];
    check(std::abs(middle[2] - 128) < 3 && std::abs(middle[3] - 128) < 3 && middle[0] == 0, "is premultiplied, " + to_string(middle[2]) + " " + to_string(middle[3]));
    check(qc_mark_draw(doc.d, 0, "nobody", px.data(), 10, 10, 40) == QC_ERR_ARGUMENT, "nobody can't be drawn");
  }
}

struct Lock {
  bool marks = true, other = false;
  int revision = 6;
};
static std::string locked(const std::string &bytes, Lock l, const char *user = "") {
  auto pdf = openPdf(bytes);
  QPDFWriter w(*pdf);
  w.setOutputMemory();
  if (l.revision == 6) w.setR6EncryptionParameters(user, "owner", true, true, false, l.marks, false, l.other, qpdf_r3p_full, true);
  else if (l.revision == 4) w.setR4EncryptionParametersInsecure(user, "owner", true, true, false, l.marks, false, l.other, qpdf_r3p_full, true, true);
  else w.setR3EncryptionParametersInsecure(user, "owner", true, true, false, l.marks, false, l.other, qpdf_r3p_full);
  w.write();
  auto b = w.getBufferSharedPointer();
  return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
}

static void protection() {
  Maker m;
  Object page = m.page();
  m.annotate(page, "/Subtype /Text /Rect [60 350 80 370] /Contents (theirs) /NM (theirs)");
  m.annotate(page, "/Subtype /Link /Rect [0 0 20 20] /A << /S /URI /URI (https://example.com) >>");
  const std::string base = m.bytes();
  for (int revision : {3, 4, 6}) {
    const std::string what = "revision " + to_string(revision), only = locked(base, {true, false, revision});
    Doc doc(only);
    qc_doc_info info;
    qc_doc_get_info(doc.d, &info);
    qc_marks_permissions p;
    check(!info.can_edit && qc_marks_examine(doc.d, &p) == QC_OK && p.can_mark && p.signature == QC_MARKS_UNSIGNED && !p.message[0], what + ": only marks are allowed");
    if (!doc.works(what, {add(M(QC_MARK_INK, "i", wave(20, 100))), drop("theirs")})) continue;
    Doc twin(only);
    twin.works(what, {add(M(QC_MARK_INK, "i", wave(20, 100))), drop("theirs")});
    check(twin.bytes() == doc.bytes(), what + ": the same changes give the same file");
    qc_doc_get_info(doc.d, &info);
    check(info.is_encrypted && !info.can_edit, what + ": stays protected");
    valid(what, doc.bytes());
    // An earlier state from a file, as the app's undo does it.
    spill(gDir / "earlier.pdf", only);
    spill(gDir / "later.pdf", doc.bytes());
    check(qc_doc_replace(doc.d, (gDir / "earlier.pdf").c_str()) == QC_OK && doc.ids() == std::vector<std::string>{"theirs"}, what + ": goes back, " + qc_doc_last_error(doc.d));
    check(qc_doc_replace(doc.d, (gDir / "later.pdf").c_str()) == QC_OK && doc.ids() == std::vector<std::string>{"i"}, what + ": and forth");
    auto refused = [&](const std::string &why, const std::string &bytes) {
      spill(gDir / "wrong.pdf", bytes);
      check(qc_doc_replace(doc.d, (gDir / "wrong.pdf").c_str()) == QC_ERR_REFUSED && doc.ids() == std::vector<std::string>{"i"}, what + ": " + why + " is refused");
    };
    refused("without protection", base);
    refused("with other rights", locked(base, {true, true, revision}));
    auto pdf = openPdf(base);
    Object(pdf->getAllPages()[0]).replaceKey("/Contents", pdf->newStream("0 0 1 rg 0 0 50 50 re f"));
    refused("other contents", locked(write(*pdf, Form::Table), {true, false, revision}));
    pdf = openPdf(base);
    Object(pdf->getAllPages()[0]).getKey("/Annots").eraseItem(1);
    refused("a missing link", locked(write(*pdf, Form::Table), {true, false, revision}));
    pdf = openPdf(base);
    pdf->getRoot().replaceKey("/Lang", Object::newString("x"));
    refused("another catalogue", locked(write(*pdf, Form::Table), {true, false, revision}));

    Doc none(locked(base, {false, false, revision}));
    check(qc_marks_examine(none.d, &p) == QC_OK && !p.can_mark && p.message[0] && !none.mark("theirs").move, what + ": marks are forbidden");
    none.refuses(what, {add(M(QC_MARK_NOTE, "n", {{20, 20}}))}, QC_ERR_PERMISSION);
    spill(gDir / "none.pdf", locked(base, {false, false, revision}));
    check(qc_doc_replace(none.d, (gDir / "none.pdf").c_str()) == QC_ERR_REFUSED, what + ": and so is another state");
    Doc owner(locked(base, {false, false, revision}), "owner");
    owner.works(what + ", owner", {add(M(QC_MARK_NOTE, "n", {{20, 20}}).says("secret words"))});
    check(owner.bytes().find("secret words") == std::string::npos, what + ": new words are encrypted too");
    Doc user(locked(base, {true, false, revision}, "user"), "user");
    user.works(what + ", with a password", {add(M(QC_MARK_NOTE, "n", {{20, 20}}).says("secret words"))});
  }
  spill(gDir / "view.pdf", base);
  qc_doc *view = nullptr;
  qc_marks_permissions p;
  qc_marks_result r;
  check(qc_doc_open_to_view((gDir / "view.pdf").c_str(), nullptr, 1, &view) == QC_OK && qc_marks_examine(view, &p) == QC_OK && !p.can_mark && p.message[0], "a file that is only viewed can't be marked");
  M n(QC_MARK_NOTE, "n", {{20, 20}});
  const qc_mark_change c{QC_MARK_ADD, 0, 0, n.get()};
  check(qc_marks_apply(view, &c, 1, 0, &r) == QC_ERR_REFUSED, "a file that is only viewed can't be changed");
  qc_marks *list = nullptr;
  check(qc_marks_open(view, 0, &list) == QC_ERR_REFUSED, "its marks can't be read");
  qc_doc_free(view);
}

static std::string signedFile(const std::string &reference, Form form, const std::string &perms = "/DocMDP", const std::function<void(Maker &)> &more = {}) {
  Maker m;
  Object page = m.page();
  m.annotate(page, "/Subtype /Text /Rect [60 350 80 370] /Contents (signed words) /NM (theirs)");
  if (more) more(m);
  Object value = blank(m.pdf, reference);
  if (perms == "/UR3") {
    m.root.replaceKey("/Perms", m.val("<< /UR3 $0 >>", {value}));
  } else {
    Object f = m.annotate(page, "/Subtype /Widget /FT /Sig /T (Signature) /F 132 /Rect [0 0 0 0] /V $0", {value});
    m.root.replaceKey("/AcroForm", m.val("<< /Fields [$0] /SigFlags 3 >>", {f}));
    if (!perms.empty() && !reference.empty()) m.root.replaceKey("/Perms", m.val("<< " + perms + " $0 >>", {value}));
  }
  return sign(m.bytes(form), gDir);
}

static void signatures() {
  const std::vector<Change> script = {add(M(QC_MARK_HIGHLIGHT, "h", quad(20, 100, 200, 120), 0xFFFF00)), change(M(QC_MARK_NOTE, "theirs", {}).says("other words"), QC_MARK_TEXT)};
  for (Form f : {Form::Table, Form::Stream})
    for (auto &[name, reference, perms] : std::initializer_list<std::tuple<std::string, std::string, std::string>>{
             {"approval", "", ""}, {"certified 3", certification("/P 3"), "/DocMDP"}, {"certified 2", certification("/P 2"), "/DocMDP"}, {"certified", certification(""), "/DocMDP"},
             {"certified 1", certification("/P 1"), "/DocMDP"},
             {"rights", "/Reference [<< /TransformMethod /UR3 /TransformParams << /Annots [/Create /Delete /Modify] /V /2.2 >> >>]", "/UR3"},
             {"other rights", "/Reference [<< /TransformMethod /UR3 /TransformParams << /Form [/FillIn] /V /2.2 >> >>]", "/UR3"}}) {
      const std::string before = signedFile(reference, f, perms);
      const bool keeps = name == "approval" || name == "certified 3" || name == "rights";
      Doc doc(before);
      qc_marks_permissions p;
      qc_marks_examine(doc.d, &p);
      check(p.can_mark && p.signature == (keeps ? QC_MARKS_KEEPS_SIGNATURE : QC_MARKS_BREAKS_SIGNATURE) && (p.message[0] != 0) == !keeps, name + ": " + p.message);
      if (!keeps) {
        doc.refuses(name, script, QC_ERR_NEEDS_CONSENT, -1);
        check(strstr(doc.r.message, name == "other rights" ? "rights" : name == "certified 1" ? "no changes" : "form") != nullptr, name + " says why: " + doc.r.message);
        check(doc.r.signature == QC_MARKS_BREAKS_SIGNATURE, name + ": would break");
        if (!doc.works(name + ", with consent", script, QC_ALLOW_BREAK_SIGNATURE)) continue;
        check(doc.r.signature == QC_MARKS_BREAKS_SIGNATURE && doc.bytes().find("signed words") == std::string::npos, name + " was written anew");
        doc.works(name + ", once broken", {add(M(QC_MARK_NOTE, "n", {{20, 20}}))});
        check(doc.r.signature == QC_MARKS_UNSIGNED, name + ": nobody is asked twice");
        continue;
      }
      if (!doc.works(name, script)) continue;
      check(doc.r.signature == QC_MARKS_KEEPS_SIGNATURE && strstr(doc.r.message, "stays inside the file"), name + " says that the old words stay");
      std::string now = doc.bytes();
      check(now.compare(0, before.size(), before) == 0 && (f == Form::Stream || now.find("signed words") != std::string::npos), name + ": the original is the beginning");
      if (perms != "/UR3") check(isValid(now, gDir), name + ": the signature stays valid");
      valid(name, now);
      doc.works(name + ", again", {drop("theirs"), change(M(QC_MARK_HIGHLIGHT, "h", {}, 0x00FFFF), QC_MARK_COLOR), add(M(QC_MARK_STAMP, "s", quad(50, 200, 100, 250)).picture(jpeg(30, 30)))});
      check(doc.bytes().compare(0, now.size(), now) == 0 && doc.ids() == std::vector<std::string>{"h", "s"}, name + ": a second time");
      if (perms != "/UR3") check(isValid(doc.bytes(), gDir), name + ": and is still valid");
      doc.works(name + ", only new", {add(M(QC_MARK_NOTE, "n", {{20, 20}}))});
      check(!doc.r.message[0], name + ": nothing to say about new marks");
      valid(name + ", again", doc.bytes());
    }
  // Signed and encrypted: allowed, but not possible.
  {
    auto pdf = openPdf(signedFile("", Form::Table));
    Maker m;
    m.page();
    Object value = blank(m.pdf, "");
    m.root.replaceKey("/AcroForm", m.val("<< /Fields [$0] >>", {m.add("<< /FT /Sig /T (S) /V $0 >>", {value})}));
    const std::string both = sign(locked(m.bytes(), {true, true}), gDir);
    Doc doc(both);
    doc.refuses("signed and encrypted", script.size() ? std::vector<Change>{add(M(QC_MARK_NOTE, "n", {{20, 20}}))} : script, QC_ERR_NEEDS_CONSENT, -1);
    check(strstr(doc.r.message, "encrypted") != nullptr, std::string("says that it is encrypted: ") + doc.r.message);
    doc.works("signed and encrypted, with consent", {add(M(QC_MARK_NOTE, "n", {{20, 20}}))}, QC_ALLOW_BREAK_SIGNATURE);
  }
  // Tags are cut behind a signature too.
  const std::string tagged = signedFile("", Form::Table, "", [](Maker &m) {
    Object note = m.annotate(m.pages[0], "/Subtype /Text /Rect [90 350 110 370] /Contents (tagged) /NM (tagged) /StructParent 0");
    Object tree = m.add("<< /Type /StructTreeRoot >>"), e = m.add("<< /S /Annot /P $0 /K [<< /Type /OBJR /Obj $1 >>] >>", {tree, note});
    tree.replaceKey("/K", m.val("[$0]", {e}));
    tree.replaceKey("/ParentTree", m.val("<< /Nums [0 $0] >>", {e}));
    m.root.replaceKey("/StructTreeRoot", tree);
  });
  Doc doc(tagged);
  doc.works("tagged and signed", {drop("tagged")});
  check(isValid(doc.bytes(), gDir) && openPdf(doc.bytes())->getRoot().getKey("/StructTreeRoot").getKey("/K").getArrayNItems() == 0, "tags are cut behind a signature");
}

static void sabotage() {
#ifdef CAN_SABOTAGE
  Maker m;
  Object page = m.page();
  page = m.page();
  m.annotate(page, "/Subtype /Circle /Rect [100 300 140 340] /C [1 0 0] /NM (circle)");
  m.annotate(page, "/Subtype /Link /Rect [0 0 20 20] /A << /S /URI /URI (https://example.com) >>");
  const std::string base = m.bytes(), behind = signedFile("", Form::Table, "", [](Maker &k) { k.annotate(k.pages[0], "/Subtype /Circle /Rect [100 300 140 340] /C [1 0 0] /NM (circle)"); });
  auto last = [](QPDF &pdf) {
    Object p = pdf.getAllPages().back(), list = p.getKey("/Annots");
    return list.getArrayItem(list.getArrayNItems() - 1);
  };
  auto caught = [&](const std::string &what, std::vector<Change> c, const std::function<void(QPDF &)> &damage, bool both = true) {
    for (int k = 0; k < (both ? 2 : 1); k++) {
      for (auto &x : c) x.page = k ? 0 : 1;
      Doc doc(k ? behind : base);
      gSaboteur = {};
      Doc fine(k ? behind : base);
      fine.works(what + ", without damage", c);
      bool done = false;
      gSaboteur = [&](QPDF &pdf) { damage(pdf), done = true; };
      doc.refuses(what, c, QC_ERR_VERIFY);
      gSaboteur = {};
      check(done, what + " was damaged");
      if (getenv("TELL")) printf("%s%s: %s\n", what.c_str(), k ? " (behind)" : "", doc.r.message);
    }
  };
  const std::vector<Change> line = {add(M(QC_MARK_LINE, "x", {{50, 50}, {250, 150}}, 0xFF0000, 3))}, high = {add(M(QC_MARK_HIGHLIGHT, "x", quad(50, 50, 250, 80), 0xFFFF00))};
  const std::vector<Change> ink = {add(M(QC_MARK_INK, "x", wave(20, 200, 80), 0x0000FF, 1))}, note = {add(M(QC_MARK_NOTE, "x", {{50, 50}}, 0xFFD60A).says("words"))};
  auto data = [](Object look) {
    auto b = look.getStreamData();
    return std::string(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
  };
  auto edit = [&](const std::string &from, const std::string &to) {
    return [&, from, to](QPDF &pdf) {
      Object look = last(pdf).getKey("/AP").getKey("/N");
      std::string s = data(look);
      const size_t at = s.find(from);
      if (!check(at != std::string::npos, "the look has " + from)) return;
      s.replace(at, from.size(), to);
      look.replaceStreamData(s, Object::newNull(), Object::newNull());
    };
  };
  caught("no look", line, [&](QPDF &pdf) { last(pdf).removeKey("/AP"); });
  caught("an empty look", line, edit("S\n", "n\n"));
  caught("another colour", line, edit("1 0 0 RG", "1 0.1 0 RG"));
  caught("another width", line, edit("3 w", "2 w"));
  caught("a slightly wider line", line, edit("3 w", "3.7 w"));
  caught("covering instead of marking", high, [&](QPDF &pdf) { last(pdf).getKey("/AP").getKey("/N").getDict().getKey("/Resources").getKey("/ExtGState").getKey("/G").replaceKey("/BM", Object::newName("/Normal")); });
  caught("another opacity", high, [&](QPDF &pdf) { last(pdf).getKey("/AP").getKey("/N").getDict().getKey("/Resources").getKey("/ExtGState").getKey("/G").replaceKey("/ca", Object::newReal("0.9")); });
  caught("cut off", ink, [&](QPDF &pdf) {
    Object look = last(pdf).getKey("/AP").getKey("/N"), box = look.getDict().getKey("/BBox");
    const double x0 = box.getArrayItem(0).getNumericValue(), x1 = box.getArrayItem(2).getNumericValue();
    std::string s = data(look);
    look.replaceStreamData("q " + to_string(x0) + " 0 " + to_string((x1 - x0) * 0.95) + " 900 re W n " + s + " Q", Object::newNull(), Object::newNull());
  });
  caught("a look in another place", line, [&](QPDF &pdf) {
    Object look = last(pdf).getKey("/AP").getKey("/N");
    look.replaceStreamData("q 1 0 0 1 1 0 cm " + data(look) + " Q", Object::newNull(), Object::newNull());
  });
  caught("another rectangle", line, [&](QPDF &pdf) { last(pdf).replaceKey("/Rect", Object::parse("[40 200 240 320]")); });
  caught("other ends", line, [&](QPDF &pdf) { last(pdf).replaceKey("/L", Object::parse("[50 350 250 251]")); });
  caught("other points", ink, [&](QPDF &pdf) { last(pdf).getKey("/InkList").getArrayItem(0).setArrayItem(10, Object::newReal("99.5")); });
  caught("corners around", high, [&](QPDF &pdf) { last(pdf).replaceKey("/QuadPoints", Object::parse("[50 350 250 350 250 320 50 320]")); });
  caught("other words", note, [&](QPDF &pdf) { last(pdf).replaceKey("/Contents", Object::newString("word")); });
  caught("another name", note, [&](QPDF &pdf) { last(pdf).replaceKey("/NM", Object::newString("y")); });
  caught("another kind", note, [&](QPDF &pdf) { last(pdf).replaceKey("/Subtype", Object::newName("/Caret")); });
  caught("hidden", note, [&](QPDF &pdf) { last(pdf).replaceKey("/F", Object::newInteger(6)); });
  caught("added twice", note, [&](QPDF &pdf) { Object(pdf.getAllPages().back()).getKey("/Annots").appendItem(last(pdf)); });
  caught("another one is lost", note, [&](QPDF &pdf) { Object(pdf.getAllPages().back()).getKey("/Annots").eraseItem(0); });
  caught("the order changed", note, [&](QPDF &pdf) {
    Object list = Object(pdf.getAllPages().back()).getKey("/Annots"), first = list.getArrayItem(0);
    list.eraseItem(0);
    list.insertItem(1, first);
  });
  caught("the page changed", note, [&](QPDF &pdf) { Object(pdf.getAllPages().back()).replaceKey("/Rotate", Object::newInteger(90)); });
  caught("other contents", note, [&](QPDF &pdf) { Object(pdf.getAllPages().back()).replaceKey("/Contents", pdf.newStream("0 0 9 9 re f")); });
  caught("another annotation changed", note, [&](QPDF &pdf) { annot(pdf, 0, int(pdf.getAllPages().size()) - 1).replaceKey("/C", Object::parse("[0 1 0]")); }, false);
  caught("another page changed", note, [&](QPDF &pdf) { Object(pdf.getAllPages()[0]).replaceKey("/Tabs", Object::newName("/S")); }, false);
  caught("the catalogue changed", note, [&](QPDF &pdf) { pdf.getRoot().replaceKey("/Lang", Object::newString("x")); }, false);
  const std::vector<Change> gone = {drop("circle")}, moved = {change(M(QC_MARK_ELLIPSE, "circle", {{150, 120}, {189, 159}}), QC_MARK_SHAPE)};
  caught("a removal that removes nothing", gone, [&](QPDF &pdf) {
    Object p = pdf.getAllPages().back();
    p.getKey("/Annots").insertItem(0, pdf.makeIndirectObject(Object::parse("<< /Type /Annot /Subtype /Circle /Rect [100 300 140 340] /C [1 0 0] /NM (circle) >>")));
  });
  caught("too much is removed", gone, [&](QPDF &pdf) { Object(pdf.getAllPages().back()).getKey("/Annots").eraseItem(0); });
  caught("moved, but not there", moved, [&](QPDF &pdf) {
    Object a = annot(pdf, pdf.getAllPages().size() == 1 ? 1 : 0, int(pdf.getAllPages().size()) - 1);
    a.replaceKey("/Rect", Object::parse("[151 241 190 281]"));
  });
  const std::vector<Change> picture = {add(M(QC_MARK_STAMP, "x", quad(50, 50, 150, 150)).picture(rgba(40, 40, [](int x, int y) { return uint32_t(x * 6) << 24 | uint32_t(y * 6) << 16 | 0x80FF; }), 40, 40))};
  caught("a picture upside down", picture, [&](QPDF &pdf) {
    Object look = last(pdf).getKey("/AP").getKey("/N");
    look.replaceStreamData("/G gs q 100 0 0 -100 0 100 cm /Im Do Q", Object::newNull(), Object::newNull());
  });
  caught("another picture", picture, [&](QPDF &pdf) {
    Object image = last(pdf).getKey("/AP").getKey("/N").getDict().getKey("/Resources").getKey("/XObject").getKey("/Im");
    image.replaceStreamData(std::string(4800, '\x80'), Object::newNull(), Object::newNull());
  });
  // Small things that somebody would see.
  auto inner = [&](QPDF &pdf) {
    Object look = last(pdf).getKey("/AP").getKey("/N"), forms = look.getDict().getKey("/Resources").getKey("/XObject");
    return forms.isDictionary() && forms.hasKey("/X") ? forms.getKey("/X") : look;
  };
  auto put = [](Object look, const std::string &s) { look.replaceStreamData(s, Object::newNull(), Object::newNull()); };
  auto placed = [&](const std::string &matrix) { return [&, matrix](QPDF &pdf) { put(inner(pdf), "q " + matrix + " cm " + data(inner(pdf)) + " Q"); }; };
  auto dimmed = [&](const char *opacity) {
    return [&, opacity](QPDF &pdf) {
      Object state = last(pdf).getKey("/AP").getKey("/N").getDict().getKey("/Resources").getKey("/ExtGState").getKey("/G");
      for (const char *key : {"/CA", "/ca"}) state.replaceKey(key, Object::newReal(opacity));
    };
  };
  // Takes out what stands between the beginning of a line and the next one, counted from the end.
  auto without = [&](const std::string &ending, int lines) {
    return [&, ending, lines](QPDF &pdf) {
      std::string s = data(inner(pdf));
      size_t to = s.rfind(ending), from = to;
      if (!check(to != std::string::npos, "the look has " + ending)) return;
      for (int i = 0; i < lines; i++) from = s.rfind('\n', from - 1);
      put(inner(pdf), s.erase(from, to - from));
    };
  };
  const std::vector<Change> thin = {add(M(QC_MARK_ARROW, "x", {{40, 60}, {200, 130}}, 0xE03020, 1))}, fine = {add(M(QC_MARK_INK, "x", wave(30, 120), 0x1F4FD8, 1))};
  Points dotted = wave(30, 120);
  dotted.push_back({200, 130});
  caught("half the head of a thin arrow", thin, without("\nS\n", 1));
  caught("a thin line that is a tenth too thin", fine, edit("1 w", "0.9 w"));
  caught("a thin line that is a tenth too wide", fine, edit("1 w", "1.1 w"));
  caught("a thin line that is too pale", fine, dimmed("0.9"));
  caught("a thin line half a point away", fine, placed("1 0 0 1 0 0.5"));
  caught("a missing dot", {add(M(QC_MARK_INK, "x", dotted, 0x1F4FD8, 1).strokes({40, 1}))}, without("\nS\n", 2));
  caught("red for green", fine, edit("0.12157 0.30981 0.84706", "0.30981 0.12157 0.84706"));
  caught("a note without its last line", note, without("\nS\n", 2));
  caught("a smaller rectangle", {add(M(QC_MARK_RECTANGLE, "x", {{40, 60}, {200, 130}}, 0xE03020, 2))}, placed("0.99383 0 0 0.9863 0.99 1.5"));
  Points rows = quad(30, 42, 190, 56);
  for (auto &p : quad(30, 60, 120, 74)) rows.push_back(p);
  const std::vector<Change> passage = {add(M(QC_MARK_HIGHLIGHT, "x", rows, 0xFFE14D))}, block = {add(M(QC_MARK_HIGHLIGHT, "x", quad(30, 42, 190, 56), 0xFFE14D))};
  caught("a highlight half a point too low", passage, placed("1 0 0 1 0 -0.5"));
  caught("a single highlight half a point too low", block, placed("1 0 0 1 0 -0.5"));
  caught("a marker that is half a point away", {add(M(QC_MARK_INK, "x", wave(30, 120), 0xFF961E, 14).opacity(0.6).multiply())}, placed("1 0 0 1 0.5 0"));
  // Together with something thin, for which the page is looked at from nearer.
  caught("a highlight that is too low beside a thin line", {add(M(QC_MARK_LINE, "thin", {{20, 300}, {250, 310}}, 0, 0.4)), passage[0]}, placed("1 0 0 1 0 -1"));
  auto framed = [](int x, int y) { return x < 6 || y < 6 || x >= 114 || y >= 74 ? 0x201040FFu : x < 60 ? 0xE63C28FFu : 0x28AA46FFu; };
  const std::vector<Change> photo = {add(M(QC_MARK_STAMP, "x", quad(60, 60, 180, 140)).picture(rgba(120, 80, framed), 120, 80))};
  caught("a picture beside its place", photo, placed("1 0 0 1 1 0"));
  caught("a picture without its rim", photo, [&](QPDF &pdf) { put(inner(pdf), "q 0 0 118 80 re W n " + data(inner(pdf)) + " Q"); });
  caught("a picture in a mirror", photo, placed("-1 0 0 1 120 0"));
  caught("a pale picture", photo, dimmed("0.9"));
  caught("a stamp upside down", {add(M(QC_MARK_STAMP, "x", quad(60, 60, 160, 110), 0x102080).shape(triangle(), 20, 10))}, placed("1 0 0 -1 0 50"));
  // What belongs to others.
  caught("other words in another annotation", note, [&](QPDF &pdf) { annot(pdf, 0, int(pdf.getAllPages().size()) - 1).replaceKey("/Contents", Object::newString("x")); }, false);
  caught("an annotation of another page is lost", note, [&](QPDF &pdf) { Object(pdf.getAllPages()[0]).replaceKey("/Annots", Object::newArray()); }, false);
  caught("something is drawn on another page", note, [&](QPDF &pdf) { Object(pdf.getAllPages()[0]).replaceKey("/Contents", pdf.newStream("0 0 9 9 re f")); }, false);

  // Bytes, not objects.
  for (bool isBehind : {false, true}) {
    Doc doc(isBehind ? behind : base);
    std::vector<Change> c = note;
    c[0].page = isBehind ? 0 : 1;
    gSpoiler = [&](std::string &s) { s[s.find(" obj") + 30] ^= 1; };
    const std::string before = doc.bytes();
    const qc_status s = doc.apply(c);
    gSpoiler = {};
    check(s != QC_OK && doc.bytes() == before, std::string("a changed byte is noticed: ") + doc.r.message);
    gSpoiler = [](std::string &s) { s.resize(s.size() - s.size() / 4); };
    check(doc.apply(c) == QC_ERR_VERIFY && doc.bytes() == before, std::string("half a file is noticed: ") + doc.r.message);
    gSpoiler = {};
  }
#endif
}

// Dense scribbles over each other and over everything a page can have. None of them may be refused.
static int gSeed = 0;
static void scribbles() {
#ifdef __SANITIZE_ADDRESS__
  constexpr int kMarks = 300;
#else
  constexpr int kMarks = 4000;
#endif
  Maker ground;
  Object page = ground.page("/MediaBox [0 0 240 240]"), photo = ground.pdf.newStream(jpeg(96, 96));
  photo.replaceDict(ground.val("<< /Type /XObject /Subtype /Image /Width 96 /Height 96 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode >>"));
  page.getKey("/Resources").replaceKey("/XObject", ground.val("<< /Im $0 >>", {photo}));
  Objects contents{page.getKey("/Contents"), ground.pdf.newStream(" q 90 0 0 90 130 130 cm /Im Do Q 0.05 0.05 0.1 rg 10 10 100 90 re f 0.9 g BT /F1 9 Tf 15 50 Td (light words on a dark ground) Tj ET 0 0.3 0.6 rg 120 20 60 60 re f")};
  page.replaceKey("/Contents", Object::newArray(contents));
  const std::string base = ground.bytes();
  int refused = 0, made = 0;
  std::map<int, int> byKind;
  // The one that was reported: a stroke that is there twice, on top of itself.
  {
    Doc doc(plain());
    const Points line{{200, 320}, {230, 330}};
    Points twice = line;
    twice.insert(twice.end(), line.begin(), line.end());
    doc.works("a stroke", {add(M(QC_MARK_INK, "a", line, 0x000000, 2))});
    doc.works("the same stroke twice", {add(M(QC_MARK_INK, "b", twice, 0x000000, 2).strokes({2, 2}))});
  }
  // Lines that end close to each other, each of which is seen in a window that the other one only just touches.
  for (double gap = 2; gap < 7; gap += 0.1) {
    Points rows;
    for (auto &p : quad(40 + gap, 60, 120, 73)) rows.push_back(p);
    for (auto &p : quad(130, 60, 200, 73)) rows.push_back(p);
    Doc doc(plain());
    doc.works("neighbours " + to_string(gap), {add(M(QC_MARK_UNDERLINE, "a", quad(0, 60, 40, 73), 0xC01060, 1.06)), add(M(QC_MARK_STRIKEOUT, "b", rows, 0x1F4FD8, 1.06))});
  }
  // Sharp edges in pictures that are turned.
  for (double turn = 0.1; turn < 6.3; turn += 0.31)
    for (double size : {30, 75, 140}) {
      const double c = std::cos(turn), s = std::sin(turn), h = size * 0.7;
      Doc doc(plain());
      doc.works("a picture turned by " + to_string(turn), {add(M(QC_MARK_STAMP, "a", {{150, 200}, {150 + size * c, 200 + size * s}, {150 + size * c - h * s, 200 + size * s + h * c}, {150 - h * s, 200 + h * c}})
                                                                   .picture(rgba(120, 80, [](int x, int y) { return x < 8 || y < 8 || x >= 112 || y >= 72 ? 0x1E143CFFu : x < 60 ? 0xE63C2800u : 0x28AA4680u; }), 120, 80))});
    }
  // A page full of handwriting in one mark, whose narrow bends are drawn piece by piece.
  {
    Points notes;
    for (int row = 0; row < 20; row++)
      for (int i = 0; i < 200; i++) notes.push_back({20 + i * 1.2, 20.0 + row * 17 + 6 * std::sin(i * 0.9 + row)});
    Doc doc(plain());
    const auto start = std::chrono::steady_clock::now();
    doc.works("handwriting", {add(M(QC_MARK_INK, "a", notes, 0x1F4FD8, 1.2).strokes(std::vector<int>(20, 200)))});
    const double seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
    printf("  4000 points of handwriting: %.2f s\n", seconds);
#ifndef __SANITIZE_ADDRESS__
    check(seconds < 8, "handwriting is checked in a reasonable time");
#endif
  }
  for (int seed = gSeed; made < kMarks; seed++) {
    std::mt19937 random{unsigned(seed)};
    auto real = [&](double a, double b) { return std::uniform_real_distribution<double>(a, b)(random); };
    auto any = [&](int n) { return int(random() % unsigned(n)); };
    Doc doc(base);
    for (int i = 0; i < 40 && made < kMarks;) {
      std::vector<Change> list;
      for (int k = 1 + any(3); k > 0; k--, i++, made++) {
        const double x = real(5, 200), y = real(5, 200), size = real(4, 90), width = any(4) ? real(0.3, 6) : real(6, 25);
        const auto kind = any(2) ? QC_MARK_INK : qc_mark_kind(1 + any(11));
        const uint32_t color = any(3) ? random() & 0xFFFFFF : any(2) ? 0 : 0xFFE14D;
        Points p;
        std::vector<int> lengths;
        switch (kind) {
          case QC_MARK_INK:
            for (int strokes = 1 + any(4); strokes > 0; strokes--) {
              if (!p.empty() && any(4) == 0) {  // the last one again
                const size_t n = size_t(lengths.back());
                const Points again(p.end() - long(n), p.end());
                p.insert(p.end(), again.begin(), again.end());
                lengths.push_back(int(n));
                continue;
              }
              const int n = 1 + any(any(2) ? 6 : 60), style = any(3);
              double u = x + real(0, size), v = y + real(0, size), a = real(0, 6);
              for (int j = 0; j < n; j++) {
                if (style == 0) u = x + real(0, size), v = y + real(0, size);                      // wild
                else if (style == 1) u = x + (j % 2 ? size : 0) + real(-1, 1), v = y + j * 0.7;    // to and fro
                else a += real(-0.6, 0.6), u += 2 * std::cos(a), v += 2 * std::sin(a);            // curls
                p.push_back(any(3) ? qc_point{u, v} : qc_point{std::round(u * 3) / 3, std::round(v * 3) / 3});
              }
              lengths.push_back(n);
            }
            break;
          case QC_MARK_LINE: case QC_MARK_ARROW: case QC_MARK_RECTANGLE: case QC_MARK_ELLIPSE: p = {{x, y}, {x + real(1, size), y + real(-size, size)}}; break;
          case QC_MARK_NOTE: p = {{x, y}}; break;
          case QC_MARK_STAMP: {
            const double turn = any(2) ? 0 : real(0, 6.3), c = std::cos(turn), s = std::sin(turn), h = size * real(0.3, 1);
            p = {{x, y}, {x + size * c, y + size * s}, {x + size * c - h * s, y + size * s + h * c}, {x - h * s, y + h * c}};
            break;
          }
          default:
            for (int rows = 1 + any(4), r = 0; r < rows; r++)
              for (auto &q : quad(x, y + r * real(5, 12), x + size, y + r * 9 + real(8, 16) + r * 3)) p.push_back(q);
        }
        M m(kind, "m" + to_string(i), p, color, width);
        if (kind == QC_MARK_INK) m.lengths = lengths;
        if (any(2)) m.opacity(real(0.1, 1));
        if (any(3) == 0) m.multiply();
        if (kind == QC_MARK_STAMP) any(2) ? m.shape(triangle(), 20, 10) : m.picture(rgba(40, 40, [&](int u, int v) { return uint32_t(u * 6) << 24 | uint32_t(v * 6) << 16 | 0x6000 | uint32_t(255 - u * 3); }), 40, 40);
        byKind[kind]++;
        list.push_back(add(m));
      }
      if (doc.apply(list) == QC_OK) continue;
      if (doc.r.status == QC_ERR_REFUSED && strstr(doc.r.message, "outside the page")) continue;  // rightly
      refused++;
      const std::string name = "refused-" + to_string(seed) + "-" + to_string(i) + ".pdf";
      if (refused <= 20) printf("  %d/%d, kind %d width %.2f opacity %.2f multiply %d: %s\n", seed, i, list[0].mark.m.kind, list[0].mark.m.width, list[0].mark.m.opacity, list[0].mark.m.multiply, doc.r.message);
      spill(gDir / name, doc.bytes());
      break;
    }
  }
  check(refused == 0, to_string(refused) + " were refused");
  printf("  %d marks of %zu kinds, %d refused\n", made, byKind.size(), refused);
}

static void smoothing() {
  std::mt19937 random(7);
  std::uniform_real_distribution<double> step(-1, 1);
  std::vector<qc::Point> p{{100, 100}};
  double dx = 1, dy = 0;
  for (int i = 1; i < 4000; i++) {
    dx += 0.4 * step(random), dy += 0.4 * step(random);
    const double l = std::hypot(dx, dy) + 0.1;
    dx /= l, dy /= l;
    const double far = 0.3 + 3 * std::fabs(step(random));
    p.push_back({p.back().x + dx * far, p.back().y + dy * far});
  }
  auto smooth = [&](size_t n) {
    qc::Path out;
    qc::smoothStroke(p.data(), n, out);
    return out;
  };
  auto same = [](const qc_ink_step &a, const qc_ink_step &b) { return memcmp(a.x, b.x, sizeof a.x) == 0 && memcmp(a.y, b.y, sizeof a.y) == 0 && a.verb == b.verb; };
  check(smooth(0).empty() && smooth(1).size() == 2 && smooth(2).size() == 2 && smooth(2)[1].verb == QC_INK_LINE, "no point, a dot, a line");
  bool passes = true, settled = true, calm = true;
  for (size_t n = 3; n < 400; n++) {
    const auto a = smooth(n), b = smooth(n + 1);
    for (size_t i = 0; i + 2 < a.size(); i++) settled = settled && same(a[i], b[i]);
  }
  // The ends of the pieces, without the places where a new line begins.
  auto ends = [](const qc::Path &path) {
    std::vector<qc::Point> out;
    for (size_t i = 0; i < path.size(); i++)
      if (const int k = qc::pointsOf(path[i].verb) - 1; i == 0 || path[i].verb != QC_INK_MOVE) out.push_back({path[i].x[k], path[i].y[k]});
    return out;
  };
  const auto all = smooth(p.size());
  const auto through = ends(all);
  passes = through.size() == p.size() && through[0].x == p[0].x && through.back().x == p.back().x;
  for (size_t i = 0; passes && i < p.size(); i++) passes = through[i].x == p[i].x && through[i].y == p[i].y;
  for (size_t i = 1, k = 1; i < all.size(); i++) {
    if (all[i].verb == QC_INK_MOVE) continue;
    // Centripetal curves never stray far from the chord.
    calm = calm && std::hypot(all[i].x[0] - through[k - 1].x, all[i].y[0] - through[k - 1].y) < 1.2 * qc::distance(through[k - 1], through[k]);
    k++;
  }
  check(passes, "the line goes through the points, with one curve for each");
  // What the app relies on while a stroke is drawn: a curve depends on no more than a few points around it.
  bool isLocal = true;
  for (size_t at = 100; at < 3000; at += 97) {
    qc::Path part;
    qc::smoothStroke(&p[at - 6], 60, part);
    // The curve that ends at point `at`, in both.
    auto curveAt = [&](const qc::Path &path, size_t n) {
      size_t seen = 0;
      for (size_t i = 1; i < path.size(); i++)
        if (path[i].verb != QC_INK_MOVE && ++seen == n) return path[i];
      return path[0];
    };
    for (size_t j = 0; j < 40; j++) isLocal = isLocal && same(curveAt(all, at + j), curveAt(part, 6 + j));
  }
  check(isLocal, "a curve depends on the points around it only");
  qc::Path hairpin;
  const std::vector<qc::Point> back{{0, 0}, {5, 0}, {10, 0}, {5, 0.1}, {0, 0.2}};
  qc::smoothStroke(back.data(), back.size(), hairpin);
  check(std::count_if(hairpin.begin(), hairpin.end(), [](auto &s) { return s.verb == QC_INK_MOVE; }) == 2, "a new line begins where the pen turns back");
  check(settled, "another point changes only the end");
  check(calm, "no loops");
  std::vector<qc::Point> twice;
  for (auto &q : p) twice.push_back(q), twice.push_back(q), twice.push_back({q.x + 0.001, q.y});
  qc::Path out;
  qc::smoothStroke(twice.data(), twice.size(), out);
  check(out.size() == all.size(), "points that repeat don't count");
  bool finite = true;
  for (auto &s : out)
    for (int i = 0; i < qc::pointsOf(s.verb); i++) finite = finite && std::isfinite(s.x[i]) && std::isfinite(s.y[i]);
  check(finite, "always numbers");
  M ink(QC_MARK_INK, "i", {});
  for (auto &q : p) ink.points.push_back({q.x, q.y});
  ink.lengths = {int(p.size())};
  std::vector<qc_ink_step> steps(5000);
  const auto start = std::chrono::steady_clock::now();
  for (int i = 0; i < 100; i++) qc_mark_get_path(&ink.get(), steps.data(), 5000, nullptr);
  const double each = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count() / 100;
  printf("  path of a stroke with 4000 points: %.2f ms\n", each * 1000);
#ifndef __SANITIZE_ADDRESS__
  check(each < 0.02, "quick enough for every movement");
#endif
}

// Whatever happens, no crash and no change that isn't a success.
static int poke(const std::string &bytes, std::mt19937 &random) {
  qc_doc *d = nullptr;
  int saved = 0;
  if (qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), nullptr, &d) != QC_OK) return 0;
  qc_doc_info info;
  qc_doc_get_info(d, &info);
  qc_marks_permissions p;
  qc_marks_examine(d, &p);
  for (int page = 0; page < std::min(info.page_count, 3); page++) {
    std::vector<Change> list;
    qc_marks *marks = nullptr;
    if (qc_marks_open(d, page, &marks) == QC_OK)
      for (int i = 0; i < std::min(qc_marks_count(marks), 30); i++) {
        qc_mark_info k;
        qc_marks_get(marks, i, &k);
        M m(k.mark.kind, k.mark.id, Points(k.mark.points, k.mark.points + k.mark.point_count), random() & 0xFFFFFF, 1 + random() % 5);
        m.lengths.assign(k.mark.lengths, k.mark.lengths + k.mark.length_count);
        std::vector<uint8_t> px(40 * 40 * 4);
        qc_mark_draw(d, page, k.mark.id, px.data(), 40, 40, 160);
        const char *id = k.mark.id;
        qc_marks_hide(d, page, &id, 1);
        for (auto &q : m.points) q.x += 3;
        switch (random() % 5) {
          case 0: list.push_back(drop(m.id, page)); break;
          case 1: list.push_back(change(m, QC_MARK_COLOR, page)); break;
          case 2: list.push_back(change(m, QC_MARK_SHAPE, page)); break;
          case 3:
            if (!m.points.empty()) m.points.back().x += 9;
            list.push_back(change(m, QC_MARK_SHAPE, page));
            break;
          case 4: list.push_back(change(m.says("fuzz"), QC_MARK_TEXT, page)); break;
        }
      }
    qc_marks_free(marks);
    list.push_back(add(M(QC_MARK_LINE, "fuzz" + to_string(random()), {{5, 5}, {60, 90}}), page));
    for (auto &c : list) {
      const qc_mark_change one{c.action, c.page, c.fields, c.mark.get()};
      qc_marks_result r;
      const qc_status s = qc_marks_apply(d, &one, 1, random() % 2 ? QC_ALLOW_BREAK_SIGNATURE : 0, &r);
      saved += s == QC_OK;
      if (s != r.status || (s != QC_OK && !r.message[0])) check(false, "a result without a reason");
    }
  }
  qc_doc_free(d);
  return saved;
}

static std::string rich() {
  Maker m;
  Object page = m.page(), look = m.form("1 0 0 rg 0 0 40 20 re f");
  Object note = m.annotate(page, "/Subtype /Text /Rect [20 350 40 370] /Contents (note) /StructParent 0 /AP << /N $0 >>", {look}), window = m.annotate(page, "/Subtype /Popup /Rect [200 300 280 380] /Parent $0", {note});
  note.replaceKey("/Popup", window);
  m.annotate(page, "/Subtype /Text /Rect [20 350 40 370] /Contents (yes) /IRT $0", {note});
  m.annotate(page, "/Subtype /Ink /Rect [60 260 200 280] /C [0 0 1] /InkList [[62 262 80 278 98 262] [150 265 155 270]] /BS << /W 2 >>");
  m.annotate(page, "/Subtype /Highlight /Rect [20 300 140 320] /C [1 1 0] /QuadPoints [20 320 140 320 20 300 140 300]");
  m.annotate(page, "/Subtype /Stamp /Rect [200 300 240 320] /AP << /N << /A $0 /B $0 >> >> /AS /A", {look});
  m.annotate(page, "/Subtype /Line /Rect [20 200 100 250] /L [22 202 98 248] /LE [/None /OpenArrow] /C [1 0 0]");
  m.annotate(page, "/Subtype /Square /Rect [120 200 180 250] /C [1 0 0] /RD [1 1 1 1] /BS << /W 2 >>");
  m.annotate(page, "/Subtype /FreeText /Rect [20 100 100 150] /DA (/Helv 12 Tf) /Contents (free) /AP << /N $0 >>", {look});
  Object tree = m.add("<< /Type /StructTreeRoot >>"), e = m.add("<< /S /Annot /P $0 /K [<< /Type /OBJR /Obj $1 >>] >>", {tree, note});
  tree.replaceKey("/K", m.val("[$0]", {e}));
  tree.replaceKey("/ParentTree", m.val("<< /Nums [0 $0] >>", {e}));
  m.root.replaceKey("/StructTreeRoot", tree);
  return m.bytes();
}

static void hostile() {
  std::mt19937 random(1);
  auto survives = [&](const std::string &what, const std::function<void(Maker &, Object)> &make) {
    snprintf(gNow, sizeof gNow, "%s", what.c_str());
    Maker m;
    make(m, m.page());
    alarm(60);
    poke(m.bytes(), random);
    alarm(0);
    check(true, what);
  };
  for (const char *v : {"null", "7", "(x)", "/Name", "[]", "[[]]", "<< >>", "[1 2 3]", "[/a (b) null << >>]", "[1e300 -1e300 1e300 1e300]", "[nan 0 0 0]", "-99999999999999999999", "[0 0 0 0]", "true"})
    for (const char *key : {"/Rect", "/QuadPoints", "/InkList", "/L", "/LE", "/C", "/CA", "/BS", "/Border", "/RD", "/AP", "/AS", "/F", "/NM", "/M", "/Contents", "/IRT", "/Popup", "/StructParent", "/BE", "/OC", "/IC"})
      survives(std::string(key) + " " + v, [&](Maker &m, Object page) {
        for (const char *kind : {"/Highlight", "/Ink", "/Line", "/Square", "/Stamp", "/Text"})
          m.annotate(page, std::string("/Subtype ") + kind + " /Rect [20 300 140 320] /QuadPoints [20 320 140 320 20 300 140 300] /InkList [[30 305 100 315]] /L [20 300 140 320]").replaceKey(key, m.val(v));
      });
  for (const char *v : {"null", "7", "(x)", "/Name", "<< >>", "[null]", "[1 2]", "[[]]", "[<< /Subtype 5 >>]"}) survives(std::string("/Annots ") + v, [&](Maker &m, Object page) { page.replaceKey("/Annots", m.val(v)); });
  survives("an annotation that is its page", [](Maker &m, Object page) { page.replaceKey("/Annots", m.val("[$0 $0]", {page})), page.replaceKey("/Subtype", Object::newName("/Text")), page.replaceKey("/Rect", m.val("[0 0 50 50]")); });
  survives("a window that is the catalogue", [](Maker &m, Object page) { m.annotate(page, "/Subtype /Circle /Rect [20 20 50 50] /Popup $0 /IRT $0", {m.root}); });
  survives("a look that is its page's contents", [](Maker &m, Object page) { m.annotate(page, "/Subtype /Stamp /Rect [20 20 50 50] /AP << /N $0 >>", {page.getKey("/Contents")}); });
  survives("a look within itself", [](Maker &m, Object page) {
    Object look = m.form("/X Do 1 0 0 rg 0 0 9 9 re f");
    look.getDict().replaceKey("/Resources", m.val("<< /XObject << /X $0 >> /ExtGState << /G << /BM [/Foo /Multiply] /SMask << /G $0 >> >> >> >>", {look}));
    m.annotate(page, "/Subtype /Stamp /Rect [20 20 50 50] /AP << /N $0 >>", {look});
  });
  survives("ten thousand entries", [](Maker &m, Object page) {
    Object a = m.add("<< /Type /Annot /Subtype /Circle /Rect [20 20 50 50] /C [1 0 0] >>");
    page.replaceKey("/Annots", m.add("[]"));
    page.getKey("/Annots").setArrayFromVector(Objects(10000, a));
  });
  survives("a thousand answers in a row", [](Maker &m, Object page) {
    Object a = m.annotate(page, "/Subtype /Circle /Rect [20 20 50 50] /C [1 0 0]");
    for (int i = 0; i < 1000; i++) a = m.annotate(page, "/Subtype /Text /F 2 /Rect [20 20 50 50] /IRT $0", {a});
  });
  survives("tags in circles", [](Maker &m, Object page) {
    Object a = m.annotate(page, "/Subtype /Circle /Rect [20 20 50 50] /C [1 0 0] /StructParent 0");
    Object tree = m.add("<< /Type /StructTreeRoot >>"), e = m.add("<< /S /Annot /K << /Type /OBJR /Obj $0 >> >>", {a}), up = m.add("<< /S /P /K $0 >>", {e}), list = m.add("<< /Nums [0 $0] >>", {e});
    e.replaceKey("/P", up), up.replaceKey("/P", e), list.replaceKey("/Kids", m.val("[$0 $0]", {list}));
    tree.replaceKey("/ParentTree", m.add("<< /Kids [$0] >>", {list}));
    m.root.replaceKey("/StructTreeRoot", tree);
  });
  for (const char *box : {"[0 0 1 1]", "[0 0 14400 14400]", "[0 0 2000000 3]", "[0 0 0 0]", "[0 0 0.001 0.001]", "[-1e30 0 1e30 5]"})
    survives(std::string("a page of ") + box, [&](Maker &m, Object page) { page.replaceKey("/MediaBox", m.val(box)), m.annotate(page, "/Subtype /Circle /Rect [0 0 50 50] /C [1 0 0]"); });
  // Damaged at random.
  const std::string good = rich();
  for (int i = 0; i < 150; i++) {
    std::string s = good;
    for (unsigned k = 1 + random() % 6; k > 0; k--) s[random() % s.size()] = char(random());
    snprintf(gNow, sizeof gNow, "damage %d", i);
    alarm(60);
    poke(s, random);
    alarm(0);
  }
}

static void fuzz(int first, int rounds, const fs::path &corpus) {
  std::vector<std::string> files{rich(), signedFile("", Form::Stream), signedFile(certification("/P 3"), Form::Table)};
  {
    Doc doc(plain());
    std::vector<Change> all;
    for (auto &k : everything()) all.push_back(add(k));
    doc.works("everything", all);
    files.push_back(doc.bytes());
  }
  if (!corpus.empty())
    for (auto &e : fs::directory_iterator(corpus))
      if (e.path().extension() == ".pdf" && fs::file_size(e.path()) < 400000) files.push_back(slurp(e.path()));
  static const char *const kWords[] = {"null", "0 R", "[", "]", "<<", ">>", "-1", "99999999999", "/Rect", "/Popup", "/Kids", "1e9", "/AP", "/IRT", "/Parent"};
  int saved = 0;
  for (int i = first; i < first + rounds; i++) {
    std::mt19937 random(static_cast<unsigned>(i));
    std::string s = files[random() % files.size()];
    for (unsigned k = 1 + random() % 8; k > 0; k--) {
      const size_t at = random() % s.size();
      const std::string word = kWords[random() % 15];
      switch (random() % 4) {
        case 0: s[at] = char(random()); break;
        case 1: s.replace(at, std::min(word.size(), s.size() - at), word); break;
        case 2: {  // one reference for another
          const size_t ref = s.find(" 0 R", at);
          if (ref != std::string::npos && ref > 2) s[ref - 1] = char('0' + random() % 10);
          break;
        }
        case 3: {
          const size_t from = s.find("/Annots", at % (s.size() / 2 + 1));
          if (from != std::string::npos) s[from + 8 + random() % 20] = char('0' + random() % 10);
          break;
        }
      }
    }
    snprintf(gNow, sizeof gNow, "round %d", i);
    spill(gDir / "round.pdf", s);
    alarm(120);
    saved += poke(s, random);
    alarm(0);
  }
  printf("%d rounds over %zu files, %d changes saved\n", rounds, files.size(), saved);
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  setvbuf(stdout, nullptr, _IOLBF, 0);
  gDir = argv[1];
  std::string only;
  int rounds = 0, seed = 0;
  fs::path corpus;
  for (int i = 2; i + 1 < argc; i += 2) {
    const std::string option = argv[i];
    if (option == "--only") only = argv[i + 1];
    else if (option == "--fuzz") rounds = atoi(argv[i + 1]);
    else if (option == "--seed") seed = atoi(argv[i + 1]);
    else if (option == "--corpus") corpus = argv[i + 1];
    else return 2;
  }
  fs::create_directories(gDir);
  auto report = [](int s) {
    const char *why = s == SIGALRM ? "\nHANGS: " : "\nCRASHED: ";
    if (write(1, why, strlen(why)) < 0 || write(1, gNow, strlen(gNow)) < 0 || write(1, "\n", 1) < 0) _exit(3);
    signal(s, SIG_DFL);
    raise(s);
  };
  signal(SIGALRM, report);
#ifndef __SANITIZE_ADDRESS__  // it has a better report
  for (int s : {SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE}) signal(s, report);
#endif
  gSeed = seed;
  if (rounds) {
    fuzz(seed, rounds, corpus);
    return gFailures ? 1 : 0;
  }
  for (auto &[name, test] : std::initializer_list<std::pair<const char *, void (*)()>>{
           {"smoothing", smoothing}, {"kinds", kinds}, {"places", places}, {"limits", limits}, {"sequences", sequences}, {"foreign", foreign}, {"removal", removal}, {"showing", showing},
           {"protection", protection}, {"signatures", signatures}, {"scribbles", scribbles}, {"sabotage", sabotage}, {"hostile", hostile}}) {
    if (!only.empty() && only != name) continue;
    const auto start = std::chrono::steady_clock::now();
    const int checks = gChecks, failures = gFailures;
    snprintf(gNow, sizeof gNow, "%s", name);
    try {
      test();
    } catch (std::exception &e) {
      check(false, std::string(name) + ": " + e.what());
    }
    printf("%s: %d checks, %d failed, %.1f s\n", name, gChecks - checks, gFailures - failures, std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count());
  }
  printf("%d checks, %d failed\n", gChecks, gFailures);
  return gFailures ? 1 : 0;
}
