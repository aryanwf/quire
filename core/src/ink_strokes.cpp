// Drawn strokes as the outline of a pen whose line gets thinner the faster it moves.
#include "ink.h"

namespace qc {

namespace {

constexpr int kMostPoints = 200000;
constexpr double kFan = 0.14;  // radians between two samples in a bend

// The middle of the line, with the direction as an angle that never jumps back by a full turn.
struct Sample {
  Point at;
  double angle = 0, radius = 0, way = 0, lean = 0;
};

double turned(double a) { return std::remainder(a, 2 * M_PI); }

struct Knot {
  Point at;
  double time = 0, force = -1;
  int count = 1;
};

// How far single points lie off their neighbours, as a typical distance. Only points close together can tell: wide apart,
// it is the line that bends.
double tremble(const qc_ink_point *p, int n, double nib) {
  std::vector<double> off;
  for (int i = 3; i < n; i++) {
    const Point a{p[i - 3].x, p[i - 3].y}, b{p[i - 2].x, p[i - 2].y}, c{p[i - 1].x, p[i - 1].y}, d{p[i].x, p[i].y};
    if (std::max({length(b - a), length(c - b), length(d - c)}) < nib * 1.5) off.push_back(length(d - a + (b - c) * 3) / 5.3);
  }
  if (off.size() < 8) return 0;
  std::nth_element(off.begin(), off.begin() + off.size() / 2, off.end());
  return std::min(off[off.size() / 2], nib * 0.3);
}

// Takes points that hardly moved together, so that a trembling finger that rests doesn't draw a knot.
std::vector<Knot> gather(const qc_ink_point *p, int n, double reach) {
  std::vector<Knot> out;
  for (int i = 0; i < n; i++) {
    const Point at{p[i].x, p[i].y};
    const double time = std::isfinite(p[i].time) ? p[i].time : 0;
    const double force = p[i].force >= 0 ? std::min(p[i].force, 1.0) : -1;
    if (out.empty() || length(at - out.back().at) > reach) {
      out.push_back({at, time, force});
      continue;
    }
    Knot &k = out.back();
    if (out.size() > 1) {  // the line starts where the finger came down
      const double share = 1.0 / ++k.count;
      k.at = k.at + (at - k.at) * share;
      k.time += (time - k.time) * share;
    }
    k.force = std::max(k.force, force);
  }
  return out;
}

// How fast the pen moves at each knot, or -1 if the times don't tell. Touches often arrive in bunches with the same time,
// so the speed is taken over a longer while.
std::vector<double> speeds(const std::vector<Knot> &k) {
  const size_t n = k.size();
  std::vector<double> v(n, -1), far(n);
  for (size_t i = 1; i < n; i++) far[i] = far[i - 1] + length(k[i].at - k[i - 1].at);
  for (size_t i = 0, a = 0, b = 0; i < n; i++) {
    b = std::max(b, i);
    while (a < i && k[i].time - k[a + 1].time > 0.03) a++;
    while (b + 1 < n && k[b].time - k[i].time < 0.03) b++;
    const double time = k[b].time - k[a].time;
    if (time > 1e-4 && std::isfinite(time)) v[i] = (far[b] - far[a]) / time;
  }
  return v;
}

// The width of the line at a knot, as a share of the nib. The speed is in nibs per second.
double widthAt(double speed, double force) {
  const double w = speed < 0 ? 1 : 0.58 + 0.68 / (1 + std::pow(speed / 220, 1.2));
  return force < 0 ? w : std::sqrt(w) * (0.55 + 0.95 * std::pow(force, 0.65));
}

std::vector<Sample> follow(const Spline &s, const std::vector<double> &width, double nib) {
  std::vector<Sample> out;
  const size_t n = s.at.size();
  auto add = [&](Point at, double angle, double w) {
    Sample x{at, angle, w * nib / 2, 0, 0};
    if (!out.empty()) {
      const Sample &before = out.back();
      const double turn = turned(angle - before.angle);
      x.way = before.way + length(at - before.at);
      // Where the line turns on the spot, the pen turns with it in steps.
      const Sample from = before;
      for (int i = 1, steps = int(std::fabs(turn) / kFan); i < steps; i++) {
        out.push_back({at, from.angle + turn * i / steps, x.radius, x.way, 0});
      }
      x.angle = from.angle + turn;
    }
    out.push_back(x);
  };
  auto angleOf = [&](Point v, double otherwise) { return dot(v, v) > 0 ? std::atan2(v.y, v.x) : otherwise; };
  const double first = angleOf(s.speed(0, 0), angleOf(s.at[1] - s.at[0], 0));
  add(s.at[0], first, width[0]);
  for (size_t i = 0; i + 1 < n; i++) {
    const double w0 = width[i], w1 = width[i + 1];
    // Halves the piece until it is nearly straight.
    struct Piece {
      double u0, u1, a0, a1;
      int depth;
    };
    const double chord = length(s.at[i + 1] - s.at[i]);
    const int parts = int(std::clamp(std::ceil(chord / (nib * 0.8)), 1.0, 200.0));
    double angle = out.back().angle;
    for (int part = 0; part < parts; part++) {
      const double ua = double(part) / parts, ub = double(part + 1) / parts;
      Piece stack[24];
      int top = 0;
      stack[top++] = {ua, ub, angle, angleOf(s.speed(i, ub), angle), 0};
      while (top) {
        const Piece p = stack[--top];
        const double um = (p.u0 + p.u1) / 2;
        if (p.depth < 9) {
          const double am = angleOf(s.speed(i, um), p.a0);
          if (std::fabs(turned(am - p.a0)) > kFan || std::fabs(turned(p.a1 - am)) > kFan) {
            stack[top++] = {um, p.u1, am, p.a1, p.depth + 1};
            stack[top++] = {p.u0, um, p.a0, am, p.depth + 1};
            continue;
          }
        }
        add(s.place(i, p.u1), p.a1, w0 + (w1 - w0) * p.u1);
        angle = p.a1;
      }
    }
  }
  return out;
}

// Evens out the width along the way, and lets the line start and end thinner.
void shape(std::vector<Sample> &s, double nib) {
  const size_t n = s.size();
  const double whole = s.back().way, reach = nib * 2.5;
  for (int round = 0; round < 2; round++) {
    for (size_t i = 1; i < n; i++) {
      const double keep = reach / (reach + s[i].way - s[i - 1].way);
      s[i].radius += (s[i - 1].radius - s[i].radius) * keep;
    }
    for (size_t i = n - 1; i-- > 0;) {
      const double keep = reach / (reach + s[i + 1].way - s[i].way);
      s[i].radius += (s[i + 1].radius - s[i].radius) * keep;
    }
  }
  auto smooth = [](double x) { return x = std::clamp(x, 0.0, 1.0), x * x * (3 - 2 * x); };
  // Zero at the full width only: a tip that starts out even looks like a ball on a stick.
  auto thin = [](double x) { return x = 1 - std::min(x, 1.0), x * x * (0.7 + 0.3 * x); };
  const double sharp = smooth(whole / (nib * 6));  // a short dash stays round, and a dot is full
  const double in = std::min(nib * 5, whole * 0.35), off = std::min(nib * 9, whole * 0.5);
  for (auto &x : s) {
    if (in > 0) x.radius *= 1 - 0.38 * sharp * thin(x.way / in);
    if (off > 0) x.radius *= 1 - 0.58 * sharp * thin((whole - x.way) / off);
    x.radius *= 1 + 0.2 * (1 - sharp);
  }
  for (size_t i = 0; i < n; i++) {
    size_t a = i, b = i;
    while (a > 0 && s[i].way - s[a].way < nib * 0.2) a--;
    while (b + 1 < n && s[b].way - s[i].way < nib * 0.2) b++;
    const double way = s[b].way - s[a].way;
    s[i].lean = way > nib * 1e-3 ? std::asin(std::clamp((s[b].radius - s[a].radius) / way, -0.5, 0.5)) : 0;
  }
}

// One side of the line: `side` is 1 for the left and -1 for the right. Circles go where a bend is too tight for the pen.
struct Side {
  const std::vector<Sample> &s;
  double side, tolerance;
  double angle(size_t i) const { return s[i].angle + side * (M_PI / 2 + s[i].lean); }
  Point edge(size_t i) const { return s[i].at + Point{std::cos(angle(i)), std::sin(angle(i))} * s[i].radius; }
  Point along(size_t i) const { return Point{std::sin(angle(i)), -std::cos(angle(i))} * side; }
  // On the inner side of a tight bend the edge would run backwards.
  bool folds(size_t i) const {
    return side * (s[i + 1].angle - s[i].angle) * std::max(s[i].radius, s[i + 1].radius) > 0.95 * (s[i + 1].way - s[i].way) + 1e-12;
  }

