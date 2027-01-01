#include "smooth.h"

namespace qc {

namespace {

// The cosine of the turn at b.
double turnAt(Point a, Point b, Point c) {
  const double l = distance(a, b) * distance(b, c);
  return l > 0 ? ((b.x - a.x) * (c.x - b.x) + (b.y - a.y) * (c.y - b.y)) / l : 1;
}

}  // namespace

void smoothStroke(const Point *points, size_t count, Path &out) {
  constexpr double kSame = 0.01;  // points
  if (!count) return;
  std::vector<Point> p;
  p.reserve(count);
  for (size_t i = 0; i < count; i++)
    if (p.empty() || distance(p.back(), points[i]) >= kSame) p.push_back(points[i]);
  out.push_back(moveTo(p[0]));
  const size_t n = p.size();
  // Without any length, some programs draw nothing.
  if (n == 1) return out.push_back(lineTo({p[0].x + 0.01, p[0].y}));
  if (n == 2) return out.push_back(lineTo(p[1]));
  // Where the pen turns back, a new line begins, so that the tip gets a round end. Not every program rounds it otherwise.
  auto turnsBack = [&](size_t i) { return turnAt(p[i - 1], p[i], p[i + 1]) < -0.8; };
  bool isFirst = true;
  for (size_t i = 0; i + 1 < n; i++) {
    const bool isLast = i + 2 == n || turnsBack(i + 1);
    const Point a = p[i], b = p[i + 1];
    Point c, e;
    const double y = std::sqrt(distance(a, b));
    if (!isFirst) {
      const double x = std::sqrt(distance(p[i - 1], a)), k = 3 * x * (x + y), f = 2 * x * x + 3 * x * y + y * y;
      c = {(x * x * b.x - y * y * p[i - 1].x + f * a.x) / k, (x * x * b.y - y * y * p[i - 1].y + f * a.y) / k};
    }
    if (!isLast) {
      const double z = std::sqrt(distance(b, p[i + 2])), k = 3 * z * (z + y), f = 2 * z * z + 3 * z * y + y * y;
      e = {(z * z * a.x - y * y * p[i + 2].x + f * b.x) / k, (z * z * a.y - y * y * p[i + 2].y + f * b.y) / k};
    }
    // At the ends, where nothing tells the direction, the curve bends evenly.
    if (isFirst && isLast) c = mix(a, b, 1.0 / 3), e = mix(a, b, 2.0 / 3);
    else if (isFirst) c = mix(a, e, 0.5);
    else if (isLast) e = mix(b, c, 0.5);
    out.push_back(curveTo(c, e, b));
    isFirst = isLast;
    if (isLast && i + 2 < n) out.push_back(moveTo(b));
  }
}

void transform(Path &path, const Matrix &m) {
  for (auto &s : path)
    for (int i = 0; i < pointsOf(s.verb); i++) {
      const Point p = m.apply(s.x[i], s.y[i]);
      s.x[i] = p.x, s.y[i] = p.y;
    }
}

Rect boxOf(const Path &path) {
  Rect box;
  Point at;
  for (auto &s : path) {
    if (s.verb == QC_INK_CLOSE) continue;
    const int last = pointsOf(s.verb) - 1;
    const Point end{s.x[last], s.y[last]};
    if (s.verb == QC_INK_CURVE) {
      const Point b{s.x[0], s.y[0]}, c{s.x[1], s.y[1]};
      auto turns = [&](double p0, double p1, double p2, double p3) {
        // Where the derivative, a quadratic, is zero.
        const double k = p3 - 3 * p2 + 3 * p1 - p0, l = 2 * (p2 - 2 * p1 + p0), m = p1 - p0;
        double t[2] = {-1, -1};
        if (std::fabs(k) < 1e-12) {
          if (std::fabs(l) > 1e-12) t[0] = -m / l;
        } else if (const double root = l * l - 4 * k * m; root >= 0) {
          t[0] = (-l + std::sqrt(root)) / (2 * k), t[1] = (-l - std::sqrt(root)) / (2 * k);
        }
        for (double v : t)
          if (v > 0 && v < 1) box.add(bezier(at, b, c, end, v));
      };
      turns(at.x, b.x, c.x, end.x);
      turns(at.y, b.y, c.y, end.y);
    }
    box.add(end);
    at = end;
  }
  return box;
}

}  // namespace qc
