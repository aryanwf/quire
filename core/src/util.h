#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>

namespace qc {

struct Point {
  double x = 0, y = 0;
};

// PDF matrix [a b c d e f]; row vectors, so `m * n` applies m first.
struct Matrix {
  double a = 1, b = 0, c = 0, d = 1, e = 0, f = 0;
  Matrix operator*(const Matrix &n) const {
    return {a * n.a + b * n.c,       a * n.b + b * n.d,       c * n.a + d * n.c,
            c * n.b + d * n.d,       e * n.a + f * n.c + n.e, e * n.b + f * n.d + n.f};
  }
  Point apply(double x, double y) const { return {a * x + c * y + e, b * x + d * y + f}; }
  double det() const { return a * d - b * c; }
};

struct Rect {
  double x0 = 1e30, y0 = 1e30, x1 = -1e30, y1 = -1e30;
  bool empty() const { return x1 <= x0 || y1 <= y0; }
  void add(Point p) {
    x0 = std::min(x0, p.x), y0 = std::min(y0, p.y);
    x1 = std::max(x1, p.x), y1 = std::max(y1, p.y);
  }
  void add(const Rect &r) {
    if (r.x1 < r.x0) return;
    add(Point{r.x0, r.y0});
    add(Point{r.x1, r.y1});
  }
  bool intersects(const Rect &r) const {
    return x0 < r.x1 && r.x0 < x1 && y0 < r.y1 && r.y0 < y1;
  }
  bool contains(Point p) const { return p.x >= x0 && p.x <= x1 && p.y >= y0 && p.y <= y1; }
  Rect cut(const Rect &r) const {
    return {std::max(x0, r.x0), std::max(y0, r.y0), std::min(x1, r.x1), std::min(y1, r.y1)};
  }
  Rect grown(double m) const { return {x0 - m, y0 - m, x1 + m, y1 + m}; }
};

// A letter's shape in 1-em space. Control points as in TrueType and CFF.
struct Outline {
  struct Node {
    Point p;
    bool on = true;  // on the curve, or a cubic control point
  };
  std::vector<std::vector<Node>> contours;
  Rect box() const {
    Rect r;
    for (auto &c : contours)
      for (auto &n : c) r.add(n.p);
    return r;
  }
};

std::string toUtf8(const std::u32string &s);
std::string toUtf8(char32_t c);
// Returns false on malformed UTF-8.
bool fromUtf8(const std::string &s, std::u32string &out);

bool isSpace(char32_t c);
// Scripts that need shaping or right-to-left layout, and combining marks.
bool isComplexScript(char32_t c);
// Folds spellings that readers treat as the same letter (ligatures, soft
// hyphens, compatibility forms) and drops white space. For comparison only.
std::u32string fold(const std::u32string &s);
bool sameLetter(const std::u32string &a, const std::u32string &b);

// Unicode for an Adobe glyph name, or empty.
std::u32string glyphNameToUnicode(const std::string &name);
const char *const *latinEncoding(const std::string &pdfName);

std::string formatNumber(double v, int decimals);
std::string stripSubsetPrefix(const std::string &name);

// /Rotate as PDFium reads it: only whole quarter turns count.
inline int quarterTurns(double degrees) {
  if (!(std::fabs(degrees) < 1e9)) return 0;
  const int turns = int(degrees) / 90 % 4;
  return (turns < 0 ? turns + 4 : turns) * 90;
}

}  // namespace qc
