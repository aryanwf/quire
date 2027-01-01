// One source of a new file: what it allows, and what belongs to the pages that are taken from it.
#include <algorithm>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <qpdf/QPDFPageLabelDocumentHelper.hh>
#include <qpdf/QPDFXRefEntry.hh>

#include "edit.h"
#include "lock.h"
#include "pages.h"
#include "unlock.h"
#include "view.h"

namespace qc {

namespace {

// A copy that shares no direct values, so changing one leaves the other alone. References stay references.
Object fullCopy(Object o, int depth = 0) {
  if (depth > 400 || (depth > 0 && o.isIndirect())) return o;
  if (o.isDictionary()) {
    Object out = Object::newDictionary();
    for (auto &[key, value] : o.getDictAsMap()) out.replaceKey(key, fullCopy(value, depth + 1));
    return out;
  }
  if (o.isArray()) {
    std::vector<Object> out;
    for (auto &value : o.getArrayAsVector()) out.push_back(fullCopy(value, depth + 1));
    return Object::newArray(out);
  }
  return o.isIndirect() && !o.isStream() ? o.shallowCopy() : o;
}

// Some programs keep a picture of the first page in the description of the document.
void dropThumbnail(Object root) {
  Object metadata = root.getKey("/Metadata");
  if (!metadata.isStream()) return;
  std::string text;
  try {
    auto data = metadata.getStreamData(qpdf_dl_generalized);
    text.assign(reinterpret_cast<const char *>(data->getBuffer()), data->getSize());
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &) {
    return root.removeKey("/Metadata");
  }
  // In an encoding with more bytes per letter, which is allowed but rare, the picture can't be cut out here.
  if (text.find(std::string("T\0h\0u\0m\0b", 9)) != std::string::npos) return root.removeKey("/Metadata");
  bool changed = false;
  for (size_t at; (at = text.find(":Thumbnails")) != std::string::npos; changed = true) {
    const size_t from = text.rfind('<', at);
    if (from == std::string::npos) return root.removeKey("/Metadata");
    const std::string end = "</" + text.substr(from + 1, at - from - 1) + ":Thumbnails>";
    const size_t to = text.find(end, at);
    if (to == std::string::npos) return root.removeKey("/Metadata");
    text.erase(from, to + end.size() - from);
  }
  if (changed) metadata.replaceStreamData(text, Object::newNull(), Object::newNull());
}

}  // namespace

// ---- Opening ---------------------------------------------------------------

Book::Book(int n, const char *path) : number(n), bytes(path ? readPdf(path) : nullptr) {
  auto fail = [&](qc_pages_status s, const char *why) { return PagesFailure{s, why, number}; };
  if (!bytes) throw fail(QC_PAGES_CANT_READ, "The file couldn't be read.");
  int seenByPdfium = 0;
  {
    std::lock_guard<std::recursive_mutex> g(engineLock());
    View view(bytes, "");
    if (view.needsPassword()) throw fail(QC_PAGES_PASSWORD, "This file needs its password. Unlock it first.");
    seenByPdfium = view.ok() ? view.pageCount() : 0;
  }
  try {
    openPdf(pdf, *bytes, "");
    pages = QPDFPageDocumentHelper(pdf).getAllPages().empty() ? std::vector<Object>{} : pdf.getAllPages();
  } catch (WrongPassword &) {
    throw fail(QC_PAGES_PASSWORD, "This file needs its password. Unlock it first.");
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &) {
    pages.clear();
  }
  // A page that only one of the two finds can't be checked.
  if (pages.empty() || int(pages.size()) != seenByPdfium)
    throw fail(QC_PAGES_DAMAGED, "This file is damaged, so its pages can't be changed safely.");
  Object root = pdf.getRoot();
  if (Object dynamic = root.getKey("/NeedsRendering"); dynamic.isBool() && dynamic.getBoolValue())
    throw fail(QC_PAGES_UNSUPPORTED, "This form builds its pages while it is open in Adobe's programs, so they can't be changed here.");
  pdf.pushInheritedAttributesToPage();
  kept.assign(pages.size(), 1);

  encrypted = pdf.isEncrypted();
  owner = !encrypted || pdf.ownerPasswordMatched();
  if (!owner) {
    const bool arrange = pdf.allowModifyAssembly() || pdf.allowModifyOther();
    canChange = arrange;
    canCrop = pdf.allowModifyOther();
    canCopy = arrange && pdf.allowExtractAll();
    isRestricted = !(pdf.allowPrintHighRes() && pdf.allowPrintLowRes() && pdf.allowModifyOther() && pdf.allowExtractAll() &&
                     pdf.allowModifyAnnotation() && pdf.allowModifyForm() && pdf.allowModifyAssembly());
  }
  isSigned = hasSignature(pdf);
  for (auto &[id, entry] : pdf.getXRefTable()) compact |= entry.getType() == 2;

  if (QPDFPageLabelDocumentHelper helper(pdf); helper.hasPageLabels())
    for (int i = 0; i < int(pages.size()); i++) {
      Object label = helper.getLabelForPage(i);
      // Without one, readers show the number of the page.
      if (!isDict(label)) label = Object::newDictionary({{"/S", Object::newName("/D")}, {"/St", Object::newInteger(i + 1)}});
      labels.push_back(label);
    }
  // Annotations need a number of their own to be told apart.
  for (auto &page : pages) {
    Object list = page.getKey("/Annots");
    if (!list.isArray()) continue;
    for (int i = 0; i < list.getArrayNItems(); i++)
      if (Object a = list.getArrayItem(i); a.isDictionary() && !a.isIndirect()) list.setArrayItem(i, pdf.makeIndirectObject(a));
  }
  places.read(pdf, pages);
}

void Book::forget(Object o) {
  if (o.isInitialized() && o.isIndirect()) gone_.insert(o.getObjGen());
}

void Book::trim(bool extract) {
  drops = std::find(kept.begin(), kept.end(), 0) != kept.end();
  keepsAttachments = !drops || (number == 0 && !extract);
  leavesStrays = drops || extract || number > 0;
  if (drops) {
    std::set<QPDFObjGen> stays;
    for (size_t i = 0; i < pages.size(); i++)
      if (kept[i])
        for (auto &a : annotationsOf(pages[i])) stays.insert(a.getObjGen());
    for (size_t i = 0; i < pages.size(); i++) {
      if (kept[i]) continue;
      forget(pages[i]);
      for (auto &a : annotationsOf(pages[i]))
        if (!stays.count(a.getObjGen())) forget(a);
    }
    trimOutline(extract);
  }
  if (leavesStrays) {
    // Pages that aren't among the document's own, such as deleted ones that something still refers to.
    std::set<QPDFObjGen> own, templates;
    for (auto &p : pages) own.insert(p.getObjGen());
    if (number == 0 && !extract)
      for (const char *key : {"/Templates", "/Pages"})
        for (auto &[name, page] : readNames(get(pdf.getRoot().getKey("/Names"), key))) templates.insert(page.getObjGen());
    for (auto &o : pdf.getAllObjects())
      if (o.isDictionaryOfType("/Page") && !own.count(o.getObjGen()) && !templates.count(o.getObjGen())) forget(o);
  }
  cutLinks();
  trimNames();
  if (drops) {
    trimFields(extract);
    trimTags();
    trimThreads();
  }
  trimCatalog(extract);
  if (drops) trimResources();
  if (drops) trimLayers();
  // Whatever still refers to these finds nothing.
  for (auto &id : gone_) pdf.replaceObject(id, Object::newNull());
  if (Object form = pdf.getRoot().getKey("/AcroForm"); isDict(form))
    for (auto &f : listOf(form.getKey("/Fields")))
      if (Object name = get(f, "/T"); name.isString()) fieldNames_.insert(name.getUTF8Value());
}

// ---- Links -----------------------------------------------------------------

void Book::cutLinks() {
  std::set<QPDFObjGen> onPages;
  for (size_t i = 0; i < pages.size(); i++)
    if (kept[i])
      for (auto &a : annotationsOf(pages[i])) onPages.insert(a.getObjGen());
  auto lost = [&](int page) { return page == Places::kStray ? leavesStrays : page >= 0 && !kept[page]; };
  // Page numbers would mean other pages once the order changes.
  auto pinned = [&](Object d) {
    int page = isArray(d) && d.getArrayNItems() > 0 && d.getArrayItem(0).isInteger() ? places.page(d) : -1;
    if (page < 0) return d;
    auto items = d.getArrayAsVector();
    items[0] = pages[page];
    return Object::newArray(items);
  };
  auto isLost = [&](Object action) { return lost(places.pageOfAction(action)); };
  // What is left of an action and those after it.
  std::function<Object(Object, int)> remaining = [&](Object action, int depth) -> Object {
    if (!isDict(action) || !isLost(action)) return action;
    std::vector<Object> rest;
    if (depth < 100)
      for (auto &a : listOf(action.getKey("/Next")))
        if (Object r = remaining(a, depth + 1); !r.isNull()) rest.push_back(r);
    if (rest.empty()) return Object::newNull();
    if (rest.size() == 1) return rest[0];
    // The first one takes the others along.
    Object first = rest[0].shallowCopy();
    auto next = listOf(first.getKey("/Next"));
    next.insert(next.end(), rest.begin() + 1, rest.end());
    first.replaceKey("/Next", Object::newArray(next));
    return first;
  };
  eachDictionary(pdf, [&](Object d) {
    if (drops && d.hasKey("/PieceInfo")) d.removeKey("/PieceInfo");  // private data of other programs, often whole pages
    if (leavesStrays && d.hasKey("/DPart")) d.removeKey("/DPart");      // leads to what is known about all other parts
    bool cut = false;
    for (auto &[key, value] : d.getDictAsMap()) {
      if (key == "/Dest" && lost(places.page(value))) {
        d.removeKey(key);
        cut = true;
      } else if (key == "/Dest" || (key == "/D" && (!d.hasKey("/S") || d.getKey("/S").isNameAndEquals("/GoTo")))) {
        if (isArray(value) && value.getArrayNItems() > 0 && value.getArrayItem(0).isInteger()) d.replaceKey(key, pinned(value));
      } else if (isDict(value) && isLost(value)) {
        if (Object rest = remaining(value, 0); rest.isNull()) d.removeKey(key);
        else d.replaceKey(key, rest);
        cut = true;
      } else if (key == "/Next" && isArray(value)) {
        std::vector<Object> rest;
        bool changed = false;
        for (auto &a : value.getArrayAsVector()) {
          changed |= isLost(a);
          if (Object left = remaining(a, 0); !left.isNull()) rest.push_back(left);
        }
        if (changed) d.replaceKey(key, Object::newArray(rest));
      }
    }
    if (cut && d.isIndirect() && onPages.count(d.getObjGen()) && get(d, "/Subtype").isNameAndEquals("/Link"))
      warnings |= QC_PAGES_WARN_LINKS;
  });
  Object root = pdf.getRoot(), open = root.getKey("/OpenAction");
  if (isArray(open)) {
    if (lost(places.page(open))) root.removeKey("/OpenAction");
    else root.replaceKey("/OpenAction", pinned(open));
  }
  for (auto &[name, value] : places.named)
    if (isArray(value)) value = pinned(value);
}

void Book::trimNames() {
  Object root = pdf.getRoot(), old = root.getKey("/Dests"), names = root.getKey("/Names");
  auto lost = [&](const std::string &name) {
    auto found = places.named.find(name);
    int page = found == places.named.end() ? -1 : places.page(found->second);
    return page == Places::kStray ? leavesStrays : page >= 0 && !kept[page];
  };
  if (isDict(old))
    for (auto &[key, value] : old.getDictAsMap()) {
      if (lost(key.substr(1))) old.removeKey(key);
      else if (auto found = places.named.find(key.substr(1)); isArray(value) && found != places.named.end()) old.replaceKey(key, found->second);
    }
  if (!isDict(names) || !isDict(names.getKey("/Dests"))) return;
  std::vector<std::pair<std::string, Object>> rest;
  bool changed = false;
  for (auto &[key, value] : readNames(names.getKey("/Dests"))) {
    if (lost(key)) {
      changed = true;
      continue;
    }
    Object now = places.named[key];
    changed |= isArray(value) && value.getArrayNItems() > 0 && value.getArrayItem(0).isInteger();
    rest.emplace_back(key, now);
  }
  if (rest.empty()) names.removeKey("/Dests");
  else if (changed) names.replaceKey("/Dests", writeNames(pdf, rest));
}

void Book::trimOutline(bool extract) {
  Object root = pdf.getRoot().getKey("/Outlines");
  if (!isDict(root)) return;
  bool cut = false;
  auto entries = readOutline(root, places, &cut);
  if (cut) throw PagesFailure{QC_PAGES_UNSUPPORTED, "The table of contents of this file is nested too deeply.", number};
  auto stays = [&](int page) { return kept[page] != 0; };
  std::function<void(std::vector<Entry> &)> trim = [&](std::vector<Entry> &list) {
    std::vector<Entry> rest;
    for (auto &e : list) {
      if (!keepsEntry(e, stays, extract)) {
        std::function<void(Entry &)> all = [&](Entry &x) {
          forget(x.object);
          for (auto &k : x.kids) all(k);
        };
        all(e);
        continue;
      }
      trim(e.kids);
      rest.push_back(std::move(e));
    }
    list = std::move(rest);
  };
  trim(entries);
  writeOutline(pdf, entries);
}

void Book::trimThreads() {
  Object root = pdf.getRoot();
  std::vector<Object> rest;
  auto threads = listOf(root.getKey("/Threads"));
  if (threads.empty()) return;
  std::set<QPDFObjGen> seen;
  for (auto &thread : threads) {
    std::vector<Object> beads;
    for (Object b = get(thread, "/F"); isDict(b) && b.isIndirect() && seen.insert(b.getObjGen()).second; b = b.getKey("/N")) {
      Object page = b.getKey("/P");
      if (page.isIndirect() && gone_.count(page.getObjGen())) forget(b);
      else beads.push_back(b);
    }
    if (beads.empty()) {
      forget(thread);
      continue;
    }
    const size_t n = beads.size();
    for (size_t i = 0; i < n; i++) {
      beads[i].replaceKey("/N", beads[(i + 1) % n]);
      beads[i].replaceKey("/V", beads[(i + n - 1) % n]);
    }
    beads[0].replaceKey("/T", thread);
    thread.replaceKey("/F", beads[0]);
    rest.push_back(thread);
  }
  if (rest.empty()) root.removeKey("/Threads");
  else root.replaceKey("/Threads", Object::newArray(rest));
}

void Book::trimCatalog(bool extract) {
  Object root = pdf.getRoot(), names = root.getKey("/Names");
  if (drops) {
    if (!kept[0]) dropThumbnail(root);
    root.removeKey("/DPartRoot");
    if (isDict(names) && extract)
      for (const char *key : {"/Templates", "/Pages"}) names.removeKey(key);  // pages that aren't shown
  }
  if (!keepsAttachments) {
    if (isDict(names) && !readNames(names.getKey("/EmbeddedFiles")).empty()) warnings |= QC_PAGES_WARN_ATTACHMENTS;
    if (isDict(names)) names.removeKey("/EmbeddedFiles");
    root.removeKey("/AF");
    root.removeKey("/Collection");
  }
  // These switch on features of Adobe Reader for one exact file, and it complains about any other.
  if (Object perms = root.getKey("/Perms"); isDict(perms)) {
    for (const char *key : {"/UR", "/UR3"}) perms.removeKey(key);
    if (drops) {
      // A certificate stays only with the field that shows it.
      std::set<QPDFObjGen> shown;
      std::set<QPDFObjGen> seen;
      auto todo = listOf(get(root.getKey("/AcroForm"), "/Fields"));
      while (!todo.empty()) {
        Object f = todo.back();
        todo.pop_back();
        if (!isDict(f) || gone_.count(f.getObjGen()) || !seen.insert(f.getObjGen()).second) continue;
        shown.insert(f.getKey("/V").getObjGen());
        for (auto &k : listOf(f.getKey("/Kids"))) todo.push_back(k);
      }
      for (auto &key : perms.getKeys())
        if (Object v = perms.getKey(key); !v.isIndirect() || !shown.count(v.getObjGen())) perms.removeKey(key);
    }
    if (perms.getKeys().empty()) root.removeKey("/Perms");
  }
}

// The names of layers say something about the pages they were made for.
void Book::trimLayers() {
  Object layers = pdf.getRoot().getKey("/OCProperties");
  auto groups = listOf(get(layers, "/OCGs"));
  if (groups.empty()) return;
  // Everything that pages lead to, without going on to other pages.
  auto reach = [&](bool stays) {
    std::set<QPDFObjGen> seen, all;
    std::vector<Object> todo;
    for (auto &p : pages) all.insert(p.getObjGen());
    for (size_t i = 0; i < pages.size(); i++)
      if ((kept[i] != 0) == stays)
        for (auto &[key, v] : pages[i].getDictAsMap()) todo.push_back(v);
    while (!todo.empty()) {
      Object o = todo.back();
      todo.pop_back();
      if (o.isIndirect() && (all.count(o.getObjGen()) || o.isPagesObject() || !seen.insert(o.getObjGen()).second)) continue;
      if (o.isStream()) o = o.getDict();
      if (o.isArray())
        for (auto &v : o.getArrayAsVector()) todo.push_back(v);
      else if (o.isDictionary())
        for (auto &[key, v] : o.getDictAsMap())
          if (!v.isScalar()) todo.push_back(v);
    }
    return seen;
  };
  const auto stays = reach(true), goes = reach(false);
  auto isUnused = [&](Object g) { return g.isIndirect() && gone_.count(g.getObjGen()) > 0; };
  std::vector<Object> used;
  for (auto &g : groups) {
    if (stays.count(g.getObjGen()) || !goes.count(g.getObjGen())) used.push_back(g);
    else forget(g);
  }
  if (used.size() == groups.size()) return;
  if (used.empty()) return pdf.getRoot().removeKey("/OCProperties");
  layers.replaceKey("/OCGs", Object::newArray(used));
  // Lists of layers, and lists of such lists that can begin with a title.
  std::function<Object(Object, int)> cut = [&](Object list, int depth) {
    std::vector<Object> rest;
    bool holds = false;
    for (auto &o : list.getArrayAsVector()) {
      if (isUnused(o)) continue;
      Object kept = o.isArray() && depth < 50 ? cut(o, depth + 1) : o;
      if (kept.isArray() && kept.getArrayNItems() == 0) continue;
      holds |= !kept.isString();
      rest.push_back(kept);
    }
    return Object::newArray(holds ? rest : std::vector<Object>{});
  };
  layers.removeKey("/Configs");
  Object view = layers.getKey("/D");
  if (!isDict(view)) return;
  for (auto &[key, value] : view.getDictAsMap())
    if (value.isArray() && key != "/AS") view.replaceKey(key, cut(value, 0));
  for (auto &usage : listOf(view.getKey("/AS")))
    if (Object list = get(usage, "/OCGs"); list.isArray()) usage.replaceKey("/OCGs", cut(list, 0));
}

// ---- Form fields -----------------------------------------------------------

void Book::trimFields(bool extract) {
  Object root = pdf.getRoot(), form = root.getKey("/AcroForm");
  if (!isDict(form)) return;
  std::map<QPDFObjGen, bool> shown;  // true if on a page that stays
  for (size_t i = 0; i < pages.size(); i++)
    for (auto &a : annotationsOf(pages[i])) shown[a.getObjGen()] |= kept[i] != 0;
  std::set<QPDFObjGen> seen;
  std::function<bool(Object, int)> stays = [&](Object f, int depth) {
    if (!isDict(f) || depth > 100 || (f.isIndirect() && !seen.insert(f.getObjGen()).second)) return false;
    auto found = shown.find(f.getObjGen());
    const bool onPage = found != shown.end() && found->second;
    auto kids = listOf(f.getKey("/Kids"));
    if (!kids.empty()) {
      std::vector<Object> rest;
      for (auto &k : kids)
        if (stays(k, depth + 1)) rest.push_back(k);
      if (rest.empty() && !onPage) {
        forget(f);
        return false;
      }
      if (rest.size() != kids.size()) f.replaceKey("/Kids", Object::newArray(rest));
      return true;
    }
    bool keep = onPage;
    if (found == shown.end()) {
      Object page = f.getKey("/P");
      keep = !extract && !(page.isIndirect() && gone_.count(page.getObjGen()));
    }
    if (!keep) forget(f);
    return keep;
  };
  auto fields = listOf(form.getKey("/Fields"));
  std::vector<Object> rest, order;
  for (auto &f : fields)
    if (stays(f, 0)) rest.push_back(f);
  if (rest.empty() && !fields.empty()) return root.removeKey("/AcroForm");
  form.replaceKey("/Fields", Object::newArray(rest));
  auto calculated = listOf(form.getKey("/CO"));
  for (auto &f : calculated)
    if (!gone_.count(f.getObjGen())) order.push_back(f);
  if (order.size() != calculated.size()) form.replaceKey("/CO", Object::newArray(order));
}

// ---- Accessibility tags ----------------------------------------------------

struct Book::Tags {
  explicit Tags(Book &b) : book(b), root(b.pdf.getRoot().getKey("/StructTreeRoot")) {}
  struct TooDeep {};
  enum Fate { Kept, Gone, Neutral };  // neutral: has no content on any page

