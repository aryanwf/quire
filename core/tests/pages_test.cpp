// Makes new files out of the pages of synthetic ones, and tries to break it.
// usage: pages_test WORKDIR [--only GROUP] [--fuzz COUNT [--seed FIRST] [--corpus FOLDER]]
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <map>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <qpdf/QPDFPageLabelDocumentHelper.hh>
#include <qpdf/QPDFPageObjectHelper.hh>
#include <qpdf/QPDFWriter.hh>
#include <qpdf/QUtil.hh>
#include <random>
#include <set>
#include <string>

#include "pages.h"

namespace fs = std::filesystem;
using Object = QPDFObjectHandle;
using Item = qc_page_item;
using Strings = std::vector<std::string>;
using Objects = std::vector<Object>;
using std::to_string;

static fs::path gDir;
static int gChecks = 0, gFailures = 0;
static double gSlowest = 0;
static std::string gSlowestName;
static char gNow[200];  // what is running, for a crash or a hang

static bool check(bool ok, const std::string &what) {
  gChecks++;
  if (!ok) gFailures++, printf("FAILED %s\n", what.c_str());
  return ok;
}
template <class A, class B>
static bool same(const A &got, const B &want, const std::string &what) {
  return check(got == want, what + ": got " + to_string(got) + ", wanted " + to_string(want));
}
static std::string joined(const Strings &list) {
  std::string out;
  for (auto &s : list) out += (out.empty() ? "" : ", ") + s;
  return out;
}
static bool same(const Strings &got, const Strings &want, const std::string &what) {
  return check(got == want, what + ": got [" + joined(got) + "], wanted [" + joined(want) + "]");
}

static std::string slurp(const fs::path &p) {
  std::ifstream f(p, std::ios::binary);
  return {std::istreambuf_iterator<char>(f), {}};
}
static fs::path spill(const std::string &name, const std::string &bytes) {
  std::ofstream(gDir / name, std::ios::binary | std::ios::trunc) << bytes;
  return gDir / name;
}
static size_t filesIn(const fs::path &d) { return size_t(std::distance(fs::directory_iterator(d), {})); }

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

static std::string say(const std::string &text) { return "BT /F1 18 Tf 20 150 Td (" + text + ") Tj ET\n"; }

// A document under construction. In PDF source, $0, $1 ... stand for the given objects.
struct Maker {
  QPDF pdf;
  Objects pages;
  Object font, root;

  // Pages that say "name-0", "name-1" ...
  explicit Maker(const std::string &name = "", int count = 0) {
    pdf.emptyPDF();
    root = pdf.getRoot();
    font = add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    for (int i = 0; i < count; i++) page(say(name + "-" + to_string(i)));
  }
  Object val(std::string s, const Objects &args = {}) {
    if (s.size() == 2 && s[0] == '$') return args[size_t(s[1] - '0')];
    for (size_t i = args.size(); i-- > 0;)
      for (size_t at; (at = s.find("$" + to_string(i))) != std::string::npos;) s.replace(at, 1 + to_string(i).size(), args[i].unparse());
    return Object::parse(&pdf, s);
  }
  Object add(const std::string &s, const Objects &args = {}) { return pdf.makeIndirectObject(val(s, args)); }
  Object stream(const std::string &data, const std::string &dict = "<< >>", const Objects &args = {}) {
    Object s = pdf.newStream(data);
    s.replaceDict(val(dict, args));
    return s;
  }
  Object form(const std::string &data, const std::string &extra = "", const Objects &args = {}) {
    return stream(data, "<< /Type /XObject /Subtype /Form /BBox [0 0 200 200] " + extra + " >>", args);
  }
  Object image(const std::string &pixels, const std::string &extra = "", const Objects &args = {}) {
    std::string data = pixels;
    data.resize(8 * 8, '\x55');
    return stream(data, "<< /Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceGray /BitsPerComponent 8 " + extra + " >>", args);
  }
  Object page(const std::string &content, const std::string &extra = "", const Objects &args = {}) {
    Object p = val("<< /Type /Page " + extra + " >>", args);
    if (!p.hasKey("/MediaBox")) p.replaceKey("/MediaBox", val("[0 0 200 200]"));
    if (!p.hasKey("/Resources")) p.replaceKey("/Resources", val("<< /Font << /F1 $0 >> >>", {font}));
    if (!p.hasKey("/Contents")) p.replaceKey("/Contents", stream(content));
    pages.push_back(pdf.makeIndirectObject(p));
    return pages.back();
  }
  void set(Object holder, const std::string &key, const std::string &s, const Objects &args = {}) { holder.replaceKey(key, val(s, args)); }
  Object annotate(Object page, const std::string &s, const Objects &args = {}) {
    Object a = add("<< /Type /Annot /Rect [10 10 60 30] " + s + " >>", args);
    if (!page.hasKey("/Annots")) page.replaceKey("/Annots", Object::newArray());
    page.getKey("/Annots").appendItem(a);
    return a;
  }
  Object link(Object page, const std::string &s, const Objects &args = {}) { return annotate(page, "/Subtype /Link " + s, args); }
  // A text field with one look.
  Object field(Object page, const std::string &name, const std::string &value, const std::string &extra = "", const Objects &args = {}) {
    Object look = form("/Tx BMC BT /Helv 10 Tf 2 5 Td (" + value + ") Tj ET EMC", "/Resources << /Font << /Helv $0 >> >>", {font});
    Object f = annotate(page, "/Subtype /Widget /F 4 /FT /Tx /T (" + name + ") /V (" + value + ") " + extra, args);
    set(f, "/AP", "<< /N $0 >>", {look});
    f.replaceKey("/P", page);
    return f;
  }
  void acroForm(const Objects &fields, const std::string &extra = "", const Objects &args = {}) {
    Object f = add("<< " + extra + " >>", args);
    if (!f.hasKey("/DA")) set(f, "/DA", "(/Helv 12 Tf 0 g)");
    if (!f.hasKey("/DR")) set(f, "/DR", "<< /Font << /Helv $0 >> >>", {font});
    f.replaceKey("/Fields", Object::newArray(fields));
    root.replaceKey("/AcroForm", f);
  }
  // Entries of an outline level. Give a parent's kids after making it.
  Object entry(const std::string &title, const std::string &extra = "", const Objects &args = {}) { return add("<< /Title (" + title + ") " + extra + " >>", args); }
  void kids(Object parent, const Objects &list, bool open) {
    int shown = 0;
    for (size_t i = 0; i < list.size(); i++) {
      Object o = list[i];
      o.replaceKey("/Parent", parent);
      if (i) o.replaceKey("/Prev", list[i - 1]);
      if (i + 1 < list.size()) o.replaceKey("/Next", list[i + 1]);
      shown += 1;
      if (Object c = o.getKey("/Count"); c.isInteger() && c.getIntValue() > 0) shown += c.getIntValueAsInt();
    }
    parent.replaceKey("/First", list.front());
    parent.replaceKey("/Last", list.back());
    parent.replaceKey("/Count", Object::newInteger(open ? shown : -shown));
  }
  void outline(const Objects &top) {
    Object o = add("<< /Type /Outlines >>");
    kids(o, top, true);
    root.replaceKey("/Outlines", o);
  }
  // Document > one paragraph per page, each with a marked part 0. Pages have to draw it.
  Objects tag(const std::string &elementExtra = "", const std::string &rootExtra = "") {
    Object tree = add("<< /Type /StructTreeRoot " + rootExtra + " >>"), doc = add("<< /Type /StructElem /S /Document /P $0 >>", {tree});
    Objects out;
    std::vector<Object> nums;
    for (size_t i = 0; i < pages.size(); i++) {
      out.push_back(add("<< /Type /StructElem /S /P /P $0 /Pg $1 /K 0 " + elementExtra + " >>", {doc, pages[i]}));
      pages[i].replaceKey("/StructParents", Object::newInteger((long long)(i)));
      nums.push_back(Object::newInteger((long long)(i)));
      nums.push_back(val("[$0]", {out.back()}));
    }
    doc.replaceKey("/K", Object::newArray(out));
    tree.replaceKey("/K", doc);
    tree.replaceKey("/ParentTree", pdf.makeIndirectObject(Object::newDictionary({{"/Nums", Object::newArray(nums)}})));
    root.replaceKey("/StructTreeRoot", tree);
    set(root, "/MarkInfo", "<< /Marked true >>");
    return out;
  }
  Object tree() const { return const_cast<Object &>(root).getKey("/StructTreeRoot"); }
  std::string bytes(const std::function<void(QPDFWriter &)> &setup = {}) {
    Object tree = root.getKey("/Pages");
    for (auto &p : pages) p.replaceKey("/Parent", tree);
    tree.replaceKey("/Kids", Object::newArray(pages));
    tree.replaceKey("/Count", Object::newInteger((long long)(pages.size())));
    return write(pdf, setup);
  }
};
static std::string plain(const std::string &name, int count) { return Maker(name, count).bytes(); }

// Marked content with a number, for tags.
static std::string marked(const std::string &text, int mark = 0) { return "/P << /MCID " + to_string(mark) + " >> BDC " + say(text) + "EMC\n"; }

// A bit of everything on every page, all of it valid.
static std::string rich(const std::string &name, int count, bool compact = false) {
  Maker m;
  auto picture = m.image(name);
  Object on = m.add("<< /Type /OCG /Name (Shown) >>"), off = m.add("<< /Type /OCG /Name (Hidden) >>");
  for (int i = 0; i < count; i++) {
    const std::string id = name + "-" + to_string(i);
    m.page(marked(id) + marked("also " + id, 1) + "/OC /On BDC 0 0.5 0 rg 20 60 30 30 re f EMC /OC /Off BDC 1 0 0 rg 60 60 30 30 re f EMC\nq 30 0 0 30 100 60 cm /Im Do Q\n",
           "/Resources << /Font << /F1 $0 >> /XObject << /Im $1 >> /Properties << /On $2 /Off $3 >> >>", {m.font, picture, on, off});
  }
  auto tags = m.tag();
  Object numbers = m.tree().getKey("/ParentTree").getKey("/Nums");
  Object radio = m.add("<< /FT /Btn /Ff 49152 /T (choice) /V /c0 >>");
  Objects fields{radio}, buttons, chapters, beads;
  std::string names = "[";
  for (int i = 0; i < count; i++) {
    Object p = m.pages[i], next = m.pages[(i + 1) % count];
    numbers.getArrayItem(2 * i + 1).appendItem(tags[i]);
    Object l = m.link(p, "/Dest [$0 /XYZ 10 20 0] /StructParent " + to_string(100 + i), {next});
    numbers.appendItem(Object::newInteger(100 + i));
    numbers.appendItem(tags[i]);
    tags[i].replaceKey("/K", m.val("[0 1 << /Type /OBJR /Obj $0 >>]", {l}));
    m.link(p, "/A << /S /GoTo /D (sec." + to_string((i + 2) % count) + ") >>");
    m.link(p, "/A << /S /URI /URI (https://example.com/" + name + to_string(i) + ") >>");
    Object note = m.annotate(p, "/Subtype /Text /Contents (note " + name + to_string(i) + ") /P $0", {p});
    Object popup = m.annotate(p, "/Subtype /Popup /Parent $0", {note}), reply = m.annotate(p, "/Subtype /Text /Contents (yes) /IRT $0", {note});
    note.replaceKey("/Popup", popup);
    fields.push_back(m.field(p, "text" + to_string(i), name + to_string(i)));
    Object look = m.form("0 0 10 10 re f");
    buttons.push_back(m.annotate(p, "/Subtype /Widget /F 4 /Parent $0 /P $1 /AS " + std::string(i ? "/Off" : "/c0") + " /AP << /N << /c" + to_string(i) + " $2 /Off $3 >> >>",
                                 {radio, p, look, m.form("0 0 10 10 re S")}));
    auto chapter = m.entry(name + " " + to_string(i), "/Dest [$0 /Fit]", {p});
    m.kids(chapter, {m.entry(name + " part " + to_string(i), "/A << /S /GoTo /D (sec." + to_string(i) + ") >>")}, i % 2);
    chapters.push_back(chapter);
    names += "(sec." + to_string(i) + ") [" + p.unparse() + " /FitH 100]";
    beads.push_back(m.add("<< /Type /Bead /P $0 /R [10 10 50 50] >>", {p}));
    p.replaceKey("/B", m.val("[$0]", {beads.back()}));
  }
  radio.replaceKey("/Kids", Object::newArray(buttons));
  m.acroForm(fields, "/CO [$0]", {fields[1]});
  m.outline(chapters);
  Object thread = m.add("<< /F $0 /I << /Title (" + name + ") >> >>", {beads[0]});
  for (int i = 0; i < count; i++) {
    beads[i].replaceKey("/N", beads[(i + 1) % count]);
    beads[i].replaceKey("/V", beads[(i + count - 1) % count]);
  }
  beads[0].replaceKey("/T", thread);
  m.set(m.root, "/Threads", "[$0]", {thread});
  Object file = m.add("<< /Type /Filespec /F (data.txt) /UF (data.txt) /EF << /F $0 >> >>", {m.stream("data of " + name, "<< /Type /EmbeddedFile >>")});
  m.root.replaceKey("/Names", m.add("<< /Dests << /Names " + names + "] >> /EmbeddedFiles << /Names [(data.txt) $0] >> >>", {file}));
  m.root.replaceKey("/OCProperties", m.val("<< /OCGs [$0 $1] /D << /Order [$0 $1] /OFF [$1] >> >>", {on, off}));
  m.set(m.root, "/PageLabels", "<< /Nums [0 << /S /r >> 1 << /S /D /P (" + name + ") >>] >>");
  m.pdf.getTrailer().replaceKey("/Info", m.add("<< /Title (" + name + ") >>"));
  return m.bytes([&](QPDFWriter &w) {
    w.setObjectStreamMode(compact ? qpdf_o_generate : qpdf_o_disable);
    w.setCompressStreams(compact);
  });
}

// ---- Calls -----------------------------------------------------------------

static Item at(int source, int page, int turn = 0) { return {source, page, turn, QC_CROP_KEEP, 0, 0, 0, 0, 0, 0}; }
static Item blank(double w, double h, int turn = 0) { return {QC_BLANK_PAGE, 0, turn, QC_CROP_KEEP, 0, 0, 0, 0, w, h}; }
static Item crop(int source, int page, double l, double t, double r, double b, int turn = 0) { return {source, page, turn, QC_CROP_SET, l, t, r, b, 0, 0}; }
static Item uncrop(int source, int page, int turn = 0) { return {source, page, turn, QC_CROP_NONE, 0, 0, 0, 0, 0, 0}; }
static std::vector<Item> all(int source, int count) {
  std::vector<Item> out;
  for (int i = 0; i < count; i++) out.push_back(at(source, i));
  return out;
}
static std::vector<Item> operator+(std::vector<Item> a, const std::vector<Item> &b) { return a.insert(a.end(), b.begin(), b.end()), a; }

struct Out {
  qc_pages_result r{};
  std::string bytes;
  std::shared_ptr<QPDF> pdf = std::make_shared<QPDF>();
  Objects pages;
  Object root, form;
  explicit operator bool() const { return r.status == QC_PAGES_OK; }
  int pageOf(Object o) const {
    for (size_t i = 0; i < pages.size(); i++)
      if (o.isIndirect() && o.getObjGen() == const_cast<Object &>(pages[i]).getObjGen()) return int(i);
    return -1;
  }
  Object annot(size_t page, int n) const { return const_cast<Object &>(pages.at(page)).getKey("/Annots").getArrayItem(n); }
};

static Objects listOf(Object o) { return o.isArray() ? o.getArrayAsVector() : o.isNull() ? Objects{} : Objects{o}; }
static std::string dataOf(Object stream) {
  auto b = stream.getStreamData(qpdf_dl_all);
  return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
}
static std::string contents(Object page) {
  std::string out;
  for (auto &s : listOf(page.getKey("/Contents"))) out += dataOf(s) + "\n";
  return out;
}
// The first words each page says.
static Strings texts(const Out &o) {
  Strings out;
  for (auto p : o.pages) {
    std::string c = contents(p);
    size_t from = c.find('('), to = c.find(')', from);
    out.push_back(from == std::string::npos ? "" : c.substr(from + 1, to - from - 1));
  }
  return out;
}

static std::string invalid(const Out &o);

// Makes a file and expects what always holds: sources untouched, nothing left behind, and a valid result.
enum { Lenient = 1 };
static Out make(const std::string &what, const Strings &sources, const std::vector<Item> &items, uint32_t options = 0,
                qc_pages_status want = QC_PAGES_OK, int flags = 0) {
  static int folders = 0;
  const fs::path folder = gDir / ("out" + to_string(folders++));
  fs::create_directory(folder);
  std::vector<fs::path> files;
  std::vector<const char *> paths;
  for (size_t i = 0; i < sources.size(); i++) files.push_back(spill("source" + to_string(i) + ".pdf", sources[i]));
  for (auto &f : files) paths.push_back(f.c_str());
  snprintf(gNow, sizeof gNow, "%s", what.c_str());
  Out o;
  const auto start = std::chrono::steady_clock::now();
#ifdef __SANITIZE_ADDRESS__
  alarm(900);
#else
  alarm(120);
#endif
  qc_pages_write(paths.data(), int(paths.size()), items.data(), int(items.size()), (folder / "new.pdf").c_str(), options, nullptr, nullptr, &o.r);
  alarm(0);
  const double took = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
  if (took > gSlowest) gSlowest = took, gSlowestName = what;
  for (size_t i = 0; i < files.size(); i++)
    if (slurp(files[i]) != sources[i]) check(false, what + ": a source was changed");
  const size_t left = filesIn(folder);
  if (left != (o ? 1 : 0)) check(false, what + ": left " + to_string(left) + " files behind");
  if (!o && !o.r.message[0]) check(false, what + ": failed without a message");
  if (int(want) >= 0) check(o.r.status == want, what + ": status " + to_string(o.r.status) + ", wanted " + to_string(want) + ": " + o.r.message);
  if (o) {
    o.bytes = slurp(folder / "new.pdf");
    o.pdf->setSuppressWarnings(true);
    try {
      o.pdf->processMemoryFile("new", o.bytes.data(), o.bytes.size());
      o.pages = o.pdf->getAllPages();
      o.root = o.pdf->getRoot();
      o.form = o.root.getKey("/AcroForm");
      same(o.pages.size(), items.size(), what + ": pages");
      if (!(flags & Lenient)) {
        const std::string wrong = invalid(o);
        check(wrong.empty(), what + ": the result is invalid: " + wrong);
      }
    } catch (std::exception &e) {
      check(false, what + ": the result can't be read: " + e.what());
      o.r.status = QC_PAGES_INTERNAL;
    }
  }
  fs::remove_all(folder);
  return o;
}

// ---- Reading results, without the engine's own helpers ---------------------

// Looks a name up as a reader does, by the limits of each node.
static Object lookUp(Object node, const std::string &key) {
  for (int depth = 0; depth < 20 && node.isDictionary(); depth++) {
    if (Object names = node.getKey("/Names"); names.isArray()) {
      for (int i = 0; i + 1 < names.getArrayNItems(); i += 2)
        if (names.getArrayItem(i).getStringValue() == key) return names.getArrayItem(i + 1);
      return Object::newNull();
    }
    Object next = Object::newNull();
    for (auto &k : listOf(node.getKey("/Kids")))
      if (k.getKey("/Limits").getArrayItem(0).getStringValue() <= key && key <= k.getKey("/Limits").getArrayItem(1).getStringValue()) next = k;
    node = next;
  }
  return Object::newNull();
}
// The page a destination leads to, -1 for none, -2 for something that isn't a page of the result.
static int leads(const Out &o, Object d) {
  if (d.isDictionary() && d.hasKey("/S")) {
    if (!d.getKey("/S").isNameAndEquals("/GoTo")) return -1;
    d = d.getKey("/D");
  }
  if (d.isNull()) return -1;
  if (d.isString()) d = lookUp(Object(o.root).getKey("/Names").isDictionary() ? Object(o.root).getKey("/Names").getKey("/Dests") : Object::newNull(), d.getStringValue());
  else if (d.isName()) d = Object(o.root).getKey("/Dests").isDictionary() ? Object(o.root).getKey("/Dests").getKey(d.getName()) : Object::newNull();
  if (d.isDictionary()) d = d.getKey("/D");
  if (!d.isArray() || d.getArrayNItems() < 1) return -2;
  const int page = o.pageOf(d.getArrayItem(0));
  return page < 0 ? -2 : page;
}
static int linkTo(const Out &o, size_t page, int n) {
  Object a = o.annot(page, n);
  return a.hasKey("/Dest") ? leads(o, a.getKey("/Dest")) : a.hasKey("/A") ? leads(o, a.getKey("/A")) : -1;
}
// "title>page" and its kids in brackets.
static std::string outlineOf(const Out &o, Object parent, int depth = 0) {
  std::string out;
  for (Object e = parent.getKey("/First"); e.isDictionary() && depth < 20; e = e.getKey("/Next")) {
    const int page = e.hasKey("/Dest") ? leads(o, e.getKey("/Dest")) : e.hasKey("/A") ? leads(o, e.getKey("/A")) : -1;
    out += (out.empty() ? "" : " ") + e.getKey("/Title").getUTF8Value() + (page == -1 ? "" : ">" + to_string(page));
    if (e.hasKey("/First")) out += std::string(e.getKey("/Count").getIntValue() > 0 ? "" : "-") + "[" + outlineOf(o, e, depth + 1) + "]";
  }
  return out;
}
static std::string outlineOf(const Out &o) {
  Object root = Object(o.root).getKey("/Outlines");
  return root.isDictionary() ? outlineOf(o, root) : "";
}
static Strings labels(const Out &o) {
  Strings out;
  QPDFPageLabelDocumentHelper helper(*o.pdf);
  for (size_t i = 0; i < o.pages.size(); i++) {
    Object l = helper.getLabelForPage((long long)(i));
    std::string s = l.isDictionary() && l.getKey("/P").isString() ? l.getKey("/P").getUTF8Value() : "";
    if (l.isDictionary() && l.hasKey("/S")) s += l.getKey("/S").getName().substr(1) + to_string(l.getKey("/St").isInteger() ? l.getKey("/St").getIntValue() : 1);
    out.push_back(s);
  }
  return out;
}
// Full names of all fields, in order, with the pages that show them.
static Strings fieldsOf(const Out &o) {
  Strings out;
  if (!Object(o.form).isDictionary()) return out;
  std::function<void(Object, std::string, int)> walk = [&](Object f, std::string name, int depth) {
    if (!f.isDictionary() || depth > 20) return;
    if (f.hasKey("/T")) name += (name.empty() ? "" : ".") + f.getKey("/T").getUTF8Value();
    std::string places;
    for (size_t i = 0; i < o.pages.size(); i++)
      for (auto &a : listOf(Object(o.pages[i]).getKey("/Annots")))
        if (a.getObjGen() == f.getObjGen()) places += "@" + to_string(i);
    if (!f.hasKey("/Kids")) out.push_back(name + places);
    for (auto &k : listOf(f.getKey("/Kids"))) walk(k, name, depth + 1);
  };
  for (auto &f : listOf(Object(o.form).getKey("/Fields"))) walk(f, "", 0);
  return out;
}
// "Type(kid kid)" for every element, with "page:mark" for content and "page@" for annotations.
static std::string tagsOf(const Out &o) {
  std::function<std::string(Object, Object, int)> show = [&](Object e, Object pg, int depth) -> std::string {
    if (depth > 20) return "...";
    if (e.isInteger()) return to_string(o.pageOf(pg)) + ":" + to_string(e.getIntValue());
    if (!e.isDictionary()) return "?";
    if (e.hasKey("/Pg")) pg = e.getKey("/Pg");
    if (e.hasKey("/MCID")) return to_string(o.pageOf(pg)) + ":" + to_string(e.getKey("/MCID").getIntValue());
    if (e.hasKey("/Obj")) return to_string(o.pageOf(pg)) + "@";
    std::string kids;
    for (auto &k : listOf(e.getKey("/K"))) kids += (kids.empty() ? "" : " ") + show(k, pg, depth + 1);
    return e.getKey("/S").getName().substr(1) + "(" + kids + ")";
  };
  Object tree = Object(o.root).getKey("/StructTreeRoot");
  std::string out;
  if (tree.isDictionary())
    for (auto &k : listOf(tree.getKey("/K"))) out += (out.empty() ? "" : " ") + show(k, Object::newNull(), 0);
  return out;
}

