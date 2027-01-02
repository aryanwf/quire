// Fills in forms that are made up here, and tries to break it.
// usage: forms_test WORKDIR [--only GROUP] [--fuzz COUNT [--seed FIRST] [FILE...]]
#include <signal.h>
#include <sys/resource.h>
#include <unistd.h>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <qpdf/QPDFWriter.hh>
#include <random>
#include <string>

#include "edit.h"
#include "fonts.h"
#include "quire_forms.h"

namespace fs = std::filesystem;
using Object = QPDFObjectHandle;
using Objects = std::vector<Object>;
using std::to_string;

static fs::path gDir;
static int gChecks = 0, gFailures = 0;
static char gNow[200];  // what is running, for a crash or a hang

static bool check(bool ok, const std::string &what) {
  gChecks++;
  if (!ok) gFailures++, printf("FAILED %s\n", what.c_str());
  return ok;
}
static bool same(const std::string &got, const std::string &want, const std::string &what) {
  return check(got == want, what + ": got \"" + got + "\", wanted \"" + want + "\"");
}
static bool same(double got, double want, const std::string &what, double slack = 0.002) {
  return check(std::fabs(got - want) <= slack, what + ": got " + to_string(got) + ", wanted " + to_string(want));
}

// ---- Making documents ------------------------------------------------------

static std::string write(QPDF &pdf, const std::function<void(QPDFWriter &)> &setup = {}) {
  QPDFWriter w(pdf);
  w.setOutputMemory();
  w.setObjectStreamMode(qpdf_o_disable);
  if (setup) setup(w);
  w.write();
  auto b = w.getBufferSharedPointer();
  return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
}

// A form under construction. In PDF source, $0, $1 ... stand for the given objects.
struct Maker {
  QPDF pdf;
  Objects pages;
  Object font, root, form;

  Maker() {
    pdf.emptyPDF();
    root = pdf.getRoot();
    font = add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    form = add("<< /Fields [] /DA (/Helv 12 Tf 0 g) /DR << /Font << /Helv $0 >> >> >>", {font});
    root.replaceKey("/AcroForm", form);
    page();
  }
  Object val(std::string s, const Objects &args = {}) {
    if (s.size() == 2 && s[0] == '$') return args[size_t(s[1] - '0')];
    for (size_t i = args.size(); i-- > 0;)
      for (size_t at; (at = s.find("$" + to_string(i))) != std::string::npos;) s.replace(at, 1 + to_string(i).size(), args[i].unparse());
    return Object::parse(&pdf, s);
  }
  Object add(const std::string &s, const Objects &args = {}) { return pdf.makeIndirectObject(val(s, args)); }
  Object page(const std::string &extra = "", const std::string &content = "BT /Helv 10 Tf 20 280 Td (A form) Tj ET") {
    Object p = add("<< /Type /Page /MediaBox [0 0 300 300] /Annots [] /Resources << /Font << /Helv $0 >> >> " + extra + " >>", {font});
    p.replaceKey("/Contents", pdf.newStream(content));
    pages.push_back(p);
    return p;
  }
  Object look(const std::string &data, const std::string &extra = "/BBox [0 0 100 20]") {
    Object s = pdf.newStream(data);
    s.replaceDict(val("<< /Type /XObject /Subtype /Form /Resources << /Font << /Helv $0 >> >> " + extra + " >>", {font}));
    return s;
  }
  // A widget on a page. Without a parent it is a field of its own.
  Object widget(const std::string &s, const Objects &args = {}, size_t onPage = 0, bool inForm = true) {
    Object w = add("<< /Type /Annot /Subtype /Widget /F 4 " + s + " >>", args);
    if (!w.hasKey("/Rect")) w.replaceKey("/Rect", val("[20 200 120 220]"));
    pages[onPage].getKey("/Annots").appendItem(w);
    if (inForm && !w.hasKey("/Parent")) form.getKey("/Fields").appendItem(w);
    return w;
  }
  Object text(const std::string &name, const std::string &extra = "", const Objects &args = {}) { return widget("/FT /Tx /T (" + name + ") " + extra, args); }
  Object group(const std::string &s, const Objects &args = {}) {
    Object g = add("<< /Kids [] " + s + " >>", args);
    if (!g.hasKey("/Parent")) form.getKey("/Fields").appendItem(g);
    else g.getKey("/Parent").getKey("/Kids").appendItem(g);
    return g;
  }
  Object kid(Object parent, const std::string &s, const Objects &args = {}, size_t onPage = 0) {
    Object w = widget(s, args, onPage, false);
    w.replaceKey("/Parent", parent);
    parent.getKey("/Kids").appendItem(w);
    return w;
  }
  // A check box or radio button with looks for a state.
  std::string states(const std::string &state) {
    Object on = look("0 0 10 10 re f", "/BBox [0 0 20 20]"), off = look("0 0 20 20 re S", "/BBox [0 0 20 20]");
    return "/AP << /N << /" + state + " " + on.unparse() + " /Off " + off.unparse() + " >> >> ";
  }
  std::string bytes(const std::function<void(QPDFWriter &)> &setup = {}) {
    Object tree = root.getKey("/Pages");
    for (auto &p : pages) p.replaceKey("/Parent", tree);
    tree.replaceKey("/Kids", Object::newArray(pages));
    tree.replaceKey("/Count", Object::newInteger((long long)(pages.size())));
    return write(pdf, setup);
  }
};

// A file with a signature whose range is right, though nobody signed it. `reference` and `field` go into its dictionaries.
static std::string signedFile(Maker &m, const std::string &reference = "", const std::string &field = "", bool rights = false) {
  const std::string hole(64, 'a');
  Object v = m.add("<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 1111111111 1222222222 1333333333] " +
                   std::string(reference.empty() ? "" : "/Reference [" + reference + "]") + " >>");
  v.replaceKey("/Contents", Object::newString(std::string(32, '\xAA')));
  if (rights) {
    m.root.replaceKey("/Perms", m.val("<< /UR3 $0 >>", {v}));
  } else {
    Object f = m.add("<< /FT /Sig /T (Signature) /V $0 " + field + " >>", {v});
    m.form.getKey("/Fields").appendItem(f);
  }
  std::string b = m.bytes();
  const size_t at = b.find("<" + hole), end = at + hole.size() + 2;
  if (at == std::string::npos) return b;
  auto put = [&](const char *what, size_t n) {
    std::string digits = to_string(n);
    b.replace(b.find(what), 10, digits + std::string(10 - digits.size(), ' '));
  };
  put("1111111111", at), put("1222222222", end), put("1333333333", b.size() - end);
  return b;
}

static std::string slurp(const fs::path &p) {
  std::ifstream f(p, std::ios::binary);
  return {std::istreambuf_iterator<char>(f), {}};
}

// ---- Using them ------------------------------------------------------------

struct Result {
  bool planned = false;
  qc_status status = QC_ERR_INTERNAL;
  uint32_t flags = 0, consent = 0;
  std::string message, plan;
  struct Letter {
    std::string text, font, detail;
    qc_step step;
    bool unsupported;
  };
  std::vector<Letter> letters;
  int candidates = 0, checked = 0;
};

struct Doc {
  qc_doc *doc = nullptr;
  qc_form *form = nullptr;
  qc_form_info info{};
  std::string what;

  explicit Doc(const std::string &bytes, const char *password = nullptr, const std::string &name = "") : what(name) {
    qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), password, &doc);
    if (doc) read();
  }
  ~Doc() {
    qc_form_free(form);
    qc_doc_free(doc);
  }
  Doc(const Doc &) = delete;
  void read() {
    qc_form_free(form);
    form = nullptr;
    info = {};
    if (qc_form_open(doc, &form) == QC_OK) qc_form_get_info(form, &info);
  }
  qc_widget_info at(int i) const {
    qc_widget_info w{};
    w.name = w.value = w.detail = w.choice = w.label = w.font_name = "?";
    qc_form_get_widget(form, i, &w);
    return w;
  }
  int find(const std::string &name, int nth = 0) const {
    for (int i = 0; i < info.widget_count; i++)
      if (name == at(i).name && nth-- == 0) return i;
    return -1;
  }
  std::string names() const {
    std::string s;
    for (int i = 0; i < info.widget_count; i++) s += (i ? " " : "") + std::string(at(i).name);
    return s;
  }
  std::string bytes() const {
    const uint8_t *data = nullptr;
    size_t size = 0;
    qc_doc_get_bytes(doc, &data, &size);
    return {reinterpret_cast<const char *>(data), size};
  }
  Result fill(const std::vector<qc_field_change> &changes, uint32_t consent = 0, int match = -1) {
    Result r;
    qc_fill *f = nullptr;
    if (qc_form_plan(form, changes.data(), int(changes.size()), match, &f) != QC_OK) return r;
    qc_fill_info p{};
    qc_fill_get_info(f, &p);
    r.planned = p.can_apply;
    r.flags = p.flags;
    r.consent = p.needs_consent;
    r.plan = p.message;
    r.candidates = p.candidate_count;
    for (int i = 0; i < p.letter_count; i++) {
      qc_letter l;
      qc_fill_get_letter(f, i, &l);
      r.letters.push_back({l.text, l.font_name, l.detail, l.step, l.unsupported != 0});
    }
    qc_edit_result e{};
    r.status = qc_fill_apply(f, consent, &e);
    r.message = e.message ? e.message : "";
    r.checked = e.letters_checked;
    if (r.status != QC_OK && !what.empty()) printf("  (%s: %s)\n", what.c_str(), r.message.c_str());
    qc_fill_free(f);
    if (r.status == QC_OK) read();
    return r;
  }
  Result text(const std::string &name, const char *value, uint32_t consent = 0, int match = -1) { return fill({{find(name), value, 0, nullptr, 0}}, consent, match); }
  Result turn(int widget, bool on, uint32_t consent = 0) { return fill({{widget, nullptr, on, nullptr, 0}}, consent); }
  Result pick(const std::string &name, std::vector<int> options) { return fill({{find(name), nullptr, 0, options.data(), int(options.size())}}); }
};

