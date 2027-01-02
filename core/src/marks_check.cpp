// Reads a saved file back and makes sure that the marks are in it, and that nothing else is different.
#include <fpdf_annot.h>

#include <cstring>
#include <qpdf/Buffer.hh>

#include "marks.h"
#include "pages.h"

namespace qc {

namespace {

[[noreturn]] void wrong(const std::string &why) { throw MarksFailure{QC_ERR_VERIFY, "The saved file isn't right: " + why + "."}; }

bool sameData(Object a, Object b) {
  auto x = a.getRawStreamData(), y = b.getRawStreamData();
  return x->getSize() == y->getSize() && memcmp(x->getBuffer(), y->getBuffer(), x->getSize()) == 0;
}

// What may be missing on one side: marks, and what the tags say about them.
struct Lost {
  std::set<QPDFObjGen> objects;
  std::set<long long> numbers;

  bool has(Object o) const {
    if (objects.empty()) return false;
    if (o.isIndirect() && objects.count(o.getObjGen())) return true;
    if (!o.isDictionary()) return false;
    Object to = o.getKey("/Obj");
    return to.isIndirect() && objects.count(to.getObjGen());
  }
  // The items of a list that remain.
  std::vector<Object> rest(const std::vector<Object> &all, bool isNumbers) const {
    std::vector<Object> out;
    if (isNumbers) {
      for (size_t i = 0; i + 1 < all.size(); i += 2)
        if (!(Object(all[i]).isInteger() && numbers.count(Object(all[i]).getIntValue()))) out.push_back(all[i]), out.push_back(all[i + 1]);
    } else {
      for (auto &o : all)
        if (!has(o)) out.push_back(o);
    }
    return out;
  }
};

// Walks two documents side by side. Everything has to be the same, except for what is listed here.
class Walk {
 public:
  using Pages = std::map<QPDFObjGen, std::function<void(Object, Object)>>;
  Lost a, b;
  Pages lists;                                     // compare the annotations of these pages, by the first document's page
  std::map<QPDFObjGen, std::set<std::string>> free;  // keys of changed annotations
  std::string why;

  void add(Object x, Object y, const std::set<std::string> *except = nullptr) { todo_.push_back({x, y, except, false}); }
  void run(QPDF &p, QPDF &q) {
    add(p.getRoot(), q.getRoot());
    add(p.getTrailer().getKey("/Info"), q.getTrailer().getKey("/Info"));
    while (!todo_.empty() && why.empty()) {
      const Task t = todo_.back();
      todo_.pop_back();
      step(t);
    }
  }

