// Curves for signatures: smoothing points, and drawing long trails with few cubic curves.
#include "ink.h"

namespace qc {

// ---- Shape -----------------------------------------------------------------

void InkShape::move(Point p) { steps.push_back({QC_INK_MOVE, {p.x, 0, 0}, {p.y, 0, 0}}), pen = p; }
void InkShape::line(Point p) { steps.push_back({QC_INK_LINE, {p.x, 0, 0}, {p.y, 0, 0}}), pen = p; }
void InkShape::curve(Point a, Point b, Point end) {
  steps.push_back({QC_INK_CURVE, {a.x, b.x, end.x}, {a.y, b.y, end.y}}), pen = end;
}
void InkShape::close() { steps.push_back({QC_INK_CLOSE, {0, 0, 0}, {0, 0, 0}}); }

void InkShape::arc(Point c, double r, double from, double sweep) {
  const int n = std::max(1, int(std::ceil(std::fabs(sweep) / (M_PI / 2) - 1e-6)));
  const double step = sweep / n, k = 4.0 / 3 * std::tan(step / 4) * r;
  for (int i = 0; i < n; i++) {
    const double a = from + step * i, b = a + step;
    const Point u{std::cos(a), std::sin(a)}, v{std::cos(b), std::sin(b)};
    curve(pen + Point{-u.y, u.x} * k, c + v * r - Point{-v.y, v.x} * k, c + v * r);
  }
}

void InkShape::disc(Point c, double r) {
  move({c.x + r, c.y});
  arc(c, r, 0, -2 * M_PI);
  close();
}

static Point onCurve(const Point p[4], double u) {
  const double v = 1 - u;
  return p[0] * (v * v * v) + p[1] * (3 * v * v * u) + p[2] * (3 * v * u * u) + p[3] * (u * u * u);
}

Rect InkShape::box() const {
  Rect r;
  Point at;
  for (auto &s : steps) {
    if (s.verb == QC_INK_CLOSE) continue;
    const Point end{s.x[s.verb == QC_INK_CURVE ? 2 : 0], s.y[s.verb == QC_INK_CURVE ? 2 : 0]};
    r.add(end);
    if (s.verb == QC_INK_CURVE) {
      const Point p[4] = {at, {s.x[0], s.y[0]}, {s.x[1], s.y[1]}, end};
      auto extremes = [&](double a, double b, double c, double d) {
        // The derivative is a quadratic: qa u^2 + qb u + qc.
        const double qa = d - 3 * c + 3 * b - a, qb = 2 * (c - 2 * b + a), qc = b - a;
        const double root = qb * qb - 4 * qa * qc;
        if (root < 0) return;
        const double q = -0.5 * (qb + std::copysign(std::sqrt(root), qb));
        for (double u : {std::fabs(qa) > 1e-30 ? q / qa : -1.0, std::fabs(q) > 1e-30 ? qc / q : -1.0})
          if (u > 0 && u < 1) r.add(onCurve(p, u));
      };
      extremes(p[0].x, p[1].x, p[2].x, p[3].x);
      extremes(p[0].y, p[1].y, p[2].y, p[3].y);
    }
    at = end;
  }
  return r;
}

// ---- Fitting ---------------------------------------------------------------

namespace {

struct Fitter {
  const Trail &t;
  double tolerance;
  InkShape &out;
  std::vector<double> u, far;  // for each point, its place on the curve, and the way along the trail

  Fitter(const Trail &trail, double tol, InkShape &shape) : t(trail), tolerance(tol), out(shape), u(trail.at.size()), far(u.size()) {
    for (size_t i = 1; i < far.size(); i++) far[i] = far[i - 1] + length(t.at[i] - t.at[i - 1]);
  }

  // The best curve from point a to point b that keeps the directions at both ends. Returns the largest distance.
  double best(size_t a, size_t b, Point p[4], size_t &worst) {
    const Point from = t.along[a], to = t.along[b] * -1;
    const double way = far[b] - far[a], chord = length(t.at[b] - t.at[a]);
    p[0] = t.at[a], p[3] = t.at[b];
    p[1] = p[0] + from * (way / 3), p[2] = p[3] + to * (way / 3);
    worst = (a + b) / 2;
    if (b - a < 2) {
      p[1] = p[0] + from * (chord / 3), p[2] = p[3] + to * (chord / 3);
      return 0;
    }
    if (way <= 0) return 0;
    for (size_t i = a + 1; i < b; i++) u[i] = (far[i] - far[a]) / way;
    double off = 1e300;
    for (int round = 0; round < 5; round++) {
      double aa = 0, ab = 0, bb = 0, ra = 0, rb = 0;
      const double ft = dot(from, to);
      for (size_t i = a + 1; i < b; i++) {
        const double x = u[i], y = 1 - x, b1 = 3 * y * y * x, b2 = 3 * y * x * x;
        const Point rest = t.at[i] - p[0] * (y * y * y + b1) - p[3] * (b2 + x * x * x);
        aa += b1 * b1, bb += b2 * b2, ab += b1 * b2 * ft;
        ra += b1 * dot(from, rest), rb += b2 * dot(to, rest);
      }
      const double det = aa * bb - ab * ab;
      double ka = way / 3, kb = way / 3;
      if (det > 1e-9 * aa * bb) ka = (ra * bb - rb * ab) / det, kb = (rb * aa - ra * ab) / det;
      // Very short or long handles make loops and flat ends.
      if (!(ka > way * 0.02 && ka < way * 1.5 && kb > way * 0.02 && kb < way * 1.5)) ka = kb = way / 3;
      p[1] = p[0] + from * ka, p[2] = p[3] + to * kb;
      const Point d1[3] = {p[1] - p[0], p[2] - p[1], p[3] - p[2]};
      const Point d2[2] = {d1[1] - d1[0], d1[2] - d1[1]};
      const double before = off;
      off = 0;
      for (size_t i = a + 1; i < b; i++) {
        double x = u[i];
        const double y = 1 - x;
        const Point gap = onCurve(p, x) - t.at[i];
        const Point v = (d1[0] * (y * y) + d1[1] * (2 * y * x) + d1[2] * (x * x)) * 3, w = (d2[0] * y + d2[1] * x) * 6;
        const double slope = dot(v, v) + dot(gap, w), along = dot(gap, v);
        // What is left after taking the nearest place is the distance across.
        const double vv = dot(v, v), d = dot(gap, gap) - (vv > 0 ? along * along / vv : 0);
        if (d > off) off = d, worst = i;
        if (slope > 0) u[i] = std::clamp(x - along / slope, 0.0, 1.0);
      }
      off = std::sqrt(std::max(0.0, off));
      if (off <= tolerance || off > tolerance * 20 || (round > 1 && off > before * 0.8)) break;
    }
    return off;
  }

