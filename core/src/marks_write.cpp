// Turns marks into annotations that every PDF reader shows in the same way.
#include <cmath>
#include <cstdio>
#include <ctime>
#include <qpdf/Buffer.hh>

#include "fonts.h"
#include "marks.h"
#include "pages.h"

namespace qc {

namespace {

std::string digits(double v) { return formatNumber(v, 3); }

std::string content(const Path &path) {
  std::string out;
  static const char *const kOperators[] = {"m", "l", "c", "h"};
  for (auto &s : path) {
    for (int i = 0; i < pointsOf(s.verb); i++) out += digits(s.x[i]) + ' ' + digits(s.y[i]) + ' ';
    out += kOperators[s.verb];
    out += '\n';
  }
  return out;
}

std::string colorOperators(uint32_t color, bool lines) {
  std::string s = fillOperators(color);
  if (lines) s.replace(s.size() - 2, 2, "RG");
  return s + '\n';
}

std::string dateOf(double seconds) {
  const time_t t = time_t(seconds);
  tm parts{};
  gmtime_r(&t, &parts);
  char out[40];
  snprintf(out, sizeof out, "D:%04d%02d%02d%02d%02d%02dZ", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec);
  return out;
}

Object name(const char *n) { return Object::newName(n); }

Object rectangle(const Rect &r) { return numbers({r.x0, r.y0, r.x1, r.y1}); }

Object newForm(QPDF &pdf, const std::string &data, const Rect &box, Object resources) {
  Object form = newStream(pdf, data), dict = form.getDict();
  dict.replaceKey("/Type", name("/XObject"));
  dict.replaceKey("/Subtype", name("/Form"));
  dict.replaceKey("/BBox", rectangle(box));
  dict.replaceKey("/Resources", resources);
  return form;
}

// `data` in a box of its own. One state says how everything in it is laid over the page.
Object newLook(QPDF &pdf, std::string data, const Rect &box, const Matrix &m, const Mark &mark, Object resources) {
  if (mark.multiply && mark.kind != QC_MARK_HIGHLIGHT) {
    // As a group, in which an invisible rectangle comes first. PDFium mixes things with the page only within a box that
    // it takes from their points, and it forgets the width of curved lines. The state is set outside the group: inside,
    // the colours couldn't mix with those of the page.
    resources.replaceKey("/ExtGState", Object::newDictionary({{"/N", Object::newDictionary({{"/Type", name("/ExtGState")}, {"/CA", Object::newInteger(0)}, {"/ca", Object::newInteger(0)}})}}));
    data = "q /N gs " + digits(box.x0) + ' ' + digits(box.y0) + ' ' + digits(box.x1 - box.x0) + ' ' + digits(box.y1 - box.y0) + " re f Q\n" + data;
    Object group = newForm(pdf, data, box, resources);
    group.getDict().replaceKey("/Group", Object::newDictionary({{"/Type", name("/Group")}, {"/S", name("/Transparency")}, {"/CS", name("/DeviceRGB")}}));
    resources = Object::newDictionary({{"/XObject", Object::newDictionary({{"/X", group}})}});
    data = "/X Do\n";
  }
  Object opacity = Object::newReal(formatNumber(mark.opacity, 4));
  resources.replaceKey("/ExtGState", Object::newDictionary({{"/G", Object::newDictionary({{"/Type", name("/ExtGState")},
                                                                                         {"/CA", opacity},
                                                                                         {"/ca", opacity},
                                                                                         {"/AIS", Object::newBool(false)},
                                                                                         {"/BM", name(mark.multiply ? "/Multiply" : "/Normal")}})}}));
  Object look = newForm(pdf, "/G gs\n" + data, box, resources);
  std::vector<Object> matrix;
  for (double v : {m.a, m.b, m.c, m.d, m.e, m.f}) matrix.push_back(Object::newReal(formatNumber(v, 7)));
  if (m.a != 1 || m.b != 0 || m.c != 0 || m.d != 1 || m.e != 0 || m.f != 0) look.getDict().replaceKey("/Matrix", Object::newArray(matrix));
  return look;
}

Object newPicture(QPDF &pdf, const Mark &m) {
  const Picture p = examinePicture(m);
  Object image;
  auto finish = [&](Object o, const char *space) {
    Object d = o.getDict();
    d.replaceKey("/Type", name("/XObject"));
    d.replaceKey("/Subtype", name("/Image"));
    d.replaceKey("/Width", Object::newInteger(p.width));
    d.replaceKey("/Height", Object::newInteger(p.height));
    d.replaceKey("/ColorSpace", name(space));
    d.replaceKey("/BitsPerComponent", Object::newInteger(8));
    d.replaceKey("/Interpolate", Object::newBool(true));
  };
  if (p.isJpeg) {
    image = pdf.newStream(bareJpeg(m));
    image.getDict().replaceKey("/Filter", name("/DCTDecode"));
    finish(image, p.isGray ? "/DeviceGray" : "/DeviceRGB");
    return image;
  }
  const size_t n = size_t(p.width) * size_t(p.height);
  std::string colors(n * 3, '\0'), opacity(n, '\0');
  bool isSolid = true;
  for (size_t i = 0; i < n; i++) {
    const uint8_t *s = m.image + i * 4;
    for (size_t c = 0; c < 3; c++) colors[i * 3 + c] = char(s[c]);
    opacity[i] = char(s[3]);
    isSolid &= s[3] == 255;
  }
  image = newStream(pdf, colors);
  finish(image, "/DeviceRGB");
  if (!isSolid) {
    Object mask = newStream(pdf, opacity);
    finish(mask, "/DeviceGray");
    image.getDict().replaceKey("/SMask", mask);
  }
  return image;
}

void writeStamp(QPDF &pdf, Object a, const Mark &m, const Matrix &toPage) {
  const double w = distance(m.points[0], m.points[1]), h = distance(m.points[0], m.points[3]);
  // The look has its corner at the bottom left and is as large as the stamp, in points.
  const std::vector<Point> &p = m.points;
  const Matrix place = Matrix{1, 0, 0, -1, 0, h} * stampMatrix(p, w, h) * toPage;
  Rect box;
  for (auto &q : p) box.add(toPage.apply(q.x, q.y));
  Object look, old = lookOf(a);
  if (m.image) {
    Object resources = Object::newDictionary({{"/XObject", Object::newDictionary({{"/Im", newPicture(pdf, m)}})}});
    look = newLook(pdf, "q " + digits(w) + " 0 0 " + digits(h) + " 0 0 cm /Im Do Q\n", {0, 0, w, h}, place, m, resources);
  } else if (!m.steps.empty()) {
    Path path = m.steps;
    transform(path, Matrix{w / m.boxWidth, 0, 0, -h / m.boxHeight, 0, h});
    look = newLook(pdf, colorOperators(m.color, false) + content(path) + "f\n", {0, 0, w, h}, place, m, Object::newDictionary());
  } else {
    // The same look, which others may share, seen from elsewhere.
    auto was = rectOf(get(old, "/BBox"));
    if (!was || was->empty()) throw MarksFailure{QC_ERR_REFUSED, "This stamp can't be changed."};
    auto data = old.getRawStreamData();
    look = pdf.newStream(std::string(reinterpret_cast<const char *>(data->getBuffer()), data->getSize()));
    look.replaceDict(old.getDict().shallowCopy());
    const Matrix fit = Matrix{1, 0, 0, 1, -was->x0, -was->y0} * Matrix{w / (was->x1 - was->x0), 0, 0, h / (was->y1 - was->y0), 0, 0} * place;
    std::vector<Object> matrix;
    for (double v : {fit.a, fit.b, fit.c, fit.d, fit.e, fit.f}) matrix.push_back(Object::newReal(formatNumber(v, 7)));
    look.getDict().replaceKey("/Matrix", Object::newArray(matrix));
  }
  a.replaceKey("/AP", Object::newDictionary({{"/N", look}}));
  a.removeKey("/AS");
  a.replaceKey("/Rect", rectangle(box));
}

}  // namespace

Object numbers(const std::vector<double> &values) {
  std::vector<Object> out;
  out.reserve(values.size());
  for (double v : values) out.push_back(Object::newReal(digits(v)));
  return Object::newArray(out);
}

void writeShape(Object a, const Mark &m, const Matrix &toPage) {
  auto at = [&](std::vector<double> &out, Point p) {
    const Point q = toPage.apply(p.x, p.y);
    out.push_back(q.x);
    out.push_back(q.y);
  };
  std::vector<double> v;
  switch (m.kind) {
    case QC_MARK_HIGHLIGHT: case QC_MARK_UNDERLINE: case QC_MARK_STRIKEOUT: case QC_MARK_SQUIGGLY:
      // Row by row, as every program writes and expects it.
      for (size_t i = 0; i + 3 < m.points.size(); i += 4)
        for (size_t k : {0, 1, 3, 2}) at(v, m.points[i + k]);
      a.replaceKey("/QuadPoints", numbers(v));
      break;
    case QC_MARK_INK: {
      std::vector<Object> strokes;
      size_t i = 0;
      for (int n : m.lengths) {
        v.clear();
        for (int k = 0; k < n; k++) at(v, m.points[i++]);
        strokes.push_back(numbers(v));
      }
      a.replaceKey("/InkList", Object::newArray(strokes));
      break;
    }
    case QC_MARK_LINE: case QC_MARK_ARROW:
      at(v, m.points[0]);
      at(v, m.points[1]);
      a.replaceKey("/L", numbers(v));
      if (m.kind == QC_MARK_ARROW) a.replaceKey("/LE", Object::newArray(std::vector<Object>{name("/None"), name("/OpenArrow")}));
      break;
    default: break;  // its rectangle says it all
  }
}

void writeLook(QPDF &pdf, Object a, const Mark &m, const Matrix &toPage) {
  if (m.kind == QC_MARK_STAMP) return writeStamp(pdf, a, m, toPage);
  Drawing d = drawForFile(m);
  std::string data = "1 J 1 j\n";
  for (auto &l : d.layers) {
    data += colorOperators(l.color, l.pen > 0);
    if (l.pen > 0) data += digits(l.pen) + " w\n";
    transform(l.path, toPage);
    data += content(l.path) + (l.pen > 0 ? "S\n" : "f\n");
  }
  constexpr double kMargin = 1;  // for smooth edges
  Rect box = d.box().grown(kMargin);
  if (m.kind == QC_MARK_NOTE) {
    const Point p = toPage.apply(m.points[0].x, m.points[0].y), q = toPage.apply(m.points[0].x + kNoteSize, m.points[0].y + kNoteSize);
    box = Rect();
    box.add(p);
    box.add(q);
    // Turned and sized by the page, like everything else. Programs don't agree on what these would do.
    constexpr long long kNoZoom = 8, kNoRotate = 16;
    if (Object f = a.getKey("/F"); f.isInteger()) a.replaceKey("/F", Object::newInteger(f.getIntValue() & ~(kNoZoom | kNoRotate)));
  }
  a.replaceKey("/Rect", rectangle(box));
  a.replaceKey("/AP", Object::newDictionary({{"/N", newLook(pdf, data, box, Matrix(), m, Object::newDictionary())}}));
  a.removeKey("/AS");
  if (m.kind == QC_MARK_RECTANGLE || m.kind == QC_MARK_ELLIPSE) a.replaceKey("/RD", numbers(std::vector<double>(4, m.width / 2 + kMargin)));
  const std::string color = fillOperators(m.color);
  a.replaceKey("/C", Object::parse("[" + color.substr(0, color.size() - 3) + "]"));
  a.replaceKey("/CA", Object::newReal(formatNumber(m.opacity, 4)));
  a.removeKey("/ca");
  if (m.kind != QC_MARK_HIGHLIGHT && m.kind != QC_MARK_NOTE) {
    a.replaceKey("/BS", Object::newDictionary({{"/Type", name("/Border")}, {"/W", Object::newReal(digits(m.width))}, {"/S", name("/S")}}));
    a.removeKey("/Border");
  }
}

void writeText(Object a, const Mark &m) {
  a.replaceKey("/Contents", Object::newUnicodeString(m.text));
  a.removeKey("/RC");  // the same with its styles
}

void writeTime(Object a, double modified) { a.replaceKey("/M", Object::newString(dateOf(modified))); }

Object newMark(QPDF &pdf, Object page, const Mark &m, const Matrix &toPage) {
  static const char *const kSubtypes[] = {"", "/Highlight", "/Underline", "/StrikeOut", "/Squiggly", "/Ink", "/Line", "/Line", "/Square", "/Circle", "/Text", "/Stamp"};
  Object a = Object::newDictionary({{"/Type", name("/Annot")}, {"/Subtype", name(kSubtypes[m.kind])}, {"/F", Object::newInteger(4)}});
  a.replaceKey("/NM", Object::newString(m.id));
  if (page.isIndirect()) a.replaceKey("/P", page);
  if (!m.author.empty()) a.replaceKey("/T", Object::newUnicodeString(m.author));
  if (!m.text.empty() || m.kind == QC_MARK_NOTE) writeText(a, m);
  if (m.modified > 0) {
    writeTime(a, m.modified);
    a.replaceKey("/CreationDate", Object::newString(dateOf(m.modified)));
  }
  if (m.kind == QC_MARK_NOTE) a.replaceKey("/Name", name("/Note"));
  if (m.kind == QC_MARK_ARROW) a.replaceKey("/IT", name("/LineArrow"));
  if (m.multiply) a.replaceKey("/BM", name("/Multiply"));
  writeShape(a, m, toPage);
  writeLook(pdf, a, m, toPage);
  if (m.kind == QC_MARK_STAMP) a.replaceKey("/CA", Object::newReal(formatNumber(m.opacity, 4)));
  if (m.kind == QC_MARK_STAMP && !m.steps.empty()) {
    const std::string color = fillOperators(m.color);
    a.replaceKey("/C", Object::parse("[" + color.substr(0, color.size() - 3) + "]"));
  }
  return pdf.makeIndirectObject(a);
}

// ---- Tags ------------------------------------------------------------------

namespace {

// The dictionary that holds a number in the list of parents, and its place in there.
std::pair<Object, int> findNumber(Object tree, long long n) {
  std::vector<Object> todo{tree};
  std::set<QPDFObjGen> seen;
  while (!todo.empty()) {
    Object node = todo.back();
    todo.pop_back();
    if (!isDict(node) || (node.isIndirect() && !seen.insert(node.getObjGen()).second)) continue;
    if (Object limits = node.getKey("/Limits"); limits.isArray() && limits.getArrayNItems() == 2 && limits.getArrayItem(0).isInteger() && limits.getArrayItem(1).isInteger())
      if (n < limits.getArrayItem(0).getIntValue() || n > limits.getArrayItem(1).getIntValue()) continue;
    if (Object list = node.getKey("/Nums"); list.isArray())
      for (int i = 0, count = list.getArrayNItems(); i + 1 < count; i += 2)
        if (Object key = list.getArrayItem(i); key.isInteger() && key.getIntValue() == n) return {node, i};
    if (Object kids = node.getKey("/Kids"); kids.isArray())
      for (auto &k : kids.getArrayAsVector())
        if (k.isIndirect() || seen.size() < 10000) todo.push_back(k);
  }
  return {Object::newNull(), 0};
}

bool isAbout(Object kid, const std::set<QPDFObjGen> &lost) {
  if (kid.isIndirect() && lost.count(kid.getObjGen())) return true;
  Object to = isDict(kid) ? kid.getKey("/Obj") : Object::newNull();
  return to.isIndirect() && lost.count(to.getObjGen());
}

}  // namespace

Tags tagsOf(QPDF &pdf, const std::vector<Object> &annotations) {
  Tags out;
  Object root = get(pdf.getRoot(), "/StructTreeRoot"), parents = get(root, "/ParentTree");
  std::set<QPDFObjGen> lost;
  std::vector<Object> todo;
  for (Object a : annotations) {
    if (a.isIndirect()) lost.insert(a.getObjGen());
    Object n = get(a, "/StructParent");
    if (!n.isInteger() || !isDict(parents)) continue;
    auto [node, i] = findNumber(parents, n.getIntValue());
    if (node.isNull()) continue;
    Object element = node.getKey("/Nums").getArrayItem(i + 1);
    // Another object's number, by mistake.
    bool isOurs = false;
    for (auto &k : listOf(get(element, "/K"))) isOurs = isOurs || isAbout(k, {a.getObjGen()});
    if (!isOurs || !element.isIndirect()) continue;
    out.numbers.insert(n.getIntValue());
    todo.push_back(element);
  }
  std::set<QPDFObjGen> seen;
  while (!todo.empty()) {
    Object e = todo.back();
    todo.pop_back();
    if (!isDict(e) || !e.isIndirect() || e.getObjGen() == root.getObjGen() || out.lost.count(e.getObjGen())) continue;
    bool any = false, all = true;
    for (auto &k : listOf(e.getKey("/K"))) isAbout(k, lost) ? any = true : all = false;
    if (!any) continue;
    out.shortened.insert(e.getObjGen());
    if (!all) continue;
    out.shortened.erase(e.getObjGen());
    out.lost.insert(e.getObjGen());
    lost.insert(e.getObjGen());
    todo.push_back(e.getKey("/P"));
  }
  // The root can lose one too.
  if (isDict(root) && root.isIndirect())
    for (auto &k : out.lost.empty() ? std::vector<Object>{} : listOf(root.getKey("/K")))
      if (isAbout(k, lost)) out.shortened.insert(root.getObjGen());
  return out;
}

std::set<QPDFObjGen> cutTags(QPDF &pdf, const std::vector<Object> &annotations) {
  const Tags tags = tagsOf(pdf, annotations);
  std::set<QPDFObjGen> changed = tags.lost, lost = tags.lost;
  for (auto &a : annotations)
    if (a.isIndirect()) lost.insert(a.getObjGen());
  for (auto &id : tags.shortened) {
    Object e = pdf.getObject(id), kids = e.getKey("/K");
    if (kids.isArray()) {
      std::vector<Object> rest;
      for (auto &k : kids.getArrayAsVector())
        if (!isAbout(k, lost)) rest.push_back(k);
      kids.setArrayFromVector(rest);
      if (kids.isIndirect()) changed.insert(kids.getObjGen());
    } else {
      e.removeKey("/K");
    }
    changed.insert(id);
  }
  Object root = get(pdf.getRoot(), "/StructTreeRoot"), parents = get(root, "/ParentTree");
  for (long long n : tags.numbers) {
    auto [node, i] = findNumber(parents, n);
    if (node.isNull()) continue;
    Object list = node.getKey("/Nums");
    list.eraseItem(i + 1);
    list.eraseItem(i);
    // Whatever holds it: the list itself, its node, or one above that isn't an object of its own.
    for (Object o : {list, node, parents, root, pdf.getRoot()})
      if (o.isIndirect()) {
        changed.insert(o.getObjGen());
        break;
      }
  }
  for (auto &id : tags.lost) pdf.replaceObject(id, Object::newNull());
  return changed;
}

}  // namespace qc