  void draw(InkShape &out, std::vector<std::pair<size_t, size_t>> &tight) const {
    const int last = int(s.size()) - 1, step = side > 0 ? 1 : -1;
    const int from = side > 0 ? 0 : last, to = last - from;
    Trail trail;
    auto flush = [&] {
      fitCurves(trail, tolerance, out);
      trail.at.clear(), trail.along.clear();
    };
    trail.add(edge(from), along(from) * step);
    for (int i = from; i != to;) {
      const size_t low = size_t(std::min(i, i + step));
      if (!folds(low)) {
        i += step;
        trail.add(edge(i), along(i) * step);
        continue;
      }
      const int begin = i;
      // Two folds with hardly anything between them are one.
      for (int j = i, calm = 0; j != to && calm < 3; j += step) {
        if (folds(size_t(std::min(j, j + step)))) i = j + step, calm = 0;
        else calm++;
      }
      flush();
      // Past the middle of the line, so that the ink only ever adds up.
      out.line(s[begin].at);
      double turn = s[begin].angle;
      for (int j = begin; j != i; j += step)
        if (std::fabs(s[j].angle - turn) > 0.8 && length(s[j].at - out.pen) > 0) out.line(s[j].at), turn = s[j].angle;
      out.line(s[i].at);
      out.line(edge(i));
      trail.add(edge(i), along(i) * step);
      tight.push_back({size_t(std::min(begin, i)), size_t(std::max(begin, i))});
    }
    flush();
  }
};

void drawStroke(const qc_ink_point *p, int n, double nib, InkShape &out) {
  const double noise = tremble(p, n, nib);
  const std::vector<Knot> knots = gather(p, n, nib * 0.3 + noise * 3);
  if (knots.size() < 2) {
    return out.disc(knots[0].at, nib * 0.6 * widthAt(-1, knots[0].force));
  }
  std::vector<Point> at;
  std::vector<double> t, waves, width;
  const std::vector<double> speed = speeds(knots);
  for (size_t i = 0; i < knots.size(); i++) {
    const Knot &k = knots[i];
    // No hand trembles on purpose, however fast it moves: what takes less than a tenth of a second is evened out more.
    waves.push_back(std::clamp(speed[i] * 0.09, nib * 4.5 + noise * 30, nib * 40));
    width.push_back(widthAt(speed[i] < 0 ? -1 : speed[i] / nib, k.force));
    // Long gaps count less than their length: a curve through few points would swing out otherwise.
    const double gap = at.empty() ? 0 : std::max(length(k.at - at.back()), nib * 1e-3);
    t.push_back(at.empty() ? 0 : t.back() + gap / std::sqrt(1 + gap / (nib * 6)));
    at.push_back(k.at);
  }
  const Spline line = smoothSpline(at, t, waves, nib * 0.18 + noise * 2, true);
  std::vector<Sample> s = follow(line, width, nib);
  shape(s, nib);

  const double tolerance = nib * 0.008;
  std::vector<std::pair<size_t, size_t>> tight;
  const Side left{s, 1, tolerance}, right{s, -1, tolerance};
  const Sample &a = s.front(), &b = s.back();
  out.move(left.edge(0));
  left.draw(out, tight);
  out.arc(b.at, b.radius, left.angle(s.size() - 1), -M_PI - 2 * b.lean);
  right.draw(out, tight);
  out.arc(a.at, a.radius, right.angle(0), -M_PI + 2 * a.lean);
  out.close();
  // The inner side of a tight bend. A little smaller than the line, so that only its own edge shows.
  for (auto &[i, j] : tight) {
    double next = s[i].way;
    const double middle = (s[i].way + s[j].way) / 2;
    if (s[j].way - s[i].way < s[i].radius * 0.5) next = middle;
    for (size_t k = i; k <= j; k++)
      if (s[k].way >= next - 1e-12) {
        out.disc(s[k].at, s[k].radius * 0.97);
        next = s[k].way + s[k].radius * 0.5;
        if (next > s[j].way) break;
      }
  }
}

}  // namespace

qc_ink_status inkFromStrokes(const qc_ink_point *points, const int *lengths, int strokes, double nib, InkShape &out) {
  if (strokes == 0) return QC_INK_NOTHING;
  if (!points || !lengths || strokes < 0 || strokes > kMostPoints || !(nib >= 1e-6 && nib <= 1e6)) return QC_INK_ARGUMENT;
  int total = 0;
  for (int i = 0; i < strokes; i++) {
    if (lengths[i] < 0 || lengths[i] > kMostPoints - total) return QC_INK_ARGUMENT;
    total += lengths[i];
  }
  double way = 0;
  for (int i = 0; i < total; i++) {
    if (!(std::fabs(points[i].x) <= nib * 1e5 && std::fabs(points[i].y) <= nib * 1e5)) return QC_INK_ARGUMENT;
    if (i) way += std::hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y);
  }
  if (way > nib * 1e6) return QC_INK_ARGUMENT;  // no signature, and it would take forever
  for (int i = 0, at = 0; i < strokes; at += lengths[i++])
    if (lengths[i]) drawStroke(points + at, lengths[i], nib, out);
  return out.steps.empty() ? QC_INK_NOTHING : QC_INK_OK;
}

}  // namespace qc
