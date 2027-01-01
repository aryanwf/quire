// Changes a file without touching a byte of it: what is new follows behind its end, as an incremental update.
#include "append.h"

#include <algorithm>
#include <cctype>
#include <climits>
#include <cstdio>
#include <cstring>
#include <deque>
#include <map>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDFXRefEntry.hh>
#include <string_view>
#include <vector>

namespace qc {

namespace {

using Object = QPDFObjectHandle;

Object value(Object o, const char *key) { return o.isDictionary() ? o.getKey(key) : Object::newNull(); }

bool isSpaceOrNul(char c) { return c == ' ' || c == '\n' || c == '\r' || c == '\t' || c == '\f' || c == '\0'; }

// ---- Signatures ------------------------------------------------------------

// Whether the signed ranges are the whole file up to some point, except for the signature itself.
bool isIntact(Object signature, const std::string &bytes, bool encrypted) {
  Object ranges = value(signature, "/ByteRange"), contents = value(signature, "/Contents");
  if (!ranges.isArray() || ranges.getArrayNItems() != 4 || !contents.isString()) return false;
  long long r[4];
  const long long size = (long long)(bytes.size());
  for (int i = 0; i < 4; i++) {
    Object n = ranges.getArrayItem(i);
    if (!n.isInteger()) return false;
    r[i] = n.getIntValue();
    if (r[i] < 0 || r[i] > size) return false;
  }
  if (r[0] != 0 || r[1] == 0 || r[2] < r[1] + 2 || r[3] == 0 || r[3] > size - r[2]) return false;
  if (bytes[size_t(r[1])] != '<' || bytes[size_t(r[2]) - 1] != '>') return false;
  std::string found;
  int half = -1;
  for (size_t i = size_t(r[1]) + 1; i + 1 < size_t(r[2]); i++) {
    const char c = bytes[i];
    if (isSpaceOrNul(c)) continue;
    if (!isxdigit((unsigned char)(c))) return false;
    const int digit = c <= '9' ? c - '0' : (c | 32) - 'a' + 10;
    if (half < 0) half = digit;
    else found += char(half << 4 | digit), half = -1;
  }
  if (half >= 0) found += char(half << 4);
  // Of an encrypted file qpdf may have tried to decrypt it.
  return encrypted || found == contents.getStringValue();
}

enum Level { Nothing = 1, Forms = 2, Marks = 3 };

int levelOf(Object parameters, int otherwise) {
  Object p = value(parameters, "/P");
  return p.isInteger() && p.getIntValue() >= Nothing && p.getIntValue() <= Marks ? int(p.getIntValue()) : otherwise;
}

bool has(Object names, const char *name) {
  if (names.isArray())
    for (auto &n : names.getArrayAsVector())
      if (n.isNameAndEquals(name)) return true;
  return false;
}

}  // namespace

Signatures readSignatures(QPDF &pdf, const std::string &bytes) {
  Signatures out;
  const bool encrypted = pdf.isEncrypted();
  Object root = pdf.getRoot(), perms = value(root, "/Perms");
  int level = Marks;
  bool isCertified = false, isSigned = false;
  auto add = [&](Object signature, Object lock) {
    if (!isIntact(signature, bytes, encrypted)) return;
    isSigned = true;
    if (const int p = levelOf(lock, Marks); p < level) level = p, isCertified = false;
    if (value(lock, "/Action").isNameAndEquals("/All")) out.allowsForms = false;
    Object references = value(signature, "/Reference");
    for (auto &r : references.isArray() ? references.getArrayAsVector() : std::vector<Object>{references}) {
      Object method = value(r, "/TransformMethod"), parameters = value(r, "/TransformParams");
      if (method.isNameAndEquals("/DocMDP")) {
        if (const int p = levelOf(parameters, Forms); p <= level) level = p, isCertified = true;
      } else if (method.isNameAndEquals("/FieldMDP")) {
        if (const int p = levelOf(parameters, Marks); p < level) level = p, isCertified = false;
        if (value(parameters, "/Action").isNameAndEquals("/All")) out.allowsForms = false;
      }
    }
  };
  add(value(perms, "/DocMDP"), Object::newNull());
  Object fields = value(value(root, "/AcroForm"), "/Fields");
  std::vector<std::pair<Object, Object>> todo;  // with the lock of the field above
  auto push = [&](Object list, Object lock) {
    if (list.isArray())
      for (auto &f : list.getArrayAsVector()) todo.emplace_back(f, lock);
  };
  push(fields, Object::newNull());
  std::set<QPDFObjGen> seen;
  while (!todo.empty()) {
    auto [field, lock] = todo.back();
    todo.pop_back();
    if (!field.isDictionary() || (field.isIndirect() && !seen.insert(field.getObjGen()).second)) continue;
    if (Object own = field.getKey("/Lock"); own.isDictionary()) lock = own;
    if (Object v = field.getKey("/V"); v.isDictionary() && v.hasKey("/ByteRange")) add(v, lock);
    push(field.getKey("/Kids"), lock);
  }
  if (isSigned) {
    out.any = true;
    if (level < Marks) {
      out.allowsMarks = false;
      if (level < Forms) out.allowsForms = false;
      const std::string who = isCertified ? "This document is certified and allows " : "The signature of this document allows ";
      out.why = who + (level < Forms ? "no changes at all." : "nothing but filling in its form.");
    } else if (!out.allowsForms) {
      out.why = "The signature of this document locks its form.";
    }
    return out;
  }
  for (const char *key : {"/UR3", "/UR"}) {
    Object signature = value(perms, key);
    if (!isIntact(signature, bytes, encrypted)) continue;
    out.any = out.rights = true;
    Object references = value(signature, "/Reference");
    Object rights = value(references.isArray() && references.getArrayNItems() > 0 ? references.getArrayItem(0) : references, "/TransformParams");
    Object marks = value(rights, "/Annots");
    out.allowsMarks = out.allowsMarks && has(marks, "/Create") && has(marks, "/Modify") && has(marks, "/Delete");
    out.allowsForms = out.allowsForms && has(value(rights, "/Form"), "/FillIn");
  }
  if (out.rights && !(out.allowsMarks && out.allowsForms))
    out.why = std::string("This document has extra rights for Adobe Reader, which don't include ") +
              (out.allowsForms ? "marks." : out.allowsMarks ? "filling in its form." : "changing it.");
  return out;
}

// ---- Writing behind the end ------------------------------------------------

namespace {

// More than that, and PDFium doesn't read the object.
constexpr int kMostObjects = 4000000;
constexpr size_t kLargestFile = 4000000000u;  // offsets are written with 32 bits

struct End {
  long long offset = -1;  // of the newest section
  bool isStream = false;
};

struct Scanner {
  const std::string &s;
  size_t at;
  void skip() {
    while (at < s.size() && isSpaceOrNul(s[at])) at++;
  }
  bool word(const char *w) {
    skip();
    const size_t n = strlen(w);
    if (s.compare(at, n, w) != 0) return false;
    at += n;
    return true;
  }
  bool number(long long &n) {
    skip();
    const size_t from = at;
    for (n = 0; at < s.size() && isdigit((unsigned char)(s[at])) && at - from < 15; at++) n = n * 10 + (s[at] - '0');
    return at > from;
  }
};

End findEnd(const std::string &bytes) {
  End none, end;
  Scanner in{bytes, bytes.rfind("startxref")};
  if (in.at == std::string::npos || !in.word("startxref") || !in.number(end.offset)) return none;
  if (end.offset <= 0 || size_t(end.offset) >= bytes.size()) return none;
  in.at = size_t(end.offset);
  if (in.word("xref")) return end;
  long long id = 0, generation = 0;
  if (!in.number(id) || !in.number(generation) || !in.word("obj")) return none;
  end.isStream = true;
  return end;
}

// Files for old and new readers can call an object free for the old ones and tell only the new ones where it is. qpdf
// takes the first for the truth and leaves out what refers to it, which would then be missing in a changed object.
bool hidesObjects(const std::string &bytes, long long offset, const std::map<QPDFObjGen, QPDFXRefEntry> &known) {
  std::set<long long> seen;
  while (offset > 0 && size_t(offset) < bytes.size() && seen.insert(offset).second) {
    Scanner in{bytes, size_t(offset)};
    if (!in.word("xref")) return false;
    bool lacks = false;
    for (long long first = 0, count = 0; in.number(first) && in.number(count);)
      for (long long i = 0, a = 0, b = 0; i < count; i++) {
        if (!in.number(a) || !in.number(b)) return false;
        if (in.word("n")) continue;
        if (!in.word("f")) return false;
        const long long id = first + i;
        lacks = lacks || (id > 0 && id < INT_MAX && !known.count(QPDFObjGen(int(id), 0)));
      }
    if (!in.word("trailer")) return false;
    const std::string trailer = bytes.substr(in.at, bytes.find("startxref", in.at) - in.at);
    if (lacks && trailer.find("/XRefStm") != std::string::npos) return true;
    const size_t prev = trailer.find("/Prev");
    offset = 0;
    if (Scanner next{trailer, prev}; prev != std::string::npos && next.word("/Prev") && !next.number(offset)) return false;
  }
  return false;
}

uint64_t digest(std::string_view s, uint64_t h) {
  for (unsigned char c : s) h = (h ^ c) * 0x100000001B3ull;
  return h;
}

class Appender {
 public:
  Appender(const std::string &original, QPDF &pdf) : original_(original), pdf_(pdf), known_(pdf.getXRefTable()) {}

