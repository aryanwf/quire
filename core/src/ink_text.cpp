// Typed signatures: the outlines of a shaped line of text.
#include <harfbuzz/hb-ot.h>
#include <harfbuzz/hb.h>

#include <cstring>
#include <memory>
#include <mutex>

#include "ink.h"
#include "lock.h"
#include "pdffont.h"

#include FT_OUTLINE_H

namespace qc {

namespace {

constexpr size_t kLongest = 2000;  // bytes of text

struct Contour {
  std::vector<qc_ink_step> steps;
  std::vector<Point> flat;  // points along it, to measure with
  double area() const {
    double a = 0;
    for (size_t i = 0; i < flat.size(); i++) a += cross(flat[i], flat[(i + 1) % flat.size()]);
    return a / 2;
  }
  Rect box() const {
    Rect r;
    for (auto &p : flat) r.add(p);
    return r;
  }
  void reverse() {
    std::vector<Point> ends;
    for (auto &s : steps) ends.push_back(s.verb == QC_INK_CURVE ? Point{s.x[2], s.y[2]} : Point{s.x[0], s.y[0]});
    InkShape r;
    r.move(ends.back());
    for (size_t i = steps.size(); i-- > 1;) {
      const auto &s = steps[i];
      if (s.verb == QC_INK_CURVE) r.curve({s.x[1], s.y[1]}, {s.x[0], s.y[0]}, ends[i - 1]);
      else r.line(ends[i - 1]);
    }
    steps = std::move(r.steps);
    std::reverse(flat.begin(), flat.end());
  }
};

// The glyph as it is in the font, in font units, moved by `to` and with y pointing down.
bool outlineOf(FT_Face f, int gid, Point to, std::vector<Contour> &out) {
  if (FT_Load_Glyph(f, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING) || f->glyph->format != FT_GLYPH_FORMAT_OUTLINE) return false;
  struct Reader {
    std::vector<Contour> &out;
    Point to, at;
    Point place(const FT_Vector *v) const { return {to.x + double(v->x), to.y - double(v->y)}; }
    void put(Point a, Point b, Point end, bool curved) {
      Contour &c = out.back();
      InkShape s;
      if (curved) s.curve(a, b, end);
      else s.line(end);
      c.steps.push_back(s.steps[0]);
      for (int i = 1; curved && i < 8; i++) {
        const double u = i / 8.0, v = 1 - u;
        c.flat.push_back(at * (v * v * v) + a * (3 * v * v * u) + b * (3 * v * u * u) + end * (u * u * u));
      }
      c.flat.push_back(end);
      at = end;
    }
  } reader{out, to, {}};
  FT_Outline_Funcs funcs{};
  funcs.move_to = [](const FT_Vector *p, void *r) {
    auto &x = *static_cast<Reader *>(r);
    x.at = x.place(p);
    x.out.push_back({{{QC_INK_MOVE, {x.at.x, 0, 0}, {x.at.y, 0, 0}}}, {x.at}});
    return 0;
  };
  funcs.line_to = [](const FT_Vector *p, void *r) {
    auto &x = *static_cast<Reader *>(r);
    return x.put({}, {}, x.place(p), false), 0;
  };
  funcs.conic_to = [](const FT_Vector *c, const FT_Vector *p, void *r) {
    auto &x = *static_cast<Reader *>(r);
    const Point end = x.place(p), q = x.place(c) * (2.0 / 3);
    return x.put(x.at * (1.0 / 3) + q, end * (1.0 / 3) + q, end, true), 0;
  };
  funcs.cubic_to = [](const FT_Vector *a, const FT_Vector *b, const FT_Vector *p, void *r) {
    auto &x = *static_cast<Reader *>(r);
    return x.put(x.place(a), x.place(b), x.place(p), true), 0;
  };
  return FT_Outline_Decompose(&f->glyph->outline, &funcs, &reader) == 0;
}

// Joiners, direction marks and variation selectors.
bool isSilent(char32_t c) {
  return (c >= 0xFE00 && c <= 0xFE0F) ||
         hb_unicode_general_category(hb_unicode_funcs_get_default(), c) == HB_UNICODE_GENERAL_CATEGORY_FORMAT;
}

// Letters overlap in script fonts. Ink adds up only if the outer edges of all letters run the same way round, and some
// fonts have accents that don't. Turning a part of a letter as a whole never changes how it looks by itself.
void alignEdges(std::vector<Contour> &glyph) {
  std::vector<size_t> part(glyph.size());
  std::vector<Rect> box;
  for (size_t i = 0; i < glyph.size(); i++) {
    part[i] = i;
    box.push_back(glyph[i].box());
    for (size_t k = 0; k < i; k++)
      if (box[i].intersects(box[k]) && part[k] != part[i])
        for (size_t j = 0, from = part[k]; j <= i; j++)
          if (part[j] == from) part[j] = part[i];
  }
  std::vector<double> area(glyph.size());
  for (size_t i = 0; i < glyph.size(); i++) area[part[i]] += glyph[i].area();
  for (size_t i = 0; i < glyph.size(); i++)
    if (area[part[i]] < 0) glyph[i].reverse();
}

}  // namespace

qc_ink_status inkFromText(const uint8_t *font, size_t size, int index, const char *text, InkShape &out, char *missing) {
  if (!font || !size || size > 200u << 20 || !text || index < 0) return QC_INK_ARGUMENT;
  const size_t bytes = strnlen(text, kLongest + 1);
  std::u32string letters;
  if (bytes > kLongest || !fromUtf8({text, bytes}, letters)) return QC_INK_ARGUMENT;
  bool any = false;
  for (auto &c : letters) {
    if (c < 32 || c == 127) c = ' ';
    any |= !isSpace(c);
  }
  if (!any) return QC_INK_NOTHING;

  const std::lock_guard<std::recursive_mutex> guard(engineLock());  // FreeType isn't thread-safe either
  const auto face = Face::open(std::string(reinterpret_cast<const char *>(font), size), index);
  if (!face || !FT_IS_SFNT(face->ft())) return QC_INK_ARGUMENT;
  std::unique_ptr<hb_blob_t, void (*)(hb_blob_t *)> blob(
      hb_blob_create(face->bytes().data(), unsigned(size), HB_MEMORY_MODE_READONLY, nullptr, nullptr), hb_blob_destroy);
  std::unique_ptr<hb_face_t, void (*)(hb_face_t *)> hf(hb_face_create(blob.get(), unsigned(index)), hb_face_destroy);
  std::unique_ptr<hb_font_t, void (*)(hb_font_t *)> shaper(hb_font_create(hf.get()), hb_font_destroy);
  std::unique_ptr<hb_buffer_t, void (*)(hb_buffer_t *)> line(hb_buffer_create(), hb_buffer_destroy);
  const int upem = face->ft()->units_per_EM;
  hb_font_set_scale(shaper.get(), upem, upem);  // as FreeType gives the outlines
  hb_buffer_add_utf32(line.get(), reinterpret_cast<const uint32_t *>(letters.data()), int(letters.size()), 0, int(letters.size()));
  hb_buffer_guess_segment_properties(line.get());
  hb_shape(shaper.get(), line.get(), nullptr, 0);
  if (!hb_buffer_allocation_successful(line.get())) return QC_INK_INTERNAL;

  unsigned count = 0;
  const hb_glyph_info_t *info = hb_buffer_get_glyph_infos(line.get(), &count);
  const hb_glyph_position_t *place = hb_buffer_get_glyph_positions(line.get(), &count);
  // A cluster is as good as its glyphs: a letter without any shape is missing, a blank joiner next to a shape isn't.
  std::vector<char> drawn(letters.size(), 0), lacking(letters.size(), 0);
  std::vector<std::vector<Contour>> glyphs;
  double x = 0, y = 0;
  for (unsigned i = 0; i < count; i++) {
    const int gid = int(info[i].codepoint);
    const size_t c = std::min<size_t>(info[i].cluster, letters.size() - 1);
    if (gid == 0) lacking[c] = 1;
    std::vector<Contour> glyph;
    if (gid && outlineOf(face->ft(), gid, {x + place[i].x_offset, y - place[i].y_offset}, glyph) && !glyph.empty()) drawn[c] = 1;
    glyphs.push_back(std::move(glyph));
    x += place[i].x_advance, y -= place[i].y_advance;
  }
  std::vector<char> starts(letters.size(), 0);
  for (unsigned i = 0; i < count; i++) starts[std::min<size_t>(info[i].cluster, letters.size() - 1)] = 1;
  for (size_t i = 0; i < letters.size();) {
    size_t end = i + 1;
    while (end < letters.size() && !starts[end]) end++;
    bool visible = false;
    for (size_t k = i; k < end; k++)
      visible |= !isSpace(letters[k]) && !isSilent(letters[k]);
    if (visible && (lacking[i] || !drawn[i])) {
      size_t k = i;
      while (k < end && face->gidForUnicode(letters[k]) > 0) k++;
      const std::string name = toUtf8(letters[k < end ? k : i]);
      if (missing) memcpy(missing, name.c_str(), name.size() + 1);
      return QC_INK_MISSING_LETTER;
    }
    i = end;
  }
  for (auto &glyph : glyphs) {
    alignEdges(glyph);
    for (auto &c : glyph) {
      out.steps.insert(out.steps.end(), c.steps.begin(), c.steps.end());
      out.close();
    }
  }
  return QC_INK_OK;
}

}  // namespace qc
