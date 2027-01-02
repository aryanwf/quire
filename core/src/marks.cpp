// Adds, changes and removes marks, and the calls for them.
#include "marks.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDFWriter.hh>

#include "append.h"
#include "pages.h"

namespace qc {

namespace {

[[noreturn]] void refuse(const char *why) { throw MarksFailure{QC_ERR_REFUSED, why}; }

const std::set<QPDFObjGen> &repeatedIn(State &s) {
  if (!s.repeated) {
    std::set<QPDFObjGen> once, more;
    for (auto &page : s.pdf->getAllPages()) {
      Object list = get(page, "/Annots");
      if (!list.isArray()) continue;
      if (list.isIndirect() && !once.insert(list.getObjGen()).second) more.insert(list.getObjGen());
      std::set<QPDFObjGen> here;
      for (auto &o : list.getArrayAsVector())
        if (o.isIndirect() && here.insert(o.getObjGen()).second && !once.insert(o.getObjGen()).second) more.insert(o.getObjGen());
    }
    s.repeated = std::move(more);
  }
  return *s.repeated;
}

// What could be done with a mark if it weren't on several pages.
void restrict(Seen &s, Object a, const std::set<QPDFObjGen> &repeated) {
  if (a.isIndirect() && repeated.count(a.getObjGen())) s.canMove = s.canResize = s.canRecolor = s.canWrite = false;
}

Object mapped(Object o, const Matrix &m, int depth = 0) {
  if (!isArray(o) || depth > 2) return o;
  if (o.getArrayNItems() > 0 && o.getArrayItem(0).isArray()) {
    std::vector<Object> out;
    for (auto &k : o.getArrayAsVector()) out.push_back(mapped(k, m, depth + 1));
    return Object::newArray(out);
  }
  auto v = numbersIn(o);
  if (v.empty() || v.size() % 2) return o;
  for (size_t i = 0; i < v.size(); i += 2) {
    const Point p = m.apply(v[i], v[i + 1]);
    v[i] = p.x, v[i + 1] = p.y;
  }
  return numbers(v);
}

// Every place that an annotation names, in the page's own space. What it looks like follows from its rectangle.
constexpr const char *kPlaces[] = {"/Rect", "/QuadPoints", "/InkList", "/L", "/Vertices", "/CL", "/Path"};

void shift(Object a, const Matrix &m, std::set<std::string> &keys) {
  for (const char *key : kPlaces)
    if (Object o = a.getKey(key); o.isArray()) a.replaceKey(key, mapped(o, m)), keys.insert(key);
}

void sortCorners(std::vector<Point> &p) {
  if (p.size() == 2) p = {{std::min(p[0].x, p[1].x), std::min(p[0].y, p[1].y)}, {std::max(p[0].x, p[1].x), std::max(p[0].y, p[1].y)}};
}

bool isCornered(qc_mark_kind k) { return k == QC_MARK_RECTANGLE || k == QC_MARK_ELLIPSE || k == QC_MARK_OTHER; }

class Editor {
 public:
  explicit Editor(qc_doc *d) : repeated_(repeatedIn(*d)) {
    openPdf(pdf, *d->bytes, d->password);
    pages_ = pdf.getAllPages();
  }

  QPDF pdf;
  std::set<QPDFObjGen> changed, gone;  // `gone` only has annotations that were there before
  int replies = 0;
  bool forgets = false;  // something that was there isn't any more

  void apply(const qc_mark_change &c) {
    if (c.page < 0 || size_t(c.page) >= pages_.size()) throw MarksFailure{QC_ERR_ARGUMENT, "There is no such page."};
    if (!c.mark.id || !*c.mark.id) throw MarksFailure{QC_ERR_ARGUMENT, "This mark has no name."};
    Sheet &s = sheet(c.page);
    switch (number(c.action)) {
      case QC_MARK_ADD: return add(s, c);
      case QC_MARK_CHANGE: return change(s, c);
      case QC_MARK_REMOVE: return remove(s, c);
    }
    throw MarksFailure{QC_ERR_ARGUMENT, "Wrong argument."};
  }