  std::string write(const std::set<QPDFObjGen> &changed, const End &end) {
    Object trailer = pdf_.getTrailer();
    Object size = trailer.getKey("/Size");
    next_ = size.isInteger() && size.getIntValue() > 0 ? int(std::min<long long>(size.getIntValue(), kMostObjects + 1)) : 1;
    if (!known_.empty()) next_ = std::max(next_, known_.rbegin()->first.getObj() + 1);
    out_ = original_;
    if (out_.back() != '\n' && out_.back() != '\r') out_ += '\n';
    const size_t start = out_.size();

    // What only the new trailer refers to, such as /Info, counts as changed too.
    std::string tail;
    static const std::set<std::string> kOwn{"/Size", "/Prev", "/XRefStm", "/ID", "/Type", "/W", "/Index", "/Length", "/Filter", "/DecodeParms", "/DL"};
    for (auto &[key, v] : trailer.getDictAsMap()) {
      if (kOwn.count(key)) continue;
      tail += ' ' + Object::newName(key).unparse() + ' ';
      put(tail, v);
    }
    for (auto &id : changed) {
      if (!known_.count(id)) continue;  // new ones are found where they are used
      Object o = pdf_.getObject(id);
      if (o.isNull()) entries_[id.getObj()] = {0, 65535};
      else object(id.getObj(), id.getGen(), o);
    }
    while (!todo_.empty()) {
      auto [number, o] = todo_.front();
      todo_.pop_front();
      object(number, 0, o);
    }

    const int table = end.isStream ? next_++ : 0;
    tail += " /Size " + std::to_string(next_) + " /Prev " + std::to_string(end.offset);
    if (Object id = trailer.getKey("/ID"); id.isArray() && id.getArrayNItems() == 2 && id.getArrayItem(0).isString() && id.getArrayItem(1).isString()) {
      const std::string old = id.getArrayItem(1).getStringValue();
      const std::string_view added = std::string_view(out_).substr(start);
      std::string fresh;
      for (uint64_t seed : {0xCBF29CE484222325ull, 0x9E3779B97F4A7C15ull})
        for (uint64_t h = digest(added, digest(old, seed)), i = 0; i < 8; i++) fresh += char(h >> (8 * i) & 255);
      tail += " /ID [" + Object::newString(id.getArrayItem(0).getStringValue()).unparseBinary() + Object::newString(fresh).unparseBinary() + "]";
    }
    if (next_ > kMostObjects || out_.size() > kLargestFile) return "";

    const size_t at = out_.size();
    if (end.isStream) {
      entries_[table] = {at, 0};
      std::string index, rows;
      runs([&](auto first, auto last, int count) {
        index += std::to_string(first->first) + ' ' + std::to_string(count) + ' ';
        for (auto i = first; i != last; ++i) {
          const auto &e = i->second;
          rows += char(e.offset ? 1 : 0);
          for (int shift : {24, 16, 8, 0}) rows += char(e.offset >> shift & 255);
          for (int shift : {8, 0}) rows += char(e.generation >> shift & 255);
        }
      });
      index.pop_back();
      out_ += std::to_string(table) + " 0 obj\n<< /Type /XRef /W [1 4 2] /Index [" + index + "] /Length " + std::to_string(rows.size()) + tail +
              " >>\nstream\n" + rows + "\nendstream\nendobj\n";
    } else {
      out_ += "xref\n";
      runs([&](auto first, auto last, int count) {
        out_ += std::to_string(first->first) + ' ' + std::to_string(count) + '\n';
        for (auto i = first; i != last; ++i) {
          char row[32];
          snprintf(row, sizeof row, "%010zu %05d %c \n", i->second.offset, i->second.generation, i->second.offset ? 'n' : 'f');
          out_ += row;
        }
      });
      out_ += "trailer\n<<" + tail + " >>\n";
    }
    out_ += "startxref\n" + std::to_string(at) + "\n%%EOF\n";
    return std::move(out_);
  }

