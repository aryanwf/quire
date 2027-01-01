#include "lines.h"

#include <qpdf/QPDFPageDocumentHelper.hh>

#include <cmath>
#include <unordered_map>

namespace qc {

namespace {

bool isSpacingAccent(const std::u32string &t) {
  if (t.size() != 1) return false;
  char32_t c = t[0];
  return c == 0x60 || c == 0x5E || c == 0x7E || c == 0xA8 || c == 0xAF || c == 0xB4 || c == 0xB8 ||
         (c >= 0x2C6 && c <= 0x2DD) || (c >= 0x300 && c <= 0x36F);
}

// PDFium's characters, found by the point where they are drawn.
class CharIndex {
 public:
  explicit CharIndex(const std::vector<ViewChar> &chars) : chars_(chars) {
    for (size_t i = 0; i < chars.size(); i++)
      if (!chars[i].generated) cells_[key(cell(chars[i].origin.x), cell(chars[i].origin.y))].push_back(int(i));
  }
  std::vector<int> near(Point p, double tolerance) const {
    std::vector<int> r;
    tolerance = std::min(tolerance, 20.0);
    for (int64_t x = cell(p.x - tolerance); x <= cell(p.x + tolerance); x++)
      for (int64_t y = cell(p.y - tolerance); y <= cell(p.y + tolerance); y++) {
        auto it = cells_.find(key(x, y));
        if (it == cells_.end()) continue;
        for (int i : it->second)
          if (std::hypot(chars_[i].origin.x - p.x, chars_[i].origin.y - p.y) <= tolerance) r.push_back(i);
      }
    std::sort(r.begin(), r.end());
    return r;
  }

 private:
  static int64_t cell(double v) { return int64_t(std::floor(std::clamp(std::isfinite(v) ? v : 0.0, -1e7, 1e7) / 2)); }
  static int64_t key(int64_t x, int64_t y) { return x * 1000003 + y; }
  const std::vector<ViewChar> &chars_;
  std::unordered_map<int64_t, std::vector<int>> cells_;
};

struct Builder {
  PageText &page;
  const CharIndex &index;
  const std::vector<ViewObject> &objects;

  // A box, rule or picture between two words: they belong to different things.
  bool separated(const Line &l, double from, double to) const {
    for (auto &o : objects) {
      double a0 = 1e30, a1 = -1e30, u0 = 1e30, u1 = -1e30;
      for (double x : {o.box.x0, o.box.x1})
        for (double y : {o.box.y0, o.box.y1}) {
          a0 = std::min(a0, l.along({x, y})), a1 = std::max(a1, l.along({x, y}));
          u0 = std::min(u0, l.above({x, y})), u1 = std::max(u1, l.above({x, y}));
        }
      const double slack = 0.1 * l.size;
      if (a0 > from - slack && a1 < to + slack && u0 < 0.3 * l.size && u1 > 0.4 * l.size) return true;
    }
    return false;
  }

  double emOf(const Item &i) const {
    const Matrix &m = page.content.glyphs[i.glyph].trm;
    return std::hypot(m.c, m.d);
  }

  std::vector<Line> group() {
    std::vector<Line> lines;
    auto &glyphs = page.content.glyphs;
    for (size_t gi = 0; gi < glyphs.size(); gi++) {
      const Glyph &g = glyphs[gi];
      double wide = std::hypot(g.trm.a, g.trm.b), size = std::hypot(g.trm.c, g.trm.d);
      if (!(wide > 1e-6) || !(size > 1e-6) || !std::isfinite(wide + size + g.origin.x + g.origin.y)) continue;
      double ux = g.trm.a / wide, uy = g.trm.b / wide;
      const Point mid{(g.origin.x + g.end.x) / 2 - uy * 0.2 * size, (g.origin.y + g.end.y) / 2 + ux * 0.2 * size};
      const Rect &clip = page.content.ops[g.op].clip;
      Line *home = nullptr;
      for (size_t k = lines.size(); k-- > 0 && !home;) {
        Line &l = lines[k];
        if (std::fabs(l.ux - ux) < 2e-3 && std::fabs(l.uy - uy) < 2e-3 &&
            std::fabs(l.above(g.origin)) < 0.08 * std::min(size, l.size) &&
            size < l.size * 1.6 && l.size < size * 1.6) {
          // Table cells are often clipped one by one: different frame, different line.
          const Glyph &last = glyphs[l.items.back().glyph];
          const Point there{(last.origin.x + last.end.x) / 2 - uy * 0.2 * size, (last.origin.y + last.end.y) / 2 + ux * 0.2 * size};
          if (page.content.ops[last.op].clip.contains(mid) != clip.contains(mid) ||
              page.content.ops[last.op].clip.contains(there) != clip.contains(there))
            continue;
          home = &l;
        }
      }
      if (!home) {
        lines.emplace_back();
        home = &lines.back();
        home->origin = g.origin;
        home->ux = ux;
        home->uy = uy;
        home->size = size;
      }
      Item it;
      it.glyph = int(gi);
      it.text = g.text;
      it.pos = home->along(g.origin);
      it.end = home->along(g.end);
      home->items.push_back(std::move(it));
    }
    return lines;
  }