static bool done(const Result &r, const std::string &what) {
  return check(r.status == QC_OK && r.message == "Saved and checked.", what + ": " + to_string(r.status) + " " + r.message + " / " + r.plan);
}
static bool refused(const Result &r, const std::string &part, const std::string &what, qc_status status = QC_ERR_REFUSED) {
  return check(r.status == status && r.message.find(part) != std::string::npos, what + ": " + to_string(r.status) + " " + r.message);
}

// The saved file as qpdf reads it.
struct File {
  QPDF pdf;
  std::string bytes;
  explicit File(std::string b, const char *password = nullptr) : bytes(std::move(b)) {
    pdf.setSuppressWarnings(true);
    pdf.processMemoryFile("file", bytes.data(), bytes.size(), password);
  }
  Object root() { return pdf.getRoot(); }
  Object form() { return root().getKey("/AcroForm"); }
  Object field(const std::string &name) {
    for (auto &f : form().getKey("/Fields").getArrayAsVector())
      if (f.getKey("/T").isString() && f.getKey("/T").getUTF8Value() == name) return f;
    return Object::newNull();
  }
  static std::string data(Object look) {
    if (!look.isStream()) return "(no stream)";
    auto b = look.getStreamData(qpdf_dl_generalized);
    return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
  }
  std::string look(const std::string &name) { return data(field(name).getKey("/AP").getKey("/N")); }
  // All there is in the file, unpacked.
  std::string unpacked() {
    return write(pdf, [](QPDFWriter &w) {
      w.setQDFMode(true);
      w.setStreamDataMode(qpdf_s_uncompress);
      w.setPreserveEncryption(false);
    });
  }
};
// The numbers before the first use of an operator.
static std::vector<double> before(const std::string &data, const std::string &op) {
  const size_t at = data.find(" " + op);
  std::vector<double> v;
  size_t from = at;
  while (from != std::string::npos && from > 0 && strchr("0123456789.- ", data[from - 1])) from--;
  if (at == std::string::npos) return {0, 0, 0, 0, 0, 0};
  const char *p = data.c_str() + from;
  for (char *end; p < data.c_str() + at; p = end) {
    const double n = strtod(p, &end);
    if (end == p) break;
    v.push_back(n);
  }
  v.resize(6);
  return v;
}

// ---- Reading ---------------------------------------------------------------

static void readsFields() {
  Maker m;
  m.page("/Rotate 90");
  Object person = m.group("/T (person) /FT /Tx /Ff 2 /MaxLen 30 /DA (/Helv 9 Tf 1 0 0 rg) /Q 1 /V (from above)");
  m.kid(person, "/T (first) /TU (First name)");
  m.kid(person, "/T (last) /V (own) /Q 2 /Ff 0 /DA (/Helv 8 Tf 0 0 1 rg) /Rect [20 170 120 190]");
  Object both = m.group("/T (both) /FT /Tx /V (twice)");
  m.kid(both, "/Rect [20 140 120 160]");
  m.kid(both, "/Rect [20 140 120 160] /MK << /R 90 >>", {}, 1);
  m.text("notes", "/Ff 4096 /Rect [150 100 250 200]");
  m.text("code", "/Ff 16777216 /MaxLen 8 /Rect [150 60 250 80]");
  m.text("secret", "/Ff 8192 /Rect [150 30 250 50]");
  m.text("attachment", "/Ff 1048576 /Rect [150 10 250 28]");
  m.text("fixed", "/Ff 1 /V (no) /Rect [20 110 120 130]");
  m.text("gone", "/F 2");
  m.text("unseen", "/F 32");
  m.text("empty", "/Rect [10 10 10 10]");
  m.text("outside", "/Rect [900 900 990 920]");
  m.add("<< >>");
  m.form.getKey("/Fields").appendItem(m.add("<< /FT /Tx /T (no page) /V (x) >>"));
  m.widget("/FT /Tx /T (stray) /V (unlisted) /Rect [20 80 120 100]", {}, 0, false);
  m.text("rich", "/Ff 33554432 /RV (<p>x</p>) /V (x) /Rect [20 50 120 70]");
  m.text("sum", "/AA << /C << /S /JavaScript /JS (1) >> /F << /S /JavaScript /JS (2) >> >> /Rect [20 20 120 40]");
  Doc d(m.bytes());
  same(d.names(), "person.first person.last both notes code secret attachment fixed stray rich sum both", "fields in the file's order");
  check(d.info.can_fill && d.info.has_scripts && d.info.kind == QC_FORM_FIELDS, "form info");
  auto w = d.at(0);
  same(w.label, "First name", "label");
  same(w.value, "from above", "inherited value");
  check(w.flags & QC_FIELD_REQUIRED && w.max_length == 30 && w.alignment == QC_ANCHOR_CENTER && w.font_size == 9 && w.color_rgba == 0xFF0000FF, "inherited attributes");
  w = d.at(1);
  check(!(w.flags & QC_FIELD_REQUIRED) && w.alignment == QC_ANCHOR_RIGHT && w.font_size == 8 && w.color_rgba == 0x0000FFFF && std::string(w.value) == "own", "own attributes");
  check(d.at(2).field == d.at(11).field && d.at(2).page == 0 && d.at(11).page == 1, "one field, two widgets");
  check(d.at(11).rotation == 0 && d.at(2).rotation == 0, "a turn against a turned page");
  same(d.at(11).view.x0, 140, "view on a turned page");
  same(d.at(11).view.y0, 20, "view on a turned page, top");
  check(d.at(3).flags & QC_FIELD_MULTILINE && d.at(4).flags & QC_FIELD_COMB && d.at(4).max_length == 8, "paragraph and comb");
  for (const char *n : {"secret", "attachment", "fixed"}) check(!d.at(d.find(n)).can_fill && *d.at(d.find(n)).detail, std::string(n) + " can't be filled in, with a reason");
  check(d.at(8).can_fill, "a field that /Fields doesn't list");
  check(d.at(9).flags & QC_FIELD_RICH_TEXT && d.at(10).flags & QC_FIELD_CALCULATED && d.at(10).flags & QC_FIELD_FORMATTED, "rich text and scripts");
  // The stray one gets connected.
  done(d.text("stray", "found"), "filling in an unlisted field");
  File f(d.bytes());
  same(f.field("stray").getKey("/V").getUTF8Value(), "found", "an unlisted field is listed afterwards");

  Maker e;
  Doc none(e.bytes());
  check(none.info.kind == QC_FORM_NONE && !none.info.can_fill && *none.info.message, "no form");
}

static void readsOrder() {
  for (const char *tabs : {"", "/Tabs /R", "/Tabs /C", "/Tabs /S"}) {
    Maker m;
    Object p = m.pages[0];
    if (*tabs) p.replaceKey("/Tabs", m.val(tabs + 6));
    Object a = m.text("a", "/Rect [150 200 250 220]"), b = m.text("b", "/Rect [20 203 120 223]"), c = m.text("c", "/Rect [150 250 250 270]"), e = m.text("e", "/Rect [20 100 120 120]");
    Object tree = m.add("<< /Type /StructTreeRoot >>");
    tree.replaceKey("/K", m.val("[ << /S /Form /K [ << /Type /OBJR /Obj $0 >> << /Type /OBJR /Obj $1 >> ] >> << /S /P /K << /Type /OBJR /Obj $2 >> >> ]", {e, a, b}));
    m.root.replaceKey("/StructTreeRoot", tree);
    const std::string want = !*tabs ? "a b c e" : tabs[7] == 'R' ? "c b a e" : tabs[7] == 'C' ? "b e c a" : "e a b c";
    same(Doc(m.bytes()).names(), want, std::string("order of fields ") + tabs);
  }
}

