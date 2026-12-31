#include <cmath>
#include <cstring>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <set>

#include "edit.h"

namespace qc {

namespace {

// Walks two documents side by side. Everything but the edited page's content
// and the additions to its resources has to be identical.
class StructureCheck {
 public:
  StructureCheck(QPDF &a, QPDF &b, int page, const std::set<QPDFObjGen> &retold) : retold_(retold) {
    auto pa = QPDFPageDocumentHelper(a).getAllPages(), pb = QPDFPageDocumentHelper(b).getAllPages();
    if (pa.size() != pb.size()) {
      why = "the number of pages changed";
      return;
    }
    auto oldPage = pa[page].getObjectHandle(), newPage = pb[page].getObjectHandle();
    page_ = oldPage.getObjGen();
    push(a.getRoot(), b.getRoot(), false);
    push(a.getTrailer().getKey("/Info"), b.getTrailer().getKey("/Info"), false);
    push(pa[page].getAttribute("/Resources", false), pb[page].getAttribute("/Resources", false), true);
    while (!todo_.empty() && why.empty()) {
      auto t = todo_.back();
      todo_.pop_back();
      step(t);
    }
  }
  std::string why;

 private:
  struct Task {
    QPDFObjectHandle a, b;
    bool mayGrow;  // resource dictionaries of the edited page can gain entries
    int depth;
  };
  void push(QPDFObjectHandle a, QPDFObjectHandle b, bool grow, int depth = 0) {
    if (a.isIndirect() && b.isIndirect() && !grow && !seen_.insert({a.getObjGen(), b.getObjGen()}).second) return;
    todo_.push_back({a, b, grow, depth});
  }
  void step(Task &t) {
    auto &a = t.a, &b = t.b;
    if (a.getTypeCode() != b.getTypeCode()) {
      why = "an object changed its type";
    } else if (a.isStream()) {
      dictionary(a.getDict(), b.getDict(), false, 0, true);
      auto x = a.getRawStreamData(), y = b.getRawStreamData();
      if (x->getSize() != y->getSize() || memcmp(x->getBuffer(), y->getBuffer(), x->getSize()) != 0)
        why = "a data stream outside the edit changed";
    } else if (a.isDictionary()) {
      dictionary(a, b, t.mayGrow, t.depth, false, a.isIndirect() && a.getObjGen() == page_);
    } else if (a.isArray()) {
      int n = a.getArrayNItems();
      if (n != b.getArrayNItems()) {
        why = "a list outside the edit changed";
        return;
      }
      for (int i = 0; i < n; i++) push(a.getArrayItem(i), b.getArrayItem(i), false);
    } else if (a.isString()) {
      if (a.getStringValue() != b.getStringValue()) why = "a string outside the edit changed";
    } else if (a.unparseResolved() != b.unparseResolved()) {
      why = "a value outside the edit changed";
    }
  }
  void dictionary(QPDFObjectHandle a, QPDFObjectHandle b, bool grow, int depth, bool stream, bool page = false) {
    std::set<std::string> keys = a.getKeys();
    if (!grow)
      for (auto &k : b.getKeys()) keys.insert(k);
    for (auto &k : keys) {
      if (stream && k == "/Length") continue;
      if (k == "/ActualText" && a.isIndirect() && retold_.count(a.getObjGen())) continue;
      if (page && (k == "/Contents" || k == "/Resources")) continue;
      push(a.getKey(k), b.getKey(k), grow && depth == 0 && (k == "/Font" || k == "/XObject"), depth + 1);
    }
  }
  std::vector<Task> todo_;
  std::set<std::pair<QPDFObjGen, QPDFObjGen>> seen_;
  QPDFObjGen page_;
  const std::set<QPDFObjGen> &retold_;  // structure elements whose ActualText follows the edit
};

int channelDifference(const uint8_t *a, const uint8_t *b) {
  return std::max({std::abs(a[0] - b[0]), std::abs(a[1] - b[1]), std::abs(a[2] - b[2])});
}

std::string quoted(const std::u32string &t) { return "\u201C" + toUtf8(t) + "\u201D"; }

class Checker {
 public:
  explicit Checker(const CheckInput &in)
      : in_(in), page_(*in.page), plan_(*in.plan), line_(in.page->lines[in.request->line]),
        view_(in.after, in.password) {}