// What the PDF specification asks of the parts that depend on pages. Empty, or the first thing that is wrong.
static std::string invalid(const Out &o) {
  std::map<QPDFObjGen, int> index, owner;  // pages; annotations by page
  Object root = o.root, tree = root.getKey("/Pages");
  for (size_t i = 0; i < o.pages.size(); i++) {
    Object p = o.pages[i];
    const std::string n = " on page " + to_string(i);
    if (!index.emplace(p.getObjGen(), int(i)).second) return "one page object is used twice";
    if (p.getKey("/Parent").getObjGen() != tree.getObjGen()) return "wrong /Parent" + n;
    if (p.hasKey("/Annots") && !p.getKey("/Annots").isArray()) return "no list of annotations" + n;
    for (auto &a : listOf(p.getKey("/Annots"))) {
      if (!a.isDictionary()) return "an annotation is missing" + n;
      if (!owner.emplace(a.getObjGen(), int(i)).second) return "an annotation is on two pages" + n;
      if (a.hasKey("/P") && a.getKey("/P").getObjGen() != p.getObjGen()) return "an annotation names another page" + n;
    }
  }
  auto pageHere = [&](Object pg) { return index.count(pg.getObjGen()) > 0; };
  // Nothing anywhere leads to a page that isn't there.
  for (auto &object : o.pdf->getAllObjects()) {
    std::vector<Object> todo{object.isStream() ? object.getDict() : object};
    while (!todo.empty()) {
      Object d = todo.back();
      todo.pop_back();
      for (auto &v : d.isDictionary() ? [&] { Objects all; for (auto &[k, x] : d.getDictAsMap()) all.push_back(x); return all; }() : listOf(d))
        if (!v.isIndirect() && (v.isDictionary() || v.isArray())) todo.push_back(v);
      if (!d.isDictionary()) continue;
      if (d.getKey("/Type").isNameAndEquals("/Page") && !pageHere(d)) return "a page outside the page tree is still in the file";
      for (const char *key : {"/Dest", "/A"})
        if (Object v = d.getKey(key); !v.isNull() && (key[1] == 'D' || (v.isDictionary() && v.hasKey("/S"))) && leads(o, v) == -2) return std::string("a dead ") + key + " " + d.unparseResolved();
      if (d.getKey("/S").isNameAndEquals("/GoTo") && leads(o, d) < 0) return "an action leads nowhere: " + d.unparseResolved();
    }
  }
  for (auto &[id, page] : owner) {
    Object a = o.pdf->getObject(id);
    for (const char *key : {"/Popup", "/IRT"})
      if (Object other = a.getKey(key); other.isDictionary() && (!owner.count(other.getObjGen()) || owner[other.getObjGen()] != page)) return std::string(key) + " is on another page";
    if (Object popup = a.getKey("/Popup"); popup.isDictionary() && popup.getKey("/Parent").getObjGen() != id) return "a popup has another parent";
  }

  // Form fields.
  std::set<QPDFObjGen> fields;
  std::set<std::string> names;
  std::string problem;
  Object form = root.getKey("/AcroForm");
  auto inherited = [](Object f, const char *key) {
    for (int i = 0; i < 50 && f.isDictionary(); i++, f = f.getKey("/Parent"))
      if (f.hasKey(key)) return f.getKey(key);
    return Object::newNull();
  };
  if (form.isDictionary()) {
    std::function<void(Object, Object, int)> walk = [&](Object f, Object parent, int depth) {
      if (!f.isDictionary() || depth > 50) return void(problem = "a field is missing");
      if (!fields.insert(f.getObjGen()).second) return void(problem = "a field is listed twice");
      if (!parent.isNull() && f.getKey("/Parent").getObjGen() != parent.getObjGen()) problem = "a field has another parent";
      if (f.getKey("/Subtype").isNameAndEquals("/Widget") && !owner.count(f.getObjGen())) problem = "a field's annotation is on no page";
      Object look = inherited(f, "/DA");
      if (look.isNull()) look = form.getKey("/DA");
      if (look.isString()) {
        const std::string s = look.getStringValue(), font = s.substr(0, s.find(' '));
        Object fonts = form.getKey("/DR").isDictionary() ? form.getKey("/DR").getKey("/Font") : Object::newNull();
        if (!fonts.isDictionary() || !fonts.hasKey(font)) problem = "the font of a field is missing: " + font;
      }
      for (auto &k : listOf(f.getKey("/Kids"))) walk(k, f, depth + 1);
    };
    for (auto &f : listOf(form.getKey("/Fields"))) {
      walk(f, Object::newNull(), 0);
      if (f.isDictionary() && f.hasKey("/T") && !names.insert(f.getKey("/T").getUTF8Value()).second) problem = "two fields have the same name";
    }
    for (auto &f : listOf(form.getKey("/CO")))
      if (!fields.count(f.getObjGen())) problem = "/CO lists something else than a field";
  }
  if (!problem.empty()) return problem;
  for (auto &[id, page] : owner)
    if (Object a = o.pdf->getObject(id); a.getKey("/Subtype").isNameAndEquals("/Widget") && !fields.count(id)) return "a form field isn't part of the form";

  // The outline.
  std::function<long long(Object, int)> level = [&](Object parent, int depth) -> long long {
    long long shown = 0;
    Object before = Object::newNull(), e = parent.getKey("/First");
    for (; e.isDictionary() && depth < 50; before = e, e = e.getKey("/Next")) {
      if (e.getKey("/Parent").getObjGen() != parent.getObjGen()) problem = "an outline entry has another parent";
      if (e.getKey("/Prev").getObjGen() != before.getObjGen()) problem = "/Prev of an outline entry is wrong";
      const long long below = e.hasKey("/First") ? level(e, depth + 1) : 0, count = e.getKey("/Count").isInteger() ? e.getKey("/Count").getIntValue() : 0;
      if (std::llabs(count) != below) problem = "/Count of an outline entry is " + to_string(count) + ", not " + to_string(below);
      shown += 1 + (count > 0 ? below : 0);
    }
    if (parent.getKey("/Last").getObjGen() != before.getObjGen()) problem = "/Last of an outline entry is wrong";
    return shown;
  };
  if (Object outline = root.getKey("/Outlines"); outline.isDictionary() && outline.hasKey("/First"))
    if (long long n = level(outline, 0); problem.empty() && outline.getKey("/Count").getIntValue() != n) problem = "/Count of the outline is wrong";
  if (!problem.empty()) return problem;

  // Name and number trees are sorted.
  std::function<void(Object, const char *, int, std::vector<Object> &)> keysOf = [&](Object node, const char *list, int depth, std::vector<Object> &out) {
    if (!node.isDictionary() || depth > 20) return;
    const size_t from = out.size();
    auto items = listOf(node.getKey(list));
    for (size_t i = 0; i + 1 < items.size(); i += 2) {
      out.push_back(items[i]);
      if (items[i + 1].isNull()) problem = std::string("an empty value in a tree of ") + list;
    }
    for (auto &k : listOf(node.getKey("/Kids"))) keysOf(k, list, depth + 1, out);
    if (depth && out.size() > from && (!node.getKey("/Limits").isArray() || node.getKey("/Limits").getArrayItem(0).unparse() != out[from].unparse() || node.getKey("/Limits").getArrayItem(1).unparse() != out.back().unparse()))
      problem = "wrong /Limits";
  };
  auto sorted = [&](Object node, const char *list) {
    std::vector<Object> keys;
    keysOf(node, list, 0, keys);
    for (size_t i = 1; i < keys.size(); i++)
      if (keys[i].isString() ? keys[i - 1].getStringValue() >= keys[i].getStringValue() : keys[i - 1].getIntValue() >= keys[i].getIntValue()) problem = std::string("an unsorted tree of ") + list;
    return keys;
  };
  if (Object n = root.getKey("/Names"); n.isDictionary())
    for (auto &[key, value] : n.getDictAsMap()) sorted(value, "/Names");
  if (auto l = sorted(root.getKey("/PageLabels"), "/Nums"); root.hasKey("/PageLabels") && (l.empty() || l[0].getIntValue() != 0)) problem = "page labels don't start at the first page";
  if (!problem.empty()) return problem;

  // Tags: pages and elements agree about what belongs to what.
  std::set<std::pair<int, long long>> marksFound;
  std::set<QPDFObjGen> elements, taggedObjects;
  Object tags = root.getKey("/StructTreeRoot");
  std::function<void(Object, Object, int)> walkTags = [&](Object e, Object parent, int depth) {
    if (depth > 100) return;
    if (!elements.insert(e.getObjGen()).second) return void(problem = "an element is in the tree twice");
    if (e.getKey("/P").getObjGen() != parent.getObjGen()) problem = "an element has another parent";
    Object pg = e.getKey("/Pg");
    if (e.hasKey("/Pg") && !pageHere(pg)) problem = "an element is on a page that isn't there";
    for (auto &k : listOf(e.getKey("/K"))) {
      if (k.isDictionary() && k.hasKey("/S")) {
        walkTags(k, e, depth + 1);
        continue;
      }
      Object at = k.isDictionary() && k.hasKey("/Pg") ? k.getKey("/Pg") : pg;
      if (k.isDictionary() && k.hasKey("/Obj")) {
        if (!owner.count(k.getKey("/Obj").getObjGen())) problem = "a tag names an annotation that isn't there";
        taggedObjects.insert(k.getKey("/Obj").getObjGen());
      } else if (k.isInteger() || (k.isDictionary() && k.hasKey("/MCID"))) {
        if (!pageHere(at)) return void(problem = "a tag names content of a page that isn't there");
        if (!marksFound.emplace(index[at.getObjGen()], k.isInteger() ? k.getIntValue() : k.getKey("/MCID").getIntValue()).second) problem = "content is tagged twice";
      } else {
        problem = "an element has a broken kid";
      }
    }
  };
  std::map<long long, Object> parents;
  if (tags.isDictionary()) {
    for (auto &k : listOf(tags.getKey("/K"))) {
      if (!k.isDictionary()) return "a top element is missing";
      walkTags(k, tags, 0);
    }
    std::function<void(Object, int)> read = [&](Object node, int depth) {
      if (!node.isDictionary() || depth > 20) return;
      auto items = listOf(node.getKey("/Nums"));
      for (size_t i = 0; i + 1 < items.size(); i += 2) parents[items[i].getIntValue()] = items[i + 1];
      for (auto &k : listOf(node.getKey("/Kids"))) read(k, depth + 1);
    };
    read(tags.getKey("/ParentTree"), 0);
    sorted(tags.getKey("/ParentTree"), "/Nums");
    sorted(tags.getKey("/IDTree"), "/Names");
    if (tags.hasKey("/ParentTreeNextKey") && !parents.empty() && tags.getKey("/ParentTreeNextKey").getIntValue() <= parents.rbegin()->first) problem = "/ParentTreeNextKey is taken";
  }
  std::set<long long> numbers;
  size_t listed = 0;
  for (size_t i = 0; i < o.pages.size(); i++) {
    Object n = Object(o.pages[i]).getKey("/StructParents");
    if (n.isInteger()) {
      if (!tags.isDictionary()) continue;
      if (!numbers.insert(n.getIntValue()).second) problem = "two pages share a number for tags";
      auto items = listOf(parents.count(n.getIntValue()) ? parents[n.getIntValue()] : Object::newNull());
      for (size_t k = 0; k < items.size(); k++) {
        if (items[k].isNull()) continue;
        listed++;
        if (!elements.count(items[k].getObjGen())) problem = "a page names an element that isn't in the tree";
        else if (!marksFound.count({int(i), (long long)(k)})) problem = "a page names an element that doesn't name the page";
      }
    }
    for (auto &a : listOf(Object(o.pages[i]).getKey("/Annots")))
      if (Object k = a.getKey("/StructParent"); k.isInteger() && tags.isDictionary()) {
        if (!numbers.insert(k.getIntValue()).second) problem = "two objects share a number for tags";
        if (!parents.count(k.getIntValue()) || !elements.count(parents[k.getIntValue()].getObjGen())) problem = "an annotation has no element";
        else if (!taggedObjects.count(a.getObjGen())) problem = "an annotation's element doesn't know it";
      }
  }
  if (problem.empty() && listed != marksFound.size()) problem = to_string(marksFound.size()) + " tagged parts, but pages know " + to_string(listed);
  if (!problem.empty()) return problem;

  // Article threads are rings.
  for (auto &t : listOf(root.getKey("/Threads"))) {
    if (!t.isDictionary() || !t.getKey("/F").isDictionary()) return "an empty article thread";
    Object b = t.getKey("/F");
    for (int i = 0; i < 1000; i++, b = b.getKey("/N")) {
      if (i && b.getObjGen() == t.getKey("/F").getObjGen()) break;
      if (!b.isDictionary() || b.getKey("/N").getKey("/V").getObjGen() != b.getObjGen()) return "a broken article thread";
      if (!pageHere(b.getKey("/P"))) return "an article thread runs over a page that isn't there";
    }
  }
  // Layers that pages use are known.
  std::set<QPDFObjGen> layers;
  Object oc = root.getKey("/OCProperties");
  if (oc.isDictionary()) {
    for (auto &g : listOf(oc.getKey("/OCGs")))
      if (!g.isDictionary()) return "a layer is missing";
      else if (!layers.insert(g.getObjGen()).second) return "a layer is listed twice";
  }
  for (auto p : o.pages)
    if (Object props = p.getKey("/Resources").isDictionary() ? p.getKey("/Resources").getKey("/Properties") : Object::newNull(); props.isDictionary())
      for (auto &[key, value] : props.getDictAsMap())
        if (value.isDictionary() && value.getKey("/Type").isNameAndEquals("/OCG") && !layers.count(value.getObjGen())) return "a page uses an unknown layer";
  return "";
}

// Everything in a file that can be read: strings, names and keys, decoded streams, and the bytes themselves.
static std::string soup(const std::string &bytes) {
  QPDF pdf;
  pdf.setSuppressWarnings(true);
  pdf.processMemoryFile("soup", bytes.data(), bytes.size());
  std::string out = bytes;
  std::vector<Object> todo{pdf.getTrailer()};
  for (auto &o : pdf.getAllObjects()) todo.push_back(o);
  for (size_t i = 0; i < todo.size(); i++) {
    Object o = todo[i];
    if (o.isStream()) {
      try {
        out += dataOf(o) + "\n";
      } catch (std::exception &) {
      }
      o = o.getDict();
    }
    if (o.isString()) out += o.getStringValue() + "\n" + o.getUTF8Value() + "\n";
    else if (o.isName()) out += o.getName() + "\n";
    auto inside = [&](Object v) {
      if (!v.isIndirect()) todo.push_back(v);
    };
    if (o.isDictionary())
      for (auto &[key, value] : o.getDictAsMap()) out += key + "\n", inside(value);
    else if (o.isArray())
      for (auto &value : o.getArrayAsVector()) inside(value);
  }
  return out;
}

struct Picture {
  int w = 0, h = 0;
  double pageW = 0, pageH = 0;
  std::string px;
  // The colour at a fraction of the page from its top left, moved by some pixels.
  unsigned at(double u, double v, int dx = 0, int dy = 0) const {
    const int x = std::clamp(int(u * w) + dx, 0, w - 1), y = std::clamp(int(v * h) + dy, 0, h - 1);
    unsigned c = 0;
    memcpy(&c, px.data() + (size_t(y) * w + x) * 4, 3);
    return c;
  }
};
static Picture draw(const std::string &bytes, int page, double scale = 3) {
  Picture p;
  qc_doc *doc = nullptr;
  if (qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), nullptr, &doc) != QC_OK) return p;
  if (int turn; qc_page_size(doc, page, &p.pageW, &p.pageH, &turn) == QC_OK) {
    p.w = std::max(1, int(std::lround(p.pageW * scale))), p.h = std::max(1, int(std::lround(p.pageH * scale)));
    p.px.resize(size_t(p.w) * p.h * 4);
    if (qc_page_render(doc, page, scale, reinterpret_cast<uint8_t *>(p.px.data()), p.w, p.h, p.w * 4) != QC_OK) p.w = 0;
  }
  qc_doc_free(doc);
  return p;
}

// ---- Operations ------------------------------------------------------------

static void arranging() {
  const std::string a = plain("a", 4), b = plain("b", 3), c = plain("c", 2);
  auto order = [](const char *what, const Strings &sources, const std::vector<Item> &items, const Strings &want, uint32_t options = 0) {
    if (Out o = make(what, sources, items, options)) {
      same(texts(o), want, what);
      check(o.r.warnings == 0 && o.r.source == -1 && o.r.pages_checked == int(items.size()) && !o.r.message[0], std::string(what) + ": report");
    }
  };
  order("as it is", {a}, all(0, 4), {"a-0", "a-1", "a-2", "a-3"});
  order("reversed", {a}, {at(0, 3), at(0, 2), at(0, 1), at(0, 0)}, {"a-3", "a-2", "a-1", "a-0"});
  order("moved", {a}, {at(0, 1), at(0, 2), at(0, 0), at(0, 3)}, {"a-1", "a-2", "a-0", "a-3"});
  order("deleted", {a}, {at(0, 0), at(0, 3)}, {"a-0", "a-3"});
  order("extracted", {a}, {at(0, 2)}, {"a-2"}, QC_PAGES_EXTRACT);
  order("duplicated", {a}, {at(0, 0), at(0, 0), at(0, 1), at(0, 0)}, {"a-0", "a-0", "a-1", "a-0"});
  order("blank in between", {a}, {at(0, 0), blank(300, 400), at(0, 1)}, {"a-0", "", "a-1"});
  order("only a blank page", {a}, {blank(300, 400)}, {""});
  order("inserted", {a, b}, {at(0, 0), at(1, 1), at(0, 1)}, {"a-0", "b-1", "a-1"});
  order("merged", {a, b, c}, all(0, 4) + all(1, 3) + all(2, 2), {"a-0", "a-1", "a-2", "a-3", "b-0", "b-1", "b-2", "c-0", "c-1"});
  order("merged in another order", {a, b, c}, all(2, 2) + all(0, 4) + all(1, 3), {"c-0", "c-1", "a-0", "a-1", "a-2", "a-3", "b-0", "b-1", "b-2"});
  order("interleaved backwards", {a, b}, {at(0, 0), at(1, 2), at(0, 1), at(1, 1), at(0, 2), at(1, 0)}, {"a-0", "b-2", "a-1", "b-1", "a-2", "b-0"});
  order("a second source that isn't used", {a, b}, {at(0, 1)}, {"a-1"});
  order("a first source that isn't used", {a, b}, {at(1, 1)}, {"b-1"});
  order("the same file twice", {a, a}, all(0, 1) + all(1, 2), {"a-0", "a-0", "a-1"});

  if (Out o = make("blank sizes", {a}, {blank(300, 400), blank(300, 400, 90), blank(3, 14400), blank(612.12, 792.34)})) {
    const double want[][2] = {{300, 400}, {400, 300}, {3, 14400}, {612.12, 792.34}};
    for (int i = 0; i < 4; i++) {
      auto p = draw(o.bytes, i, 0.1);
      check(std::fabs(p.pageW - want[i][0]) < 0.01 && std::fabs(p.pageH - want[i][1]) < 0.01, "blank page " + to_string(i) + " is " + to_string(p.pageW) + " x " + to_string(p.pageH));
    }
  }
  // An empty page as other programs write it, packed and not.
  for (bool packed : {false, true}) {
    Maker m("e", 2);
    m.pages[0].replaceKey("/Contents", m.stream(""));
    order(packed ? "empty contents, packed" : "empty contents", {m.bytes([&](QPDFWriter &w) { w.setCompressStreams(packed); })}, {at(0, 1), at(0, 0)}, {"e-1", ""});
  }
  // Arabic and Hebrew files often say that they read from right to left.
  {
    Maker rtl("r", 1), ltr;
    rtl.set(rtl.root, "/ViewerPreferences", "<< /Direction /R2L >>");
    ltr.page(say("one") + "BT /F1 18 Tf 80 150 Td (two) Tj 60 0 Td (three) Tj ET");
    order("into a file that reads from right to left", {rtl.bytes(), ltr.bytes()}, {at(0, 0), at(1, 0)}, {"r-0", "one"});
    order("out of a file that reads from right to left", {ltr.bytes(), rtl.bytes()}, {at(0, 0), at(1, 0)}, {"one", "r-0"});
  }
  // A letterhead that is in both files, but on a page of the first that is left out.
  {
    const std::string head = "0 0 0.5 rg 20 180 160 5 re f % the same letterhead in every file";
    Maker one("one", 2), two("two", 1);
    for (Maker *m : {&one, &two}) {
      Object p = m->pages.back();
      p.getKey("/Resources").replaceKey("/XObject", m->val("<< /Head $0 >>", {m->form(head)}));
      p.replaceKey("/Contents", m->stream(say("with") + "/Head Do"));
    }
    order("a letterhead in two files", {one.bytes(), two.bytes()}, {at(0, 0), at(1, 0)}, {"one-0", "with"});
  }
  // Duplicates are pages of their own, but share what they draw.
  if (Out o = make("twins", {rich("a", 2)}, {at(0, 0), at(0, 0, 90), at(0, 1)})) {
    check(o.pages[0].getKey("/Contents").getObjGen() == o.pages[1].getKey("/Contents").getObjGen(), "twins share their contents");
    check(o.pages[0].getKey("/Annots").getObjGen() != o.pages[1].getKey("/Annots").getObjGen() || !o.pages[0].getKey("/Annots").isIndirect(), "twins have lists of annotations of their own");
    check(!o.pages[0].hasKey("/Rotate") && o.pages[1].getKey("/Rotate").getIntValue() == 90, "turning one twin leaves the other alone");
  }
}

static void rotating() {
  struct {
    const char *own;
    int degrees;
  } const cases[] = {{"", 0}, {"/Rotate 0", 0}, {"/Rotate 90", 90}, {"/Rotate 180", 180}, {"/Rotate 270", 270}, {"/Rotate -90", 270}, {"/Rotate 450", 90}, {"/Rotate -630", 90}, {"/Rotate 90.0", 90}};
  for (bool inherited : {false, true})
    for (auto &c : cases) {
      Maker m;
      for (int i = 0; i < 6; i++) m.page(say("r"), std::string("/MediaBox [0 0 200 300] ") + (inherited ? "" : c.own));
      if (inherited && c.own[0]) m.root.getKey("/Pages").replaceKey("/Rotate", Object::parse(c.own + 8));
      const std::string bytes = m.bytes(), what = std::string("turning ") + c.own + (inherited ? ", inherited" : "");
      const int turns[] = {0, 90, 180, 270, -90, -450};
      std::vector<Item> items;
      for (int i = 0; i < 6; i++) items.push_back(at(0, i, turns[i]));
      if (Out o = make(what, {bytes}, items))
        for (int i = 0; i < 6; i++) {
          const int want = ((c.degrees + turns[i]) % 360 + 360) % 360;
          Object r = o.pages[i].getKey("/Rotate");
          const int got = r.isNumber() ? ((int(r.getNumericValue()) % 360) + 360) % 360 : 0;
          same(got, want, what + " by " + to_string(turns[i]));
          check(draw(o.bytes, i, 0.2).pageW == (want % 180 ? 300 : 200), what + ": width");
        }
    }
  // Angles that the specification doesn't allow are drawn upright, or not at all, but never crash.
  for (const char *odd : {"45", "100", "-45", "/Left", "(90)", "null", "99999999999", "-2147483648"}) {
    Maker m("odd", 2);
    m.set(m.pages[0], "/Rotate", odd);
    make(std::string("odd angle ") + odd, {m.bytes()}, {at(0, 1), at(0, 0, 90)}, 0, strlen(odd) > 6 ? qc_pages_status(-1) : QC_PAGES_OK);
  }
  for (const char *unit : {"2", "0.5"}) {
    Maker m("unit", 2);
    m.set(m.pages[0], "/UserUnit", unit);
    make(std::string("user unit ") + unit, {m.bytes()}, {at(0, 0, 90), crop(0, 1, 0, 0, 0.5, 0.5)});
    make(std::string("user unit, cropped ") + unit, {m.bytes()}, {crop(0, 0, 0.25, 0, 0.5, 0.5)});
  }
}

