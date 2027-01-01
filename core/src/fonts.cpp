#include "fonts.h"

#include <harfbuzz/hb-ot.h>
#include <harfbuzz/hb-subset.h>
#include <harfbuzz/hb.h>
#include <zlib.h>

#include <cmath>
#include <cstring>
#include <map>
#include <set>
#include <stdexcept>

#include FT_OUTLINE_H
#include FT_STROKER_H
#include FT_CID_H
#include FT_TRUETYPE_TABLES_H

namespace qc {

// ---- Shapes ----------------------------------------------------------------

Rect glyphBox(const Face &face, int gid) {
  Rect r;
  FT_Face f = face.ft();
  if (gid < 0 || FT_Load_Glyph(f, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING) ||
      f->glyph->format != FT_GLYPH_FORMAT_OUTLINE || f->glyph->outline.n_points == 0)
    return r;
  FT_BBox b;
  FT_Outline_Get_CBox(&f->glyph->outline, &b);
  double k = 1.0 / f->units_per_EM;
  return {b.xMin * k, b.yMin * k, b.xMax * k, b.yMax * k};
}

namespace {

// FreeType draws at most 2^18 pixels to either side.
FT_Vector toPixels(const Matrix &m, double x, double y, int h) {
  const Point p = m.apply(x, y);
  return {FT_Pos(std::lround(std::clamp(p.x, -2e5, 2e5) * 64)), FT_Pos(std::lround((h - std::clamp(p.y, -2e5, 2e5)) * 64))};
}

Gray rasterize(FT_Outline &o, int w, int h, double pen) {
  Gray g;
  g.w = w;
  g.h = h;
  g.px.assign(size_t(w) * h, 0);
  FT_Bitmap bmp{};
  bmp.rows = h;
  bmp.width = w;
  bmp.pitch = w;
  bmp.buffer = g.px.data();
  bmp.num_grays = 256;
  bmp.pixel_mode = FT_PIXEL_MODE_GRAY;
  if (pen <= 0) {
    FT_Outline_Get_Bitmap(freetype(), &o, &bmp);
    return g;
  }
  FT_Stroker stroker = nullptr;
  if (FT_Stroker_New(freetype(), &stroker)) return g;
  FT_Stroker_Set(stroker, FT_Fixed(std::lround(std::min(pen, 1e5) * 32)), FT_STROKER_LINECAP_BUTT, FT_STROKER_LINEJOIN_MITER_VARIABLE, 10 << 16);
  FT_UInt points = 0, contours = 0;
  FT_Outline traced{};
  if (!FT_Stroker_ParseOutline(stroker, &o, 0) && !FT_Stroker_GetCounts(stroker, &points, &contours) && points < 30000 &&
      !FT_Outline_New(freetype(), points, FT_Int(contours), &traced)) {
    traced.n_points = 0;
    traced.n_contours = 0;
    FT_Stroker_Export(stroker, &traced);
    FT_Outline_Get_Bitmap(freetype(), &traced, &bmp);
    FT_Outline_Done(freetype(), &traced);
  }
  FT_Stroker_Done(stroker);
  return g;
}

}  // namespace

Gray drawGlyph(const Face &face, int gid, const Matrix &m, int w, int h, double pen) {
  FT_Face f = face.ft();
  FT_Outline none{};
  if (gid < 0 || FT_Load_Glyph(f, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING) || f->glyph->format != FT_GLYPH_FORMAT_OUTLINE)
    return rasterize(none, w, h, 0);
  FT_Outline &o = f->glyph->outline;
  const double k = 1.0 / f->units_per_EM;
  for (int i = 0; i < o.n_points; i++) o.points[i] = toPixels(m, o.points[i].x * k, o.points[i].y * k, h);
  return rasterize(o, w, h, pen);
}

void darken(Gray &ink) {
  static const std::vector<uint8_t> curve = [] {
    std::vector<uint8_t> c(256);
    for (int i = 0; i < 256; i++) c[i] = uint8_t(std::lround(255 * std::pow(i / 255.0, 0.89)));
    return c;
  }();
  for (auto &p : ink.px) p = curve[p];
}

Gray drawSmallGlyph(const Face &face, int gid, const Matrix &m, int w, int h) {
  FT_Face f = face.ft();
  Gray g;
  if (gid >= 0 && FT_IS_SFNT(f) && !FT_Set_Pixel_Sizes(f, 0, 64) && !FT_Load_Glyph(f, gid, FT_LOAD_NO_BITMAP) &&
      f->glyph->format == FT_GLYPH_FORMAT_OUTLINE) {
    FT_Outline &o = f->glyph->outline;
    for (int i = 0; i < o.n_points; i++) o.points[i] = toPixels(m, o.points[i].x / 4096.0, o.points[i].y / 4096.0, h);
    g = rasterize(o, w, h, 0);
  } else {
    g = drawGlyph(face, gid, m, w, h);
  }
  darken(g);
  return g;
}

Gray drawOutline(const Outline &outline, const Matrix &m, int w, int h, double pen) {
  std::vector<FT_Vector> points;
  std::vector<unsigned char> tags;
  std::vector<unsigned short> ends;
  for (auto &c : outline.contours) {
    if (c.size() < 2) continue;
    for (auto &n : c) {
      points.push_back(toPixels(m, n.p.x, n.p.y, h));
      tags.push_back(n.on ? FT_CURVE_TAG_ON : FT_CURVE_TAG_CUBIC);
    }
    ends.push_back((unsigned short)(points.size() - 1));
  }
  FT_Outline o{};
  if (points.empty() || points.size() > 30000) return rasterize(o, w, h, 0);
  o.n_points = decltype(o.n_points)(points.size());
  o.n_contours = decltype(o.n_contours)(ends.size());
  o.points = points.data();
  o.tags = tags.data();
  o.contours = ends.data();
  return rasterize(o, w, h, pen);
}

namespace {

constexpr int kEm = 96;

struct Shape {
  Gray ink;
  double sum = 0, slant = 0;
  Rect box;
};

Shape shapeOf(const Face &f, int gid) {
  Shape s;
  s.ink = drawGlyph(f, gid, {kEm, 0, 0, -kEm, kEm * 0.4, kEm * 1.3}, kEm * 2, kEm * 2);
  s.box = glyphBox(f, gid);
  double sx = 0, sy = 0, sxy = 0, syy = 0;
  for (int y = 0; y < s.ink.h; y++)
    for (int x = 0; x < s.ink.w; x++) {
      double v = s.ink.px[size_t(y) * s.ink.w + x];
      if (v == 0) continue;
      s.sum += v;
      sx += v * x;
      sy += v * -y;
      sxy += v * x * -y;
      syy += v * y * y;
    }
  if (s.sum > 0) {
    double mx = sx / s.sum, my = sy / s.sum, var = syy / s.sum - my * my;
    if (var > 1e-6) s.slant = (sxy / s.sum - mx * my) / var;
  }
  return s;
}

double difference(const Shape &a, const Shape &b) {
  double d = 0;
  for (size_t i = 0; i < a.ink.px.size(); i++) d += std::abs(int(a.ink.px[i]) - int(b.ink.px[i]));
  double total = a.sum + b.sum;
  return total > 0 ? d / total : 0;
}

// Difference after moving and scaling both shapes to the same box, so that
// only the form of the letter counts.
double formDifference(const Face &a, int ga, const Face &b, int gb) {
  auto fit = [](const Face &f, int gid) {
    Rect r = glyphBox(f, gid);
    double w = std::max(r.x1 - r.x0, 0.02), h = std::max(r.y1 - r.y0, 0.02);
    double k = 60 / std::max(w, h);
    return drawGlyph(f, gid, {k, 0, 0, -k, 32 - k * (r.x0 + r.x1) / 2, 32 + k * (r.y0 + r.y1) / 2}, 64, 64);
  };
  Gray x = fit(a, ga), y = fit(b, gb);
  double d = 0, t = 0;
  for (size_t i = 0; i < x.px.size(); i++) d += std::abs(int(x.px[i]) - int(y.px[i])), t += x.px[i] + y.px[i];
  return t > 0 ? d / t : 1;
}

std::string plainName(std::string n) {
  std::string o;
  for (char c : stripSubsetPrefix(n))
    if (isalnum(uint8_t(c))) o += char(tolower(uint8_t(c)));
  auto drop = [&](const char *w) {
    size_t at = o.rfind(w);
    if (at != std::string::npos && at + strlen(w) == o.size()) o.erase(at);
  };
  drop("regular");
  drop("mt");
  drop("ps");
  return o;
}

}  // namespace

Comparison compareFonts(const PdfFont &embedded, const Face &other) {
  Comparison c;
  auto letters = embedded.drawableLetters();
  size_t step = std::max<size_t>(1, letters.size() / 60);
  double shape = 0, width = 0, inkA = 0, inkB = 0, slant = 0, heights = 0;
  int tall = 0;
  for (size_t k = 0; k < letters.size(); k += step) {
    int gid = other.gidForUnicode(letters[k].first);
    if (gid <= 0 || other.glyphState(gid) != Face::Good) continue;
    const CodeInfo &i = embedded.info(letters[k].second.value);
    Shape a = shapeOf(*embedded.face, i.gid), b = shapeOf(other, gid);
    double d = difference(a, b), w = std::fabs(i.width - other.advance(gid)) / 1000;
    c.letters++;
    c.agreeing += d < 0.03 && w < 0.004;
    shape += d;
    width += w;
    c.worstShape = std::max(c.worstShape, d);
    c.worstWidth = std::max(c.worstWidth, w);
    inkA += a.sum;
    inkB += b.sum;
    slant += a.slant - b.slant;
    if (std::u32string(U"acemnorsuvwxz").find(letters[k].first) != std::u32string::npos) {
      heights += std::fabs(a.box.y1 - b.box.y1);
      tall++;
    }
  }
  if (!c.letters) return c;
  c.shape = shape / c.letters;
  c.width = width / c.letters;
  c.weight = std::fabs(inkA - inkB) / std::max(1.0, std::max(inkA, inkB));
  c.slant = std::fabs(slant / c.letters);
  c.xHeight = tall ? heights / tall : 0;
  return c;
}

bool isSameFont(const PdfFont &embedded, const Face &other, const Comparison &c, std::string &why) {
  std::string a = plainName(embedded.name);
  bool named = !a.empty() && (a == plainName(other.postScriptName()) || a == plainName(other.displayName()));
  int needed = named ? 3 : 12;
  if (c.letters < needed) {
    why = "only " + std::to_string(c.letters) + " letters could be compared";
    return false;
  }
  bool same = c.shape < 0.025 && c.worstShape < 0.06 && c.width < 0.002 && c.worstWidth < 0.004;
  if (!same) {
    why = named ? "it has the same name, but its letters differ from the ones in the file"
                : "its letters differ from the ones in the file";
    return false;
  }
  why = "outlines and widths of " + std::to_string(c.letters) + " letters agree with the file";
  return true;
}

bool isSibling(const PdfFont &a, const PdfFont &b) {
  if (&a == &b || !a.face || !b.face || a.name.empty() || a.name != b.name) return false;
  FT_Face x = a.face->ft(), y = b.face->ft();
  if (x->units_per_EM != y->units_per_EM || x->ascender != y->ascender || x->descender != y->descender) return false;
  int common = 0;
  for (auto &l : a.drawableLetters())
    for (const Code &c : b.codesFor(std::u32string(1, l.first))) {
      const CodeInfo &i = a.info(l.second.value), &j = b.info(c.value);
      if (j.conflict || b.face->glyphState(j.gid) != Face::Good) continue;
      if (std::fabs(i.width - j.width) > 1.5 || difference(shapeOf(*a.face, i.gid), shapeOf(*b.face, j.gid)) > 0.01)
        return false;
      common++;
    }
  return common > 0;
}

bool looksLikeAnotherLetter(const Face &face, int gid, char32_t letter,
                            const std::vector<std::shared_ptr<Face>> &refs, char32_t &other) {
  static const std::u32string alphabet =
      U"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
  if (alphabet.find(letter) == std::u32string::npos) return false;
  // Letters whose form alone can't be told apart once size is ignored.
  static const std::u32string twins[] = {U"cC", U"sS", U"vV", U"wW", U"xX", U"zZ", U"oO0", U"uU", U"kK",
                                         U"pP", U"Il1i", U"jJ", U"mM", U"yY", U"fF", U"tT", U"eE", U"nN"};
  double own = 1e9, best = 1e9;
  for (auto &r : refs) {
    int g = r->gidForUnicode(letter);
    if (g <= 0 || r->glyphState(g) != Face::Good) continue;
    own = std::min(own, formDifference(face, gid, *r, g));
    for (char32_t c : alphabet) {
      if (c == letter) continue;
      bool twin = false;
      for (auto &t : twins) twin |= t.find(c) != std::u32string::npos && t.find(letter) != std::u32string::npos;
      int h = twin ? 0 : r->gidForUnicode(c);
      if (h <= 0) continue;
      double d = formDifference(face, gid, *r, h);
      if (d < best) best = d, other = c;
    }
  }
  return own < 1e9 && own > 0.35 && best < 0.6 * own;
}

double glyphDifference(const Face &a, int ga, const Face &b, int gb) { return difference(shapeOf(a, ga), shapeOf(b, gb)); }

Likeness likeness(const Face &face, int gid, char32_t letter, const std::vector<std::shared_ptr<Face>> &refs) {
  Likeness l = Likeness::Unknown;
  for (auto &r : refs) {
    int g = r->gidForUnicode(letter);
    if (g <= 0 || r->glyphState(g) != Face::Good) continue;
    if (formDifference(face, gid, *r, g) < 0.35) return Likeness::Fits;
    l = Likeness::Differs;
  }
  return l;
}

bool isStandIn(const Face &face, int gid, char32_t letter) {
  const bool latin = letter < 0x250 && (letter >= 0xC0 || isalnum(int(letter)));
  if (!latin || letter == 0xD7 || letter == 0xF7) return false;
  if (std::u32string(U"lIi1|\u0131").find(letter) == std::u32string::npos && face.isBox(gid)) return true;
  static const std::u32string pairs[] = {U"lI1|", U"O0", U"\u00D0\u0110", U"\u00DF"};
  auto twins = [&](char32_t c) {
    for (auto &p : pairs)
      if (p.find(c) != std::u32string::npos && p.find(letter) != std::u32string::npos) return true;
    return false;
  };
  for (char32_t c : std::u32string(U"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789&@")) {
    if (c == letter || twins(c)) continue;
    int g = face.gidForUnicode(c);
    if (g <= 0) continue;
    if (g == gid) return true;
    // Position counts here: "6" and "9" or small capitals may share a form.
    Rect a = glyphBox(face, gid), b = glyphBox(face, g);
    if (b.empty() || std::fabs(a.y0 - b.y0) > 0.01 || std::fabs(a.y1 - b.y1) > 0.01) continue;
    if (face.sameShape(gid, g)) return true;
  }
  return false;
}

bool mayEmbed(int fsType, std::string &why) {
  if (fsType < 0) return true;
  int usage = fsType & 0x000F;
  if (fsType & 0x0200) {
    why = "its licence bits allow embedding bitmaps only";
    return false;
  }
  if (usage == 0 || (usage & 8)) return true;
  why = (usage & 4) ? "its licence bits allow embedding for viewing and printing, not for editing"
                    : "its licence bits forbid embedding";
  return false;
}

double fontKerning(const Face &face, int left, int right) {
  hb_blob_t *blob = hb_blob_create(face.bytes().data(), unsigned(face.bytes().size()),
                                   HB_MEMORY_MODE_READONLY, nullptr, nullptr);
  hb_face_t *hf = hb_face_create(blob, face.index());
  hb_font_t *font = hb_font_create(hf);
  auto advance = [&](bool kern) {
    hb_buffer_t *b = hb_buffer_create();
    hb_buffer_set_direction(b, HB_DIRECTION_LTR);
    hb_buffer_set_script(b, HB_SCRIPT_LATIN);
    const auto &l = face.unicodesForGid(left), &r = face.unicodesForGid(right);
    double total = 0;
    if (!l.empty() && !r.empty()) {
      hb_buffer_add(b, l[0], 0);
      hb_buffer_add(b, r[0], 1);
      hb_buffer_set_content_type(b, HB_BUFFER_CONTENT_TYPE_UNICODE);
      hb_feature_t f[3];
      hb_feature_from_string(kern ? "kern=1" : "kern=0", -1, &f[0]);
      hb_feature_from_string("liga=0", -1, &f[1]);
      hb_feature_from_string("clig=0", -1, &f[2]);
      hb_shape(font, b, f, 3);
      unsigned n;
      auto *p = hb_buffer_get_glyph_positions(b, &n);
      for (unsigned i = 0; i < n; i++) total += p[i].x_advance;
    }
    hb_buffer_destroy(b);
    return total;
  };
  double k = (advance(true) - advance(false)) * 1000 / hb_face_get_upem(hf);
  hb_font_destroy(font);
  hb_face_destroy(hf);
  hb_blob_destroy(blob);
  return k;
}

// ---- Font objects ----------------------------------------------------------

QPDFObjectHandle newStream(QPDF &pdf, const std::string &data) {
  uLongf n = compressBound(uLong(data.size()));
  std::string z(n, 0);
  if (compress2(reinterpret_cast<Bytef *>(z.data()), &n, reinterpret_cast<const Bytef *>(data.data()),
                uLong(data.size()), 9) != Z_OK)
    throw std::runtime_error("compression failed");
  z.resize(n);
  auto s = QPDFObjectHandle::newStream(&pdf, z);
  s.getDict().replaceKey("/Filter", QPDFObjectHandle::newName("/FlateDecode"));
  return s;
}

namespace {

std::string hex(uint32_t v, int digits) {
  char b[16];
  snprintf(b, sizeof b, "%0*X", digits, v);
  return b;
}

std::string utf16hex(const std::u32string &s) {
  std::string o;
  for (char32_t c : s) {
    if (c >= 0x10000) {
      o += hex(0xD800 + ((c - 0x10000) >> 10), 4) + hex(0xDC00 + ((c - 0x10000) & 0x3FF), 4);
    } else {
      o += hex(c, 4);
    }
  }
  return o;
}

QPDFObjectHandle toUnicode(QPDF &pdf, const std::map<uint32_t, std::u32string> &m, int bytes) {
  std::string s =
      "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
      "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
      "/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n1 begincodespacerange\n<" +
      hex(0, bytes * 2) + "> <" + std::string(size_t(bytes) * 2, 'F') + ">\nendcodespacerange\n";
  auto it = m.begin();
  while (it != m.end()) {
    std::string part;
    int n = 0;
    for (; it != m.end() && n < 100; ++it, ++n)
      part += "<" + hex(it->first, bytes * 2) + "> <" + utf16hex(it->second) + ">\n";
    s += std::to_string(n) + " beginbfchar\n" + part + "endbfchar\n";
  }
  s += "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n";
  return newStream(pdf, s);
}

QPDFObjectHandle real(double v) { return QPDFObjectHandle::newReal(formatNumber(v, 3)); }

std::string twoBytes(uint32_t cid) { return {char(cid >> 8), char(cid & 255)}; }

// Type 0 font whose codes are CIDs.
NewFont compositeFont(QPDF &pdf, const std::string &baseName, QPDFObjectHandle descriptor, bool trueType,
                      const std::vector<NewGlyph> &glyphs, const std::vector<uint32_t> &cids,
                      QPDFObjectHandle systemInfo) {
  NewFont out;
  std::map<uint32_t, std::u32string> uni;
  std::map<uint32_t, double> widths;
  for (size_t i = 0; i < glyphs.size(); i++) {
    if (cids[i] > 0xFFFF) throw std::runtime_error("glyph number too large");
    if (uni.count(cids[i]) && uni[cids[i]] != glyphs[i].text)
      throw std::runtime_error("two letters share one glyph");
    uni[cids[i]] = glyphs[i].text;
    widths[cids[i]] = glyphs[i].width;
    out.codes.push_back(twoBytes(cids[i]));
  }
  auto w = QPDFObjectHandle::newArray();
  for (auto &x : widths) {
    w.appendItem(QPDFObjectHandle::newInteger(x.first));
    auto one = QPDFObjectHandle::newArray();
    one.appendItem(real(x.second));
    w.appendItem(one);
  }
  auto d = QPDFObjectHandle::newDictionary();
  d.replaceKey("/Type", QPDFObjectHandle::newName("/Font"));
  d.replaceKey("/Subtype", QPDFObjectHandle::newName(trueType ? "/CIDFontType2" : "/CIDFontType0"));
  d.replaceKey("/BaseFont", QPDFObjectHandle::newName(baseName));
  d.replaceKey("/CIDSystemInfo", systemInfo);
  d.replaceKey("/FontDescriptor", descriptor);
  d.replaceKey("/W", w);
  if (trueType) d.replaceKey("/CIDToGIDMap", QPDFObjectHandle::newName("/Identity"));
  auto kids = QPDFObjectHandle::newArray();
  kids.appendItem(pdf.makeIndirectObject(d));
  auto f = QPDFObjectHandle::newDictionary();
  f.replaceKey("/Type", QPDFObjectHandle::newName("/Font"));
  f.replaceKey("/Subtype", QPDFObjectHandle::newName("/Type0"));
  f.replaceKey("/BaseFont", QPDFObjectHandle::newName(baseName));
  f.replaceKey("/Encoding", QPDFObjectHandle::newName("/Identity-H"));
  f.replaceKey("/DescendantFonts", kids);
  f.replaceKey("/ToUnicode", toUnicode(pdf, uni, 2));
  out.dict = pdf.makeIndirectObject(f);
  return out;
}

QPDFObjectHandle identityInfo() {
  return QPDFObjectHandle::parse("<< /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>");
}

std::vector<uint32_t> cidsOf(const Face &face, const std::vector<NewGlyph> &glyphs) {
  std::vector<uint32_t> cids;
  bool keyed = FT_IS_CID_KEYED(face.ft()) && !face.indexedByCid();
  for (auto &g : glyphs) {
    FT_UInt cid = FT_UInt(g.gid);
    if (keyed && FT_Get_CID_From_Glyph_Index(face.ft(), g.gid, &cid))
      throw std::runtime_error("the font has no code for a letter");
    cids.push_back(cid);
  }
  return cids;
}

}  // namespace

NewFont aliasFont(QPDF &pdf, const PdfFont &original, const std::vector<NewGlyph> &glyphs) {
  auto holder = original.dict;
  if (original.kind == PdfFont::Cid) holder = original.dict.getKey("/DescendantFonts").getArrayItem(0);
  auto descriptor = holder.getKey("/FontDescriptor").shallowCopy();
  descriptor.removeKey("/CIDSet");
  descriptor.removeKey("/CharSet");
  auto baseFont = holder.getKey("/BaseFont").isName() ? holder.getKey("/BaseFont").getName() : "/Font";

  bool nameKeyed = original.kind == PdfFont::Simple &&
                   (original.program == PdfFont::Type1 || original.program == PdfFont::CffSimple);
  if (!nameKeyed) {
    bool trueType = original.program == PdfFont::TrueType;
    if (original.program == PdfFont::OpenType) throw std::runtime_error("OpenType programs can't be extended");
    if (trueType) {
      long flags = descriptor.getKey("/Flags").isInteger() ? long(descriptor.getKey("/Flags").getIntValue()) : 0;
      descriptor.replaceKey("/Flags", QPDFObjectHandle::newInteger((flags & ~32) | 4));
    }
    auto info = original.kind == PdfFont::Cid && holder.getKey("/CIDSystemInfo").isDictionary()
                    ? holder.getKey("/CIDSystemInfo")
                    : identityInfo();
    return compositeFont(pdf, baseFont, pdf.makeIndirectObject(descriptor), trueType, glyphs,
                         cidsOf(*original.face, glyphs), info);
  }

  NewFont out;
  if (glyphs.size() > 200) throw std::runtime_error("too many new letters");
  std::map<uint32_t, std::u32string> uni;
  auto widths = QPDFObjectHandle::newArray(), diff = QPDFObjectHandle::newArray();
  const int first = 33;
  diff.appendItem(QPDFObjectHandle::newInteger(first));
  for (size_t i = 0; i < glyphs.size(); i++) {
    std::string name = original.programGlyphName(glyphs[i].gid);
    if (name.empty()) throw std::runtime_error("a letter has no name in the font");
    diff.appendItem(QPDFObjectHandle::newName("/" + name));
    widths.appendItem(real(glyphs[i].width));
    uni[first + uint32_t(i)] = glyphs[i].text;
    out.codes.push_back(std::string(1, char(first + i)));
  }
  auto enc = QPDFObjectHandle::newDictionary();
  enc.replaceKey("/Type", QPDFObjectHandle::newName("/Encoding"));
  enc.replaceKey("/Differences", diff);
  auto f = QPDFObjectHandle::newDictionary();
  f.replaceKey("/Type", QPDFObjectHandle::newName("/Font"));
  f.replaceKey("/Subtype", QPDFObjectHandle::newName("/Type1"));
  f.replaceKey("/BaseFont", QPDFObjectHandle::newName(baseFont));
  f.replaceKey("/FirstChar", QPDFObjectHandle::newInteger(first));
  f.replaceKey("/LastChar", QPDFObjectHandle::newInteger(first + int(glyphs.size()) - 1));
  f.replaceKey("/Widths", widths);
  f.replaceKey("/Encoding", enc);
  f.replaceKey("/FontDescriptor", pdf.makeIndirectObject(descriptor));
  f.replaceKey("/ToUnicode", toUnicode(pdf, uni, 1));
  out.dict = pdf.makeIndirectObject(f);
  return out;
}

NewFont embedFont(QPDF &pdf, const Face &face, const std::vector<NewGlyph> &glyphs) {
  std::string why;
  int fsType = face.fsType();
  if (!mayEmbed(fsType, why)) throw std::runtime_error(why);
  FT_Face ft = face.ft();

  hb_blob_t *blob = hb_blob_create(face.bytes().data(), unsigned(face.bytes().size()),
                                   HB_MEMORY_MODE_READONLY, nullptr, nullptr);
  hb_face_t *full = hb_face_create(blob, face.index());
  hb_blob_destroy(blob);
  hb_subset_input_t *in = hb_subset_input_create_or_fail();
  const bool whole = fsType > 0 && (fsType & 0x0100);
  unsigned flags = HB_SUBSET_FLAGS_RETAIN_GIDS | HB_SUBSET_FLAGS_NOTDEF_OUTLINE |
                   HB_SUBSET_FLAGS_NO_LAYOUT_CLOSURE | HB_SUBSET_FLAGS_DOWNGRADE_CFF2 |
                   HB_SUBSET_FLAGS_CFF_IDENTITY_CHARSET;
  if (whole) hb_subset_input_keep_everything(in), flags |= hb_subset_input_get_flags(in);
  hb_subset_input_set_flags(in, flags);
  if (hb_ot_var_has_data(full)) hb_subset_input_pin_all_axes_to_default(in, full);
  for (auto &g : glyphs) hb_set_add(hb_subset_input_glyph_set(in), g.gid);
  hb_face_t *small = hb_subset_or_fail(full, in);
  hb_subset_input_destroy(in);
  hb_face_destroy(full);
  if (!small) throw std::runtime_error("the font couldn't be prepared for embedding");
  auto bytesOf = [](hb_blob_t *b) {
    unsigned n;
    const char *p = hb_blob_get_data(b, &n);
    std::string s(p, n);
    hb_blob_destroy(b);
    return s;
  };
  std::string sfnt = bytesOf(hb_face_reference_blob(small));
  std::string cff = bytesOf(hb_face_reference_table(small, HB_TAG('C', 'F', 'F', ' ')));
  hb_face_destroy(small);

  const bool trueType = cff.empty();
  auto check = Face::open(trueType ? sfnt : cff);
  if (!check) throw std::runtime_error("the prepared font can't be read back");
  for (auto &g : glyphs)
    if (check->glyphState(g.gid) != Face::Good) throw std::runtime_error("the prepared font lost a letter");

  std::string ps = face.postScriptName(), clean;
  for (char c : ps.empty() ? face.displayName() : ps)
    if (isalnum(uint8_t(c)) || c == '-' || c == '_' || c == ',') clean += c;
  uint32_t seed = 2166136261u;
  for (auto &g : glyphs) seed = (seed ^ uint32_t(g.gid)) * 16777619u;
  std::string tag;
  for (int i = 0; i < 6; i++, seed /= 26) tag += char('A' + seed % 26);
  std::string base = "/" + (whole ? "" : tag + "+") + clean;

  auto prog = newStream(pdf, trueType ? sfnt : cff);
  if (trueType) {
    prog.getDict().replaceKey("/Length1", QPDFObjectHandle::newInteger(long(sfnt.size())));
  } else {
    prog.getDict().replaceKey("/Subtype", QPDFObjectHandle::newName("/CIDFontType0C"));
  }
  double k = 1000.0 / ft->units_per_EM;
  auto d = QPDFObjectHandle::newDictionary();
  d.replaceKey("/Type", QPDFObjectHandle::newName("/FontDescriptor"));
  d.replaceKey("/FontName", QPDFObjectHandle::newName(base));
  int f = 4 | (FT_IS_FIXED_WIDTH(ft) ? 1 : 0) | (ft->style_flags & FT_STYLE_FLAG_ITALIC ? 64 : 0);
  d.replaceKey("/Flags", QPDFObjectHandle::newInteger(f));
  auto box = QPDFObjectHandle::newArray();
  for (double v : {double(ft->bbox.xMin), double(ft->bbox.yMin), double(ft->bbox.xMax), double(ft->bbox.yMax)})
    box.appendItem(real(v * k));
  d.replaceKey("/FontBBox", box);
  auto *post = static_cast<TT_Postscript *>(FT_Get_Sfnt_Table(ft, FT_SFNT_POST));
  auto *os2 = static_cast<TT_OS2 *>(FT_Get_Sfnt_Table(ft, FT_SFNT_OS2));
  d.replaceKey("/ItalicAngle", real(post ? post->italicAngle / 65536.0 : 0));
  d.replaceKey("/Ascent", real(ft->ascender * k));
  d.replaceKey("/Descent", real(ft->descender * k));
  d.replaceKey("/CapHeight", real(os2 && os2->version >= 2 && os2->sCapHeight ? os2->sCapHeight * k : 700));
  d.replaceKey("/StemV", QPDFObjectHandle::newInteger(ft->style_flags & FT_STYLE_FLAG_BOLD ? 140 : 80));
  d.replaceKey(trueType ? "/FontFile2" : "/FontFile3", prog);
  return compositeFont(pdf, base, pdf.makeIndirectObject(d), trueType, glyphs, cidsOf(*check, glyphs), identityInfo());
}

}  // namespace qc
