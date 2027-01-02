// Outlines of ink on a photo: found between the pixels, evened out and drawn with curves.
#include "ink_photo.h"

namespace qc {

namespace {

// Where the picture changes its sign, as closed loops around what is above zero.
std::vector<std::vector<Point>> loopsOf(const Plane &p) {
  // Every crossing lies between two neighbouring pixels: number 2i to the right of pixel i, 2i + 1 below it.
  const int w = p.w, h = p.h;
  auto value = [&](int x, int y) { return x < 0 || y < 0 || x >= w || y >= h ? -1.f : p.at(x, y); };
  const int wide = w + 2;
  auto id = [&](int x, int y, int down) { return ((y + 1) * wide + (x + 1)) * 2 + down; };
  std::vector<int> next(size_t(wide) * size_t(h + 2) * 2, -1);
  auto pointOf = [&](int e) {
    const int x = e / 2 % wide - 1, y = e / 2 / wide - 1;
    const float a = value(x, y), b = e & 1 ? value(x, y + 1) : value(x + 1, y);
    const double t = std::clamp(double(a) / (double(a) - b), 0.0, 1.0);
    return e & 1 ? Point{x + 0.5, y + 0.5 + t} : Point{x + 0.5 + t, y + 0.5};
  };
  for (int y = -1; y < h; y++)
    for (int x = -1; x < w; x++) {
      const float a = value(x, y), b = value(x + 1, y), c = value(x + 1, y + 1), d = value(x, y + 1);
      const int kind = (a > 0) | (b > 0) << 1 | (c > 0) << 2 | (d > 0) << 3;
      if (kind == 0 || kind == 15) continue;
      const int top = id(x, y, 0), right = id(x + 1, y, 1), bottom = id(x, y + 1, 0), left = id(x, y, 1);
      auto link = [&](int from, int to) { next[size_t(from)] = to; };
      // The ink is always on the right hand.
      switch (kind) {
        case 1: link(top, left); break;
        case 2: link(right, top); break;
        case 3: link(right, left); break;
        case 4: link(bottom, right); break;
        case 6: link(bottom, top); break;
        case 7: link(bottom, left); break;
        case 8: link(left, bottom); break;
        case 9: link(top, bottom); break;
        case 11: link(right, bottom); break;
        case 12: link(left, right); break;
        case 13: link(top, right); break;
        case 14: link(left, top); break;
        default: {  // two corners across from each other: one line if the middle is ink
          const bool joined = a + b + c + d > 0;
          if (kind == 5) joined ? (link(top, right), link(bottom, left)) : (link(top, left), link(bottom, right));
          else joined ? (link(right, bottom), link(left, top)) : (link(right, top), link(left, bottom));
        }
      }
    }
  std::vector<std::vector<Point>> loops;
  for (size_t start = 0; start < next.size(); start++) {
    if (next[start] < 0) continue;
    std::vector<Point> loop;
    for (int e = int(start); next[size_t(e)] >= 0;) {
      loop.push_back(pointOf(e));
      const int to = next[size_t(e)];
      next[size_t(e)] = -1;
      e = to;
    }
    loops.push_back(std::move(loop));
  }
  return loops;
}

double areaOf(const std::vector<Point> &p) {
  double a = 0;
  for (size_t i = 0; i < p.size(); i++) a += cross(p[i], p[(i + 1) % p.size()]);
  return a / 2;
}

// Points about one pixel apart.
std::vector<Point> evenly(const std::vector<Point> &p) {
  double whole = 0;
  for (size_t i = 0; i < p.size(); i++) whole += length(p[(i + 1) % p.size()] - p[i]);
  const int n = std::max(8, int(whole));
  const double step = whole / n;
  std::vector<Point> out;
  double way = 0;
  for (size_t i = 0; i < p.size() && int(out.size()) < n; i++) {
    const Point a = p[i], b = p[(i + 1) % p.size()];
    const double l = length(b - a);
    while (int(out.size()) < n && way + l >= step * double(out.size()) && l > 0)
      out.push_back(a + (b - a) * ((step * double(out.size()) - way) / l));
    way += l;
  }
  return out;
}

void drawLoop(const std::vector<Point> &loop, double pen, Point origin, double scale, InkShape &out) {
  const std::vector<Point> p = evenly(loop);
  const int n = int(p.size());
  if (n < 8) return;
  // The smoothing knows no circles, so the loop goes round a little further on both sides.
  const int extra = std::min(n, 40);
  std::vector<Point> at;
  std::vector<double> t, waves;
  const double wave = std::clamp(pen * 2.4, 12.0, 28.0);
  const int arm = std::clamp(int(std::lround(pen * 0.5)), 3, 8);
  for (int i = -extra; i <= n + extra; i++) {
    auto get = [&](int k) { return p[size_t((k + 3 * n) % n)]; };
    const Point q = get(i);
    // Where lines meet, the edge turns sharply, and evening that out would leave webs between them.
    const double turn = std::fabs(std::atan2(cross(q - get(i - arm), get(i + arm) - q), dot(q - get(i - arm), get(i + arm) - q)));
    waves.push_back(wave + (3.5 - wave) * std::clamp((turn - 0.6) / 0.6, 0.0, 1.0));
    t.push_back(at.empty() ? 0 : t.back() + std::max(length(q - at.back()), 0.05));
    at.push_back(q);
  }
  const Spline s = smoothSpline(at, t, waves, 0.3, false);
  Trail trail;
  for (int i = 0; i < n; i++) {
    const size_t j = size_t(i + extra);
    for (double u : {0.0, 0.5}) trail.add(origin + s.place(j, u) * scale, unit(s.speed(j, u)));
  }
  trail.add(trail.at[0], trail.along[0]);
  out.move(trail.at[0]);
  fitCurves(trail, 0.1 * scale, out);
  out.close();
}

}  // namespace

double traceInk(const Plane &p, double pen, Point origin, double scale, InkShape &out) {
  std::vector<float> steep;
  for (auto &loop : loopsOf(p)) {
    const double area = areaOf(loop);
    // Grain leaves specks around the ink and holes in it.
    if (std::fabs(area) < std::max(3.0, pen * pen * (area > 0 ? 0.35 : 0.1))) continue;
    for (size_t i = 0; i < loop.size(); i += 5) {
      const int x = std::clamp(int(loop[i].x), 1, p.w - 2), y = std::clamp(int(loop[i].y), 1, p.h - 2);
      steep.push_back(std::hypot(p.at(x + 1, y) - p.at(x - 1, y), p.at(x, y + 1) - p.at(x, y - 1)) / 2);
    }
    drawLoop(loop, pen, origin, scale, out);
  }
  if (steep.empty()) return 0;
  std::nth_element(steep.begin(), steep.begin() + long(steep.size() / 2), steep.end());
  return steep[steep.size() / 2];
}

}  // namespace qc