static void survivesBrokenTrees() {
  Maker m;
  Object a = m.add("<< /T (a) /FT /Tx >>"), b = m.add("<< /T (b) /Parent $0 >>", {a});
  a.replaceKey("/Parent", b);
  a.replaceKey("/Kids", m.val("[$0 $1]", {b, a}));
  b.replaceKey("/Kids", m.val("[$0]", {a}));
  m.form.getKey("/Fields").appendItem(a);
  Object w = m.widget("/Rect [20 20 90 40]", {}, 0, false);
  w.replaceKey("/Parent", b);
  m.text("good");
  m.form.getKey("/Fields").appendItem(Object::newInteger(5));
  m.form.getKey("/Fields").appendItem(Object::newNull());
  m.pages[0].getKey("/Annots").appendItem(Object::newNull());
  m.pages[0].getKey("/Annots").appendItem(Object::newInteger(3));
  // A kid that doesn't know its parent.
  Object shy = m.group("/T (shy) /FT /Tx /V (hello)");
  Object k = m.kid(shy, "/Rect [20 50 90 70]");
  k.removeKey("/Parent");
  Doc d(m.bytes());
  check(d.find("good") >= 0 && d.info.widget_count >= 2, "the good field is found between loops: " + d.names());
  done(d.text("good", "fine"), "filling in next to loops");

  // Deep and wide.
  Maker n;
  Object at = n.group("/T (d) /FT /Tx");
  for (int i = 0; i < 3000; i++) {
    Object next = n.add("<< /Kids [] /T (d) >>");
    next.replaceKey("/Parent", at);
    at.getKey("/Kids").appendItem(next);
    at = next;
  }
  n.kid(at, "");
  n.text("top", "/Rect [20 20 90 40]");
  Doc e(n.bytes());
  done(e.text("top", "x"), "next to 3000 levels");
}

static void readsButtons() {
  Maker m;
  Object r = m.group("/T (size) /FT /Btn /Ff 49152 /V /1 /Opt [(Small) (Large)]");
  m.kid(r, m.states("0") + "/AS /Off /Rect [20 200 40 220]");
  m.kid(r, m.states("1") + "/AS /1 /Rect [50 200 70 220]");
  m.widget("/FT /Btn /T (box) " + m.states("Ja#20bitte") + "/AS /Off /Rect [20 150 40 170]");
  m.widget("/FT /Btn /T (cyr) " + m.states("#D0#94#D0#B0") + "/V /#D0#94#D0#B0 /AS /#D0#94#D0#B0 /Rect [50 150 70 170]");
  m.widget("/FT /Btn /T (latin) " + m.states("gew#e4hlt") + "/AS /Off /Rect [80 150 100 170]");
  m.widget("/FT /Btn /Ff 65536 /T (push) /Rect [20 100 60 120]");
  Doc d(m.bytes());
  check(d.at(0).type == QC_FIELD_RADIO && !d.at(0).is_on && d.at(1).is_on && d.at(0).flags & QC_FIELD_NO_TOGGLE_OFF, "radio buttons");
  same(d.at(0).choice, "Small", "choice of a radio button");
  same(d.at(0).value, "Large", "value of a group");
  same(d.at(2).choice, "Ja bitte", "state with a space");
  same(d.at(3).choice, "\u0414\u0430", "state in UTF-8");
  check(d.at(3).is_on, "a state in UTF-8 is on");
  same(d.at(4).choice, "gew\u00E4hlt", "state in Latin-1");
  check(d.at(5).type == QC_FIELD_BUTTON && !d.at(5).can_fill, "push button");

  refused(d.turn(1, false), "has to be on", "the last radio button can't go off");
  done(d.turn(0, true), "another radio button");
  check(d.at(0).is_on && !d.at(1).is_on, "the sibling goes off");
  done(d.turn(2, true), "box with a space in its name");
  done(d.turn(3, false), "box with letters in UTF-8");
  done(d.turn(4, true), "box with letters in Latin-1");
  check(d.at(2).is_on && !d.at(3).is_on && d.at(4).is_on, "boxes read back");
  File f(d.bytes());
  same(f.field("box").getKey("/V").getName(), "/Ja bitte", "value of a box");
  same(f.field("size").getKey("/V").getName(), "/0", "value of a group is the state");
  same(f.field("cyr").getKey("/AS").getName(), "/Off", "state of a box that is off");
}

static void drawsButtons() {
  for (const char *kind : {"/FT /Btn", "/FT /Btn /Ff 32768"}) {
    Maker m;
    m.widget(std::string(kind) + " /T (a) /MK << /BC [0] /BG [1 1 0.8] /CA (8) >> /Rect [20 200 40 220]");
    m.widget(std::string(kind) + " /T (b) /Rect [60 200 80 220] /AP << /N << /Off $0 >> >>", {m.look("0 0 20 20 re S", "/BBox [0 0 20 20]")});
    Doc d(m.bytes());
    const Result r = d.turn(0, true);
    done(r, std::string("drawing a mark ") + kind);
    check(r.flags & QC_FILL_NOT_EMBEDDED, "marks come from a font that isn't embedded");
    done(d.turn(1, true), std::string("drawing a mark next to an Off look ") + kind);
    check(d.at(0).is_on && d.at(1).is_on, "both are on");
    File f(d.bytes());
    const Object states = f.field("a").getKey("/AP").getKey("/N");
    const std::string on = f.field("a").getKey("/V").getName();
    check(states.hasKey(on) && states.hasKey("/Off"), "both states have a look");
    check(File::data(states.getKey(on)).find("(8) Tj") != std::string::npos && File::data(states.getKey("/Off")).find("Tj") == std::string::npos, "the mark is the one the form asks for");
    done(d.turn(0, false), "and off again");
    check(!d.at(0).is_on, "off again");
  }
  // In unison, and several boxes with one name.
  Maker m;
  Object u = m.group("/T (u) /FT /Btn /Ff 33587200"), s = m.group("/T (s) /FT /Btn /Ff 32768"), c = m.group("/T (c) /FT /Btn");
  for (Object g : {u, s, c})
    for (const char *state : {"x", "x", "y"}) m.kid(g, m.states(state) + "/AS /Off /Rect [20 20 40 40]");
  Doc d(m.bytes());
  done(d.turn(0, true), "in unison");
  check(d.at(0).is_on && d.at(1).is_on && !d.at(2).is_on, "the twin goes along");
  done(d.turn(3, true), "on its own");
  check(d.at(3).is_on && !d.at(4).is_on && !d.at(5).is_on, "the twin stays");
  done(d.turn(6, true), "boxes of one name");
  check(d.at(6).is_on && d.at(7).is_on && !d.at(8).is_on, "boxes with the same state go together");
  done(d.turn(8, true), "the other state");
  check(!d.at(6).is_on && !d.at(7).is_on && d.at(8).is_on, "one value only");
}

static void fillsChoices() {
  Maker m;
  m.widget("/FT /Ch /Ff 131072 /T (drop) /Opt [[(de) (Germany)] [(fr) (France)] (Chile)] /V (de)");
  m.widget("/FT /Ch /Ff 393216 /T (edit) /Opt [(Red) (Green)] /Rect [20 170 120 190]");
  m.widget("/FT /Ch /Ff 2097152 /T (list) /Opt [(one) (two) (three) (four) (five) (six)] /I [5] /V (six) /Rect [150 100 250 150]");
  m.widget("/FT /Ch /T (double) /Opt [[(x) (First)] [(x) (Second)]] /Rect [150 30 250 70]");
  Doc d(m.bytes());
  same(d.at(0).value, "Germany", "displayed value of a choice");
  check(d.at(0).option_count == 3 && d.at(1).flags & QC_FIELD_CUSTOM_TEXT && d.at(2).flags & QC_FIELD_MULTI_SELECT, "choices");
  const char *text;
  int selected;
  qc_form_get_option(d.form, 2, 5, &text, &selected);
  check(std::string(text) == "six" && selected == 1, "selected entry");
  done(d.pick("drop", {1}), "choosing by number");
  done(d.text("drop", "Chile"), "choosing by name");
  done(d.pick("drop", {1}), "choosing again");
  refused(d.text("drop", "Peru"), "isn't among", "something else");
  refused(d.pick("drop", {0, 1}), "only one", "two of one");
  done(d.text("edit", "Mauve"), "custom text");
  done(d.pick("list", {0, 4}), "two of several");
  done(d.pick("double", {1}), "entries with the same value");
  File f(d.bytes());
  same(f.field("drop").getKey("/V").getUTF8Value(), "fr", "the stored value is the export value");
  check(f.look("drop").find("<4672616E6365>") != std::string::npos, "the shown value is the displayed one");
  same(f.field("edit").getKey("/V").getUTF8Value(), "Mauve", "stored custom text");
  check(!f.field("edit").hasKey("/I"), "custom text has no number");
  same(f.field("list").getKey("/V").unparse(), "[ (one) (five) ]", "several values");
  same(f.field("list").getKey("/I").unparse(), "[ 0 4 ]", "several numbers");
  same(d.at(3).value, "Second", "the number tells twins apart");
  done(d.pick("list", {}), "nothing chosen");
  check(!File(d.bytes()).field("list").hasKey("/V"), "no value");
  done(d.text("drop", ""), "an emptied choice");
  same(d.at(0).value, "", "an emptied choice reads empty");
}

// ---- Values and looks ------------------------------------------------------