  // Splits at column gaps, and drops white space at the outer ends.
  std::vector<Line> split(Line &l) {
    std::stable_sort(l.items.begin(), l.items.end(),
                     [](const Item &a, const Item &b) { return a.pos < b.pos; });
    // Padding from a neighbouring table cell can run underneath these letters.
    std::vector<Item> clean;
    double covered = -1e30;
    for (size_t k = 0; k < l.items.size(); k++) {
      const Item &i = l.items[k];
      const double part = 0.6 * (i.end - i.pos);
      if (!i.isSpace()) covered = std::max(covered, i.end);
      bool under = i.isSpace() && covered > i.pos + part;
      for (size_t j = k + 1; i.isSpace() && !under && j < l.items.size() && l.items[j].pos < i.end - part; j++)
        under = !l.items[j].isSpace();
      if (!under) clean.push_back(i);
    }
    l.items = std::move(clean);
    std::vector<double> gaps;
    double prev = NAN;
    for (auto &i : l.items) {
      if (i.isSpace()) continue;
      if (!std::isnan(prev) && i.pos - prev > 0.15 * l.size) gaps.push_back(i.pos - prev);
      prev = i.end;
    }
    double median = 0;
    if (gaps.size() >= 3) {
      std::nth_element(gaps.begin(), gaps.begin() + gaps.size() / 2, gaps.end());
      median = gaps[gaps.size() / 2];
    }
    double limit = std::max(1.5 * l.size, std::min(2.2 * median, 4 * l.size));
    std::vector<Line> out;
    Line cur = l;
    cur.items.clear();
    auto flush = [&] {
      while (!cur.items.empty() && cur.items.back().isSpace()) {
        cur.tail.push_back(cur.items.back().glyph);
        cur.items.pop_back();
      }
      if (!cur.items.empty()) out.push_back(cur);
      cur.items.clear();
      cur.tail.clear();
    };
    prev = NAN;
    for (auto &i : l.items) {
      if (i.isSpace()) {
        if (!cur.items.empty()) cur.items.push_back(i);
        continue;
      }
      size_t blanks = 0;
      while (blanks < cur.items.size() && cur.items[cur.items.size() - 1 - blanks].isSpace()) blanks++;
      if (!std::isnan(prev) && (i.pos - prev > limit || blanks >= 3 ||
                                (i.pos - prev > 0.15 * l.size && separated(l, prev, i.pos))))
        flush();
      cur.items.push_back(i);
      prev = std::isnan(prev) ? i.end : std::max(prev, i.end);
      if (cur.items.size() == 1) prev = i.end;
    }
    flush();
    return out;
  }

