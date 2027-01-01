// Draws a page before and after, and makes sure that the marks are seen, in their colour and place, and nothing else.
#include <algorithm>
#include <cmath>
#include <cstring>
#include <set>

#include "marks.h"
#include "pages.h"

namespace qc {

namespace {

[[noreturn]] void wrong(const std::string &why) { throw MarksFailure{QC_ERR_VERIFY, "The saved file isn't right: " + why + "."}; }

// Part of a page that is pageW by pageH pixels large.
struct Window {
  int pageW, pageH, left, top, w, h;
};

// How much of each pixel is covered, from 0 to 1, within a part of a window. PDFium adds up what every pass of a line and
// every piece of a shape covers, so where two edges lie in one pixel, it gets more than the larger of them. Other
// programs don't, which makes no difference that can be seen.
struct Cover {
  int x = 0, y = 0, w = 0, h = 0;
  std::vector<float> v;
  std::vector<uint8_t> isWhole;  // covered by one pass alone
  Cover(const Rect &box, int width, int height) {
    const Rect r = box.cut({0, 0, double(width), double(height)});
    if (!(r.x1 > r.x0 && r.y1 > r.y0)) return;
    x = int(r.x0), y = int(r.y0);
    w = std::min(width, int(std::ceil(r.x1))) - x, h = std::min(height, int(std::ceil(r.y1))) - y;
    v.resize(size_t(w) * size_t(h));
    isWhole.resize(v.size());
  }
  size_t at(int column, int line) const { return size_t(line) * size_t(w) + size_t(column); }
  float *row(int line) { return &v[at(0, line)]; }
};

// These two have nothing in common with how PDFium draws, which is the point of them.

// Everything that is at most half a pen away from the line.
Cover traced(const Path &path, double pen, const Window &win) {
  const double r = std::max(pen, 1.0) / 2;  // PDFium draws no line thinner than a pixel
  Cover c(boxOf(path).grown(r + 1), win.w, win.h);
  if (c.v.empty()) return c;
  // The pass that touched a pixel last: how much it covers, and where along the line it came and left.
  struct Pass {
    float now = 0, first = 0;  // `first` of the pass at the beginning of a closed line
    double from = -1, to = -1;
  };
  std::vector<Pass> passes(c.v.size());
  double along = 0, begin = 0;
  constexpr double kGap = 1;
  auto piece = [&](Point a, Point b) {
    Rect box;
    box.add(a), box.add(b);
    box = box.grown(r + 1);
    const int x0 = std::max(c.x, int(std::floor(box.x0))), x1 = std::min(c.x + c.w, int(std::ceil(box.x1)));
    const int y0 = std::max(c.y, int(std::floor(box.y0))), y1 = std::min(c.y + c.h, int(std::ceil(box.y1)));
    const double dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy, end = along + std::sqrt(length);
    for (int y = y0; y < y1; y++)
      for (int x = x0; x < x1; x++) {
        const double px = x + 0.5 - a.x, py = y + 0.5 - a.y;
        const double t = length > 0 ? std::clamp((px * dx + py * dy) / length, 0.0, 1.0) : 0;
        // Round ends are drawn as polygons that stay up to an eighth of a pixel inside the circle.
        constexpr double kInside = 0.08;  // on average
        const double far = std::hypot(px - t * dx, py - t * dy) + (t <= 0 || t >= 1 ? std::min(kInside, 0.1 * r) : 0);
        if (far >= r + 0.5) continue;
        const float part = float(std::min(1.0, r + 0.5 - far));
        const size_t at = c.at(x - c.x, y - c.y);
        Pass &p = passes[at];
        if (p.to < along - kGap) {
          c.v[at] += p.now;
          p.now = 0;
          p.from = along;
        }
        p.now = std::max(p.now, part);
        p.to = end;
        if (p.from <= begin) p.first = p.now;
        c.isWhole[at] = c.isWhole[at] || part >= 1;
      }
    along = end;
  };
  for (size_t i = 0; i < path.size();) {
    size_t next = i + 1;
    while (next < path.size() && path[next].verb != QC_INK_MOVE) next++;
    const Path line(path.begin() + long(i), path.begin() + long(next));
    begin = along += 10;
    for (auto &p : passes) p.first = 0;
    flatten(line, 0.1, false, [&](Point a, Point b) {
      // In short pieces, so that a long slanted line doesn't look at every pixel of its box.
      const int n = int(std::clamp(distance(a, b) / 48, 1.0, 100000.0));
      for (int k = 0; k < n; k++) piece(mix(a, b, double(k) / n), mix(a, b, double(k + 1) / n));
    });
    // Where a closed line ends, it began: that is one pass, not two.
    if (line.back().verb == QC_INK_CLOSE)
      for (size_t k = 0; k < passes.size(); k++)
        if (const Pass &p = passes[k]; p.first > 0 && p.to >= along - kGap && p.from > begin) c.v[k] -= std::min(p.first, p.now);
    i = next;
  }
  for (size_t k = 0; k < passes.size(); k++) c.v[k] = std::min(c.v[k] + passes[k].now, 1.0f);
  return c;
}

// Everything that the path goes around, by the exact area of each pixel that is inside.
Cover filled(const Path &path, const Window &win) {
  Cover c(boxOf(path).grown(1), win.w, win.h);
  if (c.v.empty()) return c;
  // Each edge tells how much the sum of areas changes from one column to the next. Two more columns on each side take
  // in what lies outside.
  const size_t wide = size_t(c.w) + 6;
  std::vector<double> change(wide * size_t(c.h));
  flatten(path, 0.02, true, [&](Point a, Point b) {
    if (a.y == b.y) return;
    const double turn = a.y < b.y ? 1 : -1;
    if (turn < 0) std::swap(a, b);
    const double slope = (b.x - a.x) / (b.y - a.y), top = a.y - c.y, bottom = b.y - c.y;
    for (int y = std::max(0, int(std::floor(top))); y < c.h && y < bottom; y++) {
      const double from = std::max(top, double(y)), to = std::min(bottom, y + 1.0), high = (to - from) * turn;
      if (to <= from) continue;
      auto column = [&](double at) { return std::clamp(a.x - c.x + 2 + (at - top) * slope, 0.0, c.w + 4.0); };
      double x0 = column(from), x1 = column(to);
      if (x0 > x1) std::swap(x0, x1);
      double *row = &change[size_t(y) * wide];
      // The area to the right of the edge, pixel by pixel.
      double before = 0;
      for (int x = int(x0);; x++) {
        double area = 1;  // of this pixel, for a whole row of height 1
        if (x < x1) {
          const double l = std::max(x0, double(x)), r = std::min(x1, x + 1.0), run = x1 - x0;
          const double passed = run > 0 ? (l - x0) / run : 1, here = run > 0 ? (r - l) / run : 0;
          area = run > 0 ? passed + here * (x + 1 - (l + r) / 2) : x + 1 - x0;
        } else if (x1 == x0 && x == int(x0)) {
          area = x + 1 - x0;
        }
        row[x] += high * (area - before);
        before = area;
        if (x >= x1) break;
      }
      if (before < 1) row[int(std::floor(x1)) + 1] += high * (1 - before);
    }
  });
  for (int y = 0; y < c.h; y++) {
    double sum = 0;
    for (int x = 0; x < c.w + 2; x++) {
      sum += change[size_t(y) * wide + size_t(x)];
      if (x < 2) continue;
      c.v[c.at(x - 2, y)] = float(std::min(std::fabs(sum), 1.0));
      c.isWhole[c.at(x - 2, y)] = std::fabs(sum) > 0.9999;
    }
  }
  for (auto &v : c.v)
    if (v < 1e-5f) v = 0;
  return c;
}

// An opacity as it is kept in a byte.
float inByte(float v) { return std::floor(v * 255 + 0.001f) / 255; }

class Painter {
 public:
  Painter(const MarksCheck &in, const PageExpected &page) : in_(in), page_(page), before_(in.before), after_(in.after) {
    Matrix m;
    if (!pageGeometry(*after_.pdf, page.page, m, &frame_, &rotate_)) wrong("a page is missing");
    toView_ = m;
    double w = 0, h = 0, u = 0, v = 0;
    if (!after_.view->pageSize(page.page, w, h) || !before_.view->pageSize(page.page, u, v) || w != u || h != v) wrong("the size of a page changed");
    const bool sideways = rotate_ % 180 != 0;
    wide_ = sideways ? frame_.y1 - frame_.y0 : frame_.x1 - frame_.x0, high_ = sideways ? frame_.x1 - frame_.x0 : frame_.y1 - frame_.y0;
    if (std::fabs(w - wide_) > 0.01 + 1e-5 * wide_ || std::fabs(h - high_) > 0.01 + 1e-5 * high_) wrong("PDFium shows another part of a page");
    list_ = annotationsOf(after_.pdf->getAllPages()[size_t(page.page)]);
    hidden_.assign(page.gone.begin(), page.gone.end());
    for (auto &e : page.marks)
      if (e.origin >= 0) hidden_.push_back(e.origin);
    for (auto &a : annotationsOn(after_.pdf->getAllPages()[size_t(page.page)]))
      for (auto &e : page.marks)
        if (a.id == e.mark.id) items_.push_back(prepare(e, a));
  }

