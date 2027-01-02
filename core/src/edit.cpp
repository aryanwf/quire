#include "edit.h"

#include <harfbuzz/hb.h>

#include <cmath>
#include <cstring>
#include <functional>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDFExc.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <qpdf/QPDFWriter.hh>
#include <qpdf/QUtil.hh>
#include <qpdf/RandomDataProvider.hh>
#include <set>
#include <stdexcept>

namespace qc {

bool normalizeInput(const std::string &utf8, std::u32string &out, std::string &why) {
  std::u32string raw;
  out.clear();
  if (!fromUtf8(utf8, raw)) {
    why = "The new text isn't valid UTF-8.";
    return false;
  }
  hb_unicode_funcs_t *uf = hb_unicode_funcs_get_default();
  for (char32_t c : raw) {
    if (c == '\n' || c == '\r' || c == 0x2028 || c == 0x2029) {
      why = "A line can't contain a line break.";
      return false;
    }
    if (c == '\t' || c == 0xA0) c = ' ';
    if (c < 0x20 || (c >= 0x7F && c < 0xA0)) {
      why = "The new text contains a control character.";
      return false;
    }
    hb_codepoint_t joined;
    if (!out.empty() && hb_unicode_compose(uf, out.back(), c, &joined)) {
      out.back() = joined;
    } else {
      out += c;
    }
  }
  while (!out.empty() && out.back() == ' ') out.pop_back();
  size_t lead = 0;
  while (lead < out.size() && out[lead] == ' ') lead++;
  out.erase(0, lead);
  return true;
}

namespace {

double medianOf(std::vector<double> v) {
  std::nth_element(v.begin(), v.begin() + v.size() / 2, v.end());
  return v[v.size() / 2];
}

// Text state that draws letters in the style of one operator from within another.
struct Restyle {
  double size = 0, scale = 1, rise = 0, charSpace = 0;
};

bool restyle(const PageContent &pc, const Line &line, int host, int style, Restyle &out) {
  const Glyph &h = pc.glyphs[host], &s = pc.glyphs[style];
  const ShowOp &x = pc.ops[h.op], &y = pc.ops[s.op];
  if (x.context != y.context || x.paint != y.paint || x.renderMode != y.renderMode || x.renderMode != 0 || x.alt != y.alt ||
      x.fontResource.empty() || y.fontResource.empty())
    return false;
  const Matrix &b = x.base;
  const double det = b.det();
  if (std::fabs(det) < 1e-12) return false;
  const Matrix inverse{b.d / det, -b.b / det, -b.c / det, b.a / det, 0, 0};
  const Matrix em{s.trm.a, s.trm.b, s.trm.c, s.trm.d, 0, 0};
  const Matrix m = em * inverse;
  if (std::fabs(m.b) > 1e-4 * std::fabs(m.a) || std::fabs(m.c) > 1e-4 * std::fabs(m.d) || m.d == 0 || m.a == 0) return false;
  const double up = line.above(s.origin) - line.above(h.origin);
  const Matrix offset = Matrix{1, 0, 0, 1, -line.uy * up, line.ux * up} * inverse;
  out.size = m.d;
  out.scale = m.a / m.d;
  out.rise = x.rise + offset.f;
  const double across = std::hypot(y.base.a, y.base.b) / std::hypot(b.a, b.b);
  out.charSpace = y.charSpace * y.scale * across / out.scale;
  return std::isfinite(out.size + out.scale + out.rise + out.charSpace);
}

class Planner {
 public:
  Planner(const PageText &page, const EditRequest &rq, const SuppliedFonts &fonts, View &view)
      : page_(page), rq_(rq), fonts_(fonts), view_(view), line_(page.lines[rq.line]) {}

  Plan run();

 private:
  friend class qc::LetterFinder;
  const Glyph &glyph(int item) const { return page_.content.glyphs[line_.items[item].glyph]; }
  const ShowOp &opOf(int glyphIndex) const { return page_.content.ops[page_.content.glyphs[glyphIndex].op]; }
  // User space length of one text space unit, negative when text runs backwards in it.
  double unit(int glyphIndex) const {
    const ShowOp &op = opOf(glyphIndex);
    return std::hypot(op.base.a, op.base.b) * (op.size * op.scale < 0 ? -1 : 1);
  }
  double em(int glyphIndex) const {
    const Matrix &m = page_.content.glyphs[glyphIndex].trm;
    return std::hypot(m.a, m.b);
  }

  bool style();
  bool diff();
  void chooseStyles();
  bool resolve(NewLetter &n, PlanLetter &report);
  bool resolveInFont(NewLetter &n, const PdfFont &f, std::string &why);
  void learnSpacing();
  double usualWidth(const PdfFont &f) const;
  void place();
  double between(size_t a, size_t b) const;
  double kerning(const Slot &a, const Slot &b) const;
  qc_anchor pickAnchor() const;
  void findConsequences();
  void rankCandidates(const std::set<std::u32string> &missing);
  bool contradictsReference(const PdfFont &f, int gid, char32_t letter);
  const Comparison &comparison(const PdfFont &f, size_t id);
  const std::pair<bool, std::string> &sameFont(const PdfFont &f, size_t id);

  const PageText &page_;
  const EditRequest &rq_;
  const SuppliedFonts &fonts_;
  View &view_;
  const Line &line_;
  Plan plan_;