  // Joins superscripts and subscripts to the line they sit in. Several of them
  // at one height first look like a line of their own, so each group of letters
  // is placed separately.
  void attachScripts(std::vector<Line> &lines) {
    for (auto &s : lines) {
      std::vector<std::vector<Item>> groups;
      for (auto &i : s.items) {
        if (groups.empty() || (!i.isSpace() && i.pos - lastEnd(groups.back()) > 0.6 * s.size)) groups.emplace_back();
        groups.back().push_back(i);
      }
      std::vector<Item> rest;
      for (auto &g : groups) {
        const auto letters = std::count_if(g.begin(), g.end(), [](const Item &i) { return !i.isSpace(); });
        if (letters == 0 || (groups.size() > 1 && letters > 12) || !attach(lines, s, g)) rest.insert(rest.end(), g.begin(), g.end());
      }
      if (std::all_of(rest.begin(), rest.end(), [](const Item &i) { return i.isSpace(); })) rest.clear();
      s.items = std::move(rest);
    }
    for (auto &s : lines) {
      // An accent drawn apart from its letter, above it or below.
      if (!s.items.empty() && std::all_of(s.items.begin(), s.items.end(), [](const Item &i) { return i.isSpace() || isSpacingAccent(i.text); })) {
        std::vector<Item> rest;
        for (auto &i : s.items)
          if (i.isSpace() || !attachAccent(lines, s, i)) rest.push_back(i);
        if (std::all_of(rest.begin(), rest.end(), [](const Item &i) { return i.isSpace(); })) rest.clear();
        s.items = std::move(rest);
      }
    }
  }

  // The accent and its letter stay together: neither can be edited alone.
  bool attachAccent(std::vector<Line> &lines, const Line &s, Item accent) {
    const Glyph &g = page.content.glyphs[accent.glyph];
    for (auto &m : lines) {
      if (&m == &s || m.items.empty() || std::fabs(m.ux - s.ux) > 2e-3 || std::fabs(m.uy - s.uy) > 2e-3) continue;
      const double a = m.along(g.origin), b = m.along(g.end);
      for (size_t k = 0; k < m.items.size(); k++) {
        Item &i = m.items[k];
        if (i.isSpace() || isSpacingAccent(i.text)) continue;
        const Glyph &h = page.content.glyphs[i.glyph];
        const double size = std::hypot(h.trm.c, h.trm.d), up = m.above(g.origin) - m.above(h.origin);
        if (std::fabs(up) > 0.6 * size || std::min(b, i.end) - std::max(a, i.pos) < 0.5 * (b - a)) continue;
        accent.pos = a;
        accent.end = b;
        accent.lead = a - i.pos;
        accent.locked = i.locked = true;
        m.items.insert(m.items.begin() + long(k), accent);
        return true;
      }
    }
    return false;
  }

  static double lastEnd(const std::vector<Item> &items) {
    for (size_t k = items.size(); k-- > 0;)
      if (!items[k].isSpace()) return items[k].end;
    return items.back().end;
  }

  bool attach(std::vector<Line> &lines, const Line &s, std::vector<Item> group) {
    Line *best = nullptr;
    size_t at = 0;
    for (auto &m : lines) {
      if (&m == &s || m.items.empty() || s.size > 1.1 * m.size) continue;
      // Letters of full size belong here only if they fill a hole, as in the TeX logo.
      const bool full = s.size > 0.85 * m.size;
      if (full && (group.size() > 2 || m.items.size() <= group.size())) continue;
      if (std::fabs(m.ux - s.ux) > 2e-3 || std::fabs(m.uy - s.uy) > 2e-3) continue;
      Point p = s.at(group.front().pos, 0);
      double up = m.above(p), from = m.along(p), to = from + (lastEnd(group) - group.front().pos);
      if (up > (full ? 0.55 : 0.75) * m.size || up < -0.35 * m.size) continue;
      if (from < m.start() || from > m.end() + 0.35 * m.size) continue;
      size_t k = 0;
      while (k < m.items.size() && m.items[k].pos < from) k++;
      if (k == 0) continue;
      // The raised "A" of the LaTeX logo reaches far over the "L".
      const double reach = up > 0.1 * m.size ? 0.42 : 0.25;
      if (from < m.items[k - 1].end - reach * m.size) continue;
      if (k < m.items.size() && to > m.items[k].pos + (full || up > 0.1 * m.size ? 0.2 : 0.1) * m.size) continue;
      if (full && (k == m.items.size() || from > m.items[k - 1].end + 0.1 * m.size || to < m.items[k].pos - 0.1 * m.size ||
                   std::fabs(up) > 0.35 * m.size))
        continue;
      best = &m;
      at = k;
    }
    if (!best) return false;
    for (auto &i : group) {
      const Glyph &g = page.content.glyphs[i.glyph];
      i.pos = best->along(g.origin);
      i.end = best->along(g.end);
    }
    best->items.insert(best->items.begin() + long(at), group.begin(), group.end());
    std::stable_sort(best->items.begin(), best->items.end(), [](const Item &a, const Item &b) { return a.pos < b.pos; });
    return true;
  }