  void run() {
    // The whole page once. A second look from nearby only where thin lines need it.
    constexpr double kPixels = 1.5e6;
    const double scale = std::min({2.0, std::sqrt(kPixels / (wide_ * high_)), 16000 / wide_, 16000 / high_});
    const int w = std::max(1, int(std::lround(wide_ * scale))), h = std::max(1, int(std::lround(high_ * scale)));
    const Window all{w, h, 0, 0, w, h};
    Image old;
    if (hidden_.empty() && before_.shown.page == page_.page && before_.shown.image.w == w && before_.shown.image.h == h) old = before_.shown.image;
    else old = before_.view->picture(page_.page, w, h, 0, 0, w, h, hidden_);
    Image now = after_.view->picture(page_.page, w, h, 0, 0, w, h);
    if (old.px.empty() || now.px.empty()) throw MarksFailure{QC_ERR_REFUSED, "This page can't be drawn, so the result couldn't be checked."};
    bool isFine = true;
    for (auto &i : items_)
      if (i.detail > 1.15 * scale) isFine = false;
    compare(old, now, all, isFine);
    if (!isFine)
      for (auto &win : closer(scale)) {
        Image p = before_.view->picture(page_.page, win.pageW, win.pageH, win.left, win.top, win.w, win.h, hidden_);
        Image q = after_.view->picture(page_.page, win.pageW, win.pageH, win.left, win.top, win.w, win.h);
        if (p.px.empty() || q.px.empty()) wrong("a page can't be drawn");
        compare(p, q, win, true);
      }
    in_.out.pages_compared++;
    after_.shown = {page_.page, std::move(now)};
  }

