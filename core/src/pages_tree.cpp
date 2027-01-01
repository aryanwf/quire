// Helpers for what links a PDF's pages together: name trees, destinations, outlines, resources.
#include <algorithm>
#include <cmath>
#include <cstring>
#include <qpdf/Buffer.hh>

#include "lexer.h"
#include "pages.h"
#include "util.h"

namespace qc {

Object get(Object o, const std::string &key) {
  if (o.isInitialized() && o.isStream()) o = o.getDict();
  return isDict(o) ? o.getKey(key) : Object::newNull();
}

// ---- Name and number trees -------------------------------------------------

namespace {

template <class Key, class Read>
std::vector<std::pair<Key, Object>> readTree(Object root, const char *list, Read &&read) {
  std::vector<std::pair<Key, Object>> out;
  std::vector<Object> todo{root};
  std::set<QPDFObjGen> seen;
  while (!todo.empty()) {
    Object node = todo.back();
    todo.pop_back();
    if (!isDict(node) || (node.isIndirect() && !seen.insert(node.getObjGen()).second)) continue;
    if (Object entries = node.getKey(list); entries.isArray())
      for (int i = 0, n = entries.getArrayNItems(); i + 1 < n; i += 2) read(entries.getArrayItem(i), entries.getArrayItem(i + 1), out);
    if (Object kids = node.getKey("/Kids"); kids.isArray()) {
      auto all = kids.getArrayAsVector();
      todo.insert(todo.end(), all.rbegin(), all.rend());
    }
  }
  return out;
}

template <class Key, class Make>
Object writeTree(QPDF &pdf, std::vector<std::pair<Key, Object>> entries, const char *list, Make &&make) {
  std::stable_sort(entries.begin(), entries.end(), [](auto &a, auto &b) { return a.first < b.first; });
  entries.erase(std::unique(entries.begin(), entries.end(), [](auto &a, auto &b) { return a.first == b.first; }), entries.end());
  constexpr size_t kLeaf = 64;
  auto leaf = [&](size_t from, size_t to) {
    std::vector<Object> items;
    for (size_t i = from; i < to; i++) {
      items.push_back(make(entries[i].first));
      items.push_back(entries[i].second);
    }
    return Object::newDictionary({{list, Object::newArray(items)}});
  };
  if (entries.size() <= kLeaf) return pdf.makeIndirectObject(leaf(0, entries.size()));
  std::vector<Object> kids;
  for (size_t at = 0; at < entries.size(); at += kLeaf) {
    size_t end = std::min(at + kLeaf, entries.size());
    Object node = leaf(at, end);
    node.replaceKey("/Limits", Object::newArray(std::vector<Object>{make(entries[at].first), make(entries[end - 1].first)}));
    kids.push_back(pdf.makeIndirectObject(node));
  }
  return pdf.makeIndirectObject(Object::newDictionary({{"/Kids", Object::newArray(kids)}}));
}

}  // namespace

std::vector<std::pair<std::string, Object>> readNames(Object tree) {
  return readTree<std::string>(tree, "/Names", [](Object key, Object value, auto &out) {
    if (key.isString() && !value.isNull()) out.emplace_back(key.getStringValue(), value);
  });
}

std::vector<std::pair<long long, Object>> readNumbers(Object tree) {
  return readTree<long long>(tree, "/Nums", [](Object key, Object value, auto &out) {
    if (key.isInteger() && !value.isNull()) out.emplace_back(key.getIntValue(), value);
  });
}

Object writeNames(QPDF &pdf, std::vector<std::pair<std::string, Object>> entries) {
  return writeTree(pdf, std::move(entries), "/Names", [](const std::string &s) { return Object::newString(s); });
}

Object writeNumbers(QPDF &pdf, std::vector<std::pair<long long, Object>> entries) {
  return writeTree(pdf, std::move(entries), "/Nums", [](long long n) { return Object::newInteger(n); });
}

void eachDictionary(QPDF &pdf, const std::function<void(Object)> &visit) {
  std::vector<Object> todo;
  auto inside = [&](Object o) {
    if (o.isIndirect()) return;
    if (o.isDictionary() || o.isArray()) todo.push_back(o);
  };
  for (auto &object : pdf.getAllObjects()) {
    todo.push_back(object.isStream() ? object.getDict() : object);
    while (!todo.empty()) {
      Object o = todo.back();
      todo.pop_back();
      if (o.isDictionary()) {
        visit(o);
        for (auto &[key, value] : o.getDictAsMap()) inside(value);
      } else if (o.isArray()) {
        for (auto &value : o.getArrayAsVector()) inside(value);
      }
    }
  }
}

std::string freeName(const std::string &name, std::set<std::string> &taken) {
  std::string out = name;
  for (int i = 2; !taken.insert(out).second; i++) out = name + " " + std::to_string(i);
  return out;
}

// ---- What a page draws -----------------------------------------------------

static std::optional<std::set<std::string>> namesIn(const std::vector<Object> &streams) {
  std::set<std::string> names;
  std::string all;
  for (auto s : streams) {
    if (!s.isStream()) continue;
    try {
      auto data = s.getStreamData(qpdf_dl_generalized);
      all.append(reinterpret_cast<const char *>(data->getBuffer()), data->getSize());
      all += '\n';
    } catch (std::bad_alloc &) {
      throw;
    } catch (std::exception &) {
      return {};
    }
  }
  Lexer lexer(all);
  for (Token t = lexer.next(); t.type != Token::End; t = lexer.next()) {
    if (t.type == Token::Name) names.insert(t.text);
    // Damaged picture data could hide the rest from us.
    if (t.type == Token::Word && t.text == "ID" && !lexer.skipInlineImage()) return {};
  }
  return names;
}

static bool isContent(Object o) {
  if (!o.isInitialized() || !o.isStream()) return false;
  Object type = o.getDict().getKey("/PatternType");
  return o.getDict().getKey("/Subtype").isNameAndEquals("/Form") || (type.isInteger() && type.getIntValue() == 1);
}

static std::vector<Object> glyphsOf(Object font) {
  std::vector<Object> out;
  if (Object all = get(font, "/CharProcs"); isDict(all))
    for (auto &[name, glyph] : all.getDictAsMap())
      if (glyph.isStream()) out.push_back(glyph);
  return out;
}

std::optional<std::set<std::string>> namesUsed(const std::vector<Object> &streams, Object resources) {
  auto names = namesIn(streams);
  if (!names) return {};
  std::set<QPDFObjGen> seen;
  auto todo = *names;
  while (!todo.empty()) {
    std::vector<Object> borrowers;
    for (auto &name : todo) {
      for (const char *category : {"/XObject", "/Pattern"})
        if (Object o = get(get(resources, category), name); isContent(o) && !isDict(o.getDict().getKey("/Resources"))) borrowers.push_back(o);
      if (Object f = get(get(resources, "/Font"), name); isDict(f) && !isDict(f.getKey("/Resources")))
        for (auto &glyph : glyphsOf(f)) borrowers.push_back(glyph);
      if (Object g = get(get(get(get(resources, "/ExtGState"), name), "/SMask"), "/G"); isContent(g) && !isDict(g.getDict().getKey("/Resources")))
        borrowers.push_back(g);
    }
    todo.clear();
    for (auto &s : borrowers) {
      if (!seen.insert(s.getObjGen()).second) continue;
      auto more = namesIn({s});
      if (!more) return {};
      for (auto &n : *more)
        if (names->insert(n).second) todo.insert(n);
    }
  }
  return names;
}

std::vector<Object> listOf(Object o) {
  if (isArray(o)) return o.getArrayAsVector();
  return o.isInitialized() && !o.isNull() ? std::vector<Object>{o} : std::vector<Object>{};
}

std::vector<Object> contentsOf(Object page) {
  Object c = get(page, "/Contents");
  if (c.isArray()) return c.getArrayAsVector();
  return c.isStream() ? std::vector<Object>{c} : std::vector<Object>{};
}

std::vector<Object> annotationsOf(Object page) {
  Object a = get(page, "/Annots");
  return a.isArray() ? a.getArrayAsVector() : std::vector<Object>{};
}

std::vector<Object> looksOf(Object annotation) {
  std::vector<Object> out;
  auto add = [&](Object o) {
    if (o.isStream()) out.push_back(o);
  };
  for (const char *key : {"/N", "/R", "/D"}) {
    Object o = get(get(annotation, "/AP"), key);
    add(o);
    if (o.isDictionary())
      for (auto &[state, look] : o.getDictAsMap()) add(look);
  }
  for (const char *key : {"/I", "/RI", "/IX"}) add(get(get(annotation, "/MK"), key));
  return out;
}

void Drawn::stream(Object s, int depth) {
  if (!s.isInitialized() || !s.isStream() || depth > 40 || !streams.emplace(s.getObjGen(), s).second) return;
  Object dict = s.getDict();
  for (const char *key : {"/SMask", "/Mask", "/Alternates"}) stream(dict.getKey(key), depth + 1);
  if (isDict(dict.getKey("/Resources"))) use({s}, dict.getKey("/Resources"), depth + 1);
}

void Drawn::use(const std::vector<Object> &contents, Object resources, int depth) {
  auto names = namesUsed(contents, resources);
  auto each = [&](const char *category, const std::function<void(Object)> &visit) {
    Object entries = get(resources, category);
    if (!isDict(entries)) return;
    for (auto &[key, value] : entries.getDictAsMap())
      if (!names || names->count(key)) visit(value);
  };
  each("/XObject", [&](Object o) { stream(o, depth); });
  each("/Pattern", [&](Object o) { stream(o, depth); });
  each("/ExtGState", [&](Object o) { stream(get(get(o, "/SMask"), "/G"), depth); });
  each("/Font", [&](Object font) {
    auto glyphs = glyphsOf(font);
    bool isNew = false;
    for (auto &g : glyphs) isNew |= streams.emplace(g.getObjGen(), g).second;
    if (isNew && depth < 40 && isDict(get(font, "/Resources"))) use(glyphs, get(font, "/Resources"), depth + 1);
  });
}

void Drawn::add(Object page) {
  auto contents = contentsOf(page);
  for (auto &c : contents)
    if (c.isStream()) streams.emplace(c.getObjGen(), c);
  stream(get(page, "/Thumb"), 0);
  for (auto &a : annotationsOf(page)) {
    for (auto &look : looksOf(a)) {
      stream(look, 0);
      if (!isDict(look.getDict().getKey("/Resources"))) contents.push_back(look);
    }
    if (Object files = get(get(a, "/FS"), "/EF"); isDict(files))
      for (auto &[key, file] : files.getDictAsMap()) stream(file, 0);
  }
  use(contents, get(page, "/Resources"), 0);
}

// ---- Comparing -------------------------------------------------------------

std::string Twins::differs(Object a, Object b) {
  std::vector<std::pair<Object, Object>> todo{{a, b}};
  while (!todo.empty()) {
    auto [x, y] = todo.back();
    todo.pop_back();
    if (auto decided = decide(x, y)) {
      if (!*decided) return "a reference changed";
      continue;
    }
    if (x.isIndirect() && y.isIndirect() && !seen_.emplace(x.getObjGen(), y.getObjGen()).second) continue;
    // A whole number can be written either way.
    if (x.isNumber() && y.isNumber() && x.getNumericValue() == y.getNumericValue()) continue;
    if (x.getTypeCode() != y.getTypeCode()) return "an object changed its type";
    if (x.isStream() || x.isDictionary()) {
      std::shared_ptr<Buffer> m, n;
      if (x.isStream()) m = x.getRawStreamData(), n = y.getRawStreamData();
      // qpdf drops the filters of a stream without data.
      const bool isEmpty = m && m->getSize() == 0 && n->getSize() == 0;
      Object p = x.isStream() ? x.getDict() : x, q = y.isStream() ? y.getDict() : y;
      std::set<std::string> keys = p.getKeys();
      for (auto &k : q.getKeys()) keys.insert(k);
      for (auto &k : keys) {
        if (x.isStream() && (k == "/Length" || (isEmpty && (k == "/Filter" || k == "/DecodeParms")))) continue;
        if (!skips(p, q, k)) todo.emplace_back(p.getKey(k), q.getKey(k));
      }
      if (m && (m->getSize() != n->getSize() || memcmp(m->getBuffer(), n->getBuffer(), m->getSize()) != 0)) return "a data stream changed";
    } else if (x.isArray()) {
      const int n = x.getArrayNItems();
      if (n != y.getArrayNItems()) return "a list changed";
      for (int i = 0; i < n; i++) todo.emplace_back(x.getArrayItem(i), y.getArrayItem(i));
    } else if (x.isString() ? x.getStringValue() != y.getStringValue() : x.unparseResolved() != y.unparseResolved()) {
      return "a value changed";
    }
  }
  return "";
}

// ---- Destinations ----------------------------------------------------------

void Places::read(QPDF &pdf, const std::vector<Object> &pages) {
  count_ = int(pages.size());
  for (int i = 0; i < count_; i++) index_.emplace(pages[i].getObjGen(), i);
  Object root = pdf.getRoot();
  if (Object old = get(root, "/Dests"); old.isDictionary())
    for (auto &[key, value] : old.getDictAsMap())
      if (!value.isNull()) named.emplace(key.substr(1), value);
  for (auto &[key, value] : readNames(get(get(root, "/Names"), "/Dests"))) named[key] = value;
}

int Places::page(Object d) const {
  for (int hops = 0; hops < 8 && d.isInitialized(); hops++) {
    if (d.isName() || d.isString()) {
      auto found = named.find(d.isName() ? d.getName().substr(1) : d.getStringValue());
      if (found == named.end()) return -1;
      d = found->second;
    } else if (d.isDictionary()) {
      d = d.getKey("/D");
    } else if (d.isArray() && d.getArrayNItems() > 0) {
      Object first = d.getArrayItem(0);
      if (first.isInteger()) {
        // Meant for links into other files, but some programs write page numbers here too.
        long long n = first.getIntValue();
        return n >= 0 && n < count_ ? int(n) : -1;
      }
      auto found = index_.find(first.getObjGen());
      if (first.isIndirect() && found != index_.end()) return found->second;
      return isDict(first) && (first.getKey("/Type").isNameAndEquals("/Page") || first.hasKey("/Contents")) ? kStray : -1;
    } else {
      return -1;
    }
  }
  return -1;
}

int Places::pageOfAction(Object a) const { return get(a, "/S").isNameAndEquals("/GoTo") ? page(a.getKey("/D")) : -1; }

int Places::pageOfEntry(Object e) const {
  Object d = get(e, "/Dest");
  return d.isNull() ? pageOfAction(get(e, "/A")) : page(d);
}

std::vector<Object> actionsFrom(Object action) {
  std::vector<Object> out, todo{action};
  std::set<QPDFObjGen> seen;
  while (!todo.empty() && out.size() < 1000) {
    Object a = todo.back();
    todo.pop_back();
    if (!isDict(a) || (a.isIndirect() && !seen.insert(a.getObjGen()).second)) continue;
    out.push_back(a);
    auto next = listOf(a.getKey("/Next"));
    todo.insert(todo.end(), next.rbegin(), next.rend());
  }
  return out;
}

void renameInAction(Object action, const std::map<std::string, std::string> &names) {
  Object kind = action.getKey("/S");
  const char *key = kind.isNameAndEquals("/ResetForm") || kind.isNameAndEquals("/SubmitForm") ? "/Fields" : kind.isNameAndEquals("/Hide") ? "/T" : nullptr;
  if (!key) return;
  auto renamed = [&](Object name) {
    if (!name.isString()) return name;
    // Only the first part of "form.address.city" can have changed.
    const std::string full = name.getUTF8Value(), top = full.substr(0, full.find('.'));
    auto found = names.find(top);
    return found == names.end() ? name : Object::newUnicodeString(found->second + full.substr(top.size()));
  };
  Object value = action.getKey(key);
  if (value.isString()) return action.replaceKey(key, renamed(value));
  if (!value.isArray()) return;
  std::vector<Object> items;
  for (auto &o : value.getArrayAsVector()) items.push_back(renamed(o));
  action.replaceKey(key, Object::newArray(items));
}

void renameInActions(Object annotation, const std::map<std::string, std::string> &names) {
  if (names.empty()) return;
  std::function<Object(Object, int)> copy = [&](Object action, int depth) -> Object {
    if (!isDict(action) || depth > 100) return action;
    Object out = action.shallowCopy();
    renameInAction(out, names);
    if (Object next = out.getKey("/Next"); next.isArray()) {
      std::vector<Object> items;
      for (auto &a : next.getArrayAsVector()) items.push_back(copy(a, depth + 1));
      out.replaceKey("/Next", Object::newArray(items));
    } else if (isDict(next)) {
      out.replaceKey("/Next", copy(next, depth + 1));
    }
    return out;
  };
  if (Object a = annotation.getKey("/A"); isDict(a)) annotation.replaceKey("/A", copy(a, 0));
  if (Object all = annotation.getKey("/AA"); isDict(all)) {
    Object out = Object::newDictionary();
    for (auto &[event, a] : all.getDictAsMap()) out.replaceKey(event, copy(a, 0));
    annotation.replaceKey("/AA", out);
  }
}

// ---- Outlines --------------------------------------------------------------

std::vector<Entry> readOutline(Object root, const Places &places, bool *cut) {
  std::set<QPDFObjGen> seen;
  std::function<std::vector<Entry>(Object, int)> level = [&](Object parent, int depth) {
    std::vector<Entry> out;
    if (depth > kDeepestOutline) {
      if (cut && isDict(get(parent, "/First"))) *cut = true;
      return out;
    }
    for (Object o = get(parent, "/First"); isDict(o) && o.isIndirect() && seen.insert(o.getObjGen()).second; o = o.getKey("/Next")) {
      Entry e;
      e.object = o;
      e.page = places.pageOfEntry(o);
      e.kids = level(o, depth + 1);
      out.push_back(std::move(e));
    }
    return out;
  };
  return level(root, 0);
}

bool keepsEntry(const Entry &e, const std::function<bool(int)> &kept, bool extract) {
  if (e.page >= 0 && kept(e.page)) return true;
  if (std::any_of(e.kids.begin(), e.kids.end(), [&](const Entry &k) { return keepsEntry(k, kept, extract); })) return true;
  if (e.page != -1 || !e.kids.empty()) return false;
  // Leads nowhere in this document: a divider, a broken entry or a web link.
  return !extract || get(get(e.object, "/A"), "/S").isNameAndEquals("/URI");
}

int firstPage(const Entry &e) {
  if (e.page >= 0) return e.page;
  for (auto &k : e.kids)
    if (int p = firstPage(k); p >= 0) return p;
  return -1;
}

void writeOutline(QPDF &pdf, std::vector<Entry> &entries) {
  Object catalog = pdf.getRoot(), root = catalog.getKey("/Outlines");
  if (entries.empty()) {
    catalog.removeKey("/Outlines");
    if (catalog.getKey("/PageMode").isNameAndEquals("/UseOutlines")) catalog.removeKey("/PageMode");
    return;
  }
  if (!isDict(root) || !root.isIndirect()) {
    root = pdf.makeIndirectObject(Object::newDictionary({{"/Type", Object::newName("/Outlines")}}));
    catalog.replaceKey("/Outlines", root);
  }
  // Returns how many entries show below `parent` when it is open.
  std::function<long long(Object, std::vector<Entry> &)> link = [&](Object parent, std::vector<Entry> &list) {
    long long shown = 0;
    for (size_t i = 0; i < list.size(); i++) {
      Object o = list[i].object;
      const bool open = get(o, "/Count").isInteger() && o.getKey("/Count").getIntValue() > 0;
      o.replaceKey("/Parent", parent);
      if (i > 0) o.replaceKey("/Prev", list[i - 1].object);
      else o.removeKey("/Prev");
      if (i + 1 < list.size()) o.replaceKey("/Next", list[i + 1].object);
      else o.removeKey("/Next");
      long long below = link(o, list[i].kids);
      if (list[i].kids.empty()) {
        for (const char *key : {"/First", "/Last", "/Count"}) o.removeKey(key);
      } else {
        o.replaceKey("/Count", Object::newInteger(open ? below : -below));
      }
      shown += 1 + (open ? below : 0);
    }
    if (!list.empty()) {
      parent.replaceKey("/First", list.front().object);
      parent.replaceKey("/Last", list.back().object);
    }
    return shown;
  };
  root.replaceKey("/Count", Object::newInteger(link(root, entries)));
}

// ---- Page boxes ------------------------------------------------------------

static bool readBox(Object page, const char *key, double (&out)[4]) {
  Object a = get(page, key);
  if (!a.isArray() || a.getArrayNItems() != 4) return false;
  double v[4];
  for (int i = 0; i < 4; i++) v[i] = a.getArrayItem(i).isNumber() ? a.getArrayItem(i).getNumericValue() : 0;
  out[0] = std::min(v[0], v[2]), out[1] = std::min(v[1], v[3]);
  out[2] = std::max(v[0], v[2]), out[3] = std::max(v[1], v[3]);
  return out[2] > out[0] && out[3] > out[1];
}

Frame frameOf(Object page, bool whole) {
  Frame f;
  double media[4], crop[4];
  if (readBox(page, "/MediaBox", media)) f.x0 = media[0], f.y0 = media[1], f.x1 = media[2], f.y1 = media[3];
  if (!whole && readBox(page, "/CropBox", crop) && crop[0] < f.x1 && crop[2] > f.x0 && crop[1] < f.y1 && crop[3] > f.y0) {
    f.x0 = std::max(f.x0, crop[0]), f.y0 = std::max(f.y0, crop[1]);
    f.x1 = std::min(f.x1, crop[2]), f.y1 = std::min(f.y1, crop[3]);
  }
  Object r = get(page, "/Rotate");
  f.rotate = r.isNumber() ? quarterTurns(r.getNumericValue()) : 0;
  return f;
}

Frame framed(Object page, const qc_page_item &item) {
  Frame f = frameOf(page, item.crop == QC_CROP_NONE);
  if (item.crop == QC_CROP_SET) {
    // From the page as displayed back to its own space.
    const double w = f.x1 - f.x0, h = f.y1 - f.y0;
    double l = item.left, t = item.top, r = item.right, b = item.bottom;
    Frame c = f;
    switch (f.rotate) {
      case 90: c.x0 = f.x0 + t * w, c.x1 = f.x0 + b * w, c.y0 = f.y0 + l * h, c.y1 = f.y0 + r * h; break;
      case 180: c.x0 = f.x1 - r * w, c.x1 = f.x1 - l * w, c.y0 = f.y0 + t * h, c.y1 = f.y0 + b * h; break;
      case 270: c.x0 = f.x1 - b * w, c.x1 = f.x1 - t * w, c.y0 = f.y1 - r * h, c.y1 = f.y1 - l * h; break;
      default: c.x0 = f.x0 + l * w, c.x1 = f.x0 + r * w, c.y0 = f.y1 - b * h, c.y1 = f.y1 - t * h;
    }
    f = c;
  }
  f.rotate = quarterTurns(f.rotate + item.turn);
  return f;
}

}  // namespace qc