  void crossCheck(Line &l, std::vector<int> &seen) {
    // PDFium rounds letter widths, so along a line its letters drift away from
    // where the file puts them. Follow that from one letter to the next.
    Point lag;
    for (auto &i : l.items) {
      if (i.isGap()) continue;
      const Point o = page.content.glyphs[i.glyph].origin;
      auto found = index.near({o.x + lag.x, o.y + lag.y}, 0.02 + 0.03 * l.size);
      if (found.empty()) found = index.near(o, 0.02 + 0.03 * l.size);
      for (int c : found) {
        i.seen += page.chars[c].text;
        i.seenIndex = c;
      }
      if (!found.empty()) lag = {page.chars[found[0]].origin.x - o.x, page.chars[found[0]].origin.y - o.y};
      seen.insert(seen.end(), found.begin(), found.end());
    }
  }

  bool viewHasSpace(const Item &a, const Item &b) const {
    if (a.seenIndex < 0 || b.seenIndex <= a.seenIndex || b.seenIndex - a.seenIndex > 6) return false;
    for (int k = a.seenIndex + 1; k < b.seenIndex; k++)
      if (isSpace(page.chars[k].text[0])) return true;
    return false;
  }

  void addGaps(Line &l) {
    std::vector<double> rest;
    auto isLetter = [](const Item &i) {
      return i.text.size() == 1 && (i.text[0] >= 0x80 || isalnum(int(i.text[0])));
    };
    for (size_t k = 1; k < l.items.size(); k++)
      if (isLetter(l.items[k]) && isLetter(l.items[k - 1]) && !l.items[k].isSpace() && !l.items[k - 1].isSpace())
        rest.push_back((l.items[k].pos - l.items[k - 1].end) / l.size);
    double usual = 0;
    if (rest.size() >= 4) {
      std::nth_element(rest.begin(), rest.begin() + rest.size() / 2, rest.end());
      usual = std::max(0.0, rest[rest.size() / 2]);
    }
    std::vector<Item> out;
    for (auto &i : l.items) {
      if (!out.empty() && !i.isSpace() && !out.back().isSpace()) {
        double r = (i.pos - out.back().end) / l.size - usual;
        if (r > 0.2 || (r > 0.1 && viewHasSpace(out.back(), i))) {
          Item g;
          g.text = U" ";
          g.pos = out.back().end;
          g.end = i.pos;
          out.push_back(g);
        }
      }
      out.push_back(i);
    }
    l.items = std::move(out);
  }

  void refuse(Line &l, qc_reason r, std::string why) {
    if (l.reason != QC_REASON_NONE) return;
    l.reason = r;
    l.detail = std::move(why);
  }

  // Replacement text can follow an edit if it repeats the letters exactly and
  // covers nothing outside this line.
  bool altFollows(const Line &l, int alt) {
    if (alt < 0 || !page.content.alts[alt].fixable || !altMatches(page.content, alt)) return false;
    int total = 0, here = 0;
    for (auto &g : page.content.glyphs) total += page.content.ops[g.op].alt == alt;
    for (auto &i : l.items) here += !i.isGap() && page.content.ops[page.content.glyphs[i.glyph].op].alt == alt;
    // White space at the ends isn't part of the line.
    for (auto &g : page.content.glyphs)
      if (page.content.ops[g.op].alt == alt && g.text.size() == 1 && isSpace(g.text[0])) total--;
    for (auto &i : l.items)
      if (!i.isGap() && i.isSpace() && page.content.ops[page.content.glyphs[i.glyph].op].alt == alt) here--;
    return total == here;
  }

