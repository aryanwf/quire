// Joins the chosen pages of several documents, with everything that belongs to them, in the first one.
#include <algorithm>
#include <climits>
#include <qpdf/Pipeline.hh>

#include "lexer.h"
#include "pages.h"

namespace qc {

namespace {

bool isSame(Object a, Object b) { return Twins().differs(a, b).empty(); }

// The dictionary under a key, made if it isn't there.
Object dictionaryAt(QPDF &pdf, Object holder, const char *key, bool indirect) {
  Object d = holder.getKey(key);
  if (isDict(d)) return d;
  holder.replaceKey(key, indirect ? pdf.makeIndirectObject(Object::newDictionary()) : Object::newDictionary());
  return holder.getKey(key);
}

std::string freeKey(const std::string &key, Object taken, Object alsoTaken) {
  for (int i = 2;; i++)
    if (std::string k = key + "_" + std::to_string(i); !taken.hasKey(k) && !(isDict(alsoTaken) && alsoTaken.hasKey(k))) return k;
}

// "/Helv 12 Tf 0 g" with other names for its fonts.
std::string renamedFonts(const std::string &look, const std::map<std::string, std::string> &names) {
  std::string out;
  size_t copied = 0;
  Lexer lexer(look);
  for (Token t = lexer.next(); t.type != Token::End; t = lexer.next()) {
    auto found = t.type == Token::Name ? names.find(t.text) : names.end();
    if (found == names.end()) continue;
    out += look.substr(copied, t.begin - copied) + Object::newName(found->second).unparse();
    copied = t.end;
  }
  return out + look.substr(copied);
}

}  // namespace

// ---- Copying objects -------------------------------------------------------

// Copies objects with everything they refer to. QPDF::copyForeignObject cuts links between pages and recurses as deep
// as the file is long.
class Joiner::Graft {
 public:
  Graft(QPDF &from, QPDF &to) : to_(to), data_(std::make_shared<Data>()) { (void)from; }

  Object copy(Object o) {
    Object out = rebuilt(o, 0);
    while (!todo_.empty()) {
      auto [source, target] = todo_.front();
      todo_.pop_front();
      if (source.isStream()) {
        Object dict = rebuilt(source.getDict(), 0);
        dict.removeKey("/Length");
        Object filter = dict.getKey("/Filter"), parms = dict.getKey("/DecodeParms");
        target.replaceDict(dict);
        data_->sources.emplace(target.getObjGen(), source);
        target.replaceStreamData(data_, filter, parms);
      } else {
        to_.replaceObject(target.getObjGen(), rebuilt(source, -1));
      }
    }
    return out;
  }

 private:
  // Hands the packed data over only while the result is written.
  struct Data : QPDFObjectHandle::StreamDataProvider {
    Data() : StreamDataProvider(true) {}
    std::map<QPDFObjGen, Object> sources;
    bool provideStreamData(QPDFObjGen const &id, Pipeline *to, bool, bool) override {
      return sources.at(id).pipeStreamData(to, nullptr, 0, qpdf_dl_none, true);
    }
  };

  // depth -1: the value of an indirect object itself.
  Object rebuilt(Object o, int depth) {
    if (depth > 600) throw PagesFailure{QC_PAGES_UNSUPPORTED, "Part of this file is nested too deeply."};
    if (depth >= 0 && o.isIndirect()) {
      if (o.isNull()) return Object::newNull();
      auto known = done_.find(o.getObjGen());
      if (known != done_.end()) return known->second;
      Object target = o.isStream() ? to_.newStream() : to_.makeIndirectObject(Object::newNull());
      done_.emplace(o.getObjGen(), target);
      todo_.emplace_back(o, target);
      return target;
    }
    if (o.isDictionary()) {
      Object out = Object::newDictionary();
      for (auto &[key, value] : o.getDictAsMap()) out.replaceKey(key, rebuilt(value, std::max(depth, 0) + 1));
      return out;
    }
    if (o.isArray()) {
      std::vector<Object> out;
      for (auto &value : o.getArrayAsVector()) out.push_back(rebuilt(value, std::max(depth, 0) + 1));
      return Object::newArray(out);
    }
    if (o.isString()) return Object::newString(o.getStringValue());
    if (o.isName()) return Object::newName(o.getName());
    if (o.isBool()) return Object::newBool(o.getBoolValue());
    if (o.isInteger()) return Object::newInteger(o.getIntValue());
    if (o.isReal()) return Object::newReal(o.getRealValue());
    return Object::newNull();
  }