 private:
  struct Row {
    size_t offset;  // 0 if the object is gone
    int generation;
  };

  template <class F>
  void runs(F &&f) {
    for (auto i = entries_.begin(); i != entries_.end();) {
      auto last = i;
      int count = 0;
      for (; last != entries_.end() && last->first == i->first + count; ++last) count++;
      f(i, last, count);
      i = last;
    }
  }

  void object(int number, int generation, Object o) {
    entries_[number] = {out_.size(), generation};
    out_ += std::to_string(number) + ' ' + std::to_string(generation) + " obj\n";
    if (o.isStream()) {
      auto data = o.getRawStreamData();
      dictionary(out_, o.getDict(), (long long)(data->getSize()), 0);
      out_ += "\nstream\n";
      out_.append(reinterpret_cast<const char *>(data->getBuffer()), data->getSize());
      out_ += "\nendstream";
    } else {
      content(out_, o, 0);
    }
    out_ += "\nendobj\n";
  }

  void put(std::string &to, Object o, int depth = 0) {
    if (!o.isIndirect()) return content(to, o, depth);
    const QPDFObjGen id = o.getObjGen();
    if (known_.count(id)) {
      to += id.unparse(' ') + " R";
    } else if (o.isNull()) {
      to += "null";
    } else {
      // Numbers that were free before aren't used again, because the old file may say they are gone.
      auto [found, isNew] = fresh_.emplace(id, next_);
      if (isNew) todo_.emplace_back(next_++, o);
      to += std::to_string(found->second) + " 0 R";
    }
  }