  void judge(Line &l) {
    auto &glyphs = page.content.glyphs;
    auto &ops = page.content.ops;
    int letters = 0, unknown = 0, unseen = 0, differ = 0;
    for (size_t k = 0; k < l.items.size(); k++) {
      Item &i = l.items[k];
      if (i.isGap()) continue;
      const Glyph &g = glyphs[i.glyph];
      const ShowOp &op = ops[g.op];
      const PdfFont &f = *g.font;
      if (f.kind == PdfFont::Type3)
        refuse(l, QC_REASON_TYPE3_FONT, "This line uses a Type 3 font, whose letters are drawings.");
      if (op.hidden) refuse(l, QC_REASON_HIDDEN_LAYER, "This line is on a layer that is switched off.");
      if (op.renderMode == 3)
        refuse(l, QC_REASON_INVISIBLE_TEXT, "This is hidden text, usually added to a scan by text recognition.");
      if (op.renderMode > 3 || op.renderMode < 0)
        refuse(l, QC_REASON_CLIPPING_TEXT, "This text is used as a clipping shape.");
      if (f.vertical) refuse(l, QC_REASON_VERTICAL_TEXT, "Vertical text can't be edited yet.");
      if (f.embedded() && !f.face) refuse(l, QC_REASON_FONT_UNREADABLE, f.problem);
      if (!f.embedded() && f.kind == PdfFont::Cid)
        refuse(l, QC_REASON_FONT_NOT_EMBEDDED, "Its font isn't in the file, so its letters can't be checked.");
      if (!f.embedded() && !f.problem.empty() && f.kind == PdfFont::Simple)
        refuse(l, QC_REASON_FONT_NOT_EMBEDDED, f.problem);
      if (g.trm.det() < 0) refuse(l, QC_REASON_UNSUPPORTED_CONTENT, "This text is mirrored.");
      if (op.size == 0 || op.scale == 0)
        refuse(l, QC_REASON_UNSUPPORTED_CONTENT, "Its text size is zero.");
      for (char32_t c : i.text)
        if (isComplexScript(c) && !isSpacingAccent(i.text))
          refuse(l, QC_REASON_COMPLEX_SCRIPT,
                 "Right-to-left, Indic and other scripts that need shaping can't be edited yet.");
      for (char32_t c : i.seen)
        if (isComplexScript(c) && !(c < 0x370) && !(c >= 0x200C && c <= 0x206F))
          refuse(l, QC_REASON_COMPLEX_SCRIPT,
                 "Right-to-left, Indic and other scripts that need shaping can't be edited yet.");
      if (i.text.empty() || (op.alt != -1 && !altFollows(l, op.alt))) i.locked = true;
      if (i.isSpace()) continue;
      letters++;
      if (i.text.empty()) unknown++;
      if (i.seen.empty()) {
        unseen++;
      } else if (!i.text.empty() && !sameLetter(i.seen, i.text)) {
        differ++;
      }
      if (k > 0) {
        size_t p = k - 1;
        while (p > 0 && l.items[p].isSpace()) p--;
        Item &q = l.items[p];
        double overlap = std::min(q.end, i.end) - i.pos;
        double narrow = std::min(q.end - q.pos, i.end - i.pos);
        const bool level = q.isGap() || std::fabs(l.above(glyphs[q.glyph].origin) - l.above(g.origin)) < 0.08 * l.size;
        if (!q.isSpace() && level && narrow > 0.02 * l.size && overlap > 0.6 * narrow) {
          if (isSpacingAccent(q.text) || isSpacingAccent(i.text)) {
            q.locked = i.locked = true;
          } else {
            refuse(l, QC_REASON_DRAWN_TWICE, "Letters here are printed on top of each other.");
          }
        }
      }
    }
    if (letters && unknown * 2 > letters)
      refuse(l, QC_REASON_UNKNOWN_LETTERS, "The file doesn't say which letters these shapes stand for.");
    if ((unseen * 10 > letters || differ * 10 > letters) &&
        std::any_of(l.items.begin(), l.items.end(), [&](const Item &i) { return !i.isGap() && ops[glyphs[i.glyph].op].alt != -1; }))
      refuse(l, QC_REASON_ALTERNATE_TEXT, "Readers see a hidden replacement text here instead of these letters.");
    if (unseen * 10 > letters || differ * 10 > letters)
      refuse(l, QC_REASON_READERS_DISAGREE, "Two independent readers don't agree on what this line says.");
  }