static void writesValues() {
  struct Case {
    const char *value, *raw;
  };
  const Case cases[] = {{"plain", "plain"}, {"caf\u00E9 \u20AC5", "caf\xE9 \xA0" "5"}, {"\u00FE\u00FF x", nullptr}, {"a\\(b)", "a\\(b)"}, {"  two  spaces ", "  two  spaces "}};
  for (auto &c : cases) {
    Maker m;
    m.text("t", "/V (old value) /DV (default) /RV (<p>old value</p>) /DS (font: Helvetica)");
    Doc d(m.bytes());
    done(d.text("t", c.value), std::string("value ") + c.value);
    same(d.at(0).value, c.value, "read back");
    File f(d.bytes());
    if (c.raw) same(f.field("t").getKey("/V").getStringValue(), c.raw, "PDFDocEncoding");
    else check(f.field("t").getKey("/V").getStringValue().substr(0, 3) == std::string("\xFE\xFF\0", 3), "UTF-16 where the short form would be misread");
    same(f.field("t").getKey("/DV").getUTF8Value(), "default", "the default value stays");
    check(!f.field("t").hasKey("/RV"), "the formatted value goes");
    check(f.unpacked().find("old value") == std::string::npos, "nothing of the old value is left");
  }
  // Old values in looks go as well, also of a widget that no page shows.
  Maker m;
  Object g = m.group("/T (t) /FT /Tx /V (sesame)");
  m.kid(g, "/AP << /N $0 /D $0 >>", {m.look("/Tx BMC BT /Helv 12 Tf 2 6 Td (sesame) Tj ET EMC")});
  Object off = m.add("<< /Type /Annot /Subtype /Widget /Rect [0 0 50 20] /Parent $0 /AP << /N $1 >> >>", {g, m.look("/Tx BMC BT /Helv 12 Tf 2 6 Td (sesame) Tj ET EMC")});
  g.getKey("/Kids").appendItem(off);
  Doc d(m.bytes());
  done(d.text("t", "closed"), "replacing looks");
  check(File(d.bytes()).unpacked().find("sesame") == std::string::npos, "old looks are gone");
  done(d.text("t", ""), "emptying");
  same(d.at(0).value, "", "empty");
  check(File(d.bytes()).unpacked().find("636C6F736564") == std::string::npos, "the emptied look holds no letters");

  // Line breaks, and values in other encodings.
  Maker n;
  n.text("p", "/Ff 4096 /Rect [20 100 200 200] /V (\xEF\xBB\xBF" "gr\xC3\xBC\xC3\x9F\r\nb)");
  n.text("s", "/V <FEFF0416> /Rect [20 20 120 40]");
  Doc e(n.bytes());
  same(e.at(0).value, "gr\u00FC\u00DF\nb", "UTF-8 value");
  same(e.at(1).value, "\u0416", "UTF-16 value");
  done(e.text("p", "one\r\ntwo\n\nfour"), "line breaks");
  same(e.at(0).value, "one\ntwo\n\nfour", "line breaks read back");
  same(File(e.bytes()).field("p").getKey("/V").getStringValue(), "one\rtwo\r\rfour", "line breaks as Acrobat writes them");
  refused(e.text("s", "one\ntwo"), "single line", "a line break in a line");
  refused(e.text("s", "bell\a"), "control character", "a control character");
  refused(e.text("s", "\xff"), "UTF-8", "bad UTF-8");
}

static void placesText() {
  struct Case {
    const char *extra, *text;
    double x, y, size;
  };
  // Places and sizes that Acrobat gives the same fields.
  const Case cases[] = {
      {"/Rect [0 0 150 22]", "Hello", 2, 6.548, 12},
      {"/Rect [0 0 150 22] /DA (/Helv 8 Tf 0 g)", "Hello", 2, 8.032, 8},
      {"/Rect [0 0 150 22] /BS << /W 3 >> /MK << /BC [0] >>", "Hello", 6, 6.548, 12},
      {"/Rect [0 0 150 22] /BS << /W 1 /S /B >> /MK << /BC [0] >>", "Hello", 4, 6.548, 12},
      {"/Rect [0 0 226.944 156.024] /DA (/Helv 0 Tf 0 g)", "Singleline - auto", 2, 66.469, 31.112},
      {"/Rect [0 0 226.944 156.024] /DA (/Helv 0 Tf 0 g) /Ff 4096", "Multiline - auto", 2, 140.152, 12},
      {"/Rect [0 0 200 15] /DA (/Helv 0 Tf 0 g) /Ff 4096", "Sample fieldd", 2, 4.1476, 10.375},
      {"/Rect [0 0 150 107.1039] /DA (/Helv 8 Tf 0 g) /Ff 4096", "Two\nlines", 2, 95.856, 8},
      {"/Rect [0 0 150 22] /Q 2", "iiii", 148 - 4 * 0.222 * 12, 6.548, 12},
      {"/Rect [0 0 150 22] /Q 1", "iiii", 75 - 2 * 0.222 * 12, 6.548, 12},
      {"/Rect [0 0 100 20] /Ff 16777216 /MaxLen 10", "ii", 5 - 0.111 * 12, 5.548, 12},
      {"/Rect [0 0 100 20] /Ff 16777216 /MaxLen 10 /Q 2", "ii", 85 - 0.111 * 12, 5.548, 12},
  };
  for (auto &c : cases) {
    Maker m;
    m.text("t", c.extra);
    Doc d(m.bytes());
    const std::string what = std::string(c.extra) + " " + c.text;
    if (!done(d.text("t", c.text), what)) continue;
    const std::string look = File(d.bytes()).look("t");
    const auto at = before(look, "Td");
    same(at[0], c.x, "x of " + what, 0.02);
    same(at[1], c.y, "y of " + what, 0.02);
    same(before(look, "Tf")[0], c.size, "size of " + what, 0.02);
    same(d.at(0).font_size, c.size, "reported size of " + what, 0.02);
    check(look.find("/Tx BMC") != std::string::npos && look.find("EMC") != std::string::npos && look.find("re W n") != std::string::npos, "marked and clipped");
  }
  // Turned boxes, turned pages.
  for (int turn : {0, 90, 180, 270})
    for (int page : {0, 90, 180, 270}) {
      Maker m;
      m.pages[0].replaceKey("/Rotate", Object::newInteger(page));
      m.text("t", "/Rect [100 100 200 200] /MK << /R " + to_string(turn) + " /BC [0 0 1] /BG [0.9 1 0.9] >> /DA (/Helv 14 Tf 0.5 0 0 rg)");
      Doc d(m.bytes());
      done(d.text("t", "Turned \u00C9"), "turn " + to_string(turn) + " on a page turned by " + to_string(page));
      check(d.at(0).rotation == (page - turn + 360) % 360, "displayed turn");
      const std::string look = File(d.bytes()).look("t");
      check(look.find("0.9 1 0.9 rg") != std::string::npos && look.find("0 0 1 RG") != std::string::npos && look.find("0.5 0 0 rg") != std::string::npos, "colours");
    }
  // What the author's program drew around the text stays.
  Maker m;
  m.text("t", "/Rect [0 0 100 20] /AP << /N $0 >>", {m.look("q 0 1 1 rg 0 0 100 20 re f Q /Tx BMC q BT /Helv 12 Tf 2 6 Td (old) Tj ET Q EMC q 1 0 1 RG 1 1 98 18 re S Q")});
  m.text("u", "/Rect [0 50 100 70] /AP << /N $0 >>", {m.look("q 0 1 1 rg 0 0 100 20 re f Q q 1 1 98 18 re W n BT /Helv 12 Tf 2 6 Td (old) Tj ET Q")});
  m.text("v", "/Rect [0 90 100 110] /MK << /BG [1 0 0] >> /AP << /N $0 >>", {m.look("/Im Do /Tx BMC EMC")});
  Doc d(m.bytes());
  for (const char *n : {"t", "u", "v"}) done(d.text(n, "new"), std::string("keeping the background of ") + n);
  File f(d.bytes());
  check(f.look("t").find("0 1 1 rg") != std::string::npos && f.look("t").find("1 0 1 RG") != std::string::npos && f.look("t").find("(old)") == std::string::npos, "both parts stay");
  check(f.look("u").find("0 1 1 rg") != std::string::npos && f.look("u").find("(old)") == std::string::npos, "unmarked text goes, its background stays");
  check(f.look("v").find("/Im") == std::string::npos && f.look("v").find("1 0 0 rg") != std::string::npos, "what isn't a plain shape is drawn anew");
}

static void knowsLimits() {
  Maker m;
  m.text("long", "/Rect [20 200 80 220]");
  m.text("strict", "/Rect [20 170 80 190] /Ff 8388608");
  m.text("few", "/Rect [20 140 80 160] /MaxLen 3");
  m.text("lines", "/Rect [20 100 120 130] /Ff 4096");
  m.text("calc", "/Rect [20 60 80 80] /AA << /F << /S /JavaScript /JS (x) >> >>");
  m.text("flat", "/Rect [20 40 80 45]");
  Doc d(m.bytes());
  const char *text = "a text that is longer than its box";
  Result r = d.text("long", text);
  check(done(r, "too long") && r.flags & QC_FILL_TOO_LONG && std::string(d.at(0).value) == text, "a long text is complete in the file");
  refused(d.text("strict", text), "longer than its box", "no scrolling");
  done(d.text("strict", "short"), "a short text without scrolling");
  refused(d.text("few", "1234"), "at most 3 letters", "too many letters");
  done(d.text("few", "\u00E4\u00F6\u00FC"), "letters are counted, not bytes");
  r = d.text("lines", "one\ntwo\nthree\nfour");
  check(done(r, "too many lines") && r.flags & QC_FILL_TOO_LONG, "too many lines");
  r = d.text("calc", "12");
  check(done(r, "formatted") && r.flags & QC_FILL_SCRIPTS, "a script would react");
  r = d.text("flat", "x");
  check(done(r, "a flat box") && r.flags & QC_FILL_TOO_LONG, "letters higher than the box");
  refused(d.fill({{0, "a", 0, nullptr, 0}, {0, "b", 0, nullptr, 0}}), "twice", "one field twice");
  check(d.text("long", text).message == "Nothing changed.", "the same again");
  qc_fill *f = nullptr;
  qc_field_change bad{99, "x", 0, nullptr, 0};
  check(qc_form_plan(d.form, &bad, 1, -1, &f) == QC_ERR_ARGUMENT && !f, "no such widget");
}

