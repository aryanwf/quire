#include "pdffont.h"

#include FT_TRUETYPE_TABLES_H
#include FT_CID_H
#include FT_OUTLINE_H
#include FT_BBOX_H

#include <cmath>
#include <cstring>
#include <set>

#include "lexer.h"

namespace qc {

#include "base14_widths.inc"

FT_Library freetype() {
  static FT_Library lib = [] {
    FT_Library l = nullptr;
    FT_Init_FreeType(&l);
    return l;
  }();
  return lib;
}

// ---- Face ------------------------------------------------------------------

std::shared_ptr<Face> Face::open(std::string bytes, int index) {
  std::shared_ptr<Face> f(new Face);
  f->bytes_ = std::move(bytes);
  f->index_ = index;
  if (f->bytes_.empty() ||
      FT_New_Memory_Face(freetype(), reinterpret_cast<const FT_Byte *>(f->bytes_.data()),
                         FT_Long(f->bytes_.size()), index, &f->face_))
    return nullptr;
  if (!FT_IS_SCALABLE(f->face_) || f->face_->units_per_EM == 0) return nullptr;
  return f;
}

Face::~Face() {
  if (face_) FT_Done_Face(face_);
}

std::vector<int64_t> Face::outlineKey(int gid) const {
  std::vector<int64_t> k;
  if (FT_Load_Glyph(face_, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING)) return k;
  if (face_->glyph->format != FT_GLYPH_FORMAT_OUTLINE) return k;
  const FT_Outline &o = face_->glyph->outline;
  for (int i = 0; i < o.n_points; i++)
    k.push_back(int64_t(o.points[i].x) << 32 ^ (uint32_t(o.points[i].y)));
  return k;
}

bool Face::partsComplete(int gid, int depth) const {
  if (depth > 6) return false;
  if (FT_Load_Glyph(face_, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_RECURSE)) return false;
  if (face_->glyph->format != FT_GLYPH_FORMAT_COMPOSITE) return depth == 0 || !outlineKey(gid).empty();
  std::vector<int> parts;
  for (FT_UInt i = 0; i < face_->glyph->num_subglyphs; i++) {
    FT_Int index, a1, a2;
    FT_UInt flags;
    FT_Matrix m;
    if (FT_Get_SubGlyph_Info(face_->glyph, i, &index, &flags, &a1, &a2, &m)) return false;
    parts.push_back(index);
  }
  for (int p : parts)
    if (p <= 0 || !partsComplete(p, depth + 1)) return false;
  return !parts.empty();
}

static std::vector<uint8_t> picture(FT_Face f, int gid) {
  constexpr int kSize = 72;
  std::vector<uint8_t> px;
  if (FT_Load_Glyph(f, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING) || f->glyph->format != FT_GLYPH_FORMAT_OUTLINE ||
      f->glyph->outline.n_points == 0)
    return px;
  FT_Outline &o = f->glyph->outline;
  FT_BBox b;
  FT_Outline_Get_BBox(&o, &b);
  const double k = 48.0 * 64 / f->units_per_EM;
  for (int i = 0; i < o.n_points; i++) {
    o.points[i].x = FT_Pos(std::lround((o.points[i].x - b.xMin) * k)) + 64;
    o.points[i].y = FT_Pos(std::lround((o.points[i].y - b.yMin) * k)) + 64;
  }
  px.assign(kSize * kSize, 0);
  FT_Bitmap m{};
  m.rows = m.width = m.pitch = kSize;
  m.buffer = px.data();
  m.num_grays = 256;
  m.pixel_mode = FT_PIXEL_MODE_GRAY;
  FT_Outline_Get_Bitmap(freetype(), &o, &m);
  return px;
}

bool Face::sameShape(int a, int b) const {
  auto x = picture(face_, a), y = picture(face_, b);
  if (x.empty() || y.empty()) return false;
  long d = 0, t = 0;
  for (size_t i = 0; i < x.size(); i++) d += std::abs(int(x[i]) - int(y[i])), t += x[i] + y[i];
  return t > 0 && d * 200 < t;
}

bool Face::isBox(int gid) const {
  if (FT_Load_Glyph(face_, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING) ||
      face_->glyph->format != FT_GLYPH_FORMAT_OUTLINE)
    return false;
  const FT_Outline &o = face_->glyph->outline;
  if (o.n_contours < 1) return false;
  for (int c = 0, first = 0; c < o.n_contours; first = o.contours[c++] + 1) {
    std::vector<FT_Vector> corners;
    for (int i = first; i <= o.contours[c]; i++) {
      if (FT_CURVE_TAG(o.tags[i]) != FT_CURVE_TAG_ON) return false;
      const FT_Vector p = o.points[i];
      const size_t n = corners.size();
      if (n && corners[n - 1].x == p.x && corners[n - 1].y == p.y) continue;
      if (n > 1 && ((corners[n - 1].x == p.x && corners[n - 2].x == p.x) || (corners[n - 1].y == p.y && corners[n - 2].y == p.y)))
        corners.pop_back();
      corners.push_back(p);
    }
    if (corners.size() == 5 && corners[0].x == corners[4].x && corners[0].y == corners[4].y) corners.pop_back();
    if (corners.size() != 4) return false;
    for (int i = 0; i < 4; i++)
      if (corners[i].x != corners[(i + 1) % 4].x && corners[i].y != corners[(i + 1) % 4].y) return false;
  }
  return true;
}

Face::GlyphState Face::glyphState(int gid) const {
  if (gid <= 0 || (!indexedByCid() && gid >= face_->num_glyphs)) return Missing;
  if (indexedByCid() && FT_Load_Glyph(face_, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING)) return Missing;
  auto it = state_.find(gid);
  if (it != state_.end()) return it->second;
  GlyphState s = [&]() -> GlyphState {
    auto key = outlineKey(gid);
    if (key.empty()) return Blank;
    FT_BBox box;
    FT_Outline_Get_CBox(&face_->glyph->outline, &box);
    if (box.xMax <= box.xMin && box.yMax <= box.yMin) return Blank;
    if (sameShape(gid, 0)) return Missing;
    // Subsetters keep accented letters but may strip the parts they point to.
    if (!partsComplete(gid, 0)) return Broken;
    return Good;
  }();
  return state_[gid] = s;
}

double Face::advance(int gid) const {
  if (gid < 0 || FT_Load_Glyph(face_, gid, FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING)) return 0;
  return face_->glyph->metrics.horiAdvance * 1000.0 / face_->units_per_EM;
}

void Face::loadUnicodeMap() const {
  if (mapLoaded_) return;
  // Memory may run out halfway. The next call starts over then.
  byGid_.clear();
  byUnicode_.clear();
  FT_UInt gid = 0;
  if (FT_Select_Charmap(face_, FT_ENCODING_UNICODE)) {
    mapLoaded_ = true;
    return;
  }
  for (FT_ULong c = FT_Get_First_Char(face_, &gid); gid; c = FT_Get_Next_Char(face_, c, &gid)) {
    byGid_[gid].push_back(char32_t(c));
    byUnicode_.emplace(char32_t(c), int(gid));
  }
  mapLoaded_ = true;
}

int Face::gidForUnicode(char32_t c) const {
  loadUnicodeMap();
  auto it = byUnicode_.find(c);
  return it == byUnicode_.end() ? -1 : it->second;
}

const std::vector<char32_t> &Face::unicodesForGid(int gid) const {
  static const std::vector<char32_t> none;
  loadUnicodeMap();
  auto it = byGid_.find(gid);
  return it == byGid_.end() ? none : it->second;
}

int Face::fsType() const {
  auto *os2 = static_cast<TT_OS2 *>(FT_Get_Sfnt_Table(face_, FT_SFNT_OS2));
  return os2 && os2->version != 0xFFFF ? os2->fsType : -1;
}

std::string Face::postScriptName() const {
  const char *n = FT_Get_Postscript_Name(face_);
  return n ? n : "";
}

std::string Face::displayName() const {
  std::string n = face_->family_name ? face_->family_name : postScriptName();
  if (face_->style_name && strcmp(face_->style_name, "Regular") != 0)
    n += std::string(" ") + face_->style_name;
  return n;
}

// ---- CMap ------------------------------------------------------------------

static uint32_t codeOf(const std::string &s) {
  uint32_t v = 0;
  for (unsigned char c : s) v = v << 8 | c;
  return v;
}

static std::u32string utf16be(const std::string &s) {
  std::u32string o;
  if (s.size() == 1) return std::u32string(1, char32_t(uint8_t(s[0])));
  for (size_t i = 0; i + 1 < s.size(); i += 2) {
    char32_t u = uint8_t(s[i]) << 8 | uint8_t(s[i + 1]);
    if (u >= 0xD800 && u < 0xDC00 && i + 3 < s.size()) {
      char32_t l = uint8_t(s[i + 2]) << 8 | uint8_t(s[i + 3]);
      if (l >= 0xDC00 && l < 0xE000) {
        u = 0x10000 + ((u - 0xD800) << 10) + (l - 0xDC00);
        i += 2;
      }
    }
    o += u;
  }
  return o;
}

bool PdfFont::parseCMap(const std::string &data, bool unicode) {
  Lexer lx(data);
  std::vector<Token> st;
  auto addRange = [&](const Token &lo, const Token &hi, const Token &dst) {
    uint32_t a = codeOf(lo.text), b = codeOf(hi.text);
    if (b < a || b - a > 0xFFFF) return;
    if (!unicode) {
      cidRanges_.push_back({a, b, uint32_t(dst.num)});
      return;
    }
    std::u32string base = utf16be(dst.text);
    if (base.empty()) return;
    for (uint32_t c = a; c <= b; c++) {
      std::u32string v = base;
      v.back() += c - a;
      toUnicode_[c] = v;
    }
  };
  for (Token t = lx.next(); t.type != Token::End; t = lx.next()) {
    if (t.type != Token::Word) {
      st.push_back(t);
      continue;
    }
    if (t.text == "endcodespacerange") {
      if (!unicode)
        for (size_t i = 0; i + 1 < st.size(); i += 2)
          codespace_.push_back({codeOf(st[i].text), codeOf(st[i + 1].text), int(st[i].text.size())});
    } else if (t.text == "endbfchar" || t.text == "endcidchar") {
      for (size_t i = 0; i + 1 < st.size(); i += 2) addRange(st[i], st[i], st[i + 1]);
    } else if (t.text == "endbfrange" || t.text == "endcidrange") {
      for (size_t i = 0; i + 2 < st.size();) {
        if (st[i + 2].type == Token::ArrayOpen) {
          uint32_t c = codeOf(st[i].text);
          size_t k = i + 3;
          for (; k < st.size() && st[k].type != Token::ArrayClose; k++)
            if (auto u = utf16be(st[k].text); !u.empty()) toUnicode_[c + uint32_t(k - i - 3)] = u;
          i = k + 1;
        } else {
          addRange(st[i], st[i + 1], st[i + 2]);
          i += 3;
        }
      }
    } else if (t.text == "usecmap") {
      return false;
    } else if (t.text == "def" && st.size() >= 2 && st[st.size() - 2].text == "/WMode") {
      if (!unicode && st.back().num == 1) vertical = true;
    }
    st.clear();
  }
  return true;
}

// ---- PdfFont ---------------------------------------------------------------

static std::string streamText(QPDFObjectHandle o) {
  auto b = o.getStreamData(qpdf_dl_generalized);
  return std::string(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
}

static std::string nameOr(QPDFObjectHandle o, const std::string &alt) {
  return o.isName() ? o.getName() : alt;
}

std::shared_ptr<PdfFont> PdfFont::load(QPDFObjectHandle d) {
  auto f = std::make_shared<PdfFont>();
  f->dict = d;
  f->names_.assign(256, "");
  f->fromDifferences_.assign(256, false);
  try {
    std::string base = nameOr(d.getKey("/BaseFont"), "/");
    f->name = stripSubsetPrefix(base.substr(1));
    std::string sub = nameOr(d.getKey("/Subtype"), "");
    if (sub == "/Type3") {
      f->kind = Type3;
      if (f->name.empty()) f->name = "Type 3";
    } else if (sub == "/Type0") {
      f->kind = Cid;
    }
    if (auto tu = d.getKey("/ToUnicode"); tu.isStream()) {
      try {
        f->parseCMap(streamText(tu), true);
      } catch (std::exception &) {
      }
    }
    if (f->kind == Cid) {
      f->loadCid();
    } else {
      f->loadSimple();
    }
  } catch (std::exception &e) {
    f->decodable = false;
    f->problem = std::string("The font could not be read: ") + e.what();
  }
  return f;
}

void PdfFont::loadProgram(QPDFObjectHandle desc) {
  if (!desc.isDictionary()) return;
  std::string bytes;
  auto ff = desc.getKey("/FontFile"), ff2 = desc.getKey("/FontFile2"), ff3 = desc.getKey("/FontFile3");
  if (ff.isStream()) {
    program = Type1;
    bytes = streamText(ff);
  } else if (ff2.isStream()) {
    program = TrueType;
    bytes = streamText(ff2);
  } else if (ff3.isStream()) {
    program = nameOr(ff3.getDict().getKey("/Subtype"), "") == "/OpenType" ? OpenType : CffSimple;
    bytes = streamText(ff3);
  } else {
    return;
  }
  face = Face::open(std::move(bytes));
  if (!face) {
    problem = "The embedded font program is damaged or of an unknown kind.";
    return;
  }
  if (program == CffSimple && FT_IS_CID_KEYED(face->ft())) program = CffCid;
}

static const char *const kStd14[] = {"Helvetica", "Times", "Courier", "Arial", "TimesNewRoman",
                                     "CourierNew"};

void PdfFont::loadSimple() {
  codespace_.push_back({0, 255, 1});
  auto desc = dict.getKey("/FontDescriptor");
  int flags = 0;
  if (desc.isDictionary()) {
    if (desc.getKey("/Flags").isInteger()) flags = int(desc.getKey("/Flags").getIntValue());
    if (desc.getKey("/MissingWidth").isNumber())
      missingWidth_ = desc.getKey("/MissingWidth").getNumericValue();
  }
  symbolic_ = flags & 4;
  if (kind != Type3) loadProgram(desc);

  auto w = dict.getKey("/Widths");
  if (w.isArray()) {
    hasWidths_ = true;
    if (dict.getKey("/FirstChar").isInteger()) firstChar_ = int(dict.getKey("/FirstChar").getIntValue());
    for (auto &x : w.getArrayAsVector()) widths_.push_back(x.isNumber() ? x.getNumericValue() : 0);
  }
  if (kind == Type3) {
    double sx = 0.001;
    auto fm = dict.getKey("/FontMatrix");
    if (fm.isArray() && fm.getArrayNItems() == 6 && fm.getArrayItem(0).isNumber())
      sx = fm.getArrayItem(0).getNumericValue();
    for (auto &x : widths_) x *= sx * 1000;
  }

  auto enc = dict.getKey("/Encoding");
  std::string baseEnc;
  if (enc.isName()) baseEnc = enc.getName();
  if (enc.isDictionary()) baseEnc = nameOr(enc.getKey("/BaseEncoding"), "");
  const char *const *table = latinEncoding(baseEnc);
  namedBase_ = table != nullptr;
  bool isTT = nameOr(dict.getKey("/Subtype"), "") == "/TrueType";
  std::string plain = name.substr(0, name.find_first_of(",-"));
  bool symbolFont = plain == "Symbol" || plain == "ZapfDingbats";
  if (!table && !face && !symbolFont && kind != Type3) table = latinEncoding("/StandardEncoding");
  if (!table && face && isTT && !symbolic_ && enc.isDictionary())
    table = latinEncoding("/StandardEncoding");
  if (table)
    for (int i = 0; i < 256; i++)
      if (table[i]) names_[i] = table[i];
  if (enc.isDictionary() && enc.getKey("/Differences").isArray()) {
    int code = 0;
    for (auto &x : enc.getKey("/Differences").getArrayAsVector()) {
      if (x.isNumber()) {
        code = int(x.getNumericValue());
      } else if (x.isName() && code >= 0 && code < 256) {
        fromDifferences_[code] = true;
        names_[code++] = x.getName().substr(1);
      }
    }
  }
  if (!embedded() && kind != Type3) {
    for (const char *s : kStd14) standard14 |= plain == s;
    if (symbolFont) problem = "Symbol fonts that aren't embedded can't be checked.";
  }
}

void PdfFont::loadCid() {
  auto enc = dict.getKey("/Encoding");
  if (enc.isName()) {
    if (enc.getName() == "/Identity-H" || enc.getName() == "/Identity-V") {
      identityCMap_ = true;
      vertical = enc.getName() == "/Identity-V";
      codespace_.push_back({0, 0xFFFF, 2});
    } else {
      decodable = false;
      const std::string &n = enc.getName();
      vertical = n.size() > 2 && n.compare(n.size() - 2, 2, "-V") == 0;
      problem = "It uses the predefined character map " + n.substr(1) + ", which isn't supported.";
    }
  } else if (enc.isStream()) {
    auto wm = enc.getDict().getKey("/WMode");
    if (wm.isInteger() && wm.getIntValue() == 1) vertical = true;
    if (enc.getDict().hasKey("/UseCMap") || !parseCMap(streamText(enc), false) || codespace_.empty()) {
      decodable = false;
      problem = "Its character map builds on another map, which isn't supported.";
    }
  } else {
    decodable = false;
    problem = "The font has no character map.";
  }
  auto df = dict.getKey("/DescendantFonts");
  auto d = df.isArray() && df.getArrayNItems() > 0 ? df.getArrayItem(0) : df;
  if (!d.isDictionary()) {
    decodable = false;
    problem = "The font has no descendant font.";
    return;
  }
  loadProgram(d.getKey("/FontDescriptor"));
  if (d.getKey("/DW").isNumber()) defaultWidth_ = d.getKey("/DW").getNumericValue();
  auto w = d.getKey("/W");
  if (w.isArray()) {
    int n = w.getArrayNItems();
    for (int i = 0; i + 1 < n;) {
      auto a = w.getArrayItem(i), b = w.getArrayItem(i + 1);
      if (!a.isNumber()) break;
      uint32_t c = uint32_t(a.getNumericValue());
      if (b.isArray()) {
        for (auto &x : b.getArrayAsVector()) cidWidths_[c++] = x.isNumber() ? x.getNumericValue() : 0;
        i += 2;
      } else if (i + 2 < n && b.isNumber() && w.getArrayItem(i + 2).isNumber()) {
        uint32_t hi = uint32_t(b.getNumericValue());
        double v = w.getArrayItem(i + 2).getNumericValue();
        for (; c <= hi && c <= 0xFFFF; c++) cidWidths_[c] = v;
        i += 3;
      } else {
        break;
      }
    }
  }
  if (auto m = d.getKey("/CIDToGIDMap"); m.isStream()) cidToGid_ = streamText(m);
  bool cidKeyed = face && FT_IS_CID_KEYED(face->ft()) && !face->indexedByCid();
  if (cidKeyed) {
    for (int g = 0; g < face->ft()->num_glyphs; g++) {
      FT_UInt cid;
      if (!FT_Get_CID_From_Glyph_Index(face->ft(), g, &cid)) cffCidToGid_.emplace(cid, g);
    }
  }
}

std::vector<Code> PdfFont::split(const std::string &s) const {
  std::vector<Code> out;
  for (size_t i = 0; i < s.size();) {
    uint32_t v = 0;
    int got = 0;
    for (int n = 1; n <= 4 && i + n <= s.size() && !got; n++) {
      v = v << 8 | uint8_t(s[i + n - 1]);
      for (auto &r : codespace_) {
        if (r.bytes != n) continue;
        bool in = true;  // each byte must be inside its own range
        for (int k = 0; k < n; k++) {
          uint32_t b = v >> (8 * k) & 255;
          in &= b >= (r.lo >> (8 * k) & 255) && b <= (r.hi >> (8 * k) & 255);
        }
        if (in) got = n;
      }
    }
    if (!got) {
      got = std::min<int>(codespace_.empty() ? 1 : codespace_[0].bytes, int(s.size() - i));
      v = codeOf(s.substr(i, got));
    }
    out.push_back({v, got});
    i += got;
  }
  return out;
}

std::string PdfFont::encode(Code c) const {
  std::string s;
  for (int k = c.bytes - 1; k >= 0; k--) s += char(c.value >> (8 * k) & 255);
  return s;
}

int PdfFont::simpleGid(uint32_t code, const std::string &glyph) const {
  FT_Face f = face->ft();
  if (program == TrueType || (program == OpenType && !FT_HAS_GLYPH_NAMES(f))) {
    FT_CharMap uni = nullptr, sym = nullptr, mac = nullptr;
    for (int i = 0; i < f->num_charmaps; i++) {
      auto *m = f->charmaps[i];
      if (m->platform_id == 3 && (m->encoding_id == 1 || m->encoding_id == 10)) uni = m;
      if (m->platform_id == 0 && !uni) uni = m;
      if (m->platform_id == 3 && m->encoding_id == 0) sym = m;
      if (m->platform_id == 1 && m->encoding_id == 0) mac = m;
    }
    FT_UInt g = 0;
    bool useNames = !glyph.empty() && (namedBase_ || !symbolic_ || fromDifferences_[code]);
    if (useNames && !(symbolic_ && sym && !fromDifferences_[code])) {
      auto u = glyphNameToUnicode(glyph);
      if (uni && u.size() == 1) {
        FT_Set_Charmap(f, uni);
        g = FT_Get_Char_Index(f, u[0]);
      }
      if (!g && mac) {
        const char *const *t = latinEncoding("/MacRomanEncoding");
        for (int c = 0; c < 256 && !g; c++)
          if (t[c] && glyph == t[c]) {
            FT_Set_Charmap(f, mac);
            g = FT_Get_Char_Index(f, c);
          }
      }
      if (!g && FT_HAS_GLYPH_NAMES(f)) g = FT_Get_Name_Index(f, glyph.c_str());
    }
    if (!g && sym) {
      FT_Set_Charmap(f, sym);
      for (FT_ULong base : {0xF000, 0x0000, 0xF100, 0xF200})
        if (!g) g = FT_Get_Char_Index(f, base + code);
    }
    if (!g && mac) {
      FT_Set_Charmap(f, mac);
      g = FT_Get_Char_Index(f, code);
    }
    if (!g && uni && !useNames) {
      FT_Set_Charmap(f, uni);
      g = FT_Get_Char_Index(f, code);
    }
    return int(g);
  }
  if (!glyph.empty()) return int(FT_Get_Name_Index(f, glyph.c_str()));
  for (int i = 0; i < f->num_charmaps; i++)
    if (f->charmaps[i]->platform_id == 7) {
      FT_Set_Charmap(f, f->charmaps[i]);
      return int(FT_Get_Char_Index(f, code));
    }
  return 0;
}

std::string PdfFont::programGlyphName(int gid) const {
  char buf[128];
  if (!face || !FT_HAS_GLYPH_NAMES(face->ft()) || FT_Get_Glyph_Name(face->ft(), gid, buf, sizeof buf))
    return "";
  return buf;
}

static int base14Width(const std::string &font, const std::string &glyph) {
  if (font.compare(0, 7, "Courier") == 0) return 600;
  bool bold = font.find("Bold") != std::string::npos;
  bool italic = font.find("Italic") != std::string::npos || font.find("Oblique") != std::string::npos;
  bool times = font.compare(0, 5, "Times") == 0;
  int col = times ? 2 + (bold ? 1 : 0) + (italic ? 2 : 0) : bold ? 1 : 0;
  for (auto &w : kBase14Widths)
    if (glyph == w.name) return w.w[col];
  return -1;
}

CodeInfo PdfFont::resolve(uint32_t code) const {
  CodeInfo r;
  std::u32string fromMap, fromName;
  std::vector<char32_t> fromProgram;
  if (auto it = toUnicode_.find(code); it != toUnicode_.end()) fromMap = it->second;
  while (!fromMap.empty() && fromMap.back() == 0) fromMap.pop_back();
  if (fromMap == U"\uFFFD") fromMap.clear();

  if (kind == Cid) {
    uint32_t cid = code;
    bool mapped = identityCMap_;
    if (!identityCMap_) {
      for (auto &c : cidRanges_)
        if (code >= c.lo && code <= c.hi) cid = c.cid + (code - c.lo), mapped = true;
    }
    if (!mapped) cid = 0;
    auto w = cidWidths_.find(cid);
    r.explicitWidth = w != cidWidths_.end();
    r.width = r.explicitWidth ? w->second : defaultWidth_;
    if (face) {
      if (!cidToGid_.empty()) {
        r.gid = cid * 2 + 1 < cidToGid_.size()
                    ? uint8_t(cidToGid_[cid * 2]) << 8 | uint8_t(cidToGid_[cid * 2 + 1])
                    : 0;
      } else if (!cffCidToGid_.empty()) {
        auto g = cffCidToGid_.find(cid);
        r.gid = g == cffCidToGid_.end() ? 0 : g->second;
      } else {
        r.gid = int(cid);
      }
      fromProgram = face->unicodesForGid(r.gid);
    }
  } else {
    if (code < 256) r.name = names_[code];
    if (face) {
      r.gid = simpleGid(code, r.name);
      if (r.name.empty() && program != TrueType) r.name = programGlyphName(r.gid);
      if (r.gid > 0) fromProgram = face->unicodesForGid(r.gid);
    }
    fromName = glyphNameToUnicode(r.name);
    int i = int(code) - firstChar_;
    if (hasWidths_ && i >= 0 && i < int(widths_.size())) {
      r.width = widths_[i];
      r.explicitWidth = true;
    } else if (hasWidths_) {
      r.width = missingWidth_;
    } else if (standard14 || !face) {
      int w = base14Width(name, r.name);
      r.width = w >= 0 ? w : missingWidth_;
      // PDFium has no width for this one, so later letters would be misplaced.
      r.explicitWidth = w >= 0 && r.name != "Euro";
    } else {
      r.width = face->advance(r.gid);
      r.explicitWidth = true;
    }
  }

  auto control = [](char32_t c) { return c < 0x20 || (c >= 0x7F && c < 0xA0); };
  if (std::any_of(fromMap.begin(), fromMap.end(), control)) fromMap.clear();
  r.text = !fromMap.empty() ? fromMap : fromName;
  r.readable = !r.text.empty();
  if (r.text.empty() && !fromProgram.empty()) r.text = std::u32string(1, fromProgram[0]);
  bool blankText = fold(r.text).empty();
  auto check = [&](const std::u32string &other) {
    if (other.empty() || r.text.empty()) return;
    if (sameLetter(other, r.text) || (blankText && fold(other).empty())) {
      r.corroborated = true;
    } else {
      r.conflict = true;
    }
  };
  // Old expert fonts name small capitals in the private-use area.
  const bool priv = fromName.size() == 1 && fromName[0] >= 0xE000 && fromName[0] <= 0xF8FF;
  if (!fromMap.empty() && !priv) check(fromName);
  if (!fromProgram.empty()) {
    bool any = false;
    for (char32_t c : fromProgram) any |= sameLetter(std::u32string(1, c), r.text);
    // Private-use entries say nothing about which letter this is.
    bool speaks = std::any_of(fromProgram.begin(), fromProgram.end(),
                              [](char32_t c) { return c < 0xE000 || c > 0xF8FF; });
    if (any) {
      r.corroborated = true;
    } else if (speaks && !blankText) {
      r.conflict = true;
    }
  }
  return r;
}

const CodeInfo &PdfFont::info(uint32_t code) const {
  auto it = cache_.find(code);
  if (it == cache_.end()) it = cache_.emplace(code, resolve(code)).first;
  return it->second;
}

void PdfFont::indexCodes() const {
  if (indexed_) return;
  byText_.clear();
  std::set<std::pair<uint32_t, int>> codes;
  if (kind == Simple) {
    for (uint32_t c = 0; c < 256; c++) codes.insert({c, 1});
  } else if (kind == Cid) {
    for (auto &t : toUnicode_)
      for (auto &r : codespace_)
        if (t.first >= r.lo && t.first <= r.hi) {
          codes.insert({t.first, r.bytes});
          break;
        }
  }
  for (auto &c : codes) {
    const CodeInfo &i = info(c.first);
    if (!i.text.empty()) byText_[i.text].push_back({c.first, c.second});
  }
  indexed_ = true;
}

std::vector<Code> PdfFont::codesFor(const std::u32string &text) const {
  indexCodes();
  auto it = byText_.find(text);
  return it == byText_.end() ? std::vector<Code>() : it->second;
}

std::vector<std::pair<char32_t, Code>> PdfFont::drawableLetters() const {
  indexCodes();
  std::vector<std::pair<char32_t, Code>> out;
  if (!face) return out;
  for (auto &t : byText_) {
    if (t.first.size() != 1 || isSpace(t.first[0])) continue;
    for (const Code &c : t.second) {
      const CodeInfo &i = info(c.value);
      if (i.conflict || i.gid <= 0 || face->glyphState(i.gid) != Face::Good) continue;
      out.push_back({t.first[0], c});
      break;
    }
  }
  return out;
}

int PdfFont::programGid(char32_t c) const { return face ? face->gidForUnicode(c) : -1; }

}  // namespace qc