  // Puts the lists together. Nothing can be applied afterwards.
  std::vector<PageExpected> finish() {
    std::vector<PageExpected> out;
    if (!dead_.empty()) {
      for (auto &id : cutTags(pdf, dead_)) changed.insert(id);
      for (auto &a : dead_)
        if (a.isIndirect()) {
          const QPDFObjGen id = a.getObjGen();
          pdf.replaceObject(id, Object::newNull());
          changed.insert(id);
        }
    }
    for (auto &[page, s] : sheets_) {
      if (s.isListChanged) {
        std::vector<Object> items;
        for (size_t i = 0; i < s.old.size(); i++) {
          if (s.gone.count(int(i))) continue;
          auto found = s.replaced.find(int(i));
          items.push_back(found == s.replaced.end() ? s.old[i] : found->second);
        }
        for (auto &a : s.all)
          if (size_t(a.index) >= s.old.size()) items.push_back(a.object);
        Object list = get(s.page, "/Annots");
        if (list.isArray() && list.isIndirect() && !repeated_.count(list.getObjGen())) {
          list.setArrayFromVector(items);
          changed.insert(list.getObjGen());
        } else {
          s.page.replaceKey("/Annots", Object::newArray(items));
          changed.insert(s.page.getObjGen());
        }
      }
      PageExpected e;
      e.page = page;
      e.gone = s.gone;
      for (auto &[id, w] : s.windows)
        if (!gone.count(id)) e.windows.emplace(id, w);
      for (auto &a : s.all)  // in the order in which they lie on the page
        if (auto found = s.expected.find(a.index); found != s.expected.end()) e.marks.push_back(std::move(found->second));
      out.push_back(std::move(e));
    }
    return out;
  }

 private:
  struct Sheet {
    Object page;
    Matrix toView, toPage;
    Rect shown;
    std::vector<Object> old;      // the list as it was
    std::vector<Annotation> all;  // new ones have an index behind the old list
    int next = 0;
    bool isListChanged = false;
    std::set<int> gone;
    std::map<int, Object> replaced;
    std::map<int, Expected> expected;
    std::map<QPDFObjGen, TextWindow> windows;
  };

  Sheet &sheet(int page) {
    auto [found, isNew] = sheets_.try_emplace(page);
    Sheet &s = found->second;
    if (!isNew) return s;
    s.page = pages_[size_t(page)];
    Rect frame;
    int rotate = 0;
    if (!pageGeometry(pdf, page, s.toView, &frame, &rotate)) throw MarksFailure{QC_ERR_ARGUMENT, "There is no such page."};
    s.toPage = inverse(s.toView);
    s.shown.add(s.toView.apply(frame.x0, frame.y0));
    s.shown.add(s.toView.apply(frame.x1, frame.y1));
    s.old = annotationsOf(s.page);
    s.all = annotationsOn(s.page);
    s.next = int(s.old.size());
    return s;
  }

  static void expectVisible(const Sheet &s, const Mark &m) {
    Rect box = drawMark(m).box();
    for (auto &p : m.points) box.add(p);
    if (m.kind == QC_MARK_NOTE) box.add(Point{m.points[0].x + kNoteSize, m.points[0].y + kNoteSize});
    if (!box.grown(0.01).intersects(s.shown)) refuse("This mark would lie outside the page.");
  }

  size_t find(const Sheet &s, const char *id) const {
    for (size_t i = 0; i < s.all.size(); i++)
      if (s.all[i].id == id) return i;
    refuse("This mark isn't on the page any more.");
  }