// 100 cells of different colours over the whole media box.
static std::string grid(const double (&box)[4], const std::string &extra) {
  Maker m;
  std::string s;
  const double w = (box[2] - box[0]) / 10, h = (box[3] - box[1]) / 10;
  char line[120];
  for (int i = 0; i < 100; i++) {
    snprintf(line, sizeof line, "%.1f %.1f 0.5 rg %.2f %.2f %.2f %.2f re f\n", i % 10 / 10.0, i / 10 / 10.0, box[0] + i % 10 * w, box[1] + i / 10 * h, w, h);
    s += line;
  }
  snprintf(line, sizeof line, "/MediaBox [%g %g %g %g] ", box[0], box[1], box[2], box[3]);
  m.page(s, line + extra);
  return m.bytes();
}

// Every point of the new page shows what was there in the source.
static void shows(const std::string &what, const std::string &before, const std::string &after, const Item &it) {
  const Picture a = draw(before, 0), b = draw(after, 0);
  if (!check(a.w > 1 && b.w > 1, what + ": can be drawn")) return;
  const int turn = ((it.turn % 360) + 360) % 360;
  const double w = (it.right - it.left) * a.pageW, h = (it.bottom - it.top) * a.pageH;
  check(std::fabs(b.pageW - (turn % 180 ? h : w)) < 0.05 && std::fabs(b.pageH - (turn % 180 ? w : h)) < 0.05, what + ": size");
  int wrong = 0;
  for (double u = 0.05; u < 1; u += 0.1)
    for (double v = 0.05; v < 1; v += 0.1) {
      // Where the point went.
      const double x = turn == 90 ? 1 - v : turn == 180 ? 1 - u : turn == 270 ? v : u, y = turn == 90 ? u : turn == 180 ? 1 - v : turn == 270 ? 1 - u : v;
      bool found = false;
      for (int d = 0; d < 9 && !found; d++) found = a.at(it.left + u * (it.right - it.left), it.top + v * (it.bottom - it.top), d % 3 - 1, d / 3 - 1) == b.at(x, y);
      wrong += !found;
    }
  same(wrong, 0, what + ": points that show something else");
}

static void cropping() {
  const double boxes[][4] = {{0, 0, 200, 300}, {-50, 30.5, 150, 330.5}, {1000, 2000, 1200, 2100}};
  for (auto &box : boxes)
    for (const char *rotate : {"", "/Rotate 90", "/Rotate 180", "/Rotate 270", "/Rotate -90", "/Rotate 450"})
      for (bool cropped : {false, true}) {
        char extra[160] = "";
        // The existing crop reaches over the edge of the page on one side.
        if (cropped) snprintf(extra, sizeof extra, "/CropBox [%g %g %g %g] ", box[0] + 20, box[1] - 40, box[2] - 30, box[3] - 25);
        const std::string before = grid(box, extra + std::string(rotate));
        const int turn = cropped ? 90 : box[0] < 0 ? 270 : box[0] > 500 ? 180 : 0;
        const Item it = crop(0, 0, 0.13, 0.27, 0.71, 0.56, turn);
        const std::string what = "crop of [" + to_string(int(box[0])) + "...] " + extra + rotate;
        Out o = make(what, {before}, {it});
        if (!o) continue;
        check(o.r.warnings == QC_PAGES_WARN_CROPPED, what + ": warning");
        // The corners by way of PDFium's own conversion.
        qc_doc *doc = nullptr;
        qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(before.data()), before.size(), nullptr, &doc);
        double w, h, x0, y0, x1, y1;
        int r;
        qc_page_size(doc, 0, &w, &h, &r);
        qc_view_to_page(doc, 0, it.left * w, it.top * h, &x0, &y0);
        qc_view_to_page(doc, 0, it.right * w, it.bottom * h, &x1, &y1);
        qc_doc_free(doc);
        const double want[] = {std::min(x0, x1), std::min(y0, y1), std::max(x0, x1), std::max(y0, y1)};
        auto got = o.pages[0].getKey("/CropBox");
        for (int i = 0; i < 4; i++) check(std::fabs(got.getArrayItem(i).getNumericValue() - want[i]) < 0.02, what + ": /CropBox " + got.unparse() + ", wanted " + to_string(want[i]) + " at " + to_string(i));
        shows(what, before, o.bytes, it);

        // A crop of a crop, and back to the whole page.
        if (Out twice = make(what + ", again", {o.bytes}, {crop(0, 0, 0.5, 0.25, 1, 1)})) shows(what + ", again", o.bytes, twice.bytes, crop(0, 0, 0.5, 0.25, 1, 1));
        if (Out whole = make(what + ", undone", {o.bytes}, {uncrop(0, 0, -turn)})) {
          check(!whole.pages[0].hasKey("/CropBox") && whole.r.warnings == 0, what + ": undone");
          shows(what + ", undone", grid(box, rotate), whole.bytes, crop(0, 0, 0, 0, 1, 1));
        }
      }
  Maker m("c", 3);
  m.set(m.root.getKey("/Pages"), "/CropBox", "[50 50 150 100]");
  if (Out o = make("inherited crop", {m.bytes()}, {at(0, 2), uncrop(0, 1), crop(0, 0, 0, 0, 0.5, 1)})) {
    check(draw(o.bytes, 0).pageW == 100 && draw(o.bytes, 1).pageW == 200 && draw(o.bytes, 2).pageW == 50, "inherited crop: widths");
  }
  Maker odd("c", 4);
  odd.set(odd.pages[0], "/MediaBox", "[200 300 0 0]");
  odd.set(odd.pages[1], "/CropBox", "[500 500 600 600]");
  odd.set(odd.pages[2], "/MediaBox", "[0 0 3 3]");
  odd.pages[3].removeKey("/MediaBox");
  make("odd boxes", {odd.bytes()}, {crop(0, 0, 0.1, 0.1, 0.4, 0.2), crop(0, 1, 0.1, 0.1, 0.4, 0.2), crop(0, 2, 0.1, 0.1, 0.9, 0.2), crop(0, 3, 0, 0, 0.001, 0.001)});
  if (Out o = make("two crops of one page", {plain("c", 1)}, {crop(0, 0, 0, 0, 0.5, 1), crop(0, 0, 0.5, 0, 1, 1), at(0, 0)}))
    check(draw(o.bytes, 0).pageW == 100 && draw(o.bytes, 1).pageW == 100 && draw(o.bytes, 2).pageW == 200, "two crops of one page: widths");
}

// Any mix of everything, compared with a simple model.
static void mixtures() {
  const Strings sources{rich("a", 4), rich("b", 3, true), rich("c", 2)};
  const int counts[] = {4, 3, 2};
  for (unsigned seed = 1; seed <= 30; seed++) {
    std::mt19937 random(seed);
    auto below = [&](int n) { return int(random() % unsigned(n)); };
    std::vector<Item> items;
    Strings want;
    for (int i = 0, n = 1 + below(9); i < n; i++) {
      if (below(8) == 0) {
        items.push_back(blank(100, 100));
        want.push_back("");
        continue;
      }
      const int s = below(1 + int(seed % 3)), p = below(counts[s]), turn = (below(7) - 3) * 90;
      items.push_back(below(4) == 0 ? crop(s, p, 0.1, 0.2, 0.9, 0.8, turn) : at(s, p, turn));
      want.push_back(std::string(1, char('a' + s)) + "-" + to_string(p));
    }
    const std::string what = "mixture " + to_string(seed) + " [" + joined(want) + "]";
    Out o = make(what, sources, items, seed % 2 ? QC_PAGES_EXTRACT : 0);
    if (!o) continue;
    same(texts(o), want, what);
    auto first = [&](int s, int p) {
      for (size_t i = 0; i < items.size(); i++)
        if (items[i].source == s && items[i].page == p) return int(i);
      return -1;
    };
    for (size_t i = 0; i < items.size(); i++) {
      const int s = items[i].source, p = items[i].page;
      if (s < 0) continue;
      same(linkTo(o, i, 0), first(s, (p + 1) % counts[s]), what + ": link on page " + to_string(i));
      same(linkTo(o, i, 1), first(s, (p + 2) % counts[s]), what + ": named link on page " + to_string(i));
      check(o.annot(i, 6).getKey("/V").getUTF8Value() == std::string(1, char('a' + s)) + to_string(p), what + ": field value on page " + to_string(i));
    }
    check(o.pdf->getTrailer().getKey("/Info").getKey("/Title").getUTF8Value() == "a", what + ": keeps the title of the first source");
  }
}

// ---- Links -----------------------------------------------------------------

static void links() {
  Maker m("l", 4);
  Object p0 = m.pages[0];
  auto to = [&](int page, const std::string &view = "/Fit") { return "[" + m.pages[page].unparse() + " " + view + "]"; };
  m.link(p0, "/Dest " + to(1, "/XYZ 1 2 3"));                                                                                    // 0
  m.link(p0, "/A << /S /GoTo /D " + to(2) + " >>");                                                                                // 1
  m.link(p0, "/Dest /old");                                                                                                        // 2
  m.link(p0, "/Dest (new)");                                                                                                       // 3
  m.link(p0, "/A << /S /GoTo /D (dict) >>");                                                                                       // 4
  m.link(p0, "/Dest [2 /Fit]");                                                                                                    // 5: a page number
  m.link(p0, "/A << /S /GoTo /D [3 /FitH 7] >>");                                                                                  // 6
  m.link(p0, "/Dest (number)");                                                                                                    // 7
  m.link(p0, "/A << /S /URI /URI (https://example.com) >>");                                                                   // 8
  m.link(p0, "/Dest <00FF01>");                                                                                                    // 9
  m.link(p0, "/A $0", {m.add("<< /S /GoTo /D " + to(0) + " >>")});                                                                 // 10
  m.set(m.root, "/Dests", "<< /old " + to(1) + " /olddict << /D " + to(2) + " >> /oldnumber [3 /Fit] >>");
  m.set(m.root, "/Names", "<< /Dests << /Names [<00FF01> " + to(3) + " (dict) << /D " + to(2, "/FitV 5") + " >> (new) " + to(1) + " (number) [1 /Fit]] >> >>");
  m.set(m.root, "/OpenAction", "[2 /Fit]");
  const std::string bytes = m.bytes();
  const int targets[] = {1, 2, 1, 1, 2, 2, 3, 1, -1, 3, 0};
  auto expect = [&](const std::string &what, const Out &o, size_t page, const std::vector<int> &places) {
    for (int i = 0; o && i < 11; i++) same(linkTo(o, page, i), targets[i] < 0 ? -1 : places[size_t(targets[i])], what + ": link " + to_string(i));
  };
  expect("links, same order", make("links, same order", {bytes}, all(0, 4)), 0, {0, 1, 2, 3});
  if (Out o = make("links, reversed", {bytes}, {at(0, 3), at(0, 2), at(0, 1), at(0, 0)})) {
    expect("links, reversed", o, 3, {3, 2, 1, 0});
    same(leads(o, o.root.getKey("/OpenAction")), 1, "the page to open with follows");
    check(o.annot(3, 0).getKey("/Dest").unparse().find("/XYZ 1 2 3") != std::string::npos, "a link keeps its view");
    check(o.r.warnings == 0 && o.r.links_checked == 11, "no warning about links; " + to_string(o.r.links_checked) + " checked");
  }
  if (Out o = make("links to left-out pages", {bytes}, {at(0, 0), at(0, 2)})) {
    expect("links to left-out pages", o, 0, {0, -1, 1, -1});
    check(o.r.warnings == QC_PAGES_WARN_LINKS, "links to left-out pages: warning");
    check(lookUp(o.root.getKey("/Names").getKey("/Dests"), "new").isNull() && !o.root.getKey("/Dests").hasKey("/old"), "names of left-out pages go");
  }
  if (Out o = make("opening page left out", {bytes}, {at(0, 1)})) check(!o.root.hasKey("/OpenAction") && o.r.warnings == 0, "an opening page that is left out");
  if (Out o = make("links, duplicated", {bytes}, {at(0, 1), at(0, 0), at(0, 1), at(0, 0), at(0, 2), at(0, 3)}))
    for (size_t p : {1, 3}) expect("links, duplicated", o, p, {1, 0, 4, 5});
  // All names clash when copies of a document are joined, here with other contents.
  auto variant = [&](const char *name) {
    for (int i = 0; i < 4; i++) m.pages[size_t(i)].replaceKey("/Contents", m.stream(say(name + to_string(i))));
    return m.bytes();
  };
  if (Out o = make("clashing names", {bytes, variant("m"), variant("n")}, all(0, 4) + all(1, 4) + std::vector<Item>{at(2, 3), at(2, 0), at(2, 1)})) {
    expect("clashing names, first", o, 0, {0, 1, 2, 3});
    expect("clashing names, second", o, 4, {4, 5, 6, 7});
    expect("clashing names, third", o, 9, {9, 10, -1, 8});
  }

  // A page number or name in another file has nothing to do with the pages here.
  for (const char *place : {"[1 /Fit]", "(name)"}) {
    Maker r("r", 3);
    r.link(r.pages[0], std::string("/A << /S /GoToR /F (other.pdf) /D ") + place + " >>");
    r.set(r.root, "/Names", "<< /Dests << /Names [(name) [$0 /Fit]] >> >>", {r.pages[1]});
    const std::string s = r.bytes();
    for (auto &items : {std::vector<Item>{at(0, 2), at(0, 1), at(0, 0)}, std::vector<Item>{at(0, 1), at(0, 0)}, std::vector<Item>{at(0, 0)}})
      if (Out o = make(std::string("a link to ") + place + " of another file, " + to_string(items.size()) + " pages", {s}, items))
        check(o.annot(items.size() - 1, 0).getKey("/A").getKey("/D").unparse() == r.val(place).unparse() && o.r.warnings == 0, std::string("a link to ") + place + " of another file stays as it is");
    make(std::string("a link to ") + place + " of another file, merged", {s, r.bytes([](QPDFWriter &w) { w.setObjectStreamMode(qpdf_o_generate); })}, all(1, 3) + all(0, 3));
  }

  // Actions that follow each other.
  Maker c("n", 4);
  auto go = [&](int page, const std::string &next = "") { return "<< /S /GoTo /D [" + c.pages[page].unparse() + " /Fit] " + next + " >>"; };
  c.link(c.pages[0], "/A " + go(3, "/Next << /S /URI /URI (https://example.com) >>"));
  c.link(c.pages[0], "/A << /S /URI /URI (https://example.com) /Next " + go(3) + " >>");
  c.link(c.pages[0], "/A << /S /URI /URI (https://example.com) /Next [" + go(3) + " " + go(1) + "] >>");
  c.link(c.pages[0], "/A " + go(1, "/Next " + go(3)));
  if (Out o = make("chains of actions", {c.bytes()}, {at(0, 1), at(0, 0)})) {
    check(o.annot(1, 0).getKey("/A").isDictionary() && o.annot(1, 0).getKey("/A").getKey("/S").isNameAndEquals("/URI"), "what follows a dead action stays");
    check(!o.annot(1, 1).getKey("/A").hasKey("/Next"), "a dead last action goes");
    same(listOf(o.annot(1, 2).getKey("/A").getKey("/Next")).size(), size_t(1), "a dead action in a list goes");
    same(linkTo(o, 1, 3), 0, "the first action of a chain");
  }
  // The same for two jumps, and a list after a dead action.
  for (const char *next : {"/Next $0", "/Next [$0]", "/Next [<< /S /URI /URI (https://example.com) >> $0]"}) {
    Maker d("n", 4);
    d.link(d.pages[0], std::string("/A << /S /GoTo /D [$1 /Fit] ") + next + " >>", {d.val("<< /S /GoTo /D [$0 /Fit] >>", {d.pages[1]}), d.pages[3]});
    if (Out o = make(std::string("a dead jump before ") + next, {d.bytes()}, {at(0, 1), at(0, 0)}))
      check(o.annot(1, 0).hasKey("/A"), std::string("a dead jump before ") + next + ": the rest of the chain stays");
  }
  // What happens when a page opens or closes.
  for (const char *action : {"<< /O << /S /GoTo /D [$0 /Fit] >> >>", "<< /C << /S /GoTo /D (there) >> >>", "<< /O << /S /GoTo /D [2 /Fit] >> >>"})
    for (bool merged : {false, true}) {
      Maker d("n", 3);
      d.set(d.pages[0], "/AA", action, {d.pages[2]});
      d.set(d.root, "/Names", "<< /Dests << /Names [(there) [$0 /Fit]] >> >>", {d.pages[2]});
      const std::string s = d.bytes(), what = std::string("page action ") + action;
      if (merged) make(what + ", merged", {s, s}, all(0, 3) + all(1, 3));
      else make(what + ", reordered", {s}, {at(0, 2), at(0, 0)}), make(what + ", left out", {s}, {at(0, 1), at(0, 0)});
    }

  // A name tree with levels, with plain and unprintable keys.
  for (bool binary : {false, true}) {
    Maker t("t", 3);
    Objects leaves;
    std::vector<std::string> keys;
    for (int i = 0; i < 300; i++) keys.push_back(binary ? std::string{char(i / 10 * 8), char(i % 10 * 25), '\0', '(', '\\', '\n'} : "name." + to_string(1000 + i));
    for (int i = 0; i < 300; i += 50) {
      std::vector<Object> names;
      for (int k = i; k < i + 50; k++) {
        names.push_back(Object::newString(keys[size_t(k)]));
        names.push_back(t.val("[$0 /FitH " + to_string(k) + "]", {t.pages[size_t(k % 3)]}));
      }
      leaves.push_back(t.pdf.makeIndirectObject(Object::newDictionary({{"/Names", Object::newArray(names)}, {"/Limits", Object::newArray(Objects{names.front(), names[98]})}})));
    }
    Object upper = t.add("<< /Kids [$0 $1 $2] /Limits [$3 $4] >>", {leaves[3], leaves[4], leaves[5], leaves[3].getKey("/Limits").getArrayItem(0), leaves[5].getKey("/Limits").getArrayItem(1)});
    t.set(t.root, "/Names", "<< /Dests << /Kids [$0 $1 $2 $3] >> >>", {leaves[0], leaves[1], leaves[2], upper});
    for (int i = 0; i < 300; i += 7) t.link(t.pages[0], "/Dest $0", {Object::newString(keys[size_t(i)])});
    const std::string tb = t.bytes(), kind = binary ? "binary " : "plain ";
    auto allFound = [&](std::string what, const Out &o, size_t page, const std::vector<int> &places) {
      if (!o) return;
      int wrong = 0;
      for (int i = 0; i < 300; i += 7) wrong += linkTo(o, page, i / 7) != places[size_t(i % 3)];
      same(wrong, 0, what + ": wrong links");
    };
    allFound(kind + "deep names, extracted", make(kind + "deep names, extracted", {tb}, {at(0, 2), at(0, 0)}, QC_PAGES_EXTRACT), 1, {1, -1, 0});
    Out o = make(kind + "deep names, merged", {tb, tb}, all(1, 3) + all(0, 3));
    allFound(kind + "deep names, merged, first", o, 3, {3, 4, 5});
    allFound(kind + "deep names, merged, second", o, 0, {0, 1, 2});
  }

  // A hidden page that only a link knows.
  Maker h("h", 2);
  Object lost = h.add("<< /Type /Page /MediaBox [0 0 9 9] /Contents $0 >>", {h.stream(say("hidden"))});
  h.link(h.pages[0], "/Dest [$0 /Fit]", {lost});
  if (Out q = make("link to a removed page", {h.bytes()}, {at(0, 1), at(0, 0)}, QC_PAGES_EXTRACT, QC_PAGES_OK, Lenient))
    check(soup(q.bytes).find("hidden") == std::string::npos, "a page outside the page tree doesn't come along with an extraction");
  // A picture of the first page in the description of the document.
  Maker x("x", 2);
  x.root.replaceKey("/Metadata", x.stream("<x:xmpmeta><xmp:Title>kept</xmp:Title><xmp:Thumbnails><rdf:Alt>SECRETpicture</rdf:Alt></xmp:Thumbnails></x:xmpmeta>", "<< /Type /Metadata /Subtype /XML >>"));
  if (Out q = make("the picture of a left-out page", {x.bytes()}, {at(0, 1)}, QC_PAGES_EXTRACT))
    check(soup(q.bytes).find("SECRETpicture") == std::string::npos && soup(q.bytes).find("kept</xmp:Title>") != std::string::npos, "the picture of a left-out page goes, the description stays");
  if (Out q = make("the picture of a page that stays", {x.bytes()}, {at(0, 0)}, QC_PAGES_EXTRACT)) check(soup(q.bytes).find("SECRETpicture") != std::string::npos, "the picture of a page that stays");
  // Page numbers in the settings for printing.
  Maker v("v", 4);
  v.set(v.root, "/ViewerPreferences", "<< /PrintPageRange [1 2] >>");
  if (Out q = make("pages to print", {v.bytes()}, {at(0, 3), at(0, 1)}))
    check(!q.root.getKey("/ViewerPreferences").isDictionary() || !q.root.getKey("/ViewerPreferences").hasKey("/PrintPageRange"), "a range of pages to print that means other pages now");
}

// ---- Outlines --------------------------------------------------------------

static std::string chapters(const std::string &n) {
  Maker m(n, 5);
  auto to = [&](int page) { return "/Dest [" + m.pages[size_t(page)].unparse() + " /Fit]"; };
  Object one = m.entry(n + "1", to(0)), two = m.entry(n + "2"), three = m.entry(n + "3", to(3)), web = m.entry(n + "web", "/A << /S /URI /URI (https://example.com) >>"), divider = m.entry(n + "--");
  Object deep = m.entry(n + "2.2", to(2));
  m.kids(deep, {m.entry(n + "2.2.1", to(2)), m.entry(n + "2.2.2", to(4))}, false);
  m.kids(two, {m.entry(n + "2.1", to(1)), deep}, true);
  m.kids(three, {m.entry(n + "3.1", to(4))}, false);
  m.outline({one, divider, two, three, web});
  m.set(m.root, "/PageMode", "/UseOutlines");
  return m.bytes();
}

