// Draws, types and photographs made-up signatures, and measures the shapes that come out.
// usage: ink_test [--fuzz COUNT]
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <functional>
#include <iterator>
#include <limits>
#include <random>
#include <string>
#include <vector>

#include "quire_ink.h"

static int gChecks = 0, gFailures = 0;

static bool check(bool ok, const std::string &what) {
  gChecks++;
  if (!ok) gFailures++, printf("FAILED %s\n", what.c_str());
  return ok;
}
static bool near(double got, double want, double by, const std::string &what) {
  return check(std::fabs(got - want) <= by, what + ": got " + std::to_string(got) + ", wanted " + std::to_string(want));
}

struct Spot {
  double x, y;
};

// A copy of what the engine returned, with its curves as short lines.
struct Shape {
  qc_ink_status status = QC_INK_INTERNAL;
  std::vector<qc_ink_step> steps;
  std::vector<std::vector<Spot>> loops;
  double w = 0, h = 0, x = 0, y = 0;

  Shape(qc_ink_status s, qc_ink *ink) : status(s) {
    if (!ink) return;
    qc_ink_get_size(ink, &w, &h);
    qc_ink_get_origin(ink, &x, &y);
    steps.resize(size_t(qc_ink_step_count(ink)));
    qc_ink_get_steps(ink, steps.data());
    qc_ink_free(ink);
    for (auto &s : steps) {
      if (s.verb == QC_INK_MOVE) loops.push_back({{s.x[0] + x, s.y[0] + y}});
      if (s.verb == QC_INK_LINE) loops.back().push_back({s.x[0] + x, s.y[0] + y});
      if (s.verb != QC_INK_CURVE) continue;
      const Spot a = loops.back().back();
      for (int i = 1; i <= 12; i++) {
        const double u = i / 12.0, v = 1 - u, c[4] = {v * v * v, 3 * v * v * u, 3 * v * u * u, u * u * u};
        loops.back().push_back({c[0] * a.x + c[1] * (s.x[0] + x) + c[2] * (s.x[1] + x) + c[3] * (s.x[2] + x),
                                c[0] * a.y + c[1] * (s.y[0] + y) + c[2] * (s.y[1] + y) + c[3] * (s.y[2] + y)});
      }
    }
  }
  int winding(double px, double py) const {
    int n = 0;
    for (auto &l : loops)
      for (size_t i = 0; i < l.size(); i++) {
        const Spot a = l[i], b = l[(i + 1) % l.size()];
        if ((a.y <= py) != (b.y <= py) && a.x + (b.x - a.x) * (py - a.y) / (b.y - a.y) > px) n += b.y > a.y ? 1 : -1;
      }
    return n;
  }
  // How much of each pixel is covered, from 0 to 1, for a picture that starts at 0, 0.
  std::vector<float> draw(int width, int height) const {
    std::vector<float> out(size_t(width) * size_t(height));
    constexpr int kFine = 4;
    std::vector<std::pair<double, int>> cuts;
    for (int row = 0; row < height * kFine; row++) {
      const double py = (row + 0.5) / kFine;
      cuts.clear();
      for (auto &l : loops)
        for (size_t i = 0; i < l.size(); i++) {
          const Spot a = l[i], b = l[(i + 1) % l.size()];
          if ((a.y <= py) != (b.y <= py)) cuts.push_back({a.x + (b.x - a.x) * (py - a.y) / (b.y - a.y), b.y > a.y ? 1 : -1});
        }
      std::sort(cuts.begin(), cuts.end());
      int n = 0;
      for (size_t i = 0; i + 1 < cuts.size(); i++) {
        n += cuts[i].second;
        if (!n) continue;
        const double from = std::clamp(cuts[i].first, 0.0, double(width)), to = std::clamp(cuts[i + 1].first, 0.0, double(width));
        for (int p = int(from); p < to; p++)
          out[size_t(row / kFine) * size_t(width) + size_t(p)] += float((std::min(to, p + 1.0) - std::max(from, double(p))) / kFine);
      }
    }
    return out;
  }
  // The box has to fit, every number has to be finite, and every outline closed.
  void sound(const std::string &what) const {
    double x0 = 1e300, y0 = 1e300, x1 = -1e300, y1 = -1e300;
    bool finite = true, order = true, open = false;
    for (auto &s : steps) {
      const int n = s.verb == QC_INK_CURVE ? 3 : s.verb == QC_INK_CLOSE ? 0 : 1;
      for (int i = 0; i < n; i++) finite &= std::isfinite(s.x[i]) && std::isfinite(s.y[i]);
      order &= (s.verb == QC_INK_MOVE) != open;
      open = s.verb != QC_INK_CLOSE;
    }
    for (auto &l : loops)
      for (auto &p : l) x0 = std::min(x0, p.x), x1 = std::max(x1, p.x), y0 = std::min(y0, p.y), y1 = std::max(y1, p.y);
    check(finite && order && !open, what + ": the steps are well-formed");
    const double by = 0.01 * std::max(w, h) + 1e-9;
    check(std::fabs(x0 - x) < by && std::fabs(y0 - y) < by && std::fabs(x1 - x - w) < by && std::fabs(y1 - y - h) < by,
          what + ": the box fits");
  }
};