  void add(Sheet &s, const qc_mark_change &c) {
    Mark m = readCaller(c.mark, kWholeMark, kindOf(c.mark));
    if (m.kind == QC_MARK_OTHER) throw MarksFailure{QC_ERR_ARGUMENT, "This kind of mark can't be made."};
    m.id = c.mark.id;
    if (m.id.size() > 127 || std::any_of(m.id.begin(), m.id.end(), [](char ch) { return ch <= 32 || ch >= 127; }))
      throw MarksFailure{QC_ERR_ARGUMENT, "The name of a mark has to be short and plain."};
    for (auto &a : s.all)
      if (a.id == m.id || (a.object.getKey("/NM").isString() && a.object.getKey("/NM").getUTF8Value() == m.id)) refuse("There is already a mark with this name on the page.");
    if (m.image) examinePicture(m);
    if (isCornered(m.kind)) sortCorners(m.points);
    expectVisible(s, m);
    Annotation a;
    a.index = s.next++;
    a.object = newMark(pdf, s.page, m, s.toPage);
    a.id = m.id;
    a.hash = hashOf(a.object);
    changed.insert(a.object.getObjGen());
    Expected e;
    e.look = m.image ? Expected::Pictured : Expected::Drawn;
    e.mark = std::move(m);
    s.expected[a.index] = std::move(e);
    s.all.push_back(std::move(a));
    s.isListChanged = true;
  }

  void change(Sheet &s, const qc_mark_change &c) {
    Annotation &a = s.all[find(s, c.mark.id)];
    constexpr uint32_t kFields = QC_MARK_SHAPE | QC_MARK_COLOR | QC_MARK_WIDTH | QC_MARK_TEXT;
    if (!(c.fields & kFields) || c.fields & ~kFields) throw MarksFailure{QC_ERR_ARGUMENT, "It isn't said what should change."};
    Seen seen = readMark(a.object, s.toView);
    restrict(seen, a.object, repeated_);
    const auto known = s.expected.find(a.index);
    Mark want = known == s.expected.end() ? seen.mark : known->second.mark;
    Mark given = readCaller(c.mark, c.fields, seen.mark.kind);
    const bool hasLine = want.kind != QC_MARK_OTHER && want.kind != QC_MARK_HIGHLIGHT && want.kind != QC_MARK_NOTE && want.kind != QC_MARK_STAMP;
    if ((c.fields & QC_MARK_SHAPE && !seen.canMove) || (c.fields & QC_MARK_COLOR && !seen.canRecolor) || (c.fields & QC_MARK_WIDTH && !(seen.canRecolor && hasLine)) ||
        (c.fields & QC_MARK_TEXT && !seen.canWrite))
      refuse("This mark can't be changed in this way.");

    if (!a.object.isIndirect()) {
      a.object = pdf.makeIndirectObject(a.object);
      s.replaced.insert_or_assign(a.index, a.object);
      s.isListChanged = true;
    }
    Object o = a.object;
    // Listed twice, it would be drawn twice.
    for (size_t i = size_t(a.index) + 1; i < s.old.size(); i++)
      if (s.old[i].isIndirect() && s.old[i].getObjGen() == o.getObjGen() && s.gone.insert(int(i)).second) s.isListChanged = true;
    std::set<std::string> keys{"/M", "/NM"};
    bool redraw = false;
    if (c.fields & QC_MARK_SHAPE) {
      if (isCornered(want.kind)) sortCorners(given.points), sortCorners(want.points);
      const auto &p = want.points, &q = given.points;
      bool isSame = p.size() == q.size() && want.lengths == given.lengths;
      const Point by = isSame ? Point{q[0].x - p[0].x, q[0].y - p[0].y} : Point();
      for (size_t i = 0; isSame && i < p.size(); i++) isSame = std::fabs(q[i].x - p[i].x - by.x) < 0.002 && std::fabs(q[i].y - p[i].y - by.y) < 0.002;
      if (isSame) {
        const Point from = s.toPage.apply(0, 0), to = s.toPage.apply(by.x, by.y);
        if (std::fabs(by.x) + std::fabs(by.y) > 1e-6) {
          shift(o, {1, 0, 0, 1, to.x - from.x, to.y - from.y}, keys);
          moveWindows(s, o, by);
        }
      } else if (!seen.canResize) {
        refuse("This mark can only be moved.");
      } else if (want.kind == QC_MARK_OTHER) {
        stretch(o, s, given.points, keys);
      } else {
        redraw = true;
      }
      want.points = given.points;
      want.lengths = given.lengths;
      if (redraw) {
        writeShape(o, want, s.toPage);
        for (const char *key : {"/QuadPoints", "/InkList", "/L", "/LE"}) keys.insert(key);
      }
      expectVisible(s, want);
    }
    if (c.fields & QC_MARK_COLOR) want.color = given.color, want.opacity = given.opacity, redraw = true;
    if (c.fields & QC_MARK_WIDTH) want.width = given.width, redraw = true;
    if (redraw) {
      writeLook(pdf, o, want, s.toPage);
      for (const char *key : {"/AP", "/AS", "/Rect"}) keys.insert(key);
      if (want.kind != QC_MARK_STAMP)
        for (const char *key : {"/RD", "/C", "/CA", "/ca", "/BS", "/Border", "/F"}) keys.insert(key);
    }
    if (c.fields & QC_MARK_TEXT) {
      want.text = given.text;
      writeText(o, want);
      emptyWindows(s, o);
      keys.insert("/Contents");
      keys.insert("/RC");
      forgets = true;
    }
    if (given.modified > 0) {
      want.modified = std::floor(given.modified);
      writeTime(o, given.modified);
    }
    want.id = a.id;
    // A name of its own, or the changes would give it another one.
    if (!get(o, "/NM").isString() || o.getKey("/NM").getUTF8Value() != a.id) o.replaceKey("/NM", Object::newUnicodeString(a.id));
    a.hash = hashOf(o);
    nameThem(s.all);
    changed.insert(o.getObjGen());

    Expected &e = s.expected[a.index];
    if (size_t(a.index) < s.old.size()) e.origin = a.index;
    e.keys.insert(keys.begin(), keys.end());
    if (redraw && e.look != Expected::Pictured) e.look = want.kind == QC_MARK_STAMP && want.steps.empty() ? Expected::Kept : Expected::Drawn;
    e.mark = std::move(want);
  }