static void outlines() {
  const std::string a = chapters("a"), b = chapters("b");
  auto expect = [](const char *what, const Strings &sources, const std::vector<Item> &items, const std::string &want, uint32_t options = 0) {
    Out o = make(what, sources, items, options);
    if (o) check(outlineOf(o) == want, std::string(what) + ": outline\n  got    " + outlineOf(o) + "\n  wanted " + want);
    return o;
  };
  expect("outline, same", {a}, all(0, 5), "a1>0 a-- a2[a2.1>1 a2.2>2-[a2.2.1>2 a2.2.2>4]] a3>3-[a3.1>4] aweb");
  expect("outline, last page first", {a}, {at(0, 4), at(0, 0), at(0, 1), at(0, 2), at(0, 3)}, "a1>1 a-- a2[a2.1>2 a2.2>3-[a2.2.1>3 a2.2.2>0]] a3>4-[a3.1>0] aweb");
  expect("outline, some deleted", {a}, {at(0, 1), at(0, 4)}, "a-- a2[a2.1>0 a2.2-[a2.2.2>1]] a3-[a3.1>1] aweb");
  expect("outline, extracted", {a}, {at(0, 1), at(0, 4)}, "a2[a2.1>0 a2.2-[a2.2.2>1]] a3-[a3.1>1] aweb", QC_PAGES_EXTRACT);
  expect("outline, duplicated", {a}, {at(0, 0), at(0, 0), at(0, 3)}, "a1>0 a-- a3>2 aweb");
  const std::string own = "a1>0 a-- a2[a2.1>1 a2.2>2-[a2.2.1>2 a2.2.2>4]] a3>3-[a3.1>4] aweb";
  expect("outlines, appended", {a, b}, all(0, 5) + all(1, 5), own + " b1>5 b-- b2[b2.1>6 b2.2>7-[b2.2.1>7 b2.2.2>9]] b3>8-[b3.1>9] bweb");
  expect("outlines, in front", {a, b}, std::vector<Item>{at(1, 0)} + all(0, 5), "b1>0 b-- bweb a1>1 a-- a2[a2.1>2 a2.2>3-[a2.2.1>3 a2.2.2>5]] a3>4-[a3.1>5] aweb");
  expect("outlines, in the middle", {a, b}, all(0, 3) + std::vector<Item>{at(1, 3), at(0, 3)}, "a1>0 a-- a2[a2.1>1 a2.2>2-[a2.2.1>2]] b-- b3>3 bweb a3>4 aweb");
  expect("outlines, three", {plain("x", 2), b, a}, {at(0, 0), at(2, 0), at(1, 0), at(0, 1)}, "a1>1 a-- aweb b1>2 b-- bweb");
  Maker few("f", 2);
  few.outline({few.entry("gone", "/Dest [$0 /Fit]", {few.pages[1]})});
  few.set(few.root, "/PageMode", "/UseOutlines");
  if (Out o = expect("outline, nothing left", {few.bytes()}, {at(0, 0)}, "")) check(!o.root.hasKey("/Outlines") && !o.root.hasKey("/PageMode"), "doesn't open with an empty outline");

  // Entries below the 100th level aren't dropped in silence.
  Maker m("d", 3);
  Object below = m.entry("bottom", "/Dest [$0 /Fit]", {m.pages[1]});
  for (int i = 0; i < 150; i++) {
    Object up = m.entry("level", "/Dest [$0 /Fit]", {m.pages[1]});
    m.kids(up, {below}, true);
    below = up;
  }
  m.outline({below});
  if (Out o = make("an outline with 150 levels", {m.bytes()}, {at(0, 1), at(0, 0)}, 0, qc_pages_status(-1), Lenient))
    check(soup(o.bytes).find("bottom") != std::string::npos, "an outline with 150 levels keeps the last one");
}

// ---- Form fields -----------------------------------------------------------

static void fields() {
  // x and person.name on page 0, person.age on 1, one button of a group on each, a field without an annotation.
  auto form = [](const std::string &v, const std::string &font = "/Helvetica", const std::string &look = "/Helv 12 Tf 0 g") {
    Maker m(v, 3);
    m.font.replaceKey("/BaseFont", Object::newName(font));
    Object x = m.field(m.pages[0], "x", v), person = m.add("<< /T (person) /FT /Tx /TU (a person) >>"), name = m.field(m.pages[0], "name", v + "name", "/Parent $0 /DA (/Helv 9 Tf)", {person}),
           age = m.field(m.pages[1], "age", v + "age", "/Parent $0", {person});
    m.set(person, "/Kids", "[$0 $1]", {name, age});
    Object group = m.add("<< /T (group) /FT /Btn /Ff 49152 /V /one >>"), yes = m.form("0 0 5 5 re f"), no = m.form("0 0 5 5 re S");
    Object one = m.annotate(m.pages[0], "/Subtype /Widget /Parent $0 /AS /one /AP << /N << /one $1 /Off $2 >> >>", {group, yes, no});
    Object two = m.annotate(m.pages[1], "/Subtype /Widget /Parent $0 /AS /Off /AP << /N << /two $1 /Off $2 >> >>", {group, yes, no});
    m.set(group, "/Kids", "[$0 $1]", {one, two});
    Object hidden = m.add("<< /T (hidden) /FT /Tx /V (" + v + "hidden) >>");
    m.acroForm({x, person, group, hidden}, "/CO [$0 $1 $2] /DA (" + look + ")", {x, age, hidden});
    return m.bytes();
  };
  const std::string a = form("a"), b = form("b");
  auto expect = [](const char *what, const Strings &sources, const std::vector<Item> &items, const Strings &want, uint32_t warnings, size_t calculated, uint32_t options = 0) {
    Out o = make(what, sources, items, options);
    if (!o) return o;
    same(fieldsOf(o), want, what);
    same(o.r.warnings, warnings, std::string(what) + ": warnings");
    same(o.form.isDictionary() ? listOf(o.form.getKey("/CO")).size() : 0, calculated, std::string(what) + ": calculated fields");
    return o;
  };
  expect("fields, reordered", {a}, {at(0, 1), at(0, 0), at(0, 2)}, {"x@1", "person.name@1", "person.age@0", "group@1", "group@0", "hidden"}, 0, 3);
  expect("fields, one page deleted", {a}, {at(0, 0), at(0, 2)}, {"x@0", "person.name@0", "group@0", "hidden"}, 0, 2);
  expect("fields, one page extracted", {a}, {at(0, 1)}, {"person.age@0", "group@0"}, 0, 1, QC_PAGES_EXTRACT);
  if (Out o = expect("fields, none left", {a}, {at(0, 2)}, {}, 0, 0, QC_PAGES_EXTRACT)) check(!o.root.hasKey("/AcroForm"), "no empty form stays");
  if (Out o = expect("fields, duplicated", {a}, {at(0, 0), at(0, 0), at(0, 1)}, {"x@0", "person.name@0", "person.age@2", "group@0", "group@2", "hidden", "x 2@1", "person 2.name@1", "group 2@1"}, QC_PAGES_WARN_FIELDS, 4)) {
    Object f = o.form.getKey("/Fields").getArrayItem(4);
    check(f.getKey("/V").getUTF8Value() == "a", "a duplicated field keeps its value");
    f.replaceKey("/V", Object::newString("changed"));
    check(o.form.getKey("/Fields").getArrayItem(0).getKey("/V").getUTF8Value() == "a", "filling in a duplicated field leaves the other alone");
  }
  if (Out o = expect("fields, merged", {a, b}, all(0, 3) + all(1, 3),
                     {"x@0", "person.name@0", "person.age@1", "group@0", "group@1", "hidden", "x 2@3", "person 2.name@3", "person 2.age@4", "group 2@3", "group 2@4", "hidden 2"}, QC_PAGES_WARN_FIELDS, 6))
    check(o.form.getKey("/Fields").getArrayItem(4).getKey("/V").getUTF8Value() == "b", "a merged field keeps its value");
  expect("fields, merged three times", {a, b, b}, std::vector<Item>{at(0, 0), at(1, 0), at(2, 0)},
         {"x@0", "person.name@0", "group@0", "hidden", "x 2@1", "person 2.name@1", "group 2@1", "hidden 2", "x 3@2", "person 3.name@2", "group 3@2", "hidden 3"}, QC_PAGES_WARN_FIELDS, 6);
  expect("fields, into a plain file", {plain("p", 1), b}, std::vector<Item>{at(0, 0), at(1, 1)}, {"person.age@1", "group@1", "hidden"}, 0, 2);

  // The same font name for two fonts, and other settings for a whole form.
  const std::string courier = form("c", "/Courier", "/Helv 7 Tf 1 0 0 rg");
  if (Out o = make("fonts of fields clash", {a, courier, courier}, {at(0, 0), at(1, 0), at(2, 0)})) {
    Object fonts = o.form.getKey("/DR").getKey("/Font"), all = o.form.getKey("/Fields");
    auto lookOf = [&](Object f) {
      for (; f.isDictionary(); f = f.getKey("/Parent"))
        if (f.hasKey("/DA")) return f.getKey("/DA").getUTF8Value();
      return o.form.getKey("/DA").getUTF8Value();
    };
    auto fontOf = [&](const std::string &look) { return fonts.getKey(look.substr(0, look.find(' '))).getKey("/BaseFont").getName(); };
    const std::string mine = lookOf(all.getArrayItem(0)), theirs = lookOf(all.getArrayItem(4)), name = lookOf(all.getArrayItem(5).getKey("/Kids").getArrayItem(0));
    check(fontOf(mine) == "/Helvetica" && mine.find("12 Tf 0 g") != std::string::npos, "a field of the first form keeps its look: " + mine);
    check(fontOf(theirs) == "/Courier" && theirs.find(" 7 Tf 1 0 0 rg") != std::string::npos, "a field of the second form keeps its look: " + theirs);
    check(fontOf(name) == "/Courier" && name.find(" 9 Tf") != std::string::npos, "a field's own font is renamed: " + name);
  }
  // Settings of a form that the other one doesn't have.
  {
    Maker m("q", 1), n("n", 1);
    m.acroForm({m.field(m.pages[0], "m", "m")}, "/Q 2");
    n.acroForm({n.field(n.pages[0], "n", "n")});
    if (Out o = make("alignment of fields", {m.bytes(), n.bytes()}, all(0, 1) + all(1, 1))) {
      Object f = o.form.getKey("/Fields").getArrayItem(1);
      check(f.getKey("/Q").isInteger() && f.getKey("/Q").getIntValue() == 0, "a left-aligned field stays so in a right-aligned form");
    }
    // Both can't be had if only one of two forms wants its fields redrawn, but a file without a form has no say.
    n.set(n.root.getKey("/AcroForm"), "/NeedAppearances", "true");
    const std::string redrawn = n.bytes(), none = plain("p", 1);
    for (auto &files : {Strings{none, redrawn}, Strings{redrawn, none}})
      if (Out o = make(files[0] == none ? "fields to be redrawn, second" : "fields to be redrawn, first", files, all(0, 1) + all(1, 1)))
        check(o.form.getKey("/NeedAppearances").isBool(), "the wish to redraw fields stays");
    make("one form to be redrawn, one not", {m.bytes(), redrawn}, all(0, 1) + all(1, 1), 0, qc_pages_status(-1));
  }
  // A button that clears the fields of its own document, by name.
  {
    Maker m("b", 1);
    Object f = m.field(m.pages[0], "f", "v"), button = m.field(m.pages[0], "clear", "", "/A << /S /ResetForm /Fields [(f)] >>");
    m.set(button, "/FT", "/Btn"), m.set(button, "/Ff", "65536"), button.removeKey("/V");
    m.acroForm({f, button});
    const std::string s = m.bytes();
    if (Out o = make("a button that clears fields", {s, s}, {at(0, 0), at(1, 0)})) {
      const std::string named = o.annot(1, 1).getKey("/A").getKey("/Fields").getArrayItem(0).getUTF8Value(), own = o.annot(1, 0).getKey("/T").getUTF8Value();
      check(named == own, "a button clears \"" + named + "\", but its field is now \"" + own + "\"");
    }
  }
  // Nameless fields and names in UTF-16.
  {
    Maker m("o", 2);
    Object u = m.field(m.pages[0], "u", "1"), none = m.field(m.pages[0], "none", "2");
    u.replaceKey("/T", Object::newUnicodeString("\u0444\u043E\u0440\u043C\u0430"));
    none.removeKey("/T");
    m.acroForm({u, none});
    const std::string s = m.bytes();
    if (Out o = make("odd names of fields", {s, s}, {at(0, 0), at(0, 0), at(1, 0)})) check(o.form.getKey("/Fields").getArrayNItems() == 6, "odd names of fields: all are there");
  }

  // The XML copy of a form describes pages in their old order.
  Maker m("x", 2);
  m.acroForm({m.field(m.pages[0], "f", "v")}, "/XFA [(template) $0]", {m.stream("<template/>")});
  const std::string xfa = m.bytes();
  if (Out o = make("XFA, reordered", {xfa}, {at(0, 1), at(0, 0)})) check(!o.form.hasKey("/XFA") && o.r.warnings == QC_PAGES_WARN_XFA, "XFA goes when pages move");
  if (Out o = make("XFA, turned", {xfa}, {at(0, 0, 90), at(0, 1)})) check(o.form.hasKey("/XFA") == !(o.r.warnings & QC_PAGES_WARN_XFA), "XFA stays, or there is a warning");
  if (Out o = make("XFA, merged", {plain("p", 1), xfa}, {at(0, 0), at(1, 0)})) check(!o.form.hasKey("/XFA") && o.r.warnings == QC_PAGES_WARN_XFA, "XFA of a second source goes");
  m.set(m.root, "/NeedsRendering", "true");
  make("dynamic XFA", {m.bytes()}, all(0, 2), 0, QC_PAGES_UNSUPPORTED);
  if (Out o = make("dynamic XFA as a second source", {xfa, m.bytes()}, {at(0, 0), at(1, 0)}, 0, QC_PAGES_UNSUPPORTED); true) same(o.r.source, 1, "dynamic XFA: names the source");
}

// ---- Annotations -----------------------------------------------------------

static void annotations() {
  Maker m("n", 3);
  Object note = m.annotate(m.pages[0], "/Subtype /Text /Contents (note) /P $0", {m.pages[0]}), popup = m.annotate(m.pages[0], "/Subtype /Popup /Parent $0", {note});
  note.replaceKey("/Popup", popup);
  m.annotate(m.pages[0], "/Subtype /Text /Contents (reply) /IRT $0 /RT /R", {note});
  Object shared = m.annotate(m.pages[0], "/Subtype /Square /Contents (shared)");
  m.pages[0].getKey("/Annots").appendItem(m.val("<< /Type /Annot /Subtype /Square /Rect [1 2 3 4] /Contents (direct) >>"));
  m.set(m.pages[1], "/Annots", "[$0]", {shared});
  m.pages[2].replaceKey("/Annots", m.pdf.makeIndirectObject(m.val("[<< /Type /Annot /Subtype /Link /Rect [1 2 3 4] /Dest [$0 /Fit] >>]", {m.pages[0]})));
  const std::string bytes = m.bytes();
  auto noteTexts = [](const Out &o, size_t page) {
    Strings out;
    for (auto &a : listOf(Object(o.pages[page]).getKey("/Annots"))) out.push_back(a.isDictionary() && a.hasKey("/Contents") ? a.getKey("/Contents").getUTF8Value() : "");
    return out;
  };
  const Strings all5{"note", "", "reply", "shared", "direct"};
  if (Out o = make("annotations, twice", {bytes}, {at(0, 0), at(0, 0), at(0, 2)})) {
    same(noteTexts(o, 0), all5, "annotations");
    same(noteTexts(o, 1), all5, "annotations of a duplicate");
    same(linkTo(o, 2, 0), 0, "a link in an indirect list");
  }
  if (Out o = make("an annotation that two pages share", {bytes}, {at(0, 1), at(0, 2)}, 0, QC_PAGES_OK, Lenient)) same(noteTexts(o, 0), {"shared"}, "a shared annotation stays with the other page");
  if (Out o = make("a list that two pages share", {[] {
        Maker s("s", 2);
        s.annotate(s.pages[0], "/Subtype /Square /Contents (both)");
        Object list = s.pdf.makeIndirectObject(s.pages[0].getKey("/Annots"));
        s.pages[0].replaceKey("/Annots", list), s.pages[1].replaceKey("/Annots", list);
        return s.bytes();
      }()}, {at(0, 1), at(0, 1)}, 0, QC_PAGES_OK, Lenient))
    same(noteTexts(o, 1), {"both"}, "a shared list");
  if (Out o = make("annotations, merged", {plain("p", 1), bytes}, {at(1, 0), at(0, 0), at(1, 0)})) same(noteTexts(o, 2), all5, "annotations of a merged duplicate");
}

// ---- Labels, layers, attachments, threads ----------------------------------

static void labelling() {
  Maker m("l", 5);
  m.set(m.root, "/PageLabels", "<< /Nums [0 << /S /r >> 2 << /S /D /St 10 >> 4 << /P (Cover) >>] >>");
  const std::string bytes = m.bytes(), none = plain("n", 2);
  auto expect = [](const char *what, const Strings &sources, const std::vector<Item> &items, const Strings &want) {
    if (Out o = make(what, sources, items)) same(labels(o), want, what);
  };
  expect("labels, same", {bytes}, all(0, 5), {"r1", "r2", "D10", "D11", "Cover"});
  expect("labels, reordered", {bytes}, {at(0, 4), at(0, 3), at(0, 0), at(0, 1), at(0, 2)}, {"Cover", "D11", "r1", "r2", "D10"});
  expect("labels, duplicated", {bytes}, {at(0, 2), at(0, 2), at(0, 3)}, {"D10", "D10", "D11"});
  expect("labels, merged with a file without", {bytes, none}, {at(0, 1), at(1, 0), at(1, 1), at(0, 3)}, {"r2", "D2", "D3", "D11"});
  expect("labels, merged into a file without", {none, bytes}, {at(0, 0), at(1, 1), at(0, 1)}, {"D1", "r2", "D3"});
  if (Out o = make("labels, none", {none}, {at(0, 1)})) check(!o.root.hasKey("/PageLabels"), "no labels where there were none");
  if (Out o = make("labels of an unused file", {bytes, none}, {at(1, 0)})) check(!o.root.hasKey("/PageLabels"), "labels of left-out pages go");
  for (const char *odd : {"<< /Nums [2 << /S /D /P (A-) >>] >>", "<< /Nums [0 << /S /D /St 0 >>] >>", "<< /Nums [0 << /S /X >>] >>", "<< /Nums [0 42 1 << /S /A >>] >>", "<< >>", "[]", "<< /Nums [0 << /S /R /St 5000 >>] >>",
                          "<< /Nums [0 << /S /a /St 27 /P <FEFF00E400280029> >>] >>", "<< /Nums [0 << /P () >>] >>"}) {
    Maker o("o", 4);
    o.set(o.root, "/PageLabels", odd);
    make(std::string("odd labels ") + odd, {o.bytes()}, {at(0, 3), at(0, 1), at(0, 0)}, 0, QC_PAGES_OK, Lenient);
  }
}

static void layering() {
  // One layer shows, one doesn't, and the default differs.
  auto layered = [](const std::string &n, const std::string &state) {
    Maker m;
    Object on = m.add("<< /Type /OCG /Name (" + n + "on) >>"), off = m.add("<< /Type /OCG /Name (" + n + "off) >>");
    for (int i = 0; i < 2; i++)
      m.page(say(n + "-" + to_string(i)) + "/OC /On BDC 0 0 1 rg 0 0 200 100 re f EMC /OC /Off BDC 1 0 0 rg 0 100 200 100 re f EMC",
             "/Resources << /Font << /F1 $0 >> /Properties << /On $1 /Off $2 >> >>", {m.font, on, off});
    m.set(m.root, "/OCProperties", "<< /OCGs [$0 $1] /D << " + state + " /Order [[(" + n + ") $0 $1]] >> >>", {on, off});
    return m.bytes();
  };
  const std::string on = layered("a", "/OFF [$1]"), off = layered("b", "/BaseState /OFF /ON [$0]"), loud = layered("c", "/BaseState /ON /OFF [$1]");
  auto right = [&](const char *what, const Out &o, size_t pages) {
    for (size_t i = 0; o && i < pages; i++) {
      auto p = draw(o.bytes, int(i), 1);
      check(p.at(0.9, 0.9) == 0xFF0000 && p.at(0.9, 0.3) == 0xFFFFFF, std::string(what) + ": layers on page " + to_string(i));
    }
    if (o) check(o.root.getKey("/OCProperties").getKey("/D").getKey("/Order").getArrayNItems() == int(pages), std::string(what) + ": names in the list of layers");
  };
  right("layers, on by default first", make("layers, on by default first", {on, off, loud}, {at(0, 0), at(1, 0), at(2, 1)}), 3);
  right("layers, off by default first", make("layers, off by default first", {off, on, loud}, {at(1, 0), at(0, 0), at(2, 1)}), 3);
  if (Out o = make("layers into a plain file", {plain("p", 1), off}, {at(1, 0), at(0, 0)})) check(draw(o.bytes, 0, 1).at(0.9, 0.3) == 0xFFFFFF, "a hidden layer stays hidden in a plain file");
}

static void attachments() {
  auto with = [](const std::string &n) {
    Maker m(n, 2);
    Object file = m.add("<< /Type /Filespec /F (f.txt) /EF << /F $0 >> >>", {m.stream(n + " attached", "<< /Type /EmbeddedFile >>")});
    m.set(m.root, "/Names", "<< /EmbeddedFiles << /Names [(f.txt) $0] >> >>", {file});
    m.set(m.root, "/AF", "[$0]", {file});
    m.annotate(m.pages[1], "/Subtype /FileAttachment /FS << /Type /Filespec /F (g.txt) /EF << /F $0 >> >>", {m.stream(n + " pinned")});
    return m.bytes();
  };
  const std::string a = with("a"), b = with("b");
  auto expect = [](const char *what, const Strings &sources, const std::vector<Item> &items, uint32_t options, const Strings &in, const Strings &gone, bool warns) {
    Out o = make(what, sources, items, options);
    if (!o) return;
    const std::string s = soup(o.bytes);
    for (auto &t : in) check(s.find(t) != std::string::npos, std::string(what) + ": has \"" + t + "\"");
    for (auto &t : gone) check(s.find(t) == std::string::npos, std::string(what) + ": doesn't have \"" + t + "\"");
    same(o.r.warnings, warns ? uint32_t(QC_PAGES_WARN_ATTACHMENTS) : 0u, std::string(what) + ": warnings");
  };
  expect("attachments, page deleted", {a}, {at(0, 0)}, 0, {"a attached"}, {"a pinned"}, false);
  expect("attachments, page extracted", {a}, {at(0, 1)}, QC_PAGES_EXTRACT, {"a pinned"}, {"a attached"}, true);
  expect("attachments, all extracted", {a}, {at(0, 1), at(0, 0)}, QC_PAGES_EXTRACT, {"a pinned", "a attached"}, {}, false);
  expect("attachments, merged", {a, b}, all(0, 2) + all(1, 2), 0, {"a attached", "b attached", "a pinned", "b pinned"}, {}, false);
  expect("attachments, one page inserted", {a, b}, all(0, 2) + std::vector<Item>{at(1, 0)}, 0, {"a attached"}, {"b attached", "b pinned"}, true);
}

static void threads() {
  // Two articles; the second is only on page 2.
  auto with = [](const std::string &n) {
    Maker m(n, 3);
    Objects list;
    for (const std::vector<int> &places : {std::vector<int>{0, 1, 2, 0}, std::vector<int>{2, 2}}) {
      Object t = m.add("<< /I << /Title (" + n + to_string(list.size()) + ") >> >>");
      Objects beads;
      for (int p : places) {
        beads.push_back(m.add("<< /P $0 /R [0 0 9 9] >>", {m.pages[size_t(p)]}));
        if (!m.pages[size_t(p)].hasKey("/B")) m.pages[size_t(p)].replaceKey("/B", Object::newArray());
        m.pages[size_t(p)].getKey("/B").appendItem(beads.back());
      }
      for (size_t i = 0; i < beads.size(); i++) beads[i].replaceKey("/N", beads[(i + 1) % beads.size()]), beads[(i + 1) % beads.size()].replaceKey("/V", beads[i]);
      beads[0].replaceKey("/T", t), t.replaceKey("/F", beads[0]);
      list.push_back(t);
    }
    m.root.replaceKey("/Threads", Object::newArray(list));
    return m.bytes();
  };
  auto route = [](const Out &o) {
    Strings out;
    for (auto &t : listOf(Object(o.root).getKey("/Threads"))) {
      std::string s;
      Object b = t.getKey("/F");
      do s += to_string(o.pageOf(b.getKey("/P"))), b = b.getKey("/N");
      while (b.getObjGen() != t.getKey("/F").getObjGen() && s.size() < 20);
      out.push_back(t.getKey("/I").getKey("/Title").getUTF8Value() + ":" + s);
    }
    return out;
  };
  const std::string a = with("a"), b = with("b");
  if (Out o = make("articles, reordered", {a}, {at(0, 2), at(0, 1), at(0, 0)})) same(route(o), {"a0:2102", "a1:00"}, "articles, reordered");
  if (Out o = make("articles, first page left out", {a}, {at(0, 1), at(0, 2)})) same(route(o), {"a0:01", "a1:11"}, "articles, first page left out");
  if (Out o = make("articles, last page left out", {a}, {at(0, 0)})) same(route(o), {"a0:00"}, "articles, last page left out");
  if (Out o = make("articles, merged", {a, b}, all(0, 3) + std::vector<Item>{at(1, 2)})) same(route(o), {"a0:0120", "a1:22", "b0:3", "b1:33"}, "articles, merged");
}

