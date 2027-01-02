#pragma once
#include <algorithm>
#include <cmath>
#include <vector>

#include "quire_path.h"
#include "util.h"

namespace qc {

using Path = std::vector<qc_ink_step>;

// Adds the line a pen would draw through the points: a centripetal Catmull-Rom curve, which has no loops or cusps where
// points lie unevenly. One point is a dot, two are a straight line. Otherwise there is one curve for each point after the
// first, which depends on the point before its beginning and the one after its end, and a new line begins where the pen
// turns back. So another point at the end changes only the last two curves, and a stroke that is still being drawn
// doesn't wobble. StrokeThinning in the app predicts exactly this curve.
void smoothStroke(const Point *points, size_t count, Path &out);

inline qc_ink_step moveTo(Point p) { return {QC_INK_MOVE, {p.x, 0, 0}, {p.y, 0, 0}}; }
inline qc_ink_step lineTo(Point p) { return {QC_INK_LINE, {p.x, 0, 0}, {p.y, 0, 0}}; }
inline qc_ink_step curveTo(Point a, Point b, Point p) { return {QC_INK_CURVE, {a.x, b.x, p.x}, {a.y, b.y, p.y}}; }
inline qc_ink_step closePath() { return {QC_INK_CLOSE, {0, 0, 0}, {0, 0, 0}}; }
inline int pointsOf(qc_ink_verb v) { return v == QC_INK_CURVE ? 3 : v == QC_INK_CLOSE ? 0 : 1; }

void transform(Path &path, const Matrix &m);
// Of the line itself, without its width, and not of the control points.
Rect boxOf(const Path &path);
// Calls line(from, to) for straight pieces that stay within about `tolerance` of the path. Open subpaths are closed with
// `closes`.
template <class F>
void flatten(const Path &path, double tolerance, bool closes, F &&line);

// ----------------------------------------------------------------------------

inline Point mix(Point a, Point b, double t) { return {a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t}; }
inline double distance(Point a, Point b) { return std::hypot(a.x - b.x, a.y - b.y); }
inline Point bezier(Point a, Point b, Point c, Point d, double t) {
  const double u = 1 - t, p = u * u * u, q = 3 * u * u * t, r = 3 * u * t * t, s = t * t * t;
  return {p * a.x + q * b.x + r * c.x + s * d.x, p * a.y + q * b.y + r * c.y + s * d.y};
}

template <class F>
void flatten(const Path &path, double tolerance, bool closes, F &&line) {
  Point start, at;
  bool open = false;
  auto close = [&] {
    if (open && (at.x != start.x || at.y != start.y)) line(at, start);
    at = start;
    open = false;
  };
  for (auto &s : path) {
    const Point end{s.x[pointsOf(s.verb) == 3 ? 2 : 0], s.y[pointsOf(s.verb) == 3 ? 2 : 0]};
    switch (s.verb) {
      case QC_INK_MOVE:
        if (closes) close();
        start = at = end;
        open = true;
        break;
      case QC_INK_LINE:
        line(at, end);
        at = end;
        open = true;
        break;
      case QC_INK_CURVE: {
        const Point a = at, b{s.x[0], s.y[0]}, c{s.x[1], s.y[1]};
        // The distance of a curve from its chord is bounded by its second differences.
        const double bend = std::max(std::hypot(a.x - 2 * b.x + c.x, a.y - 2 * b.y + c.y), std::hypot(b.x - 2 * c.x + end.x, b.y - 2 * c.y + end.y));
        const int n = int(std::clamp(std::ceil(std::sqrt(0.75 * bend / tolerance)), 1.0, 256.0));
        for (int i = 1; i <= n; i++) {
          const Point p = i == n ? end : bezier(a, b, c, end, double(i) / n);
          line(at, p);
          at = p;
        }
        open = true;
        break;
      }
      case QC_INK_CLOSE: close(); break;
    }
  }
  if (closes) close();
}

}  // namespace qc