  // Text off the page, or in the colour of what is behind it, can't be edited by eye.
  void lookAt(Line &l, const Image &img, const Matrix &toView, double scale) {
    if (l.reason != QC_REASON_NONE || img.px.empty()) return;
    int low[3] = {255, 255, 255}, high[3] = {0, 0, 0};
    // Half a pixel, but never more than a few million places for enormous letters.
    const double length = l.end() - l.start(), step = std::max({0.5 / scale, std::sqrt(length * l.size / 4e6), length / 4e6});
    if (!(step > 0)) return;
    for (double a = l.start(); a <= l.end(); a += step)
      for (double u = -0.2 * l.size; u <= 0.8 * l.size; u += step) {
        Point p = l.at(a, u);
        p = toView.apply(p.x, p.y);
        const int x = int(std::floor(p.x * scale)), y = int(std::floor(p.y * scale));
        if (x < 0 || y < 0 || x >= img.w || y >= img.h) continue;
        for (int c = 0; c < 3; c++) {
          low[c] = std::min(low[c], int(img.at(x, y)[c]));
          high[c] = std::max(high[c], int(img.at(x, y)[c]));
        }
      }
    if (high[0] - low[0] <= 3 && high[1] - low[1] <= 3 && high[2] - low[2] <= 3)
      refuse(l, QC_REASON_NOT_VISIBLE, "This text can't be seen: it is off the page or has the colour of its background.");
  }

  void describe(Line &l) {
    auto &glyphs = page.content.glyphs;
    const Glyph &first = glyphs[l.items.front().glyph];
    // Re-base on the first letter, so distances start at 0.
    double base = l.items.front().pos;
    Point o = l.at(base, 0);
    l.origin = o;
    for (auto &i : l.items) i.pos -= base, i.end -= base;
    l.font = first.font->name;
    l.size = std::hypot(first.trm.c, first.trm.d);
    double up = kAscent * l.size, down = kDescent * l.size;
    if (first.trm.det() < 0) std::swap(up, down);
    Point c[4] = {l.at(l.start(), -down), l.at(l.end(), -down), l.at(l.end(), up), l.at(l.start(), up)};
    for (int k = 0; k < 4; k++) {
      l.quad[k * 2] = c[k].x;
      l.quad[k * 2 + 1] = c[k].y;
      l.bounds.add(c[k]);
    }
    std::u32string text;
    const Glyph *prev = nullptr;
    uint32_t color = 0;
    bool haveColor = false;
    double covered = -1e30;
    std::u32string before;
    for (auto &i : l.items) {
      // Overprinted copies would show every letter two or more times.
      if (l.reason == QC_REASON_DRAWN_TWICE && !i.isGap()) {
        const double mid = (i.pos + i.end) / 2;
        const bool copy = mid < covered && i.text == before;
        covered = std::max(covered, i.end);
        before = i.text;
        if (copy) continue;
      }
      if (i.text.empty()) {
        text += U'\uFFFD';
      } else {
        text += i.isSpace() ? U" " : i.text;
      }
      if (i.isGap()) continue;
      const Glyph &g = glyphs[i.glyph];
      uint32_t here = i.seenIndex >= 0 && !i.isSpace() ? page.chars[i.seenIndex].color : color;
      if (!haveColor && i.seenIndex >= 0 && !i.isSpace()) l.color = color = here, haveColor = true;
      if (prev && !i.isSpace() &&
          (prev->font != g.font || std::fabs(prev->trm.d - g.trm.d) + std::fabs(prev->trm.c - g.trm.c) > 0.01 * l.size ||
           here != color)) {
        l.runs++;
      }
      if (!i.isSpace()) prev = &g, color = here;
    }
    l.text = toUtf8(text);
  }