  void run(size_t a, size_t b) {
    Point p[4];
    size_t worst = 0;
    if (best(a, b, p, worst) <= tolerance) return out.curve(p[1], p[2], p[3]);
    const size_t edge = std::max<size_t>(1, (b - a) / 4);
    const size_t cut = std::clamp(worst, a + edge, b - edge);
    run(a, cut);
    run(cut, b);
  }
};

}  // namespace

void fitCurves(const Trail &trail, double tolerance, InkShape &out) {
  if (trail.at.size() < 2) return;
  Fitter(trail, tolerance, out).run(0, trail.at.size() - 1);
}

// ---- Smoothing -------------------------------------------------------------

Point Spline::place(size_t i, double u) const {
  const double h = t[i + 1] - t[i], v = 1 - u, k = h * h / 6;
  return at[i] * v + at[i + 1] * u - (bend[i] * (u * v * (1 + v)) + bend[i + 1] * (u * v * (1 + u))) * k;
}

Point Spline::speed(size_t i, double u) const {
  const double h = t[i + 1] - t[i], v = 1 - u;
  return (at[i + 1] - at[i]) * (1 / h) + (bend[i] * (1 - 3 * v * v) + bend[i + 1] * (3 * u * u - 1)) * (h / 6);
}

// A smoothing spline as Reinsch describes it (1967): the second derivatives solve a system with five diagonals.
Spline smoothSpline(const std::vector<Point> &y, std::vector<double> t, const std::vector<double> &waves, double slack, bool fixed) {
  const size_t n = y.size();
  Spline s{std::move(t), y, std::vector<Point>(n)};
  if (n < 3) return s;
  const auto &x = s.t;
  std::vector<double> give(n);  // how far each point may be pulled
  for (size_t i = 0; i < n; i++) give[i] = 2 * std::pow(waves[i] / (2 * M_PI), 4) / (x[std::min(i + 1, n - 1)] - x[i ? i - 1 : 0]);
  if (fixed) give[0] = give[n - 1] = 0;
  const size_t m = n - 2;
  std::vector<double> d(m), e(m), f(m);
  std::vector<Point> g(m);
  auto h = [&](size_t i) { return x[i + 1] - x[i]; };
  for (int round = 0; round < 8; round++) {
    for (size_t i = 0; i < m; i++) {
      // Column i touches points i, i + 1 and i + 2.
      const double a = 1 / h(i), c = 1 / h(i + 1), b = -a - c;
      d[i] = (h(i) + h(i + 1)) / 3 + (a * a * give[i] + b * b * give[i + 1] + c * c * give[i + 2]);
      e[i] = f[i] = 0;
      if (i + 1 < m) e[i] = h(i + 1) / 6 + (b * c * give[i + 1] - c * (c + 1 / h(i + 2)) * give[i + 2]);
      if (i + 2 < m) f[i] = c / h(i + 2) * give[i + 2];
      g[i] = y[i] * a + y[i + 1] * b + y[i + 2] * c;
    }
    for (size_t i = 0; i < m; i++) {  // L D L^T, in place
      const double l1 = e[i] / d[i], l2 = f[i] / d[i];
      if (i + 1 < m) d[i + 1] -= l1 * e[i], e[i + 1] -= l1 * f[i], g[i + 1] = g[i + 1] - g[i] * l1;
      if (i + 2 < m) d[i + 2] -= l2 * f[i], g[i + 2] = g[i + 2] - g[i] * l2;
      e[i] = l1, f[i] = l2;
    }
    for (size_t i = m; i-- > 0;) {
      g[i] = g[i] * (1 / d[i]);
      if (i + 1 < m) g[i] = g[i] - g[i + 1] * e[i];
      if (i + 2 < m) g[i] = g[i] - g[i + 2] * f[i];
    }
    bool again = false;
    for (size_t i = 0; i < n; i++) {
      Point pull;
      if (i < m) pull = pull + g[i] * (1 / h(i));
      if (i >= 1 && i <= m) pull = pull - g[i - 1] * (1 / h(i - 1) + 1 / h(i));
      if (i >= 2) pull = pull + g[i - 2] * (1 / h(i - 1));
      const Point moved = pull * give[i];
      s.at[i] = y[i] - moved;
      const double by = length(moved);
      if (by <= slack) continue;
      // How far a point moves hardly depends on `give` as long as that is large, so it may take several steps.
      give[i] *= std::min(0.6, 0.6 * slack / by) * (round > 1 ? 0.1 : 1);
      again |= round < 3 || by > slack * 1.3;
    }
    if (!again) break;
  }
  for (size_t i = 0; i < m; i++) s.bend[i + 1] = g[i];
  return s;
}

}  // namespace qc