// ---- Tags ------------------------------------------------------------------

static void tagging() {
  // Page 0: a heading and the start of a paragraph. Page 1: its end, a link and a figure. Page 2: a table in a section.
  auto tagged = [](const std::string &n, const std::string &role = "/H1", const std::string &extra = "") {
    Maker m;
    for (int i = 0; i < 3; i++) m.page(marked(n + "-" + to_string(i)) + marked("more", 1) + marked("and more", 2));
    Object link = m.link(m.pages[1], "/Dest [$0 /Fit] /StructParent 7", {m.pages[0]});
    Object tree = m.add("<< /Type /StructTreeRoot /RoleMap << /Title " + role + " /Mine /Title >> /ClassMap << /C1 << /O /Layout /TextAlign " + role + " >> >> " + extra + " >>");
    Object doc = m.add("<< /S /Document /P $0 >>", {tree});
    Object head = m.add("<< /S /Title /C /C1 /P $0 /Pg $1 /K 0 /ID (h) >>", {doc, m.pages[0]});
    Object para = m.add("<< /S /P /P $0 /Pg $1 /K [1 << /Type /MCR /Pg $2 /MCID 0 >>] /ActualText (both) >>", {doc, m.pages[0], m.pages[1]});
    Object anchor = m.add("<< /S /Link /P $0 /Pg $1 /K [<< /Type /OBJR /Obj $2 >> 1] >>", {doc, m.pages[1], link});
    Object figure = m.add("<< /S /Figure /P $0 /Pg $1 /K 2 /Alt (a figure) >>", {doc, m.pages[1]});
    Object section = m.add("<< /S /Sect /P $0 >>", {doc}), empty = m.add("<< /S /NonStruct /P $0 >>", {section});
    Object th = m.add("<< /S /TH /P $0 /Pg $1 /K 0 /ID (th) >>", {section, m.pages[2]}), td = m.add("<< /S /Mine /P $0 /Pg $1 /K 1 /A << /O /Table /Headers [(th)] >> >>", {section, m.pages[2]});
    m.set(section, "/K", "[$0 $1 $2]", {th, empty, td});
    m.set(doc, "/K", "[$0 $1 $2 $3 $4]", {head, para, anchor, figure, section});
    tree.replaceKey("/K", doc);
    m.set(tree, "/IDTree", "<< /Names [(h) $0 (th) $1] >>", {head, th});
    m.set(tree, "/ParentTree", "<< /Nums [0 [$0 $1 null] 1 [$1 $2 $3] 2 [$4 $5 null] 7 $2] >>", {head, para, anchor, figure, th, td});
    for (int i = 0; i < 3; i++) m.pages[size_t(i)].replaceKey("/StructParents", Object::newInteger(i));
    m.root.replaceKey("/StructTreeRoot", tree);
    m.set(m.root, "/MarkInfo", "<< /Marked true >>");
    return m.bytes();
  };
  const std::string a = tagged("a"), b = tagged("b", "/H2");
  auto expect = [](const char *what, const Strings &sources, const std::vector<Item> &items, const std::string &want, uint32_t options = 0) {
    Out o = make(what, sources, items, options);
    if (o) check(tagsOf(o) == want, std::string(what) + ": tags\n  got    " + tagsOf(o) + "\n  wanted " + want);
    if (o) check(!(o.r.warnings & QC_PAGES_WARN_TAGS), std::string(what) + ": no warning about tags");
    return o;
  };
  expect("tags, same", {a}, all(0, 3), "Document(Title(0:0) P(0:1 1:0) Link(1@ 1:1) Figure(1:2) Sect(TH(2:0) NonStruct() Mine(2:1)))");
  expect("tags, reordered", {a}, {at(0, 2), at(0, 0), at(0, 1)}, "Document(Title(1:0) P(1:1 2:0) Link(2@ 2:1) Figure(2:2) Sect(TH(0:0) NonStruct() Mine(0:1)))");
  if (Out o = expect("tags, first page only", {a}, {at(0, 0)}, "Document(Title(0:0) P(0:1))")) check(soup(o.bytes).find("both") == std::string::npos, "text for a whole paragraph goes with half of it");
  expect("tags, second page only", {a}, {at(0, 1)}, "Document(P(0:0) Link(0@ 0:1) Figure(0:2))", QC_PAGES_EXTRACT);
  expect("tags, third page only", {a}, {at(0, 2)}, "Document(Sect(TH(0:0) NonStruct() Mine(0:1)))");
  expect("tags, first page twice", {a}, {at(0, 0), at(0, 0)}, "Document(Title(0:0) P(0:1)) Document(Title(1:0) P(1:1))");
  expect("tags, a page with a link twice", {a}, {at(0, 1), at(0, 0), at(0, 1)}, "Document(Title(1:0) P(1:1 0:0) Link(0@ 0:1) Figure(0:2) P(2:0) Link(2@ 2:1) Figure(2:2))");
  expect("tags, a table twice", {a}, {at(0, 2), at(0, 2)}, "Document(Sect(TH(0:0) NonStruct() Mine(0:1))) Document(Sect(TH(1:0) NonStruct() Mine(1:1)))");
  if (Out o = expect("tags, merged", {a, b}, {at(0, 0), at(1, 0), at(1, 2)}, "Document(Title(0:0) P(0:1)) Document(Title_2(1:0) P(1:1) Sect(TH(2:0) NonStruct() Mine_2(2:1)))")) {
    Object tree = o.root.getKey("/StructTreeRoot"), roles = tree.getKey("/RoleMap"), second = tree.getKey("/K").getArrayItem(1), head = second.getKey("/K").getArrayItem(0);
    check(roles.getKey("/Title").isNameAndEquals("/H1") && roles.getKey("/Title_2").isNameAndEquals("/H2"), "clashing roles: " + roles.unparse());
    check(roles.getKey("/Mine").isNameAndEquals("/Title") && roles.getKey("/Mine_2").isNameAndEquals("/Title_2"), "roles that lead to clashing roles: " + roles.unparse());
    check(tree.getKey("/ClassMap").getKey(head.getKey("/C").getName()).getKey("/TextAlign").isNameAndEquals("/H2"), "clashing classes");
    check(head.getKey("/ID").getStringValue() != "h" && lookUp(tree.getKey("/IDTree"), head.getKey("/ID").getStringValue()).getObjGen() == head.getObjGen(), "clashing IDs");
    Object td = second.getKey("/K").getArrayItem(2).getKey("/K").getArrayItem(2), th = second.getKey("/K").getArrayItem(2).getKey("/K").getArrayItem(0);
    check(td.getKey("/A").getKey("/Headers").getArrayItem(0).getStringValue() == th.getKey("/ID").getStringValue(), "a cell still names its header");
  }
  // A section describes a paragraph that runs over two pages: the description is about the left-out half, too.
  {
    Maker m;
    for (int i = 0; i < 2; i++) m.page(marked("s-" + to_string(i)), "/StructParents " + to_string(i));
    Object tree = m.add("<< /Type /StructTreeRoot >>"), section = m.add("<< /S /Sect /P $0 /Alt (SECRETalt) /ActualText (SECRETtext) >>", {tree});
    Object para = m.add("<< /S /P /P $0 /K [<< /Type /MCR /Pg $1 /MCID 0 >> << /Type /MCR /Pg $2 /MCID 0 >>] >>", {section, m.pages[0], m.pages[1]});
    section.replaceKey("/K", para), tree.replaceKey("/K", section);
    m.set(tree, "/ParentTree", "<< /Nums [0 [$0] 1 [$0]] >>", {para});
    m.root.replaceKey("/StructTreeRoot", tree);
    if (Out o = expect("half of a section", {m.bytes()}, {at(0, 0)}, "Sect(P(0:0))", QC_PAGES_EXTRACT)) check(soup(o.bytes).find("SECRET") == std::string::npos, "the description of a whole section goes with half of it");
  }
  // A type that only the first document redefines.
  {
    Maker m, n;
    m.page(marked("m")), n.page(marked("n"));
    m.tag("", "/RoleMap << /P /Artifact >>"), n.tag();
    if (Out o = make("a role that only one file has", {m.bytes(), n.bytes()}, {at(0, 0), at(1, 0)})) {
      Object tree = o.root.getKey("/StructTreeRoot"), type = tree.getKey("/K").getArrayItem(1).getKey("/K");
      type = (type.isArray() ? type.getArrayItem(0) : type).getKey("/S");
      const Object meaning = tree.getKey("/RoleMap").getKey(type.getName());
      check(!const_cast<Object &>(meaning).isNameAndEquals("/Artifact"), "the roles of one document don't change the types of another");
    }
  }
  expect("tags into a plain file", {plain("p", 2), a}, {at(0, 0), at(1, 0), at(0, 1)}, "Document(Title(1:0) P(1:1))");
  expect("a plain file into tags", {a, plain("p", 2)}, {at(0, 0), at(1, 0)}, "Document(Title(0:0) P(0:1))");
  // Numbers that were left over when another program removed the tags.
  Maker left("left", 2);
  left.pages[0].replaceKey("/StructParents", Object::newInteger(0));
  left.link(left.pages[1], "/Dest [$0 /Fit] /StructParent 1", {left.pages[0]});
  const std::string leftover = left.bytes();
  expect("leftover numbers after tags", {a, leftover}, {at(0, 0), at(1, 0), at(1, 1)}, "Document(Title(0:0) P(0:1))");
  expect("leftover numbers before tags", {leftover, a}, {at(0, 0), at(0, 1), at(1, 0)}, "Document(Title(2:0) P(2:1))");
  // Languages.
  {
    Maker m, n;
    m.page(marked("m")), n.page(marked("n"));
    m.tag(), n.tag();
    m.set(m.root, "/Lang", "(de)"), n.set(n.root, "/Lang", "(fr)");
    if (Out o = make("two languages", {m.bytes(), n.bytes()}, {at(0, 0), at(1, 0)}))
      check(o.root.getKey("/Lang").getUTF8Value() == "de" && o.root.getKey("/StructTreeRoot").getKey("/K").getArrayItem(1).getKey("/Lang").isString(), "the second language is kept");
  }
  for (const char *odd : {"null", "42", "<< >>", "<< /K 5 >>", "<< /K [null 7 (x)] /ParentTree 3 >>", "<< /K << /S /Document /K [<< >> << /S 3 >> [1 2]] >> /ParentTree [] >>"}) {
    Maker m;
    for (int i = 0; i < 2; i++) m.page(marked("odd-" + to_string(i)), "/StructParents 0");
    m.root.replaceKey("/StructTreeRoot", m.pdf.makeIndirectObject(m.val(odd)));
    const std::string s = m.bytes();
    make(std::string("odd tags ") + odd, {s}, {at(0, 1), at(0, 1)}, 0, QC_PAGES_OK, Lenient);
    make(std::string("odd tags, merged ") + odd, {a, s}, {at(0, 0), at(1, 0)}, 0, QC_PAGES_OK, Lenient);
  }
}

// ---- Resources -------------------------------------------------------------

static void resources() {
  // Every page has the one list for the whole document.
  auto with = [](const std::string &n) {
    Maker m;
    Object list = m.add("<< /Font << /F1 $0 >> /XObject << >> /ExtGState << /G0 << /ca 0.5 >> >> >>", {m.font});
    for (int i = 0; i < 4; i++) list.getKey("/XObject").replaceKey("/Im" + to_string(i), m.image("picture " + n + to_string(i), "/Name /Im" + to_string(i)));
    for (int i = 0; i < 4; i++) m.page(say(n + "-" + to_string(i)) + "q 50 0 0 50 0 0 cm /Im#3" + to_string(i) + " Do Q", "/Resources $0", {list});
    return m.bytes();
  };
  const std::string a = with("a"), b = with("b");
  auto count = [](const std::string &s, const std::string &what) {
    int n = 0;
    for (size_t i = 0; (i = s.find(what, i)) != std::string::npos; i++) n++;
    return n;
  };
  auto streams = [](const Out &o) {
    int n = 0;
    for (auto &s : o.pdf->getAllObjects()) n += s.isStream();
    return n;
  };
  if (Out o = make("shared resources, extracted", {a}, {at(0, 1), at(0, 3)}, QC_PAGES_EXTRACT)) {
    const std::string s = soup(o.bytes);
    check(s.find("picture a1") != std::string::npos && s.find("picture a3") != std::string::npos, "pictures of pages that stay");
    check(s.find("picture a0") == std::string::npos && s.find("picture a2") == std::string::npos, "no pictures of other pages");
    same(streams(o), 4, "streams after extracting two pages");
  }
  if (Out o = make("shared resources, duplicated", {a}, all(0, 4) + all(0, 4) + all(0, 4))) same(streams(o), 8, "streams after tripling a document");
  if (Out o = make("shared resources, merged", {a, b}, all(0, 4) + all(1, 4) + all(1, 4))) {
    same(streams(o), 16, "streams after merging");
    check(count(o.bytes, "/BaseFont") <= 2, "fonts after merging: " + to_string(count(o.bytes, "/BaseFont")));
  }
  // Pictures aren't contents, whatever their data looks like.
  for (auto &[data, filter] : std::map<std::string, std::string>{{"\xFF\xD8 no real JPEG", "/Filter /DCTDecode"}, {"q\nID \x01\x02 /Im1 Do", ""}}) {
    Maker m;
    Object list = m.add("<< /Font << /F1 $0 >> /XObject << /Im0 $1 /Im1 $2 >> >>", {m.font, m.image(data + " 0", filter), m.image(data + " 1", filter)});
    for (int i = 0; i < 2; i++) m.page(say("j-" + to_string(i)) + "q 50 0 0 50 0 0 cm /Im" + to_string(i) + " Do Q", "/Resources $0", {list});
    const std::string what = filter.empty() ? "a picture that looks like contents" : "a JPEG from a shared list";
    if (Out o = make(what, {m.bytes([](QPDFWriter &w) { w.setDecodeLevel(qpdf_dl_none), w.setCompressStreams(false); })}, {at(0, 0)}, QC_PAGES_EXTRACT)) same(streams(o), 2, what + ": streams");
  }
  // Contents that can't be read may use anything, so their resources stay.
  {
    Maker m;
    Object picture = m.image("seen");
    m.page(say("m-0")), m.page("");
    m.set(m.pages[0], "/Resources", "<< /Font << /F1 $0 >> /XObject << /Im $1 >> >>", {m.font, picture});
    m.pages[0].replaceKey("/Contents", m.val("[$0 $1 $2]", {m.stream(say("m-0") + "q 50 0 0 50 0 0 cm /I"), m.stream("m Do Q"), m.stream(" /Im Do")}));
    if (Out o = make("contents in several parts", {m.bytes()}, {at(0, 0)})) check(soup(o.bytes).find("seen") != std::string::npos, "contents in several parts keep their picture");
  }
  // Used in ways that are easy to miss: each picture has to stay.
  using Use = std::function<void(Maker &, Object, Object)>;
  const std::string draws = "/Resources << /XObject << /Im $0 >> >>", big = "q 50 0 0 50 0 0 cm /Fm Do Q";
  auto put = [](Maker &m, Object page, const char *category, const std::string &entries, const Objects &args, const std::string &content) {
    page.getKey("/Resources").replaceKey(category, m.val(entries, args));
    page.replaceKey("/Contents", m.stream(say("m-0") + content));
  };
  auto type3 = [](Maker &m, const std::string &extra, const Objects &args) {
    return m.add("<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1 1] /FontMatrix [1 0 0 1 0 0] /FirstChar 65 /LastChar 65 /Widths [1] "
                 "/Encoding << /Differences [65 /x] >> /CharProcs << /x $0 >> " + extra + " >>", args);
  };
  const std::string letter = "BT /T3 50 Tf 10 10 Td (A) Tj ET";
  const std::pair<const char *, Use> ways[] = {
      {"a form without resources", [&](Maker &m, Object p, Object im) { put(m, p, "/XObject", "<< /Fm $0 /Im $1 >>", {m.form("/Im Do"), im}, big); }},
      {"a form in a form", [&](Maker &m, Object p, Object im) {
         Object inner = m.form("/Im Do", draws, {im});
         put(m, p, "/XObject", "<< /Fm $0 >>", {m.form("/In Do", "/Resources << /XObject << /In $0 >> >>", {inner})}, big);
       }},
      {"a pattern", [&](Maker &m, Object p, Object im) {
         Object tile = m.stream("50 0 0 50 0 0 cm /Im Do", "<< /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 50 50] /XStep 50 /YStep 50 " + draws + " >>", {im});
         put(m, p, "/Pattern", "<< /Pt $0 >>", {tile}, "/Pattern cs /Pt scn 0 0 100 100 re f");
       }},
      {"a soft mask", [&](Maker &m, Object p, Object im) {
         Object group = m.form("200 0 0 200 0 0 cm /Im Do", "/Group << /S /Transparency /CS /DeviceGray >> " + draws, {im});
         put(m, p, "/ExtGState", "<< /Gs << /SMask << /S /Luminosity /G $0 >> >> >>", {group}, "/Gs gs 0 0 200 100 re f");
       }},
      {"a Type 3 font", [&](Maker &m, Object p, Object im) {
         put(m, p, "/Font", "<< /F1 $0 /T3 $1 >>", {m.font, type3(m, "/Resources << /XObject << /Im $1 >> >>", {m.stream("1 0 d0 /Im Do"), im})}, letter);
       }},
      {"a Type 3 font without resources", [&](Maker &m, Object p, Object im) {
         p.getKey("/Resources").replaceKey("/XObject", m.val("<< /Im $0 >>", {im}));
         put(m, p, "/Font", "<< /F1 $0 /T3 $1 >>", {m.font, type3(m, "", {m.stream("1 0 d0 /Im Do")})}, letter);
       }},
      {"an annotation", [&](Maker &m, Object p, Object im) {
         p.replaceKey("/Contents", m.stream(say("m-0")));
         m.annotate(p, "/Subtype /Stamp /F 4 /AP << /N $0 >>", {m.form("200 0 0 200 0 0 cm /Im Do", draws, {im})});
       }},
      {"the icon of a button", [&](Maker &m, Object p, Object im) {
         p.replaceKey("/Contents", m.stream(say("m-0")));
         Object b = m.field(p, "b", "b");
         m.set(b, "/FT", "/Btn"), m.set(b, "/Ff", "65536"), b.removeKey("/V");
         m.set(b, "/MK", "<< /I $0 >>", {m.form("/Im Do", draws, {im})});
         m.acroForm({b});
       }},
  };
  for (auto &way : ways)
    for (bool also : {false, true}) {  // the left-out page may draw the same picture itself
      Maker m;
      Object im = m.image("precious picture, seen in an odd place"), p = m.page("");
      way.second(m, p, im);
      m.page(say("m-1") + (also ? "q 50 0 0 50 0 0 cm /Pic Do Q" : ""), "/Resources << /Font << /F1 $0 >> /XObject << /Pic $1 >> >>", {m.font, im});
      const std::string what = std::string("a picture in ") + way.first + (also ? ", also on a left-out page" : ""), s = m.bytes();
      if (Out o = make(what, {s}, {at(0, 0)}, QC_PAGES_EXTRACT)) {
        check(soup(o.bytes).find("precious picture") != std::string::npos, what + ": stays");
        check(draw(o.bytes, 0).px == draw(s, 0).px, what + ": looks the same");
      }
    }
  // A left-out page can draw what stays in the file for another reason.
  {
    Maker m("m", 2);
    Object im = m.image("a picture of a page that is also in a template");
    m.set(m.pages[1], "/Resources", "<< /Font << /F1 $0 >> /XObject << /Im $1 >> >>", {m.font, im});
    m.pages[1].replaceKey("/Contents", m.stream(say("m-1") + "/Im Do"));
    Object t = m.add("<< /Type /Template /MediaBox [0 0 9 9] /Contents $0 /Resources << /XObject << /Im $1 >> >> >>", {m.stream("/Im Do"), im});
    m.set(m.root, "/Names", "<< /Templates << /Names [(t) $0] >> >>", {t});
    make("a picture of a template, page deleted", {m.bytes()}, {at(0, 0)}, 0, QC_PAGES_OK, Lenient);
  }
  // Inherited attributes.
  Maker m;
  for (int i = 0; i < 3; i++) m.page(say("i-" + to_string(i)) + "/Im Do"), m.pages.back().removeKey("/Resources"), m.pages.back().removeKey("/MediaBox");
  m.root.getKey("/Pages").replaceKey("/Resources", m.val("<< /Font << /F1 $0 >> /XObject << /Im $1 >> >>", {m.font, m.image("inherited")}));
  m.set(m.root.getKey("/Pages"), "/MediaBox", "[0 0 210 310]");
  m.set(m.root.getKey("/Pages"), "/Rotate", "90");
  const std::string heir = m.bytes();
  if (Out o = make("inherited attributes, merged", {plain("p", 1), heir}, {at(0, 0), at(1, 1)}))
    check(draw(o.bytes, 1).pageW == 310 && draw(o.bytes, 1).px == draw(heir, 1).px && draw(o.bytes, 0).pageW == 200, "inherited attributes, merged");
  if (Out o = make("inherited attributes and a blank page", {heir}, {blank(50, 60), at(0, 2)})) check(draw(o.bytes, 0).pageW == 50 && draw(o.bytes, 1).pageW == 310, "a blank page inherits nothing");
}

// ---- Nothing of a left-out page stays --------------------------------------

