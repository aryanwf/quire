#include "password.h"

#include <harfbuzz/hb.h>

#include <algorithm>
#include <qpdf/QUtil.hh>

#include "util.h"

namespace qc {

void wipe(void *p, size_t n) {
  volatile unsigned char *b = static_cast<volatile unsigned char *>(p);
  while (n--) *b++ = 0;
}

namespace {

using Letters = Secret<char32_t>;

// One letter can become at most this many when taken apart.
constexpr size_t kMaxParts = 6;

void decompose(char32_t c, Letters &out) {
  hb_codepoint_t a, b;
  if (hb_unicode_decompose(hb_unicode_funcs_get_default(), c, &a, &b)) {
    decompose(a, out);
    if (b) decompose(b, out);
  } else {
    out.add(c);
  }
}

// Unicode normalisation form C.
void composeInto(const Letters &in, Letters &out) {
  auto *uf = hb_unicode_funcs_get_default();
  Letters parts(in.text().size() * kMaxParts);
  for (char32_t c : in.text()) decompose(c, parts);
  auto &p = parts.text();
  auto rank = [&](char32_t c) { return int(hb_unicode_combining_class(uf, c)); };
  for (size_t i = 0; i < p.size();) {
    size_t j = i;
    while (j < p.size() && rank(p[j])) j++;
    // An insertion sort, because std::stable_sort may allocate a buffer.
    for (size_t a = i; a < j; a++)
      for (size_t b = a; b > i && rank(p[b - 1]) > rank(p[b]); b--) std::swap(p[b - 1], p[b]);
    i = j + 1;
  }
  auto &o = out.text();
  size_t starter = 0;
  bool hasStarter = false;
  int last = 0;
  for (char32_t c : p) {
    int r = rank(c);
    hb_codepoint_t joined;
    bool adjacent = hasStarter && starter + 1 == o.size();
    if (hasStarter && (adjacent || (last != 0 && last < r)) && hb_unicode_compose(uf, o[starter], c, &joined)) {
      o[starter] = joined;
      continue;
    }
    if (r == 0) starter = o.size(), hasStarter = true;
    last = r;
    out.add(c);
  }
}

// The mappings of SASLprep (RFC 4013) that a phone keyboard can trigger:
// spaces, invisible characters and the common compatibility forms.
void prepareInto(const Letters &in, Letters &out) {
  static const struct {
    char32_t from;
    const char32_t *to;
  } kCompat[] = {{0xAA, U"a"},      {0xB2, U"2"},       {0xB3, U"3"},      {0xB5, U"\u03BC"},  {0xB9, U"1"},
                 {0xBA, U"o"},      {0xBC, U"1\u20444"}, {0xBD, U"1\u20442"}, {0xBE, U"3\u20444"}, {0x2026, U"..."},
                 {0x2122, U"TM"},   {0x2126, U"\u03A9"}, {0xFB00, U"ff"},   {0xFB01, U"fi"},    {0xFB02, U"fl"},
                 {0xFB03, U"ffi"},  {0xFB04, U"ffl"},   {0xFB05, U"st"},   {0xFB06, U"st"}};
  Letters mapped(in.text().size() * 3);
  for (char32_t c : in.text()) {
    if (c == 0xA0 || c == 0x1680 || (c >= 0x2000 && c <= 0x200A) || c == 0x202F || c == 0x205F || c == 0x3000) {
      mapped.add(U' ');
    } else if (c == 0xAD || c == 0x34F || c == 0x1806 || (c >= 0x180B && c <= 0x180D) || (c >= 0x200B && c <= 0x200D) ||
               c == 0x2060 || (c >= 0xFE00 && c <= 0xFE0F) || c == 0xFEFF) {
      continue;
    } else if (c >= 0xFF01 && c <= 0xFF5E) {
      mapped.add(c - 0xFF01 + U'!');
    } else {
      auto *m = std::find_if(std::begin(kCompat), std::end(kCompat), [&](auto &k) { return k.from == c; });
      if (m == std::end(kCompat)) mapped.add(c);
      else
        for (const char32_t *t = m->to; *t; t++) mapped.add(*t);
    }
  }
  composeInto(mapped, out);
}

bool decodeUtf8(const std::string &s, Letters &out) {
  for (size_t i = 0; i < s.size();) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    size_t n = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 0;
    if (!n || i + n > s.size()) return false;
    std::u32string one;
    if (!fromUtf8(s.substr(i, n), one)) return false;
    out.add(one);
    i += n;
  }
  return true;
}

}  // namespace

std::vector<std::unique_ptr<Password>> passwordForms(const Password &given, int revision) {
  std::vector<std::unique_ptr<Password>> forms;
  // Only this many bytes count, in every program.
  const size_t limit = revision >= 5 ? 127 : 32;
  auto keep = [&](std::unique_ptr<Password> p) {
    auto &t = p->text();
    if (t.size() > limit) {
      wipe(&t[limit], t.size() - limit);
      t.resize(limit);
    }
    for (auto &f : forms)
      if (f->text() == t) return;
    forms.push_back(std::move(p));
  };
  auto copy = [](const std::string &s) {
    auto p = std::make_unique<Password>(s.size());
    p->add(s);
    return p;
  };
  auto utf8 = [](const Letters &l) {
    auto p = std::make_unique<Password>(l.text().size() * 4);
    for (char32_t c : l.text()) p->add(toUtf8(c));
    return p;
  };

  Letters typed(given.text().size());
  if (!decodeUtf8(given.text(), typed)) {
    keep(copy(given.text()));
    return forms;
  }
  Letters composed(typed.text().size() * kMaxParts), prepared(typed.text().size() * 3 * kMaxParts);
  composeInto(typed, composed);
  prepareInto(typed, prepared);

  auto unicode = [&] {
    keep(copy(given.text()));
    keep(utf8(composed));
    keep(utf8(prepared));
  };
  auto oneByte = [&] {
    using Encoder = bool (*)(const std::string &, std::string &, char);
    for (Encoder encode : {Encoder(QUtil::utf8_to_pdf_doc), Encoder(QUtil::utf8_to_win_ansi),
                           Encoder(QUtil::utf8_to_mac_roman)}) {
      auto p = std::make_unique<Password>(composed.text().size());
      bool ok = true;
      // One letter at a time, so no buffer elsewhere ever holds the password.
      for (char32_t c : composed.text()) {
        std::string byte;
        if (!(ok = encode(toUtf8(c), byte, '?') && byte.size() == 1)) break;
        p->add(byte);
      }
      if (ok) keep(std::move(p));
    }
  };
  if (revision >= 5) unicode(), oneByte();
  else oneByte(), unicode();
  return forms;
}

}  // namespace qc
