#pragma once
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace qc {

void wipe(void *p, size_t n);

// Text that is overwritten when it goes away. It never grows in place, since
// that would leave the old buffer behind.
template <class Char>
class Secret {
 public:
  explicit Secret(size_t capacity) { text_.reserve(capacity); }
  ~Secret() {
    text_.resize(text_.capacity());
    wipe(text_.data(), text_.size() * sizeof(Char));
  }
  Secret(const Secret &) = delete;
  Secret &operator=(const Secret &) = delete;
  void add(Char c) {
    if (text_.size() == text_.capacity()) throw std::length_error("secret is full");
    text_ += c;
  }
  void add(const std::basic_string<Char> &s) {
    for (Char c : s) add(c);
  }
  std::basic_string<Char> &text() { return text_; }
  const std::basic_string<Char> &text() const { return text_; }

 private:
  std::basic_string<Char> text_;
};

using Password = Secret<char>;

// The byte forms under which one typed password may be stored in a file.
// Revisions 5 and 6 use prepared UTF-8. Older ones use a one-byte encoding,
// though many programs wrote whatever bytes they were given.
std::vector<std::unique_ptr<Password>> passwordForms(const Password &utf8, int revision);

}  // namespace qc