  CheckReport run() {
    try {
      report_.ok = structure() && readBack() && ink() && surroundings();
    } catch (std::exception &e) {
      fail(std::string("The saved file couldn't be checked: ") + e.what());
    }
    return report_;
  }

 private:
  bool fail(std::string why) {
    report_.message = std::move(why);
    return report_.ok = false;
  }

  bool structure() {
    if (!view_.ok()) return fail("PDFium can't open the saved file.");
    if (view_.pageCount() != in_.beforeView->pageCount()) return fail("The number of pages changed.");
    QPDF a, b;
    openPdf(a, *in_.before, in_.password);
    openPdf(b, *in_.after, in_.password);
    std::set<QPDFObjGen> retold;
    auto altOf = [&](int glyph) {
      int alt = page_.content.ops[page_.content.glyphs[glyph].op].alt;
      if (alt >= 0 && page_.content.alts[alt].element.isIndirect()) retold.insert(page_.content.alts[alt].element.getObjGen());
    };
    for (size_t i = 0; i < line_.items.size(); i++)
      if (plan_.deleted[i] && !line_.items[i].isGap()) altOf(line_.items[i].glyph);
    for (auto &t : plan_.slots)
      if (t.kept < 0) altOf(t.fresh.style);
    StructureCheck s(a, b, in_.request->page, retold);
    if (!s.why.empty()) return fail("Something outside the edited line changed in the file: " + s.why + ".");
    after_ = readLines(b, in_.request->page, fonts_, view_);
    return true;
  }

  const Glyph *glyphAt(Point p, const std::u32string &text) const {
    const Glyph *best = nullptr;
    double least = 0.01 + 0.004 * line_.size;
    for (auto &g : after_.content.glyphs) {
      double d = std::hypot(g.origin.x - p.x, g.origin.y - p.y);
      if (d < least && g.text == text) least = d, best = &g;
    }
    return best;
  }

  Point slotPoint(const Slot &s) const {
    // The style letter may sit above or below the line's baseline.
    int ref = s.kept >= 0 ? line_.items[s.kept].glyph : s.fresh.style;
    return line_.at(s.pos, line_.above(page_.content.glyphs[ref].origin));
  }

