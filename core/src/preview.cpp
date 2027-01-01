#include <cmath>

#include "edit.h"

namespace qc {

namespace {

// The letter whose size, height above the baseline and colour a slot has; -1 for a word gap of the old line.
int modelOf(const Line &line, const Slot &s) { return s.kept >= 0 ? line.items[s.kept].glyph : s.fresh.style; }

double baselineOf(const PageText &page, const Line &line, int model) {
  return model < 0 ? 0 : line.above(page.content.glyphs[model].origin);
}

void blend(const Gray &ink, uint32_t rgba, int left, int top, const Canvas &c) {
  const int color[3] = {int(rgba >> 8 & 255), int(rgba >> 16 & 255), int(rgba >> 24)}, opacity = int(rgba & 255);
  for (int y = 0; y < ink.h; y++) {
    uint8_t *p = c.px + size_t(top + y) * c.stride + size_t(left) * 4;
    for (int x = 0; x < ink.w; x++, p += 4) {
      const int a = ink.px[size_t(y) * ink.w + x] * opacity;
      if (!a) continue;
      for (int k = 0; k < 3; k++) p[k] = uint8_t((p[k] * (65025 - a) + color[k] * a + 32512) / 65025);
      p[3] = 255;
    }
  }
}

}  // namespace

Place placeOf(const PageText &page, const EditRequest &rq, const Plan &plan, const Slot &s) {
  const Line &line = page.lines[rq.line];
  const int model = modelOf(line, s);
  const double base = baselineOf(page, line, model) * plan.scale;
  double size = line.size;
  if (model >= 0) size = std::hypot(page.content.glyphs[model].trm.c, page.content.glyphs[model].trm.d);
  size *= plan.scale;
  const Matrix m = viewMatrix(page.content.crop, page.content.rotate);
  auto shown = [&](double along, double up) {
    const Point p = line.at(along, up);
    return m.apply(p.x, p.y);
  };
  Place out{shown(s.pos, base), shown(s.end, base), shown(s.pos, base + size)};
  out.up = {out.up.x - out.from.x, out.up.y - out.from.y};
  return out;
}

void drawLetters(View &view, const PageText &page, const EditRequest &rq, const Plan &plan, const Canvas &c) {
  const PageContent &pc = page.content;
  const Line &line = page.lines[rq.line];
  const double across = pc.crop.x1 - pc.crop.x0, down = pc.crop.y1 - pc.crop.y0;
  const bool sideways = pc.rotate % 180 != 0;
  const Matrix pixels = viewMatrix(pc.crop, pc.rotate) *
                        Matrix{c.pageW / (sideways ? down : across), 0, 0, c.pageH / (sideways ? across : down), double(-c.left), double(-c.top)};
  const double zoom = std::sqrt(std::fabs(pixels.det()));
  std::map<int, const ViewChar *> seen;
  for (auto &i : line.items)
    if (i.seenIndex >= 0) seen[i.glyph] = &page.chars[i.seenIndex];

  for (auto &s : plan.slots) {
    if (s.kept >= 0 ? line.items[s.kept].isSpace() : s.fresh.isSpace() || s.fresh.source == NewLetter::Gap) continue;
    const int model = modelOf(line, s);
    const Glyph &g = pc.glyphs[model];
    const ShowOp &op = pc.ops[g.op];
    const ViewChar *look = seen.count(model) ? seen[model] : nullptr;
    const std::u32string &text = s.kept >= 0 ? line.items[s.kept].text : s.fresh.text;
    const Face *face = s.kept >= 0 ? g.font->face.get() : s.fresh.face;
    const int gid = s.kept >= 0 ? g.font->info(g.code.value).gid : s.fresh.gid;
    Outline outline;
    if (!face && look && text.size() == 1) outline = view.outline(rq.page, look->index, text[0]);
    const Rect em = face ? glyphBox(*face, gid) : outline.box();
    if (em.empty() || op.clip.empty()) continue;

    Matrix shape = Matrix{plan.scale, 0, 0, plan.scale, 0, 0} * g.trm;
    Point at = line.at(s.pos, baselineOf(page, line, model) * plan.scale);
    // PDFium's letters drift away from where the file puts them, see Builder::crossCheck.
    if (look) at = {at.x + (look->origin.x - g.origin.x) * plan.scale, at.y + (look->origin.y - g.origin.y) * plan.scale};
    shape.e = at.x;
    shape.f = at.y;
    Matrix m = shape * pixels;
    const bool fills = op.renderMode != 1, strokes = op.renderMode == 1 || op.renderMode == 2;
    const double pen = strokes ? std::max(1.0, op.lineWidth * zoom) : 0;
    // As PDFium places small letters, so that nothing twitches when the exact picture replaces this one.
    const bool small = !strokes && std::fabs(m.a) + std::fabs(m.b) <= 50;
    if (small) m.e = std::floor(m.e * 3) / 3, m.f = std::round(m.f);
    Rect box, clip;
    for (double x : {em.x0, em.x1})
      for (double y : {em.y0, em.y1}) box.add(m.apply(x, y));
    for (double x : {op.clip.x0, op.clip.x1})
      for (double y : {op.clip.y0, op.clip.y1}) clip.add(pixels.apply(x, y));
    box = box.grown(1 + 5 * pen).cut(clip).cut({0, 0, double(c.w), double(c.h)});
    if (!(box.x1 > box.x0 && box.y1 > box.y0)) continue;
    const int left = int(box.x0), top = int(box.y0), w = int(std::ceil(box.x1)) - left, h = int(std::ceil(box.y1)) - top;
    const Matrix local = m * Matrix{1, 0, 0, 1, double(-left), double(-top)};
    auto draw = [&](double width, uint32_t color) {
      Gray ink = !face ? drawOutline(outline, local, w, h, width) : small ? drawSmallGlyph(*face, gid, local, w, h) : drawGlyph(*face, gid, local, w, h, width);
      if (!face && small) darken(ink);
      blend(ink, color, left, top, c);
    };
    uint32_t color = look ? look->color : line.color;
    if (plan.recolor) color = (rq.color & ~255u) | (color & 255);
    if (fills) draw(0, color);
    if (strokes) draw(pen, look ? view.strokeColor(rq.page, look->index) : line.color);
  }
}

}  // namespace qc
