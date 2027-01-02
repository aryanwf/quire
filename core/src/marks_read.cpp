// Reads the annotations of a page, whoever made them.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <deque>

#include "marks.h"
#include "pages.h"

namespace qc {

namespace {

constexpr size_t kMostNumbers = 400000;

bool isNamed(Object o, std::initializer_list<const char *> names) {
  return o.isName() && std::any_of(names.begin(), names.end(), [&](const char *n) { return o.getName() == n; });
}

// Only what the dictionary itself says: what it refers to can be numbered anew, and belongs to others too.
void digest(Object o, uint64_t &h, int depth) {
  auto add = [&](std::string_view s) {
    for (unsigned char c : s) h = (h ^ c) * 0x100000001B3ull;
    h = (h ^ 0x1F) * 0x100000001B3ull;
  };
  if (depth > 8) return add("deep");
  if (o.isIndirect() && (o.isDictionary() || o.isStream())) return add("other");
  if (o.isDictionary()) {
    add("<<");
    for (auto &[key, v] : o.getDictAsMap()) {
      if (depth == 0 && (key == "/P" || key == "/Popup" || key == "/IRT" || key == "/Parent" || key == "/AP" || key == "/StructParent")) continue;
      add(key);
      digest(v, h, depth + 1);
    }
    add(">>");
  } else if (o.isArray()) {
    add("[");
    const int n = o.getArrayNItems();
    for (int i = 0; i < n && i < 1000; i++) digest(o.getArrayItem(i), h, depth + 1);
    add(std::to_string(n));
  } else if (o.isString()) {
    add(o.getStringValue());
  } else {
    add(o.unparseResolved());
  }
}

uint32_t colorOf(Object c) {
  const auto v = numbersIn(c);
  auto byte = [](double x) { return uint32_t(std::lround(std::clamp(x, 0.0, 1.0) * 255)); };
  double r = 0, g = 0, b = 0;
  if (v.size() == 1) r = g = b = v[0];
  if (v.size() == 3) r = v[0], g = v[1], b = v[2];
  if (v.size() == 4) r = (1 - v[0]) * (1 - v[3]), g = (1 - v[1]) * (1 - v[3]), b = (1 - v[2]) * (1 - v[3]);
  return byte(r) << 24 | byte(g) << 16 | byte(b) << 8;
}

std::string textOf(Object o) {
  if (!o.isString()) return "";
  const std::string s = o.getUTF8Value();
  std::string out;
  for (size_t i = 0; i < s.size(); i++) {
    if (s[i] == '\r') {
      out += '\n';
      if (i + 1 < s.size() && s[i + 1] == '\n') i++;
    } else if (s[i] != '\0') {
      out += s[i];
    }
  }
  std::u32string letters;
  return fromUtf8(out, letters) ? out : "";
}

// "D:20240131235959+01'00'", and shorter.
double timeOf(Object o) {
  if (!o.isString()) return 0;
  const std::string s = o.getStringValue();
  size_t at = s.compare(0, 2, "D:") == 0 ? 2 : 0;
  auto digits = [&](int n, long long otherwise) {
    long long v = 0;
    for (int i = 0; i < n; i++)
      if (at + size_t(i) >= s.size() || s[at + size_t(i)] < '0' || s[at + size_t(i)] > '9') return otherwise;
      else v = v * 10 + (s[at + size_t(i)] - '0');
    at += size_t(n);
    return v;
  };
  const long long y = digits(4, -1), m = digits(2, 1), d = digits(2, 1), h = digits(2, 0), min = digits(2, 0), sec = digits(2, 0);
  if (y < 1970 || m < 1 || m > 12 || d < 1 || d > 31 || h > 23 || min > 59 || sec > 60) return 0;
  const long long a = y - (m <= 2), era = a / 400, yoe = a - era * 400, doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1;
  double t = double((era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468) * 86400 + h * 3600 + min * 60 + sec);
  if (at < s.size() && (s[at] == '+' || s[at] == '-')) {
    const int sign = s[at++] == '-' ? 1 : -1;
    const long long oh = digits(2, 0);
    if (at < s.size() && s[at] == '\'') at++;
    t += sign * double(oh * 3600 + digits(2, 0) * 60);
  }
  return std::max(t, 0.0);
}

// Four corners as a reader of the text sees them: top left, top right, bottom right, bottom left.
void orderCorners(const double *v, const Matrix &toView, std::vector<Point> &out) {
  Point q[4];
  for (int i = 0; i < 4; i++) q[i] = {v[2 * i], v[2 * i + 1]};
  const double along = (q[1].x - q[0].x) * (q[3].x - q[2].x) + (q[1].y - q[0].y) * (q[3].y - q[2].y);
  // Row by row, as all programs write it, or around, as the standard says.
  Point first = q[2], second = q[3];
  if (along < 0) std::swap(first, second);
  auto side = [&](Point p) { return (q[1].x - q[0].x) * (p.y - q[0].y) - (q[1].y - q[0].y) * (p.x - q[0].x); };
  Point all[4] = {q[0], q[1], second, first};
  if (side(first) > 0) std::swap(all[0], all[3]), std::swap(all[1], all[2]);  // it starts at the bottom
  for (auto &p : all) out.push_back(toView.apply(p.x, p.y));
}

double lineWidth(Object a, bool &isPlain) {
  Object style = get(a, "/BS"), border = get(a, "/Border");
  if (isDict(style)) {
    Object s = style.getKey("/S"), w = style.getKey("/W");
    isPlain = isPlain && (!s.isName() || s.getName() == "/S");
    return w.isNumber() ? w.getNumericValue() : 1;
  }
  if (!border.isArray() || border.getArrayNItems() < 3) return 1;
  if (border.getArrayNItems() > 3 && border.getArrayItem(3).isArray() && border.getArrayItem(3).getArrayNItems() > 0) isPlain = false;
  for (int i : {0, 1})
    if (Object r = border.getArrayItem(i); r.isNumber() && r.getNumericValue() != 0) isPlain = false;
  return border.getArrayItem(2).isNumber() ? border.getArrayItem(2).getNumericValue() : 1;
}

}  // namespace

std::vector<double> numbersIn(Object array) {
  std::vector<double> out;
  if (!isArray(array) || size_t(array.getArrayNItems()) > kMostNumbers) return out;
  for (auto &v : array.getArrayAsVector()) {
    const double n = v.isNumber() ? v.getNumericValue() : NAN;
    if (!(std::fabs(n) < 1e7)) return {};
    out.push_back(n);
  }
  return out;
}

std::optional<Rect> rectOf(Object array) {
  const auto v = numbersIn(array);
  if (v.size() != 4) return {};
  return Rect{std::min(v[0], v[2]), std::min(v[1], v[3]), std::max(v[0], v[2]), std::max(v[1], v[3])};
}

bool isHiddenLayer(Object root, Object layer) {
  if (!isDict(layer)) return false;
  Object all = get(root, "/OCProperties"), view = get(all, "/D");
  auto has = [&](const char *list, Object o) {
    for (auto &x : listOf(get(view, list)))
      if (o.isIndirect() && x.getObjGen() == o.getObjGen()) return true;
    return false;
  };
  auto isOff = [&](Object o) { return get(view, "/BaseState").isNameAndEquals("/OFF") ? !has("/ON", o) : has("/OFF", o); };
  if (!layer.getKey("/Type").isNameAndEquals("/OCMD")) return isOff(layer);
  // Shown if one of its layers is, unless it says otherwise, which is rare.
  const auto members = listOf(layer.getKey("/OCGs"));
  return !members.empty() && std::all_of(members.begin(), members.end(), [&](const Object &o) { return isDict(o) && isOff(o); });
}

Object lookOf(Object a) {
  Object normal = get(get(a, "/AP"), "/N");
  if (normal.isDictionary()) {
    Object state = get(a, "/AS");
    normal = state.isName() ? normal.getKey(state.getName()) : Object::newNull();
  }
  return normal.isStream() ? normal : Object::newNull();
}

std::optional<Matrix> placeOfLook(Object look, const Rect &rect) {
  auto box = rectOf(get(look, "/BBox"));
  if (!box || box->empty() || rect.empty()) return {};
  Matrix m;
  if (auto v = numbersIn(get(look, "/Matrix")); v.size() == 6) m = {v[0], v[1], v[2], v[3], v[4], v[5]};
  Rect moved;
  for (double x : {box->x0, box->x1})
    for (double y : {box->y0, box->y1}) moved.add(m.apply(x, y));
  const double w = moved.x1 - moved.x0, h = moved.y1 - moved.y0;
  if (!(w > 1e-6 && h > 1e-6)) return {};
  const double sx = (rect.x1 - rect.x0) / w, sy = (rect.y1 - rect.y0) / h;
  return m * Matrix{sx, 0, 0, sy, rect.x0 - moved.x0 * sx, rect.y0 - moved.y0 * sy};
}

std::set<std::string> blendModes(Object look) {
  std::set<std::string> out;
  std::set<QPDFObjGen> seen;
  std::vector<std::pair<Object, int>> todo{{look, 0}};
  while (!todo.empty() && seen.size() < 1000) {
    auto [o, depth] = todo.back();
    todo.pop_back();
    if (!o.isStream() || depth > 8 || !seen.insert(o.getObjGen()).second) continue;
    Object resources = get(o, "/Resources");
    if (Object states = get(resources, "/ExtGState"); isDict(states))
      for (auto &[name, state] : states.getDictAsMap())
        for (auto &mode : listOf(get(state, "/BM")))
          if (mode.isName()) out.insert(mode.getName());
    if (Object forms = get(resources, "/XObject"); isDict(forms))
      for (auto &[name, form] : forms.getDictAsMap())
        if (get(form, "/Subtype").isNameAndEquals("/Form")) todo.emplace_back(form, depth + 1);
  }
  return out;
}

// ---- Which is which --------------------------------------------------------

uint64_t hashOf(Object a) {
  uint64_t h = 0xCBF29CE484222325ull;
  digest(a, h, 0);
  return h;
}

std::vector<Annotation> annotationsOn(Object page) {
  std::vector<Annotation> out;
  std::set<QPDFObjGen> seen;
  Object list = get(page, "/Annots");
  if (!list.isArray()) return out;
  int index = -1;
  for (auto &o : list.getArrayAsVector()) {
    index++;
    if (!isDict(o) || !o.getKey("/Subtype").isName() || isNamed(o.getKey("/Type"), {"/Page", "/Pages", "/Catalog"})) continue;
    if (o.isIndirect() && !seen.insert(o.getObjGen()).second) continue;
    Annotation a;
    a.index = index;
    a.object = o;
    a.hash = hashOf(o);
    out.push_back(std::move(a));
  }
  nameThem(out);
  return out;
}

void nameThem(std::vector<Annotation> &all) {
  // Of several with one name, the first keeps it. Then the others don't change theirs when one of them does.
  std::set<std::string> taken;
  for (auto &a : all) {
    a.id = textOf(a.object.getKey("/NM"));
    if (!a.id.empty() && !taken.insert(a.id).second) a.id.clear();
  }
  std::map<uint64_t, int> ordinals;
  for (auto &a : all) {
    if (!a.id.empty()) continue;
    char base[24];
    snprintf(base, sizeof base, "q%016llx", (unsigned long long)(a.hash));
    do a.id = std::string(base) + "-" + std::to_string(ordinals[a.hash]++);
    while (!taken.insert(a.id).second);
  }
}

bool isMark(Object a) { return get(a, "/Subtype").isName() && !isNamed(get(a, "/Subtype"), {"/Link", "/Widget", "/Popup"}); }

std::set<QPDFObjGen> answersTo(const std::vector<Annotation> &all, const std::set<QPDFObjGen> &objects, bool onlyOnes) {
  std::multimap<QPDFObjGen, Object> answers;
  for (auto &a : all)
    if (Object to = a.object.getKey("/IRT"); isDict(to) && to.isIndirect() && a.object.isIndirect() && isMark(a.object)) {
      // What belongs to a group isn't an answer, and neither is a state such as "accepted".
      if (onlyOnes && (a.object.getKey("/RT").isNameAndEquals("/Group") || a.object.hasKey("/State"))) continue;
      answers.emplace(to.getObjGen(), a.object);
    }
  std::set<QPDFObjGen> out;
  std::deque<QPDFObjGen> todo(objects.begin(), objects.end());
  while (!todo.empty()) {
    auto [first, last] = answers.equal_range(todo.front());
    todo.pop_front();
    for (; first != last; ++first)
      if (const QPDFObjGen id = first->second.getObjGen(); !objects.count(id) && out.insert(id).second) todo.push_back(id);
  }
  return out;
}

// ---- What it is ------------------------------------------------------------

Seen readMark(Object a, const Matrix &toView) {
  Seen s;
  Mark &m = s.mark;
  const std::string subtype = a.getKey("/Subtype").getName();
  s.subtype = subtype.substr(1);
  const auto rect = rectOf(a.getKey("/Rect"));
  const long long flags = a.getKey("/F").isInteger() ? a.getKey("/F").getIntValue() : 0;
  constexpr int kHidden = 2, kNoView = 32, kReadOnly = 64, kLocked = 128, kLockedContents = 512;
  s.isListed = isMark(a) && rect && !(flags & (kHidden | kNoView));
  s.isReply = isDict(a.getKey("/IRT"));
  if (!rect) return s;
  for (double x : {rect->x0, rect->x1})
    for (double y : {rect->y0, rect->y1}) s.bounds.add(toView.apply(x, y));

  m.text = textOf(a.getKey("/Contents"));
  m.author = textOf(a.getKey("/T"));
  m.modified = timeOf(a.getKey("/M"));
  m.color = colorOf(a.getKey("/C"));
  if (Object o = a.getKey("/CA"); o.isNumber()) m.opacity = std::clamp(o.getNumericValue(), 0.0, 1.0);
  Object look = lookOf(a);
  m.multiply = subtype == "/Highlight" || a.getKey("/BM").isNameAndEquals("/Multiply") || blendModes(look).count("/Multiply") > 0;

  bool isPlain = true;
  m.width = lineWidth(a, isPlain);
  isPlain = isPlain && m.width > 0;
  auto place = [&](double x, double y) { m.points.push_back(toView.apply(x, y)); };
  if (subtype == "/Highlight" || subtype == "/Underline" || subtype == "/StrikeOut" || subtype == "/Squiggly") {
    const auto v = numbersIn(a.getKey("/QuadPoints"));
    for (size_t i = 0; i + 7 < v.size(); i += 8) orderCorners(&v[i], toView, m.points);
    if (!m.points.empty()) {
      m.kind = subtype == "/Highlight" ? QC_MARK_HIGHLIGHT : subtype == "/Underline" ? QC_MARK_UNDERLINE : subtype == "/StrikeOut" ? QC_MARK_STRIKEOUT : QC_MARK_SQUIGGLY;
      if (!isDict(a.getKey("/BS"))) m.width = usualWidth(m);
      if (m.kind == QC_MARK_HIGHLIGHT) m.width = 0;
    }
  } else if (subtype == "/Ink") {
    size_t total = 0;
    bool isWhole = isPlain && isArray(a.getKey("/InkList"));
    if (isWhole)
      for (auto &stroke : a.getKey("/InkList").getArrayAsVector()) {
        const auto v = numbersIn(stroke);
        isWhole = isWhole && v.size() >= 2 && v.size() % 2 == 0 && (total += v.size()) <= kMostNumbers;
        if (!isWhole) break;
        for (size_t i = 0; i < v.size(); i += 2) place(v[i], v[i + 1]);
        m.lengths.push_back(int(v.size() / 2));
      }
    if (isWhole && !m.points.empty()) m.kind = QC_MARK_INK;
    else m.lengths.clear();
  } else if (subtype == "/Line") {
    const auto v = numbersIn(a.getKey("/L"));
    Object ends = a.getKey("/LE");
    auto end = [&](int i) {
      Object o = ends.isArray() && i < ends.getArrayNItems() ? ends.getArrayItem(i) : Object::newNull();
      return o.isName() ? o.getName() : std::string("/None");
    };
    const std::string from = end(0), to = end(1);
    Object caption = a.getKey("/Cap"), leader = a.getKey("/LL");
    isPlain = isPlain && !(caption.isBool() && caption.getBoolValue()) && !(leader.isNumber() && leader.getNumericValue() != 0);
    const bool isForward = from == "/None" && to == "/OpenArrow", isBackward = from == "/OpenArrow" && to == "/None";
    if (v.size() == 4 && isPlain && (isForward || isBackward || (from == "/None" && to == "/None"))) {
      m.kind = isForward || isBackward ? QC_MARK_ARROW : QC_MARK_LINE;
      place(v[isBackward ? 2 : 0], v[isBackward ? 3 : 1]);
      place(v[isBackward ? 0 : 2], v[isBackward ? 1 : 3]);
    }
  } else if (subtype == "/Square" || subtype == "/Circle") {
    Object inside = a.getKey("/IC");
    isPlain = isPlain && !(isArray(inside) && inside.getArrayNItems() > 0) && !get(a.getKey("/BE"), "/S").isNameAndEquals("/C");
    Rect r = *rect;
    if (const auto d = numbersIn(a.getKey("/RD")); d.size() == 4) r = {r.x0 + d[0], r.y0 + d[1], r.x1 - d[2], r.y1 - d[3]};
    else r = r.grown(-m.width / 2);
    if (isPlain && r.x1 >= r.x0 && r.y1 >= r.y0) {
      m.kind = subtype == "/Square" ? QC_MARK_RECTANGLE : QC_MARK_ELLIPSE;
      Rect seen;
      seen.add(toView.apply(r.x0, r.y0));
      seen.add(toView.apply(r.x1, r.y1));
      m.points = {{seen.x0, seen.y0}, {seen.x1, seen.y1}};
    }
  } else if (subtype == "/Text") {
    m.kind = QC_MARK_NOTE;
    m.points = {{s.bounds.x0, s.bounds.y0}};
  } else if (subtype == "/Stamp") {
    if (auto at = placeOfLook(look, *rect)) {
      const Rect box = *rectOf(get(look, "/BBox"));
      for (Point p : {Point{box.x0, box.y1}, Point{box.x1, box.y1}, Point{box.x1, box.y0}, Point{box.x0, box.y0}}) {
        const Point q = at->apply(p.x, p.y);
        place(q.x, q.y);
      }
      m.kind = QC_MARK_STAMP;
    }
  }
  if (m.kind == QC_MARK_OTHER) m.points = {{s.bounds.x0, s.bounds.y0}, {s.bounds.x1, s.bounds.y1}};

  const Object name = a.getKey("/Subtype");
  const bool isKnown = m.kind != QC_MARK_OTHER;
  const bool isMarkup = isKnown || isNamed(name, {"/FreeText", "/Line", "/Square", "/Circle", "/Polygon", "/PolyLine", "/Highlight", "/Underline", "/Squiggly", "/StrikeOut",
                                                 "/Caret", "/Stamp", "/Ink", "/FileAttachment", "/Sound", "/Redact"});
  const bool isFree = s.isListed && isMarkup && !(flags & (kReadOnly | kLocked));
  s.canMove = s.canDelete = isFree;
  s.canResize = isFree && m.kind != QC_MARK_NOTE && !isNamed(name, {"/FileAttachment", "/Sound"}) && !rect->empty();
  s.canRecolor = isFree && isKnown && m.kind != QC_MARK_STAMP;
  s.canWrite = isFree && !(flags & kLockedContents) && subtype != "/FreeText";
  return s;
}

}  // namespace qc