  Book &book;
  Object root;
  std::set<QPDFObjGen> seen;
  std::vector<Object> neutral;

  // 1 on a page that stays, 0 on one that goes, -1 if the file doesn't say.
  int pageStays(Object page) const {
    if (!isDict(page) || !page.isIndirect()) return -1;
    int i = book.places.page(Object::newArray(std::vector<Object>{page}));
    return i < 0 ? -1 : book.kept[i] != 0;
  }

  // `isCut` is set if anything at all is missing below.
  Fate trim(Object e, int above, int depth, bool &isCut) {
    if (depth > 200) throw TooDeep();
    if (e.isIndirect() && !seen.insert(e.getObjGen()).second) return Gone;
    const int own = pageStays(e.getKey("/Pg")), page = own >= 0 ? own : above;
    auto kids = listOf(e.getKey("/K"));
    std::vector<Object> rest;
    std::vector<Object> empty;
    int keptKids = 0, goneKids = 0;
    bool isShorter = false;
    for (auto &k : kids) {
      Fate fate = Kept;
      if (k.isInteger()) {
        fate = page == 0 ? Gone : Kept;
      } else if (isDict(k) && k.hasKey("/S")) {
        fate = trim(k, page, depth + 1, isShorter);
      } else if (isDict(k)) {
        int p = pageStays(k.getKey("/Pg"));
        if (Object target = k.getKey("/Obj"); target.isIndirect() && book.gone_.count(target.getObjGen())) fate = Gone;
        else if ((p >= 0 ? p : page) == 0) fate = Gone;
      }
      if (fate == Gone) {
        goneKids++;
        continue;
      }
      if (fate == Neutral) empty.push_back(k);
      else keptKids++;
      rest.push_back(k);
    }
    Fate fate = keptKids ? Kept : goneKids || own == 0 ? Gone : own == 1 ? Kept : Neutral;
    if (fate == Gone) {
      book.forget(e);
      for (auto &k : empty) forgetAll(k, 0);
    } else if (goneKids || isShorter) {
      if (goneKids) e.replaceKey("/K", rest.size() == 1 ? rest[0] : Object::newArray(rest));
      // These describe the whole, also the part that is gone.
      for (const char *key : {"/ActualText", "/Alt", "/E"}) e.removeKey(key);
    }
    isCut |= isShorter || goneKids || fate == Gone;
    return fate;
  }

