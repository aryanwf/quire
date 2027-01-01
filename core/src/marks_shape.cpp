// The lines of every kind of mark. What the app shows while drawing and what the file gets both come from here.
#include <algorithm>
#include <cmath>
#include <cstring>

#include "marks.h"

namespace qc {

namespace {

constexpr double kFarthest = 1e6, kWidest = 500;  // points
constexpr int kMostPoints = 200000, kMostSteps = 100000, kMostPieces = 20000;

[[noreturn]] void nonsense(const char *why) { throw MarksFailure{QC_ERR_ARGUMENT, why}; }

bool isPlace(double v) { return std::fabs(v) <= kFarthest; }  // false for NaN

bool isTextMark(qc_mark_kind k) { return k == QC_MARK_HIGHLIGHT || k == QC_MARK_UNDERLINE || k == QC_MARK_STRIKEOUT || k == QC_MARK_SQUIGGLY; }

std::string readText(const char *s) {
  constexpr size_t kLongest = 1 << 20;
  if (!s) return "";
  const size_t n = strnlen(s, kLongest + 1);
  if (n > kLongest) nonsense("This text is too long.");
  std::string out(s, n);
  std::u32string letters;
  if (!fromUtf8(out, letters)) nonsense("This text isn't valid UTF-8.");
  return out;
}

double heightOf(const Point *q) { return (distance(q[0], q[3]) + distance(q[1], q[2])) / 2; }

// What is drawn for one piece of text that is underlined and so on.
void markPiece(const Mark &m, const Point *q, double pen, Path &out) {
  const Point tl = q[0], tr = q[1], br = q[2], bl = q[3];
  if (m.kind == QC_MARK_HIGHLIGHT) {
    // All in the same direction, so that pieces that overlap don't cancel each other out.
    const double area = (br.x - tl.x) * (bl.y - tr.y) - (bl.x - tr.x) * (br.y - tl.y);
    const Point all[] = {tl, area < 0 ? bl : tr, br, area < 0 ? tr : bl};
    out.push_back(moveTo(all[0]));
    for (int i = 1; i < 4; i++) out.push_back(lineTo(all[i]));
    out.push_back(closePath());
    return;
  }
  const double height = heightOf(q);
  double up = m.kind == QC_MARK_STRIKEOUT ? 0.4 : 0.07;
  if (m.kind != QC_MARK_STRIKEOUT && height > 0) up = std::min(0.5, std::max(up, pen / 2 / height));
  Point from = mix(bl, tl, up), to = mix(br, tr, up);
  const double length = distance(from, to);
  // The round ends stay within the text.
  if (length > pen) from = mix(from, to, pen / 2 / length), to = mix(to, from, pen / 2 / (length - pen / 2));
  out.push_back(moveTo(from));
  if (m.kind != QC_MARK_SQUIGGLY) {
    out.push_back(lineTo(length > 0.01 ? to : Point{from.x + 0.01, from.y}));
    return;
  }
  const double run = distance(from, to);
  const int waves = int(std::clamp(std::round(run / std::max(0.14 * height, 2 * pen)), 1.0, 2000.0));
  const double high = 4.0 / 3 * std::max(0.045 * height, 0.6 * pen);
  const Point step{(to.x - from.x) / waves, (to.y - from.y) / waves};
  const double k = height > 0 ? high / height : 0;
  const Point rise{(tl.x - bl.x) * k, (tl.y - bl.y) * k};
  for (int i = 0; i < waves; i++) {
    const double side = i % 2 ? -1 : 1;
    const Point a{from.x + step.x * i, from.y + step.y * i};
    out.push_back(curveTo({a.x + 0.37 * step.x + side * rise.x, a.y + 0.37 * step.y + side * rise.y},
                          {a.x + 0.63 * step.x + side * rise.x, a.y + 0.63 * step.y + side * rise.y}, {a.x + step.x, a.y + step.y}));
  }
}

// The middle of a frame that is narrower than its line. Programs leave it empty, because the inner edge of the line is
// inside out there.
void fillMiddle(Point a, Point b, double pen, Path &out) {
  const double w = std::fabs(b.x - a.x), h = std::fabs(b.y - a.y);
  if (std::min(w, h) > pen || std::max(w, h) < 0.01) return;
  const Point c = mix(a, b, 0.5);
  out.push_back(moveTo(w >= h ? Point{a.x, c.y} : Point{c.x, a.y}));
  out.push_back(lineTo(w >= h ? Point{b.x, c.y} : Point{c.x, b.y}));
}

// Whether a curve bends within less than half the width of its line.
bool isTight(Point a, Point b, Point c, Point d, double pen) {
  for (double t : {0.0, 0.25, 0.5, 0.75, 1.0}) {
    const double u = 1 - t;
    const Point v{3 * (u * u * (b.x - a.x) + 2 * u * t * (c.x - b.x) + t * t * (d.x - c.x)), 3 * (u * u * (b.y - a.y) + 2 * u * t * (c.y - b.y) + t * t * (d.y - c.y))};
    const Point w{6 * (u * (c.x - 2 * b.x + a.x) + t * (d.x - 2 * c.x + b.x)), 6 * (u * (c.y - 2 * b.y + a.y) + t * (d.y - 2 * c.y + b.y))};
    const double speed = std::hypot(v.x, v.y);
    if (std::fabs(v.x * w.y - v.y * w.x) * pen * 0.55 > speed * speed * speed) return true;
  }
  return false;
}

// There the inner edge of the line is inside out, and some programs leave gaps in it. So these parts become short lines
// of their own, whose round ends cover everything.
void openTight(Path &path, double pen) {
  Path out;
  Point start, at;
  bool isCut = false, needsMove = false;  // since the last MOVE
  for (auto &s : path) {
    if (s.verb == QC_INK_CLOSE) {
      if (!isCut) {
        out.push_back(s);
      } else if (distance(at, start) > 0.001) {
        if (needsMove) out.push_back(moveTo(at));
        out.push_back(lineTo(start));
      }
      at = start;
      continue;
    }
    const int last = pointsOf(s.verb) - 1;
    const Point end{s.x[last], s.y[last]};
    if (s.verb == QC_INK_MOVE) {
      start = end;
      isCut = needsMove = false;
      out.push_back(s);
    } else if (s.verb == QC_INK_CURVE && isTight(at, {s.x[0], s.y[0]}, {s.x[1], s.y[1]}, end, pen)) {
      bool isFirst = !needsMove && !out.empty() && out.back().verb == QC_INK_MOVE;
      flatten({moveTo(at), s}, std::max(0.004, pen * 0.003), false, [&](Point a, Point b) {
        if (distance(a, b) < 0.001) return;
        if (!isFirst) out.push_back(moveTo(a));
        isFirst = false;
        out.push_back(lineTo(b));
      });
      isCut = needsMove = true;
    } else {
      if (needsMove) out.push_back(moveTo(at));
      needsMove = false;
      out.push_back(s);
    }
    at = end;
  }
  path = std::move(out);
}

void arrowHead(Point from, Point to, double pen, Path &out) {
  const double length = distance(from, to);
  if (length <= 0) return;
  const double reach = std::min(5 + 3.2 * pen, std::max(0.7 * length, pen)), turn = 0.49;
  const Point back{(from.x - to.x) / length * reach, (from.y - to.y) / length * reach};
  auto side = [&](double a) {
    return Point{to.x + back.x * std::cos(a) - back.y * std::sin(a), to.y + back.x * std::sin(a) + back.y * std::cos(a)};
  };
  out.push_back(moveTo(side(turn)));
  out.push_back(lineTo(to));
  out.push_back(lineTo(side(-turn)));
}

uint32_t towards(uint32_t color, int goal, double share) {
  uint32_t out = 0;
  for (int shift : {24, 16, 8}) out |= uint32_t(std::lround((color >> shift & 255) * (1 - share) + goal * share)) << shift;
  return out;
}

// A sheet of paper with a folded corner and two lines on it.
Drawing drawNote(Point at, uint32_t color) {
  const double light = 0.3 * (color >> 24) + 0.59 * (color >> 16 & 255) + 0.11 * (color >> 8 & 255);
  const uint32_t ink = light > 90 ? towards(color, 0, 0.68) : towards(color, 255, 0.72);
  auto p = [&](double x, double y) { return Point{at.x + x, at.y + y}; };
  constexpr double l = 3, t = 2, r = 17, b = 18, fold = 4.5, round = 1.6, c = 0.45 * round;
  const Path sheet{moveTo(p(l + round, t)), lineTo(p(r - fold, t)), lineTo(p(r, t + fold)), lineTo(p(r, b - round)),
                   curveTo(p(r, b - c), p(r - c, b), p(r - round, b)), lineTo(p(l + round, b)), curveTo(p(l + c, b), p(l, b - c), p(l, b - round)),
                   lineTo(p(l, t + round)), curveTo(p(l, t + c), p(l + c, t), p(l + round, t)), closePath()};
  Path lines = sheet;
  for (const Path &more : {Path{moveTo(p(r - fold, t)), lineTo(p(r - fold, t + fold)), lineTo(p(r, t + fold))},
                           Path{moveTo(p(l + 3.2, 10.2)), lineTo(p(r - 3.2, 10.2))}, Path{moveTo(p(l + 3.2, 13.6)), lineTo(p(r - 5.6, 13.6))}})
    lines.insert(lines.end(), more.begin(), more.end());
  Drawing d;
  d.layers = {{sheet, 0, color}, {lines, 1, ink}};
  return d;
}

void checkPoints(const qc_mark &in, qc_mark_kind kind, Mark &out) {
  const int n = in.point_count;
  if (!in.points || n <= 0) nonsense("This mark has no points.");
  if (n > kMostPoints) nonsense("This mark has too many points.");
  for (int i = 0; i < n; i++) {
    if (!isPlace(in.points[i].x) || !isPlace(in.points[i].y)) nonsense("This mark has a point that is nowhere.");
    out.points.push_back({in.points[i].x, in.points[i].y});
  }
  const auto &p = out.points;
  auto expect = [&](int count) {
    if (n != count) nonsense("This mark has the wrong number of points.");
  };
  switch (kind) {
    case QC_MARK_HIGHLIGHT: case QC_MARK_UNDERLINE: case QC_MARK_STRIKEOUT: case QC_MARK_SQUIGGLY:
      if (n % 4) nonsense("This mark has the wrong number of points.");
      if (n / 4 > kMostPieces) nonsense("This mark has too many points.");
      for (int i = 0; i < n; i += 4)
        if (heightOf(&p[i]) < 0.01 || distance(p[i], p[i + 1]) + distance(p[i + 3], p[i + 2]) < 0.02) nonsense("This mark covers nothing.");
      break;
    case QC_MARK_INK: {
      if (!in.lengths || in.length_count <= 0 || in.length_count > kMostPieces) nonsense("The strokes of this mark aren't described.");
      long long sum = 0;
      for (int i = 0; i < in.length_count; i++) {
        if (in.lengths[i] <= 0 || in.lengths[i] > n) nonsense("The strokes of this mark aren't described.");
        sum += in.lengths[i];
      }
      if (sum != n) nonsense("The strokes of this mark aren't described.");
      out.lengths.assign(in.lengths, in.lengths + in.length_count);
      break;
    }
    case QC_MARK_LINE: case QC_MARK_ARROW: case QC_MARK_RECTANGLE: case QC_MARK_ELLIPSE:
      expect(2);
      if (distance(p[0], p[1]) < 0.01) nonsense("This mark covers nothing.");
      break;
    case QC_MARK_NOTE: expect(1); break;
    case QC_MARK_STAMP: {
      expect(4);
      const double w = distance(p[0], p[1]), h = distance(p[0], p[3]), area = (p[1].x - p[0].x) * (p[3].y - p[0].y) - (p[3].x - p[0].x) * (p[1].y - p[0].y);
      if (w < 0.1 || h < 0.1 || std::fabs(area) < 0.01 * w * h) nonsense("This mark covers nothing.");
      if (distance({p[1].x + p[3].x - p[0].x, p[1].y + p[3].y - p[0].y}, p[2]) > 0.001 * (w + h) + 0.01) nonsense("The corners of this mark don't fit together.");
      break;
    }
    case QC_MARK_OTHER:
      expect(2);
      if (std::fabs(p[0].x - p[1].x) < 0.1 || std::fabs(p[0].y - p[1].y) < 0.1) nonsense("This mark covers nothing.");
      break;
  }
}

void checkContent(const qc_mark &in, Mark &out) {
  const bool isShape = in.steps && in.step_count > 0, isPicture = in.image && in.image_size > 0;
  if (isShape == isPicture) nonsense("A stamp needs either a shape or a picture.");
  if (isPicture) {
    out.image = in.image;
    out.imageSize = in.image_size;
    out.imageWidth = in.image_width;
    out.imageHeight = in.image_height;
    return;
  }
  if (in.step_count > kMostSteps) nonsense("This shape has too many points.");
  if (!(in.box_width > 0 && in.box_width <= kFarthest && in.box_height > 0 && in.box_height <= kFarthest)) nonsense("The box of this shape has no size.");
  bool draws = false;
  for (int i = 0; i < in.step_count; i++) {
    const qc_ink_step &s = in.steps[i];
    if (const int verb = number(s.verb); verb < QC_INK_MOVE || verb > QC_INK_CLOSE) nonsense("This shape has an unknown step.");
    if (i == 0 && s.verb != QC_INK_MOVE) nonsense("This shape has no beginning.");
    draws |= s.verb == QC_INK_LINE || s.verb == QC_INK_CURVE;
    qc_ink_step clean{s.verb, {0, 0, 0}, {0, 0, 0}};
    for (int k = 0; k < pointsOf(s.verb); k++) {
      if (!isPlace(s.x[k]) || !isPlace(s.y[k])) nonsense("This shape has a point that is nowhere.");
      clean.x[k] = s.x[k], clean.y[k] = s.y[k];
    }
    out.steps.push_back(clean);
  }
  const Rect box = boxOf(out.steps);
  const double slackX = 0.002 * in.box_width, slackY = 0.002 * in.box_height;
  if (!draws || box.empty()) nonsense("This shape is empty.");
  if (box.x0 < -slackX || box.y0 < -slackY || box.x1 > in.box_width + slackX || box.y1 > in.box_height + slackY) nonsense("This shape is larger than its box.");
  out.boxWidth = in.box_width;
  out.boxHeight = in.box_height;
}

}  // namespace

Rect Drawing::box() const {
  Rect all;
  for (auto &l : layers) {
    const Rect box = boxOf(l.path);
    if (box.x1 >= box.x0) all.add(box.grown(l.pen / 2));
  }
  return all;
}

Matrix inverse(const Matrix &m) {
  const double d = m.det();
  return {m.d / d, -m.b / d, -m.c / d, m.a / d, (m.c * m.f - m.d * m.e) / d, (m.b * m.e - m.a * m.f) / d};
}

Matrix stampMatrix(const std::vector<Point> &p, double w, double h) {
  return {(p[1].x - p[0].x) / w, (p[1].y - p[0].y) / w, (p[3].x - p[0].x) / h, (p[3].y - p[0].y) / h, p[0].x, p[0].y};
}

double usualWidth(const Mark &m) {
  if (m.points.size() < 4) return 1;
  double height = 0;
  for (size_t i = 0; i + 3 < m.points.size(); i += 4) height = std::max(height, heightOf(&m.points[i]));
  return std::clamp(height * (m.kind == QC_MARK_SQUIGGLY ? 0.05 : 0.065), 0.4, 6.0);
}

qc_mark_kind kindOf(const qc_mark &mark) {
  const int kind = number(mark.kind);
  if (kind < QC_MARK_OTHER || kind > QC_MARK_STAMP) nonsense("There is no such kind of mark.");
  return qc_mark_kind(kind);
}

Mark readCaller(const qc_mark &in, uint32_t fields, qc_mark_kind kind) {
  Mark m;
  m.kind = kind;
  if (fields & QC_MARK_SHAPE) checkPoints(in, kind, m);
  if (fields & QC_MARK_COLOR) {
    if (!(in.opacity > 0 && in.opacity <= 1)) nonsense("The opacity has to be more than 0 and not more than 1.");
    m.color = in.color & ~255u;
    m.opacity = in.opacity;
  }
  const bool hasLine = kind != QC_MARK_HIGHLIGHT && kind != QC_MARK_NOTE && kind != QC_MARK_STAMP && kind != QC_MARK_OTHER;
  if (fields & QC_MARK_WIDTH && hasLine) {
    m.width = in.width;
    if (isTextMark(kind) && in.width == 0 && fields & QC_MARK_SHAPE) m.width = usualWidth(m);
    if (!(m.width >= 0.05 && m.width <= kWidest)) nonsense("This width can't be drawn.");
  }
  if (fields & QC_MARK_TEXT) m.text = readText(in.text);
  m.modified = in.modified > 0 && in.modified < 253402300800.0 ? in.modified : 0;
  if (fields != kWholeMark) return m;
  m.author = readText(in.author);
  m.multiply = in.multiply != 0 || kind == QC_MARK_HIGHLIGHT;
  if (kind == QC_MARK_NOTE) m.multiply = false;
  if (kind == QC_MARK_STAMP) checkContent(in, m);
  return m;
}

Drawing drawMark(const Mark &m) {
  Drawing d;
  Path path;
  double pen = m.width;
  switch (m.kind) {
    case QC_MARK_HIGHLIGHT: pen = 0; [[fallthrough]];
    case QC_MARK_UNDERLINE: case QC_MARK_STRIKEOUT: case QC_MARK_SQUIGGLY:
      for (size_t i = 0; i + 3 < m.points.size(); i += 4) markPiece(m, &m.points[i], pen, path);
      break;
    case QC_MARK_INK: {
      size_t at = 0;
      path.reserve(m.points.size() + m.lengths.size());
      for (int n : m.lengths) {
        smoothStroke(&m.points[at], size_t(n), path);
        at += size_t(n);
      }
      break;
    }
    case QC_MARK_LINE: case QC_MARK_ARROW:
      path = {moveTo(m.points[0]), lineTo(m.points[1])};
      if (m.kind == QC_MARK_ARROW) arrowHead(m.points[0], m.points[1], pen, path);
      break;
    case QC_MARK_RECTANGLE: {
      const Point a = m.points[0], b = m.points[1];
      path = {moveTo(a), lineTo({b.x, a.y}), lineTo(b), lineTo({a.x, b.y}), closePath()};
      break;
    }
    case QC_MARK_ELLIPSE: {
      const Point a = m.points[0], b = m.points[1], c = mix(a, b, 0.5);
      const double rx = std::fabs(b.x - a.x) / 2, ry = std::fabs(b.y - a.y) / 2, k = 0.5522847498;
      auto p = [&](double x, double y) { return Point{c.x + x * rx, c.y + y * ry}; };
      path = {moveTo(p(1, 0)), curveTo(p(1, k), p(k, 1), p(0, 1)), curveTo(p(-k, 1), p(-1, k), p(-1, 0)),
              curveTo(p(-1, -k), p(-k, -1), p(0, -1)), curveTo(p(k, -1), p(1, -k), p(1, 0)), closePath()};
      break;
    }
    case QC_MARK_NOTE: d = drawNote(m.points[0], m.color); break;
    case QC_MARK_STAMP:
      if (m.steps.empty()) return d;
      path = m.steps;
      pen = 0;
      transform(path, stampMatrix(m.points, m.boxWidth, m.boxHeight));
      break;
    case QC_MARK_OTHER: return d;
  }
  if (!path.empty()) d.layers = {{std::move(path), pen, m.color}};
  d.opacity = m.opacity;
  d.multiply = m.multiply;
  return d;
}

Drawing drawForFile(const Mark &m) {
  Drawing d = drawMark(m);
  for (auto &l : d.layers) {
    if (l.pen <= 0) continue;
    if (m.kind == QC_MARK_RECTANGLE) fillMiddle(m.points[0], m.points[1], l.pen, l.path);
    openTight(l.path, l.pen);
  }
  return d;
}

}  // namespace qc

int qc_mark_get_path(const qc_mark *mark, qc_ink_step *out, int capacity, double *width) {
  using namespace qc;
  if (!mark || capacity < 0 || (capacity > 0 && !out)) return 0;
  try {
    // Nothing but the shape matters here.
    const qc_mark_kind kind = kindOf(*mark);
    const Drawing d = drawMark(readCaller(*mark, QC_MARK_SHAPE | QC_MARK_WIDTH | (kind == QC_MARK_STAMP && mark->steps ? kWholeMark : 0), kind));
    if (d.layers.empty()) return 0;
    const Layer &l = d.layers.back();
    if (width) *width = l.pen;
    std::copy_n(l.path.begin(), std::min(size_t(capacity), l.path.size()), out);
    return int(l.path.size());
  } catch (...) {
    return 0;
  }
}