  // Text that PDFium sees but this engine couldn't decode.
  void addUnread(std::vector<Line> &lines, const std::vector<bool> &used) {
    Line cur;
    std::u32string text;
    Point last;
    bool complex = false;
    auto flush = [&] {
      if (!text.empty()) {
        cur.text = toUtf8(text);
        cur.reason = complex ? QC_REASON_COMPLEX_SCRIPT : QC_REASON_UNSUPPORTED_ENCODING;
        cur.detail = complex ? "Right-to-left, Indic and other scripts that need shaping can't be edited yet."
                             : "This text uses a font encoding that isn't supported yet.";
        cur.size = std::max(cur.size, 4.0);
        cur.bounds = cur.bounds.grown(cur.size * 0.5);
        double q[8] = {cur.bounds.x0, cur.bounds.y0, cur.bounds.x1, cur.bounds.y0,
                       cur.bounds.x1, cur.bounds.y1, cur.bounds.x0, cur.bounds.y1};
        std::copy(q, q + 8, cur.quad);
        lines.push_back(cur);
      }
      cur = Line();
      text.clear();
      complex = false;
    };
    for (size_t i = 0; i < page.chars.size(); i++) {
      const ViewChar &c = page.chars[i];
      if (used[i] || c.generated || isSpace(c.text[0])) {
        if (!text.empty() && (c.text[0] == '\r' || c.text[0] == '\n' || used[i])) {
          flush();
        } else if (!text.empty()) {
          text += U' ';
        }
        continue;
      }
      if (text.empty()) cur.origin = c.origin, cur.color = c.color;
      cur.bounds.add(c.origin);
      for (char32_t u : c.text) complex |= isComplexScript(u);
      text += c.text;
      last = c.origin;
    }
    flush();
  }
};

}  // namespace

bool altMatches(const PageContent &content, int alt) {
  std::u32string shown, said;
  for (auto &g : content.glyphs)
    if (content.ops[g.op].alt == alt) shown += g.text;
  return fromUtf8(content.alts[alt].text, said) && fold(shown) == fold(said);
}

PageText readLines(QPDF &pdf, int pageIndex, FontCache &fonts, View &view) {
  PageText page;
  auto pages = QPDFPageDocumentHelper(pdf).getAllPages();
  if (pageIndex < 0 || pageIndex >= int(pages.size())) return page;
  page.content = readPage(pdf, pages[pageIndex], fonts);
  page.chars = view.chars(pageIndex);
  CharIndex index(page.chars);
  const std::vector<ViewObject> objects = view.objects(pageIndex);
  Builder b{page, index, objects};

  std::vector<Line> parts;
  for (auto &l : b.group())
    for (auto &s : b.split(l)) parts.push_back(std::move(s));
  b.attachScripts(parts);
  double vw = 0, vh = 0;
  view.pageSize(pageIndex, vw, vh);
  const double scale = vw * vh > 0 && std::isfinite(vw * vh) ? std::min({2.0, std::sqrt(6e6 / (vw * vh)), kLongestSide / vw, kLongestSide / vh}) : 1;
  auto side = [&](double length) { return length * scale < 2 * kLongestSide ? int(std::ceil(length * scale)) : 0; };
  const Image picture = view.render(pageIndex, scale, 0, 0, side(vw), side(vh), false);
  const Matrix toView = viewMatrix(page.content.crop, page.content.rotate);
  std::vector<bool> used(page.chars.size(), false);
  bool visible = false;
  for (auto &l : parts) {
    if (l.items.empty()) continue;
    std::vector<int> seen;
    b.crossCheck(l, seen);
    b.addGaps(l);
    b.judge(l);
    b.describe(l);
    for (int c : seen) used[c] = true;
    b.lookAt(l, picture, toView, scale);
    visible |= l.reason != QC_REASON_INVISIBLE_TEXT && l.reason != QC_REASON_HIDDEN_LAYER;
    page.lines.push_back(std::move(l));
  }
  size_t before = page.lines.size();
  b.addUnread(page.lines, used);
  visible |= page.lines.size() > before;
  if (page.content.truncated)
    for (auto &l : page.lines)
      b.refuse(l, QC_REASON_UNSUPPORTED_CONTENT, "This page's content couldn't be read to the end.");
  if (!visible) {
    page.kind = page.content.imageCount ? QC_PAGE_SCAN
                : page.content.pathCount ? QC_PAGE_ARTWORK
                                         : QC_PAGE_EMPTY;
  }
  return page;
}

}  // namespace qc