 private:
  struct Item {
    const Expected *e;
    int index;
    Drawing drawing;
    Rect box;           // as displayed
    double detail = 0;  // pixels per point that it takes to see it well
    Image picture;
    std::unique_ptr<View> alone;
    bool isBlendKnown = true, mayMultiply = false;
  };

  Item prepare(const Expected &e, const Annotation &a) {
    Item i;
    i.e = &e;
    i.index = a.index;
    Object o = a.object;
    const Rect rect = *rectOf(o.getKey("/Rect"));
    for (double x : {rect.x0, rect.x1})
      for (double y : {rect.y0, rect.y1}) i.box.add(toView_.apply(x, y));
    const double least = std::min(i.box.x1 - i.box.x0, i.box.y1 - i.box.y0);
    if (e.look == Expected::Drawn) {
      i.drawing = drawForFile(e.mark);
      const Rect drawn = i.drawing.box();
      if (!(i.box.x0 <= drawn.x0 + 0.01 && i.box.y0 <= drawn.y0 + 0.01 && i.box.x1 >= drawn.x1 - 0.01 && i.box.y1 >= drawn.y1 - 0.01) && e.mark.kind != QC_MARK_STAMP)
        wrong("a mark is larger than its frame");
      for (auto &l : i.drawing.layers) i.detail = std::max(i.detail, l.pen > 0 ? 2.5 / l.pen : 1.0);
      if (e.mark.kind == QC_MARK_STAMP) i.detail = std::clamp(150 / std::max(least, 0.1), 1.0, 8.0);
    } else if (e.look == Expected::Pictured) {
      i.detail = std::clamp(150 / std::max(least, 0.1), 1.0, 6.0);
    } else {
      i.detail = std::clamp(60 / std::max(least, 0.1), 1.0, 4.0);
      i.alone = std::make_unique<View>(onItsOwn(o, frame_, rotate_), "");
      if (!i.alone->ok()) wrong("a mark can't be drawn on its own");
      // PDFium gives a highlight without a look one that multiplies.
      i.mayMultiply = e.mark.multiply;
      for (auto &mode : blendModes(lookOf(o))) i.isBlendKnown = i.isBlendKnown && (mode == "/Normal" || mode == "/Compatible" || mode == "/Multiply");
    }
    i.detail = std::min(i.detail, 8.0);
    return i;
  }