  bool readBack() {
    size_t removed = 0, added = 0;
    for (size_t i = 0; i < plan_.deleted.size(); i++) removed += plan_.deleted[i] && !line_.items[i].isGap();
    for (auto &s : plan_.slots) added += s.kept < 0 && s.fresh.source != NewLetter::Gap;
    if (after_.content.glyphs.size() != page_.content.glyphs.size() - removed + added)
      return fail("The page doesn't have the expected number of letters after saving.");

    auto stale = [](const PageContent &c) {
      int n = 0;
      for (size_t i = 0; i < c.alts.size(); i++) n += c.alts[i].fixable && !altMatches(c, int(i));
      return n;
    };
    if (stale(after_.content) > stale(page_.content))
      return fail("Hidden replacement text no longer matches the letters.");

    auto seenAt = [&](Point p, int &index) {
      std::u32string t;
      double tol = 0.02 + 0.03 * line_.size;
      for (auto &c : after_.chars)
        if (!c.generated && std::hypot(c.origin.x - p.x, c.origin.y - p.y) <= tol) t += c.text, index = c.index;
      return t;
    };
    std::map<int, bool> isWhite;
    for (auto &c : after_.chars) isWhite[c.index] = isSpace(c.text[0]);

    int last = -1;            // PDFium's index of the previous letter
    bool spaceSince = false;  // a space belongs between it and the next one
    bool spaceIsNew = false, lastNew = false;
    for (auto &s : plan_.slots) {
      const bool fresh = s.kept < 0;
      const std::u32string &text = fresh ? s.fresh.text : line_.items[s.kept].text;
      const bool gap = fresh ? s.fresh.source == NewLetter::Gap : line_.items[s.kept].isGap();
      const bool white = fresh ? s.fresh.isSpace() : line_.items[s.kept].isSpace();
      Point p = gap ? Point() : slotPoint(s);
      if (!gap) {
        const Glyph *g = glyphAt(p, text);
        if (!g) return fail("Reading the file back, " + quoted(text) + " isn't where it should be.");
        if (fresh && !white) {
          const CodeInfo &i = g->font->info(g->code.value);
          if (g->font->embedded() && (!g->font->face || g->font->face->glyphState(i.gid) != Face::Good))
            return fail(quoted(text) + " has no outline in the saved font.");
          if (g->font->kind == PdfFont::Type3) return fail(quoted(text) + " was saved in a Type 3 font.");
          report_.letters++;
        }
      }
      if (white) {
        spaceSince = true;
        spaceIsNew |= fresh;
        continue;
      }
      int index = -1;
      std::u32string seen = seenAt(p, index);
      if (fresh) {
        if (!sameLetter(seen, text))
          return fail("PDFium reads " + (seen.empty() ? std::string("nothing") : quoted(seen)) + " where " +
                      quoted(text) + " was typed.");
      } else if (fold(seen) != fold(line_.items[s.kept].seen)) {
        return fail("PDFium no longer reads " + quoted(text) + ", which wasn't edited, as before.");
      }
      if (last >= 0 && index > last && index - last < 8) {
        bool readsSpace = false;
        for (int k = last + 1; k < index; k++) readsSpace |= isWhite.count(k) && isWhite[k];
        if (spaceSince && spaceIsNew && !readsSpace)
          return fail("The new word gap before " + quoted(text) + " isn't read as a space.");
        if (!spaceSince && (fresh || lastNew) && readsSpace)
          return fail("An unwanted space is read before " + quoted(text) + ".");
      }
      last = index;
      lastNew = fresh;
      spaceSince = spaceIsNew = false;
    }
    return true;
  }

