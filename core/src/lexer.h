#pragma once
#include <cstddef>
#include <string>

namespace qc {

struct Token {
  enum Type { End, Number, Name, String, ArrayOpen, ArrayClose, DictOpen, DictClose, Word };
  Type type = End;
  size_t begin = 0, end = 0;
  double num = 0;
  std::string text;  // decoded bytes for String, "/Name" for Name, the word itself for Word
};

// Tokenizer for content streams and CMaps that keeps exact byte offsets.
class Lexer {
 public:
  explicit Lexer(const std::string &s, size_t pos = 0) : s_(s), p_(pos) {}
  Token next();
  // After an ID operator: moves past the matching EI. False if none was found.
  bool skipInlineImage();
  size_t pos() const { return p_; }

 private:
  const std::string &s_;
  size_t p_;
};

}  // namespace qc