// ---- Strokes ---------------------------------------------------------------

using Strokes = std::vector<std::vector<qc_ink_point>>;

static Shape drawn(const Strokes &strokes, double nib) {
  std::vector<qc_ink_point> points;
  std::vector<int> lengths;
  for (auto &s : strokes) points.insert(points.end(), s.begin(), s.end()), lengths.push_back(int(s.size()));
  qc_ink *ink = nullptr;
  const qc_ink_status status = qc_ink_from_strokes(points.data(), lengths.data(), int(lengths.size()), nib, &ink);
  return Shape(status, ink);
}

static std::vector<qc_ink_point> trace(int n, double seconds, const std::function<Spot(double)> &f) {
  std::vector<qc_ink_point> out;
  for (int i = 0; i < n; i++) {
    const double u = n > 1 ? double(i) / (n - 1) : 0;
    const Spot p = f(u);
    out.push_back({p.x, p.y, u * seconds, -1});
  }
  return out;
}

// Looks like writing: loops that move to the right, and a line below.
static Strokes signature(double size) {
  return {trace(300, 2.5, [=](double u) {
            return Spot{size * (u * 9 + 0.55 * std::sin(u * 50)), size * (-std::cos(u * 50) * (0.9 + 0.5 * std::sin(u * 11)) + 2)};
          }),
          trace(120, 0.5, [=](double u) { return Spot{size * (9.3 - 9 * u), size * (4.1 + 0.3 * std::sin(u * 5))}; }),
          {{size * 4, size * -0.3, 0, -1}}};
}

static double distanceTo(const std::vector<qc_ink_point> &s, double x, double y) {
  double best = 1e300;
  for (size_t i = 0; i < s.size(); i++) {
    const auto &a = s[i], &b = s[std::min(i + 1, s.size() - 1)];
    const double dx = b.x - a.x, dy = b.y - a.y, l = dx * dx + dy * dy;
    const double u = l > 0 ? std::clamp(((x - a.x) * dx + (y - a.y) * dy) / l, 0.0, 1.0) : 0;
    best = std::min(best, std::hypot(a.x + u * dx - x, a.y + u * dy - y));
  }
  return best;
}