// Page 0 says KEEP, page 1 has a different SECRET in every place that belongs to it alone.
static std::string secretive(Strings &secrets) {
  Maker m("KEEP", 1);
  auto S = [&](const std::string &where) { return secrets.push_back("SECRET" + where + "."), secrets.back(); };
  auto text = [&](const std::string &where) { return "(" + S(where) + ")"; };
  auto key = [&](const std::string &where) { return "/" + S(where); };
  Object p0 = m.pages[0];

  // What it draws. Both pages have one list of resources.
  Object deep = m.form(say(S("nestedform")) + "/Im Do", "/Resources << /XObject << /Im $0 >> >>", {m.image(S("nestedimage"))});
  Object shown = m.form(say("KEEPform"), "/Resources << /XObject << " + key("unusedinform") + " $0 >> /Font << /F1 $1 >> >>", {m.image(S("unusedimageinform")), m.font});
  Object masked = m.image(S("image"), "/SMask $0", {m.image(S("imagemask"))});
  Object tile = m.stream(say(S("pattern")), "<< /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 9 9] /XStep 9 /YStep 9 /Resources << >> >>");
  Object state = m.add("<< /SMask << /S /Luminosity /G $0 >> >>", {m.form(say(S("softmask")), "/Group << /S /Transparency >>")});
  Object type3 = m.add("<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1 1] /FontMatrix [1 0 0 1 0 0] /FirstChar 65 /LastChar 65 /Widths [1] /Encoding << /Differences [65 /x] >> /CharProcs << /x $0 >> >>", {m.stream("1 0 d0 % " + S("type3"))});
  Object embedded = m.add("<< /Type /Font /Subtype /TrueType /BaseFont " + key("fontname") + " /FontDescriptor << /Type /FontDescriptor /FontFile2 $0 >> >>", {m.stream(S("fontfile"))});
  Object shading = m.add("<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 1 1] /Function $0 >>", {m.stream("{ pop 0 0 0 } % " + S("shading"), "<< /FunctionType 4 /Domain [0 1] /Range [0 1 0 1 0 1] >>")});
  Object layer = m.add("<< /Type /OCG /Name " + text("layer") + " >>");
  Object list = m.add("<< /Font << /F1 $0 /T3 $1 " + key("fontkey") + " $2 >> /XObject << /Keep $3 /Fm $4 /Im $5 >> /Pattern << /Pt $6 >> /ExtGState << /Gs $7 >> /Shading << /Sh $8 >> /Properties << /Oc $9 /Pr << /Note " +
                          text("propertylist") + " >> >> /ColorSpace << /Cs [/Separation " + key("colour") + " /DeviceGray << /FunctionType 2 /Domain [0 1] /N 1 >>] >> >>",
                      {m.font, type3, embedded, shown, deep, masked, tile, state, shading, layer});
  p0.replaceKey("/Resources", list);
  p0.replaceKey("/Contents", m.stream(marked("KEEP-0") + marked("KEEPmore", 1) + "/Keep Do"));
  m.set(p0, "/PieceInfo", "<< /App << /Private << /Whole " + text("pieceinfo of the other page") + " >> >> >>");
  Object p1 = m.page("", "/Resources $0 /Metadata $1 /Thumb $2 /PieceInfo << /App << /Private " + text("pieceinfo") + " >> >> /AA << /O << /S /JavaScript /JS " + text("pagescript") + " >> >>",
                     {list, m.stream("<x>" + S("pagexmp") + "</x>"), m.image(S("thumbnail"))});
  p1.replaceKey("/Contents", m.val("[$0 $1]", {m.stream(marked(S("contents")) + "/Fm Do /Im Do /Gs gs /Cs cs 1 sc /Sh sh"), m.stream("/Pattern cs /Pt scn 0 0 9 9 re f /OC /Oc BDC EMC /X /Pr BDC EMC BT /T3 1 Tf (" + S("secondpart") + ") Tj ET")}));

  // Annotations and fields.
  Object note = m.annotate(p1, "/Subtype /Text /P $0 /Contents " + text("note") + " /T " + text("author") + " /RC " + text("richtext") + " /NM " + text("annotname"), {p1});
  note.replaceKey("/Popup", m.annotate(p1, "/Subtype /Popup /Parent $0 /Contents " + text("popup"), {note}));
  m.annotate(p1, "/Subtype /Stamp /AP << /N $0 >>", {m.form(say(S("appearance")))});
  m.annotate(p1, "/Subtype /FileAttachment /FS << /Type /Filespec /F " + text("pinnedname") + " /EF << /F $0 >> >>", {m.stream(S("pinnedfile"))});
  m.link(p1, "/A << /S /URI /URI " + text("address") + " >>");
  m.annotate(p0, "/Subtype /Text /Contents (KEEPreply) /IRT $0", {note});
  m.link(p0, "/Dest [$0 /Fit]", {p1});
  m.link(p0, "/Dest " + text("destination"));
  m.link(p0, "/A << /S /GoTo /D " + text("destination in an action") + " >>");
  m.link(p0, "/Dest " + key("olddestination"));
  m.set(m.root, "/Dests", "<< " + key("olddestination") + " [$0 /Fit] " + key("unusedolddestination") + " << /D [$0 /Fit] >> /KEEPold [$1 /Fit] >>", {p1, p0});
  Object own = m.field(p0, "KEEPfield", "KEEPvalue"), f = m.field(p1, S("fieldname"), S("fieldvalue"), "/DV " + text("default") + " /TU " + text("tooltip") + " /AA << /C << /S /JavaScript /JS " + text("calculation") + " >> >>");
  Object parent = m.add("<< /T " + text("parentname") + " /TU " + text("parenttip") + " /FT /Ch /Opt [" + text("option") + "] >>");
  m.set(parent, "/Kids", "[$0]", {m.annotate(p1, "/Subtype /Widget /Parent $0 /MK << /CA " + text("caption") + " /I $1 >>", {parent, m.form(say(S("icon")))})});
  Object both = m.add("<< /T (KEEPboth) /FT /Tx >>"), here = m.field(p0, "KEEPhere", "KEEPit", "/Parent $0", {both}), there = m.field(p1, S("kidname"), S("kidvalue"), "/Parent $0", {both});
  m.set(both, "/Kids", "[$0 $1]", {here, there});
  Object hidden = m.add("<< /T " + text("fieldwithoutpage") + " /FT /Tx /V " + text("valuewithoutpage") + " /P $0 >>", {p1});
  m.acroForm({own, f, parent, both, hidden}, "/CO [$0 $1] /XFA [(datasets) $2]", {own, f, m.stream("<xfa>" + S("xfa") + "</xfa>")});

  // What leads to it.
  Object chapter = m.entry("KEEPchapter", "/Dest [$0 /Fit]", {p0}), gone = m.entry(S("outline"), "/Dest [$0 /Fit]", {p1});
  m.kids(gone, {m.entry(S("outlinekid"), "/A << /S /GoTo /D " + text("destination of the outline") + " >>")}, true);
  m.kids(chapter, {m.entry(S("outline below a chapter"), "/Dest " + text("destination"))}, false);
  secrets.pop_back();
  m.outline({chapter, gone});
  Object bead = m.add("<< /P $0 /R [0 0 9 9] >>", {p1}), thread = m.add("<< /F $0 /I << /Title " + text("thread") + " >> >>", {bead});
  bead.replaceKey("/N", bead), bead.replaceKey("/V", bead), bead.replaceKey("/T", thread);
  m.set(p1, "/B", "[$0]", {bead});
  m.set(m.root, "/Threads", "[$0]", {thread});
  m.set(m.root, "/PageLabels", "<< /Nums [0 << /P (KEEPlabel) >> 1 << /P " + text("label") + " >>] >>");
  m.set(m.root, "/PieceInfo", "<< /App << /Private " + text("pieceinfo of the document") + " >> >>");

  // Parts of the document: a tree of parts for printing, templates, attached files.
  Object parts = m.add("<< /Type /DPartRoot >>"), top = m.add("<< /Type /DPart /Parent $0 >>", {parts});
  Object part0 = m.add("<< /Type /DPart /Parent $0 /Start $1 /DPM << /Who (KEEPpart) >> >>", {top, p0}), part1 = m.add("<< /Type /DPart /Parent $0 /Start $1 /DPM << /Who " + text("documentpart") + " >> >>", {top, p1});
  m.set(top, "/DParts", "[[$0 $1]]", {part0, part1});
  parts.replaceKey("/DPartRootNode", top);
  m.root.replaceKey("/DPartRoot", parts);
  p0.replaceKey("/DPart", part0), p1.replaceKey("/DPart", part1);
  Object hiddenPage = m.add("<< /Type /Template /MediaBox [0 0 9 9] /Contents $0 >>", {m.stream(say(S("template")))});
  Object file = m.add("<< /Type /Filespec /F " + text("attachedname") + " /EF << /F $0 >> >>", {m.stream(S("attachedfile"))});
  std::string names = "/Dests << /Names [(KEEPname) [$0 /Fit] (SECRETdestination in an action.) [$1 /Fit] (SECRETdestination of the outline.) [$1 /Fit] (SECRETdestination.) << /D [$1 /Fit] >> " + text("unuseddestination") + " [$1 /Fit]] >>";
  m.root.replaceKey("/Names", m.add("<< " + names + " /Templates << /Names [" + text("templatename") + " $2] >> /EmbeddedFiles << /Names [(a) $3] >> >>", {p0, p1, hiddenPage, file}));

  // Tags. One paragraph runs over both pages, in a section that describes both.
  Object tree = m.add("<< /Type /StructTreeRoot >>"), doc = m.add("<< /S /Document /P $0 /K [] >>", {tree});
  Object section = m.add("<< /S /Sect /P $0 /Alt " + text("alt of a section") + " /ActualText " + text("actualtext of a section") + " >>", {doc});
  Object keeps = m.add("<< /S /P /P $0 /Pg $1 /K 0 /ActualText (KEEPactual) >>", {doc, p0});
  Object spans = m.add("<< /S /P /P $0 /Pg $1 /K [1 << /Type /MCR /Pg $2 /MCID 0 >>] /ActualText " + text("actualtext of both") + " /Alt " + text("alt of both") + " /E " + text("expansion of both") + " >>", {section, p0, p1});
  Object ends = m.add("<< /S /Figure /P $0 /Pg $1 /K 1 /T " + text("elementtitle") + " /ActualText " + text("actualtext") + " /Alt " + text("alt") + " /ID " + text("id") + " /A << /O /Layout /Note " + text("attribute") + " >> >>", {section, p1});
  m.set(section, "/K", "[$0 $1]", {spans, ends});
  m.set(doc, "/K", "[$0 $1]", {keeps, section});
  tree.replaceKey("/K", doc);
  m.set(tree, "/ParentTree", "<< /Nums [0 [$0 $1] 1 [$1 $2]] >>", {keeps, spans, ends});
  m.set(tree, "/IDTree", "<< /Names [(SECRETid.) $0] >>", {ends});
  p0.replaceKey("/StructParents", Object::newInteger(0)), p1.replaceKey("/StructParents", Object::newInteger(1));
  m.root.replaceKey("/StructTreeRoot", tree);
  m.root.replaceKey("/OCProperties", m.val("<< /OCGs [$0] /D << /Order [$0] >> >>", {layer}));
  return m.bytes();
}

static void leaks() {
  Strings secrets;
  const std::string s = secretive(secrets), whole = soup(s);
  for (auto &t : secrets) check(whole.find(t) != std::string::npos, "the source holds " + t);
  auto clean = [&](const std::string &what, const Strings &sources, const std::vector<Item> &items, uint32_t options, const Strings &mayStay = {}) {
    Out o = make(what, sources, items, options);
    if (!o) return;
    const std::string result = soup(o.bytes);
    for (const char *kept : {"KEEP-0", "KEEPform", "KEEPreply", "KEEPvalue", "KEEPit", "KEEPchapter", "KEEPactual", "KEEPname", "KEEPold", "KEEPlabel"})
      check(result.find(kept) != std::string::npos, what + ": has " + kept);
    for (auto &t : secrets)
      if (std::find(mayStay.begin(), mayStay.end(), t) == mayStay.end()) check(result.find(t) == std::string::npos, what + ": still has " + t);
  };
  clean("extraction", {s}, {at(0, 0)}, QC_PAGES_EXTRACT);
  clean("extraction, twice the same page", {s}, {at(0, 0), at(0, 0)}, QC_PAGES_EXTRACT);
  clean("one page inserted in another file", {plain("p", 1), s}, {at(0, 0), at(1, 0)}, 0);
  clean("extraction into another file", {plain("p", 1), s}, {at(1, 0)}, QC_PAGES_EXTRACT);
  // Attached files and templates belong to the document, not to a page.
  clean("deletion", {s}, {at(0, 0)}, 0, {"SECRETattachedfile.", "SECRETattachedname.", "SECRETtemplate.", "SECRETtemplatename."});
  const std::string again = [&] {  // the same with packed objects
    QPDF pdf;
    pdf.processMemoryFile("s", s.data(), s.size());
    return write(pdf, [](QPDFWriter &w) { w.setObjectStreamMode(qpdf_o_generate), w.setLinearization(true); });
  }();
  clean("extraction from a packed file", {again}, {at(0, 0)}, QC_PAGES_EXTRACT);

  // An older state of the file, before the page was changed.
  Maker m("new", 2);
  std::string old = plain("SECRETold", 2);
  QPDF base;
  base.processMemoryFile("old", old.data(), old.size());
  const int id = base.getAllPages()[0].getKey("/Contents").getObjectID();
  const std::string body = say("new-0");
  const size_t where = old.size(), xref = where + std::string(to_string(id) + " 0 obj\n<< /Length " + to_string(body.size()) + " >>\nstream\n" + body + "endstream\nendobj\n").size();
  char line[64];
  snprintf(line, sizeof line, "%010zu 00000 n \n", where);
  old += to_string(id) + " 0 obj\n<< /Length " + to_string(body.size()) + " >>\nstream\n" + body + "endstream\nendobj\nxref\n" + to_string(id) + " 1\n" + line + "trailer\n<< /Root " + base.getRoot().unparse() + " /Size " +
         to_string(base.getObjectCount() + 1) + " /Prev " + old.substr(old.rfind("startxref") + 10, old.rfind("%%EOF") - old.rfind("startxref") - 11) + " >>\nstartxref\n" + to_string(xref) + "\n%%EOF\n";
  if (Out o = make("a file with an older state", {old}, {at(0, 0)}, QC_PAGES_EXTRACT)) {
    same(texts(o), {"new-0"}, "a file with an older state");
    check(soup(o.bytes).find("SECRETold") == std::string::npos, "older states of a file don't come along");
  }
}

// ---- Protection ------------------------------------------------------------

struct Allow {
  bool copy = true, assemble = true, annotate = true, fill = true, change = true;
  qpdf_r3_print_e print = qpdf_r3p_full;
};
static std::string locked(const std::string &bytes, const char *user, const char *owner, const Allow &a, int revision = 6) {
  QPDF pdf;
  pdf.processMemoryFile("x", bytes.data(), bytes.size());
  return write(pdf, [&](QPDFWriter &w) {
    if (revision == 6) w.setR6EncryptionParameters(user, owner, true, a.copy, a.assemble, a.annotate, a.fill, a.change, a.print, true);
    if (revision == 4) w.setR4EncryptionParametersInsecure(user, owner, true, a.copy, a.assemble, a.annotate, a.fill, a.change, a.print, true, true);
    if (revision == 3) w.setR3EncryptionParametersInsecure(user, owner, true, a.copy, a.assemble, a.annotate, a.fill, a.change, a.print);
  });
}
static Allow without(bool Allow::*what) {
  Allow a;
  a.*what = false;
  return a;
}

static void protection() {
  const std::string a = rich("a", 3), other = rich("b", 2);
  auto examine = [](const std::string &bytes) {
    qc_pages_info info;
    check(qc_pages_examine(spill("examined.pdf", bytes).c_str(), &info) == QC_OK, "examined");
    return info;
  };
  for (int revision : {3, 4, 6}) {
    const std::string n = "revision " + to_string(revision) + ", ";
    make(n + "password needed", {locked(a, "u", "o", {}, revision)}, all(0, 3), 0, QC_PAGES_PASSWORD);
    same(make(n + "password needed by the second", {a, locked(a, "u", "o", {}, revision)}, all(0, 3), 0, QC_PAGES_PASSWORD).r.source, 1, n + "names the source");
    Allow low, none;
    low.print = qpdf_r3p_low, none.print = qpdf_r3p_none;
    Allow fixed = without(&Allow::assemble);
    fixed.change = false;
    struct {
      const char *what;
      Allow allow;
      bool change, crop, copy, free;
    } const cases[] = {{"everything allowed", {}, true, true, true, true},
                       {"no copying", without(&Allow::copy), true, true, false, false},
                       {"no changes, but pages", without(&Allow::change), true, false, true, false},
                       {"no changes at all", fixed, false, false, false, false},
                       {"no comments", without(&Allow::annotate), true, true, true, false},
                       {"no filling in", without(&Allow::fill), true, true, true, false},
                       {"no sharp printing", low, true, true, true, false},
                       {"no printing", none, true, true, true, false}};
    for (auto &c : cases) {
      const std::string s = locked(a, "", "o", c.allow, revision), what = n + c.what;
      // Before revision 6, comments and filling in share bits: what can't be forbidden alone isn't tested.
      auto info = examine(s);
      check(info.can_change == c.change && info.can_crop == c.crop && info.can_copy == c.copy && info.page_count == 3, what + ": examined");
      Out o = make(what + ": reorder", {s}, {at(0, 2), at(0, 0, 90)}, 0, c.change ? QC_PAGES_OK : QC_PAGES_PERMISSION);
      make(what + ": crop", {s}, {crop(0, 0, 0, 0, 0.5, 0.5)}, 0, c.crop ? QC_PAGES_OK : QC_PAGES_PERMISSION);
      make(what + ": show all", {s}, {uncrop(0, 0)}, 0, c.crop ? QC_PAGES_OK : QC_PAGES_PERMISSION);
      make(what + ": extract", {s}, {at(0, 1)}, QC_PAGES_EXTRACT, c.copy ? QC_PAGES_OK : QC_PAGES_PERMISSION);
      Out merged = make(what + ": merge", {other, s}, {at(0, 0), at(1, 0)}, 0, c.free ? QC_PAGES_OK : QC_PAGES_PERMISSION);
      if (!merged) same(merged.r.source, 1, what + ": names the source");
      else check(!merged.pdf->isEncrypted(), what + ": the first file wasn't protected");
      make(what + ": not used", {other, s}, {at(0, 0)});
      if (!o) continue;
      int r0, p0, r1, p1;
      QPDF before;
      before.processMemoryFile("s", s.data(), s.size());
      before.isEncrypted(r0, p0);
      check(o.pdf->isEncrypted(r1, p1) && r0 == r1 && p0 == p1, what + ": the restrictions stay");
      QPDF owner;
      owner.processMemoryFile("o", o.bytes.data(), o.bytes.size(), "o");
      check(owner.ownerPasswordMatched(), what + ": the owner password stays");
      if (Out into = make(what + ": insert", {s, other}, {at(0, 0), at(1, 1)})) check(into.pdf->isEncrypted() && texts(into)[1] == "b-1", what + ": what is inserted is protected, too");
    }
    // Everyone is the owner.
    const std::string open = locked(a, "", "", fixed, revision);
    check(examine(open).can_crop == 1, n + "an empty owner password allows all");
    make(n + "empty owner password", {open}, {crop(0, 1, 0, 0, 0.5, 0.5), at(0, 0)}, QC_PAGES_EXTRACT);
    make(n + "empty owner password, merged", {other, open}, {at(0, 1), at(1, 0)});
  }
  qc_pages_info info;
  check(qc_pages_examine(spill("examined.pdf", locked(a, "u", "o", {})).c_str(), &info) == QC_ERR_PASSWORD, "examining a file with a password");
}

// ---- Signatures ------------------------------------------------------------

static void signatures() {
  auto with = [](bool perms, bool usage = false) {
    Maker m("s", 2);
    Object sig = m.add("<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 10 20 30] /Contents <" + std::string(64, 'a') + "> /Name (SECRETsigner) >>");
    Object f = m.annotate(m.pages[0], "/Subtype /Widget /FT /Sig /T (sig) /F 132 /V $0 /P $1", {sig, m.pages[0]});
    m.acroForm({f}, "/SigFlags 3");
    if (perms) m.set(m.root, "/Perms", "<< /DocMDP $0 >>", {sig});
    if (usage) m.set(m.root, "/Perms", "<< /UR3 << /Type /Sig /ByteRange [0 1 2 3] /Contents <00> >> >>");
    return m.bytes();
  };
  const std::string s = with(false), certified = with(true), other = plain("p", 2);
  for (auto &[what, file] : std::map<std::string, std::string>{{"signed", s}, {"certified", certified}, {"with usage rights", with(false, true)}}) {
    make(what + ", no consent", {file}, {at(0, 1), at(0, 0)}, 0, QC_PAGES_NEEDS_CONSENT);
    if (Out o = make(what + ", consent", {file}, {at(0, 1), at(0, 0)}, QC_PAGES_BREAK_SIGNATURE)) {
      same(o.r.warnings, uint32_t(QC_PAGES_WARN_SIGNED), what + ": warnings");
      check(!o.root.hasKey("/Perms") || !o.root.getKey("/Perms").hasKey("/UR3"), what + ": usage rights go");
    }
    same(make(what + ", second", {other, file}, {at(0, 1), at(1, 1)}, 0, QC_PAGES_NEEDS_CONSENT).r.source, 1, what + ": names the source");
    if (Out o = make(what + ", second, consent", {other, file}, {at(0, 1), at(1, 0)}, QC_PAGES_BREAK_SIGNATURE)) same(o.r.warnings, uint32_t(QC_PAGES_WARN_SIGNED), what + ", second: warnings");
    if (Out o = make(what + ", second, not used", {other, file}, {at(0, 1)})) same(o.r.warnings, 0u, what + ", not used: warnings");
    if (Out o = make(what + ", signature left out", {file}, {at(0, 1)}, QC_PAGES_BREAK_SIGNATURE | QC_PAGES_EXTRACT)) check(soup(o.bytes).find("SECRETsigner") == std::string::npos, what + ": a signature that is left out is gone");
  }
  qc_pages_info info;
  check(qc_pages_examine(spill("examined.pdf", s).c_str(), &info) == QC_OK && info.is_signed, "examining a signed file");
  check(qc_pages_examine(spill("examined.pdf", other).c_str(), &info) == QC_OK && !info.is_signed && !info.needed_repair, "examining an unsigned file");
}

// ---- Failures --------------------------------------------------------------