  // Everything in the rectangle follows it.
  static void stretch(Object o, const Sheet &s, const std::vector<Point> &corners, std::set<std::string> &keys) {
    const Rect was = *rectOf(o.getKey("/Rect"));
    Rect is;
    for (auto &p : corners) is.add(s.toPage.apply(p.x, p.y));
    const double x = (is.x1 - is.x0) / (was.x1 - was.x0), y = (is.y1 - is.y0) / (was.y1 - was.y0);
    shift(o, {x, 0, 0, y, is.x0 - was.x0 * x, is.y0 - was.y0 * y}, keys);
    if (auto d = numbersIn(o.getKey("/RD")); d.size() == 4) o.replaceKey("/RD", numbers({d[0] * x, d[1] * y, d[2] * x, d[3] * y})), keys.insert("/RD");
  }

  void remove(Sheet &s, const qc_mark_change &c) {
    const Annotation target = s.all[find(s, c.mark.id)];
    if (!readMark(target.object, s.toView).canDelete) refuse("This mark can't be deleted.");
    std::set<QPDFObjGen> out;
    if (target.object.isIndirect()) {
      out = answersTo(s.all, {target.object.getObjGen()});
      replies += int(out.size());
      out.insert(target.object.getObjGen());
    }
    // And the windows that show their texts.
    std::vector<Object> windows;
    for (auto &a : s.all) {
      const bool isOut = a.index == target.index || (a.object.isIndirect() && out.count(a.object.getObjGen()));
      if (isOut)
        if (Object w = get(a.object, "/Popup"); get(w, "/Subtype").isNameAndEquals("/Popup")) windows.push_back(w);
      if (get(a.object, "/Subtype").isNameAndEquals("/Popup"))
        if (Object of = a.object.getKey("/Parent"); of.isIndirect() && out.count(of.getObjGen())) windows.push_back(a.object);
    }
    for (auto &w : windows)
      if (w.isIndirect() && out.insert(w.getObjGen()).second) bury(w, true);
    std::vector<Annotation> rest;
    for (auto &a : s.all) {
      if (a.index != target.index && !(a.object.isIndirect() && out.count(a.object.getObjGen()))) {
        rest.push_back(std::move(a));
        continue;
      }
      s.expected.erase(a.index);
      if (size_t(a.index) < s.old.size()) s.gone.insert(a.index);
      if (!get(a.object, "/Subtype").isNameAndEquals("/Popup")) bury(a.object, size_t(a.index) < s.old.size());
    }
    // The list can name one twice.
    for (size_t i = 0; i < s.old.size(); i++)
      if (s.old[i].isIndirect() && out.count(s.old[i].getObjGen())) s.gone.insert(int(i));
    s.all = std::move(rest);
    nameThem(s.all);
    s.isListChanged = true;
    forgets = true;
  }