// The line has no holes and doesn't leave the points.
static void follows(const std::string &what, const Strokes &strokes, double nib, double slack = 0.3) {
  const Shape s = drawn(strokes, nib);
  if (!check(s.status == QC_INK_OK, what + ": works")) return;
  s.sound(what);
  int holes = 0;
  for (auto &stroke : strokes)
    for (size_t i = 0; i < stroke.size(); i++) {
      // The curve may pass a point at a distance, so some ink has to be near it.
      bool ink = s.winding(stroke[i].x, stroke[i].y) != 0;
      for (auto &l : s.loops)
        for (size_t k = 0; k < l.size() && !ink; k++) ink = std::hypot(l[k].x - stroke[i].x, l[k].y - stroke[i].y) < nib * slack;
      holes += !ink;
    }
  check(holes == 0, what + ": ink at every point, but not at " + std::to_string(holes));
  double off = 0, gap = 0;  // between points far apart, the curve may swing out a little
  for (auto &stroke : strokes)
    for (size_t i = 1; i < stroke.size(); i++) {
      const auto &a = stroke[i - 1], &b = stroke[i];
      gap = std::max(gap, std::hypot(b.x - a.x, b.y - a.y));
    }
  for (auto &l : s.loops)
    for (auto &p : l) {
      double d = 1e300;
      for (auto &stroke : strokes) d = std::min(d, distanceTo(stroke, p.x, p.y));
      off = std::max(off, d);
    }
  check(off < nib * (0.75 + slack) + gap * 0.3, what + ": ink only near the points, but " + std::to_string(off / nib) + " nibs away");
}