  void forgetAll(Object e, int depth) {
    if (!isDict(e) || depth > 200) return;
    book.forget(e);
    for (auto &k : listOf(e.getKey("/K")))
      if (isDict(k) && k.hasKey("/S")) forgetAll(k, depth + 1);
  }
};

void Book::trimTags() {
  Object root = pdf.getRoot();
  if (!root.hasKey("/StructTreeRoot")) return;
  auto before = gone_;
  Tags tags(*this);
  try {
    if (!isDict(tags.root) || !tags.root.isIndirect()) throw Tags::TooDeep();
    std::vector<Object> rest;
    for (auto &k : listOf(tags.root.getKey("/K")))
      if (bool isCut = false; isDict(k) && tags.trim(k, -1, 0, isCut) != Tags::Gone) rest.push_back(k);
    if (rest.empty()) {
      root.removeKey("/StructTreeRoot");
      root.removeKey("/MarkInfo");
      return;
    }
    tags.root.replaceKey("/K", Object::newArray(rest));
    // Programs leave removed elements in these lists. They would bring their texts along.
    auto isGone = [&](Object o) { return !o.isIndirect() || gone_.count(o.getObjGen()) || !tags.seen.count(o.getObjGen()); };
    std::set<long long> used;
    for (size_t i = 0; i < pages.size(); i++)
      if (Object n = pages[i].getKey("/StructParents"); kept[i] && n.isInteger()) used.insert(n.getIntValue());
    std::set<long long> unused;
    for (size_t i = 0; i < pages.size(); i++)
      if (Object n = pages[i].getKey("/StructParents"); !kept[i] && n.isInteger() && !used.count(n.getIntValue())) unused.insert(n.getIntValue());
    std::vector<std::pair<long long, Object>> parents;
    for (auto &[key, value] : readNumbers(tags.root.getKey("/ParentTree"))) {
      if (unused.count(key)) continue;
      if (!value.isArray()) {
        if (!isGone(value)) parents.emplace_back(key, value);
        continue;
      }
      auto all = value.getArrayAsVector();
      for (auto &e : all)
        if (isGone(e)) e = Object::newNull();
      if (all.empty() || !std::all_of(all.begin(), all.end(), [](Object o) { return o.isNull(); }))
        parents.emplace_back(key, pdf.makeIndirectObject(Object::newArray(all)));
    }
    tags.root.replaceKey("/ParentTree", writeNumbers(pdf, parents));
    if (tags.root.hasKey("/IDTree")) {
      std::vector<std::pair<std::string, Object>> ids;
      for (auto &[key, value] : readNames(tags.root.getKey("/IDTree")))
        if (!isGone(value)) ids.emplace_back(key, value);
      if (ids.empty()) tags.root.removeKey("/IDTree");
      else tags.root.replaceKey("/IDTree", writeNames(pdf, ids));
    }
  } catch (Tags::TooDeep &) {
    gone_ = before;
    root.removeKey("/StructTreeRoot");
    root.removeKey("/MarkInfo");
    warnings |= QC_PAGES_WARN_TAGS;
  }
}

// ---- Resources -------------------------------------------------------------

// Many programs give every page one list with the pictures and fonts of the whole document. Each page that stays gets a
// list with only what it uses.
void Book::trimResources() {
  std::set<QPDFObjGen> done;
  std::map<std::pair<QPDFObjGen, std::string>, Object> shared;
  static const char *const kCategories[] = {"/XObject", "/Font", "/Pattern", "/Shading", "/ExtGState", "/ColorSpace", "/Properties"};

  // `holder` has the /Resources, `streams` use them.
  std::function<void(Object, const std::vector<Object> &, int)> trim = [&](Object holder, const std::vector<Object> &streams, int depth) {
    Object dict = holder.isStream() ? holder.getDict() : holder, resources = dict.getKey("/Resources");
    if (!isDict(resources) || depth > 40) return;
    auto names = namesUsed(streams, resources);
    Object used = resources;
    if (names) {
      Object cut = resources.shallowCopy();
      bool smaller = false;
      std::string left;
      for (const char *category : kCategories) {
        Object entries = resources.getKey(category);
        if (!isDict(entries)) continue;
        Object rest = Object::newDictionary();
        for (auto &[key, value] : entries.getDictAsMap())
          // Default colour spaces apply without being mentioned.
          if (names->count(key) || key.rfind("/Default", 0) == 0) rest.replaceKey(key, value), left += key + " ";
          else smaller = true;
        left += "|";
        cut.replaceKey(category, rest);
      }
      if (smaller) {
        used = cut;
        if (resources.isIndirect()) {
          auto &known = shared[{resources.getObjGen(), left}];
          if (!known.isInitialized()) known = pdf.makeIndirectObject(cut);
          used = known;
        }
        dict.replaceKey("/Resources", used);
      }
    }
    auto inner = [&](Object s) {
      if (s.isStream() && done.insert(s.getObjGen()).second) trim(s, {s}, depth + 1);
    };
    for (const char *category : {"/XObject", "/Pattern"})
      if (Object entries = used.getKey(category); isDict(entries))
        for (auto &[key, value] : entries.getDictAsMap()) inner(value);
    if (Object states = used.getKey("/ExtGState"); isDict(states))
      for (auto &[key, value] : states.getDictAsMap()) inner(get(get(value, "/SMask"), "/G"));
    if (Object fonts = used.getKey("/Font"); isDict(fonts))
      for (auto &[key, value] : fonts.getDictAsMap()) {
        if (!isDict(value) || !isDict(value.getKey("/Resources")) || !value.isIndirect() || !done.insert(value.getObjGen()).second) continue;
        std::vector<Object> glyphs;
        if (Object all = value.getKey("/CharProcs"); isDict(all))
          for (auto &[name, glyph] : all.getDictAsMap()) glyphs.push_back(glyph);
        trim(value, glyphs, depth + 1);
      }
  };
  for (size_t i = 0; i < pages.size(); i++) {
    if (!kept[i]) continue;
    auto streams = contentsOf(pages[i]);
    for (auto &a : annotationsOf(pages[i]))
      for (auto &look : looksOf(a)) {
        if (!isDict(look.getDict().getKey("/Resources"))) streams.push_back(look);
        else if (done.insert(look.getObjGen()).second) trim(look, {look}, 0);
      }
    trim(pages[i], streams, 0);
  }
}

// ---- Copies of pages -------------------------------------------------------

std::vector<Object> Book::take(const std::vector<int> &numbers, const std::function<void()> &pause) {
  std::vector<Object> out;
  std::set<int> used;
  Object root = pdf.getRoot(), form = root.getKey("/AcroForm"), tags = root.getKey("/StructTreeRoot");
  const bool copies = std::set<int>(numbers.begin(), numbers.end()).size() < numbers.size();
  if (copies) {
    copies_.fields = listOf(get(form, "/Fields"));
    copies_.order = listOf(get(form, "/CO"));
    for (auto &f : copies_.order) copies_.calculated.insert(f.getObjGen());
    for (auto &[n, e] : readNumbers(get(tags, "/ParentTree"))) copies_.parents.emplace(n, e);
    copies_.nextParent = copies_.parents.empty() ? 0 : copies_.parents.rbegin()->first + 1;
    if (Object n = get(tags, "/ParentTreeNextKey"); n.isInteger()) copies_.nextParent = std::max(copies_.nextParent, n.getIntValue());
    if (copies_.parents.empty() && isDict(tags)) {
      std::set<QPDFObjGen> seen;
      auto todo = listOf(tags.getKey("/K"));
      while (!todo.empty()) {
        Object e = todo.back();
        todo.pop_back();
        if (!isDict(e) || !e.hasKey("/S") || !e.isIndirect() || !seen.insert(e.getObjGen()).second) continue;
        for (auto &k : listOf(e.getKey("/K"))) {
          if (isDict(k) && k.hasKey("/S")) todo.push_back(k);
          else copies_.tagged[get(isDict(k) && k.hasKey("/Pg") ? k : e, "/Pg").getObjGen()].push_back(e);
        }
      }
    }
  }
  for (int n : numbers) {
    if (used.insert(n).second) {
      out.push_back(pages[n]);
      continue;
    }
    out.push_back(copyPage(pages[n]));
    pause();
  }
  if (copies && isDict(form)) {
    form.replaceKey("/Fields", Object::newArray(copies_.fields));
    if (!copies_.order.empty()) form.replaceKey("/CO", Object::newArray(copies_.order));
  }
  if (copies && isDict(tags)) {
    tags.replaceKey("/ParentTree", writeNumbers(pdf, {copies_.parents.begin(), copies_.parents.end()}));
    tags.replaceKey("/ParentTreeNextKey", Object::newInteger(copies_.nextParent));
  }
  return out;
}

Object Book::copyPage(Object page) {
  Object copy = pdf.makeIndirectObject(fullCopy(page));
  copy.removeKey("/B");
  std::map<QPDFObjGen, Object> twins;
  std::vector<Object> list;
  for (auto &a : annotationsOf(page)) {
    if (!isDict(a)) continue;
    Object twin = pdf.makeIndirectObject(fullCopy(a));
    twins.emplace(a.getObjGen(), twin);
    list.push_back(twin);
  }
  if (copy.hasKey("/Annots")) copy.replaceKey("/Annots", Object::newArray(list));
  for (auto &[id, twin] : twins) {
    if (twin.hasKey("/P")) twin.replaceKey("/P", copy);
    for (const char *key : {"/Popup", "/IRT", "/Parent"})
      if (auto other = twins.find(twin.getKey(key).getObjGen()); other != twins.end()) twin.replaceKey(key, other->second);
  }
  copyFields(twins);
  copyTags(page, copy, twins);
  return copy;
}

// The fields on a copied page are fields of their own, so filling in one page leaves the other alone.
void Book::copyFields(std::map<QPDFObjGen, Object> &twins) {
  Object form = pdf.getRoot().getKey("/AcroForm");
  if (!isDict(form) || twins.empty()) return;
  std::map<QPDFObjGen, Object> copies;
  std::set<QPDFObjGen> seen;
  std::function<Object(Object, int)> copy = [&](Object f, int depth) -> Object {
    if (!isDict(f) || depth > 100 || (f.isIndirect() && !seen.insert(f.getObjGen()).second)) return Object::newNull();
    std::vector<Object> kids;
    for (auto &k : listOf(f.getKey("/Kids")))
      if (Object c = copy(k, depth + 1); !c.isNull()) kids.push_back(c);
    auto twin = twins.find(f.getObjGen());
    if (kids.empty() && twin == twins.end()) return Object::newNull();
    Object out = twin != twins.end() ? twin->second : pdf.makeIndirectObject(fullCopy(f));
    if (!kids.empty()) {
      out.replaceKey("/Kids", Object::newArray(kids));
      for (auto &k : kids) k.replaceKey("/Parent", out);
    }
    copies.emplace(f.getObjGen(), out);
    return out;
  };
  // Only the fields that are on this page.
  std::set<QPDFObjGen> roots;
  std::map<std::string, std::string> renamed;
  for (auto &[id, twin] : twins) {
    Object f = pdf.getObject(id);
    for (int up = 0; up < 100 && isDict(f.getKey("/Parent")); up++) f = f.getKey("/Parent");
    if (f.getKey("/T").isString() || f.hasKey("/FT")) roots.insert(f.getObjGen());
  }
  for (size_t i = 0, count = copies_.fields.size(); i < count && !roots.empty(); i++) {
    if (!roots.count(copies_.fields[i].getObjGen())) continue;
    Object c = copy(copies_.fields[i], 0);
    if (c.isNull()) continue;
    if (Object name = c.getKey("/T"); name.isString()) {
      const std::string old = name.getUTF8Value();
      c.replaceKey("/T", Object::newUnicodeString(renamed[old] = freeName(old, fieldNames_)));
      warnings |= QC_PAGES_WARN_FIELDS;
    }
    copies_.fields.push_back(c);
  }
  for (auto &[id, c] : copies)
    if (copies_.calculated.count(id)) copies_.order.push_back(c);
  // A button on the copy works on the fields of the copy.
  for (auto &[id, twin] : twins) renameInActions(twin, renamed);
}

void Book::copyTags(Object page, Object copy, std::map<QPDFObjGen, Object> &twins) {
  Object root = pdf.getRoot().getKey("/StructTreeRoot");
  Object number = page.getKey("/StructParents");
  auto untag = [&] {
    copy.removeKey("/StructParents");
    for (auto &[id, twin] : twins) twin.removeKey("/StructParent");
  };
  if (!isDict(root)) return untag();
  auto &byNumber = copies_.parents;
  Object marked = number.isInteger() && byNumber.count(number.getIntValue()) ? byNumber[number.getIntValue()] : Object::newNull();

  // The elements with something on this page, and everything above them.
  std::set<QPDFObjGen> touched;
  auto climb = [&](Object e) {
    for (int i = 0; i < 200 && isDict(e) && e.isIndirect() && touched.insert(e.getObjGen()).second; i++) e = e.getKey("/P");
  };
  for (auto &e : listOf(marked)) climb(e);
  if (auto found = copies_.tagged.find(page.getObjGen()); found != copies_.tagged.end())
    for (auto &e : found->second) climb(e);
  for (auto &a : annotationsOf(page))
    if (Object n = get(a, "/StructParent"); n.isInteger() && byNumber.count(n.getIntValue())) climb(byNumber[n.getIntValue()]);
  if (touched.empty()) return untag();

  auto isHere = [&](Object pg) { return pg.isIndirect() && pg.getObjGen() == page.getObjGen(); };
  auto isElement = [](Object k) { return isDict(k) && k.hasKey("/S"); };
  auto isMark = [&](Object k, Object pg) {  // marked content or an annotation, on this page
    if (k.isInteger()) return isHere(pg);
    if (!isDict(k) || isElement(k)) return false;
    return isHere(k.hasKey("/Pg") ? k.getKey("/Pg") : pg) || twins.count(k.getKey("/Obj").getObjGen()) > 0;
  };
  std::function<bool(Object, int)> hasContent = [&](Object e, int depth) {
    if (depth > 200) return true;
    for (auto &k : listOf(e.getKey("/K")))
      if (!isElement(k) || hasContent(k, depth + 1)) return true;
    return false;
  };
  // Only this page has anything of it.
  std::function<bool(Object, int)> isOnlyHere = [&](Object e, int depth) {
    if (depth > 200) return false;
    for (auto &k : listOf(e.getKey("/K"))) {
      if (isElement(k) ? (touched.count(k.getObjGen()) ? !isOnlyHere(k, depth + 1) : hasContent(k, 0)) : !isMark(k, e.getKey("/Pg"))) return false;
    }
    return true;
  };
  std::map<QPDFObjGen, Object> clones;
  std::function<Object(Object, Object, int)> clone = [&](Object e, Object above, int depth) -> Object {
    Object pg = e.getKey("/Pg"), out = pdf.makeIndirectObject(fullCopy(e));
    clones.emplace(e.getObjGen(), out);
    out.removeKey("/ID");
    out.replaceKey("/P", above);
    if (isHere(pg)) out.replaceKey("/Pg", copy);
    std::vector<Object> kids;
    for (auto &k : listOf(e.getKey("/K"))) {
      if (isElement(k)) {
        if (depth < 200 && (touched.count(k.getObjGen()) || !hasContent(k, 0))) kids.push_back(clone(k, out, depth + 1));
      } else if (isMark(k, pg)) {
        Object mark = k.isInteger() ? k : fullCopy(k);
        if (k.isInteger() && !isHere(pg)) continue;
        if (!k.isInteger()) {
          if (k.isIndirect()) mark = pdf.makeIndirectObject(k.shallowCopy());
          if (isHere(mark.getKey("/Pg"))) mark.replaceKey("/Pg", copy);
          if (auto twin = twins.find(mark.getKey("/Obj").getObjGen()); twin != twins.end()) mark.replaceKey("/Obj", twin->second);
        }
        kids.push_back(mark);
      }
    }
    if (kids.size() == 1) out.replaceKey("/K", kids[0]);
    else if (kids.empty()) out.removeKey("/K");
    else out.replaceKey("/K", Object::newArray(kids));
    return out;
  };
  // The copies follow the last element of the page on the same level.
  std::set<QPDFObjGen> visited;
  std::function<void(Object, int)> insert = [&](Object e, int depth) {
    if (depth > 200 || (e.isIndirect() && !visited.insert(e.getObjGen()).second)) return;
    auto kids = listOf(e.getKey("/K"));
    std::vector<Object> added;
    size_t last = 0;
    for (size_t i = 0; i < kids.size(); i++) {
      Object k = kids[i];
      if (!isElement(k) || !touched.count(k.getObjGen())) continue;
      auto inner = listOf(k.getKey("/K"));
      const bool marks = std::any_of(inner.begin(), inner.end(), [&](Object &m) { return isMark(m, k.getKey("/Pg")); });
      if (marks || isOnlyHere(k, 0)) {
        added.push_back(clone(k, e, 0));
        last = i + 1;
      } else {
        insert(k, depth + 1);
      }
    }
    if (added.empty()) return;
    kids.insert(kids.begin() + long(last), added.begin(), added.end());
    e.replaceKey("/K", Object::newArray(kids));
  };
  insert(root, 0);

  long long &next = copies_.nextParent;
  auto twinOf = [&](Object e) {
    auto found = clones.find(e.getObjGen());
    return e.isIndirect() && found != clones.end() ? found->second : Object::newNull();
  };
  if (marked.isArray()) {
    std::vector<Object> list;
    for (auto &e : marked.getArrayAsVector()) list.push_back(twinOf(e));
    byNumber.emplace(next, pdf.makeIndirectObject(Object::newArray(list)));
    copy.replaceKey("/StructParents", Object::newInteger(next++));
  } else {
    copy.removeKey("/StructParents");
  }
  for (auto &[id, twin] : twins) {
    Object n = twin.getKey("/StructParent");
    if (!n.isInteger()) continue;
    Object e = byNumber.count(n.getIntValue()) ? twinOf(byNumber[n.getIntValue()]) : Object::newNull();
    if (e.isNull()) {
      twin.removeKey("/StructParent");
      continue;
    }
    byNumber.emplace(next, e);
    twin.replaceKey("/StructParent", Object::newInteger(next++));
  }
}

}  // namespace qc