  // Draws the page with and without the new letters. The difference must have
  // exactly the shape of the outlines that were chosen for them.
  bool ink() {
    std::vector<const Slot *> fresh;
    Rect area;
    Matrix toView = viewMatrix(page_.content.crop, page_.content.rotate);
    for (auto &s : plan_.slots) {
      if (s.kept >= 0 || s.fresh.isSpace()) continue;
      fresh.push_back(&s);
      for (double a : {s.pos, s.end})
        for (double v : {-0.5 * line_.size, 1.2 * line_.size}) {
          Point p = line_.at(a, v);
          area.add(toView.apply(p.x, p.y));
        }
    }
    if (fresh.empty()) return true;
    area = area.grown(0.5 * line_.size);
    double scale = std::min({48 / line_.size, 4000 / (area.x1 - area.x0), 4000 / (area.y1 - area.y0)});
    int w = int(std::ceil((area.x1 - area.x0) * scale)), h = int(std::ceil((area.y1 - area.y0) * scale));
    View without(in_.withoutNew, in_.password);
    if (!without.ok()) return fail("The comparison file couldn't be opened.");
    Image x = view_.render(in_.request->page, scale, area.x0, area.y0, w, h, false);
    Image y = without.render(in_.request->page, scale, area.x0, area.y0, w, h, false);
    if (x.px.empty() || y.px.empty()) return fail("The saved page couldn't be drawn.");
    std::vector<uint8_t> drawn(size_t(w) * h), expected(size_t(w) * h);
    for (size_t i = 0; i < drawn.size(); i++) drawn[i] = uint8_t(channelDifference(&x.px[i * 4], &y.px[i * 4]));

    Matrix pixels = toView * Matrix{scale, 0, 0, scale, -area.x0 * scale, -area.y0 * scale};
    bool allKnown = true;
    for (auto *s : fresh) {
      const Glyph &style = page_.content.glyphs[s->fresh.style];
      Point p = slotPoint(*s);
      Matrix m = style.trm;
      m.e = p.x;
      m.f = p.y;
      m = m * pixels;
      if (!s->fresh.face) {
        allKnown = false;
        int inkPixels = 0;
        Rect cell;
        for (double a : {s->pos, s->end})
          for (double v : {-0.3 * line_.size, line_.size}) {
            Point q = line_.at(a, v);
            cell.add(pixels.apply(q.x, q.y));
          }
        for (int yy = std::max(0, int(cell.y0)); yy < std::min(h, int(cell.y1)); yy++)
          for (int xx = std::max(0, int(cell.x0)); xx < std::min(w, int(cell.x1)); xx++)
            inkPixels += drawn[size_t(yy) * w + xx] > 6;
        if (inkPixels < 4) return fail(quoted(s->fresh.text) + " isn't visible on the saved page. It may be covered or cut off.");
        continue;
      }
      Gray g = drawGlyph(*s->fresh.face, s->fresh.gid, m, w, h);
      uint8_t top = 0;
      for (uint8_t v : g.px) top = std::max(top, v);
      const int solid = std::min(170, int(top * 0.8));
      int total = 0, hit = 0;
      for (size_t i = 0; i < g.px.size(); i++) {
        expected[i] = std::max(expected[i], g.px[i]);
        if (top && g.px[i] >= solid) total++, hit += drawn[i] > 6;
      }
      if (total < 3 || hit < 0.9 * total)
        return fail(quoted(s->fresh.text) + (hit == 0 ? " isn't visible on the saved page. It may be covered or cut off."
                                                      : " isn't drawn completely on the saved page."));
    }
    const int mode = page_.content.ops[page_.content.glyphs[fresh[0]->fresh.style].op].renderMode;
    if (allKnown && mode == 0) {
      // Nothing may appear beyond two pixels of the expected outlines. Letters
      // that only moved are left out: PDFium rounds widths, so they can sit a
      // fraction of a pixel apart in the two drawings.
      std::vector<uint8_t> moved(size_t(w) * h);
      for (auto &s : plan_.slots) {
        if (s.kept < 0 || line_.items[s.kept].isSpace()) continue;
        const Glyph &g = page_.content.glyphs[line_.items[s.kept].glyph];
        if (!g.font->face) continue;
        Point p = slotPoint(s);
        Matrix m = g.trm;
        m.e = p.x;
        m.f = p.y;
        Point at = pixels.apply(p.x, p.y);
        if (at.x < -200 || at.x > w + 200 || at.y < -200 || at.y > h + 200) continue;
        Gray k = drawGlyph(*g.font->face, g.font->info(g.code.value).gid, m * pixels, w, h);
        for (size_t i = 0; i < moved.size(); i++) moved[i] = std::max(moved[i], k.px[i]);
      }
      int stray = 0, solid = 0;
      for (int yy = 0; yy < h; yy++)
        for (int xx = 0; xx < w; xx++) {
          solid += expected[size_t(yy) * w + xx] > 127;
          if (drawn[size_t(yy) * w + xx] <= 40) continue;
          bool near = false;
          for (int dy = -2; dy <= 2 && !near; dy++)
            for (int dx = -2; dx <= 2 && !near; dx++) {
              int u = xx + dx, v = yy + dy;
              near = u >= 0 && v >= 0 && u < w && v < h && (expected[size_t(v) * w + u] > 0 || moved[size_t(v) * w + u] > 0);
            }
          stray += !near;
        }
      if (stray > std::max(4, solid / 100)) return fail("The new letters are drawn with a different shape than expected.");
    }
    return true;
  }

