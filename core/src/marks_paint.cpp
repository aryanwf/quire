// Draws a page before and after, and makes sure that the marks are seen, in their colour and place, and nothing else.
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <map>
#include <set>

#include "marks.h"
#include "pages.h"

namespace qc {

namespace {

[[noreturn]] void wrong(const std::string &why) { throw MarksFailure{QC_ERR_VERIFY, "The saved file isn't right: " + why + "."}; }

// Part of a page that is pageW by pageH pixels large.
struct Window {
  int pageW, pageH, left, top, w, h;
  int subject = 0;  // the mark it is for, counted from 1, or 0 for all that can be seen well
};

// How much of each pixel is covered, from 0 to 1, within a part of a window. PDFium adds up what every pass of a line and
// every piece of a shape covers, so where two edges lie in one pixel, it gets more than the larger of them. Other
// programs don't, which makes no difference that can be seen.
// It reaches a little beyond the window: the smooth edge of a mark that ends there can touch the last pixels inside.
constexpr int kMargin = 2;
struct Cover {
  int x = 0, y = 0, w = 0, h = 0;
  std::vector<float> v;
  std::vector<uint8_t> isWhole;  // covered by one pass alone
  Cover(const Rect &box, int width, int height) {
    const Rect r = box.cut({-double(kMargin), -double(kMargin), double(width + kMargin), double(height + kMargin)});
    if (!(r.x1 > r.x0 && r.y1 > r.y0)) return;
    x = int(std::floor(r.x0)), y = int(std::floor(r.y0));
    w = int(std::ceil(r.x1)) - x, h = int(std::ceil(r.y1)) - y;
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
    float now = 0, first = 0;  // `first` of the pass at the beginning of a closed line, if it is the one called `line`
    int line = 0;
    double from = -1, to = -1;
  };
  std::vector<Pass> passes(c.v.size());
  double along = 0, begin = 0;
  int number = 0;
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
        if (p.from <= begin) p.first = p.now, p.line = number;
        c.isWhole[at] = c.isWhole[at] || part >= 1;
      }
    along = end;
  };
  for (size_t i = 0; i < path.size();) {
    size_t next = i + 1;
    while (next < path.size() && path[next].verb != QC_INK_MOVE) next++;
    const Path line(path.begin() + long(i), path.begin() + long(next));
    begin = along += 10;
    number++;
    flatten(line, 0.1, false, [&](Point a, Point b) {
      // In short pieces, so that a long slanted line doesn't look at every pixel of its box.
      const int n = int(std::clamp(distance(a, b) / 48, 1.0, 100000.0));
      for (int k = 0; k < n; k++) piece(mix(a, b, double(k) / n), mix(a, b, double(k + 1) / n));
    });
    // Where a closed line ends, it began: that is one pass, not two.
    if (line.back().verb == QC_INK_CLOSE)
      for (size_t k = 0; k < passes.size(); k++)
        if (const Pass &p = passes[k]; p.line == number && p.first > 0 && p.to >= along - kGap && p.from > begin) c.v[k] -= std::min(p.first, p.now);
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

// A single upright rectangle. PDFium moves its edges to whole pixels.
bool isUpright(const Path &q) {
  return q.size() == 5 && ((q[0].x[0] == q[1].x[0] && q[1].y[0] == q[2].y[0]) || (q[0].y[0] == q[1].y[0] && q[1].x[0] == q[2].x[0]));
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
    compare(old, now, all);
    for (auto &win : closer(scale)) {
      Image p = before_.view->picture(page_.page, win.pageW, win.pageH, win.left, win.top, win.w, win.h, hidden_);
      Image q = after_.view->picture(page_.page, win.pageW, win.pageH, win.left, win.top, win.w, win.h);
      if (p.px.empty() || q.px.empty()) wrong("a page can't be drawn");
      compare(p, q, win);
    }
    in_.out.pages_compared++;
    after_.shown = {page_.page, std::move(now)};
  }

 private:
  struct Item;
  // The part of a picture with a mark in it, and what the mark does to each colour there: it multiplies it and adds to it.
  struct Patch {
    const Item *item = nullptr;
    int number = 0, x = 0, y = 0, w = 0, h = 0;
    double grain = 0;  // how large a pixel of a picture is here
    std::vector<uint8_t> below, times, plus;
    size_t at(int column, int line, size_t c) const { return (size_t(line - y) * size_t(w) + size_t(column - x)) * 3 + c; }
    bool has(int column, int line) const { return column >= x && line >= y && column < x + w && line < y + h; }
    // Another layer.
    void lay(int column, int line, size_t c, float part, float color, bool multiply) {
      if (!has(column, line)) return;
      const size_t i = at(column, line, c);
      const float k = 1 - part + (multiply ? part * color / 255 : 0);
      times[i] = uint8_t(float(times[i]) * k + 0.5f);
      plus[i] = uint8_t(float(plus[i]) * k + (multiply ? 0 : part * color) + 0.5f);
    }
  };
  // What is known about a part of a page while it is judged.
  struct Canvas {
    std::vector<float> want, other;  // `other` if a part of a mark could be mixed with the page in two ways
    std::vector<uint8_t> near, edge, rough, masked;
    std::vector<int> owner;  // the only mark near a pixel, counted from 1, or -1 if there are several
    std::vector<Patch> patches;
    bool isJudged = true;  // the mark that is painted next
  };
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
      for (auto &l : i.drawing.layers) i.detail = std::max(i.detail, l.pen > 0 ? 4 / l.pen : isUpright(l.path) ? 4.0 : 1.5);
      if (e.mark.kind == QC_MARK_STAMP) i.detail = std::clamp(150 / std::max(least, 0.1), 1.0, 8.0);
    } else if (e.look == Expected::Pictured) {
      i.detail = std::clamp(300 / std::max(least, 0.1), 4.0, 8.0);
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
    constexpr double kMost = 4e6, kMostOfArea = 1.5e6;  // pixels, and fewer where the inside is all there is to see
    std::vector<Window> out;
    auto add = [&](Rect box, double zoom, int subject) {
      box = box.grown(4).cut({0, 0, wide_, high_});
      if (!(box.x1 > box.x0 && box.y1 > box.y0)) return;
      const bool isArea = subject && (items_[size_t(subject - 1)].drawing.layers.empty() || items_[size_t(subject - 1)].drawing.layers[0].pen <= 0);
      zoom = std::min({zoom, std::sqrt((isArea ? kMostOfArea : kMost) / ((box.x1 - box.x0) * (box.y1 - box.y0))), (1 << 20) / wide_, (1 << 20) / high_});
      const int pageW = std::max(1, int(std::lround(wide_ * zoom))), pageH = std::max(1, int(std::lround(high_ * zoom)));
      const double sx = pageW / wide_, sy = pageH / high_;
      const int left = int(box.x0 * sx), top = int(box.y0 * sy);
      out.push_back({pageW, pageH, left, top, std::min(pageW, int(std::ceil(box.x1 * sx))) - left, std::min(pageH, int(std::ceil(box.y1 * sy))) - top, subject});
    };
    Rect all;
    double finest = 0;
    for (auto &i : items_) {
      if (i.detail <= 1.15 * scale) continue;
      const int number = int(&i - items_.data()) + 1;
      all.add(i.box.cut({0, 0, wide_, high_}));
      finest = std::max(finest, i.detail);
      const double zoom = i.detail;
      const Rect box = i.box.cut({0, 0, wide_, high_});
      const double area = (box.x1 - box.x0) * (box.y1 - box.y0) * zoom * zoom;
      if (area <= kMost || i.drawing.layers.empty() || i.drawing.layers[0].pen <= 0) {
        add(box, zoom, number);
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
      if (tiles.size() > 12) add(box, zoom, number);
      else
        for (auto &[x, y] : tiles) add({x * tile, y * tile, (x + 1) * tile, (y + 1) * tile}, zoom, number);
    }
    if (out.size() > 24) out.clear(), add(all, finest, 0);
    return out;
  }

  // Judges every pixel outside the marks, and inside those that are seen from near enough.
  void compare(const Image &old, const Image &now, const Window &win) {
    const size_t n = size_t(win.w) * size_t(win.h);
    Canvas canvas;
    auto &[want, other, near, edge, rough, masked, owner, patches, isJudged] = canvas;
    want.resize(n * 3);
    for (size_t i = 0; i < n; i++)
      for (size_t c = 0; c < 3; c++) want[i * 3 + c] = old.px[i * 4 + c];
    if (std::any_of(items_.begin(), items_.end(), [](const Item &i) { return i.mayMultiply; })) other = want;
    near.resize(n), edge.resize(n), rough.resize(n), masked.resize(n), owner.resize(n);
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
    const Rect shown{win.left / sx, win.top / sy, (win.left + win.w) / sx, (win.top + win.h) / sy};
    auto isWithin = [&](const Rect &r) { return r.x0 >= shown.x0 && r.y0 >= shown.y0 && r.x1 <= shown.x1 && r.y1 <= shown.y1; };
    const bool isWhole = win.w == win.pageW && win.h == win.pageH;
    for (auto &i : items_) {
      const int number = int(&i - items_.data()) + 1;
      // PDFium leaves out a wide line if nothing but its rim reaches into a window.
      if (win.subject) isJudged = win.subject == number || isWithin(i.box);
      else isJudged = !isWhole || i.detail <= 1.15 * sx;
      paint(i, number, win, pixels, canvas);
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
      } else if (!edge[i] && !masked[i] && !rough[i]) {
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
    // Each from as near as it needs. A window can show others too, from too far away.
    for (auto &p : patches)
      if (win.subject ? p.number == win.subject : !isWhole || p.item->detail <= 1.15 * sx) weigh(p, now, win, canvas);
    // Where marks lie over each other, only roughly.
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
                roughly[c] += owner[i] < 0 ? d : 0;
                continue;
              }
              ink += std::fabs(want[i * 3 + c] - old.px[i * 4 + c]);
              a[c] += d;
              b[c] += other.empty() ? d : now.px[i * 4 + c] - other[i * 3 + c];
            }
            rough[i] ? count += owner[i] < 0 : rest++;
          }
        auto sum = [](const double (&v)[3]) { return std::fabs(v[0]) + std::fabs(v[1]) + std::fabs(v[2]); };
        // Programs smooth an edge in their own ways, which can amount to half a pixel in one place.
        constexpr double kHalfPixel = 0.5 * 3 * 255;
        if (rest && std::min(sum(a), sum(b)) > 0.3 * ink + kHalfPixel) wrong("a mark isn't drawn in full");
        if (count >= kBlock * kBlock / 2 && sum(roughly) > 3.0 * 30 * count) wrong("a picture doesn't look as it should");
      }
  }

  // In pixels of edge, which is how far all edges of a mark would have to move outwards to make up for the difference.
  struct Limits {
    double amount, shift, block, flat;
  };

  // How far something has moved, by what is different on its slopes.
  struct Slide {
    double xx = 0, xy = 0, yy = 0, xr = 0, yr = 0, unit = 1;
    void add(double gx, double gy, double off) { xx += gx * gx, xy += gx * gy, yy += gy * gy, xr -= gx * off, yr -= gy * off; }
    double length() const {
      const double det = xx * yy - xy * xy, sum = xx + yy;
      if (sum * unit * unit < 400000) return 0;
      // Along a straight line nothing tells where it is, so only the step across it counts.
      if (det <= 0.001 * sum * sum) return std::hypot(xx * xr + xy * yr, xy * xr + yy * yr) / (sum * sum) * unit;
      return std::hypot(xr * yy - yr * xy, yr * xx - xr * xy) / det * unit;
    }
  };

  // The edges in a picture are sharp. Averages show it even if they are several pixels away.
  Slide coarsely(const Patch &p, const Image &now, const Window &win, const Canvas &canvas) const {
    constexpr int kCell = 4;
    struct Cell {
      double times[3] = {}, plus[3] = {}, below[3] = {}, off[3] = {};
      int count = 0;
    };
    const int w = p.w / kCell, h = p.h / kCell;
    std::vector<Cell> cells(size_t(w) * size_t(h));
    for (int y = 0; y < h * kCell; y++)
      for (int x = 0; x < w * kCell; x++) {
        const size_t at = size_t(p.y + y) * size_t(win.w) + size_t(p.x + x);
        // Beside everything there is nothing to hide.
        if ((canvas.owner[at] != p.number && canvas.owner[at] != 0) || canvas.masked[at]) continue;
        Cell &c = cells[size_t(y / kCell) * size_t(w) + size_t(x / kCell)];
        c.count++;
        for (size_t k = 0; k < 3; k++) {
          const size_t i = p.at(p.x + x, p.y + y, k);
          c.times[k] += p.times[i], c.plus[k] += p.plus[i], c.below[k] += p.below[i], c.off[k] += now.px[at * 4 + k] - canvas.want[at * 3 + k];
        }
      }
    constexpr double n = kCell * kCell;
    Slide slide;
    slide.unit = kCell;
    for (int y = 1; y + 1 < h; y++)
      for (int x = 1; x + 1 < w; x++) {
        const Cell *c = &cells[size_t(y) * size_t(w) + size_t(x)];
        if (c->count + c[-1].count + c[1].count + c[-w].count + c[w].count < 5 * kCell * kCell) continue;
        for (size_t k = 0; k < 3; k++) {
          auto ink = [&](const Cell &o) { return (o.times[k] / n / 255 - 1) * c->below[k] / n + o.plus[k] / n; };
          slide.add((ink(c[1]) - ink(c[-1])) / 2, (ink(c[w]) - ink(c[-w])) / 2, c->off[k] / n);
        }
      }
    return slide;
  }

  // Whether a mark has the right amount of ink on the whole and in every part, and is in its place. Its edges are
  // smoothed in PDFium's own way, but that evens out: of thousands of marks that are right, no stroke was off by more
  // than 0.09 on the whole, 0.1 in its place and 0.13 in a part of it.
  void weigh(const Patch &p, const Image &now, const Window &win, const Canvas &canvas) const {
    const bool isPicture = p.item->e->look == Expected::Pictured;
    Limits most{0.12, 0.25, 0.25, 600};
    if (isPicture) most = {0.6, 2.8, 1.2 + p.grain, 600};  // moved to whole pixels, and smoothed in its own way
    else if (isUpright(p.item->drawing.layers[0].path) && p.item->drawing.layers[0].pen == 0) most = {0.75, 1.2, 1.3, 600};
    else if (p.item->drawing.layers[0].pen == 0 && p.item->e->mark.kind == QC_MARK_STAMP) most = {0.12, 0.7, 0.3, 600};
    constexpr int kBlock = 16;
    struct Sum {
      double off[3] = {}, slope[3] = {};
      int count = 0;
    };
    Sum all;
    std::map<std::pair<int, int>, Sum> blocks;
    Slide slide;
    int inked = 0;
    const size_t wide = size_t(win.w);
    for (int y = 1; y + 1 < p.h; y++)
      for (int x = 1; x + 1 < p.w; x++) {
        const size_t at = size_t(p.y + y) * wide + size_t(p.x + x);
        auto isOurs = [&](size_t i) { return canvas.owner[i] == p.number && !canvas.masked[i]; };
        const size_t first = p.at(p.x + x, p.y + y, 0);
        const bool isInked = p.times[first] != 255 || p.times[first + 1] != 255 || p.times[first + 2] != 255 || p.plus[first] || p.plus[first + 1] || p.plus[first + 2];
        inked += isInked;
        if (!isOurs(at) || !isOurs(at - 1) || !isOurs(at + 1) || !isOurs(at - wide) || !isOurs(at + wide)) continue;
        // What the mark there would do to what is here. So only its own edges count, and not what shines through.
        auto ink = [&](int dx, int dy, size_t c) {
          const size_t i = p.at(p.x + x + dx, p.y + y + dy, c);
          return (double(p.times[i]) / 255 - 1) * p.below[p.at(p.x + x, p.y + y, c)] + p.plus[i];
        };
        Sum &block = blocks[{x / kBlock, y / kBlock}];
        all.count += isInked, block.count += isInked;
        for (size_t c = 0; c < 3; c++) {
          const double gx = (ink(1, 0, c) - ink(-1, 0, c)) / 2, gy = (ink(0, 1, c) - ink(0, -1, c)) / 2, slope = std::hypot(gx, gy);
          const double off = now.px[at * 4 + c] - canvas.want[at * 3 + c];
          for (Sum *s : {&all, &block}) s->off[c] += off, s->slope[c] += slope;
          if (!isPicture) slide.add(gx, gy, off);
        }
      }
    const double rounding = isPicture ? 4 : 1;  // of every pixel, as colours and opacities are whole numbers
    for (auto &[place, b] : blocks)
      for (size_t c = 0; c < 3; c++)
        if (std::fabs(b.off[c]) > most.block * (b.slope[c] + most.flat) + rounding * b.count) wrong("a part of a mark doesn't look as it should");
    // The rest is about the whole, so most of it has to be free from others that lie over it.
    if (2 * all.count < inked) return;
    for (size_t c = 0; c < 3; c++)
      if (all.slope[c] > 2000 && std::fabs(all.off[c]) > most.amount * all.slope[c] + rounding * all.count) wrong("a mark is thinner, wider, paler or darker than it should be");
    if (isPicture) slide = coarsely(p, now, win, canvas);
    if (slide.length() > most.shift) wrong("a mark is beside its place");
  }

  void paint(const Item &item, int number, const Window &win, const Matrix &pixels, Canvas &canvas) const {
    auto &[want, other, near, edge, rough, masked, owner, patches, isJudged] = canvas;
    auto isInside = [&](int x, int y) { return x >= 0 && y >= 0 && x < win.w && y < win.h; };
    auto spread = [&](Cover &c, int margin) {
      for (int y = 0; y < c.h; y++)
        for (int x = 0; x < c.w; x++) {
          const float v = c.row(y)[x];
          const bool isSure = c.isWhole[c.at(x, y)];
          if (v <= 0) continue;
          for (int dy = -margin; dy <= margin; dy++)
            for (int dx = -margin; dx <= margin; dx++) {
              const int px = c.x + x + dx, py = c.y + y + dy;
              if (!isInside(px, py)) continue;
              const size_t at = size_t(py) * size_t(win.w) + size_t(px);
              near[at] = 1;
              if (!isJudged) masked[at] = 1;
              owner[at] = owner[at] == 0 || owner[at] == number ? number : -1;
              if (!isSure && std::abs(dx) <= 1 && std::abs(dy) <= 1) edge[at] = 1;
            }
        }
      // Where nothing is covered but the edge is close.
      for (int y = -margin; y < c.h + margin; y++)
        for (int x = -margin; x < c.w + margin; x++) {
          const int px = c.x + x, py = c.y + y;
          if (!isInside(px, py)) continue;
          const bool isIn = x >= 0 && y >= 0 && x < c.w && y < c.h && c.isWhole[c.at(x, y)];
          const size_t at = size_t(py) * size_t(win.w) + size_t(px);
          if (!isIn && near[at]) edge[at] = 1;
        }
    };
    const double opacity = item.e->mark.opacity;
    if (item.e->look != Expected::Kept) {
      Rect r;
      r.add(pixels.apply(item.box.x0, item.box.y0));
      r.add(pixels.apply(item.box.x1, item.box.y1));
      r = r.grown(4).cut({0, 0, double(win.w), double(win.h)});
      if (r.x1 > r.x0 && r.y1 > r.y0) {
        Patch p;
        p.item = &item, p.number = number;
        p.x = int(r.x0), p.y = int(r.y0), p.w = std::min(win.w, int(std::ceil(r.x1))) - p.x, p.h = std::min(win.h, int(std::ceil(r.y1))) - p.y;
        p.below.reserve(size_t(p.w) * size_t(p.h) * 3);
        for (int y = 0; y < p.h; y++) {
          const float *row = &want[(size_t(p.y + y) * size_t(win.w) + size_t(p.x)) * 3];
          for (size_t i = 0; i < size_t(p.w) * 3; i++) p.below.push_back(uint8_t(row[i]));
        }
        p.times.assign(p.below.size(), 255);
        p.plus.resize(p.below.size());
        patches.push_back(std::move(p));
      }
    }
    Patch *patch = !patches.empty() && patches.back().item == &item ? &patches.back() : nullptr;
    if (item.e->look == Expected::Drawn) {
      for (auto &l : item.drawing.layers) {
        Path path = l.path;
        transform(path, pixels);
        Cover c = l.pen > 0 ? traced(path, l.pen * std::sqrt(pixels.a * pixels.d), win) : filled(path, win);
        for (int y = 0; y < c.h; y++)
          for (int x = 0; x < c.w; x++) {
            const float part = inByte(c.row(y)[x] * inByte(float(item.drawing.opacity)));
            if (c.row(y)[x] <= 0 || !isInside(c.x + x, c.y + y)) continue;
            const size_t at = (size_t(c.y + y) * size_t(win.w) + size_t(c.x + x)) * 3;
            if (patch)
              for (size_t k = 0; k < 3; k++) patch->lay(c.x + x, c.y + y, k, part, float(l.color >> (24 - 8 * k) & 255), item.drawing.multiply);
            for (auto *all : {&want, &other})
              for (size_t k = 0; k < 3 && !all->empty(); k++) {
                const float color = float(l.color >> (24 - 8 * k) & 255);
                float &p = (*all)[at + k];
                // In whole numbers that are cut off, as programs do. A few layers of it would add up otherwise.
                const float mixed = item.drawing.multiply ? std::floor(p * color / 255) : color;
                p = std::floor(p * (1 - part) + mixed * part + 0.001f);
              }
          }
        spread(c, kMargin);
        if (l.pen == 0 && isUpright(l.path))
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
      if (patch) patch->grain = std::max(w / image.w, h / image.h);
      for (int y = 0; y < c.h; y++)
        for (int x = 0; x < c.w; x++) {
          if (c.row(y)[x] <= 0 || !isInside(c.x + x, c.y + y)) continue;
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
          if (patch)
            for (size_t k = 0; k < 3; k++)
              if (sum[3] > 0) patch->lay(c.x + x, c.y + y, k, part * sum[3], sum[k] / sum[3], item.e->mark.multiply);
          for (auto *all : {&want, &other})
            for (size_t k = 0; k < 3 && !all->empty(); k++) {
              float &p = (*all)[at * 3 + k];
              const float mixed = item.e->mark.multiply ? p * (1 - sum[3]) + p * sum[k] / 255 : p * (1 - sum[3]) + sum[k];
              p += part * (mixed - p);
            }
          rough[at] = c.isWhole[c.at(x, y)] ? 1 : 2;
        }
      spread(c, kMargin);
      // A picture fills every pixel that it touches, so its rim says nothing.
      for (int y = std::max(0, c.y - 2); y < std::min(win.h, c.y + c.h + 2); y++)
        for (int x = std::max(0, c.x - 2); x < std::min(win.w, c.x + c.w + 2); x++)
          if (uint8_t &r = rough[size_t(y) * size_t(win.w) + size_t(x)]; !r) r = 2;
    } else {
      const std::vector<uint8_t> before = near;
      Image alone;
      const int wide = win.w + 2 * kMargin, high = win.h + 2 * kMargin;
      alone.px.resize(size_t(wide) * size_t(high) * 4);
      if (!item.alone->drawClear(0, win.pageW, win.pageH, win.left - kMargin, win.top - kMargin, alone.px.data(), wide, high, wide * 4)) wrong("a mark can't be drawn on its own");
      for (int y = -kMargin; y < win.h + kMargin; y++)
        for (int x = -kMargin; x < win.w + kMargin; x++) {
          const size_t at = size_t(y) * size_t(win.w) + size_t(x);  // only if it is inside
          auto pixel = [&](int column, int line) { return &alone.px[(size_t(line + kMargin) * size_t(wide) + size_t(column + kMargin)) * 4]; };
          const uint8_t *s = pixel(x, y);
          if (!s[3]) continue;
          if (isInside(x, y)) {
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
          }
          for (int dy = -kMargin; dy <= kMargin; dy++)
            for (int dx = -kMargin; dx <= kMargin; dx++) {
              const int px = x + dx, py = y + dy;
              if (!isInside(px, py)) continue;
              const size_t beside = size_t(py) * size_t(win.w) + size_t(px);
              near[beside] = 1;
              if (!isJudged) masked[beside] = 1;
              owner[beside] = -1;
              if (std::abs(dx) > 1 || std::abs(dy) > 1 || memcmp(pixel(px, py), s, 4) == 0) continue;
              edge[beside] = 1;
              if (isInside(x, y)) edge[at] = 1;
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