// ---- Fonts -----------------------------------------------------------------

static const char *const kSans = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf";
static const char *const kOther = "/usr/share/fonts/truetype/lato/Lato-Regular.ttf";

static int offer(Doc &d, const char *path) {
  const std::string b = slurp(path);
  return qc_doc_add_font(d.doc, reinterpret_cast<const uint8_t *>(b.data()), b.size(), 0);
}

static void findsLetters() {
  const std::string sans = slurp(kSans);
  if (sans.empty() || !fs::exists(kOther)) return void(printf("  fonts not found, so this part is skipped\n"));
  auto face = qc::Face::open(sans);
  auto subset = [&](Maker &m, const std::u32string &letters) {
    std::vector<qc::NewGlyph> glyphs;
    for (char32_t c : letters) glyphs.push_back({face->gidForUnicode(c), std::u32string(1, c), face->advance(face->gidForUnicode(c))});
    return qc::embedFont(m.pdf, *face, glyphs).dict;
  };
  {
    Maker m;
    m.form.getKey("/DR").getKey("/Font").replaceKey("/Sub", subset(m, U"HeloWrdabcnmst"));
    m.text("t", "/DA (/Sub 12 Tf 0 g)");
    Doc d(m.bytes());
    Result r = d.text("t", "Hello");
    check(done(r, "letters of the subset") && r.letters[0].step == QC_STEP_ORIGINAL && !(r.flags & (QC_FILL_NOT_EMBEDDED | QC_FILL_FONT_CHANGED)), "from the field's own font");
    const std::string was = d.bytes();
    r = d.text("t", "Hello!");
    refused(r, "!", "a letter the subset lacks");
    check(d.bytes() == was && r.letters[5].step == QC_STEP_REFUSED && !r.planned, "nothing changed, and the letter is named");
    const int other = offer(d, kOther);
    r = d.text("t", "Hello!");
    check(r.status == QC_ERR_REFUSED && r.candidates == 1, "a candidate is offered");
    r = d.text("t", "Hello!", 0, other);
    check(done(r, "matched") && r.letters[5].step == QC_STEP_MATCHED && r.letters[0].step == QC_STEP_ORIGINAL && r.flags & QC_FILL_FONT_CHANGED, "only the missing letter is matched");
    offer(d, kSans);
    r = d.text("t", "Hello, World!", 0, other);
    check(done(r, "completed") && r.letters[5].step == QC_STEP_COMPLETED, "the full font completes it: " + r.letters[5].detail);
    r = d.text("t", "\u65E5\u672C", 0, other);
    refused(r, "\u65E5", "letters nobody has");
  }
  {
    // A font with more letters than its encoding reaches.
    Maker m;
    Object program = m.pdf.newStream(sans), widths = Object::newArray();
    for (int c = 32; c < 127; c++) widths.appendItem(Object::newReal(face->advance(face->gidForUnicode(char32_t(c))), 2));
    Object font = m.add("<< /Type /Font /Subtype /TrueType /BaseFont /DejaVuSans /Encoding /WinAnsiEncoding /FirstChar 32 /LastChar 126 /FontDescriptor "
                        "<< /Type /FontDescriptor /FontName /DejaVuSans /Flags 32 /FontBBox [-1021 -463 1793 1232] /ItalicAngle 0 /Ascent 928 /Descent -236 /CapHeight 729 /StemV 80 /FontFile2 $0 >> >>", {program});
    font.replaceKey("/Widths", widths);
    m.form.getKey("/DR").getKey("/Font").replaceKey("/Full", font);
    m.text("t", "/DA (/Full 12 Tf 0 g)");
    Doc d(m.bytes());
    const Result r = d.text("t", "Do \u0416\u0159");
    check(done(r, "letters beyond the encoding") && r.letters[3].step == QC_STEP_ORIGINAL && !(r.flags & QC_FILL_FONT_CHANGED), "an alias of the same font");
    check(r.letters[3].detail.find("didn't use it before") != std::string::npos, "and it says so");
  }
  // Fonts that viewers supply.
  for (const char *encoding : {"", "/Encoding /WinAnsiEncoding", "/Encoding /MacRomanEncoding"})
    for (const char *name : {"Helvetica", "Times-Roman", "Courier", "Helvetica-Bold"}) {
      Maker m;
      m.form.getKey("/DR").getKey("/Font").replaceKey("/F", m.add("<< /Type /Font /Subtype /Type1 /BaseFont /" + std::string(name) + " " + encoding + " >>"));
      m.text("t", "/DA (/F 11 Tf 0 g) /Rect [20 200 280 220]");
      Doc d(m.bytes());
      const Result r = d.text("t", "\u00C4\u00E9\u0142 \u20AC7 \u201Cx\u201D \u0160\u0131");
      check(done(r, std::string(name) + " " + encoding) && r.flags & QC_FILL_NOT_EMBEDDED, "the usual Latin letters of a standard font");
      refused(d.text("t", "\u0416"), "\u0416", "but no others");
    }
  Maker m;
  m.text("t", "/DA (/Nowhere 11 Tf 0 g)");
  m.text("n", "/DA (0 g) /Rect [20 20 120 40]");
  m.text("z", "/DA (/Zapf 11 Tf 0 g) /Rect [20 50 120 70]");
  m.form.getKey("/DR").getKey("/Font").replaceKey("/Zapf", m.add("<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats >>"));
  Doc d(m.bytes());
  const Result r = d.text("t", "hello");
  check(done(r, "a font that isn't there") && r.letters[0].detail.find("doesn't contain the font") != std::string::npos, "and it says so");
  done(d.text("n", "hello"), "no font at all");
  refused(d.text("z", "hello"), "signs instead of letters", "a font of signs");
  for (const char *s : {"\u0645\u0631\u062D\u0628\u0627", "\u0928\u092E", "\U0001F600"}) {
    const Result r = d.text("t", s);
    check(r.status == QC_ERR_REFUSED && !r.letters.empty() && r.letters[0].unsupported && !r.candidates, std::string("no font would help with ") + s);
  }
}

// ---- Second copies, rights, flags ------------------------------------------

static void handlesXfa() {
  Maker m;
  m.text("t", "/V (old)");
  m.form.replaceKey("/XFA", m.val("[(datasets) $0]", {m.pdf.newStream("<t>old secret</t>")}));
  Doc d(m.bytes());
  check(d.info.kind == QC_FORM_WITH_XFA && d.info.can_fill, "a form with a second copy");
  const Result r = d.text("t", "new");
  check(done(r, "hybrid") && r.flags & QC_FILL_DROPS_XFA && !r.consent, "the second copy goes");
  check(d.info.kind == QC_FORM_FIELDS && File(d.bytes()).unpacked().find("old secret") == std::string::npos, "and nothing of it is left");

  m.root.replaceKey("/NeedsRendering", Object::newBool(true));
  Doc e(m.bytes());
  check(e.info.kind == QC_FORM_ONLY_XFA && !e.info.can_fill && std::string(e.info.message).find("Adobe") != std::string::npos && e.info.widget_count == 0, "a form for Adobe's programs only");
  Maker n;
  n.form.replaceKey("/XFA", n.pdf.newStream("<x/>"));
  check(Doc(n.bytes()).info.kind == QC_FORM_ONLY_XFA, "a form without fields");

  Maker u;
  u.text("t");
  Doc f(signedFile(u, "<< /TransformMethod /UR3 /TransformParams << /V /2.2 /Form [/FillIn] >> >>", "", true));
  const Result s = f.text("t", "x");
  check(done(s, "usage rights") && s.flags & QC_FILL_DROPS_USAGE_RIGHTS && !s.consent && !(s.flags & QC_FILL_BREAKS_SIGNATURE), "usage rights go without asking");
  check(!File(f.bytes()).root().hasKey("/Perms"), "and are gone");
}