  std::vector<Window> closer(double scale) const {
    constexpr double kMost = 4e6;
    std::vector<Window> out;
    auto add = [&](Rect box, double zoom) {
      box = box.grown(4).cut({0, 0, wide_, high_});
      if (!(box.x1 > box.x0 && box.y1 > box.y0)) return;
      zoom = std::min({zoom, std::sqrt(kMost / ((box.x1 - box.x0) * (box.y1 - box.y0))), (1 << 20) / wide_, (1 << 20) / high_});
      const int pageW = std::max(1, int(std::lround(wide_ * zoom))), pageH = std::max(1, int(std::lround(high_ * zoom)));
      const double sx = pageW / wide_, sy = pageH / high_;
      const int left = int(box.x0 * sx), top = int(box.y0 * sy);
      out.push_back({pageW, pageH, left, top, std::min(pageW, int(std::ceil(box.x1 * sx))) - left, std::min(pageH, int(std::ceil(box.y1 * sy))) - top});
    };
    Rect all;
    double finest = 0;
    for (auto &i : items_) {
      if (i.detail <= 1.15 * scale) continue;
      all.add(i.box.cut({0, 0, wide_, high_}));
      finest = std::max(finest, i.detail);
      const double zoom = i.detail;
      const Rect box = i.box.cut({0, 0, wide_, high_});
      const double area = (box.x1 - box.x0) * (box.y1 - box.y0) * zoom * zoom;
      if (area <= kMost || i.drawing.layers.empty() || i.drawing.layers[0].pen <= 0) {
        add(box, zoom);
        continue;
      }
      // A thin line across a large part of the page: only where it goes.
      const double tile = 700 / zoom;
      std::set<std::pair<int, int>> tiles;
      for (auto &l : i.drawing.layers)
        flatten(l.path, 1, false, [&](Point a, Point b) {
          const int n = int(std::clamp(std::ceil(distance(a, b) / (tile / 4)), 1.0, 10000.0));
          for (int k = 0; k <= n; k++) {
            const Point p = mix(a, b, double(k) / n);
            if (p.x >= 0 && p.y >= 0 && p.x < wide_ && p.y < high_) tiles.emplace(int(p.x / tile), int(p.y / tile));
          }
        });
      if (tiles.size() > 12) add(box, zoom);
      else
        for (auto &[x, y] : tiles) add({x * tile, y * tile, (x + 1) * tile, (y + 1) * tile}, zoom);
    }
    if (out.size() > 24) out.clear(), add(all, finest);
    return out;
  }