  using Pair = std::tuple<const PdfFont *, uint32_t, uint32_t>;
  std::map<Pair, std::vector<double>> pairs_;
  std::map<const PdfFont *, int> kernedPairs_;
  std::map<std::pair<const PdfFont *, uint32_t>, int> usedOnPage_, usedOnLine_;
  std::map<std::pair<const PdfFont *, size_t>, std::pair<bool, std::string>> same_;
  std::map<std::pair<const PdfFont *, size_t>, Comparison> compared_;
  std::map<const PdfFont *, double> tracking_;  // usual gap between letters, in em
  double spaceWidth_ = -1;  // usual word gap, in em; -1 when unknown
};

// What a new size or colour means for this line, and whether everything around it can be left as it is.
bool Planner::style() {
  auto refuse = [&](const char *why) {
    plan_.message = why;
    return false;
  };
  const double k = rq_.size / line_.size;
  if (rq_.size != 0 && !(std::fabs(k - 1) < 1e-4)) {
    if (!(rq_.size >= kLeastSize && rq_.size <= kGreatestSize)) return refuse("The size has to be between 1 and 1000 points.");
    plan_.scale = k;
  }
  if (rq_.recolor)
    for (auto &i : line_.items)
      if (!i.isSpace()) plan_.recolor |= i.seenIndex < 0 || (page_.chars[i.seenIndex].color ^ rq_.color) >> 8;
  if (!plan_.restyled()) return true;
  plan_.changes = true;
  for (size_t k = 0; k < line_.items.size(); k++) {
    if (line_.items[k].isGap()) continue;
    const ShowOp &op = opOf(line_.items[k].glyph);
    if (op.renderMode != 0) return refuse("These letters are drawn with an outline, so their size and colour can't be changed.");
    if (op.fontResource.empty()) return refuse("The font here is set in an unusual way, so the size and colour can't be changed safely.");
    if (!plan_.recolor) continue;
    if (op.fillKind == ShowOp::Pattern) return refuse("These letters are filled with a pattern, so their colour can't be changed.");
    if (op.fillKind == ShowOp::Elsewhere) return refuse("The colour here is set in an unusual way, so it can't be changed safely.");
  }
  return true;
}

// Decides which letters stay. Letters keep their original bytes and font
// whenever they are common to both texts.
bool Planner::diff() {
  struct OldChar {
    char32_t c;
    int item;
  };
  std::vector<OldChar> a;
  for (size_t i = 0; i < line_.items.size(); i++) {
    const Item &it = line_.items[i];
    if (it.text.empty()) {
      a.push_back({U'\uFFFD', int(i)});
    } else if (it.isSpace()) {
      a.push_back({U' ', int(i)});
    } else {
      for (char32_t c : it.text) a.push_back({c, int(i)});
    }
  }
  const std::u32string &b = rq_.text;
  std::vector<int> match(a.size(), -1);
  size_t head = 0, tail = 0;
  while (head < a.size() && head < b.size() && a[head].c == b[head]) match[head] = int(head), head++;
  while (tail < a.size() - head && tail < b.size() - head && a[a.size() - 1 - tail].c == b[b.size() - 1 - tail]) {
    match[a.size() - 1 - tail] = int(b.size() - 1 - tail);
    tail++;
  }
  const size_t n = a.size() - head - tail, m = b.size() - head - tail;
  if (n && m && n * m < 4000000) {
    std::vector<std::vector<int>> t(n + 1, std::vector<int>(m + 1, 0));
    for (size_t i = n; i-- > 0;)
      for (size_t j = m; j-- > 0;)
        t[i][j] = a[head + i].c == b[head + j] ? t[i + 1][j + 1] + 1 : std::max(t[i + 1][j], t[i][j + 1]);
    for (size_t i = 0, j = 0; i < n && j < m;) {
      if (a[head + i].c == b[head + j]) {
        match[head + i++] = int(head + j++);
      } else if (t[i + 1][j] >= t[i][j + 1]) {
        i++;
      } else {
        j++;
      }
    }
  }
  // A ligature stays only if all of its letters do, side by side.
  std::vector<int> keptAt(b.size(), -1);
  plan_.deleted.assign(line_.items.size(), true);
  for (size_t i = 0; i < a.size();) {
    size_t j = i;
    bool whole = true;
    while (j < a.size() && a[j].item == a[i].item) {
      whole &= match[j] >= 0 && match[j] == match[i] + int(j - i);
      j++;
    }
    if (whole) {
      plan_.deleted[a[i].item] = false;
      for (size_t k = i; k < j; k++) keptAt[match[k]] = a[i].item;
    }
    i = j;
  }
  for (size_t k = 0; k < b.size(); k++) {
    Slot s;
    if (keptAt[k] >= 0) {
      if (!plan_.slots.empty() && plan_.slots.back().kept == keptAt[k]) continue;
      s.kept = keptAt[k];
    } else {
      s.fresh.text = std::u32string(1, b[k]);
      plan_.changes = true;
    }
    plan_.slots.push_back(s);
  }
  for (bool d : plan_.deleted) plan_.changes |= d;

  for (size_t i = 0; i < line_.items.size(); i++)
    if (plan_.deleted[i] && line_.items[i].locked) {
      plan_.message = "These letters carry a hidden description or a separate accent, or the file doesn't identify them, so they can't be changed safely.";
      return false;
    }
  for (size_t k = 1; k + 1 < plan_.slots.size(); k++)
    if (plan_.slots[k].kept < 0 && plan_.slots[k - 1].kept >= 0 && plan_.slots[k + 1].kept >= 0 &&
        line_.items[plan_.slots[k - 1].kept].locked && line_.items[plan_.slots[k + 1].kept].locked) {
      plan_.message = "These letters carry a hidden description or a separate accent, or the file doesn't identify them, so they can't be changed safely.";
      return false;
    }
  return true;
}

// Each new letter takes its font, size and colour from the letter it replaces,
// or from its neighbour.
void Planner::chooseStyles() {
  auto &slots = plan_.slots;
  auto usable = [&](int item) { return item >= 0 && item < int(line_.items.size()) && !line_.items[item].isGap() && !line_.items[item].isSpace(); };
  auto isScript = [&](int item) {
    return std::fabs(line_.above(glyph(item).origin)) > 0.08 * line_.size;
  };
  auto level = [&](int item) { return isScript(item); };
  // The text is written after the letter before it where that has the same
  // style, so that readers find it in the right order.
  auto sameStyle = [&](int a, int b) {
    const ShowOp &x = opOf(a), &y = opOf(b);
    return x.font == y.font && x.context == y.context && x.fontResource == y.fontResource && x.size == y.size &&
           x.charSpace == y.charSpace && x.wordSpace == y.wordSpace && x.scale == y.scale && x.renderMode == y.renderMode &&
           x.paint == y.paint && x.alt == y.alt && std::fabs(unit(a) - unit(b)) < 1e-9 &&
           std::fabs(line_.above(page_.content.glyphs[a].origin) - line_.above(page_.content.glyphs[b].origin)) < 1e-3 * line_.size;
  };
  int previous = -1;  // item before this run
  for (size_t k = 0; k < slots.size();) {
    if (slots[k].kept >= 0) {
      previous = slots[k++].kept;
      continue;
    }
    size_t end = k;
    while (end < slots.size() && slots[end].kept < 0) end++;
    int next = end < slots.size() ? slots[end].kept : int(line_.items.size());
    std::vector<int> replaced;
    for (int i = previous + 1; i < next; i++)
      if (usable(i)) replaced.push_back(i);
    // New words don't follow the ups and downs of a formula they replace.
    if (std::any_of(replaced.begin(), replaced.end(), [&](int i) { return level(i) != level(replaced[0]); }) ||
        (!replaced.empty() && isScript(replaced[0]) && end - k > 2)) {
      std::vector<int> plain;
      for (int i : replaced)
        if (!isScript(i)) plain.push_back(i);
      replaced = plain;
    }
    int left = previous, right = next;
    while (left >= 0 && !usable(left)) left--;
    while (right < int(line_.items.size()) && !usable(right)) right++;
    if (right >= int(line_.items.size())) right = -1;
    for (size_t s = k; s < end; s++) {
      NewLetter &n = slots[s].fresh;
      int from;
      if (!replaced.empty()) {
        from = replaced[std::min(s - k, replaced.size() - 1)];
        n.before = false;
      } else {
        bool atWordStart = left < 0 || (left != previous && right >= 0 && slots[end - 1].fresh.text != U" ");
        from = atWordStart && right >= 0 ? right : left;
        if (from >= 0 && isScript(from) && (slots[k].fresh.text == U" " || end - k > 2))
          for (int d = 1; d < int(line_.items.size()); d++) {
            const int i = from == right ? from + d : from - d, j = from == right ? from - d : from + d;
            if (usable(i) && !isScript(i)) { from = i; break; }
            if (usable(j) && !isScript(j)) { from = j; break; }
          }
        n.before = from == right && from != left;
      }
      if (from < 0) from = 0;
      n.style = n.anchor = line_.items[from].glyph;
      if (replaced.empty()) {
        int p = previous;
        while (p >= 0 && line_.items[p].isGap()) p--;
        Restyle r;
        if (p >= 0 && sameStyle(line_.items[p].glyph, n.style)) {
          n.anchor = line_.items[p].glyph, n.before = false;
        } else if (p >= 0 && restyle(page_.content, line_, line_.items[p].glyph, n.style, r)) {
          n.anchor = line_.items[p].glyph, n.before = false, n.restyle = true;
        }
      }
    }
    k = end;
  }
}

void Planner::learnSpacing() {
  std::vector<double> spaces, pageSpaces;
  std::map<const PdfFont *, std::vector<double>> usual, usualOnPage;
  for (auto &l : page_.lines) {
    const bool mine = &l == &line_;
    for (size_t k = 0; k < l.items.size(); k++) {
      const Item &i = l.items[k];
      if (i.isGap()) continue;
      const Glyph &g = page_.content.glyphs[i.glyph];
      usedOnPage_[{g.font, g.code.value}]++;
      if (mine) usedOnLine_[{g.font, g.code.value}]++;
      if (k == 0) continue;
      const Item &q = l.items[k - 1];
      const double e = em(i.glyph);
      if (!i.isSpace() && !q.isSpace()) {
        const Glyph &h = page_.content.glyphs[q.glyph];
        double r = (i.pos - q.end) / e;
        if (h.font == g.font && std::fabs(r) < 0.25 && std::fabs(em(q.glyph) - e) < 0.01 * e) {
          pairs_[{g.font, h.code.value, g.code.value}].push_back(r);
          (mine ? usual : usualOnPage)[g.font].push_back(r);
        }
      }
      if (!i.isSpace() && q.isSpace() && k >= 2 && !l.items[k - 2].isSpace()) {
        double w = (i.pos - l.items[k - 2].end) / e;
        if (w > 0.05 && w < 1.5) (mine ? spaces : pageSpaces).push_back(w);
      }
    }
  }
  for (auto *known : {&usualOnPage, &usual})
    for (auto &u : *known)
      if (u.second.size() >= 3) tracking_[u.first] = medianOf(u.second);
  for (auto &t : tracking_)
    if (std::fabs(t.second) < 0.004) t.second = 0;
  for (auto &p : pairs_)
    if (std::fabs(medianOf(p.second) - tracking_[std::get<0>(p.first)]) > 0.004) kernedPairs_[std::get<0>(p.first)]++;
  // One or two wide gaps are more likely a table or a form than the usual space.
  if (!spaces.empty() && (spaces.size() >= 3 || medianOf(spaces) < 0.45)) {
    spaceWidth_ = medianOf(spaces);
  } else if (!pageSpaces.empty() && medianOf(pageSpaces) < 0.6) {
    spaceWidth_ = medianOf(pageSpaces);
  }
}

// A shape can be checked against a supplied font once most other letters show
// that both are the same typeface.
bool Planner::contradictsReference(const PdfFont &f, int gid, char32_t letter) {
  for (size_t id = 0; id < fonts_.size(); id++) {
    const Comparison &c = comparison(f, id);
    if (c.agreeing < 5 || c.agreeing * 10 < c.letters * 6) continue;
    int g = fonts_[id]->gidForUnicode(letter);
    if (g <= 0 || fonts_[id]->glyphState(g) != Face::Good) continue;
    if (glyphDifference(*f.face, gid, *fonts_[id], g) > 0.06) return true;
  }
  return false;
}

const Comparison &Planner::comparison(const PdfFont &f, size_t id) {
  auto it = compared_.find({&f, id});
  if (it == compared_.end()) it = compared_.emplace(std::make_pair(&f, id), compareFonts(f, *fonts_[id])).first;
  return it->second;
}

bool Planner::resolveInFont(NewLetter &n, const PdfFont &f, std::string &why) {
  const std::string shown = "\u201C" + toUtf8(n.text) + "\u201D";
  why = shown + " isn't in this font";
  if (f.face && !mayEmbed(f.face->fsType(), why)) {
    plan_.flags |= QC_FLAG_FONT_RESTRICTED;
    why = "The font in the file can't be reused: " + why + ".";
    return false;
  }
  auto suspicious = [&](int gid) {
    char32_t other = 0;
    if (n.text.size() == 1 && isStandIn(*f.face, gid, n.text[0])) {
      why = shown + " is only a placeholder in this font";
      return true;
    }
    if (n.text.size() == 1 && contradictsReference(f, gid, n.text[0])) {
      why = "The shape the file calls " + shown + " differs from that letter in the full font";
      return true;
    }
    if (n.text.size() != 1 || !looksLikeAnotherLetter(*f.face, gid, n.text[0], fonts_, other)) return false;
    why = "The file calls a shape " + shown + ", but it looks like \u201C" + toUtf8(other) + "\u201D";
    return true;
  };

  // With small capitals or alternates, one letter has several shapes. Which one
  // belongs here can't be told from the file.
  std::vector<int> shapes;
  const Code *best = nullptr;
  long bestRank = -1;
  int aliasGid = -1;
  double aliasWidth = 0;
  bool contested = false;
  const std::vector<Code> codes = f.codesFor(n.text);
  for (const Code &c : codes) {
    const CodeInfo &i = f.info(c.value);
    if (i.conflict) {
      contested = true;
      continue;
    }
    const int onLine = usedOnLine_.count({&f, c.value}) ? usedOnLine_[{&f, c.value}] : 0;
    const int onPage = usedOnPage_.count({&f, c.value}) ? usedOnPage_[{&f, c.value}] : 0;
    bool widthOk;
    if (f.embedded()) {
      if (!f.face || f.face->glyphState(i.gid) != Face::Good) continue;
      double own = f.face->advance(i.gid);
      widthOk = i.explicitWidth && i.width > 0 && (onPage || std::fabs(own - i.width) < 60);
      if (!i.readable || !widthOk) {
        if (own > 0) aliasGid = i.gid, aliasWidth = own;
        continue;
      }
      bool known = false;
      for (int g : shapes) known |= g == i.gid || glyphDifference(*f.face, g, *f.face, i.gid) < 0.02;
      if (!known) shapes.push_back(i.gid);
    } else {
      // The viewer supplies the shapes; only letters every viewer must have count.
      if (i.name.empty() || !(i.explicitWidth && i.width > 0) || !(onPage || f.standard14)) continue;
    }
    long rank = onLine * 1000000L + onPage * 100L + (i.corroborated ? 1 : 0);
    if (rank > bestRank) bestRank = rank, best = &c;
  }
  if (shapes.size() > 1) {
    why = "This font has more than one shape for " + shown + ", and it isn't clear which belongs here";
    return false;
  }
  if (best) {
    const CodeInfo &i = f.info(best->value);
    if (f.embedded() && suspicious(i.gid)) return false;
    if (f.embedded() && !i.corroborated && n.text.size() == 1 && likeness(*f.face, i.gid, n.text[0], fonts_) != Likeness::Fits)
      plan_.flags |= QC_FLAG_UNCONFIRMED;
    n.source = NewLetter::Encoded;
    n.code = *best;
    n.gid = i.gid;
    n.face = f.face.get();
    n.width = i.width;
    return true;
  }
  if (!f.face || f.program == PdfFont::OpenType) return false;
  if (aliasGid < 0 && n.text.size() == 1) {
    int g = f.programGid(n.text[0]);
    if (g > 0 && f.face->glyphState(g) == Face::Good) aliasGid = g;
    if (g > 0 && f.face->glyphState(g) == Face::Broken)
      why = "Only parts of " + shown + " are left in this font";
    for (auto &d : f.drawableLetters())
      if (aliasGid > 0 && f.info(d.second.value).gid == aliasGid && !sameLetter(std::u32string(1, d.first), n.text))
        aliasGid = -1, contested = true;
    if (aliasGid > 0) aliasWidth = f.face->advance(aliasGid);
  }
  if (aliasGid > 0 && aliasWidth > 0 && !suspicious(aliasGid)) {
    n.source = NewLetter::Alias;
    n.gid = aliasGid;
    n.face = f.face.get();
    n.width = aliasWidth;
    return true;
  }
  if (contested) why = "The file contradicts itself about which shape is " + shown;
  return false;
}

const std::pair<bool, std::string> &Planner::sameFont(const PdfFont &f, size_t id) {
  auto it = same_.find({&f, id});
  if (it == same_.end()) {
    std::string why;
    bool ok = isSameFont(f, *fonts_[id], comparison(f, id), why);
    it = same_.emplace(std::make_pair(&f, id), std::make_pair(ok, why)).first;
  }
  return it->second;
}

bool Planner::resolve(NewLetter &n, PlanLetter &report) {
  const ShowOp &op = opOf(n.style);
  const PdfFont &f = *op.font;
  report.text = n.text;
  report.font = f.name;
  if (n.isSpace()) {
    report.step = QC_STEP_ORIGINAL;
    for (const Code &c : f.codesFor(U" ")) {
      const CodeInfo &i = f.info(c.value);
      if (i.conflict || !i.readable || !i.explicitWidth || i.width <= 0) continue;
      if (f.embedded() && (!f.face || f.face->glyphState(i.gid) != Face::Blank)) continue;
      n.source = NewLetter::Encoded;
      n.code = c;
      n.width = i.width;
      return true;
    }
    n.source = NewLetter::Gap;
    report.detail = "word gap, as the rest of the file does it";
    return true;
  }
  char32_t c = n.text[0];
  const bool emoji = c >= 0x1F000 && c < 0x20000;
  if (c == U'\uFFFD' || isComplexScript(c) || emoji) {
    report.step = QC_STEP_REFUSED;
    report.unsupported = true;
    report.detail = c == U'\uFFFD' ? "The new text contains an unknown letter."
                    : emoji         ? "Emoji are pictures, which a line of text can't hold."
                                   : "This script needs shaping, which isn't supported yet.";
    return false;
  }
  std::string why;
  if (resolveInFont(n, f, why)) {
    report.step = QC_STEP_ORIGINAL;
    if (!f.embedded()) {
      plan_.flags |= QC_FLAG_NOT_EMBEDDED;
      report.detail = "the font isn't in the file; each viewer supplies it";
    } else if (n.source == NewLetter::Alias) {
      report.detail = "in the embedded font, though the file didn't use it before";
    }
    return true;
  }
  std::set<const PdfFont *> tried{&f};
  for (auto &o : page_.content.ops) {
    if (!tried.insert(o.font).second || !isSibling(f, *o.font)) continue;
    std::string other;
    if (!resolveInFont(n, *o.font, other)) continue;
    n.sibling = o.font;
    report.step = QC_STEP_ORIGINAL;
    report.detail = "from another part of the same font in this file";
    return true;
  }
  auto fits = [&](size_t id) {
    int g = fonts_[id]->gidForUnicode(c);
    return g > 0 && fonts_[id]->glyphState(g) == Face::Good && fonts_[id]->advance(g) > 0 && !isStandIn(*fonts_[id], g, c);
  };
  // The supplied fonts have to agree among themselves on this letter.
  auto disputed = [&](size_t id) {
    int g = fonts_[id]->gidForUnicode(c);
    SuppliedFonts others;
    for (size_t k = 0; k < fonts_.size(); k++) {
      if (k == id) continue;
      others.push_back(fonts_[k]);
      if (fits(k) && sameFont(f, k).first && glyphDifference(*fonts_[id], g, *fonts_[k], fonts_[k]->gidForUnicode(c)) > 0.06)
        return true;
    }
    char32_t other = 0;
    return looksLikeAnotherLetter(*fonts_[id], g, c, others, other);
  };
  auto use = [&](size_t id) {
    n.source = NewLetter::Supplied;
    n.face = fonts_[id].get();
    n.gid = fonts_[id]->gidForUnicode(c);
    n.width = fonts_[id]->advance(n.gid);
    report.font = fonts_[id]->displayName();
    plan_.flags |= QC_FLAG_FONT_CHANGED;
  };
  if (f.face)
    for (size_t id = 0; id < fonts_.size(); id++) {
      if (!fits(id) || !sameFont(f, id).first) continue;
      std::string licence;
      if (!mayEmbed(fonts_[id]->fsType(), licence)) {
        why += "; the full font can't be used because " + licence;
        continue;
      }
      if (disputed(id)) {
        why += "; the supplied fonts disagree about its shape";
        continue;
      }
      use(id);
      report.step = QC_STEP_COMPLETED;
      report.detail = sameFont(f, id).second;
      return true;
    }
  if (rq_.matchFont >= 0 && size_t(rq_.matchFont) < fonts_.size()) {
    std::string licence;
    if (!fits(rq_.matchFont)) {
      why += "; the chosen font doesn't have it either";
    } else if (!mayEmbed(fonts_[rq_.matchFont]->fsType(), licence)) {
      why += "; the chosen font can't be used because " + licence;
    } else {
      use(rq_.matchFont);
      report.step = QC_STEP_MATCHED;
      report.detail = "a different font, chosen for this letter";
      return true;
    }
  }
  if (why.back() != '.') why += ".";
  report.step = QC_STEP_REFUSED;
  report.detail = why;
  return false;
}

double Planner::kerning(const Slot &a, const Slot &b) const {
  auto fontOf = [&](const Slot &s) {
    return s.kept >= 0 ? glyph(s.kept).font : opOf(s.fresh.style).font;
  };
  auto codeOf = [&](const Slot &s, uint32_t &c) {
    if (s.kept >= 0) c = glyph(s.kept).code.value;
    else if (s.fresh.source == NewLetter::Encoded && !s.fresh.sibling) c = s.fresh.code.value;
    else return false;
    return true;
  };
  auto textOf = [&](const Slot &s) { return s.kept >= 0 ? line_.items[s.kept].text : s.fresh.text; };
  const PdfFont *f = fontOf(a);
  const auto known = tracking_.find(f);
  const double usual = known == tracking_.end() ? 0 : known->second;
  if (f != fontOf(b)) return usual;
  uint32_t ca, cb;
  if (codeOf(a, ca) && codeOf(b, cb)) {
    auto it = pairs_.find({f, ca, cb});
    if (it != pairs_.end()) return medianOf(it->second);
  }
  // Kern unseen pairs only where the document kerns at all.
  auto k = kernedPairs_.find(f);
  if (k == kernedPairs_.end() || k->second < 3) return usual;
  const Face *face = f->face.get();
  if (a.kept < 0 && a.fresh.source == NewLetter::Supplied) face = a.fresh.face;
  if (b.kept < 0 && b.fresh.source == NewLetter::Supplied) face = b.fresh.face;
  std::u32string ta = textOf(a), tb = textOf(b);
  if (!face || !FT_IS_SFNT(face->ft()) || ta.size() != 1 || tb.size() != 1) return usual;
  int ga = face->gidForUnicode(ta[0]), gb = face->gidForUnicode(tb[0]);
  if (ga <= 0 || gb <= 0) return usual;
  double v = fontKerning(*face, ga, gb) / 1000;
  return usual + (std::fabs(v) < 0.2 ? v : 0);
}

// Distance between two neighbours of the new line, in user space.
double Planner::between(size_t ia, size_t ib) const {
  const Slot &a = plan_.slots[ia], &b = plan_.slots[ib];
  auto &items = line_.items;
  if (a.kept >= 0 && b.kept == a.kept + 1) return items[b.kept].pos - items[a.kept].end;
  auto space = [&](const Slot &s) { return s.kept >= 0 ? items[s.kept].isSpace() : s.fresh.isSpace(); };
  if (space(a)) {
    const double lead = b.kept >= 0 ? items[b.kept].lead : 0;
    if (a.kept >= 0 && a.kept + 1 < int(items.size()))
      return items[a.kept + 1].pos - items[a.kept + 1].lead - items[a.kept].end + lead;
    return lead;
  }
  if (space(b)) {
    if (b.kept > 0) return items[b.kept].pos - items[b.kept - 1].end;
    return 0;
  }
  int g = a.kept >= 0 ? items[a.kept].glyph : a.fresh.style;
  return kerning(a, b) * em(g) + (b.kept >= 0 ? items[b.kept].lead : 0);
}

// For a letter that nothing can draw.
double Planner::usualWidth(const PdfFont &f) const {
  double sum = 0;
  int n = 0;
  for (auto &g : page_.content.glyphs) {
    if (g.font != &f || g.text.empty() || isSpace(g.text[0])) continue;
    if (const double w = f.info(g.code.value).width; w > 0) sum += w, n++;
  }
  return n ? sum / n : 500;
}

void Planner::place() {
  auto &slots = plan_.slots;
  double pen = 0;
  for (size_t k = 0; k < slots.size(); k++) {
    Slot &s = slots[k];
    double width;
    if (s.kept >= 0) {
      width = line_.items[s.kept].end - line_.items[s.kept].pos;
    } else {
      const ShowOp &op = opOf(s.fresh.style);
      const double e = em(s.fresh.style);
      double natural = (s.fresh.width / 1000 * op.size + op.charSpace) * op.scale * unit(s.fresh.style);
      if (s.fresh.isSpace()) {
        width = spaceWidth_ > 0 ? spaceWidth_ * e : s.fresh.source == NewLetter::Encoded ? natural : 0.25 * e;
      } else {
        width = natural;
      }
      s.fresh.advance = width;
    }
    if (k > 0) pen += between(k - 1, k);
    if (k == 0 && s.kept >= 0 && s.kept == 0) pen = line_.items[0].pos;
    s.pos = pen;
    s.end = pen += width;
    if (s.kept >= 0 && std::fabs(s.pos - line_.items[s.kept].pos) < 1e-5 * line_.size) {
      s.pos = line_.items[s.kept].pos;
      s.end = pen = line_.items[s.kept].end;
    }
  }
  if (plan_.scale != 1)
    for (auto &s : slots) s.pos *= plan_.scale, s.end *= plan_.scale;
  plan_.widthChange = slots.back().end - line_.end();
  plan_.anchor = rq_.anchor == QC_ANCHOR_AUTO ? pickAnchor() : rq_.anchor;
  double move = plan_.anchor == QC_ANCHOR_RIGHT    ? -plan_.widthChange
                : plan_.anchor == QC_ANCHOR_CENTER ? -plan_.widthChange / 2
                                                   : 0;
  if (std::fabs(move) < 1e-5 * line_.size) move = 0;
  for (auto &s : slots) s.pos += move, s.end += move;
  plan_.placed = true;
}

struct Neighbour {
  double start, end, up;
  bool alike;  // of about the same size
};

// Lines close above and below. Headings often change size from line to line.
std::vector<Neighbour> neighbours(const PageText &page, const Line &line, bool anySize = false) {
  std::vector<Neighbour> out;
  for (auto &l : page.lines) {
    if (&l == &line || l.items.empty() || l.reason == QC_REASON_NOT_VISIBLE) continue;
    if (std::fabs(l.ux - line.ux) > 2e-3 || std::fabs(l.uy - line.uy) > 2e-3) continue;
    const bool alike = std::fabs(l.size - line.size) <= 0.25 * line.size;
    if (!alike && (!anySize || l.size > 2.2 * line.size || line.size > 2.2 * l.size)) continue;
    const double up = line.above(l.origin), start = line.along(l.origin), end = start + l.end();
    const double size = std::max(l.size, line.size);
    if (std::fabs(up) < 0.5 * line.size || std::fabs(up) > (alike ? 3.2 : 2.2) * size) continue;
    if (start < line.end() && end > 0) out.push_back({start, end, up, alike});
  }
  return out;
}

qc_anchor Planner::pickAnchor() const {
  int left = 0, right = 0, center = 0;
  const double tol = 0.08 * line_.size + 0.2, mid = line_.end() / 2;
  double least = 1e30, most = -1e30;  // where the lines with the same right edge start
  for (auto &n : neighbours(page_, line_, true)) {
    left += std::fabs(n.start) < tol;
    if (n.alike && std::fabs(n.end - line_.end()) < tol) {
      right++;
      least = std::min(least, n.start);
      most = std::max(most, n.start);
    }
    center += std::fabs((n.start + n.end) / 2 - mid) < tol;
  }
  if (left) return QC_ANCHOR_LEFT;
  // Lines that share both edges among themselves are justified, and this one is
  // merely indented.
  const double width = std::max(page_.content.crop.x1 - page_.content.crop.x0, page_.content.crop.y1 - page_.content.crop.y0);
  if (right >= 2 && most - least > tol) return QC_ANCHOR_RIGHT;
  if (right == 1 && line_.end() < 0.3 * width && line_.end() - least < 0.3 * width) return QC_ANCHOR_RIGHT;
  if (center) return QC_ANCHOR_CENTER;
  return QC_ANCHOR_LEFT;
}

void Planner::findConsequences() {
  const double from = plan_.slots.front().pos, to = plan_.slots.back().end;
  const double scale = plan_.scale, size = line_.size * scale;
  const double up = kAscent * size, down = kDescent * size;
  for (double a : {from, to})
    for (double v : {-down, up}) plan_.newBounds.add(line_.at(a, v));

  Rect tight;
  for (double a : {from, to})
    for (double v : {-0.2 * size, 0.7 * size}) tight.add(line_.at(a, v));
  const Rect &crop = page_.content.crop;
  if (tight.x0 < crop.x0 - 0.01 || tight.y0 < crop.y0 - 0.01 || tight.x1 > crop.x1 + 0.01 || tight.y1 > crop.y1 + 0.01)
    if (from < line_.start() - 0.01 || to > line_.end() + 0.01 || scale > 1) plan_.flags |= QC_FLAG_OFF_PAGE;

  // Ground covered now that wasn't before.
  std::vector<std::pair<double, double>> grown;
  const double slack = 0.02 * line_.size;
  if (from < line_.start() - slack) grown.push_back({from, line_.start()});
  if (to > line_.end() + slack) grown.push_back({line_.end(), to});
  auto spanOf = [&](const Rect &r, double &a0, double &a1, double &u0, double &u1) {
    a0 = u0 = 1e30;
    a1 = u1 = -1e30;
    for (double x : {r.x0, r.x1})
      for (double y : {r.y0, r.y1}) {
        a0 = std::min(a0, line_.along({x, y})), a1 = std::max(a1, line_.along({x, y}));
        u0 = std::min(u0, line_.above({x, y})), u1 = std::max(u1, line_.above({x, y}));
      }
  };
  const double low = -0.18 * line_.size, high = 0.68 * line_.size;
  auto hits = [&](double a0, double a1, double u0, double u1) {
    for (auto &g : grown)
      if (a0 < g.second && a1 > g.first && u0 < high * scale && u1 > low * scale) return true;
    // Taller letters reach into what is above and below them.
    return scale > 1 && a0 < to && a1 > from && ((u0 < high * scale && u1 > high + slack && u0 >= high - slack) || (u1 > low * scale && u0 < low - slack && u1 <= low + slack));
  };
  // Compares each letter's old and new place, so text that slides over
  // something in the middle of the line is noticed too.
  auto newlyCovers = [&](double a0, double a1, double u0, double u1) {
    const double inset = 0.06 * line_.size;
    auto shared = [&](double from, double to, int ref, double scale) {
      const Glyph &g = page_.content.glyphs[ref];
      const double base = line_.above(g.origin) * scale, size = std::hypot(g.trm.c, g.trm.d) * scale;
      if (u0 >= base + 0.68 * size || u1 <= base - 0.18 * size) return 0.0;
      return std::max(0.0, std::min(a1, to) - std::max(a0, from));
    };
    double before = 0, after = 0;
    int last = line_.items.front().glyph;
    for (auto &i : line_.items) {
      if (!i.isGap()) last = i.glyph;
      before += shared(i.pos, i.end, last, 1);  // word gaps too: the line ran across there already
    }
    for (auto &s : plan_.slots)
      if (!(s.kept >= 0 ? line_.items[s.kept].isSpace() : s.fresh.isSpace()))
        after += shared(s.pos, s.end, s.kept >= 0 ? line_.items[s.kept].glyph : s.fresh.style, scale);
    return after > before + inset;
  };
  for (auto &l : page_.lines) {
    if (&l == &line_ || l.reason == QC_REASON_HIDDEN_LAYER || l.reason == QC_REASON_INVISIBLE_TEXT) continue;
    double a0, a1, u0, u1;
    if (l.items.empty()) {
      spanOf(l.bounds, a0, a1, u0, u1);
      if (newlyCovers(a0, a1, u0, u1)) plan_.flags |= QC_FLAG_COLLISION;
      continue;
    }
    for (auto &i : l.items) {
      if (i.isSpace()) continue;
      const double up = l.above(page_.content.glyphs[i.glyph].origin);
      a0 = u0 = 1e30, a1 = u1 = -1e30;
      for (double a : {i.pos, i.end})
        for (double v : {up - 0.18 * l.size, up + 0.68 * l.size}) {
          Point p = l.at(a, v);
          a0 = std::min(a0, line_.along(p)), a1 = std::max(a1, line_.along(p));
          u0 = std::min(u0, line_.above(p)), u1 = std::max(u1, line_.above(p));
        }
      if (newlyCovers(a0, a1, u0, u1)) {
        plan_.flags |= QC_FLAG_COLLISION;
        break;
      }
    }
  }
  const bool moves = std::fabs(plan_.widthChange) > slack || plan_.restyled();
  const double len = line_.end();
  auto runInto = [&](const Rect &box, double &a0, double &a1, double &u0, double &u1) {
    spanOf(box, a0, a1, u0, u1);
    const bool around = a0 <= slack && a1 >= len - slack && u0 <= low + slack && u1 >= high - slack;
    if (around) {
      if (!grown.empty() && (from < a0 - slack || to > a1 + slack)) plan_.flags |= QC_FLAG_COLLISION;
      if (scale > 1 && (low * scale < u0 - slack || high * scale > u1 + slack)) plan_.flags |= QC_FLAG_COLLISION;
    } else if (hits(a0, a1, u0, u1) || newlyCovers(a0, a1, u0, u1)) {
      plan_.flags |= QC_FLAG_COLLISION;
    }
  };
  for (auto &box : view_.overlays(rq_.page)) {
    double a0, a1, u0, u1;
    runInto(box, a0, a1, u0, u1);
  }
  for (auto &o : view_.objects(rq_.page)) {
    double a0, a1, u0, u1;
    runInto(o.box, a0, a1, u0, u1);
    spanOf(o.ink, a0, a1, u0, u1);
    if (moves && u1 - u0 < 0.12 * line_.size && u0 > -0.35 * line_.size && u1 < 0.5 * line_.size &&
        a0 > -0.1 * len - line_.size && a1 < 1.1 * len + line_.size && a1 - a0 > 0.5 * line_.size && a1 > 0 && a0 < len)
      plan_.flags |= QC_FLAG_DECORATION;
  }

  auto near = neighbours(page_, line_);
  if (near.size() >= 2) {
    double right = line_.end(), left = line_.start();
    for (auto &n : near) right = std::max(right, n.end), left = std::min(left, n.start);
    if (to > right + 0.2 * line_.size || from < left - 0.2 * line_.size) plan_.flags |= QC_FLAG_PAST_COLUMN;
  }
  for (size_t i = 0; i < line_.items.size(); i++)
    if (!line_.items[i].isGap() && opOf(line_.items[i].glyph).tagged) plan_.flags |= QC_FLAG_TAGGED;
}

void Planner::rankCandidates(const std::set<std::u32string> &missing) {
  const PdfFont *f = nullptr;
  for (auto &s : plan_.slots)
    if (s.kept < 0 && missing.count(s.fresh.text)) {
      f = opOf(s.fresh.style).font;
      break;
    }
  if (!f) return;
  for (size_t id = 0; id < fonts_.size(); id++) {
    const Face &face = *fonts_[id];
    Candidate c;
    c.id = int(id);
    c.name = face.displayName();
    c.coversAll = true;
    int covered = 0;
    for (auto &m : missing) {
      int g = m.size() == 1 ? face.gidForUnicode(m[0]) : -1;
      bool has = g > 0 && face.glyphState(g) == Face::Good;
      c.coversAll &= has;
      covered += has;
    }
    if (!covered) continue;
    c.allowed = mayEmbed(face.fsType(), c.detail);
    if (f->face) {
      c.match = comparison(*f, id);
      if (!sameFont(*f, id).first && c.detail.empty()) c.detail = sameFont(*f, id).second;
    }
    plan_.candidates.push_back(std::move(c));
  }
  std::stable_sort(plan_.candidates.begin(), plan_.candidates.end(), [](const Candidate &a, const Candidate &b) {
    if (a.allowed != b.allowed) return a.allowed;
    if (a.coversAll != b.coversAll) return a.coversAll;
    return a.match.score() < b.match.score();
  });
}

Plan Planner::run() {
  if (line_.reason != QC_REASON_NONE) {
    plan_.message = line_.detail;
    return plan_;
  }
  if (rq_.text.empty()) {
    plan_.message = "The new text is empty. Removing a whole line isn't a line edit.";
    return plan_;
  }
  if (!style() || !diff()) return plan_;
  chooseStyles();
  learnSpacing();

  std::set<std::u32string> missing;
  std::string firstWhy;
  for (auto &s : plan_.slots) {
    PlanLetter l;
    if (s.kept >= 0) {
      const Item &i = line_.items[s.kept];
      l.text = i.text.empty() ? U"\uFFFD" : i.isSpace() ? U" " : i.text;
      l.font = i.isGap() ? line_.font : glyph(s.kept).font->name;
    } else if (!resolve(s.fresh, l)) {
      missing.insert(s.fresh.text);
      if (firstWhy.empty()) firstWhy = l.detail;
    }
    plan_.letters.push_back(std::move(l));
  }
  if (!missing.empty()) {
    if (std::none_of(plan_.letters.begin(), plan_.letters.end(), [](const PlanLetter &l) { return l.unsupported; }))
      rankCandidates(missing);
    plan_.message = firstWhy;
    for (auto &s : plan_.slots)
      if (s.kept < 0 && s.fresh.source == NewLetter::Gap && !s.fresh.isSpace()) s.fresh.width = usualWidth(*opOf(s.fresh.style).font);
    place();
    return plan_;
  }
  for (auto &s : plan_.slots)
    if (s.kept < 0 && (s.fresh.source == NewLetter::Alias || s.fresh.source == NewLetter::Supplied || s.fresh.sibling) &&
        opOf(s.fresh.style).fontResource.empty()) {
      plan_.message = "The font here is set in an unusual way, so it can't be switched safely.";
      return plan_;
    }
  if (plan_.slots.front().kept < 0 && plan_.slots.front().fresh.isSpace()) return plan_;
  place();
  findConsequences();
  for (auto &s : plan_.slots) {
    if (s.kept >= 0 ? line_.items[s.kept].isSpace() || (s.pos == line_.items[s.kept].pos && plan_.scale == 1) : s.fresh.isSpace()) continue;
    const Rect &clip = opOf(s.kept >= 0 ? line_.items[s.kept].glyph : s.fresh.style).clip;
    const double inset = 0.1 * (s.end - s.pos), up = 0.2 * line_.size * plan_.scale, top = 0.65 * line_.size;
    const bool tooTall = plan_.scale > 1 && clip.contains(line_.at(s.pos + inset, top)) && !clip.contains(line_.at(s.pos + inset, top * plan_.scale));
    if (!tooTall && clip.contains(line_.at(s.pos + inset, up)) && clip.contains(line_.at(s.end - inset, up))) continue;
    plan_.flags |= QC_FLAG_OFF_PAGE;
    plan_.message = "The new text would be cut off by the frame around it.";
    return plan_;
  }
  if (plan_.flags & QC_FLAG_OFF_PAGE) {
    plan_.message = "The new text would run off the page.";
    return plan_;
  }
  plan_.possible = true;
  plan_.message = plan_.changes ? "Ready." : "Nothing changed.";
  return plan_;
}

}  // namespace

Plan planEdit(const PageText &page, const EditRequest &rq, const SuppliedFonts &fonts, View &view) {
  return Planner(page, rq, fonts, view).run();
}

// A page with one letter for each font, the first of which gives new letters their style.
struct LetterFinder::Parts {
  PageText page;
  EditRequest request;
  const SuppliedFonts supplied;
  std::unique_ptr<Planner> planner;
};

LetterFinder::LetterFinder(const PdfFont &font, const std::vector<PdfFont *> &others, const SuppliedFonts &supplied, int matchFont,
                           View &view)
    : parts_(new Parts{{}, {}, supplied, nullptr}) {
  PageText &page = parts_->page;
  auto add = [&](PdfFont *f) {
    ShowOp op;
    op.font = f;
    Glyph g;
    g.op = int(page.content.ops.size());
    g.font = f;
    page.content.ops.push_back(op);
    page.content.glyphs.push_back(g);
  };
  add(const_cast<PdfFont *>(&font));
  for (auto *f : others)
    if (f != &font) add(f);
  page.lines.emplace_back();
  parts_->request.matchFont = matchFont;
  parts_->planner = std::make_unique<Planner>(page, parts_->request, parts_->supplied, view);
  // A font that isn't embedded is replaced by each viewer. All of them have the common Latin letters, used before or not.
  if (font.embedded() || font.kind != PdfFont::Simple || !font.problem.empty()) return;
  std::set<std::string> common;
  for (const char *table : {"/WinAnsiEncoding", "/StandardEncoding", "/MacRomanEncoding"})
    for (int i = 0; i < 256; i++)
      if (const char *name = latinEncoding(table)[i]) common.insert(name);
  for (uint32_t c = 0; c < 256; c++)
    if (common.count(font.info(c).name)) parts_->planner->usedOnPage_[{&font, c}] = 1;
}
LetterFinder::~LetterFinder() = default;

bool LetterFinder::find(NewLetter &letter, PlanLetter &report) {
  letter.style = letter.anchor = 0;
  return parts_->planner->resolve(letter, report);
}

std::vector<Candidate> LetterFinder::candidates(const std::set<std::u32string> &missing) {
  Plan &plan = parts_->planner->plan_;
  plan.slots.assign(1, Slot());
  plan.slots[0].fresh.text = *missing.begin();
  plan.slots[0].fresh.style = 0;
  plan.candidates.clear();
  parts_->planner->rankCandidates(missing);
  return plan.candidates;
}

uint32_t LetterFinder::flags() const { return parts_->planner->plan_.flags; }

// ---- Writing ---------------------------------------------------------------

namespace {

std::string escapeName(const std::string &n) {
  std::string o = "/";
  for (size_t i = 1; i < n.size(); i++) {
    unsigned char c = n[i];
    if (c <= 32 || c >= 127 || strchr("()<>[]{}/%#", c)) {
      char b[4];
      snprintf(b, sizeof b, "#%02X", c);
      o += b;
    } else {
      o += char(c);
    }
  }
  return o;
}

std::string hexString(const std::string &s) {
  static const char *d = "0123456789ABCDEF";
  std::string o = "<";
  for (unsigned char c : s) o += d[c >> 4], o += d[c & 15];
  return o + ">";
}

// So many digits that reading them gives the same number again.
std::string exact(double v) {
  std::string s;
  for (int digits = 0; digits <= 17; digits++)
    if (s = formatNumber(v, digits); strtod(s.c_str(), nullptr) == v) break;
  return s;
}
double rounded(double v) {
  char b[40];
  snprintf(b, sizeof b, "%.9g", v);
  return strtod(b, nullptr);
}

// The state letters are shown with.
struct Pen {
  std::string font;
  double size = 0, scale = 1, rise = 0, charSpace = 0, wordSpace = 0;
  bool painted = false;  // in the new colour
};

struct Splice {
  size_t begin, end;
  std::string text;
};

std::string splice(const std::string &data, size_t from, size_t to, std::vector<Splice> &edits) {
  std::sort(edits.begin(), edits.end(), [](const Splice &a, const Splice &b) { return a.begin < b.begin; });
  std::string out;
  size_t at = from;
  for (auto &e : edits) {
    if (e.begin < from || e.end > to) continue;
    if (e.begin < at) throw std::runtime_error("overlapping changes");
    out.append(data, at, e.begin - at);
    out += e.text;
    at = e.end;
  }
  out.append(data, at, to - at);
  return out;
}

struct ContextEdit {
  std::vector<Splice> splices;
  std::map<std::string, QPDFObjectHandle> fonts, forms;
};

std::string freeName(QPDFObjectHandle resources, const char *kind, const std::string &stem,
                     const std::map<std::string, QPDFObjectHandle> &taken) {
  auto d = resources.isDictionary() ? resources.getKey(kind) : QPDFObjectHandle::newNull();
  for (int i = 1;; i++) {
    std::string n = "/" + stem + std::to_string(i);
    if (!taken.count(n) && !(d.isDictionary() && d.hasKey(n))) return n;
  }
}

QPDFObjectHandle extendResources(QPDFObjectHandle resources, const ContextEdit &e) {
  auto r = resources.isDictionary() ? resources.shallowCopy() : QPDFObjectHandle::newDictionary();
  auto add = [&](const char *kind, const std::map<std::string, QPDFObjectHandle> &m) {
    if (m.empty()) return;
    auto d = r.getKey(kind).isDictionary() ? r.getKey(kind).shallowCopy() : QPDFObjectHandle::newDictionary();
    for (auto &x : m) d.replaceKey(x.first, x.second);
    r.replaceKey(kind, d);
  };
  add("/Font", e.fonts);
  add("/XObject", e.forms);
  return r;
}

}  // namespace

namespace {

// Rewrites replacement text that covers changed letters.
void updateAltText(const PageText &page, const Line &line, const Plan &plan, std::vector<ContextEdit> &edits) {
  const PageContent &pc = page.content;
  auto altOf = [&](const Slot &s) {
    if (s.kept < 0) return pc.ops[pc.glyphs[s.fresh.style].op].alt;
    const Item &i = line.items[s.kept];
    return i.isGap() ? -1 : pc.ops[pc.glyphs[i.glyph].op].alt;
  };
  std::set<int> changed;
  for (size_t i = 0; i < line.items.size(); i++)
    if (plan.deleted[i] && !line.items[i].isGap()) changed.insert(pc.ops[pc.glyphs[line.items[i].glyph].op].alt);
  for (auto &s : plan.slots)
    if (s.kept < 0) changed.insert(altOf(s));
  changed.erase(-1);
  for (int a : changed) {
    if (a < 0 || !pc.alts[a].fixable) throw std::runtime_error("hidden text can't follow the edit");
    const AltText &alt = pc.alts[a];
    std::u32string old, text;
    fromUtf8(alt.text, old);
    size_t lead = 0, trail = old.size();
    while (lead < old.size() && isSpace(old[lead])) lead++;
    while (trail > lead && isSpace(old[trail - 1])) trail--;
    for (auto &s : plan.slots)
      if (altOf(s) == a) text += s.kept >= 0 ? line.items[s.kept].text : s.fresh.text;
    if (lead < old.size()) text = old.substr(0, lead) + text + old.substr(trail);
    auto value = QPDFObjectHandle::newUnicodeString(toUtf8(text));
    if (alt.element.isDictionary()) {
      auto element = alt.element;
      element.replaceKey("/ActualText", value);
    } else {
      edits[alt.context].splices.push_back({alt.begin, alt.end, hexString(value.getStringValue())});
    }
  }
}

}  // namespace

std::string fillOperators(uint32_t rgb) {
  std::string s;
  for (int shift : {24, 16, 8}) s += formatNumber(std::ceil((rgb >> shift & 255) * 1e5 / 255) / 1e5, 5) + " ";
  return s + "rg";
}

void applyPlan(QPDF &pdf, const PageText &page, const EditRequest &rq, const Plan &plan, bool omitNew) {
  const PageContent &pc = page.content;
  const Line &line = page.lines[rq.line];

  // Fonts first: one new dictionary per source.
  struct Bundle {
    std::vector<NewGlyph> glyphs;
    std::map<std::u32string, size_t> index;
    NewFont font;
  };
  std::map<const PdfFont *, Bundle> aliases;
  std::map<const PdfFont *, Bundle> existing;  // siblings used as they are
  std::map<const Face *, Bundle> supplied;
  auto bundleOf = [&](const NewLetter &n) -> Bundle & {
    if (n.source == NewLetter::Supplied) return supplied[n.face];
    const PdfFont *f = n.sibling ? n.sibling : pc.ops[pc.glyphs[n.style].op].font;
    return n.source == NewLetter::Encoded ? existing[f] : aliases[f];
  };
  if (!omitNew) {
    for (auto &s : plan.slots) {
      if (s.kept >= 0 || s.fresh.source == NewLetter::Gap || (s.fresh.source == NewLetter::Encoded && !s.fresh.sibling)) continue;
      Bundle &b = bundleOf(s.fresh);
      if (s.fresh.source == NewLetter::Encoded) {
        b.font.dict = s.fresh.sibling->dict;
        if (!b.font.dict.isIndirect()) throw std::runtime_error("the other part of this font can't be shared");
        if (b.index.emplace(s.fresh.text, b.font.codes.size()).second)
          b.font.codes.push_back(s.fresh.sibling->encode(s.fresh.code));
        continue;
      }
      if (b.index.emplace(s.fresh.text, b.glyphs.size()).second)
        b.glyphs.push_back({s.fresh.gid, s.fresh.text, s.fresh.width});
    }
    for (auto &a : aliases) a.second.font = aliasFont(pdf, *a.first, a.second.glyphs);
    for (auto &a : supplied) a.second.font = embedFont(pdf, *a.first, a.second.glyphs);
  }

  // What happens to each letter already on the page.
  std::map<int, double> shift;
  std::set<int> removed;
  std::map<int, std::vector<const Slot *>> before, after;
  std::set<int> touched;
  for (size_t i = 0; i < line.items.size(); i++)
    if (plan.deleted[i] && !line.items[i].isGap()) {
      removed.insert(line.items[i].glyph);
      touched.insert(pc.glyphs[line.items[i].glyph].op);
    }
  for (auto &s : plan.slots) {
    if (s.kept >= 0) {
      const Item &i = line.items[s.kept];
      double d = s.pos - i.pos;
      if (i.isGap() || d == 0) continue;
      shift[i.glyph] = d;
      touched.insert(pc.glyphs[i.glyph].op);
    } else if (s.fresh.source != NewLetter::Gap) {
      (s.fresh.before ? before : after)[s.fresh.anchor].push_back(&s);
      touched.insert(pc.glyphs[s.fresh.anchor].op);
    }
  }

  std::set<int> restyled;
  if (plan.restyled())
    for (auto &i : line.items)
      if (!i.isGap()) restyled.insert(i.glyph), touched.insert(pc.glyphs[i.glyph].op);

  if (const double d = plan.tailShift(line); d != 0)
    for (int g : line.tail) {
      shift[g] = d;
      touched.insert(pc.glyphs[g].op);
    }

  std::vector<ContextEdit> edits(pc.contexts.size());
  for (int oi : touched) {
    const ShowOp &op = pc.ops[oi];
    ContextEdit &ce = edits[op.context];
    const double quantum = op.size * op.scale / 1000;
    const double unit = std::hypot(op.base.a, op.base.b) * (quantum < 0 ? -1 : 1);
    if (unit == 0 || quantum == 0) throw std::runtime_error("text without size");
    const Glyph *ref = nullptr;
    double total = 0;
    for (auto &e : op.elements) {
      if (e.glyph >= 0) {
        if (!ref) ref = &pc.glyphs[e.glyph];
        total += pc.glyphs[e.glyph].advance;
      } else {
        total -= e.adjust * quantum;
      }
    }
    const double start = line.along(ref->origin) - ref->x * unit;  // operator start along the line

    std::string out, array, bytes;
    if (op.name == "'") out = "T* ";
    if (op.name == "\"") out = exact(op.setWordSpace) + " Tw " + exact(op.setCharSpace) + " Tc T* ";
    const Pen own{escapeName(op.fontResource), op.size, op.scale, op.rise, op.charSpace, op.wordSpace};
    Pen now = own;
    double x = 0;
    auto flushBytes = [&] {
      if (!bytes.empty()) array += hexString(bytes);
      bytes.clear();
    };
    auto flushArray = [&] {
      flushBytes();
      if (!array.empty()) out += "[" + array + "]TJ ";
      array.clear();
    };
    auto use = [&](const Pen &p) {
      const bool font = p.font != now.font || p.size != now.size;
      if (!font && p.scale == now.scale && p.rise == now.rise && p.charSpace == now.charSpace && p.wordSpace == now.wordSpace && p.painted == now.painted)
        return;
      flushArray();
      if (font) out += p.font + " " + exact(p.size) + " Tf ";
      if (p.scale != now.scale) out += exact(rounded(p.scale * 100)) + " Tz ";
      if (p.rise != now.rise) out += exact(p.rise) + " Ts ";
      if (p.charSpace != now.charSpace) out += exact(p.charSpace) + " Tc ";
      if (p.wordSpace != now.wordSpace) out += exact(p.wordSpace) + " Tw ";
      if (p.painted && !now.painted)
        out += fillOperators(rq.color) + " ";
      if (!p.painted && now.painted) out += op.fill + "\n";
      now = p;
    };
    auto moveTo = [&](double to) {
      const double step = now.size * now.scale / 1000, n = -(to - x) / step;
      if (std::fabs(n) < 0.00005) return;
      std::string t = formatNumber(n, 4);
      if (t == "0") return;
      flushBytes();
      if (!array.empty() && array.back() != '>') array += ' ';
      array += t;
      x -= strtod(t.c_str(), nullptr) * step;
    };
    auto write = [&](const std::string &code, double width, bool space) {
      bytes += code;
      x += (width / 1000 * now.size + now.charSpace + (space ? now.wordSpace : 0)) * now.scale;
    };
    // Changes a pen for a letter of a line with a new size or colour, and returns where it goes in text space.
    const double det = op.base.det();
    auto restyle = [&](Pen &p, double pos, int model) {
      Point to = line.at(pos, line.above(pc.glyphs[model].origin) * plan.scale);
      to = {to.x - op.base.e, to.y - op.base.f};
      if (plan.scale != 1) {
        p.size = rounded(p.size * plan.scale);
        p.charSpace = rounded(p.charSpace * plan.scale);
        p.wordSpace = rounded(p.wordSpace * plan.scale);
        p.rise = (to.y * op.base.a - to.x * op.base.b) / det;
        p.rise = std::fabs(p.rise) < 1e-6 * std::fabs(p.size) ? 0 : rounded(p.rise);
      }
      p.painted = plan.recolor;
      return (to.x * op.base.d - to.y * op.base.c) / det;
    };
    auto fontName = [&](const NewLetter &n) {
      const Bundle &b = bundleOf(n);
      for (auto &f : ce.fonts)
        if (f.second.getObjGen() == b.font.dict.getObjGen()) return f.first;
      const std::string name = freeName(pc.contexts[op.context].resources, "/Font", "QF", ce.fonts);
      ce.fonts[name] = b.font.dict;
      return name;
    };
    auto insert = [&](const Slot &s) {
      const NewLetter &n = s.fresh;
      if (omitNew) return;
      Pen p = own;
      const PdfFont *font = op.font;
      if (n.restyle) {
        Restyle r;
        if (!qc::restyle(pc, line, n.anchor, n.style, r)) throw std::runtime_error("the style can't be switched here");
        const ShowOp &from = pc.ops[pc.glyphs[n.style].op];
        p = {escapeName(from.fontResource), rounded(r.size), rounded(r.scale), rounded(r.rise), rounded(r.charSpace), 0};
        font = from.font;
      }
      const double to = plan.restyled() ? restyle(p, s.pos, n.style) : (s.pos - start) / unit;
      const bool known = n.source == NewLetter::Encoded && !n.sibling;
      if (!known) p.font = fontName(n);
      use(p);
      moveTo(to);
      if (known) {
        write(font->encode(n.code), n.width, n.code.bytes == 1 && n.code.value == 32);
      } else {
        const Bundle &b = bundleOf(n);
        write(b.font.codes[b.index.at(n.text)], n.width, false);
      }
    };
    std::map<int, double> places;
    for (auto &s : plan.slots)
      if (s.kept >= 0 && restyled.count(line.items[s.kept].glyph)) places[line.items[s.kept].glyph] = s.pos;
    for (auto &e : op.elements) {
      if (e.glyph < 0) continue;  // adjustments follow from the positions below
      const Glyph &g = pc.glyphs[e.glyph];
      if (auto it = before.find(e.glyph); it != before.end())
        for (auto *s : it->second) insert(*s);
      if (!removed.count(e.glyph)) {
        const auto moved = shift.find(e.glyph), placed = places.find(e.glyph);
        if (omitNew && (moved != shift.end() || placed != places.end())) continue;
        Pen p = own;
        double to = g.x + (moved == shift.end() ? 0 : moved->second / unit);
        if (placed != places.end()) to = restyle(p, placed->second, e.glyph);
        use(p);
        moveTo(to);
        write(g.font->encode(g.code), g.font->info(g.code.value).width, g.code.bytes == 1 && g.code.value == 32);
      }
      if (auto it = after.find(e.glyph); it != after.end())
        for (auto *s : it->second) insert(*s);
    }
    use(own);
    moveTo(total);  // whatever follows starts exactly where it did
    flushArray();
    ce.splices.push_back({op.begin, op.end, " " + out});
  }

  if (!plan.slots.empty()) updateAltText(page, line, plan, edits);

  for (size_t c = pc.contexts.size(); c-- > 1;) {
    ContextEdit &e = edits[c];
    if (e.splices.empty()) continue;
    const Context &ctx = pc.contexts[c];
    auto form = newStream(pdf, splice(ctx.data, 0, ctx.data.size(), e.splices));
    auto from = ctx.form.getDict(), to = form.getDict();
    for (auto &k : from.getKeys())
      if (k != "/Length" && k != "/Filter" && k != "/DecodeParms" && k != "/F" && k != "/FFilter" && k != "/FDecodeParms")
        to.replaceKey(k, from.getKey(k));
    if (!e.fonts.empty() || !e.forms.empty() || !from.getKey("/Resources").isDictionary())
      to.replaceKey("/Resources", extendResources(ctx.resources, e));
    ContextEdit &p = edits[ctx.parent];
    std::string name = freeName(pc.contexts[ctx.parent].resources, "/XObject", "QX", p.forms);
    p.forms[name] = form;
    p.splices.push_back({ctx.doBegin, ctx.doEnd, name + " Do"});
  }

  ContextEdit &e = edits[0];
  if (e.splices.empty()) return;
  const Context &top = pc.contexts[0];
  auto obj = QPDFPageDocumentHelper(pdf).getAllPages().at(rq.page).getObjectHandle();
  auto old = obj.getKey("/Contents");
  std::vector<QPDFObjectHandle> parts;
  if (old.isStream()) parts.push_back(old);
  if (old.isArray()) parts = old.getArrayAsVector();
  bool crosses = false;
  std::set<size_t> changed;
  for (auto &s : e.splices) {
    bool inside = false;
    for (size_t k = 0; k < top.segments.size(); k++)
      if (s.begin >= top.segments[k].begin && s.end <= top.segments[k].end) inside = true, changed.insert(k);
    crosses |= !inside;
  }
  if (crosses) {
    obj.replaceKey("/Contents", newStream(pdf, splice(top.data, 0, top.data.size(), e.splices)));
  } else {
    for (size_t k : changed)
      parts[k] = newStream(pdf, splice(top.data, top.segments[k].begin, top.segments[k].end, e.splices));
    obj.replaceKey("/Contents", parts.size() == 1 ? parts[0] : QPDFObjectHandle::newArray(parts));
  }
  if (!e.fonts.empty() || !e.forms.empty()) obj.replaceKey("/Resources", extendResources(top.resources, e));
}

void eraseLine(QPDF &pdf, const PageText &page, int pageIndex, int line) {
  EditRequest rq;
  rq.page = pageIndex;
  rq.line = line;
  Plan plan;
  plan.deleted.assign(page.lines[line].items.size(), true);
  applyPlan(pdf, page, rq, plan, true);
}

void openPdf(QPDF &pdf, const std::string &bytes, const std::string &password) {
  pdf.setSuppressWarnings(true);
  try {
    pdf.processMemoryFile("document", bytes.data(), bytes.size(), password.empty() ? nullptr : password.c_str());
  } catch (QPDFExc &e) {
    if (e.getErrorCode() == qpdf_e_password) throw WrongPassword();
    throw;
  }
  // After repairing a damaged file qpdf carries on with a password that failed.
  if (pdf.isEncrypted() && !pdf.userPasswordMatched() && !pdf.ownerPasswordMatched()) throw WrongPassword();
}

namespace {

std::string writeWith(QPDF &pdf, const std::function<void(QPDFWriter &)> &setUp) {
  // qpdf unpacks the catalogue's metadata unless told not to.
  if (auto m = pdf.getRoot().getKey("/Metadata"); m.isStream()) m.setFilterOnWrite(false);
  QPDFWriter w(pdf);
  w.setOutputMemory();
  w.setDecodeLevel(qpdf_dl_none);
  w.setCompressStreams(false);
  w.setObjectStreamMode(qpdf_o_preserve);
  setUp(w);
  w.write();
  auto b = w.getBufferSharedPointer();
  return std::string(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
}

thread_local uint64_t gSeed = 0;  // not 0 while this thread writes repeatably

// What encryption needs as chance: different for every string and stream, but the same when the same is written again.
class Chance : public RandomDataProvider {
 public:
  explicit Chance(RandomDataProvider *real) : real_(real) {}
  void provideRandomData(unsigned char *data, size_t size) override {
    if (!gSeed) return real_->provideRandomData(data, size);
    for (size_t i = 0; i < size; i++) {
      if (i % 8 == 0) gSeed += 0x9E3779B97F4A7C15ull;
      uint64_t z = gSeed;
      z = (z ^ z >> 30) * 0xBF58476D1CE4E5B9ull;
      z = (z ^ z >> 27) * 0x94D049BB133111EBull;
      data[i] = (unsigned char)((z ^ z >> 31) >> (i % 8 * 8));
    }
  }

 private:
  RandomDataProvider *real_;
};

}  // namespace

std::string writePdf(QPDF &pdf) {
  return writeWith(pdf, [](QPDFWriter &) {});
}

std::string writeRepeatably(QPDF &pdf, uint64_t seed) {
  if (!pdf.isEncrypted()) return writeWith(pdf, [](QPDFWriter &w) { w.setDeterministicID(true); });
  static const bool once = [] {
    static Chance chance(QUtil::getRandomDataProvider());
    QUtil::setRandomDataProvider(&chance);
    return true;
  }();
  (void)once;
  struct Seeded {
    explicit Seeded(uint64_t s) { gSeed = s | 1; }
    ~Seeded() { gSeed = 0; }
  } seeded(seed);
  std::string out = writeWith(pdf, [](QPDFWriter &w) { w.setStaticID(true); });
  // qpdf can't make a second half of the ID from the contents of an encrypted file, so this replaces its constant.
  const std::string fixed = "<31415926535897932384626433832795>";
  if (const size_t at = out.rfind(fixed); at != std::string::npos) {
    std::string fresh = "<";
    for (uint64_t k : {seed, uint64_t(seed * 0x9E3779B97F4A7C15ull ^ out.size())}) {
      char hex[17];
      snprintf(hex, sizeof hex, "%016llx", (unsigned long long)(k));
      fresh += hex;
    }
    out.replace(at, fixed.size(), fresh + ">");
  }
  return out;
}

}  // namespace qc