static void testStrokes() {
  follows("signature", signature(20), 3);
  follows("line", {trace(40, 0.4, [](double u) { return Spot{u * 100, 5}; })}, 2);
  follows("there and back", {trace(61, 0.6, [](double u) { return Spot{50 * std::fabs(std::fmod(u * 4, 2) - 1), 0}; })}, 3, 0.5);
  follows("sharp turn", {trace(41, 0.5, [](double u) { return u < 0.5 ? Spot{u * 60, u * 160} : Spot{u * 60, 160 - u * 160}; })}, 3);
  follows("right angle", {trace(41, 0.5, [](double u) { return u < 0.5 ? Spot{u * 100, 0} : Spot{50, u * 100 - 50}; })}, 4);
  for (double r : {0.5, 1.0, 2.0, 4.0, 9.0})
    follows("loops of " + std::to_string(r),
            {trace(300, 2, [=](double u) { return Spot{u * 60 + r * std::cos(u * 40), r * std::sin(u * 40)}; })}, 3, 0.45);
  std::mt19937 rng(5);
  std::normal_distribution<double> noise(0, 0.4);
  const auto wave = [](double u) { return Spot{u * 150, 20 * std::sin(u * 9)}; };
  auto shaky = trace(400, 3.3, wave);
  for (auto &p : shaky) p.x += noise(rng), p.y += noise(rng);
  follows("trembling", {shaky}, 3, 0.6);
  // Evened out, it is hardly longer than without the trembling.
  auto around = [](const Shape &s) {
    double l = 0;
    for (auto &p : s.loops)
      for (size_t i = 1; i < p.size(); i++) l += std::hypot(p[i].x - p[i - 1].x, p[i].y - p[i - 1].y);
    return l;
  };
  check(around(drawn({shaky}, 3)) < around(drawn({trace(400, 3.3, wave)}, 3)) * 1.02, "trembling is evened out");

  const Shape dot = drawn({{{10, 20, 0, -1}}}, 3);
  check(dot.status == QC_INK_OK && dot.w > 2.5 && dot.w < 4.5, "a point is a dot");
  near(dot.w, dot.h, 1e-6, "a dot is round");
  near(dot.x + dot.w / 2, 10, 1e-6, "a dot is where the point is");
  const Shape twice = drawn({{{10, 20, 0, -1}, {10, 20, 0.1, -1}}}, 3);
  near(twice.w, dot.w, 1e-9, "two equal points are a dot");
  follows("two points", {{{0, 0, 0, -1}, {30, 10, 0.1, -1}}}, 3);
  follows("a tiny dash", {{{0, 0, 0, -1}, {1.2, 0, 0.02, -1}}}, 3);
  check(drawn({{{0, 0, 0, -1}, {20, -60, 0.1, -1}, {30, 0, 0.2, -1}, {50, -60, 0.3, -1}, {60, 0, 0.4, -1}}}, 3).h < 72,
        "a curve through few points doesn't swing out");

  // Fast is thin, slow is wide, and force counts.
  auto middle = [](double seconds, double force) {
    auto s = trace(60, seconds, [](double u) { return Spot{u * 120, 0}; });
    for (auto &p : s) p.force = force;
    return drawn({s}, 3).h;
  };
  check(middle(0.08, -1) < middle(3, -1) * 0.8, "a fast line is thinner");
  check(middle(0.5, 0.1) < middle(0.5, 0.9) * 0.7, "a light line is thinner");
  check(middle(0.08, -1) > 1.2 && middle(5, -1) < 4.5, "the width stays close to the nib");

  const Shape a = drawn(signature(20), 3), b = drawn(signature(20), 3);
  bool equal = a.steps.size() == b.steps.size();
  for (size_t i = 0; equal && i < a.steps.size(); i++)
    equal = a.steps[i].verb == b.steps[i].verb && !memcmp(a.steps[i].x, b.steps[i].x, sizeof a.steps[i].x) &&
            !memcmp(a.steps[i].y, b.steps[i].y, sizeof a.steps[i].y);
  check(equal, "the same strokes give the same shape");
  check(a.steps.size() < 700, "the shape is small, but has " + std::to_string(a.steps.size()) + " steps");
  const Shape large = drawn(signature(2000), 300);
  near(large.w / a.w, 100, 0.01, "the unit doesn't matter");

  auto strokes = signature(20);
  strokes[0] = trace(500, 4, [](double u) { return Spot{20 * (u * 9 + 0.55 * std::sin(u * 80)), 20 * std::cos(u * 80)}; });
  double best = 1e9;
  for (int i = 0; i < 20; i++) {
    const auto start = std::chrono::steady_clock::now();
    qc_ink *ink = nullptr;
    const int n = int(strokes[0].size());
    qc_ink_from_strokes(strokes[0].data(), &n, 1, 3, &ink);
    best = std::min(best, std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count());
    qc_ink_free(ink);
  }
  printf("500 points: %.2f ms\n", best);

  // ---- What nobody should pass ----
  const double nan = std::nan(""), inf = std::numeric_limits<double>::infinity();
  qc_ink *ink = reinterpret_cast<qc_ink *>(8);
  const qc_ink_point p[3] = {{0, 0, 0, -1}, {5, 5, 0.1, -1}, {9, 0, 0.2, -1}};
  int n = 3;
  check(qc_ink_from_strokes(p, &n, 1, 3, nullptr) == QC_INK_ARGUMENT, "no place for the result");
  check(qc_ink_from_strokes(nullptr, &n, 1, 3, &ink) == QC_INK_ARGUMENT && !ink, "no points");
  check(qc_ink_from_strokes(p, nullptr, 1, 3, &ink) == QC_INK_ARGUMENT, "no lengths");
  check(qc_ink_from_strokes(p, &n, 0, 3, &ink) == QC_INK_NOTHING, "no strokes");
  check(qc_ink_from_strokes(p, &n, -1, 3, &ink) == QC_INK_ARGUMENT, "fewer than no strokes");
  for (double nib : {0.0, -1.0, nan, inf, 1e300, 1e-300}) check(qc_ink_from_strokes(p, &n, 1, nib, &ink) == QC_INK_ARGUMENT, "a bad nib");
  for (int count : {-1, std::numeric_limits<int>::min(), std::numeric_limits<int>::max()})
    check(qc_ink_from_strokes(p, &count, 1, 3, &ink) == QC_INK_ARGUMENT, "a bad length");
  const int sum[2] = {std::numeric_limits<int>::max(), std::numeric_limits<int>::max()};
  check(qc_ink_from_strokes(p, sum, 2, 3, &ink) == QC_INK_ARGUMENT, "lengths that overflow");
  n = 0;
  check(qc_ink_from_strokes(p, &n, 1, 3, &ink) == QC_INK_NOTHING, "an empty stroke");
  for (double bad : {nan, inf, -inf, 1e300}) {
    check(drawn({{{bad, 0, 0, -1}, {1, 1, 0, -1}}}, 3).status == QC_INK_ARGUMENT, "a bad place");
    auto s = trace(30, 1, [](double u) { return Spot{u * 50, u * 20}; });
    for (size_t i = 0; i < s.size(); i += 3) s[i].time = bad, s[i].force = bad;
    follows("a bad time and force", {s}, 3);
  }
  qc_ink_free(nullptr);
  double w = 1, h = 1;
  qc_ink_get_size(nullptr, &w, &h);
  check(w == 0 && h == 0 && qc_ink_step_count(nullptr) == 0, "nothing has no size");
}