  // Judges every pixel outside the marks, and with `isFine` those inside too.
  void compare(const Image &old, const Image &now, const Window &win, bool isFine) {
    const size_t n = size_t(win.w) * size_t(win.h);
    std::vector<float> want(n * 3), other;  // `other` if a part of a mark could be mixed with the page in two ways
    for (size_t i = 0; i < n; i++)
      for (size_t c = 0; c < 3; c++) want[i * 3 + c] = old.px[i * 4 + c];
    if (std::any_of(items_.begin(), items_.end(), [](const Item &i) { return i.mayMultiply; })) other = want;
    std::vector<uint8_t> near(n), edge(n), masked(n), rough(n);
    const double sx = win.pageW / wide_, sy = win.pageH / high_;
    const Matrix pixels{sx, 0, 0, sy, double(-win.left), double(-win.top)};
    auto blocked = [&](const Rect &box, auto &&visit) {
      Rect r;
      r.add(pixels.apply(box.x0, box.y0));
      r.add(pixels.apply(box.x1, box.y1));
      r = r.cut({0, 0, double(win.w), double(win.h)});
      for (int y = int(std::floor(r.y0)); y < r.y1; y++)
        for (int x = int(std::floor(r.x0)); x < r.x1; x++) visit(size_t(y) * size_t(win.w) + size_t(x));
    };
    for (auto &i : items_) {
      paint(i, win, pixels, want, other, near, edge, rough);
      // What lies on top of it can look like anything.
      for (size_t k = size_t(i.index) + 1; k < list_.size(); k++) {
        if (std::any_of(items_.begin(), items_.end(), [&](const Item &o) { return o.index == int(k); })) continue;
        if (auto rect = rectOf(get(list_[k], "/Rect"))) {
          Rect box;
          box.add(toView_.apply(rect->x0, rect->y0));
          box.add(toView_.apply(rect->x1, rect->y1));
          if (box.grown(1).intersects(i.box)) blocked(box.grown(1), [&](size_t at) { masked[at] = 1; });
        }
      }
    }
    int outside = 0, missing = 0, sure = 0;
    for (size_t i = 0; i < n; i++) {
      const uint8_t *p = &old.px[i * 4], *q = &now.px[i * 4];
      if (!near[i]) {
        for (int c = 0; c < 3; c++)
          if (std::abs(p[c] - q[c]) > 2) {
            outside++;
            break;
          }
      } else if (isFine && !edge[i] && !masked[i] && !rough[i]) {
        sure++;
        constexpr float kTolerance = 5;
        bool a = true, b = !other.empty();
        for (size_t c = 0; c < 3; c++) {
          a = a && std::fabs(float(q[c]) - want[i * 3 + c]) <= kTolerance;
          b = b && std::fabs(float(q[c]) - other[i * 3 + c]) <= kTolerance;
        }
        missing += !a && !b;
      }
    }
    in_.out.pixels_outside += outside;
    if (outside) wrong("the page looks different beside the marks, in " + std::to_string(outside) + " places");
    if (missing) wrong("a mark doesn't look as it should, in " + std::to_string(missing) + " of " + std::to_string(sure) + " places");
    if (!isFine) return;
    // At the edges and in thin lines the ink has to be right on the whole.
    constexpr int kBlock = 16;
    for (int top = 0; top < win.h; top += kBlock)
      for (int left = 0; left < win.w; left += kBlock) {
        double ink = 0, a[3] = {}, b[3] = {}, roughly[3] = {};
        int count = 0, rest = 0;
        for (int y = top; y < std::min(win.h, top + kBlock); y++)
          for (int x = left; x < std::min(win.w, left + kBlock); x++) {
            const size_t i = size_t(y) * size_t(win.w) + size_t(x);
            if (!near[i] || masked[i] || rough[i] == 2) continue;
            for (size_t c = 0; c < 3; c++) {
              const double d = now.px[i * 4 + c] - want[i * 3 + c];
              if (rough[i]) {
                roughly[c] += d;
                continue;
              }
              ink += std::fabs(want[i * 3 + c] - old.px[i * 4 + c]);
              a[c] += d;
              b[c] += other.empty() ? d : now.px[i * 4 + c] - other[i * 3 + c];
            }
            rough[i] ? count++ : rest++;
          }
        auto sum = [](const double (&v)[3]) { return std::fabs(v[0]) + std::fabs(v[1]) + std::fabs(v[2]); };
// Programs smooth an edge in their own ways, which can amount to half a pixel in one place.
        constexpr double kHalfPixel = 0.5 * 3 * 255;
        if (rest && std::min(sum(a), sum(b)) > 0.3 * ink + kHalfPixel) wrong("a mark isn't drawn in full");
        if (count >= kBlock * kBlock / 2 && sum(roughly) > 3.0 * 18 * count) wrong("a picture doesn't look as it should");
      }
  }