  QPDF &to_;
  std::shared_ptr<Data> data_;
  std::map<QPDFObjGen, Object> done_;
  std::deque<std::pair<Object, Object>> todo_;
};

// ---- Joining ---------------------------------------------------------------

Joiner::Joiner(Book &base, std::function<int(int, int)> position) : base_(base), position_(std::move(position)) {
  for (auto &[name, value] : base.places.named) destinations_.insert(name);
}
Joiner::~Joiner() = default;

std::vector<Object> Joiner::add(Book &b, const std::vector<Object> &pages) {
  grafts_.push_back(std::make_unique<Graft>(b.pdf, base_.pdf));
  Graft &graft = *grafts_.back();
  for (auto page : pages) page.removeKey("/Parent");

  bool cut = false;
  Chapters chapters{b.number, INT_MAX, readOutline(b.pdf.getRoot().getKey("/Outlines"), b.places, &cut)};
  if (cut) throw PagesFailure{QC_PAGES_UNSUPPORTED, "The table of contents of this file is nested too deeply.", b.number};
  // All renaming comes before anything that refers to it is copied.
  renameDestinations(b);
  const Renumbered tags = renumberTags(b);
  joinFields(b, graft);
  joinTags(b, graft, tags);

  std::vector<Object> out;
  for (auto &page : pages) out.push_back(graft.copy(page));
  joinNames(b, graft);
  joinLayers(b, graft);
  if (auto threads = listOf(b.pdf.getRoot().getKey("/Threads")); !threads.empty()) {
    auto all = listOf(base_.pdf.getRoot().getKey("/Threads"));
    for (auto &t : threads) all.push_back(graft.copy(t));
    base_.pdf.getRoot().replaceKey("/Threads", Object::newArray(all));
  }

  for (int i = 0; i < int(b.pages.size()); i++)
    if (int p = position_(b.number, i); p >= 0) chapters.position = std::min(chapters.position, p);
  std::function<void(std::vector<Entry> &)> move = [&](std::vector<Entry> &list) {
    for (auto &e : list) {
      e.object = graft.copy(e.object);
      move(e.kids);
    }
  };
  move(chapters.entries);
  if (!chapters.entries.empty()) chapters_.push_back(std::move(chapters));
  return out;
}

std::map<int, int> Joiner::joinOutlines() {
  std::map<int, int> starts;
  if (chapters_.empty()) return starts;
  std::sort(chapters_.begin(), chapters_.end(), [](auto &a, auto &b) { return a.position < b.position; });
  bool cut = false;
  auto own = readOutline(base_.pdf.getRoot().getKey("/Outlines"), base_.places, &cut);
  if (cut) throw PagesFailure{QC_PAGES_UNSUPPORTED, "The table of contents of this file is nested too deeply.", base_.number};
  std::vector<Entry> all;
  size_t next = 0;
  auto insertUpTo = [&](int position) {
    for (; next < chapters_.size() && chapters_[next].position < position; next++) {
      starts[chapters_[next].book] = int(all.size());
      for (auto &e : chapters_[next].entries) all.push_back(std::move(e));
    }
  };
  for (auto &e : own) {
    int page = firstPage(e), position = page < 0 ? -1 : position_(base_.number, page);
    if (position >= 0) insertUpTo(position);
    all.push_back(std::move(e));
  }
  insertUpTo(INT_MAX);
  writeOutline(base_.pdf, all);
  return starts;
}

// Names such as "section.1" are in every second document, so those that are taken get a new one.
void Joiner::renameDestinations(Book &b) {
  if (b.places.named.empty()) return;
  std::map<std::string, std::string> names;
  for (auto &[name, value] : b.places.named) names.emplace(name, freeName(name, destinations_));
  auto renamed = [&](Object d) -> Object {
    if (!d.isName() && !d.isString()) return Object::newNull();
    auto found = names.find(d.isName() ? d.getName().substr(1) : d.getStringValue());
    return found == names.end() ? Object::newNull() : Object::newString(found->second);
  };
  eachDictionary(b.pdf, [&](Object d) {
    if (Object n = renamed(d.getKey("/Dest")); !n.isNull()) d.replaceKey("/Dest", n);
    if (d.getKey("/S").isNameAndEquals("/GoTo"))
      if (Object n = renamed(d.getKey("/D")); !n.isNull()) d.replaceKey("/D", n);
  });
  std::map<std::string, Object> moved;
  for (auto &[name, value] : b.places.named)
    if (int page = b.places.page(value); page < 0 || b.kept[page]) moved.emplace(names[name], value);
  b.places.named = std::move(moved);
}

void Joiner::joinNames(Book &b, Graft &graft) {
  QPDF &pdf = base_.pdf;
  Object root = pdf.getRoot(), names = b.pdf.getRoot().getKey("/Names");
  auto merge = [&](const char *key, const std::vector<std::pair<std::string, Object>> &added, bool rename) {
    if (added.empty()) return;
    Object all = dictionaryAt(pdf, root, "/Names", true);
    auto entries = readNames(all.getKey(key));
    std::set<std::string> taken;
    for (auto &[name, value] : entries) taken.insert(name);
    for (auto &[name, value] : added) entries.emplace_back(rename ? freeName(name, taken) : name, graft.copy(value));
    all.replaceKey(key, writeNames(pdf, entries));
  };
  merge("/Dests", {b.places.named.begin(), b.places.named.end()}, false);
  if (b.keepsAttachments) {
    merge("/EmbeddedFiles", readNames(get(names, "/EmbeddedFiles")), true);
    if (auto files = listOf(b.pdf.getRoot().getKey("/AF")); !files.empty()) {
      auto all = listOf(root.getKey("/AF"));
      for (auto &f : files) all.push_back(graft.copy(f));
      root.replaceKey("/AF", Object::newArray(all));
    }
  }
  // Calculations in form fields can call these.
  if (isDict(b.pdf.getRoot().getKey("/AcroForm"))) merge("/JavaScript", readNames(get(names, "/JavaScript")), true);
}

void Joiner::joinFields(Book &b, Graft &graft) {
  Object form = b.pdf.getRoot().getKey("/AcroForm");
  if (!isDict(form)) return;
  if (form.hasKey("/XFA")) b.warnings |= QC_PAGES_WARN_XFA;
  auto fields = listOf(form.getKey("/Fields"));
  QPDF &pdf = base_.pdf;
  Object target = dictionaryAt(pdf, pdf.getRoot(), "/AcroForm", true);

  // Text in fields names its font from a list for the whole document.
  std::map<std::string, std::string> fonts;
  Object offered = form.getKey("/DR");
  if (isDict(offered)) {
    Object all = dictionaryAt(pdf, target, "/DR", false);
    for (auto &[category, entries] : offered.getDictAsMap()) {
      if (!entries.isDictionary()) {
        if (!all.hasKey(category)) all.replaceKey(category, graft.copy(entries));
        continue;
      }
      Object list = dictionaryAt(pdf, all, category.c_str(), false);
      for (auto &[key, value] : entries.getDictAsMap()) {
        if (!list.hasKey(key)) {
          list.replaceKey(key, graft.copy(value));
        } else if (category == "/Font" && !isSame(list.getKey(key), value)) {
          std::string name = freeKey(key, list, entries);
          fonts[key] = name;
          list.replaceKey(name, graft.copy(value));
        }
      }
    }
  }
  if (!fonts.empty())
    eachDictionary(b.pdf, [&](Object d) {
      if (Object look = d.getKey("/DA"); look.isString()) d.replaceKey("/DA", Object::newString(renamedFonts(look.getStringValue(), fonts)));
    });
  // What the other form sets for all of its fields has to be said by each of them now.
  const bool isFirst = !target.hasKey("/Fields");
  for (const char *key : {"/DA", "/Q"}) {
    Object common = form.getKey(key);
    if (isFirst && !common.isNull()) target.replaceKey(key, graft.copy(common));
    if (isFirst || (common.isNull() && !target.hasKey(key)) || isSame(common, target.getKey(key))) continue;
    if (common.isNull() && std::string(key) == "/Q") common = Object::newInteger(0);
    if (common.isNull()) continue;
    for (auto &f : fields)
      if (isDict(f) && !f.hasKey(key)) f.replaceKey(key, common);
  }
  if (Object v = form.getKey("/NeedAppearances"); v.isBool() && v.getBoolValue()) target.replaceKey("/NeedAppearances", Object::newBool(true));
  if (Object flags = form.getKey("/SigFlags"); flags.isInteger()) {
    Object now = target.getKey("/SigFlags");
    target.replaceKey("/SigFlags", Object::newInteger((now.isInteger() ? now.getIntValue() : 0) | flags.getIntValue()));
  }

  auto all = listOf(target.getKey("/Fields")), order = listOf(target.getKey("/CO"));
  std::set<std::string> taken;
  for (auto &f : all)
    if (Object name = get(f, "/T"); name.isString()) taken.insert(name.getUTF8Value());
  std::map<std::string, std::string> renamed;
  for (auto &f : fields) {
    Object name = get(f, "/T");
    if (!name.isString()) continue;
    const std::string old = name.getUTF8Value(), now = freeName(old, taken);
    if (now == old) continue;
    f.replaceKey("/T", Object::newUnicodeString(now));
    renamed[old] = now;
    b.warnings |= QC_PAGES_WARN_FIELDS;
  }
  if (!renamed.empty()) eachDictionary(b.pdf, [&](Object d) { renameInAction(d, renamed); });
  // One field leads to all others, by way of its page.
  for (auto &f : fields) all.push_back(graft.copy(f));
  target.replaceKey("/Fields", Object::newArray(all));
  const size_t before = order.size();
  for (auto &f : listOf(form.getKey("/CO"))) order.push_back(graft.copy(f));
  if (order.size() != before) target.replaceKey("/CO", Object::newArray(order));
}

namespace {

void eachTag(const std::vector<Object> &top, const std::function<void(Object)> &visit) {
  auto todo = top;
  std::set<QPDFObjGen> seen;
  while (!todo.empty()) {
    Object e = todo.back();
    todo.pop_back();
    if (!isDict(e) || !e.hasKey("/S") || (e.isIndirect() && !seen.insert(e.getObjGen()).second)) continue;
    visit(e);
    for (auto &k : listOf(e.getKey("/K"))) todo.push_back(k);
  }
}

// Our document may say that its "P" is something special. Tags that come from another one mean the usual "P", so ours
// get a name of their own.
void renameOwnTypes(Object root, const std::vector<Object> &others, Object otherRoles) {
  Object roles = root.getKey("/RoleMap");
  if (!isDict(roles)) return;
  std::map<std::string, std::string> renamed;
  auto consider = [&](Object type) {
    if (!type.isName() || !roles.hasKey(type.getName()) || renamed.count(type.getName())) return;
    if (isDict(otherRoles) && otherRoles.hasKey(type.getName())) return;
    renamed[type.getName()] = freeKey(type.getName(), roles, otherRoles);
  };
  eachTag(others, [&](Object e) { consider(e.getKey("/S")); });
  if (isDict(otherRoles))
    for (auto &[name, value] : otherRoles.getDictAsMap()) consider(value);
  if (renamed.empty()) return;
  eachTag(listOf(root.getKey("/K")), [&](Object e) {
    if (Object s = e.getKey("/S"); s.isName() && renamed.count(s.getName())) e.replaceKey("/S", Object::newName(renamed[s.getName()]));
  });
  for (auto &[name, value] : roles.getDictAsMap()) {
    Object now = value.isName() && renamed.count(value.getName()) ? Object::newName(renamed[value.getName()]) : value;
    if (renamed.count(name)) roles.removeKey(name);
    roles.replaceKey(renamed.count(name) ? renamed[name] : name, now);
  }
}

}  // namespace

Joiner::Renumbered Joiner::renumberTags(Book &b) {
  Renumbered out;
  Object catalog = b.pdf.getRoot(), from = catalog.getKey("/StructTreeRoot");
  if (!isDict(from)) {
    // Numbers without a list would now find the elements of another document.
    eachDictionary(b.pdf, [](Object d) {
      for (const char *key : {"/StructParents", "/StructParent"})
        if (d.hasKey(key)) d.removeKey(key);
    });
    return out;
  }
  QPDF &pdf = base_.pdf;
  Object root = pdf.getRoot(), to = root.getKey("/StructTreeRoot");
  if (!isDict(to)) {
    // Left-over numbers would find the elements that come now.
    eachDictionary(pdf, [](Object d) {
      for (const char *key : {"/StructParents", "/StructParent"})
        if (d.hasKey(key)) d.removeKey(key);
    });
    to = pdf.makeIndirectObject(Object::newDictionary({{"/Type", Object::newName("/StructTreeRoot")}}));
    root.replaceKey("/StructTreeRoot", to);
    dictionaryAt(pdf, root, "/MarkInfo", false).replaceKey("/Marked", Object::newBool(true));
  }

  // Types and classes that mean something else here get another name.
  std::map<std::string, std::string> types, classes, ids;
  auto findClashes = [&](const char *key, std::map<std::string, std::string> &renamed) {
    Object theirs = from.getKey(key), ours = to.getKey(key);
    if (!isDict(theirs) || !isDict(ours)) return;
    for (auto &[name, value] : theirs.getDictAsMap())
      if (ours.hasKey(name) && !isSame(ours.getKey(name), value)) renamed[name] = freeKey(name, ours, theirs);
    // A type that stands for a renamed one means something else, too.
    for (bool again = true; again;) {
      again = false;
      for (auto &[name, value] : theirs.getDictAsMap())
        if (ours.hasKey(name) && !renamed.count(name) && value.isName() && renamed.count(value.getName())) renamed[name] = freeKey(name, ours, theirs), again = true;
    }
    Object now = Object::newDictionary();
    for (auto &[name, value] : theirs.getDictAsMap()) {
      auto other = renamed.find(name), target = value.isName() ? renamed.find(value.getName()) : renamed.end();
      now.replaceKey(other == renamed.end() ? name : other->second, target == renamed.end() ? value : Object::newName(target->second));
    }
    from.replaceKey(key, now);
  };
  out.top = listOf(from.getKey("/K"));
  renameOwnTypes(to, out.top, from.getKey("/RoleMap"));
  findClashes("/RoleMap", types);
  findClashes("/ClassMap", classes);
  out.ids = readNames(from.getKey("/IDTree"));
  std::set<std::string> taken;
  for (auto &[id, e] : readNames(to.getKey("/IDTree"))) taken.insert(id);
  for (auto &[id, e] : out.ids)
    if (std::string now = freeName(id, taken); now != id) ids[id] = now, id = now;

  // Gives a name or string, or those in a list, its new value.
  auto rename = [](Object holder, const char *key, const std::map<std::string, std::string> &names) {
    auto renamed = [&](Object v) -> Object {
      auto n = v.isName() ? names.find(v.getName()) : v.isString() ? names.find(v.getStringValue()) : names.end();
      if (n == names.end()) return v;
      return v.isName() ? Object::newName(n->second) : Object::newString(n->second);
    };
    Object v = holder.getKey(key);
    if (v.isName() || v.isString()) return holder.replaceKey(key, renamed(v));
    if (!v.isArray() || names.empty()) return;
    std::vector<Object> items;
    for (auto &o : v.getArrayAsVector()) items.push_back(renamed(o));
    holder.replaceKey(key, Object::newArray(items));
  };
  if (!types.empty() || !classes.empty() || !ids.empty()) {
    std::set<QPDFObjGen> seen;
    eachTag(out.top, [&](Object e) {
      rename(e, "/S", types);
      rename(e, "/C", classes);
      rename(e, "/ID", ids);
      for (auto &a : listOf(e.getKey("/A")))
        if (isDict(a) && !(a.isIndirect() && !seen.insert(a.getObjGen()).second)) rename(a, "/Headers", ids);
    });
  }

  // The numbers by which pages find their elements continue after ours.
  long long next = 0, last = -1;
  for (auto &[n, v] : readNumbers(to.getKey("/ParentTree"))) next = std::max(next, n + 1);
  if (Object n = to.getKey("/ParentTreeNextKey"); n.isInteger()) next = std::max(next, n.getIntValue());
  eachDictionary(b.pdf, [&](Object d) {
    for (const char *key : {"/StructParents", "/StructParent"})
      if (Object n = d.getKey(key); n.isInteger()) {
        last = std::max(last, n.getIntValue());
        d.replaceKey(key, Object::newInteger(n.getIntValue() + next));
      }
  });
  out.parents = readNumbers(from.getKey("/ParentTree"));
  for (auto &[n, v] : out.parents) {
    last = std::max(last, n);
    n += next;
  }
  out.next = next + last + 1;

  Object language = catalog.getKey("/Lang");
  const bool speaksOther = language.isString() && !isSame(language, root.getKey("/Lang"));
  for (auto &e : out.top) {
    if (!isDict(e)) continue;
    if (speaksOther && !e.hasKey("/Lang")) e.replaceKey("/Lang", language);
    e.removeKey("/P");  // or copying an element would bring a second root along
  }
  return out;
}

void Joiner::joinTags(Book &b, Graft &graft, const Renumbered &tags) {
  Object from = b.pdf.getRoot().getKey("/StructTreeRoot");
  if (!isDict(from)) return;
  QPDF &pdf = base_.pdf;
  Object to = pdf.getRoot().getKey("/StructTreeRoot");
  for (const char *key : {"/RoleMap", "/ClassMap"})
    if (Object theirs = from.getKey(key); isDict(theirs)) {
      Object ours = dictionaryAt(pdf, to, key, false);
      for (auto &[name, value] : theirs.getDictAsMap())
        if (!ours.hasKey(name)) ours.replaceKey(name, graft.copy(value));
    }
  auto kids = listOf(to.getKey("/K"));
  for (auto &e : tags.top) {
    Object c = graft.copy(e);
    if (isDict(c)) c.replaceKey("/P", to);
    kids.push_back(c);
  }
  to.replaceKey("/K", Object::newArray(kids));
  auto numbers = readNumbers(to.getKey("/ParentTree"));
  for (auto &[n, v] : tags.parents) numbers.emplace_back(n, graft.copy(v));
  to.replaceKey("/ParentTree", writeNumbers(pdf, numbers));
  to.replaceKey("/ParentTreeNextKey", Object::newInteger(tags.next));
  if (!tags.ids.empty()) {
    auto ids = readNames(to.getKey("/IDTree"));
    for (auto &[id, e] : tags.ids) ids.emplace_back(id, graft.copy(e));
    to.replaceKey("/IDTree", writeNames(pdf, ids));
  }
  if (auto spaces = listOf(from.getKey("/Namespaces")); !spaces.empty()) {
    auto all = listOf(to.getKey("/Namespaces"));
    for (auto &s : spaces) all.push_back(graft.copy(s));
    to.replaceKey("/Namespaces", Object::newArray(all));
  }
}

void Joiner::joinLayers(Book &b, Graft &graft) {
  Object from = b.pdf.getRoot().getKey("/OCProperties");
  auto groups = listOf(get(from, "/OCGs"));
  if (groups.empty()) return;
  QPDF &pdf = base_.pdf;
  Object to = dictionaryAt(pdf, pdf.getRoot(), "/OCProperties", true);
  Object view = from.getKey("/D"), ourView = dictionaryAt(pdf, to, "/D", false);
  auto extend = [&](Object holder, const char *key, const std::vector<Object> &more) {
    if (more.empty()) return;
    auto all = listOf(holder.getKey(key));
    for (auto &o : more) all.push_back(graft.copy(o));
    holder.replaceKey(key, Object::newArray(all));
  };
  extend(to, "/OCGs", groups);
  // Whether each layer shows is spelled out, because the two documents can start from different defaults.
  std::set<QPDFObjGen> on, off;
  for (auto &g : listOf(get(view, "/ON"))) on.insert(g.getObjGen());
  for (auto &g : listOf(get(view, "/OFF"))) off.insert(g.getObjGen());
  const bool startsOff = get(view, "/BaseState").isNameAndEquals("/OFF");
  std::vector<Object> shown, hidden;
  for (auto &g : groups) (startsOff ? on.count(g.getObjGen()) > 0 : off.count(g.getObjGen()) == 0) ? shown.push_back(g) : hidden.push_back(g);
  extend(ourView, "/ON", shown);
  extend(ourView, "/OFF", hidden);
  for (const char *key : {"/Order", "/RBGroups", "/AS", "/Locked"}) extend(ourView, key, listOf(get(view, key)));
}

// ---- Page labels -----------------------------------------------------------

void writeLabels(QPDF &pdf, std::vector<Object> labels) {
  Object root = pdf.getRoot();
  if (std::all_of(labels.begin(), labels.end(), [](Object l) { return l.isNull(); })) {
    root.removeKey("/PageLabels");
    return;
  }
  std::vector<std::pair<long long, Object>> ranges;
  std::string style;
  long long expected = -1;
  for (size_t i = 0; i < labels.size(); i++) {
    Object label = labels[i].isNull()
                       ? Object::newDictionary({{"/S", Object::newName("/D")}, {"/St", Object::newInteger((long long)(i) + 1)}})
                       : labels[i].shallowCopy();
    label.removeKey("/Type");
    Object start = label.getKey("/St");
    const long long number = start.isInteger() ? start.getIntValue() : 1;
    const bool counts = label.hasKey("/S");
    const std::string now = label.getKey("/S").unparseResolved() + label.getKey("/P").unparseResolved();
    if (i == 0 || now != style || (counts && number != expected)) {
      if (counts && number != 1) label.replaceKey("/St", Object::newInteger(number));
      else label.removeKey("/St");
      ranges.emplace_back((long long)(i), label);
    }
    style = now;
    expected = number + 1;
  }
  root.replaceKey("/PageLabels", writeNumbers(pdf, ranges));
}

}  // namespace qc
