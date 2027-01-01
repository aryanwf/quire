#include "lexer.h"

#include <cstdlib>
#include <cstring>

namespace qc {

static bool isWhite(unsigned char c) {
  return c == 0 || c == 9 || c == 10 || c == 12 || c == 13 || c == 32;
}
static bool isDelim(unsigned char c) { return c && strchr("()<>[]{}/%", c); }
static int hexVal(unsigned char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

static bool parseNumber(const std::string &w, double &out) {
  // PDF writers emit things like "--5" and "1.-2"; accept only plain numbers.
  size_t i = 0;
  if (w[i] == '+' || w[i] == '-') i++;
  bool digit = false, dot = false;
  for (; i < w.size(); i++) {
    if (w[i] >= '0' && w[i] <= '9') {
      digit = true;
    } else if (w[i] == '.' && !dot) {
      dot = true;
    } else {
      return false;
    }
  }
  if (!digit && !dot) return false;
  out = strtod(w.c_str(), nullptr);
  return true;
}

Token Lexer::next() {
  const size_t n = s_.size();
  for (;;) {
    while (p_ < n && isWhite(s_[p_])) p_++;
    if (p_ < n && s_[p_] == '%') {
      while (p_ < n && s_[p_] != '\n' && s_[p_] != '\r') p_++;
      continue;
    }
    break;
  }
  Token t;
  t.begin = p_;
  if (p_ >= n) {
    t.end = p_;
    return t;
  }
  char c = s_[p_];
  if (c == '(') {
    t.type = Token::String;
    int depth = 1;
    p_++;
    while (p_ < n) {
      char d = s_[p_++];
      if (d == '\\' && p_ < n) {
        char e = s_[p_++];
        switch (e) {
          case 'n': t.text += '\n'; break;
          case 'r': t.text += '\r'; break;
          case 't': t.text += '\t'; break;
          case 'b': t.text += '\b'; break;
          case 'f': t.text += '\f'; break;
          case '\r':
            if (p_ < n && s_[p_] == '\n') p_++;
            break;
          case '\n': break;
          default:
            if (e >= '0' && e <= '7') {
              int v = e - '0';
              for (int k = 0; k < 2 && p_ < n && s_[p_] >= '0' && s_[p_] <= '7'; k++)
                v = v * 8 + (s_[p_++] - '0');
              t.text += char(v);
            } else {
              t.text += e;
            }
        }
      } else if (d == '\r') {
        if (p_ < n && s_[p_] == '\n') p_++;
        t.text += '\n';
      } else {
        if (d == '(') depth++;
        if (d == ')' && --depth == 0) break;
        t.text += d;
      }
    }
  } else if (c == '<' && p_ + 1 < n && s_[p_ + 1] == '<') {
    t.type = Token::DictOpen;
    p_ += 2;
  } else if (c == '>' && p_ + 1 < n && s_[p_ + 1] == '>') {
    t.type = Token::DictClose;
    p_ += 2;
  } else if (c == '<') {
    t.type = Token::String;
    p_++;
    int hi = -1;
    while (p_ < n && s_[p_] != '>') {
      int v = hexVal(s_[p_++]);
      if (v < 0) continue;
      if (hi < 0) {
        hi = v;
      } else {
        t.text += char(hi << 4 | v);
        hi = -1;
      }
    }
    if (p_ < n) p_++;
    if (hi >= 0) t.text += char(hi << 4);
  } else if (c == '[' || c == ']') {
    t.type = c == '[' ? Token::ArrayOpen : Token::ArrayClose;
    p_++;
  } else if (c == '/') {
    t.type = Token::Name;
    t.text = "/";
    p_++;
    while (p_ < n && !isWhite(s_[p_]) && !isDelim(s_[p_])) {
      if (s_[p_] == '#' && p_ + 2 < n && hexVal(s_[p_ + 1]) >= 0 && hexVal(s_[p_ + 2]) >= 0) {
        t.text += char(hexVal(s_[p_ + 1]) << 4 | hexVal(s_[p_ + 2]));
        p_ += 3;
      } else {
        t.text += s_[p_++];
      }
    }
  } else if (isDelim(c)) {
    t.type = Token::Word;
    t.text = c;
    p_++;
  } else {
    while (p_ < n && !isWhite(s_[p_]) && !isDelim(s_[p_])) t.text += s_[p_++];
    t.type = parseNumber(t.text, t.num) ? Token::Number : Token::Word;
  }
  t.end = p_;
  return t;
}

bool Lexer::skipInlineImage() {
  const size_t n = s_.size();
  if (p_ < n) p_++;
  for (size_t i = p_; i + 1 < n; i++) {
    if (s_[i] != 'E' || s_[i + 1] != 'I') continue;
    if (i > 0 && !isWhite(s_[i - 1])) continue;
    if (i + 2 < n && !isWhite(s_[i + 2])) continue;
    // Binary data can contain "EI": what follows must look like operators.
    bool plausible = true;
    for (size_t k = i + 2; k < n && k < i + 32; k++) {
      unsigned char c = s_[k];
      if (c >= 0x7F || (c < 0x20 && !isWhite(c))) plausible = false;
    }
    if (!plausible) continue;
    p_ = i + 2;
    return true;
  }
  p_ = n;
  return false;
}

}  // namespace qc
