#include "util.h"

#include <cstdio>
#include <cstring>
#include <unordered_map>

namespace qc {

#include "glyph_names.inc"

std::string toUtf8(char32_t c) {
  std::string o;
  if (c < 0x80) {
    o += char(c);
  } else if (c < 0x800) {
    o += char(0xC0 | c >> 6);
    o += char(0x80 | (c & 63));
  } else if (c < 0x10000) {
    o += char(0xE0 | c >> 12);
    o += char(0x80 | (c >> 6 & 63));
    o += char(0x80 | (c & 63));
  } else {
    o += char(0xF0 | c >> 18);
    o += char(0x80 | (c >> 12 & 63));
    o += char(0x80 | (c >> 6 & 63));
    o += char(0x80 | (c & 63));
  }
  return o;
}

std::string toUtf8(const std::u32string &s) {
  std::string o;
  for (char32_t c : s) o += toUtf8(c);
  return o;
}

bool fromUtf8(const std::string &s, std::u32string &out) {
  out.clear();
  for (size_t i = 0; i < s.size();) {
    unsigned char c = s[i];
    int n = c < 0x80 ? 0 : (c >> 5) == 6 ? 1 : (c >> 4) == 14 ? 2 : (c >> 3) == 30 ? 3 : -1;
    if (n < 0 || i + n >= s.size()) return false;
    char32_t v = n == 0 ? c : c & (0x3F >> n);
    for (int k = 1; k <= n; k++) {
      unsigned char d = s[i + k];
      if ((d >> 6) != 2) return false;
      v = v << 6 | (d & 63);
    }
    static const char32_t least[] = {0, 0x80, 0x800, 0x10000};
    if (v < least[n] || v > 0x10FFFF || (v >= 0xD800 && v < 0xE000)) return false;
    out += v;
    i += n + 1;
  }
  return true;
}

bool isSpace(char32_t c) {
  return c == 0x20 || c == 0xA0 || (c >= 0x2000 && c <= 0x200B) || c == 0x202F || c == 0x3000 ||
         c == '\t' || c == '\r' || c == '\n';
}

bool isComplexScript(char32_t c) {
  return (c >= 0x0300 && c <= 0x036F) || (c >= 0x0483 && c <= 0x0489) ||
         (c >= 0x0590 && c <= 0x109F) || (c >= 0x1100 && c <= 0x11FF) ||
         (c >= 0x1700 && c <= 0x18AF) || (c >= 0x1900 && c <= 0x1CFF) ||
         (c >= 0x1DC0 && c <= 0x1DFF) || (c >= 0x200C && c <= 0x200F) ||
         (c >= 0x202A && c <= 0x202E) || (c >= 0x2060 && c <= 0x206F) ||
         (c >= 0x20D0 && c <= 0x20FF) || (c >= 0xA800 && c <= 0xABFF) ||
         (c >= 0xFB1D && c <= 0xFDFF) || (c >= 0xFE00 && c <= 0xFE0F) ||
         (c >= 0xFE20 && c <= 0xFE2F) || (c >= 0xFE70 && c <= 0xFEFF) ||
         (c >= 0x10800 && c <= 0x11FFF) || (c >= 0x1E800 && c <= 0x1EFFF) || (c >= 0x1F000 && c < 0x20000);
}

std::u32string fold(const std::u32string &s) {
  std::u32string o;
  for (char32_t c : s) {
    if (isSpace(c) || c == 0) continue;
    switch (c) {
      case 0xFB00: o += U"ff"; break;
      case 0xFB01: o += U"fi"; break;
      case 0xFB02: o += U"fl"; break;
      case 0xFB03: o += U"ffi"; break;
      case 0xFB04: o += U"ffl"; break;
      case 0xFB05: case 0xFB06: o += U"st"; break;
      case 0x02: case 0xAD: case 0x2010: case 0x2011: case 0xFFFE: o += U'-'; break;
      case 0xB5: o += char32_t(0x3BC); break;
      case 0x2126: o += char32_t(0x3A9); break;
      case 0x2206: o += char32_t(0x394); break;
      default: o += c;
    }
  }
  return o;
}

bool sameLetter(const std::u32string &a, const std::u32string &b) { return fold(a) == fold(b); }

static std::u32string parseHex(const char *p) {
  std::u32string o;
  while (*p) {
    char *end;
    o += char32_t(strtoul(p, &end, 16));
    p = *end == ' ' ? end + 1 : end;
  }
  return o;
}

std::u32string glyphNameToUnicode(const std::string &full) {
  static const auto *map = [] {
    auto *m = new std::unordered_map<std::string, const char *>;
    for (auto &g : kGlyphList) m->emplace(g.name, g.utf16);
    return m;
  }();
  std::string name = full.substr(0, full.find('.'));
  if (name.empty()) return {};
  std::u32string out;
  for (size_t i = 0; i <= name.size();) {
    size_t j = name.find('_', i);
    if (j == std::string::npos) j = name.size();
    std::string part = name.substr(i, j - i);
    i = j + 1;
    auto it = map->find(part);
    auto allHex = [](const std::string &h) {
      return !h.empty() && h.find_first_not_of("0123456789ABCDEF") == std::string::npos;
    };
    if (it != map->end()) {
      out += parseHex(it->second);
    } else if (part.size() >= 7 && part.compare(0, 3, "uni") == 0 && (part.size() - 3) % 4 == 0 &&
               allHex(part.substr(3))) {
      for (size_t k = 3; k < part.size(); k += 4)
        out += char32_t(strtoul(part.substr(k, 4).c_str(), nullptr, 16));
    } else if (part.size() >= 5 && part.size() <= 7 && part[0] == 'u' && allHex(part.substr(1))) {
      out += char32_t(strtoul(part.c_str() + 1, nullptr, 16));
    } else {
      return {};
    }
  }
  return out;
}

const char *const *latinEncoding(const std::string &n) {
  if (n == "/WinAnsiEncoding") return kWinAnsi;
  if (n == "/MacRomanEncoding") return kMacRoman;
  if (n == "/StandardEncoding") return kStandard;
  return nullptr;
}

std::string formatNumber(double v, int decimals) {
  char buf[64];
  snprintf(buf, sizeof buf, "%.*f", decimals, v);
  std::string s = buf;
  if (s.find('.') != std::string::npos) {
    while (s.back() == '0') s.pop_back();
    if (s.back() == '.') s.pop_back();
  }
  return s == "-0" ? "0" : s;
}

std::string stripSubsetPrefix(const std::string &n) {
  if (n.size() > 7 && n[6] == '+' &&
      std::all_of(n.begin(), n.begin() + 6, [](char c) { return c >= 'A' && c <= 'Z'; }))
    return n.substr(7);
  return n;
}

}  // namespace qc