static void fuzzStrokes(int count) {
  for (int seed = 0; seed < count; seed++) {
    std::mt19937 rng{unsigned(seed)};
    auto pick = [&](int n) { return int(rng() % unsigned(n)); };
    Strokes strokes;
    const double scale = std::pow(10.0, pick(6) - 3), nib = scale * (0.1 + pick(60) / 10.0);
    for (int i = pick(4) + 1; i > 0; i--) {
      std::vector<qc_ink_point> s;
      qc_ink_point p{scale * pick(100), scale * pick(100), 0, -1};
      const int kind = pick(4);
      for (int k = pick(60) + 1; k > 0; k--) {
        s.push_back(p);
        if (pick(5) == 0) continue;  // the same again
        if (kind == 0) p.x += scale * (pick(21) - 10), p.y += scale * (pick(21) - 10);
        if (kind == 1) p.x += scale * (pick(3) - 1) * 10;  // back and forth on one line
        if (kind == 2) p.x = scale * pick(100), p.y = scale * pick(100);
        if (kind == 3) p.x += scale * 1e-9 * pick(3), p.y += scale * pick(2);
        p.time += pick(3) * 0.008;
        p.force = pick(3) ? -1 : pick(100) / 99.0;
      }
      strokes.push_back(s);
    }
    follows("strokes " + std::to_string(seed), strokes, nib, 1.3);  // at this scale, nonsense is trembling
  }
}

// ---- Text ------------------------------------------------------------------

static std::string slurp(const char *path) {
  std::ifstream f(path, std::ios::binary);
  return {std::istreambuf_iterator<char>(f), {}};
}

static Shape typed(const std::string &font, const char *text, std::string *missing = nullptr) {
  qc_ink *ink = nullptr;
  char letter[8] = "?";
  const qc_ink_status s = qc_ink_from_text(reinterpret_cast<const uint8_t *>(font.data()), font.size(), 0, text, &ink, letter);
  if (missing) *missing = letter;
  return Shape(s, ink);
}