static void clearsNeedAppearances() {
  Maker m;
  m.text("a");
  m.text("b", "/V (value without a look) /Rect [20 170 280 190]");
  m.text("c", "/V (new) /Rect [20 140 120 160] /AP << /N $0 >>", {m.look("/Tx BMC BT /Helv 12 Tf 2 6 Td (stale) Tj ET EMC")});
  m.text("e", "/V (right) /Rect [20 110 120 130] /AP << /N $0 >>", {m.look("/Tx BMC BT /Helv 12 Tf 2 6 Td (right) Tj ET EMC")});
  m.text("g2", "/V (x) /MK << /BG [0.5] >> /Rect [150 110 250 130] /AP << /N $0 >>", {m.look("q 0.9 0.9 0.9 rg 500 0 9 9 re f Q /Tx BMC EMC")});
  m.widget("/FT /Btn /T (box) /V /Yes /AS /Yes /Rect [20 80 40 100]");
  m.form.replaceKey("/NeedAppearances", Object::newBool(true));
  Doc d(m.bytes());
  done(d.text("a", "x"), "a form that wants new looks");
  File f(d.bytes());
  check(!f.form().hasKey("/NeedAppearances"), "the request goes");
  check(f.look("b").find("<76616C756520>") != std::string::npos, "other fields get the looks they lack");
  check(f.look("c").find("<6E6577>") != std::string::npos && f.look("c").find("stale") == std::string::npos, "and new ones for wrong ones");
  check(f.look("g2").find("0.5 g") != std::string::npos && f.look("g2").find("500 0") == std::string::npos, "the background is the one the form describes");
  check(f.look("e").find("(right)") != std::string::npos, "right ones stay");
  check(f.field("box").getKey("/AP").getKey("/N").hasKey("/Yes"), "boxes get marks");
  check(d.at(5).is_on && std::string(d.at(1).value) == "value without a look", "values stay");

  // One field can't be drawn, so the request has to stay, and what readers would draw has to be possible.
  m.text("g", "/V <FEFF0416> /Rect [20 20 120 40]");
  Doc e(m.bytes());
  done(e.text("a", "x"), "next to a field that can't be drawn");
  check(File(e.bytes()).form().hasKey("/NeedAppearances"), "the request stays");
  if (fs::exists(kSans)) refused(e.text("a", "\u0416", 0, offer(e, kSans)), "its own fonts", "a letter that readers would lose");
}

// ---- Signatures and permissions --------------------------------------------

static void keepsSignatures() {
  auto mdp = [](int p) { return "<< /TransformMethod /DocMDP /TransformParams << /Type /TransformParams /V /1.2 /P " + to_string(p) + " >> >>"; };
  auto fields = [](const std::string &s) { return "<< /TransformMethod /FieldMDP /TransformParams << /Type /TransformParams /V /1.2 " + s + " >> >>"; };
  struct Case {
    const char *what;
    std::string reference, field;
    bool aBreaks, bBreaks;
  };
  const Case cases[] = {{"no rules", "", "", false, false},
                        {"P 1", mdp(1), "", true, true},
                        {"P 2", mdp(2), "", false, false},
                        {"P 3", mdp(3), "", false, false},
                        {"include a", fields("/Action /Include /Fields [(a)]"), "", true, false},
                        {"exclude a", fields("/Action /Exclude /Fields [(a)]"), "", false, true},
                        {"all", fields("/Action /All"), "", true, true},
                        {"lock of the group", "", "/Lock << /Type /SigFieldLock /Action /Include /Fields [(g)] >>", false, true},
                        {"half a name", "", "/Lock << /Type /SigFieldLock /Action /Include /Fields [(g.)] >>", false, false},
                        {"unknown lock", "", "/Lock << /Type /SigFieldLock /Action /Maybe >>", true, true}};
  for (auto &c : cases) {
    Maker m;
    m.text("a");
    Object g = m.group("/T (g)");
    m.kid(g, "/T (b) /FT /Tx /Rect [20 170 120 190]");
    const std::string was = signedFile(m, c.reference, c.field);
    for (const char *name : {"a", "g.b"}) {
      const bool breaks = *name == 'a' ? c.aBreaks : c.bBreaks;
      const std::string what = std::string(c.what) + ", field " + name;
      Doc d(was);
      const bool locked = d.at(d.find(name)).flags & QC_FIELD_LOCKED;
      check(locked == breaks && d.at(d.find(name)).can_fill, what + ": locked");
      Result r = d.text(name, "1");
      if (breaks) {
        check(r.status == QC_ERR_NEEDS_CONSENT && r.consent == QC_ALLOW_BREAK_SIGNATURE && r.flags & QC_FILL_BREAKS_SIGNATURE && !(r.flags & QC_FILL_APPENDED) && d.bytes() == was,
              what + " asks: " + r.message);
        r = d.text(name, "1", QC_ALLOW_BREAK_SIGNATURE);
        check(done(r, what + " with consent") && d.bytes().substr(0, was.size()) != was, what + " is written anew");
      } else {
        check(done(r, what) && r.flags & QC_FILL_APPENDED && !r.consent, what + " needs no consent");
        check(d.bytes().substr(0, was.size()) == was, what + ": the old bytes stay");
        const std::string first = d.bytes();
        done(d.text(name, "22"), what + ", again");
        check(d.bytes().substr(0, first.size()) == first, what + ": so do the new ones");
        same(d.at(d.find(name)).value, "22", what + ": the last value counts");
        check(qc_doc_undo(d.doc) == QC_OK && d.bytes() == first, what + ": undone");
      }
    }
  }
  auto breaks = [](const std::string &bytes, const char *name, const std::string &what) {
    Doc d(bytes);
    const Result r = d.text(name, "1");
    check(r.status == QC_ERR_NEEDS_CONSENT && r.consent == QC_ALLOW_BREAK_SIGNATURE, what + " asks: " + to_string(r.status) + " " + r.message);
    done(d.text(name, "1", QC_ALLOW_BREAK_SIGNATURE), what + " with consent");
  };
  {
    Maker m;
    m.text("a");
    m.form.replaceKey("/XFA", m.pdf.newStream("<x/>"));
    breaks(signedFile(m), "a", "a second copy of the form");
  }
  {
    Maker m;
    m.text("a", "/V (x) /RV (<p>x</p>)");
    breaks(signedFile(m), "a", "formatted text");
  }
  {
    Maker m;
    m.widget("/FT /Tx /T (a)", {}, 0, false);
    breaks(signedFile(m), "a", "a field that isn't listed");
  }
  {
    Maker m;
    m.text("a");
    std::string b = signedFile(m);
    // The cross-reference table is off, so programs have to repair the file.
    b.insert(b.rfind("startxref") + 10, "1");
    breaks(b, "a", "a file that needs repair");
  }
  {
    // Lists: the numbers of the chosen entries stay as they are while the value says enough.
    Maker m;
    m.widget("/FT /Ch /Ff 2097152 /T (list) /Opt [(one) (two) (three)] /V (one) /I [0] /Rect [20 100 120 160]");
    Doc d(signedFile(m));
    const Result r = d.pick("list", {2});
    check(done(r, "a list") && r.flags & QC_FILL_APPENDED && File(d.bytes()).field("list").getKey("/I").unparse() == "[ 0 ]", "the numbers stay");
    same(d.at(0).value, "three", "and the value counts");
    check(d.pick("list", {0, 1}).status == QC_ERR_NEEDS_CONSENT, "two entries need the numbers");
  }
}

static void respectsPermissions() {
  struct Case {
    bool annotate, form, other;
    bool may;
  };
  for (const Case &c : {Case{false, true, false, true}, Case{true, false, false, true}, Case{false, false, false, false}, Case{true, true, true, true}})
    for (int revision : {4, 6}) {
      Maker m;
      m.text("a", "/V (old)");
      const std::string was = m.bytes([&](QPDFWriter &w) {
        if (revision == 4) w.setR4EncryptionParametersInsecure("", "owner", true, true, false, c.annotate, c.form, c.other, qpdf_r3p_none, true, true);
        else w.setR6EncryptionParameters("", "owner", true, true, false, c.annotate, c.form, c.other, qpdf_r3p_none, true);
      });
      const std::string what = "revision " + to_string(revision) + (c.annotate ? " annotate" : "") + (c.form ? " form" : "") + (c.other ? " other" : "");
      Doc d(was);
      qc_doc_info info;
      qc_doc_get_info(d.doc, &info);
      check(info.can_edit == c.other && d.info.can_fill == c.may, what + ": what is allowed");
      const Result r = d.text("a", "new");
      if (!c.may) {
        refused(r, "doesn't allow", what, QC_ERR_PERMISSION);
        Doc owner(was, "owner");
        done(owner.text("a", "new"), what + ", with the owner's password");
        continue;
      }
      if (!done(r, what)) continue;
      File a(was), b(d.bytes());
      int ra, pa, va, rb, pb, vb;
      QPDF::encryption_method_e none, strings, streams;
      check(a.pdf.isEncrypted(ra, pa, va, none, strings, streams) && b.pdf.isEncrypted(rb, pb, vb, none, strings, streams) && ra == rb && pa == pb && va == vb,
            what + ": the same protection");
      same(b.field("a").getKey("/V").getUTF8Value(), "new", what + ": readable");
      check(d.bytes().find("(new)") == std::string::npos, what + ": encrypted");
      Doc owner(d.bytes(), "owner");
      check(owner.doc && std::string(owner.at(0).value) == "new", what + ": the owner's password still works");
      // Undo in the app goes through a stored file.
      const fs::path old = gDir / "old.pdf";
      std::ofstream(old, std::ios::binary | std::ios::trunc) << was;
      check(qc_doc_replace(d.doc, old.c_str()) == QC_OK, what + ": an older state is taken back");
      d.read();
      same(d.at(0).value, "old", what + ": older state");
    }
}