  void paint(const Item &item, const Window &win, const Matrix &pixels, std::vector<float> &want, std::vector<float> &other, std::vector<uint8_t> &near,
             std::vector<uint8_t> &edge, std::vector<uint8_t> &rough) {
    auto spread = [&](Cover &c, int margin) {
      for (int y = 0; y < c.h; y++)
        for (int x = 0; x < c.w; x++) {
          const float v = c.row(y)[x];
          const bool isSure = c.isWhole[c.at(x, y)];
          if (v <= 0) continue;
          for (int dy = -margin; dy <= margin; dy++)
            for (int dx = -margin; dx <= margin; dx++) {
              const int px = c.x + x + dx, py = c.y + y + dy;
              if (px < 0 || py < 0 || px >= win.w || py >= win.h) continue;
              const size_t at = size_t(py) * size_t(win.w) + size_t(px);
              near[at] = 1;
              if (!isSure && std::abs(dx) <= 1 && std::abs(dy) <= 1) edge[at] = 1;
            }
        }
      // Where nothing is covered but the edge is close.
      for (int y = -margin; y < c.h + margin; y++)
        for (int x = -margin; x < c.w + margin; x++) {
          const int px = c.x + x, py = c.y + y;
          if (px < 0 || py < 0 || px >= win.w || py >= win.h) continue;
          const bool isIn = x >= 0 && y >= 0 && x < c.w && y < c.h && c.isWhole[c.at(x, y)];
          const size_t at = size_t(py) * size_t(win.w) + size_t(px);
          if (!isIn && near[at]) edge[at] = 1;
        }
    };
    const double opacity = item.e->mark.opacity;
    if (item.e->look == Expected::Drawn) {
      for (auto &l : item.drawing.layers) {
        Path path = l.path;
        transform(path, pixels);
        Cover c = l.pen > 0 ? traced(path, l.pen * std::sqrt(pixels.a * pixels.d), win) : filled(path, win);
        for (int y = 0; y < c.h; y++)
          for (int x = 0; x < c.w; x++) {
            const float part = inByte(c.row(y)[x] * inByte(float(item.drawing.opacity)));
            if (c.row(y)[x] <= 0) continue;
            const size_t at = (size_t(c.y + y) * size_t(win.w) + size_t(c.x + x)) * 3;
            for (auto *all : {&want, &other})
              for (size_t k = 0; k < 3 && !all->empty(); k++) {
                const float color = float(l.color >> (24 - 8 * k) & 255);
                float &p = (*all)[at + k];
                // In whole numbers that are cut off, as programs do. A few layers of it would add up otherwise.
                const float mixed = item.drawing.multiply ? std::floor(p * color / 255) : color;
                p = std::floor(p * (1 - part) + mixed * part + 0.001f);
              }
          }
        spread(c, 2);
        // PDFium moves the edges of a single upright rectangle to whole pixels.
        const auto &q = l.path;
        if (l.pen == 0 && q.size() == 5 && ((q[0].x[0] == q[1].x[0] && q[1].y[0] == q[2].y[0]) || (q[0].y[0] == q[1].y[0] && q[1].x[0] == q[2].x[0])))
          for (int y = std::max(0, c.y - 2); y < std::min(win.h, c.y + c.h + 2); y++)
            for (int x = std::max(0, c.x - 2); x < std::min(win.w, c.x + c.w + 2); x++)
              if (const size_t at = size_t(y) * size_t(win.w) + size_t(x); edge[at] && !rough[at]) rough[at] = 2;
      }
    } else if (item.e->look == Expected::Pictured) {
      const auto &q = item.e->mark.points;
      Path path{moveTo(q[0]), lineTo(q[1]), lineTo(q[2]), lineTo(q[3]), closePath()};
      transform(path, pixels);
      Cover c = filled(path, win);
      const double w = distance(q[0], q[1]) * pixels.a, h = distance(q[0], q[3]) * pixels.d;
      const Image image = readPicture(item.e->mark, int(std::clamp(w * h, 1.0, 4e6)));
      const Matrix back = inverse(stampMatrix(q, image.w, image.h) * pixels);
      for (int y = 0; y < c.h; y++)
        for (int x = 0; x < c.w; x++) {
          if (c.row(y)[x] <= 0) continue;
          const size_t at = size_t(c.y + y) * size_t(win.w) + size_t(c.x + x);
          const Point u = back.apply(c.x + x + 0.5, c.y + y + 0.5);
          float sum[4] = {};
          // The four pixels around the place.
          const double fx = std::clamp(u.x - 0.5, 0.0, image.w - 1.0), fy = std::clamp(u.y - 0.5, 0.0, image.h - 1.0);
          for (int k = 0; k < 4; k++) {
            const int ix = std::min(int(fx) + (k & 1), image.w - 1), iy = std::min(int(fy) + (k >> 1), image.h - 1);
            const float part = float((k & 1 ? fx - int(fx) : 1 - (fx - int(fx))) * (k >> 1 ? fy - int(fy) : 1 - (fy - int(fy))));
            const uint8_t *s = image.at(ix, iy);
            for (int j = 0; j < 3; j++) sum[j] += part * float(s[j]) * float(s[3]) / 255;
            sum[3] += part * float(s[3]) / 255;
          }
          const float part = c.row(y)[x] * float(opacity);
          for (auto *all : {&want, &other})
            for (size_t k = 0; k < 3 && !all->empty(); k++) {
              float &p = (*all)[at * 3 + k];
              const float mixed = item.e->mark.multiply ? p * (1 - sum[3]) + p * sum[k] / 255 : p * (1 - sum[3]) + sum[k];
              p += part * (mixed - p);
            }
          rough[at] = c.isWhole[c.at(x, y)] ? 1 : 2;
        }
      spread(c, 2);
      // A picture fills every pixel that it touches, so its rim says nothing.
      for (int y = std::max(0, c.y - 2); y < std::min(win.h, c.y + c.h + 2); y++)
        for (int x = std::max(0, c.x - 2); x < std::min(win.w, c.x + c.w + 2); x++)
          if (uint8_t &r = rough[size_t(y) * size_t(win.w) + size_t(x)]; !r) r = 2;
    } else {
      const std::vector<uint8_t> before = near;
      Image alone;
      alone.px.resize(size_t(win.w) * size_t(win.h) * 4);
      if (!item.alone->drawClear(0, win.pageW, win.pageH, win.left, win.top, alone.px.data(), win.w, win.h, win.w * 4)) wrong("a mark can't be drawn on its own");
      for (int y = 0; y < win.h; y++)
        for (int x = 0; x < win.w; x++) {
          const size_t at = size_t(y) * size_t(win.w) + size_t(x);
          const uint8_t *s = &alone.px[at * 4];
          if (!s[3]) continue;
          const float part = float(s[3]) / 255;
          for (size_t k = 0; k < 3; k++) {
            const float color = s[2 - k];
            float &p = want[at * 3 + k];
            p = p * (1 - part) + color;
            if (other.empty()) continue;
            float &q = other[at * 3 + k];
            q = q * (1 - part) + (item.mayMultiply ? q * color / 255 : color);
          }
          // Two that could both be mixed in two ways would make four.
          if (!item.isBlendKnown || (item.mayMultiply && before[at])) edge[at] = 1, rough[at] = 2;
          for (int dy = -2; dy <= 2; dy++)
            for (int dx = -2; dx <= 2; dx++) {
              const int px = x + dx, py = y + dy;
              if (px < 0 || py < 0 || px >= win.w || py >= win.h) continue;
              const size_t beside = size_t(py) * size_t(win.w) + size_t(px);
              near[beside] = 1;
              if (std::abs(dx) <= 1 && std::abs(dy) <= 1 && memcmp(&alone.px[beside * 4], s, 4) != 0) edge[beside] = edge[at] = 1;
            }
        }
    }
  }

  const MarksCheck &in_;
  const PageExpected &page_;
  State &before_, &after_;
  Matrix toView_;
  Rect frame_;
  int rotate_ = 0;
  double wide_ = 0, high_ = 0;
  std::vector<Object> list_;
  std::vector<int> hidden_;
  std::vector<Item> items_;
};

}  // namespace

void checkPaint(const MarksCheck &in, const PageExpected &page) { Painter(in, page).run(); }

}  // namespace qc