static void testText(int fuzz) {
  check(typed("no font", "A").status == QC_INK_ARGUMENT, "no font at all");
  check(typed("", "A").status == QC_INK_ARGUMENT, "an empty font");
  const char *const fonts[] = {"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
                               "/usr/share/fonts/opentype/urw-base35/NimbusSans-Regular.otf"};
  for (const char *path : fonts) {
    const std::string font = slurp(path);
    if (font.empty()) {
      printf("SKIPPED %s isn't here\n", path);
      continue;
    }
    for (const char *text : {"Maria Keller", "J. R. \xC3\x85ngstr\xC3\xB6m", "\xC5\xBD" "eljka \xC4\x8Covi\xC4\x87"}) {
      const Shape s = typed(font, text);
      check(s.status == QC_INK_OK, std::string("types ") + text);
      s.sound(text);
    }
    // An O is a ring: ink, a hole, ink.
    const Shape o = typed(font, "O");
    const double y = o.y + o.h / 2;
    check(o.winding(o.x + o.w * 0.05, y) && !o.winding(o.x + o.w / 2, y) && o.winding(o.x + o.w * 0.95, y), "O has a hole");
    check(o.y < 0 && o.y + o.h < o.h * 0.1, "text stands on its baseline");
    check(typed(font, "AVAV").w < 4 * typed(font, "A").w, "letters are kerned");
    // A combining mark becomes part of its letter.
    near(typed(font, "e\xCC\x81").w, typed(font, "\xC3\xA9").w, 1, "a letter with a combining mark");
    std::string missing;
    const std::string han = "\xE6\xBC\xA2";
    check(typed(font, ("Li " + han).c_str(), &missing).status == QC_INK_MISSING_LETTER && missing == han, "names the missing letter");
    check(typed(font, "Anna", &missing).status == QC_INK_OK && missing.empty(), "nothing is missing");
    check(typed(font, "").status == QC_INK_NOTHING && typed(font, " \t\n").status == QC_INK_NOTHING, "blanks are nothing");
    check(typed(font, "a\xFF").status == QC_INK_ARGUMENT, "broken text");
    check(typed(font, std::string(100000, 'a').c_str()).status == QC_INK_ARGUMENT, "a book");
    qc_ink *ink = nullptr;
    const auto *bytes = reinterpret_cast<const uint8_t *>(font.data());
    check(qc_ink_from_text(bytes, font.size(), 0, nullptr, &ink, nullptr) == QC_INK_ARGUMENT, "no text");
    check(qc_ink_from_text(nullptr, 5, 0, "a", &ink, nullptr) == QC_INK_ARGUMENT, "no bytes");
    check(qc_ink_from_text(bytes, font.size(), 7, "a", &ink, nullptr) == QC_INK_ARGUMENT, "no such face");
    check(qc_ink_from_text(bytes, font.size(), -1, "a", &ink, nullptr) == QC_INK_ARGUMENT, "a negative face");
    for (int seed = 0; seed < fuzz; seed++) {
      std::mt19937 rng{unsigned(seed)};
      std::string broken = font;
      for (int i = 0; i < 40; i++) broken[rng() % (i % 2 ? broken.size() : 2000)] = char(rng());
      if (seed % 3 == 0) broken.resize(rng() % broken.size());
      typed(broken, "Maria \xC3\x85");  // must only return
      gChecks++;
    }
  }
}

// ---- Photo -----------------------------------------------------------------

struct Photo {
  int w, h;
  std::vector<uint8_t> px;
  Photo(int width, int height) : w(width), h(height), px(size_t(width) * size_t(height)) {}
  Shape read() const {
    qc_ink *ink = nullptr;
    const qc_ink_status s = qc_ink_from_photo(px.data(), w, h, w, &ink);
    return Shape(s, ink);
  }
};

struct Scene {
  double grain = 0.012, slope = 0.35, shadow = 0, rule = 0, upright = 0, ink = 0.2;
  bool table = false;
};

// Ink on paper in uneven light. `cover` says how much of each pixel the ink covers.
static Photo photograph(const std::vector<float> &cover, int w, int h, const Scene &c) {
  Photo out(w, h);
  std::mt19937 rng(3);
  std::normal_distribution<double> noise(0, 1);
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      double light = 0.85 * (1 - c.slope * x / w) * (1 - 0.3 * c.slope * y / h);
      if (c.shadow > 0) light *= 1 - c.shadow / (1 + std::exp((w * 0.5 + 0.2 * h - x - 0.4 * y) / 12));
      double paper = 1;
      auto line = [&](double at, double step) { return std::clamp(1.8 - std::fabs(std::fmod(at, step) - step / 2), 0.0, 1.0); };
      if (c.rule > 0) paper *= 1 - c.rule * line(y + 0.05 * x + 1000, 61);
      if (c.upright > 0) paper *= 1 - c.upright * line(x - 0.05 * y + 1000, 61);
      double v = light * paper * (1 - (1 - c.ink) * double(cover[size_t(y) * size_t(w) + size_t(x)]));
      if (c.table && (x < w * 0.08 || y > h * 0.9)) v = light * (0.25 + 0.08 * std::sin(y * 0.3 + 3 * std::sin(x * 0.02)));
      v += c.grain * noise(rng) * std::sqrt(std::max(v, 0.02));
      out.px[size_t(y) * size_t(w) + size_t(x)] = uint8_t(std::lround(255 * std::pow(std::clamp(v, 0.0, 1.0), 1 / 2.2)));
    }
  return out;
}