 private:
  struct Task {
    Object x, y;
    const std::set<std::string> *except;
    bool isNumbers;
  };
  void step(const Task &t) {
    Object x = t.x, y = t.y;
    if (a.has(x)) x = Object::newNull();
    if (b.has(y)) y = Object::newNull();
    const QPDFObjGen id = x.isIndirect() ? x.getObjGen() : QPDFObjGen();
    if (x.isIndirect() && y.isIndirect() && !seen_.emplace(id, y.getObjGen()).second) return;
    if (x.getTypeCode() != y.getTypeCode()) {
      why = "an object changed its type";
    } else if (x.isStream()) {
      // qpdf drops the filter of a stream that has no data; nothing is lost.
      const bool isEmpty = x.getRawStreamData()->getSize() == 0;
      static const std::set<std::string> length{"/Length"}, all{"/Length", "/Filter", "/DecodeParms"};
      dictionary(x.getDict(), y.getDict(), &length, isEmpty ? &all : nullptr, nullptr);
      if (!sameData(x, y)) why = "a data stream changed";
    } else if (x.isDictionary()) {
      auto keys = free.find(id);
      auto list = lists.find(id);
      dictionary(x, y, t.except, keys == free.end() ? nullptr : &keys->second, list == lists.end() ? nullptr : &list->second);
    } else if (x.isArray()) {
      auto p = x.getArrayAsVector(), q = y.getArrayAsVector();
      // What is gone is either null or not in the list any more.
      bool isAligned = p.size() == q.size();
      for (size_t i = 0; isAligned && i < p.size(); i++) isAligned = (a.has(p[i]) || Object(p[i]).isNull()) == (b.has(q[i]) || Object(q[i]).isNull());
      if (!isAligned || t.isNumbers) p = a.rest(p, t.isNumbers), q = b.rest(q, t.isNumbers);
      if (p.size() != q.size()) why = "a list changed";
      for (size_t i = 0; i < p.size() && why.empty(); i++) add(p[i], q[i]);
    } else if (x.isString()) {
      if (x.getStringValue() != y.getStringValue()) why = "a text changed";
    } else if (x.unparseResolved() != y.unparseResolved()) {
      why = "a value changed";
    }
  }
  void dictionary(Object x, Object y, const std::set<std::string> *except, const std::set<std::string> *also, const std::function<void(Object, Object)> *list) {
    std::set<std::string> keys = x.getKeys();
    for (auto &k : y.getKeys()) keys.insert(k);
    for (auto &k : keys) {
      if ((except && except->count(k)) || (also && also->count(k))) continue;
      if (list && k == "/Annots") (*list)(x.getKey(k), y.getKey(k));
      else todo_.push_back({x.getKey(k), y.getKey(k), nullptr, k == "/Nums"});
    }
  }
  std::vector<Task> todo_;
  std::set<std::pair<QPDFObjGen, QPDFObjGen>> seen_;
};

void sameMark(const Mark &is, const Mark &want) {
  if (is.kind != want.kind) wrong("a mark is of another kind");
  if (is.points.size() != want.points.size() || is.lengths != want.lengths) wrong("a mark has other points");
  constexpr double kNear = 0.02;
  for (size_t i = 0; i < is.points.size(); i++)
    if (!(distance(is.points[i], want.points[i]) <= kNear)) wrong("a mark is in another place");
  if (is.color != want.color && !(want.image)) wrong("a mark has another colour");
  if (std::fabs(is.opacity - want.opacity) > 0.0002) wrong("a mark has another opacity");
  const bool hasLine = want.kind != QC_MARK_HIGHLIGHT && want.kind != QC_MARK_NOTE && want.kind != QC_MARK_STAMP && want.kind != QC_MARK_OTHER;
  if (hasLine && std::fabs(is.width - want.width) > 0.002) wrong("a mark has another width");
  if (is.multiply != want.multiply) wrong("a mark is mixed with the page in another way");
  if (is.modified != std::floor(want.modified)) wrong("a mark has another date");
  auto plain = [](std::string s) {
    std::string out;
    for (size_t i = 0; i < s.size(); i++)
      if (s[i] != '\r') out += s[i];
      else if (i + 1 == s.size() || s[i + 1] != '\n') out += '\n';
    return out;
  };
  if (plain(is.text) != plain(want.text)) wrong("the text of a mark is different");
  if (plain(is.author) != plain(want.author)) wrong("the author of a mark is different");
}

// The same mark as PDFium reads it.
void sameInPdfium(const ViewMark &is, Object a, const Expected &e, const Matrix &toPage) {
  static const std::map<std::string, int> kinds = {
      {"/Text", FPDF_ANNOT_TEXT}, {"/FreeText", FPDF_ANNOT_FREETEXT}, {"/Line", FPDF_ANNOT_LINE}, {"/Square", FPDF_ANNOT_SQUARE}, {"/Circle", FPDF_ANNOT_CIRCLE},
      {"/Highlight", FPDF_ANNOT_HIGHLIGHT}, {"/Underline", FPDF_ANNOT_UNDERLINE}, {"/Squiggly", FPDF_ANNOT_SQUIGGLY}, {"/StrikeOut", FPDF_ANNOT_STRIKEOUT},
      {"/Stamp", FPDF_ANNOT_STAMP}, {"/Ink", FPDF_ANNOT_INK}};
  auto kind = kinds.find(a.getKey("/Subtype").getName());
  if (kind != kinds.end() && is.subtype != kind->second) wrong("PDFium reads another kind of mark");
  const Rect rect = *rectOf(a.getKey("/Rect"));
  auto near = [](double p, double q) { return std::fabs(p - q) <= 0.02 + 1e-6 * std::fabs(q); };
  if (!near(is.rect.x0, rect.x0) || !near(is.rect.y0, rect.y0) || !near(is.rect.x1, rect.x1) || !near(is.rect.y1, rect.y1)) wrong("PDFium reads another place for a mark");
  std::string text;
  for (char c : e.mark.text)
    if (c != '\r' && c != '\n') text += c;
  std::string seen;
  for (char c : is.text)
    if (c != '\r' && c != '\n') seen += c;
  if (seen != text && e.keys.count("/Contents") + (e.origin < 0) > 0) wrong("PDFium reads another text for a mark");
  if (e.look != Expected::Drawn) return;
  const auto &p = e.mark.points;
  auto at = [&](Point q, Point want) {
    const Point w = toPage.apply(want.x, want.y);
    return near(q.x, w.x) && near(q.y, w.y);
  };
  bool isRight = true;
  switch (e.mark.kind) {
    case QC_MARK_HIGHLIGHT: case QC_MARK_UNDERLINE: case QC_MARK_STRIKEOUT: case QC_MARK_SQUIGGLY:
      isRight = is.quads.size() * 4 == p.size();
      // Recoloured marks of other programs can have them in another order.
      for (size_t i = 0; isRight && i < is.quads.size(); i++)
        for (size_t k = 0; k < 4; k++) {
          bool found = false;
          for (size_t j = 0; j < 4; j++) found = found || at(is.quads[i][k], p[i * 4 + j]);
          isRight = isRight && (e.origin < 0 ? at(is.quads[i][k], p[i * 4 + (k < 2 ? k : 5 - k)]) : found);
        }
      break;
    case QC_MARK_INK: {
      size_t n = 0;
      isRight = is.strokes.size() == e.mark.lengths.size();
      for (size_t i = 0; isRight && i < is.strokes.size(); i++) {
        isRight = int(is.strokes[i].size()) == e.mark.lengths[i];
        for (size_t k = 0; isRight && k < is.strokes[i].size(); k++) isRight = at(is.strokes[i][k], p[n++]);
      }
      break;
    }
    case QC_MARK_LINE: case QC_MARK_ARROW:
      isRight = is.line.size() == 2 && ((at(is.line[0], p[0]) && at(is.line[1], p[1])) || (e.origin >= 0 && at(is.line[1], p[0]) && at(is.line[0], p[1])));
      break;
    default: break;
  }
  if (!isRight) wrong("PDFium reads other points for a mark");
}

bool sameRect(const Rect &a, const Rect &b) { return a.x0 == b.x0 && a.y0 == b.y0 && a.x1 == b.x1 && a.y1 == b.y1; }

}  // namespace

void checkMarks(const MarksCheck &in) {
  State &a = in.before, &b = in.after;
  if (a.pages != b.pages || b.view->pageCount() != a.view->pageCount()) wrong("the number of pages changed");
  if (!a.pdf->anyWarnings() && b.pdf->anyWarnings()) wrong("it isn't well-formed");
  if (a.encrypted != b.encrypted) wrong("its protection changed");
  const auto before = a.pdf->getAllPages(), after = b.pdf->getAllPages();

  Walk walk;
  walk.a.objects = in.gone;
  std::vector<Object> lost;
  for (auto &id : in.gone) lost.push_back(a.pdf->getObject(id));
  const Tags tags = tagsOf(*a.pdf, lost);
  walk.a.objects.insert(tags.lost.begin(), tags.lost.end());
  walk.a.numbers = tags.numbers;
  for (auto &p : in.pages) {
    walk.lists[before[size_t(p.page)].getObjGen()] = [&, page = &p](Object x, Object y) {
      const auto old = listOf(x), now = listOf(y);
      size_t k = 0;
      for (size_t i = 0; i < old.size(); i++) {
        if (page->gone.count(int(i))) continue;
        if (k >= now.size()) wrong("an annotation is missing");
        const Expected *e = nullptr;
        for (auto &m : page->marks)
          if (m.origin == int(i)) e = &m;
        walk.add(old[i], now[k++], e ? &e->keys : nullptr);
      }
      size_t added = 0;
      for (auto &m : page->marks) added += m.origin < 0;
      if (now.size() != k + added) wrong("the list of annotations has the wrong length");
    };
    const auto items = annotationsOf(before[size_t(p.page)]);
    for (auto &m : p.marks)
      if (m.origin >= 0 && Object(items[size_t(m.origin)]).isIndirect()) walk.free[Object(items[size_t(m.origin)]).getObjGen()] = m.keys;
  }
  for (auto &p : in.pages)
    for (auto &[id, w] : p.windows) walk.free[id] = w.keys;
  walk.run(*a.pdf, *b.pdf);
  if (!walk.why.empty()) wrong("something else than the marks changed, " + walk.why);

  if (in.changed) {
    const std::string &old = *a.bytes, &now = *b.bytes;
    if (now.size() <= old.size() || memcmp(old.data(), now.data(), old.size()) != 0) wrong("its signed part changed");
    const auto was = a.pdf->getXRefTable(), is = b.pdf->getXRefTable();
    for (auto &[id, entry] : was)
      if (auto found = is.find(id); found == is.end()) {
        if (!in.changed->count(id)) wrong("an object is missing");
      } else if (!in.changed->count(id) && (found->second.getType() != entry.getType() || (entry.getType() == 1 && found->second.getOffset() != entry.getOffset()))) {
        wrong("an object was written that didn't change");
      }
  }

  for (auto &p : in.pages) {
    Matrix toView;
    if (!pageGeometry(*b.pdf, p.page, toView)) wrong("a page is missing");
    const Matrix toPage = inverse(toView);
    const auto all = annotationsOn(after[size_t(p.page)]);
    const auto seen = b.view->marks(p.page);
    for (auto &e : p.marks) {
      const Annotation *found = nullptr;
      for (auto &o : all)
        if (o.id == e.mark.id) found = &o;
      if (!found) wrong("a mark is missing");
      sameMark(readMark(found->object, toView).mark, e.mark);
      if (size_t(found->index) >= seen.size()) wrong("PDFium doesn't find a mark");
      sameInPdfium(seen[size_t(found->index)], found->object, e, toPage);
      if (e.look == Expected::Kept && e.keys.count("/AP") && e.origin >= 0) {
        // Seen from elsewhere, but still the same picture.
        Object was = lookOf(annotationsOf(before[size_t(p.page)])[size_t(e.origin)]), is = lookOf(found->object);
        if (!was.isStream() || !is.isStream() || !sameData(was, is)) wrong("the picture of a stamp changed");
        Walk look;
        static const std::set<std::string> except{"/Matrix", "/Length"};
        look.add(was.getDict(), is.getDict(), &except);
        look.run(*a.pdf, *a.pdf);
        if (!look.why.empty()) wrong("the picture of a stamp changed");
      }
      in.out.marks_checked++;
    }
    // Everything else on the page, in the same order.
    const auto old = a.view->marks(p.page);
    const auto items = annotationsOf(before[size_t(p.page)]);
    size_t k = 0;
    for (size_t i = 0; i < old.size(); i++) {
      if (p.gone.count(int(i))) continue;
      if (k >= seen.size()) wrong("PDFium doesn't find an annotation");
      ViewMark x = old[i];
      const ViewMark &y = seen[k++];
      if (auto w = i < items.size() ? p.windows.find(items[i].getObjGen()) : p.windows.end(); w != p.windows.end()) {
        if (w->second.keys.count("/Contents")) x.text.clear();
        if (const auto &r = w->second.rect) {
          if (std::fabs(y.rect.x0 - r->x0) + std::fabs(y.rect.y0 - r->y0) + std::fabs(y.rect.x1 - r->x1) + std::fabs(y.rect.y1 - r->y1) > 0.05) wrong("the window of a mark is in another place");
          x.rect = y.rect;
        }
      }
      bool isOurs = false;
      for (auto &e : p.marks) isOurs = isOurs || e.origin == int(i);
      if (!isOurs && (x.subtype != y.subtype || x.flags != y.flags || x.text != y.text || !sameRect(x.rect, y.rect))) wrong("PDFium reads another annotation differently");
    }
  }
  for (auto &p : in.pages) checkPaint(in, p);
}

std::string differsBeyondMarks(State &a, State &b, bool fields) {
  Walk walk;
  if (fields) {
    // What filling in a form changes. The form itself is reached only through its fields.
    walk.free[a.pdf->getRoot().getObjGen()] = {"/AcroForm", "/Perms"};
    auto free = [&](Object o) { walk.free[o.getObjGen()] = {"/V", "/I", "/RV", "/AS", "/AP"}; };
    for (auto &page : a.pdf->getAllPages())
      for (Object o : annotationsOf(page))
        if (isDict(o) && o.getKey("/Subtype").isNameAndEquals("/Widget"))
          for (int depth = 0; depth < 50 && isDict(o) && o.isIndirect(); depth++, o = o.getKey("/Parent")) free(o);
  }
  const auto p = a.pdf->getAllPages(), q = b.pdf->getAllPages();
  if (p.size() != q.size()) return "the number of pages changed";
  auto isFree = [](Object o) { return isDict(o) && (isMark(o) || o.getKey("/Subtype").isNameAndEquals("/Popup")); };
  auto collect = [&](QPDF &pdf, const std::vector<Object> &pages, Lost &lost) {
    std::vector<Object> marks;
    for (auto &page : pages)
      for (auto &o : annotationsOf(page))
        if (isFree(o)) marks.push_back(o);
    for (auto &o : marks)
      if (o.isIndirect()) lost.objects.insert(o.getObjGen());
    const Tags tags = tagsOf(pdf, marks);
    lost.objects.insert(tags.lost.begin(), tags.lost.end());
    lost.numbers = tags.numbers;
  };
  collect(*a.pdf, p, walk.a);
  collect(*b.pdf, q, walk.b);
  for (auto &page : p)
    walk.lists[page.getObjGen()] = [&](Object x, Object y) {
      std::vector<Object> u, v;
      for (auto &o : listOf(x))
        if (!isFree(o)) u.push_back(o);
      for (auto &o : listOf(y))
        if (!isFree(o)) v.push_back(o);
      if (u.size() != v.size()) walk.why = "a link or a field changed";
      else
        for (size_t i = 0; i < u.size(); i++) walk.add(u[i], v[i]);
    };
  walk.run(*a.pdf, *b.pdf);
  return walk.why;
}

}  // namespace qc