static void keepsHistory() {
  Maker m;
  m.text("a", "/V (1)");
  Doc d(m.bytes());
  qc_form *stale = nullptr;
  qc_form_open(d.doc, &stale);
  qc_fill *f = nullptr;
  qc_field_change c{0, "3", 0, nullptr, 0};
  qc_form_plan(stale, &c, 1, -1, &f);
  done(d.text("a", "2"), "first");
  qc_fill *late = nullptr;
  qc_edit_result r;
  check(qc_form_plan(stale, &c, 1, -1, &late) == QC_ERR_STALE && !late && qc_fill_apply(f, 0, &r) == QC_ERR_STALE, "old forms and plans are stale");
  qc_fill_free(f);
  qc_form_free(stale);
  check(qc_doc_undo(d.doc) == QC_OK, "undo");
  d.read();
  same(d.at(0).value, "1", "undone");
  check(qc_doc_redo(d.doc) == QC_OK, "redo");
  d.read();
  same(d.at(0).value, "2", "redone");
  check(qc_form_open(nullptr, nullptr) == QC_ERR_ARGUMENT && qc_form_get_widget(d.form, 7, nullptr) == QC_ERR_ARGUMENT && qc_fill_apply(nullptr, 0, &r) == QC_ERR_ARGUMENT, "wrong arguments");
}

// ---- Damage between writing and checking -----------------------------------

static std::function<void(QPDF &)> gSabotage;
static int gWrites = 0;
#ifdef CAN_SABOTAGE
extern "C" std::string __real__ZN2qc8writePdfB5cxx11ER4QPDF(QPDF &pdf);
extern "C" std::string __wrap__ZN2qc8writePdfB5cxx11ER4QPDF(QPDF &pdf) {
  // The first file written is the result, the second the one without letters.
  if (gSabotage && gWrites++ == 0) gSabotage(pdf);
  return __real__ZN2qc8writePdfB5cxx11ER4QPDF(pdf);
}

static void noticesDamage() {
  auto fieldOf = [](QPDF &pdf, int i) { return pdf.getRoot().getKey("/AcroForm").getKey("/Fields").getArrayItem(i); };
  auto edit = [](Object look, const std::string &from, const std::string &to) {
    std::string s = File::data(look);
    const size_t at = s.find(from);
    if (at == std::string::npos) return void(check(false, "nothing to damage: " + from));
    look.replaceStreamData(s.replace(at, from.size(), to), Object::newNull(), Object::newNull());
  };
  auto lookOf = [&](QPDF &pdf, int i) { return fieldOf(pdf, i).getKey("/AP").getKey("/N"); };
  const std::vector<std::pair<const char *, std::function<void(QPDF &)>>> cases = {
      {"another value", [&](QPDF &p) { fieldOf(p, 0).replaceKey("/V", Object::newString("Hullo")); }},
      {"another field's value", [&](QPDF &p) { fieldOf(p, 1).replaceKey("/V", Object::newString("x")); }},
      {"another field's look", [&](QPDF &p) { edit(lookOf(p, 1), "(other)", "(othex)"); }},
      {"another letter", [&](QPDF &p) { edit(lookOf(p, 0), "<48656C6C6F>", "<48656C6C70>"); }},
      {"a letter more", [&](QPDF &p) { edit(lookOf(p, 0), "<48656C6C6F>", "<48656C6C6F21>"); }},
      {"a letter less", [&](QPDF &p) { edit(lookOf(p, 0), "<48656C6C6F>", "<48656C6C>"); }},
      {"another place", [&](QPDF &p) { edit(lookOf(p, 0), " Td", " Td 1 0 Td"); }},
      {"another size", [&](QPDF &p) { edit(lookOf(p, 0), " 12 Tf", " 12.5 Tf"); }},
      {"another colour", [&](QPDF &p) { edit(lookOf(p, 0), "0 g\n", "1 0 0 rg\n"); }},
      {"covered letters", [&](QPDF &p) { edit(lookOf(p, 0), "EMC", "0.9 g 0 0 30 20 re f EMC"); }},
      {"clipped letters", [&](QPDF &p) { edit(lookOf(p, 0), " re W n", " re W n 0 0 20 20 re W n"); }},
      {"a moved box", [&](QPDF &p) { fieldOf(p, 0).replaceKey("/Rect", Object::parse("[20 205 120 225]")); }},
      {"another turn", [&](QPDF &p) { lookOf(p, 0).getDict().replaceKey("/Matrix", Object::parse("[-1 0 0 -1 100 20]")); }},
      {"a hidden field", [&](QPDF &p) { fieldOf(p, 0).replaceKey("/F", Object::newInteger(2)); }},
      {"something else on the page", [&](QPDF &p) { Object(p.getAllPages().at(0)).replaceKey("/Contents", p.newStream("BT /Helv 10 Tf 20 280 Td (A farm) Tj ET")); }},
      {"a lost page", [&](QPDF &p) { p.removePage(p.getAllPages().at(1)); }},
      {"an old formatted value", [&](QPDF &p) { fieldOf(p, 0).replaceKey("/RV", Object::newString("<p>old</p>")); }},
      {"an old look", [&](QPDF &p) { fieldOf(p, 0).getKey("/AP").replaceKey("/D", lookOf(p, 1)); }},
      {"another default", [&](QPDF &p) { fieldOf(p, 0).replaceKey("/DV", Object::newString("x")); }},
      {"a box that isn't on", [&](QPDF &p) { fieldOf(p, 2).replaceKey("/AS", Object::newName("/Off")); }},
      {"a font of other shapes", [&](QPDF &p) { lookOf(p, 0).getDict().getKey("/Resources").getKey("/Font").getKey("/Helv").replaceKey("/Encoding", Object::parse("<< /Differences [72 /X] >>")); }},
      {"metadata", [&](QPDF &p) { p.getTrailer().replaceKey("/Info", p.makeIndirectObject(Object::parse("<< /Title (x) >>"))); }}};
  for (auto &[what, damage] : cases) {
    Maker m;
    m.page();
    m.text("a", "/DV (default)");
    m.text("b", "/V (other) /Rect [20 170 120 190] /AP << /N $0 >>", {m.look("/Tx BMC BT /Helv 12 Tf 2 6 Td (other) Tj ET EMC")});
    m.widget("/FT /Btn /T (box) " + m.states("Yes") + "/AS /Off /Rect [20 140 40 160]");
    Doc d(m.bytes());
    const std::string was = d.bytes();
    gSabotage = damage;
    gWrites = 0;
    const Result r = d.fill({{0, "Hello", 0, nullptr, 0}, {2, nullptr, 1, nullptr, 0}});
    gSabotage = nullptr;
    check(r.status == QC_ERR_VERIFY && d.bytes() == was, std::string("noticed: ") + what + " (" + to_string(r.status) + " " + r.message + ")");
  }
}
#endif

// ---- Hostile files ---------------------------------------------------------