  // The windows that show the text of an annotation, unless other pages have them too.
  std::vector<Object> windowsOf(const Sheet &s, Object a) const {
    std::vector<Object> out;
    std::set<QPDFObjGen> seen;
    auto add = [&](Object w) {
      if (get(w, "/Subtype").isNameAndEquals("/Popup") && w.isIndirect() && !repeated_.count(w.getObjGen()) && seen.insert(w.getObjGen()).second) out.push_back(w);
    };
    add(get(a, "/Popup"));
    for (auto &o : s.all)
      if (Object of = get(o.object, "/Parent"); a.isIndirect() && of.isIndirect() && of.getObjGen() == a.getObjGen()) add(o.object);
    return out;
  }

  // They move along, but not off the page.
  void moveWindows(Sheet &s, Object a, Point by) {
    for (auto &w : windowsOf(s, a)) {
      const auto rect = rectOf(w.getKey("/Rect"));
      if (!rect) continue;
      Rect box;
      box.add(s.toView.apply(rect->x0, rect->y0));
      box.add(s.toView.apply(rect->x1, rect->y1));
      auto held = [](double step, double from, double to, double low, double high) { return std::clamp(step, std::min(0.0, low - from), std::max(0.0, high - to)); };
      const Point step{held(by.x, box.x0, box.x1, s.shown.x0, s.shown.x1), held(by.y, box.y0, box.y1, s.shown.y0, s.shown.y1)};
      const Point from = s.toPage.apply(0, 0), to = s.toPage.apply(step.x, step.y);
      w.replaceKey("/Rect", mapped(w.getKey("/Rect"), {1, 0, 0, 1, to.x - from.x, to.y - from.y}));
      changed.insert(w.getObjGen());
      s.windows[w.getObjGen()].rect = *rectOf(w.getKey("/Rect"));
      s.windows[w.getObjGen()].keys.insert("/Rect");
    }
  }

  // Some programs keep a copy of the text there.
  void emptyWindows(Sheet &s, Object a) {
    for (auto &w : windowsOf(s, a))
      for (const char *key : {"/Contents", "/RC"})
        if (w.hasKey(key)) {
          w.removeKey(key);
          changed.insert(w.getObjGen());
          s.windows[w.getObjGen()].keys.insert(key);
        }
  }

  void bury(Object o, bool wasThere) {
    if (o.isIndirect() && repeated_.count(o.getObjGen())) return;  // another page still shows it
    dead_.push_back(o);
    if (wasThere && o.isIndirect()) gone.insert(o.getObjGen());
  }