  void content(std::string &to, Object o, int depth) {
    if (depth > 500) throw std::runtime_error("an object is nested too deeply");
    if (o.isDictionary()) {
      dictionary(to, o, -1, depth);
    } else if (o.isArray()) {
      to += '[';
      for (int i = 0, n = o.getArrayNItems(); i < n; i++) {
        if (i) to += ' ';
        put(to, o.getArrayItem(i), depth + 1);
      }
      to += ']';
    } else {
      to += o.unparseResolved();
    }
  }

  void dictionary(std::string &to, Object o, long long length, int depth) {
    to += "<<";
    for (auto &[key, v] : o.getDictAsMap()) {
      if (length >= 0 && key == "/Length") continue;
      to += ' ' + Object::newName(key).unparse() + ' ';
      put(to, v, depth + 1);
    }
    if (length >= 0) to += " /Length " + std::to_string(length);
    to += " >>";
  }

  const std::string &original_;
  QPDF &pdf_;
  const std::map<QPDFObjGen, QPDFXRefEntry> known_;
  std::map<QPDFObjGen, int> fresh_;
  std::deque<std::pair<int, Object>> todo_;
  std::map<int, Row> entries_;
  std::string out_;
  int next_ = 1;
};

}  // namespace

std::shared_ptr<const std::string> appendChanges(const std::string &original, QPDF &pdf, const std::set<QPDFObjGen> &changed,
                                                 std::string &why) {
  auto refuse = [&](const char *reason) {
    why = reason;
    return nullptr;
  };
  if (pdf.isEncrypted()) return refuse("An encrypted file can't be continued behind its signature.");
  if (pdf.anyWarnings()) return refuse("This file is slightly damaged, so it can't be continued behind its signature.");
  const End end = findEnd(original);
  // With something before it, programs disagree on what the numbers at the end of the file count from.
  if (end.offset < 0 || original.compare(0, 5, "%PDF-") != 0) return refuse("The end of this file can't be read, so it can't be continued.");
  if (hidesObjects(original, end.offset, pdf.getXRefTable())) return refuse("This file hides a part of itself from older programs, so it can't be continued safely.");
  auto out = std::make_shared<std::string>(Appender(original, pdf).write(changed, end));
  if (pdf.anyWarnings()) return refuse("This file is slightly damaged, so it can't be continued behind its signature.");
  if (out->empty()) return refuse("This file is too large to be continued.");
  return out;
}

}  // namespace qc