static void survivesHostility() {
  struct Case {
    const char *what, *extra;
  };
  for (const Case &c : {Case{"NaN box", "/Rect [nan 0 1e400 20]"}, Case{"huge box", "/Rect [-1e9 -1e9 1e9 1e9]"}, Case{"large box", "/Rect [-9000 -9000 9000 9000]"},
                        Case{"turned round box", "/Rect [120 220 20 200]"}, Case{"flat box", "/Rect [20 20 120 20]"}, Case{"tiny box", "/Rect [20 20 21.5 21.5]"}, Case{"short box list", "/Rect [1 2]"},
                        Case{"huge MaxLen", "/MaxLen 99999999999 /Ff 16777216"}, Case{"large MaxLen", "/MaxLen 100000 /Ff 16777216 /MK << /BC [0] >>"}, Case{"negative MaxLen", "/MaxLen -5 /Ff 16777216"},
                        Case{"huge size", "/DA (/Helv 1e30 Tf 0 g)"}, Case{"large size", "/DA (/Helv 1500 Tf 0 g)"}, Case{"negative size", "/DA (/Helv -12 Tf 0 g)"}, Case{"broken DA", "/DA (/Helv Tf [ << 12 ) /X"},
                        Case{"huge border", "/BS << /W 1e9 >> /MK << /BC [0] >>"}, Case{"negative border", "/BS << /W -3 >> /MK << /BC [0] >>"}, Case{"odd turn", "/MK << /R 1e300 >>"}, Case{"odd colours", "/MK << /BG [5 -5 (x)] /BC [1 2] >>"},
                        Case{"evil name", "/DA (/H#00#28#29#2F 12 Tf 0 g)"}, Case{"value is a list", "/V [[(x)] 5]"}, Case{"value is a number", "/V 5"}, Case{"odd flags", "/Ff (x) /F (y) /Q 77"}, Case{"odd looks", "/AP 5 /MK 7 /BS [] /AA (x)"}}) {
    Maker m;
    try {
      m.text("t", c.extra);
    } catch (std::exception &) {
      // Written as text, because qpdf doesn't take such numbers.
      std::string e = c.extra;
      for (size_t at; (at = e.find("nan")) != std::string::npos;) e.replace(at, 3, "(n)");
      for (size_t at; (at = e.find("1e400")) != std::string::npos;) e.replace(at, 5, "99999999999999999999");
      try {
        m.text("t", e);
      } catch (std::exception &) {
        m.text("t");
      }
    }
    m.text("good", "/Rect [150 20 250 40]");
    Doc d(m.bytes());
    if (d.find("t") >= 0) {
      const Result r = d.text("t", "hello 1");
      check(r.status == QC_OK || ((r.status == QC_ERR_REFUSED || r.status == QC_ERR_VERIFY) && !r.message.empty()), std::string(c.what) + ": " + to_string(r.status) + " " + r.message);
    }
    done(d.text("good", "fine"), std::string("the field next to ") + c.what);
  }
  // Many fields, and values that all of them inherit.
  Maker m;
  Object g = m.group("/T (g) /FT /Ch /Opt [] /V (" + std::string(200000, 'v') + ")");
  for (int i = 0; i < 20000; i++) g.getKey("/Opt").appendItem(Object::newString("option " + to_string(i)));
  for (int i = 0; i < 20000; i++) m.kid(g, "/T (" + to_string(i) + ") /Rect [" + to_string(i % 200) + " 20 " + to_string(i % 200 + 50) + " 40]");
  const auto start = std::chrono::steady_clock::now();
  Doc d(m.bytes());
  const double took = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
  check(d.doc && took < 30, "20000 fields with 20000 inherited options take " + to_string(took) + " s");
  struct rusage u;
  getrusage(RUSAGE_SELF, &u);
  check(u.ru_maxrss < 3000000, "memory stays below 3 GB: " + to_string(u.ru_maxrss / 1024) + " MB");

  Maker n;
  for (int i = 0; i < 60000; i++) n.form.getKey("/Fields").appendItem(n.add("<< /FT /Tx /T (" + to_string(i) + ") /Type /Annot /Subtype /Widget /Rect [20 20 60 40] >>"));
  n.pages[0].replaceKey("/Annots", n.form.getKey("/Fields"));
  Doc e(n.bytes());
  check(e.doc && !e.info.can_fill && std::string(e.info.message).find("too many") != std::string::npos, "too many fields are refused");
}

static std::string richForm() {
  Maker m;
  m.page("/Rotate 90 /Tabs /R");
  m.text("a", "/V (old) /MK << /BC [0] /BG [1] >> /AP << /N $0 >>", {m.look("/Tx BMC BT /Helv 12 Tf 2 6 Td (old) Tj ET EMC")});
  m.text("p", "/Ff 4096 /Rect [20 100 150 160] /DA (/Helv 0 Tf 0 0 1 rg)");
  m.text("c", "/Ff 16777216 /MaxLen 6 /Rect [20 70 150 90]");
  m.widget("/FT /Ch /Ff 2097152 /T (list) /Opt [[(1) (one)] (two) (three)] /I [1] /V (two) /Rect [180 100 280 160]");
  m.widget("/FT /Ch /Ff 393216 /T (drop) /Opt [(x) (y)] /Rect [180 70 280 90]");
  Object r = m.group("/T (r) /FT /Btn /Ff 32768");
  m.kid(r, m.states("0") + "/AS /Off /Rect [20 20 40 40]");
  m.kid(r, "/Rect [50 20 70 40] /MK << /R 90 /BC [1 0 0] >>", {}, 1);
  m.widget("/FT /Btn /T (b) " + m.states("On") + "/AS /On /V /On /Rect [80 20 100 40]");
  m.form.replaceKey("/NeedAppearances", Object::newBool(true));
  return m.bytes();
}

static void fuzz(int count, unsigned first, const std::vector<std::string> &files) {
  std::vector<std::string> seeds;
  for (auto &f : files) seeds.push_back(slurp(f));
  if (seeds.empty()) {
    seeds.push_back(richForm());
    Maker m;
    m.text("a");
    m.text("b", "/Rect [20 20 120 40]");
    seeds.push_back(signedFile(m));
  }
  int opened = 0, filled = 0;
  for (int i = 0; i < count; i++) {
    std::mt19937 random(first + unsigned(i));
    snprintf(gNow, sizeof gNow, "fuzz seed %u", first + unsigned(i));
    alarm(120);
    std::string b = seeds[size_t(i) % seeds.size()];
    auto pick = [&](size_t n) { return size_t(random() % n); };
    for (int k = 0, n = 1 + int(pick(6)); k < n; k++) {
      const size_t at = pick(b.size());
      switch (pick(6)) {
        case 0: b[at] = char(random()); break;
        case 1: b.erase(at, 1 + pick(30)); break;
        case 2: b.insert(at, b.substr(pick(b.size()), pick(60))); break;
        case 3: {  // another number
          const size_t digit = b.find_first_of("0123456789", at);
          static const char *const kNumbers[] = {"0", "-1", "99999999", "1e9", "4294967296", "0.00001", "-99999999999999999999"};
          if (digit != std::string::npos) b.replace(digit, 1, kNumbers[pick(7)]);
          break;
        }
        case 4: {  // another reference
          const size_t ref = b.find(" 0 R", at);
          if (ref != std::string::npos && ref > 1) b[ref - 1] = char('0' + pick(10));
          break;
        }
        default: {  // another key
          static const char *const kKeys[] = {"/Kids", "/Parent", "/V", "/Opt", "/AP", "/N", "/Rect", "/FT", "/DA", "/MK", "/T", "/Ff"};
          const size_t key = b.find(kKeys[pick(12)], at);
          if (key != std::string::npos) b.replace(key, 2, kKeys[pick(12)]);
        }
      }
    }
    Doc d(b);
    if (!d.doc) continue;
    opened++;
    for (int w = 0; w < std::min(d.info.widget_count, 4); w++) {
      const qc_widget_info x = d.at(w);
      const int one = 0;
      const Result r = x.type == QC_FIELD_TEXT ? d.fill({{w, "A\u00E9 7", 0, nullptr, 0}}, QC_ALLOW_BREAK_SIGNATURE)
                       : x.option_count > 0    ? d.fill({{w, nullptr, 0, &one, 1}}, QC_ALLOW_BREAK_SIGNATURE)
                                               : d.fill({{w, nullptr, !x.is_on, nullptr, 0}}, QC_ALLOW_BREAK_SIGNATURE);
      if (r.status != QC_OK || r.message == "Nothing changed.") {
        check(!r.message.empty() || r.status == QC_ERR_INTERNAL, std::string(gNow) + " gives no reason");
        continue;
      }
      filled++;
      Doc again(d.bytes());
      check(again.doc && again.info.widget_count == d.info.widget_count, std::string(gNow) + ": the saved file opens");
    }
  }
  printf("fuzz: %d files, %d opened, %d fills\n", count, opened, filled);
  check(filled > count / 10, "enough fills: " + to_string(filled));
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  setvbuf(stdout, nullptr, _IOLBF, 0);
  gDir = argv[1];
  fs::create_directories(gDir);
  std::string only;
  int count = 0;
  unsigned seed = 1;
  std::vector<std::string> files;
  for (int i = 2; i < argc; i++) {
    const std::string a = argv[i];
    if (a == "--only" && i + 1 < argc) only = argv[++i];
    else if (a == "--fuzz" && i + 1 < argc) count = atoi(argv[++i]);
    else if (a == "--seed" && i + 1 < argc) seed = unsigned(strtoul(argv[++i], nullptr, 10));
    else files.push_back(a);
  }
  for (int s : {SIGSEGV, SIGABRT, SIGALRM, SIGBUS, SIGFPE})
    signal(s, [](int n) {
      const char *what = n == SIGALRM ? "HANGS: " : "CRASHED: ";
      (void)!::write(1, what, strlen(what));
      (void)!::write(1, gNow, strlen(gNow));
      (void)!::write(1, "\n", 1);
      _exit(3);
    });
  const std::vector<std::pair<const char *, void (*)()>> groups = {
      {"fields", readsFields}, {"order", readsOrder}, {"trees", survivesBrokenTrees}, {"buttons", readsButtons}, {"marks", drawsButtons}, {"choices", fillsChoices},
      {"values", writesValues}, {"places", placesText}, {"limits", knowsLimits}, {"letters", findsLetters}, {"xfa", handlesXfa}, {"looks", clearsNeedAppearances},
      {"signatures", keepsSignatures}, {"permissions", respectsPermissions}, {"history", keepsHistory},
#ifdef CAN_SABOTAGE
      {"damage", noticesDamage},
#endif
      {"hostile", survivesHostility}};
  if (count > 0) {
    fuzz(count, seed, files);
  } else {
    for (auto &[name, run] : groups) {
      if (!only.empty() && only != name) continue;
      snprintf(gNow, sizeof gNow, "%s", name);
      const int before = gFailures, checks = gChecks;
      alarm(300);
      const auto start = std::chrono::steady_clock::now();
      run();
      printf("%-12s %4d checks, %d failed, %.1f s\n", name, gChecks - checks, gFailures - before, std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count());
    }
  }
  printf("%d checks, %d failed\n", gChecks, gFailures);
  return gFailures ? 1 : 0;
}
