// What fields look like: fonts and sizes as /DA asks for them, text laid out as Acrobat does it, borders, check marks.
//
// The rules for places and sizes were measured on looks that Acrobat wrote. A line is as high as the font's box. Text in
// one line has the middle of that box in the middle of the field; paragraphs start one line below the padding.
#include <algorithm>
#include <cmath>
#include <qpdf/Buffer.hh>

#include "forms.h"
#include "lexer.h"

namespace qc {

// ---- Fonts -----------------------------------------------------------------

static double numberOf(Object o, double fallback = 0) {
  if (!o.isNumber()) return fallback;
  const double v = o.getNumericValue();
  return std::isfinite(v) ? v : fallback;
}

Style styleOf(const Form &form, const FormField &field, const FormWidget &widget) {
  Style s;
  Object da = inheritedFrom(widget.object, "/DA");
  if (!da.isString()) da = inheritedFrom(field.holders[0], "/DA");
  if (!da.isString()) da = get(form.dict, "/DA");
  const std::string text = da.isString() ? da.getStringValue().substr(0, 10000) : "/Helv 0 Tf 0 g";
  Lexer lexer(text);
  std::vector<Token> stack;
  for (Token t = lexer.next(); t.type != Token::End; t = lexer.next()) {
    if (t.type != Token::Word) {
      stack.push_back(t);
      continue;
    }
    const size_t n = stack.size();
    auto color = [&](size_t count) {
      if (n < count) return;
      double v[4] = {};
      s.color.clear();
      for (size_t i = 0; i < count; i++) {
        v[i] = std::clamp(std::isfinite(stack[n - count + i].num) ? stack[n - count + i].num : 0, 0.0, 1.0);
        s.color += formatNumber(v[i], 5) + " ";
      }
      s.color += t.text;
      double rgb[3] = {v[0], count == 1 ? v[0] : v[1], count == 1 ? v[0] : v[2]};
      if (count == 4)
        for (int i = 0; i < 3; i++) rgb[i] = (1 - v[i]) * (1 - v[3]);
      s.rgba = 255;
      for (int i = 0; i < 3; i++) s.rgba |= uint32_t(std::lround(rgb[i] * 255)) << (24 - 8 * i);
    };
    if (t.text == "Tf" && n >= 2 && stack[n - 2].type == Token::Name) {
      s.font = stack[n - 2].text;
      const double size = std::fabs(stack[n - 1].num);
      s.size = size > 0.01 && size < 2000 ? size : 0;
    } else if (t.text == "g") {
      color(1);
    } else if (t.text == "rg") {
      color(3);
    } else if (t.text == "k") {
      color(4);
    }
    stack.clear();
  }
  if (s.color.empty()) s.color = "0 g";
  const Object looks = get(widget.object.getKey("/AP"), "/N");
  for (const Object &resources : {get(form.dict, "/DR"), get(looks, "/Resources"), inheritedFrom(widget.object, "/DR")})
    if (const Object d = s.font.empty() ? Object::newNull() : get(get(resources, "/Font"), s.font); isDict(d)) {
      s.dict = d;
      return s;
    }
  s.dict = Object::newNull();
  return s;
}

std::shared_ptr<PdfFont> loadFont(Object dict, FontCache &fonts) {
  if (!dict.isIndirect()) return PdfFont::load(dict);
  auto &known = fonts[dict.getObjGen()];
  if (!known) known = PdfFont::load(dict);
  return known;
}

// The usual Latin letters, also those that Windows' code page lacks.
static Object latinEncodingObject() {
  return Object::parse("<< /Type /Encoding /BaseEncoding /WinAnsiEncoding /Differences [129 /Lslash 141 /lslash 143 /dotlessi 144 /minus] >>");
}

static Object standardFont(const std::string &name) {
  Object d = Object::parse("<< /Type /Font /Subtype /Type1 >>");
  d.replaceKey("/BaseFont", Object::newName("/" + name));
  if (name != "ZapfDingbats") d.replaceKey("/Encoding", latinEncodingObject());
  return d;
}

Object standInFont(const std::string &resource) {
  static const std::map<std::string, const char *> known = {
      {"/Helv", "Helvetica"}, {"/HeBo", "Helvetica-Bold"}, {"/HeOb", "Helvetica-Oblique"}, {"/HeBO", "Helvetica-BoldOblique"},
      {"/TiRo", "Times-Roman"}, {"/TiBo", "Times-Bold"}, {"/TiIt", "Times-Italic"}, {"/TiBI", "Times-BoldItalic"},
      {"/Cour", "Courier"}, {"/CoBo", "Courier-Bold"}, {"/CoOb", "Courier-Oblique"}, {"/CoBO", "Courier-BoldOblique"}};
  if (auto it = known.find(resource); it != known.end()) return standardFont(it->second);
  auto has = [&](const char *word) { return resource.find(word) != std::string::npos; };
  const bool bold = has("Bold"), slanted = has("Italic") || has("Oblique");
  if (has("Times")) return standardFont(bold ? slanted ? "Times-BoldItalic" : "Times-Bold" : slanted ? "Times-Italic" : "Times-Roman");
  const std::string family = has("Courier") ? "Courier" : "Helvetica";
  return standardFont(family + (bold ? slanted ? "-BoldOblique" : "-Bold" : slanted ? "-Oblique" : ""));
}

Metrics metricsOf(const PdfFont &f) {
  Metrics m;
  auto sane = [&](double up, double down) {
    if (down > 0) down = -down;  // a common mistake
    if (!(up >= 0.4 && up <= 1.6 && down <= -0.05 && down >= -0.8)) return false;
    m.up = up, m.down = down;
    return true;
  };
  Object holder = f.dict;
  if (f.kind == PdfFont::Cid) {
    const Object kids = get(f.dict, "/DescendantFonts");
    if (isArray(kids) && kids.getArrayNItems() > 0) holder = kids.getArrayItem(0);
  }
  const Object d = get(holder, "/FontDescriptor"), box = get(d, "/FontBBox");
  if (sane(numberOf(get(d, "/Ascent")) / 1000, numberOf(get(d, "/Descent")) / 1000)) return m;
  if (isArray(box) && box.getArrayNItems() == 4 && sane(numberOf(box.getArrayItem(3)) / 1000, numberOf(box.getArrayItem(1)) / 1000)) return m;
  if (f.face) {
    const double em = f.face->ft()->units_per_EM;
    sane(f.face->ft()->ascender / em, f.face->ft()->descender / em);
    return m;
  }
  const bool bold = f.name.find("Bold") != std::string::npos;
  if (f.name.find("Times") != std::string::npos) m = {bold ? 0.936 : 0.899, -0.217};
  else if (f.name.find("Courier") != std::string::npos) m = {0.8595, -0.1955};
  else if (bold) m = {0.983, -0.207};
  return m;
}

Writer::Writer(std::shared_ptr<PdfFont> f, bool standIn, std::vector<std::shared_ptr<PdfFont>> others, const SuppliedFonts &supplied,
               int matchFont, View &view)
    : font(std::move(f)), metrics(metricsOf(*font)), isStandIn(standIn), view_(view), others_(std::move(others)) {
  std::vector<PdfFont *> siblings;
  for (auto &o : others_) siblings.push_back(o.get());
  finder_ = std::make_unique<LetterFinder>(*font, siblings, supplied, matchFont, view);
  if (font->embedded() || !font->standard14 || font->kind != PdfFont::Simple) return;
  const Object base = font->dict.getKey("/BaseFont");
  Object twin = standardFont("Helvetica");
  if (base.isName()) twin.replaceKey("/BaseFont", base);
  latin_ = PdfFont::load(twin);
  latinFinder_ = std::make_unique<LetterFinder>(*latin_, std::vector<PdfFont *>(), SuppliedFonts(), -1, view);
}

const FormLetter &Writer::letter(char32_t c) {
  auto [it, isNew] = letters_.try_emplace(c);
  FormLetter &l = it->second;
  if (!isNew) return l;
  auto fresh = [&] {
    l.fresh = NewLetter();
    l.fresh.text = std::u32string(1, c);
  };
  // Readers have this letter, but some don't know how wide it is.
  auto euro = [&](const std::shared_ptr<PdfFont> &f) {
    if (c != U'\u20AC' || !f || f->embedded() || !f->standard14) return false;
    for (const Code &code : f->codesFor(l.fresh.text)) {
      if (f->info(code.value).name != "Euro") continue;
      const bool times = f->name.find("Times") != std::string::npos, courier = f->name.find("Courier") != std::string::npos;
      l.fresh.source = NewLetter::Encoded;
      l.fresh.code = code;
      l.fresh.width = f->info(code.value).explicitWidth || f->info(code.value).width > 0 ? f->info(code.value).width : times ? 500 : courier ? 600 : 556;
      l.font = f.get();
      l.loose = true;
      l.report = {l.fresh.text, QC_STEP_ORIGINAL, false, f->name, "the font isn't in the file; each viewer supplies it"};
      return true;
    }
    return false;
  };
  fresh();
  l.font = font.get();
  // Pictures under the codes of letters.
  auto pictures = [&] {
    if (font->embedded() || font->kind != PdfFont::Simple) return false;
    for (const char *word : {"ingding", "ebding", "ingbat", "Symbol"})
      if (font->name.find(word) != std::string::npos) return true;
    return !font->dict.hasKey("/Encoding") && !font->standard14 && int(numberOf(get(font->dict.getKey("/FontDescriptor"), "/Flags"))) & 4;
  };
  if (pictures()) {
    const std::string name = font->name;
    l.report = {l.fresh.text, QC_STEP_REFUSED, false, name, "The font of this field holds signs instead of letters, and it isn't in the file."};
    return l;
  }
  l.found = euro(font) || euro(latin_);
  if (!l.found && latinFinder_ && c != U' ') {
    // Codes of the font's own encoding first, then the same font with the common one, before any other font.
    LetterFinder own(*font, {}, {}, -1, view_);
    l.found = own.find(l.fresh, l.report);
    if (!l.found) {
      const PlanLetter why = l.report;
      fresh();
      if (latinFinder_->find(l.fresh, l.report)) {
        l.found = true;
        l.font = latin_.get();
      } else {
        fresh();
        l.report = why;
      }
    }
  }
  if (!l.found) l.found = finder_->find(l.fresh, l.report);
  if (l.found && l.fresh.sibling) l.font = l.fresh.sibling;
  if (l.found && isStandIn && l.report.step == QC_STEP_ORIGINAL)
    l.report.detail = "the form doesn't contain the font it asks for, so " + font->name + " stands in for it; each viewer supplies it";
  if (!l.found || !(l.fresh.width > 0)) l.fresh.width = isSpace(c) ? 278 : 500;
  return l;
}

double Writer::width(char32_t c) { return letter(c).fresh.width / 1000; }

std::vector<Candidate> Writer::candidates(const std::set<std::u32string> &missing) { return finder_->candidates(missing); }

// ---- Layout ----------------------------------------------------------------

FieldBox frameOf(const FormWidget &w) {
  FieldBox f;
  f.w = w.box.x1 - w.box.x0, f.h = w.box.y1 - w.box.y0;
  if (w.turn % 180 != 0) std::swap(f.w, f.h);
  const Object bs = w.object.getKey("/BS"), border = w.object.getKey("/Border");
  double width = 1;
  if (isDict(bs)) width = numberOf(bs.getKey("/W"), 1);
  else if (isArray(border) && border.getArrayNItems() >= 3) width = numberOf(border.getArrayItem(2), 1);
  const Object style = get(bs, "/S");
  f.border = std::max(1.0, std::fabs(width)) * (style.isNameAndEquals("/B") || style.isNameAndEquals("/I") ? 2 : 1);
  // So wide a border would leave no room for text.
  f.border = std::min(f.border, std::max(0.0, std::min(f.w, f.h) / 4));
  return f;
}

namespace {

constexpr double kLeastAutomatic = 4, kUsualAutomatic = 12;
constexpr size_t kMostRows = 5000;

bool isIdeograph(char32_t c) {
  return (c >= 0x2E80 && c <= 0x9FFF) || (c >= 0xAC00 && c <= 0xD7A3) || (c >= 0xF900 && c <= 0xFAFF) || (c >= 0xFF00 && c <= 0xFFEF) ||
         (c >= 0x20000 && c < 0x40000);
}
// Signs that don't begin a line.
bool canStart(char32_t c) {
  return std::u32string(U"\u3001\u3002\u300D\u300F\u3011\uFF09\uFF0C\uFF0E\uFF01\uFF1F\u30FC)]}.,!?:;").find(c) == std::u32string::npos;
}

// Where lines start and end, for a width in em. Spaces at the end of a line stay there and may stick out.
std::vector<std::pair<size_t, size_t>> wrap(const std::u32string &text, double room, const Widths &width) {
  std::vector<std::pair<size_t, size_t>> lines;
  size_t start = 0, split = 0;  // split: where the next line could start
  double used = 0;
  for (size_t i = 0; i < text.size(); i++) {
    const char32_t c = text[i];
    if (c == U'\n') {
      lines.push_back({start, i});
      start = split = i + 1;
      used = 0;
      continue;
    }
    if (i > start && canStart(c) && (isIdeograph(c) || isIdeograph(text[i - 1])) && !isSpace(c)) split = i;
    used += width(c);
    if (isSpace(c)) {
      split = i + 1;
    } else if (used > room + 1e-9 && i > start) {
      const size_t at = split > start ? split : i;
      lines.push_back({start, at});
      start = split = at;
      used = 0;
      for (size_t k = at; k <= i; k++) used += width(text[k]);
    }
  }
  lines.push_back({start, text.size()});
  return lines;
}

double lengthOf(const std::u32string &text, size_t from, size_t to, const Widths &width) {
  while (to > from && isSpace(text[to - 1])) to--;
  double sum = 0;
  for (size_t i = from; i < to; i++) sum += width(text[i]);
  return sum;
}

double aligned(int align, double room, double length) {
  return align == 0 || length > room ? 0 : align == 1 ? (room - length) / 2 : room - length;
}

}  // namespace

double fittingSize(const FormField &field, const FieldBox &f, const std::u32string &text, const Metrics &m, const Widths &width) {
  const double room = std::max(0.1, f.w - 4 * f.border), high = f.h - 3 * f.border;
  if (field.type == QC_FIELD_LIST) return kUsualAutomatic;
  if (field.flags & QC_FIELD_MULTILINE) {
    auto fits = [&](double size) {
      const size_t lines = wrap(text, room / size, width).size();
      return (double(lines) * m.line() - (lines > 1 ? m.down : 0)) * size <= (lines > 1 ? f.h - 4 * f.border : high) + 1e-6;
    };
    if (fits(kUsualAutomatic)) return kUsualAutomatic;
    double least = kLeastAutomatic, most = kUsualAutomatic;
    while (most - least > 1.0 / 64) (fits((least + most) / 2) ? least : most) = (least + most) / 2;
    return least;
  }
  double size = high / m.line();
  if (field.flags & QC_FIELD_COMB) {
    double widest = 0;
    for (char32_t c : text) widest = std::max(widest, width(c));
    if (widest > 0) size = std::min(size, f.w / std::max(1, field.maxLength) / widest);
  } else if (const double length = lengthOf(text, 0, text.size(), width); length > 0) {
    size = std::min(size, room / length);
  }
  return std::clamp(size, kLeastAutomatic, 300.0);
}

Layout layOut(const FormField &field, const FieldBox &f, double size, const std::u32string &text, const std::vector<int> &selected, int top,
              Writer &writer) {
  Layout out;
  const Widths width = [&](char32_t c) { return writer.width(c); };
  const Metrics &m = writer.metrics;
  if (size <= 0) size = std::floor(fittingSize(field, f, text, m, width) * 1000) / 1000;
  out.size = size;
  const double pad = 2 * f.border, room = std::max(0.0, f.w - 2 * pad);
  auto line = [&](const std::u32string &t, size_t from, size_t to, double y) {
    const double length = lengthOf(t, from, to, width) * size;
    double x = pad + aligned(field.align, room, length);
    for (size_t i = from; i < to; i++) {
      out.letters.push_back({&writer.letter(t[i]), x, y});
      x += width(t[i]) * size;
    }
    return length <= room + 0.01;
  };

  if (field.type == QC_FIELD_LIST) {
    const auto &options = *field.options;
    const double step = m.line() * size, first = f.h - f.border - m.up * size;
    const int count = int(options.size()), whole = std::max(1, int((f.h - 2 * f.border) / step));
    top = std::clamp(top, 0, std::max(0, count - 1));
    if (!selected.empty() && (selected[0] < top || selected[0] >= top + whole)) top = std::max(0, std::min(selected[0], count - whole));
    out.top = top;
    for (int i = top; i < count && size_t(i - top) < kMostRows; i++) {
      const double y = first - (i - top) * step;
      if (y + m.up * size <= f.border + 0.1 * size) break;
      if (std::binary_search(selected.begin(), selected.end(), i)) out.marked.push_back({f.border, y + m.down * size, f.w - f.border, y + m.up * size});
      std::u32string shown;
      fromUtf8(options[i].shown, shown);
      for (auto &c : shown)
        if (c == U'\n' || c == U'\t') c = U' ';
      line(shown, 0, shown.size(), y);
    }
    return out;
  }
  if (text.empty()) return out;
  if (field.flags & QC_FIELD_COMB) {
    const double cell = f.w / std::max(1, field.maxLength), y = f.h / 2 - (m.up + m.down) / 2 * size;
    const int spare = std::max(0, field.maxLength - int(text.size())), skip = field.align == 0 ? 0 : field.align == 1 ? spare / 2 : spare;
    for (size_t i = 0; i < text.size(); i++) out.letters.push_back({&writer.letter(text[i]), (double(i) + skip + 0.5) * cell - width(text[i]) * size / 2, y});
    out.tooLong = text.size() > size_t(field.maxLength);
    return out;
  }
  if (field.flags & QC_FIELD_MULTILINE) {
    const auto lines = wrap(text, room / size, width);
    const double step = m.line() * size, height = step * double(lines.size());
    double y = f.h - pad - step;
    // Where that leaves no room below, the text moves up as far as it can.
    if (const double below = y - step * double(lines.size() - 1) + m.down * size; below < f.border) y += std::max(0.0, std::min(pad - below, f.h - f.border - m.up * size - y));
    for (auto &l : lines) {
      out.tooLong |= !line(text, l.first, l.second, y);
      y -= step;
    }
    out.tooLong |= height > f.h - 2 * f.border + 0.01;
    return out;
  }
  double y = f.h / 2 - (m.up + m.down) / 2 * size;
  const double capital = 0.72 * size;
  if (capital > f.h - 2 * f.border) y = f.border - m.down * size, out.isCut = true;
  out.tooLong |= !line(text, 0, text.size(), y);
  return out;
}

// ---- Background and border -------------------------------------------------

namespace {

std::string numbers(std::initializer_list<double> values) {
  std::string s;
  for (double v : values) s += formatNumber(v, 4) + " ";
  return s;
}

// Operators for a colour of /MK; empty if it has none.
std::string colorOf(Object list, bool stroke) {
  const int n = isArray(list) ? list.getArrayNItems() : 0;
  if (n != 1 && n != 3 && n != 4) return "";
  std::string s;
  for (int i = 0; i < n; i++) s += formatNumber(std::clamp(numberOf(list.getArrayItem(i)), 0.0, 1.0), 5) + " ";
  return s + (n == 1 ? stroke ? "G" : "g" : n == 3 ? stroke ? "RG" : "rg" : stroke ? "K" : "k") + "\n";
}

std::string circle(double x, double y, double r) {
  const double k = 0.5523 * r;
  return numbers({x + r, y}) + "m " + numbers({x + r, y + k, x + k, y + r, x, y + r}) + "c " + numbers({x - k, y + r, x - r, y + k, x - r, y}) +
         "c " + numbers({x - r, y - k, x - k, y - r, x, y - r}) + "c " + numbers({x + k, y - r, x + r, y - k, x + r, y}) + "c h ";
}

// The drawing around the text of an existing look, if it consists of plain shapes only. Nothing that could hold old text
// or change how the new one is drawn is taken over.
std::optional<Decor> keptDecor(const std::string &data) {
  static const std::set<std::string> plain = {"m", "l", "c", "v", "y", "h", "re", "S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "n", "W", "W*",
                                              "g", "G", "rg", "RG", "k", "K", "w", "J", "j", "M", "d", "i", "cm", "q", "Q"};
  if (data.size() > 200000) return {};
  Lexer lexer(data);
  Decor out;
  std::vector<Token> operands;
  int depth = 0, marks = 0;
  size_t outer = 0;
  enum { Before, Inside, After } at = Before;
  size_t from = 0;
  for (Token t = lexer.next(); t.type != Token::End; t = lexer.next()) {
    if (t.type != Token::Word) {
      operands.push_back(t);
      continue;
    }
    const size_t begin = operands.empty() ? t.begin : operands[0].begin;
    if (at == Inside) {
      if (t.text == "ID" && !lexer.skipInlineImage()) return {};
      if (t.text == "BMC" || t.text == "BDC") marks++;
      if (t.text == "EMC" && marks-- == 0) at = After, from = t.end;
    } else if (at == Before && t.text == "BMC" && operands.size() == 1 && operands[0].text == "/Tx") {
      if (depth != 0) return {};
      out.before = data.substr(0, begin);
      at = Inside;
      marks = 0;
    } else if (at == Before && t.text == "BT") {
      // Text without the usual mark. What was drawn before it is the background.
      out.before = data.substr(0, depth > 0 ? outer : begin);
      return out;
    } else {
      if (!plain.count(t.text) || (depth == 0 && (t.text == "cm" || t.text == "W" || t.text == "W*"))) return {};
      if (t.text == "q" && depth++ == 0) outer = begin;
      if (t.text == "Q" && --depth < 0) return {};
    }
    operands.clear();
  }
  if (depth != 0 || at == Inside) return {};
  (at == After ? out.after : out.before) = data.substr(from);
  return out;
}

bool isNear(double a, double b) { return std::fabs(a - b) < 0.02; }

Matrix turnOf(const FormWidget &w, const FieldBox &f) {
  switch (w.turn) {
    case 90: return {0, 1, -1, 0, f.h, 0};
    case 180: return {-1, 0, 0, -1, f.w, f.h};
    case 270: return {0, -1, 1, 0, 0, f.w};
    default: return {};
  }
}

}  // namespace

static std::string borderAndBackground(const FormField &field, const FormWidget &w, const FieldBox &f, bool round) {
  const Object mk = w.object.getKey("/MK"), bs = w.object.getKey("/BS"), border = w.object.getKey("/Border"), style = get(bs, "/S");
  const std::string fill = colorOf(get(mk, "/BG"), false), line = colorOf(get(mk, "/BC"), true);
  double width = isDict(bs) ? numberOf(bs.getKey("/W"), 1) : isArray(border) && border.getArrayNItems() >= 3 ? numberOf(border.getArrayItem(2), 1) : 1;
  width = std::clamp(width, 0.0, std::min(f.w, f.h) / 2);
  const double r = std::min(f.w, f.h) / 2, half = width / 2;
  std::string s;
  if (!fill.empty()) s += fill + (round ? circle(f.w / 2, f.h / 2, r) : numbers({0, 0, f.w, f.h}) + "re ") + "f\n";
  if (width <= 0) return s;
  const bool bevel = style.isNameAndEquals("/B"), inset = style.isNameAndEquals("/I");
  if ((bevel || inset) && !round) {
    const double a = width, b = 2 * width;
    s += (bevel ? "1 g " : "0.5 g ") + numbers({a, a}) + "m " + numbers({a, f.h - a}) + "l " + numbers({f.w - a, f.h - a}) + "l " +
         numbers({f.w - b, f.h - b}) + "l " + numbers({b, f.h - b}) + "l " + numbers({b, b}) + "l f\n";
    s += (bevel ? "0.75293 g " : "0.75 g ") + numbers({f.w - a, f.h - a}) + "m " + numbers({f.w - a, a}) + "l " + numbers({a, a}) + "l " +
         numbers({b, b}) + "l " + numbers({f.w - b, b}) + "l " + numbers({f.w - b, f.h - b}) + "l f\n";
  }
  if (line.empty()) return s;
  s += line + numbers({width}) + "w\n";
  if (style.isNameAndEquals("/D")) {
    std::string dash;
    for (auto &d : listOf(get(bs, "/D")))
      if (dash.size() < 100) dash += formatNumber(std::clamp(numberOf(d), 0.0, 1000.0), 3) + " ";
    if (dash.find_first_of("123456789") == std::string::npos) dash = "3";
    s += "[" + dash + "] 0 d\n";
  }
  if (round) return s + circle(f.w / 2, f.h / 2, r - half) + "S\n";
  if (style.isNameAndEquals("/U")) return s + numbers({0, half}) + "m " + numbers({f.w, half}) + "l S\n";
  s += numbers({half, half, f.w - width, f.h - width}) + "re S\n";
  if (field.flags & QC_FIELD_COMB && field.maxLength <= 1000)
    for (int i = 1; i < field.maxLength; i++) {
      const double x = f.w * i / field.maxLength;
      s += numbers({x, half}) + "m " + numbers({x, f.h - half}) + "l S\n";
    }
  return s;
}

Decor decorOf(const FormField &field, const FormWidget &w, const FieldBox &f, bool anew) {
  Object look = get(w.object.getKey("/AP"), "/N");
  const Object mk = w.object.getKey("/MK");
  const bool described = !colorOf(get(mk, "/BG"), false).empty() || !colorOf(get(mk, "/BC"), true).empty();
  if (look.isStream() && !(anew && described)) {
    const Object box = get(look, "/BBox"), matrix = get(look, "/Matrix");
    bool fits = isArray(box) && box.getArrayNItems() == 4;
    if (fits) {
      const double want[4] = {0, 0, f.w, f.h};
      for (int i = 0; i < 4; i++) fits &= isNear(numberOf(box.getArrayItem(i), 1e9), want[i]);
    }
    const Matrix t = turnOf(w, f);
    const double want[6] = {t.a, t.b, t.c, t.d, t.e, t.f};
    for (int i = 0; i < 6 && fits; i++) {
      const double is = isArray(matrix) && matrix.getArrayNItems() == 6 ? numberOf(matrix.getArrayItem(i)) : i == 0 || i == 3 ? 1 : 0;
      fits = isNear(is, want[i]) || (i > 3 && w.turn == 0);
    }
    if (fits) try {
        const auto data = look.getStreamData(qpdf_dl_generalized);
        const std::string text(reinterpret_cast<const char *>(data->getBuffer()), data->getSize());
        auto kept = keptDecor(text);
        if (kept && (!described || kept->before.find_first_not_of(" \r\n\t") != std::string::npos || !kept->after.empty())) return *kept;
      } catch (std::bad_alloc &) {
        throw;
      } catch (std::exception &) {
      }
  }
  return {borderAndBackground(field, w, f, false), ""};
}

Object newLook(QPDF &pdf, const FormWidget &w, const FieldBox &f, const std::string &content, Object resources) {
  Object s = newStream(pdf, content), d = s.getDict();
  auto list = [](std::initializer_list<double> values) {
    Object a = Object::newArray();
    for (double v : values) a.appendItem(Object::newReal(formatNumber(v, 4)));
    return a;
  };
  d.replaceKey("/Type", Object::newName("/XObject"));
  d.replaceKey("/Subtype", Object::newName("/Form"));
  d.replaceKey("/BBox", list({0, 0, f.w, f.h}));
  if (w.turn) {
    const Matrix m = turnOf(w, f);
    d.replaceKey("/Matrix", list({m.a, m.b, m.c, m.d, m.e, m.f}));
  }
  d.replaceKey("/Resources", resources);
  return s;
}

Object buttonLook(QPDF &pdf, const Form &form, const FormField &field, const FormWidget &w, bool on, std::string *blank) {
  const FieldBox f = frameOf(w);
  const Object mk = w.object.getKey("/MK"), caption = get(mk, "/CA");
  std::string sign = caption.isString() ? caption.getStringValue() : "";
  // Width and box of the signs that Acrobat offers, from the metrics of ZapfDingbats.
  struct Sign {
    char code;
    double width, low, high;
  };
  static const Sign signs[] = {{'4', .846, -.014, .705}, {'8', .761, 0, .692},      {'H', .816, -.014, .705},
                               {'l', .791, -.014, .708}, {'n', .761, 0, .691}, {'u', .788, -.014, .705}};
  const Sign *use = &signs[field.type == QC_FIELD_RADIO ? 3 : 0];
  for (auto &s : signs)
    if (sign.size() == 1 && sign[0] == s.code) use = &s;
  const bool round = field.type == QC_FIELD_RADIO && use->code == 'l';
  std::string content = "q\n" + borderAndBackground(field, w, f, round) + "Q\n";
  if (blank) *blank = content;
  Object resources = Object::newDictionary();
  if (on) {
    Style style = styleOf(form, field, w);
    const double high = f.h - 4 * f.border, wide = f.w - 4 * f.border;
    double size = style.size > 0 ? style.size : std::max(4.0, std::min(high / 0.963, wide / use->width));
    size = std::min(size, std::max(1.0, std::min(f.h / 0.75, f.w / use->width)));
    // The middle of the sign, where Acrobat takes the middle of the font's box, which is 0.01 em away.
    const double x = (f.w - use->width * size) / 2, y = f.h / 2 - (use->low + use->high) / 2 * size;
    content += "q\n" + numbers({f.border, f.border, f.w - 2 * f.border, f.h - 2 * f.border}) + "re W n\n" + style.color + "\nBT\n/ZaDb " +
               formatNumber(size, 3) + " Tf\n" + numbers({x, y}) + "Td (" + use->code + ") Tj\nET\nQ\n";
    Object fonts = Object::newDictionary();
    Object font = get(get(get(form.dict, "/DR"), "/Font"), "/ZaDb");
    const Object base = get(font, "/BaseFont");
    if (!font.isIndirect() || !base.isNameAndEquals("/ZapfDingbats") || font.hasKey("/Encoding"))
      font = pdf.makeIndirectObject(standardFont("ZapfDingbats"));
    fonts.replaceKey("/ZaDb", font);
    resources.replaceKey("/Font", fonts);
  }
  return newLook(pdf, w, f, content, resources);
}

}  // namespace qc