  const std::set<QPDFObjGen> &repeated_;
  std::vector<Object> pages_, dead_;
  std::map<int, Sheet> sheets_;
};

struct Permit {
  qc_marks_permissions shown{};
  Signatures signatures;
  bool canWrite = false;
};

void say(char (&to)[256], const std::string &s) { snprintf(to, sizeof to, "%s", s.c_str()); }

bool mayMark(State &s) { return s.pdf && (!s.encrypted || s.pdf->ownerPasswordMatched() || s.pdf->allowModifyAnnotation()); }

Permit permitOf(qc_doc *d) {
  Permit p;
  if (!d->pdf || !d->bytes) {
    say(p.shown.message, "This file can only be read.");
    return p;
  }
  p.signatures = readSignatures(*d->pdf, *d->bytes);
  const bool isMine = p.signatures.any && p.signatures.allowsMarks;
  std::string why = p.signatures.why;
  if (isMine && appendChanges(*d->bytes, *d->pdf, {}, why)) p.shown.signature = QC_MARKS_KEEPS_SIGNATURE;
  else if (p.signatures.any) p.shown.signature = QC_MARKS_BREAKS_SIGNATURE;
  if (p.shown.signature == QC_MARKS_BREAKS_SIGNATURE)
    say(p.shown.message, why + (p.signatures.rights ? " A mark takes these rights away." : " A mark makes its signature invalid."));
  p.shown.can_mark = mayMark(*d);
  if (!p.shown.can_mark) say(p.shown.message, "The author of this file doesn't allow marks.");
  return p;
}

uint64_t seedOf(const qc_doc *d, QPDF &pdf, const std::set<QPDFObjGen> &changed) {
  uint64_t h = 0xCBF29CE484222325ull;
  auto add = [&](std::string_view s) {
    for (unsigned char c : s) h = (h ^ c) * 0x100000001B3ull;
  };
  const std::string_view bytes = *d->bytes;
  add(std::to_string(bytes.size()));
  add(bytes.substr(bytes.size() - std::min<size_t>(bytes.size(), 4096)));
  for (auto &id : changed) {
    Object o = pdf.getObject(id);
    add(o.isStream() ? o.getDict().unparseResolved() : o.unparseResolved());
    for (auto &look : looksOf(o)) {
      auto data = look.getRawStreamData();
      add({reinterpret_cast<const char *>(data->getBuffer()), data->getSize()});
    }
  }
  return h;
}

// Finds a mark for a call that only shows it.
struct Found {
  Object page, object;
  int index = -1;
};
Found findMark(qc_doc *d, int page, const char *id) {
  Found f;
  f.page = d->pdf->getAllPages().at(size_t(page));
  for (auto &a : annotationsOn(f.page))
    if (a.id == id) f.object = a.object, f.index = a.index;
  return f;
}

}  // namespace

std::shared_ptr<const std::string> onItsOwn(Object a, const Rect &frame, int rotate) {
  QPDF pdf;
  pdf.emptyPDF();
  std::function<Object(Object, int)> graft = [&](Object o, int depth) -> Object {
    if (depth > 20) return Object::newNull();
    if (o.isStream() || (o.isIndirect() && o.isDictionary())) return pdf.copyForeignObject(o);
    if (o.isArray()) {
      std::vector<Object> items;
      for (auto &k : o.getArrayAsVector()) items.push_back(graft(k, depth + 1));
      return Object::newArray(items);
    }
    if (o.isDictionary()) {
      Object out = Object::newDictionary();
      for (auto &[key, v] : o.getDictAsMap()) out.replaceKey(key, graft(v, depth + 1));
      return out;
    }
    return Object::parse(o.unparseResolved());
  };
  Object alone = Object::newDictionary({{"/Type", Object::newName("/Annot")}});
  // Nothing that leads to the rest of the document.
  for (const char *key : {"/Subtype", "/Rect", "/F", "/C", "/CA", "/ca", "/BM", "/BS", "/BE", "/Border", "/IC", "/RD", "/QuadPoints", "/InkList", "/L", "/LE", "/Vertices", "/CL", "/DA", "/Name"})
    if (Object v = a.getKey(key); !v.isNull()) alone.replaceKey(key, graft(v, 0));
  if (Object look = lookOf(a); look.isStream()) alone.replaceKey("/AP", Object::newDictionary({{"/N", graft(look, 0)}}));
  Object page = pdf.makeIndirectObject(Object::parse("<< /Type /Page /Resources << >> >>"));
  page.replaceKey("/MediaBox", numbers({frame.x0, frame.y0, frame.x1, frame.y1}));
  page.replaceKey("/Rotate", Object::newInteger(rotate));
  page.replaceKey("/Annots", Object::newArray(std::vector<Object>{pdf.makeIndirectObject(alone)}));
  pdf.addPage(page, false);
  QPDFWriter w(pdf);
  w.setOutputMemory();
  w.setDecodeLevel(qpdf_dl_none);
  w.setCompressStreams(false);
  w.setStaticID(true);
  w.write();
  auto b = w.getBufferSharedPointer();
  return std::make_shared<const std::string>(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
}

std::string cantReplace(qc_doc *d, State &next) {
  if (!d->canFill() || !next.canFill()) return qc_status_text(QC_ERR_PERMISSION);
  int r = 0, p = 0, u = 0, q = 0;
  if (d->pdf->isEncrypted(r, p) != next.pdf->isEncrypted(u, q) || r != u || p != q) return "The other file is protected in another way.";
  return differsBeyondMarks(*d, next, true).empty() ? "" : "The author of this file only allows marks and filling in, and the other file differs in more than that.";
}

}  // namespace qc

using namespace qc;

struct qc_marks {
  std::vector<Seen> seen;
  std::vector<int> replies;
  std::vector<std::vector<qc_point>> points;
};

extern "C" {

qc_status qc_marks_examine(qc_doc *d, qc_marks_permissions *out) {
  if (!d || !out) return QC_ERR_ARGUMENT;
  *out = {};
  return guarded(d, [&] {
    *out = permitOf(d).shown;
    return QC_OK;
  });
}

qc_status qc_marks_open(qc_doc *d, int page, qc_marks **out) {
  if (!d || !out || page < 0 || page >= d->pages) return QC_ERR_ARGUMENT;
  *out = nullptr;
  return guarded(d, [&] {
    auto list = std::make_unique<qc_marks>();
    if (!d->pdf) {
      d->note("The marks of this file can't be read.");
      return QC_ERR_REFUSED;
    }
    Matrix toView;
    if (!pageGeometry(d, page, toView)) return QC_ERR_ARGUMENT;
    const auto all = annotationsOn(d->pdf->getAllPages().at(size_t(page)));
    const bool may = mayMark(*d);
    std::set<QPDFObjGen> asked;
    for (auto &a : all)
      if (Object to = get(a.object, "/IRT"); isDict(to)) asked.insert(to.getObjGen());
    for (auto &a : all) {
      Object o = a.object;
      Seen s = readMark(o, toView);
      if (!s.isListed || isHiddenLayer(d->pdf->getRoot(), get(o, "/OC"))) continue;
      restrict(s, o, repeatedIn(*d));
      if (!may) s.canMove = s.canResize = s.canRecolor = s.canWrite = s.canDelete = false;
      s.mark.id = a.id;
      list->replies.push_back(o.isIndirect() && asked.count(o.getObjGen()) ? int(answersTo(all, {o.getObjGen()}, true).size()) : 0);
      list->points.emplace_back();
      for (auto &p : s.mark.points) list->points.back().push_back({p.x, p.y});
      list->seen.push_back(std::move(s));
    }
    *out = list.release();
    return QC_OK;
  });
}

void qc_marks_free(qc_marks *marks) { delete marks; }
int qc_marks_count(const qc_marks *marks) { return marks ? int(marks->seen.size()) : 0; }

qc_status qc_marks_get(const qc_marks *marks, int i, qc_mark_info *out) {
  if (!marks || !out || i < 0 || i >= int(marks->seen.size())) return QC_ERR_ARGUMENT;
  const Seen &s = marks->seen[size_t(i)];
  *out = {};
  qc_mark &m = out->mark;
  m.kind = s.mark.kind;
  m.id = s.mark.id.c_str();
  m.points = marks->points[size_t(i)].data();
  m.point_count = int(marks->points[size_t(i)].size());
  m.lengths = s.mark.lengths.empty() ? nullptr : s.mark.lengths.data();
  m.length_count = int(s.mark.lengths.size());
  m.color = s.mark.color;
  m.opacity = s.mark.opacity;
  m.width = s.mark.width;
  m.multiply = s.mark.multiply;
  m.text = s.mark.text.c_str();
  m.author = s.mark.author.c_str();
  m.modified = s.mark.modified;
  out->subtype = s.subtype.c_str();
  out->bounds = {s.bounds.x0, s.bounds.y0, s.bounds.x1, s.bounds.y1};
  out->can_move = s.canMove;
  out->can_resize = s.canResize;
  out->can_recolor = s.canRecolor;
  out->can_write = s.canWrite;
  out->can_delete = s.canDelete;
  out->reply_count = marks->replies[size_t(i)];
  out->is_reply = s.isReply;
  return QC_OK;
}

qc_status qc_marks_apply(qc_doc *d, const qc_mark_change *changes, int count, uint32_t consent, qc_marks_result *out) {
  if (!out) return QC_ERR_ARGUMENT;
  *out = {};
  out->failed_change = -1;
  auto finish = [&](qc_status s, const std::string &message) {
    say(out->message, message);
    return out->status = s;
  };
  if (!d || !changes || count <= 0) return finish(QC_ERR_ARGUMENT, qc_status_text(QC_ERR_ARGUMENT));
  const qc_status s = guarded(d, [&] {
    try {
      const Permit permit = permitOf(d);
      if (!d->pdf) return finish(QC_ERR_REFUSED, permit.shown.message);
      if (!permit.shown.can_mark) return finish(QC_ERR_PERMISSION, permit.shown.message);
      Editor editor(d);
      for (int i = 0; i < count; i++) {
        out->failed_change = i;
        editor.apply(changes[i]);
      }
      out->failed_change = -1;
      // Asked last, so that nobody has to accept something that then turns out to be impossible.
      out->signature = permit.shown.signature;
      const bool continues = permit.shown.signature == QC_MARKS_KEEPS_SIGNATURE;
      if (permit.shown.signature == QC_MARKS_BREAKS_SIGNATURE && !(consent & QC_ALLOW_BREAK_SIGNATURE))
        return finish(QC_ERR_NEEDS_CONSENT, permit.shown.message);
      const auto expected = editor.finish();
      std::shared_ptr<const std::string> bytes;
      if (continues) {
        std::string why;
        bytes = appendChanges(*d->bytes, editor.pdf, editor.changed, why);
        if (!bytes) return finish(QC_ERR_REFUSED, why);
      } else {
        bytes = std::make_shared<const std::string>(writeRepeatably(editor.pdf, seedOf(d, editor.pdf, editor.changed)));
      }
      State next;
      try {
        next = State::open(bytes, d->password);
      } catch (std::bad_alloc &) {
        throw;
      } catch (std::exception &) {
        return finish(QC_ERR_VERIFY, "The saved file can't be opened again.");
      }
      checkMarks({*d, next, expected, editor.gone, continues ? &editor.changed : nullptr, *out});
      out->replies_removed = editor.replies;
      finish(QC_OK, continues && editor.forgets ? "The signature stays valid. What was there before stays inside the file and can be brought back from it." : "");
      advance(d, std::move(next));
      return QC_OK;
    } catch (MarksFailure &f) {
      return finish(f.status, f.message);
    }
  });
  if (s != out->status) finish(s, "Out of memory or an internal error. Nothing was changed.");
  return out->status;
}

qc_status qc_marks_hide(qc_doc *d, int page, const char *const *ids, int count) {
  if (!d || page < 0 || page >= d->pages || count < 0 || (count > 0 && !ids)) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    std::vector<int> places;
    if (count > 0) {
      if (!d->pdf) return QC_ERR_REFUSED;
      std::set<std::string> names;
      for (int i = 0; i < count; i++)
        if (ids[i]) names.insert(ids[i]);
      for (auto &a : annotationsOn(d->pdf->getAllPages().at(size_t(page))))
        if (names.count(a.id)) places.push_back(a.index);
    }
    d->view->hide(page, std::move(places));
    return QC_OK;
  });
}

qc_status qc_mark_draw(qc_doc *d, int page, const char *id, uint8_t *bgra, int width, int height, int stride) {
  if (!d || !id || !bgra || page < 0 || page >= d->pages || width <= 0 || height <= 0 || width > 16384 || height > 16384 || stride / 4 < width) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    if (!d->pdf) return QC_ERR_REFUSED;
    Found f = findMark(d, page, id);
    Matrix toView;
    int rotate = 0;
    if (f.index < 0 || !pageGeometry(*d->pdf, page, toView, nullptr, &rotate)) return QC_ERR_ARGUMENT;
    const auto rect = rectOf(f.object.getKey("/Rect"));
    if (!rect || rect->empty()) return QC_ERR_REFUSED;
    View alone(onItsOwn(f.object, *rect, rotate), "");
    if (!alone.ok() || !alone.drawClear(0, width, height, 0, 0, bgra, width, height, stride)) {
      d->note("This mark can't be drawn.");
      return QC_ERR_REFUSED;
    }
    return QC_OK;
  });
}

}  // extern "C"