static void testPhoto() {
  const int w = 1600, h = 1200;
  Strokes strokes = signature(70);
  for (auto &s : strokes)
    for (auto &p : s) p.x += 450, p.y += 420;
  const std::vector<float> truth = drawn(strokes, 9).draw(w, h), none(truth.size());
  double all = 0;
  for (float v : truth) all += v;
  const std::pair<const char *, Scene> scenes[] = {
      {"plain", {}},
      {"grainy", {0.05}},
      {"shadow", {0.012, 0.3, 0.5}},
      {"ruled", {0.012, 0.35, 0, 0.3}},
      {"squared", {0.012, 0.35, 0, 0.3, 0.3}},
      {"dark rules", {0.012, 0.35, 0, 0.7}},
      {"squared in shadow", {0.015, 0.3, 0.5, 0.3, 0.3}},
      {"pale ink", {0.012, 0.35, 0, 0, 0, 0.55}},
      {"table", {0.012, 0.35, 0, 0, 0, 0.2, true}},
  };
  for (auto &[name, scene] : scenes) {
    const std::string what = name;
    const Shape s = photograph(truth, w, h, scene).read();
    if (!check(s.status == QC_INK_OK, what + ": finds the signature, but says " + std::to_string(s.status))) continue;
    s.sound(what);
    const std::vector<float> got = s.draw(w, h);
    double both = 0, ink = 0;
    for (size_t i = 0; i < got.size(); i++) both += std::min(got[i], truth[i]), ink += got[i];
    printf("%-18s found %.3f, false %.3f, %zu steps\n", name, both / all, 1 - both / ink, s.steps.size());
    check(both / all > 0.96, what + ": finds all ink");
    check(1 - both / ink < 0.05, what + ": finds only ink");
    const qc_ink_status empty = photograph(none, w, h, scene).read().status;
    check(empty == QC_INK_NOTHING, what + " without ink: nothing, but says " + std::to_string(empty));
  }
  // A page full of writing isn't a signature.
  std::vector<float> page(truth.size());
  for (int y = 100; y < h - 100; y++)
    for (int x = 100; x < w - 100; x++)
      page[size_t(y) * size_t(w) + size_t(x)] = y / 12 % 3 == 0 && x / 5 % 3 == 0 && (x / 15 * 7 + y / 36 * 3) % 5;
  check(photograph(page, w, h, {}).read().status == QC_INK_UNCLEAR, "a page of print is unclear");
  Scene night;
  Photo dark = photograph(truth, w, h, night);
  for (auto &v : dark.px) v = uint8_t(v / 12);
  check(dark.read().status == QC_INK_UNCLEAR, "a dark photo is unclear");

  Photo huge(4032, 3024);
  const Photo small = photograph(truth, w, h, {0.012, 0.35, 0, 0.3, 0.3});
  for (int y = 0; y < huge.h; y++)
    for (int x = 0; x < huge.w; x++)
      huge.px[size_t(y) * size_t(huge.w) + size_t(x)] = small.px[size_t(y * h / huge.h) * size_t(w) + size_t(x * w / huge.w)];
  const auto start = std::chrono::steady_clock::now();
  check(huge.read().status == QC_INK_OK, "12 megapixels");
  printf("12 megapixels: %.0f ms\n", std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count());

  // ---- What nobody should pass ----
  const int top = std::numeric_limits<int>::max();
  qc_ink *ink = nullptr;
  uint8_t one = 90;
  check(qc_ink_from_photo(nullptr, 10, 10, 10, &ink) == QC_INK_ARGUMENT, "no photo");
  check(qc_ink_from_photo(&one, 1, 1, 1, nullptr) == QC_INK_ARGUMENT, "no place for the result");
  check(qc_ink_from_photo(&one, 1, 1, 1, &ink) == QC_INK_NOTHING, "one pixel");
  check(qc_ink_from_photo(&one, top, top, top, &ink) == QC_INK_ARGUMENT, "a gigantic photo");
  check(qc_ink_from_photo(&one, 0, 5, 5, &ink) == QC_INK_ARGUMENT && qc_ink_from_photo(&one, 5, -5, 5, &ink) == QC_INK_ARGUMENT,
        "no size");
  check(qc_ink_from_photo(small.px.data(), 100, 100, 99, &ink) == QC_INK_ARGUMENT, "rows that overlap");
  // Rows with something between them.
  Photo wide(w + 37, h);
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w + 37; x++) wide.px[size_t(y) * size_t(w + 37) + size_t(x)] = x < w ? small.px[size_t(y * w + x)] : uint8_t(x * y);
  check(qc_ink_from_photo(wide.px.data(), w, h, w + 37, &ink) == QC_INK_OK, "a stride");
  const Shape padded(QC_INK_OK, ink), plain = small.read();
  check(padded.steps.size() == plain.steps.size() && padded.w == plain.w, "the stride makes no difference");
}