  // Only the part of the line that moved or changed may look different.
  bool surroundings() {
    double from = 1e30, to = -1e30, low = -kDescent * line_.size, high = kAscent * line_.size;
    auto cover = [&](double pos, double end, double base, const Face *face, int gid, const Matrix &m) {
      from = std::min({from, pos, end});
      to = std::max({to, pos, end});
      if (!face) {
        from -= 0.3 * line_.size;  // outlines unknown: leave room for overhang
        to += 0.3 * line_.size;
        low = std::min(low, base - 0.4 * line_.size);
        high = std::max(high, base + 1.1 * line_.size);
        return;
      }
      Rect b = glyphBox(*face, gid);
      if (b.empty()) return;
      Matrix shape = m;
      shape.e = shape.f = 0;
      Point o = line_.at(pos, base);
      for (double x : {b.x0, b.x1})
        for (double y : {b.y0, b.y1}) {
          Point p = shape.apply(x, y);
          p.x += o.x;
          p.y += o.y;
          from = std::min(from, line_.along(p));
          to = std::max(to, line_.along(p));
          low = std::min(low, line_.above(p));
          high = std::max(high, line_.above(p));
        }
    };
    auto coverOld = [&](int item, double pos, double end) {
      const Glyph &g = page_.content.glyphs[line_.items[item].glyph];
      cover(pos, end, line_.above(g.origin), g.font->face.get(), g.font->info(g.code.value).gid, g.trm);
    };
    for (size_t i = 0; i < line_.items.size(); i++)
      if (plan_.deleted[i] && !line_.items[i].isGap()) coverOld(int(i), line_.items[i].pos, line_.items[i].end);
    for (auto &s : plan_.slots) {
      if (s.kept >= 0) {
        const Item &i = line_.items[s.kept];
        if (i.isGap() || s.pos == i.pos) continue;
        coverOld(s.kept, i.pos, i.end);
        coverOld(s.kept, s.pos, s.end);
      } else {
        const Glyph &g = page_.content.glyphs[s.fresh.style];
        cover(s.pos, s.end, line_.above(g.origin), s.fresh.face, s.fresh.gid, g.trm);
      }
    }
    double vw, vh, bw, bh;
    if (!view_.pageSize(in_.request->page, vw, vh) || !in_.beforeView->pageSize(in_.request->page, bw, bh) ||
        vw != bw || vh != bh)
      return fail("The page size changed.");
    // PDFium snaps glyphs to whole pixels, so a rounding difference of 0.0001
    // point can move an untouched letter by a pixel at one scale. A real change
    // shows at every scale; only that counts.
    const double base = std::min(2.0, std::sqrt(6e6 / (vw * vh)));
    for (double scale : {base, base * 0.931, base * 1.043}) {
      if (!compareAt(scale, vw, vh, from, to, low, high)) return false;
      if (!report_.outside) return true;
    }
    return fail("The page changed outside the edited line (" + std::to_string(report_.outside) + " pixels).");
  }

  bool compareAt(double scale, double vw, double vh, double from, double to, double low, double high) {
    report_.inside = report_.outside = 0;
    const int w = std::max(1, int(vw * scale)), h = std::max(1, int(vh * scale));
    Image a = in_.beforeView->render(in_.request->page, scale, 0, 0, w, h, true);
    Image b = view_.render(in_.request->page, scale, 0, 0, w, h, true);
    if (a.px.empty() || b.px.empty()) return fail("The saved page couldn't be drawn.");
    report_.pages = 1;
    const double margin = 2 / scale;
    const Rect &c = page_.content.crop;
    const bool sideways = page_.content.rotate % 180 != 0;
    const double kx = (sideways ? c.y1 - c.y0 : c.x1 - c.x0) / vw, ky = (sideways ? c.x1 - c.x0 : c.y1 - c.y0) / vh;
    Matrix v = viewMatrix(c, page_.content.rotate);
    const double det = v.det();
    for (int y = 0; y < h; y++)
      for (int x = 0; x < w; x++) {
        const uint8_t *p = a.at(x, y), *q = b.at(x, y);
        if (p[0] == q[0] && p[1] == q[1] && p[2] == q[2]) continue;
        if (channelDifference(p, q) <= 2) continue;
        const double vx = (x + 0.5) / scale * kx - v.e, vy = (y + 0.5) / scale * ky - v.f;
        Point u{(vx * v.d - vy * v.c) / det, (vy * v.a - vx * v.b) / det};
        const double s = line_.along(u), t = line_.above(u);
        if (s < from - margin || s > to + margin || t < low - margin || t > high + margin) {
          report_.outside++;
        } else {
          report_.inside++;
        }
      }
    return true;
  }

  const CheckInput &in_;
  const PageText &page_;
  const Plan &plan_;
  const Line &line_;
  View view_;
  FontCache fonts_;
  PageText after_;
  CheckReport report_;
};

}  // namespace

CheckReport checkEdit(const CheckInput &in) { return Checker(in).run(); }

}  // namespace qc
