#include "smooth.h"

namespace qc {

void smoothStroke(const Point *points, size_t count, Path &out) {
  constexpr double kSame = 0.01;  // points
  if (!count) return;
  // The last four points that count, the newest last.
  Point p[4];
  double d[3] = {};  // square roots of the distances between them
  size_t n = 0;
  auto curve = [&](bool isFirst, bool isLast) {
    // From p[1] to p[2].
    const Point a = p[1], b = p[2];
    Point c, e;
    const double x = d[0], y = d[1], z = d[2];
    if (!isFirst) {
      const double k = 3 * x * (x + y), f = 2 * x * x + 3 * x * y + y * y;
      c = {(x * x * b.x - y * y * p[0].x + f * a.x) / k, (x * x * b.y - y * y * p[0].y + f * a.y) / k};
    }
    if (!isLast) {
      const double k = 3 * z * (z + y), f = 2 * z * z + 3 * z * y + y * y;
      e = {(z * z * a.x - y * y * p[3].x + f * b.x) / k, (z * z * a.y - y * y * p[3].y + f * b.y) / k};
    }
    // At the ends, where nothing tells the direction, the curve bends evenly.
    if (isFirst) c = mix(a, e, 0.5);
    if (isLast) e = mix(b, c, 0.5);
    out.push_back(curveTo(c, e, b));
  };
  for (size_t i = 0; i < count; i++) {
    const double far = n ? distance(p[3], points[i]) : 0;
    if (n && far < kSame) continue;
    p[0] = p[1], p[1] = p[2], p[2] = p[3], p[3] = points[i];
    d[0] = d[1], d[1] = d[2], d[2] = std::sqrt(far);
    if (++n == 1) out.push_back(moveTo(p[3]));
    if (n >= 3) curve(n == 3, false);
  }
  if (n == 1) {
    // Without any length, some programs draw nothing.
    out.push_back(lineTo({p[3].x + 0.01, p[3].y}));
  } else if (n == 2) {
    out.push_back(lineTo(p[3]));
  } else {
    p[0] = p[1], p[1] = p[2], p[2] = p[3];
    d[0] = d[1], d[1] = d[2];
    curve(false, true);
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