static void failing() {
  const std::string a = rich("a", 3), b = rich("b", 2);
  const fs::path fa = spill("a.pdf", a), fb = spill("b.pdf", b), folder = gDir / "failing";
  fs::create_directory(folder);
  const auto items = all(0, 3) + all(1, 2);
  qc_pages_result r;
  auto call = [&](const fs::path &out, const Strings &in, const std::vector<Item> &list, qc_pages_progress progress = nullptr, void *context = nullptr) {
    std::vector<const char *> paths;
    for (auto &s : in) paths.push_back(s.c_str());
    return qc_pages_write(paths.data(), int(paths.size()), list.data(), int(list.size()), out.c_str(), 0, progress, context, &r);
  };
  auto expect = [&](const std::string &what, qc_pages_status want, qc_pages_status got) {
    check(got == want && r.status == want, what + ": status " + to_string(got) + ", wanted " + to_string(want) + ": " + r.message);
    check(r.message[0] != 0, what + ": has a message");
    check(slurp(fa) == a && slurp(fb) == b, what + ": sources untouched");
  };
  const Strings both{fa, fb};
  spill("taken.pdf", "precious");
  expect("output exists", QC_PAGES_OUTPUT_EXISTS, call(gDir / "taken.pdf", both, items));
  check(slurp(gDir / "taken.pdf") == "precious", "an existing file is kept");
  expect("output is the source", QC_PAGES_OUTPUT_EXISTS, call(fa, both, items));
  expect("output is a folder", QC_PAGES_OUTPUT_EXISTS, call(folder, both, items));
  fs::create_symlink(gDir / "nowhere", gDir / "dangling.pdf");
  expect("output is a dead link", QC_PAGES_OUTPUT_EXISTS, call(gDir / "dangling.pdf", both, items));
  check(!fs::exists(gDir / "nowhere"), "a link isn't followed");
  const size_t files = filesIn(gDir);
  expect("missing folder", QC_PAGES_CANT_WRITE, call(gDir / "no/such/place.pdf", both, items));
  expect("name too long", QC_PAGES_CANT_WRITE, call(folder / std::string(300, 'x'), both, items));
  if (geteuid() != 0) {
    fs::permissions(folder, fs::perms::owner_read | fs::perms::owner_exec);
    expect("read-only folder", QC_PAGES_CANT_WRITE, call(folder / "x.pdf", both, items));
    fs::permissions(folder, fs::perms::owner_all);
  }
  // A limit for the size of files stands in for a disk that fills up half way.
  signal(SIGXFSZ, SIG_IGN);
  rlimit old, small;
  getrlimit(RLIMIT_FSIZE, &old);
  for (rlim_t limit : {0, 1, 3000}) {
    small = old, small.rlim_cur = limit;
    setrlimit(RLIMIT_FSIZE, &small);
    const auto got = call(folder / "x.pdf", both, items);
    setrlimit(RLIMIT_FSIZE, &old);
    expect("disk full after " + to_string(limit) + " bytes", QC_PAGES_CANT_WRITE, got);
  }
  if (fs::exists("/dev/full")) expect("output is a device", QC_PAGES_OUTPUT_EXISTS, call("/dev/full", both, items));

  struct Stop {
    int after, calls = 0, last = -1;
    bool ordered = true;
  };
  auto stop = [](void *context, int done, int count) {
    auto &s = *static_cast<Stop *>(context);
    s.ordered &= done >= s.last && done <= count && count == 5;
    s.last = done;
    return int(s.calls++ == s.after);
  };
  Stop never{-1};
  check(call(folder / "x.pdf", both, items, stop, &never) == QC_PAGES_OK && never.ordered && never.last == 5, "progress counts up to the last page");
  fs::remove(folder / "x.pdf");
  for (int i = 0; i < never.calls; i++) {
    Stop now{i};
    expect("cancelled at step " + to_string(i), QC_PAGES_CANCELLED, call(folder / "x.pdf", both, items, stop, &now));
    check(now.calls == i + 1, "no calls after cancelling");
  }
  check(filesIn(folder) == 0 && filesIn(gDir) == files, "failures leave nothing behind");

  // Arguments.
  const fs::path out = folder / "x.pdf";
  expect("no items", QC_PAGES_NO_PAGES, call(out, both, {}));
  Item bad[] = {at(2, 0), at(-2, 0), at(0, -1), at(0, 3), at(1, 2), at(0, INT32_MAX), at(0, 0, 45), at(0, 0, 1), at(0, 0, INT32_MIN), at(0, 0, 36000), blank(0, 100), blank(-5, 100), blank(100, 14401), blank(NAN, 100), blank(100, INFINITY),
                crop(0, 0, -0.1, 0, 1, 1), crop(0, 0, 0, 0, 1.1, 1), crop(0, 0, 0.5, 0, 0.5, 1), crop(0, 0, 0.6, 0, 0.5, 1), crop(0, 0, 0, NAN, 1, 1), crop(0, 0, 0, 0, NAN, 1), crop(0, 0, 0, 0, INFINITY, 1), crop(-1, 0, 0, 0, 1, 1)};
  for (size_t i = 0; i < std::size(bad); i++) expect("wrong item " + to_string(i), QC_PAGES_ARGUMENT, call(out, both, {at(0, 0), bad[i]}));
  Item strange = at(0, 0);
  strange.crop = qc_crop(7);
  expect("unknown crop", QC_PAGES_ARGUMENT, call(out, both, {strange}));
  const char *paths[] = {fa.c_str(), nullptr};
  const Item one = at(0, 0);
  auto direct = [&](const char *const *s, int n, const Item *i, int k, const char *o) { return qc_pages_write(s, n, i, k, o, 0, nullptr, nullptr, &r); };
  expect("no sources", QC_PAGES_ARGUMENT, direct(nullptr, 1, &one, 1, out.c_str()));
  expect("zero sources", QC_PAGES_ARGUMENT, direct(paths, 0, &one, 1, out.c_str()));
  expect("no list of items", QC_PAGES_ARGUMENT, direct(paths, 1, nullptr, 1, out.c_str()));
  expect("no output", QC_PAGES_ARGUMENT, direct(paths, 1, &one, 1, nullptr));
  expect("empty output", QC_PAGES_ARGUMENT, direct(paths, 1, &one, 1, ""));
  expect("an empty place among the sources", QC_PAGES_CANT_READ, direct(paths, 2, &one, 1, out.c_str()));
  check(qc_pages_write(paths, 1, &one, 1, out.c_str(), 0, nullptr, nullptr, nullptr) == QC_PAGES_ARGUMENT, "no result");
  auto negative = direct(paths, 1, &one, -1, out.c_str());
  check(negative == QC_PAGES_ARGUMENT || negative == QC_PAGES_NO_PAGES, "a negative number of items");

  // Sources.
  auto source = [&](const std::string &what, const fs::path &file, qc_pages_status want) {
    expect(what, want, call(out, {file}, {one}));
    same(r.source, 0, what + ": names the source");
    expect(what + ", second", want, call(out, {fa, file}, {one}));
    same(r.source, 1, what + ", second: names the source");
    qc_pages_info info;
    check(qc_pages_examine(file.c_str(), &info) != QC_OK, what + ": examined");
  };
  source("a missing source", gDir / "missing.pdf", QC_PAGES_CANT_READ);
  source("a folder as a source", folder, QC_PAGES_CANT_READ);
  source("an empty source", spill("empty.pdf", ""), QC_PAGES_DAMAGED);
  source("a text as a source", spill("text.pdf", "Hello, this is no PDF.\n"), QC_PAGES_DAMAGED);
  source("a header as a source", spill("header.pdf", "%PDF-1.7\n"), QC_PAGES_DAMAGED);
  source("half a source", spill("half.pdf", a.substr(0, 300)), QC_PAGES_DAMAGED);
  source("a source without pages", spill("none.pdf", Maker().bytes()), QC_PAGES_DAMAGED);
  source("a locked source", spill("locked.pdf", locked(a, "u", "o", {})), QC_PAGES_PASSWORD);
  mkfifo((gDir / "pipe").c_str(), 0600);
  source("a pipe as a source", gDir / "pipe", QC_PAGES_CANT_READ);
  if (geteuid() != 0) {
    const auto shut = spill("shut.pdf", a);
    fs::permissions(shut, fs::perms::none);
    source("a source without permission", shut, QC_PAGES_CANT_READ);
  }
  check(filesIn(folder) == 0, "wrong arguments leave nothing behind");
  check(call(out, both, items) == QC_PAGES_OK, "the same call then succeeds");
  struct stat st;
  check(stat(out.c_str(), &st) == 0 && (st.st_mode & 077) == 0, "only the user can read the new file");
}

// ---- Hostile files ---------------------------------------------------------

// Puts a file together by hand: object 1 is the catalogue.
static std::string raw(const Strings &objects) {
  std::string s = "%PDF-1.7\n", table;
  char line[32];
  for (size_t i = 0; i < objects.size(); i++) {
    snprintf(line, sizeof line, "%010zu 00000 n \n", s.size());
    table += line;
    s += to_string(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
  }
  const size_t at = s.size();
  return s + "xref\n0 " + to_string(objects.size() + 1) + "\n0000000000 65535 f \n" + table + "trailer\n<< /Root 1 0 R /Size " + to_string(objects.size() + 1) + " >>\nstartxref\n" + to_string(at) + "\n%%EOF\n";
}
static std::string spoken(const std::string &text) { return "<< /Length " + to_string(say(text).size()) + " >>\nstream\n" + say(text) + "endstream"; }

// Any outcome but a crash, a hang or a wrong result. Returns whether it worked.
static bool survives(const std::string &what, const std::string &bytes, const std::vector<Item> &items, const Strings &want, bool brief = false) {
  bool worked = false;
  for (uint32_t options : {0u, uint32_t(QC_PAGES_EXTRACT)}) {
    if (brief && options) break;
    Out o = make(what, {bytes}, items, options, qc_pages_status(-1), Lenient);
    check(o || (o.r.status != QC_PAGES_INTERNAL && o.r.status != QC_PAGES_ARGUMENT), what + ": status " + to_string(o.r.status) + ": " + o.r.message);
    if (o) same(texts(o), want, what), worked = true;
    std::vector<Item> second = items;
    for (auto &i : second) i.source = 1;
    if (Out m = make(what + ", merged", {plain("p", 1), bytes}, std::vector<Item>{at(0, 0)} + second, options, qc_pages_status(-1), Lenient)) same(texts(m), [&] { Strings w = want; return w.insert(w.begin(), "p-0"), w; }(), what + ", merged");
  }
  qc_pages_info info;
  qc_pages_examine(spill("examined.pdf", bytes).c_str(), &info);
  return worked;
}

static void hostilePageTrees() {
  const std::string font = "/Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >>", box = " /MediaBox [0 0 200 200] " + font;
  const std::string cat = "<< /Type /Catalog /Pages 2 0 R >>", p3 = "<< /Type /Page /Parent 2 0 R /Contents 4 0 R" + box + " >>", c4 = spoken("one"), p5 = "<< /Type /Page /Parent 2 0 R /Contents 6 0 R" + box + " >>", c6 = spoken("two");
  const Strings good{cat, "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>", p3, c4, p5, c6};
  check(survives("a file by hand", raw(good), {at(0, 1), at(0, 0)}, {"two", "one"}), "a file by hand works");
  auto with = [&](size_t i, const std::string &object, Strings more = {}) {
    Strings all = good;
    all[i - 1] = object;
    all.insert(all.end(), more.begin(), more.end());
    return raw(all);
  };
  const std::vector<Item> swapped{at(0, 1), at(0, 0)};
  const Strings want{"two", "one"};
  survives("a page tree in a loop", with(2, "<< /Type /Pages /Kids [3 0 R 2 0 R 5 0 R] /Count 2 >>"), swapped, want);
  survives("a page tree in a wide loop", with(2, "<< /Type /Pages /Kids [3 0 R 7 0 R 5 0 R] /Count 2 >>", {"<< /Type /Pages /Parent 2 0 R /Kids [2 0 R 7 0 R] /Count 1 >>"}), swapped, want);
  survives("a wrong count", with(2, "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 7 >>"), swapped, want);
  survives("a negative count", with(2, "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count -2 >>"), swapped, want);
  survives("no count", with(2, "<< /Type /Pages /Kids [3 0 R 5 0 R] >>"), swapped, want);
  survives("a huge count", with(2, "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2147483647 >>"), swapped, want);
  survives("pages without types", raw({cat, "<< /Kids [3 0 R 5 0 R] /Count 2 >>", "<< /Parent 2 0 R /Contents 4 0 R" + box + " >>", c4, "<< /Parent 2 0 R /Contents 6 0 R" + box + " >>", c6}), swapped, want);
  survives("pages with wrong types", raw({cat, "<< /Type /Page /Kids [3 0 R 5 0 R] /Count 2 >>", "<< /Type /Pages /Parent 2 0 R /Contents 4 0 R" + box + " >>", c4, "<< /Type /Font /Parent 2 0 R /Contents 6 0 R" + box + " >>", c6}), swapped, want);
  survives("a direct page", with(2, "<< /Type /Pages /Kids [3 0 R << /Type /Page /Contents 6 0 R" + box + " >>] /Count 2 >>"), swapped, want);
  survives("one page twice", with(2, "<< /Type /Pages /Kids [3 0 R 3 0 R] /Count 2 >>"), swapped, {"one", "one"});
  survives("pages that aren't there", with(2, "<< /Type /Pages /Kids [3 0 R 99 0 R null 5 0 R 4 0 R (x) 7] /Count 2 >>"), swapped, want);
  survives("no parents", raw({cat, good[1], "<< /Type /Page /Contents 4 0 R" + box + " >>", c4, "<< /Type /Page /Parent 5 0 R /Contents 6 0 R" + box + " >>", c6}), swapped, want);
  survives("the tree is a page", with(1, "<< /Type /Catalog /Pages 3 0 R >>"), {at(0, 0)}, {"one"});
  survives("no catalogue", with(1, "42"), {at(0, 0)}, {"one"});
  for (const char *key : {"/Contents", "/Resources", "/MediaBox", "/CropBox", "/Annots", "/Rotate", "/Parent", "/B", "/AA", "/StructParents", "/Group", "/UserUnit"})
    for (const char *value : {"null", "true", "-1", "1e99", "(text)", "/Name", "[]", "[null null]", "<< >>", "4 0 R", "3 0 R", "[3 0 R [5 0 R]]", "99 0 R", "<< /S 3 0 R /Kids 3 0 R /Font 4 >>"}) {
      std::string page = p5;
      if (size_t at = page.find(key); at != std::string::npos) page.replace(at, strlen(key), "/Was");
      page.insert(page.size() - 2, std::string(key) + " " + value + " ");
      const bool says = strcmp(key, "/Contents") != 0;
      if (says) survives(std::string("a page with ") + key + " " + value, with(5, page), swapped, want);
      else make(std::string("a page with ") + key + " " + value, {with(5, page)}, swapped, 0, qc_pages_status(-1), Lenient);
    }
  for (int depth : {50, 400, 5000, 50000}) {
    Strings tree = good;
    tree[1] = "<< /Type /Pages /Kids [7 0 R 5 0 R] /Count 2 >>";
    for (int i = 0; i < depth; i++) tree.push_back("<< /Type /Pages /Parent " + to_string(i ? 6 + i : 2) + " 0 R /Kids [" + to_string(i + 1 < depth ? 8 + i : 3) + " 0 R] /Count 1 >>");
    tree[2].replace(tree[2].find("2 0 R"), 1, to_string(6 + depth));
    survives("a page tree " + to_string(depth) + " levels deep", raw(tree), swapped, want);
    tree[1] = "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>";
    survives("parents " + to_string(depth) + " levels up", raw(tree), swapped, want);
  }
}

static void hostileStructures() {
  const std::vector<Item> swapped{at(0, 1), at(0, 0), at(0, 1)};
  const Strings want{"h-1", "h-0", "h-1"};
  // Puts something into an otherwise fine document with three pages; the last one is left out.
  bool brief = false;
  auto with = [&](const std::string &what, const std::function<void(Maker &)> &change) {
    Maker m;
    for (int i = 0; i < 3; i++) m.page(marked("h-" + to_string(i)));
    change(m);
    survives(what, m.bytes(), swapped, want, brief);
  };
  auto chain = [](Maker &m, int n, const char *key, const std::string &dict) {  // n objects, each under a key of the one before
    Objects all;
    for (int i = 0; i < n; i++) all.push_back(m.add(dict, {m.pages[size_t(i) % 3], Object::newInteger(i)}));
    for (int i = 0; i + 1 < n; i++) all[size_t(i)].replaceKey(key, strcmp(key, "/Kids") ? all[size_t(i) + 1] : Object::newArray(Objects{all[size_t(i) + 1]}));
    return all;
  };
  const std::string entry = "<< /Title (t) /Dest [$0 /Fit] >>", action = "<< /S /GoTo /D [$0 /Fit] >>";
  for (int n : {3, 90, 3000, 30000}) {
    const std::string size = " of " + to_string(n);
    const bool deep = n > 3;
    brief = n > 3000;
    with("an outline chain" + size, [&](Maker &m) {
      auto all = chain(m, n, "/Next", entry);
      m.root.replaceKey("/Outlines", m.add("<< /First $0 /Last $1 >>", {all[0], all.back()}));
      if (!deep) all.back().replaceKey("/Next", all[0]);
    });
    with("outline levels" + size, [&](Maker &m) {
      auto all = chain(m, n, "/First", entry);
      m.root.replaceKey("/Outlines", m.add("<< /First $0 >>", {all[0]}));
      if (!deep) all.back().replaceKey("/First", all[0]);
    });
    with("a chain of actions" + size, [&](Maker &m) {
      auto all = chain(m, n, "/Next", action);
      if (!deep) all.back().replaceKey("/Next", all[0]);
      m.link(m.pages[0], "/A $0", {all[2]});
      m.root.replaceKey("/OpenAction", all[2]);
    });
    with("levels of names" + size, [&](Maker &m) {
      auto all = chain(m, n, "/Kids", "<< /Names [($1) [$0 /Fit]] >>");
      if (!deep) m.set(all.back(), "/Kids", "[$0 $1]", {all[0], all[1]});
      m.root.replaceKey("/Names", m.add("<< /Dests $0 /EmbeddedFiles $0 /JavaScript $0 >>", {all[0]}));
      m.link(m.pages[0], "/Dest (1)");
    });
    with("levels of fields" + size, [&](Maker &m) {
      auto all = chain(m, n, "/Kids", "<< /T (f$1) /FT /Tx >>");
      for (size_t i = 1; i < all.size(); i++) all[i].replaceKey("/Parent", all[i - 1]);
      m.set(all.back(), "/Kids", "[$0]", {m.annotate(m.pages[0], "/Subtype /Widget /Parent $0", {all.back()})});
      if (!deep) m.set(all[1], "/Kids", "[$0 $1]", {all[0], all[2]}), all[0].replaceKey("/Parent", all[2]);
      m.acroForm({all[0]});
    });
    with("levels of tags" + size, [&](Maker &m) {
      auto tags = m.tag();
      Objects all;
      for (int i = 0; i < n; i++) all.push_back(m.add("<< /S /Div >>"));
      for (int i = 0; i + 1 < n; i++) all[size_t(i)].replaceKey("/K", all[size_t(i) + 1]), all[size_t(i) + 1].replaceKey("/P", all[size_t(i)]);
      all[0].replaceKey("/P", m.tree()), all.back().replaceKey("/K", tags[0]), tags[0].replaceKey("/P", all.back());
      if (!deep) m.set(all.back(), "/K", "[$0 $1]", {tags[0], all[0]});
      m.tree().replaceKey("/K", all[0]);
    });
    with("nested forms" + size, [&](Maker &m) {
      Object inner = m.form("0 0 1 1 re f");
      const Object first = inner;
      for (int i = 0; i < n; i++) inner = m.form("/X Do", "/Resources << /XObject << /X $0 >> >>", {inner});
      if (!deep) const_cast<Object &>(first).getDict().replaceKey("/Resources", m.val("<< /XObject << /X $0 >> >>", {inner}));
      m.pages[0].getKey("/Resources").replaceKey("/XObject", m.val("<< /X $0 >>", {inner}));
      m.pages[0].replaceKey("/Contents", m.stream(say("h-0") + "/X Do"));
    });
    with("annotations that answer each other" + size, [&](Maker &m) {
      if (n > 3000) return;
      Objects all;
      for (int i = 0; i < n; i++) all.push_back(m.annotate(m.pages[size_t(i % 3)], "/Subtype /Text"));
      for (int i = 0; i < n; i++) all[size_t(i)].replaceKey("/IRT", all[size_t(i + 1) % all.size()]), all[size_t(i)].replaceKey("/Popup", all[size_t(i + 2) % all.size()]);
    });
    with("a long article" + size, [&](Maker &m) {
      auto all = chain(m, n, "/N", "<< /P $0 >>");
      if (!deep) all.back().replaceKey("/N", all[1]);
      m.set(m.root, "/Threads", "[<< /F $0 >>]", {all[0]});
    });
  }
  for (int n : {100, 450, 2000, 100000})
    with("lists in lists, " + to_string(n) + " levels", [&](Maker &m) {
      Object o = Object::newArray();
      if (n <= 2000)
        for (int i = 0; i < n; i++) o = Object::newArray(Objects{o});
      for (auto &p : m.pages) p.replaceKey("/Odd", o);
      m.link(m.pages[0], "/Dest $0", {m.pdf.makeIndirectObject(o)});
    });
  // Direct objects where there should be references, and the other way round.
  with("direct objects", [](Maker &m) {
    m.set(m.root, "/Outlines", "<< /First << /Title (x) /Dest [$0 /Fit] /Next << /Title (y) >> >> >>", {m.pages[1]});
    m.set(m.root, "/AcroForm", "<< /Fields [<< /T (direct) /FT /Tx /V (v) >> << /T (kids) /Kids [<< /T (kid) >>] >>] /CO [<< /T (direct) >>] >>");
    m.set(m.root, "/StructTreeRoot", "<< /K << /S /P /K << /S /Span /Pg $0 /K 0 >> >> /ParentTree << /Nums [0 [<< /S /P >>]] >> >>", {m.pages[0]});
    m.set(m.root, "/Threads", "[<< /F << /P $0 >> >>]", {m.pages[0]});
    m.set(m.root, "/OCProperties", "<< /OCGs [<< /Name (direct) >>] /D << /ON [<< >>] /Order [[]] >> >>");
    for (auto &p : m.pages) p.replaceKey("/StructParents", Object::newInteger(0));
  });
  with("holes in lists", [](Maker &m) {
    m.annotate(m.pages[0], "/Subtype /Text");
    for (auto &p : m.pages) p.replaceKey("/Annots", m.val("[null $0 7 [] (x) 99 0 R << >> $0]", {m.annotate(m.pages[0], "/Subtype /Square")}));
  });
  with("references to references", [](Maker &m) {
    Object view = m.add("/Fit"), dest = m.add("[$0 $1]", {m.pages[1], view}), name = m.add("(n)"), number = m.add("0");
    m.link(m.pages[0], "/Dest $0", {name});
    m.link(m.pages[0], "/Dest $0", {m.add("[$0 $1]", {number, view})});
    m.set(m.root, "/Names", "<< /Dests $0 >>", {m.add("<< /Names $0 >>", {m.add("[$0 $1]", {name, dest})})});
    m.pages[1].replaceKey("/StructParents", number);
    m.pages[1].replaceKey("/Rotate", number);
  });
  // Every value of the document's parts replaced by things of another kind.
  brief = true;
  for (const char *key : {"/Outlines", "/AcroForm", "/Names", "/Dests", "/StructTreeRoot", "/MarkInfo", "/Threads", "/OCProperties", "/PageLabels", "/OpenAction", "/PieceInfo", "/AF", "/Collection", "/Perms", "/Metadata", "/Lang", "/PageMode", "/NeedsRendering", "/DPartRoot", "/Extensions", "/Version", "/ViewerPreferences"})
    for (const char *value : {"true", "-1", "(text)", "/Name", "[null [] (x) 4 << >>]", "<< /First $0 /Fields $0 /Names $0 /Kids $0 /K $0 /OCGs $0 /D $0 /Nums $0 /S $0 >>", "<< /First [$0] /Fields [$0] /Names [$0] /Kids [$0] /K [$0] /OCGs [$0] /D [$0] /Nums [$0] /S /GoTo /CO 5 /DR (x) >>", "$0", "$1", "$2"})
      with(std::string("a catalogue with ") + key + " " + value, [&](Maker &m) { m.set(m.root, key, value, {m.pages[0], m.root, m.stream("x")}); });
}

static void manyOfEverything() {
  Maker m;
  const int n = 1000;
  for (int i = 0; i < n; i++) m.page(marked("m-" + to_string(i)), "/MediaBox [0 0 60 60]");
  m.tag();
  Objects fields, chapters, flat;
  std::vector<Object> names;
  for (int i = 0; i < n; i++) {
    for (int k = 0; k < 2; k++) m.link(m.pages[size_t(i)], "/Dest (n" + to_string(100000 + (i * 7 + k) % (n * 2)) + ")");
    fields.push_back(m.field(m.pages[size_t(i)], "f" + to_string(i), "v"));
    flat.push_back(m.entry("e" + to_string(i), "/Dest [$0 /Fit]", {m.pages[size_t(i)]}));
  }
  for (int i = 0; i < n * 2; i++) names.push_back(Object::newString("n" + to_string(100000 + i))), names.push_back(m.val("[$0 /Fit]", {m.pages[size_t(i % n)]}));
  m.root.replaceKey("/Names", m.val("<< /Dests $0 >>", {m.pdf.makeIndirectObject(Object::newDictionary({{"/Names", Object::newArray(names)}}))}));
  m.acroForm(fields);
  m.outline(flat);
  const std::string s = m.bytes();
  std::vector<Item> backwards, half;
  for (int i = n; i-- > 0;) backwards.push_back(at(0, i));
  for (int i = 0; i < n; i += 2) half.push_back(at(0, i));
  if (Out o = make("1000 pages, backwards", {s}, backwards)) check(linkTo(o, 0, 0) == n - 1 - ((n - 1) * 7 % (n * 2)) % n, "1000 pages, backwards: a link");
  make("1000 pages, every other one", {s}, half, QC_PAGES_EXTRACT);
  make("1000 pages, every other one inserted", {rich("a", 2), s}, all(0, 2) + [&] { auto h = half; for (auto &i : h) i.source = 1; return h; }());
  make("one page 1000 times", {rich("a", 2)}, std::vector<Item>(size_t(n), at(0, 1)));
  Strings files;
  std::vector<Item> items;
  for (int i = 0; i < 40; i++) files.push_back(rich("r", 2)), items.push_back(at(i, 0)), items.push_back(at(i, 1));
  make("40 files", files, items);
}

// ---- The check itself ------------------------------------------------------

// Damages good results in every way a mistake in the engine could, and expects the check to refuse each.
static void checkerNotices() {
  const std::string a = rich("a", 4), b = rich("b", 3);
  struct Case {
    Strings sources;
    std::vector<Item> items;
    uint32_t options;
  } const alone{{a}, {at(0, 2), at(0, 0, 90), at(0, 1)}, QC_PAGES_EXTRACT}, together{{a, b}, all(0, 2) + all(1, 2), 0}, twice{{a}, {at(0, 0), at(0, 0), crop(0, 1, 0, 0, 0.5, 1)}, 0};
  auto verdict = [](const Case &c, const std::string &result) -> std::string {
    std::vector<std::unique_ptr<qc::Book>> books;
    for (size_t i = 0; i < c.sources.size(); i++) books.push_back(std::make_unique<qc::Book>(int(i), spill("checked" + to_string(i) + ".pdf", c.sources[i]).c_str()));
    std::map<int, int> starts;
    for (auto &book : books) {
      std::fill(book->kept.begin(), book->kept.end(), 0);
      for (auto &it : c.items)
        if (it.source == book->number) book->kept[size_t(it.page)] = 1;
      book->trim(c.options & QC_PAGES_EXTRACT);
      if (book->number > 0) starts[book->number] = 2;  // after the two chapters of the first file
    }
    qc_pages_result out{};
    try {
      qc::checkPages({books, c.items, std::make_shared<const std::string>(result), bool(c.options & QC_PAGES_EXTRACT), starts, nullptr, nullptr}, out);
      return "";
    } catch (qc::PagesFailure &f) {
      return f.message;
    }
  };
  using Change = std::function<void(QPDF &, Objects &)>;
  auto changed = [](const std::string &bytes, const Change &change) {
    QPDF pdf;
    pdf.setSuppressWarnings(true);
    pdf.processMemoryFile("good", bytes.data(), bytes.size());
    Objects pages = pdf.getAllPages();
    Object tree = pdf.getRoot().getKey("/Pages");
    change(pdf, pages);
    tree.replaceKey("/Kids", Object::newArray(pages));
    tree.replaceKey("/Count", Object::newInteger((long long)(pages.size())));
    return write(pdf, [](QPDFWriter &w) { w.setDecodeLevel(qpdf_dl_none), w.setCompressStreams(false); });
  };
  auto edit = [](Object stream, const std::string &from, const std::string &to) {
    std::string s = dataOf(stream);
    s.replace(s.find(from), from.size(), to);
    stream.replaceStreamData(s, Object::newNull(), Object::newNull());
  };
  auto annot = [](Object page, int n) { return page.getKey("/Annots").getArrayItem(n); };
  auto entryAt = [](QPDF &p, int n) {
    Object e = p.getRoot().getKey("/Outlines").getKey("/First");
    while (n-- > 0) e = e.getKey("/Next");
    return e;
  };
  auto smuggle = [](QPDF &p, Object o) { p.getRoot().replaceKey("/Extra", o.isIndirect() ? o : p.makeIndirectObject(o)); };
  auto jump = [&](Objects &pages) {  // the first link that leads to a page
    for (auto &p : pages)
      if (annot(p, 0).hasKey("/Dest")) return annot(p, 0);
    return Object::newNull();
  };
  auto str = [](const char *s) { return Object::newString(s); };
  const std::pair<const char *, Change> changes[] = {
      {"two pages swapped", [](QPDF &, Objects &p) { std::swap(p[0], p[2]); }},
      {"a page lost", [](QPDF &, Objects &p) { p.pop_back(); }},
      {"a page more", [](QPDF &q, Objects &p) { p.push_back(q.makeIndirectObject(p[0].shallowCopy())); }},
      {"a letter changed", [&](QPDF &, Objects &p) { edit(p[0].getKey("/Contents"), "also", "alsp"); }},
      {"a letter moved", [&](QPDF &, Objects &p) { edit(p[1].getKey("/Contents"), "20 150", "20 151"); }},
      {"a colour changed", [&](QPDF &, Objects &p) { edit(p[1].getKey("/Contents"), "0 0.5 0 rg", "0 0.6 0 rg"); }},
      {"a picture changed", [&](QPDF &, Objects &p) { Object im = p[0].getKey("/Resources").getKey("/XObject").getKey("/Im"); im.replaceStreamData(std::string(64, 'x'), Object::newNull(), Object::newNull()); }},
      {"a font changed", [](QPDF &, Objects &p) { p[0].getKey("/Resources").getKey("/Font").getKey("/F1").replaceKey("/BaseFont", Object::newName("/Courier")); }},
      {"resources lost", [](QPDF &, Objects &p) { p[1].getKey("/Resources").removeKey("/XObject"); }},
      {"a page turned", [](QPDF &, Objects &p) { p[0].replaceKey("/Rotate", Object::newInteger(180)); }},
      {"a page cropped", [](QPDF &, Objects &p) { p[1].replaceKey("/CropBox", Object::parse("[0 0 100 200]")); }},
      {"a larger page", [](QPDF &, Objects &p) { p[1].replaceKey("/MediaBox", Object::parse("[0 0 201 200]")); }},
      {"a link to another page", [&](QPDF &, Objects &p) { Object d = jump(p).getKey("/Dest"); d.setArrayItem(0, d.getArrayItem(0).getObjGen() == p[0].getObjGen() ? p[1] : p[0]); }},
      {"a link to another place", [&](QPDF &, Objects &p) { jump(p).getKey("/Dest").setArrayItem(3, Object::newInteger(99)); }},
      {"a link that lost its way", [&](QPDF &, Objects &p) { jump(p).removeKey("/Dest"); }},
      {"another address", [&](QPDF &, Objects &p) { annot(p[0], 2).getKey("/A").replaceKey("/URI", Object::newString("https://example.org")); }},
      {"a link moved", [&](QPDF &, Objects &p) { annot(p[0], 2).replaceKey("/Rect", Object::parse("[11 10 60 30]")); }},
      {"a link lost", [](QPDF &, Objects &p) { p[0].getKey("/Annots").eraseItem(2); }},
      {"a comment changed", [&](QPDF &, Objects &p) { annot(p[0], 3).replaceKey("/Contents", str("other")); }},
      {"a comment lost", [](QPDF &, Objects &p) { p[0].getKey("/Annots").eraseItem(5); }},
      {"comments in another order", [&](QPDF &, Objects &p) { Object l = p[0].getKey("/Annots"), x = l.getArrayItem(3); l.setArrayItem(3, l.getArrayItem(5)), l.setArrayItem(5, x); }},
      {"an author changed", [&](QPDF &, Objects &p) { annot(p[0], 3).replaceKey("/T", str("someone else")); }},
      {"an answer to another comment", [&](QPDF &, Objects &p) { annot(p[0], 5).replaceKey("/IRT", annot(p[2], 3)); }},
      {"a field's value changed", [&](QPDF &, Objects &p) { annot(p[0], 6).replaceKey("/V", str("other")); }},
      {"a field lost", [](QPDF &q, Objects &) { q.getRoot().getKey("/AcroForm").getKey("/Fields").eraseItem(1); }},
      {"the form lost", [](QPDF &q, Objects &) { q.getRoot().removeKey("/AcroForm"); }},
      {"two fields with one name", [&](QPDF &, Objects &p) { annot(p[1], 6).replaceKey("/T", annot(p[0], 6).getKey("/T")); }},
      {"a field renamed", [&](QPDF &, Objects &p) { annot(p[1], 6).replaceKey("/T", str("other name")); }},
      {"a group's choice changed", [](QPDF &q, Objects &) { q.getRoot().getKey("/AcroForm").getKey("/Fields").getArrayItem(0).replaceKey("/V", Object::newName("/c2")); }},
      {"calculations lost", [](QPDF &q, Objects &) { q.getRoot().getKey("/AcroForm").removeKey("/CO"); }},
      {"an outline entry to another page", [&](QPDF &q, Objects &p) { entryAt(q, 0).getKey("/Dest").setArrayItem(0, p[0].getObjGen() == entryAt(q, 0).getKey("/Dest").getArrayItem(0).getObjGen() ? p[1] : p[0]); }},
      {"an outline title changed", [&](QPDF &q, Objects &) { entryAt(q, 1).replaceKey("/Title", str("other")); }},
      {"an outline entry lost", [&](QPDF &q, Objects &) { entryAt(q, 0).replaceKey("/Next", entryAt(q, 2).isDictionary() ? entryAt(q, 2) : Object::newNull()); }},
      {"the outline lost", [](QPDF &q, Objects &) { q.getRoot().removeKey("/Outlines"); }},
      {"a name to another page", [&](QPDF &q, Objects &p) { Object l = q.getRoot().getKey("/Names").getKey("/Dests").getKey("/Names"); for (int i = 1; i < l.getArrayNItems(); i += 2) l.getArrayItem(i).setArrayItem(0, p[2]); }},
      {"names lost", [](QPDF &q, Objects &) { q.getRoot().getKey("/Names").removeKey("/Dests"); }},
      {"a wrong label", [](QPDF &q, Objects &) { q.getRoot().replaceKey("/PageLabels", Object::parse("<< /Nums [0 << /S /D >>] >>")); }},
      {"labels lost", [](QPDF &q, Objects &) { q.getRoot().removeKey("/PageLabels"); }},
      {"tags lost", [](QPDF &q, Objects &) { q.getRoot().removeKey("/StructTreeRoot"); }},
      {"a tag removed", [](QPDF &q, Objects &) { Object d = q.getRoot().getKey("/StructTreeRoot").getKey("/K"); d = d.isArray() ? d.getArrayItem(0) : d; d.getKey("/K").eraseItem(1); }},
      {"a tag of another type", [](QPDF &q, Objects &) { Object d = q.getRoot().getKey("/StructTreeRoot").getKey("/K"); d = d.isArray() ? d.getArrayItem(0) : d; d.getKey("/K").getArrayItem(0).replaceKey("/S", Object::newName("/H1")); }},
      {"tags of two pages swapped", [](QPDF &, Objects &p) { Object x = p[0].getKey("/StructParents"); p[0].replaceKey("/StructParents", p[1].getKey("/StructParents")), p[1].replaceKey("/StructParents", x); }},
      {"the numbers of tags lost", [](QPDF &, Objects &p) { p[1].removeKey("/StructParents"); }},
      {"a layer lost", [](QPDF &q, Objects &) { q.getRoot().getKey("/OCProperties").getKey("/OCGs").eraseItem(0); }},
      {"a hidden layer shown", [](QPDF &q, Objects &) { Object d = q.getRoot().getKey("/OCProperties").getKey("/D"); d.removeKey("/OFF"); }},
      {"an article lost", [](QPDF &q, Objects &) { q.getRoot().removeKey("/Threads"); }},
  };
  for (auto &[name, c] : std::map<std::string, const Case *>{{"extracted", &alone}, {"merged", &together}, {"duplicated", &twice}}) {
    Out good = make("to be damaged, " + name, c->sources, c->items, c->options);
    if (!good) continue;
    const std::string honest = verdict(*c, changed(good.bytes, [](QPDF &, Objects &) {}));
    if (!check(honest.empty(), name + ": an honest result passes: " + honest)) continue;
    for (auto &[what, change] : changes) check(!verdict(*c, changed(good.bytes, change)).empty(), name + ", the check notices: " + what);
    check(!verdict(*c, good.bytes.substr(0, good.bytes.size() / 2)).empty(), name + ", the check notices: half a file");
    check(!verdict(*c, locked(good.bytes, "", "o", {})).empty(), name + ", the check notices: new restrictions");
  }
  {
    const std::string shut = locked(a, "", "o", {});
    const Case c{{shut}, alone.items, 0};
    if (Out good = make("to be unlocked", c.sources, c.items)) {
      QPDF pdf;
      pdf.processMemoryFile("x", good.bytes.data(), good.bytes.size());
      const std::string open = write(pdf, [](QPDFWriter &w) { w.setPreserveEncryption(false), w.setDecodeLevel(qpdf_dl_none), w.setCompressStreams(false); });
      check(!verdict(c, open).empty(), "the check notices: restrictions lost");
    }
  }

  // Attached files, and what is left of a page that should be gone.
  Strings secrets;
  const std::string secret = secretive(secrets);
  const Case one{{secret}, {at(0, 0)}, QC_PAGES_EXTRACT};
  Out good = make("to be spoiled", one.sources, one.items, one.options, QC_PAGES_OK, Lenient);
  if (!good) return;
  QPDF source;
  source.setSuppressWarnings(true);
  source.processMemoryFile("s", secret.data(), secret.size());
  Object left = source.getAllPages()[1], tree = source.getRoot().getKey("/StructTreeRoot");
  const std::pair<const char *, Change> spoils[] = {
      {"its contents", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(left.getKey("/Contents").getArrayItem(0))); }},
      {"its picture", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(left.getKey("/Resources").getKey("/XObject").getKey("/Im"))); }},
      {"its pattern", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(left.getKey("/Resources").getKey("/Pattern").getKey("/Pt"))); }},
      {"its soft mask", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(left.getKey("/Resources").getKey("/ExtGState").getKey("/Gs").getKey("/SMask").getKey("/G"))); }},
      {"its Type 3 font", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(left.getKey("/Resources").getKey("/Font").getKey("/T3").getKey("/CharProcs").getKey("/x"))); }},
      {"the look of its stamp", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(left.getKey("/Annots").getArrayItem(2).getKey("/AP").getKey("/N"))); }},
      {"its comment", [&](QPDF &q, Objects &) { smuggle(q, Object::newDictionary({{"/Subtype", Object::newName("/Text")}, {"/Contents", left.getKey("/Annots").getArrayItem(0).getKey("/Contents")}})); }},
      {"its field", [&](QPDF &q, Objects &) { smuggle(q, Object::newDictionary({{"/FT", Object::newName("/Tx")}, {"/V", str("SECRETfieldvalue.")}})); }},
      {"its tag", [&](QPDF &q, Objects &) { smuggle(q, Object::newDictionary({{"/S", Object::newName("/Figure")}, {"/Alt", str("SECRETalt.")}})); }},
      {"its outline title", [&](QPDF &q, Objects &) { smuggle(q, Object::newDictionary({{"/Title", str("SECREToutline.")}})); }},
      {"its name", [&](QPDF &q, Objects &) { smuggle(q, Object::newDictionary({{"/Names", Object::newArray(Objects{str("SECRETdestination."), Object::newNull()})}})); }},
      {"its thumbnail", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(left.getKey("/Thumb"))); }},
      {"the attached file", [&](QPDF &q, Objects &) { smuggle(q, q.copyForeignObject(source.getRoot().getKey("/Names").getKey("/EmbeddedFiles").getKey("/Names").getArrayItem(1).getKey("/EF").getKey("/F"))); }},
  };
  const std::string honest = verdict(one, changed(good.bytes, [](QPDF &, Objects &) {}));
  check(honest.empty(), "an honest extraction passes: " + honest);
  for (auto &[what, change] : spoils) check(!verdict(one, changed(good.bytes, change)).empty(), std::string("the check notices what is left of a page: ") + what);
}