static void fuzzPhotos(int count) {
  for (int seed = 0; seed < count; seed++) {
    std::mt19937 rng{unsigned(seed)};
    auto pick = [&](int n) { return int(rng() % unsigned(n)); };
    const int kind = pick(6), longest = seed % 10 ? 400 : 4000;
    Photo p(1 + pick(longest), 1 + pick(seed % 10 ? 400 : 300));
    for (int y = 0; y < p.h; y++)
      for (int x = 0; x < p.w; x++) {
        uint8_t &v = p.px[size_t(y) * size_t(p.w) + size_t(x)];
        if (kind == 0) v = uint8_t(rng());
        if (kind == 1) v = 0;
        if (kind == 2) v = 255;
        if (kind == 3) v = (x / (seed % 7 + 1) + y / (seed % 5 + 1)) % 2 ? 255 : 0;
        if (kind == 4) v = uint8_t(200 - (x * y / 97) % 30);
        if (kind == 5) v = uint8_t(235 - pick(6));
      }
    for (int i = pick(8); i > 0; i--) {  // bars, some across the whole photo
      const int x0 = pick(p.w), y0 = pick(p.h), x1 = std::min(p.w, x0 + 1 + pick(pick(2) ? 9 : p.w)), y1 = std::min(p.h, y0 + 1 + pick(9));
      const uint8_t shade = uint8_t(pick(256));
      for (int y = y0; y < y1; y++)
        for (int x = x0; x < x1; x++) p.px[size_t(y) * size_t(p.w) + size_t(x)] = shade;
    }
    const Shape s = p.read();
    const bool answer = s.status == QC_INK_OK || s.status == QC_INK_NOTHING || s.status == QC_INK_UNCLEAR;
    check(answer, "photo " + std::to_string(seed) + " gives an answer");
    if (s.status == QC_INK_OK) s.sound("photo " + std::to_string(seed));
  }
}

int main(int argc, char **argv) {
  const int fuzz = argc > 2 && !strcmp(argv[1], "--fuzz") ? atoi(argv[2]) : 60;
  testStrokes();
  fuzzStrokes(fuzz * 5);
  testText(fuzz);
  testPhoto();
  fuzzPhotos(fuzz);
  printf("%d checks, %d failures\n", gChecks, gFailures);
  return gFailures != 0;
}