// ---- Fuzzing ---------------------------------------------------------------

// Any object of a file gets another value: a reference, a wrong type, a wrong number.
static std::string twisted(const std::string &bytes, std::mt19937 &random) {
  QPDF pdf;
  pdf.setSuppressWarnings(true);
  pdf.processMemoryFile("f", bytes.data(), bytes.size());
  auto objects = pdf.getAllObjects();
  auto below = [&](size_t n) { return size_t(random() % n); };
  static const char *const odd[] = {"null", "true", "0", "-1", "3", "99999999999", "1e30", "(s)", "()", "/N", "[]", "<< >>", "[0 /Fit]", "[[] []]", "<< /S /GoTo /D [0 /Fit] >>", "<< /Kids [] >>", "/GoTo", "/Widget", "/Link"};
  for (size_t n = 1 + below(6); n > 0; n--) {
    Object at = objects[below(objects.size())];
    if (at.isStream()) at = at.getDict();
    for (int depth = int(below(4)); depth >= 0; depth--) {
      Object value = below(2) ? objects[below(objects.size())] : Object::parse(odd[below(std::size(odd))]);
      if (at.isArray() && at.getArrayNItems() > 0) {
        const int i = int(below(size_t(at.getArrayNItems())));
        Object inner = at.getArrayItem(i);
        if (depth && !inner.isIndirect() && (inner.isArray() || inner.isDictionary())) { at = inner; continue; }
        if (below(5) == 0) at.eraseItem(i);
        else at.setArrayItem(i, value);
      } else if (at.isDictionary() && !at.getKeys().empty()) {
        auto keys = at.getKeys();
        const std::string key = *std::next(keys.begin(), long(below(keys.size())));
        Object inner = at.getKey(key);
        if (depth && !inner.isIndirect() && (inner.isArray() || inner.isDictionary())) { at = inner; continue; }
        if (below(5) == 0) at.removeKey(key);
        else at.replaceKey(key, value);
      }
      break;
    }
  }
  return write(pdf, [](QPDFWriter &w) { w.setDecodeLevel(qpdf_dl_none), w.setCompressStreams(false); });
}
static std::string damaged(std::string s, std::mt19937 &random) {
  auto below = [&](size_t n) { return size_t(random() % std::max<size_t>(n, 1)); };
  switch (random() % 5) {
    case 0: return s.substr(0, below(s.size()));
    case 1:
      for (size_t n = 1 + below(20); n > 0; n--) s[below(s.size())] ^= char(1 << below(8));
      return s;
    case 2: {  // a piece in another place
      const size_t from = below(s.size()), n = below(2000);
      return s.insert(below(s.size()), s.substr(from, n));
    }
    case 3: return s.erase(below(s.size()), below(500));
    default:
      for (size_t n = 1 + below(10); n > 0; n--)
        if (size_t i = s.find_first_of("0123456789", below(s.size())); i != std::string::npos) s[i] = char('0' + below(10));
      return s;
  }
}

static void fuzz(int first, int count, const fs::path &corpus) {
  Strings secrets, seeds{rich("a", 4), rich("b", 3, true), secretive(secrets), chapters("c"), locked(rich("e", 2), "", "o", {})}, real;
  if (!corpus.empty())
    for (auto &f : fs::recursive_directory_iterator(corpus))
      if (f.is_regular_file() && f.path().extension() == ".pdf" && f.file_size() < 1500000) real.push_back(f.path());
  std::sort(real.begin(), real.end());
  std::map<int, int> outcomes;
  for (int i = first; i < first + count; i++) {
    std::mt19937 random{unsigned(i)};
    auto below = [&](size_t n) { return size_t(random() % n); };
    const bool useReal = !real.empty() && i % 2;
    std::string what = "fuzz " + to_string(i), bytes;
    if (useReal) {
      const std::string file = real[below(real.size())];
      what += " " + fs::path(file).filename().string();
      bytes = slurp(file);
    } else {
      bytes = seeds[below(seeds.size())];
    }
    snprintf(gNow, sizeof gNow, "%s", what.c_str());
    try {
      // Whole files of other people are tried as they are, too.
      if (const auto kind = below(useReal ? 5 : 4); kind < 2) bytes = twisted(bytes, random);
      else if (kind < 4) bytes = damaged(bytes, random);
    } catch (std::exception &) {
      continue;
    }
    qc_pages_info info{};
    qc_pages_examine(spill("fuzzed.pdf", bytes).c_str(), &info);
    const size_t pages = size_t(std::clamp(info.page_count, 1, useReal ? 30 : 5));
    const int source = int(below(3) == 0);
    std::vector<Item> items;
    for (size_t k = 1 + below(useReal ? 3 : 5); k > 0; k--) {
      const int p = int(below(pages));
      items.push_back(below(4) ? at(source, p, int(below(4)) * 90) : crop(source, p, 0.1, 0.2, 0.7, 0.9));
    }
    if (source) items.push_back(at(0, int(below(4))));
    const uint32_t options = (below(2) ? QC_PAGES_EXTRACT : 0) | QC_PAGES_BREAK_SIGNATURE;
    Out o = make(what, source ? Strings{seeds[0], bytes} : Strings{bytes}, items, options, qc_pages_status(-1), Lenient);
    outcomes[o.r.status]++;
    check(o.r.status >= QC_PAGES_OK && o.r.status != QC_PAGES_INTERNAL && o.r.status != QC_PAGES_ARGUMENT, what + ": status " + to_string(o.r.status) + ": " + o.r.message);
    if (!o) continue;
    qc_doc *doc = nullptr;
    qc_doc_info seen{};
    if (qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(o.bytes.data()), o.bytes.size(), nullptr, &doc) == QC_OK) qc_doc_get_info(doc, &seen), qc_doc_free(doc);
    check(seen.page_count == int(items.size()), what + ": the result opens with all its pages");
  }
  printf("  outcomes of %d files:", count);
  for (auto &[status, n] : outcomes) printf(" status %d: %d", status, n);
  printf("\n");
}

// ---- Running ---------------------------------------------------------------

static int gFuzz = 0, gSeed = 0;
static fs::path gCorpus;
static std::string gOnly;

static void run() {
  const std::pair<const char *, void (*)()> groups[] = {
      {"arranging", arranging},     {"rotating", rotating},         {"cropping", cropping},       {"mixtures", mixtures},       {"links", links},           {"outlines", outlines},
      {"fields", fields},           {"annotations", annotations},   {"labels", labelling},        {"layers", layering},         {"attachments", attachments}, {"threads", threads},
      {"tags", tagging},            {"resources", resources},       {"leaks", leaks},             {"protection", protection},   {"signatures", signatures}, {"failures", failing},
      {"page trees", hostilePageTrees}, {"structures", hostileStructures}, {"many", manyOfEverything}, {"the check itself", checkerNotices}, {"fuzzing", [] { fuzz(gFuzz ? gSeed : 1, gFuzz ? gFuzz : 250, gCorpus); }}};
  for (auto &[name, test] : groups) {
    if ((gFuzz && strcmp(name, "fuzzing")) || (!gOnly.empty() && gOnly != name)) continue;
    const int checks = gChecks, failures = gFailures;
    const auto start = std::chrono::steady_clock::now();
    try {
      test();
    } catch (std::exception &e) {
      check(false, std::string(name) + " stopped after \"" + gNow + "\": " + e.what());
    } catch (qc::PagesFailure &e) {
      check(false, std::string(name) + " stopped after \"" + gNow + "\": " + e.message);
    }
    printf("%s: %d checks, %d failed, %.1f s\n", name, gChecks - checks, gFailures - failures, std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count());
    fflush(stdout);
  }
  printf("slowest: %s, %.1f s\n%d checks, %d failed\n", gSlowestName.c_str(), gSlowest, gChecks, gFailures);
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  setvbuf(stdout, nullptr, _IOLBF, 0);
  gDir = argv[1];
  for (int i = 2; i + 1 < argc; i += 2) {
    const std::string option = argv[i];
    if (option == "--only") gOnly = argv[i + 1];
    else if (option == "--fuzz") gFuzz = atoi(argv[i + 1]);
    else if (option == "--seed") gSeed = atoi(argv[i + 1]);
    else if (option == "--corpus") gCorpus = argv[i + 1];
    else return 2;
  }
  fs::remove_all(gDir);
  fs::create_directories(gDir);
  // Says what was going on when something crashes or hangs. The sources stay in the folder.
  auto report = [](int s) {
    const char *why = s == SIGALRM ? "\nHANGS: " : "\nCRASHED: ";
    if (write(1, why, strlen(why)) < 0 || write(1, gNow, strlen(gNow)) < 0 || write(1, "\n", 1) < 0) _exit(3);
    signal(s, SIG_DFL);
    raise(s);
  };
  static char stack[1 << 16];
  stack_t other{};
  other.ss_sp = stack, other.ss_size = sizeof stack;
  struct sigaction act{};
  act.sa_handler = report, act.sa_flags = SA_ONSTACK;
  sigaction(SIGALRM, &act, nullptr);
#ifndef __SANITIZE_ADDRESS__  // it has a better report
  for (int s : {SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE}) sigaction(s, &act, nullptr);
#endif
  // The app calls the engine on a thread with 8 MB of stack.
  pthread_attr_t attributes;
  pthread_attr_init(&attributes);
  pthread_attr_setstacksize(&attributes, 8 << 20);
  pthread_t thread;
  auto body = [](void *own) -> void * {
#ifndef __SANITIZE_ADDRESS__
    sigaltstack(static_cast<stack_t *>(own), nullptr);
#else
    (void)own;
#endif
    return run(), nullptr;
  };
  if (pthread_create(&thread, &attributes, body, &other) != 0) return 2;
  pthread_join(thread, nullptr);
  return gFailures ? 1 : 0;
}
