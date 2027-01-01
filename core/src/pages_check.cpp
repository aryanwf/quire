// Reads a new file back with qpdf and PDFium and compares it with its sources, before anyone gets to see it.
#include <fpdf_attachment.h>
#include <fpdf_doc.h>
#include <fpdf_edit.h>
#include <fpdf_formfill.h>
#include <fpdf_text.h>
#include <fpdf_transformpage.h>
#include <fpdfview.h>

#include <algorithm>
#include <cmath>
#include <functional>
#include <list>
#include <mutex>
#include <qpdf/Buffer.hh>
#include <string_view>

#include "edit.h"
#include "lock.h"
#include "pages.h"
#include "util.h"

namespace qc {

namespace {

using Guard = std::lock_guard<std::recursive_mutex>;

[[noreturn]] void wrong(const std::string &what) {
  throw PagesFailure{QC_PAGES_CHECK_FAILED, "The new file failed its check and was dropped: " + what + "."};
}

std::string pageName(size_t i) { return "page " + std::to_string(i + 1); }

// ---- What PDFium sees ------------------------------------------------------

struct Link {
  FS_RECTF area{};
  bool leads = false;
  int page = -1;
  std::string address;
  std::vector<float> view;
};

struct Chapter {
  std::string title;  // UTF-16LE
  int page = -1;
  bool hasAction = false;
  std::vector<Chapter> kids;
};

// A document opened in PDFium. Use and destroy it with the engine's lock held.
class Paper {
 public:
  explicit Paper(Bytes bytes) : bytes_(std::move(bytes)) {
    doc_ = FPDF_LoadMemDocument64(bytes_->data(), bytes_->size(), nullptr);
    if (!doc_ || FPDF_GetFormType(doc_) == FORMTYPE_NONE) return;
    // Form fields are only drawn through this.
    info_.version = 1;
    info_.FFI_Invalidate = [](FPDF_FORMFILLINFO *, FPDF_PAGE, double, double, double, double) {};
    info_.FFI_SetCursor = [](FPDF_FORMFILLINFO *, int) {};
    info_.FFI_SetTimer = [](FPDF_FORMFILLINFO *, int, TimerCallback) { return 0; };
    info_.FFI_KillTimer = [](FPDF_FORMFILLINFO *, int) {};
    info_.FFI_GetLocalTime = [](FPDF_FORMFILLINFO *) { return FPDF_SYSTEMTIME{}; };
    info_.FFI_GetPage = [](FPDF_FORMFILLINFO *, FPDF_DOCUMENT, int) -> FPDF_PAGE { return nullptr; };
    info_.FFI_GetCurrentPage = [](FPDF_FORMFILLINFO *, FPDF_DOCUMENT) -> FPDF_PAGE { return nullptr; };
    info_.FFI_GetRotation = [](FPDF_FORMFILLINFO *, FPDF_PAGE) { return 0; };
    info_.FFI_ExecuteNamedAction = [](FPDF_FORMFILLINFO *, FPDF_BYTESTRING) {};
    form_ = FPDFDOC_InitFormFillEnvironment(doc_, &info_);
    if (form_) FPDF_SetFormFieldHighlightAlpha(form_, 0);
  }
  ~Paper() {
    close();
    if (form_) FPDFDOC_ExitFormFillEnvironment(form_);
    if (doc_) FPDF_CloseDocument(doc_);
  }
  Paper(const Paper &) = delete;
  Paper &operator=(const Paper &) = delete;

  FPDF_DOCUMENT doc() const { return doc_; }
  int pageCount() const { return doc_ ? FPDF_GetPageCount(doc_) : 0; }

  bool open(int page) {
    close();
    page_ = FPDF_LoadPage(doc_, page);
    if (page_ && form_) FORM_OnAfterLoadPage(page_, form_);
    return page_ != nullptr;
  }
  void close() {
    if (!page_) return;
    if (form_) FORM_OnBeforeClosePage(page_, form_);
    FPDF_ClosePage(page_);
    page_ = nullptr;
  }
  FPDF_PAGE page() const { return page_; }
  double width() const { return FPDF_GetPageWidthF(page_); }
  double height() const { return FPDF_GetPageHeightF(page_); }

  std::vector<uint8_t> draw(int w, int h) {
    std::vector<uint8_t> px(size_t(w) * h * 4);
    FPDF_BITMAP bmp = FPDFBitmap_CreateEx(w, h, FPDFBitmap_BGRx, px.data(), w * 4);
    if (!bmp) return {};
    FPDFBitmap_FillRect(bmp, 0, 0, w, h, 0xFFFFFFFF);
    FPDF_RenderPageBitmap(bmp, page_, 0, 0, w, h, 0, FPDF_ANNOT);
    if (form_) FPDF_FFLDraw(form_, bmp, page_, 0, 0, w, h, 0, FPDF_ANNOT);
    FPDFBitmap_Destroy(bmp);
    for (size_t i = 3; i < px.size(); i += 4) px[i] = 255;
    return px;
  }

  struct Letter {
    double x, y;
    unsigned code, color;
    bool isGenerated;  // a space or line break that isn't in the file
    auto operator<=>(const Letter &) const = default;
  };
  std::vector<Letter> letters() {
    std::vector<Letter> out;
    FPDF_TEXTPAGE text = FPDFText_LoadPage(page_);
    for (int i = 0, n = text ? FPDFText_CountChars(text) : 0; i < n; i++) {
      Letter c{0, 0, FPDFText_GetUnicode(text, i), 0, FPDFText_IsGenerated(text, i) == 1};
      FPDFText_GetCharOrigin(text, i, &c.x, &c.y);
      unsigned r = 0, g = 0, b = 0, a = 0;
      if (!c.isGenerated && FPDFText_GetFillColor(text, i, &r, &g, &b, &a)) c.color = r << 24 | g << 16 | b << 8 | a;
      out.push_back(c);
    }
    if (text) FPDFText_ClosePage(text);
    return out;
  }

  std::vector<Link> links() {
    std::vector<Link> out;
    int at = 0;
    FPDF_LINK link;
    while (FPDFLink_Enumerate(page_, &at, &link)) {
      Link l;
      FPDFLink_GetAnnotRect(link, &l.area);
      FPDF_ACTION action = FPDFLink_GetAction(link);
      const unsigned long type = action ? FPDFAction_GetType(action) : 0;
      // A place in another file isn't one in this.
      FPDF_DEST dest = type && type != PDFACTION_GOTO ? nullptr : FPDFLink_GetDest(doc_, link);
      if (!dest && type == PDFACTION_GOTO) dest = FPDFAction_GetDest(doc_, action);
      if (dest) {
        l.page = FPDFDest_GetDestPageIndex(doc_, dest);
        unsigned long n = 0;
        FS_FLOAT v[4]{};
        l.view.push_back(float(FPDFDest_GetView(dest, &n, v)));
        l.view.insert(l.view.end(), v, v + std::min(n, 4ul));
      }
      if (type == PDFACTION_URI) {
        unsigned long n = FPDFAction_GetURIPath(doc_, action, nullptr, 0);
        l.address.resize(n);
        FPDFAction_GetURIPath(doc_, action, l.address.data(), n);
      }
      l.leads = l.page >= 0 || (type && type != PDFACTION_GOTO);
      out.push_back(std::move(l));
    }
    return out;
  }

  std::vector<Chapter> outline() {
    int budget = 200000;
    std::set<FPDF_BOOKMARK> seen;
    std::function<std::vector<Chapter>(FPDF_BOOKMARK, int)> level = [&](FPDF_BOOKMARK parent, int depth) {
      std::vector<Chapter> out;
      if (depth > 100) return out;
      for (FPDF_BOOKMARK b = FPDFBookmark_GetFirstChild(doc_, parent); b && budget-- > 0 && seen.insert(b).second;
           b = FPDFBookmark_GetNextSibling(doc_, b)) {
        Chapter c;
        c.title.resize(FPDFBookmark_GetTitle(b, nullptr, 0));
        FPDFBookmark_GetTitle(b, c.title.data(), c.title.size());
        FPDF_DEST dest = FPDFBookmark_GetDest(doc_, b);
        FPDF_ACTION action = FPDFBookmark_GetAction(b);
        if (!dest && action && FPDFAction_GetType(action) == PDFACTION_GOTO) dest = FPDFAction_GetDest(doc_, action);
        if (dest) c.page = FPDFDest_GetDestPageIndex(doc_, dest);
        c.hasAction = action && FPDFAction_GetType(action) == PDFACTION_URI;
        c.kids = level(b, depth + 1);
        out.push_back(std::move(c));
      }
      return out;
    };
    return level(nullptr, 0);
  }

  std::string label(int page) {
    std::string s(FPDF_GetPageLabel(doc_, page, nullptr, 0), 0);
    FPDF_GetPageLabel(doc_, page, s.data(), s.size());
    std::string plain;  // enough to compare: UTF-16LE without its end
    for (size_t i = 0; i + 1 < s.size(); i += 2)
      if (s[i] || s[i + 1]) plain += s.substr(i, 2);
    return plain;
  }

 private:
  Bytes bytes_;
  FPDF_DOCUMENT doc_ = nullptr;
  FPDF_FORMFILLINFO info_{};
  FPDF_FORMHANDLE form_ = nullptr;
  FPDF_PAGE page_ = nullptr;
};

// Holds the lock while the papers are closed.
struct Papers {
  std::list<std::pair<int, std::unique_ptr<Paper>>> open;
  std::unique_ptr<Paper> result;
  ~Papers() {
    Guard g(engineLock());
    open.clear();
    result.reset();
  }
  // Lock held. At most three sources are open at a time.
  Paper &source(const PagesCheck &in, int number) {
    for (auto i = open.begin(); i != open.end(); ++i)
      if (i->first == number) {
        open.splice(open.begin(), open, i);
        return *open.front().second;
      }
    if (open.size() == 3) open.pop_back();
    open.emplace_front(number, std::make_unique<Paper>(in.books[number]->bytes));
    return *open.front().second;
  }
};

// ---- The structure, in qpdf ------------------------------------------------

using PageIndex = std::map<QPDFObjGen, int>;

PageIndex indexOf(const std::vector<Object> &pages) {
  PageIndex out;
  for (size_t i = 0; i < pages.size(); i++) out.emplace(pages[i].getObjGen(), int(i));
  return out;
}

// Both documents, and which page of the result is which page of the source.
struct Pair {
  const PagesCheck &in;
  int source;
  bool drops;
  Places before, after;
  PageIndex beforeIndex, afterIndex;
  std::vector<int> first;  // by source page: its first place in the result, or -1

  bool isPlaceOf(int place, int page) const { return place >= 0 && in.items[place].source == source && in.items[place].page == page; }
  // Where a destination leads in the result, if the source says it leads to `page`.
  int expected(int page) const { return page >= 0 ? first[page] : -1; }
};

// A page and everything it draws has to be the same, apart from what was asked for.
class SamePage : public Twins {
 public:
  explicit SamePage(const Pair &p) : p_(p) {}
  std::set<QPDFObjGen> gone;  // annotations of pages that were left out

  void check(Object a, Object b, size_t number) {
    name_ = pageName(number);
    static const std::set<std::string> apart = {"/Parent", "/Rotate", "/CropBox", "/StructParents", "/B", "/Thumb", "/Annots", "/AA", "/DPart"};
    keys(a, b, apart);
    sameActions(a, b, "/AA");
    auto x = annotationsOf(a), y = annotationsOf(b);
    x.erase(std::remove_if(x.begin(), x.end(), [](Object &o) { return !isDict(o); }), x.end());
    y.erase(std::remove_if(y.begin(), y.end(), [](Object &o) { return !isDict(o); }), y.end());
    if (x.size() != y.size()) wrong("an annotation of " + name_ + " is missing");
    static const std::set<std::string> separate = {"/P", "/Parent", "/Popup", "/IRT", "/StructParent", "/Dest", "/A", "/AA", "/PA", "/DA", "/T", "/Kids", "/Q", "/V"};
    for (size_t i = 0; i < x.size(); i++) {
      keys(x[i], y[i], separate);
      if (Object t = x[i].getKey("/T"); !x[i].getKey("/Subtype").isNameAndEquals("/Widget")) same(t, y[i].getKey("/T"));
      for (const char *key : {"/Popup", "/IRT", "/Parent"}) {
        // Within the page, they have to belong to the same one as before.
        auto place = [&](std::vector<Object> &all, Object o) {
          for (size_t k = 0; k < all.size(); k++)
            if (o.isIndirect() && all[k].getObjGen() == o.getObjGen()) return int(k);
          return -1;
        };
        if (int k = place(x, x[i].getKey(key)); k >= 0 && place(y, y[i].getKey(key)) != k) wrong("a comment on " + name_ + " lost what it belongs to");
      }
      if (x[i].hasKey("/Dest") || y[i].hasKey("/Dest")) {
        const int page = p_.before.page(x[i].getKey("/Dest"));
        sameDestination(x[i].getKey("/Dest"), y[i].getKey("/Dest"), page);
      }
      for (const char *key : {"/A", "/PA"}) sameChain(x[i].getKey(key), y[i].getKey(key));
      sameActions(x[i], y[i], "/AA");
    }
  }

 protected:
  std::optional<bool> decide(Object a, Object b) override {
    if (!a.isIndirect()) return {};
    if (gone.count(a.getObjGen())) return b.isNull();
    auto page = p_.beforeIndex.find(a.getObjGen());
    if (page == p_.beforeIndex.end()) return {};
    auto now = p_.afterIndex.find(b.getObjGen());
    return now == p_.afterIndex.end() ? b.isNull() : p_.isPlaceOf(now->second, page->second);
  }
  bool skips(Object p, Object q, const std::string &key) override {
    if (key == "/StructParent" || key == "/StructParents" || (key == "/PieceInfo" && p_.drops)) return true;
    if (key != "/Resources" || !p_.drops) return false;
    lists_.emplace_back(p.getKey(key), q.getKey(key));
    return true;
  }

 private:
  void same(Object a, Object b) {
    if (auto why = differs(a, b); !why.empty()) wrong("on " + name_ + ", " + why);
  }
  void keys(Object a, Object b, const std::set<std::string> &apart) {
    std::set<std::string> all = a.getKeys();
    for (auto &k : b.getKeys()) all.insert(k);
    for (auto &k : all)
      if (!apart.count(k) && !skips(a, b, k)) same(a.getKey(k), b.getKey(k));
    // Resources may have become fewer, but not different.
    while (!lists_.empty()) {
      auto [p, q] = lists_.back();
      lists_.pop_back();
      if (q.isNull() && p.isNull()) continue;
      if (!isDict(p) || !isDict(q)) wrong("the resources of " + name_ + " changed");
      if (p.isIndirect() && q.isIndirect() && !compared_.emplace(p.getObjGen(), q.getObjGen()).second) continue;
      for (auto &[category, entries] : q.getDictAsMap()) {
        if (!isDict(entries)) {
          same(p.getKey(category), entries);
          continue;
        }
        for (auto &[key, value] : entries.getDictAsMap()) same(get(p.getKey(category), key), value);
      }
    }
  }

  static Object explicitForm(Object d, const Places &places) {
    for (int i = 0; i < 8; i++) {
      if (d.isName() || d.isString()) {
        auto found = places.named.find(d.isName() ? d.getName().substr(1) : d.getStringValue());
        if (found == places.named.end()) return Object::newNull();
        d = found->second;
      } else if (isDict(d)) {
        d = d.getKey("/D");
      } else {
        break;
      }
    }
    return d;
  }
  bool isLost(int page) const { return page == Places::kStray ? p_.in.books[p_.source]->leavesStrays : page >= 0 && p_.first[page] < 0; }

  void sameDestination(Object a, Object b, int page) {
    if (isLost(page)) {
      if (!b.isNull()) wrong("a link on " + name_ + " leads to a page that was left out");
      return;
    }
    if (page < 0) return;
    if (p_.after.page(b) != p_.expected(page)) wrong("a link on " + name_ + " leads to the wrong page");
    Object x = explicitForm(a, p_.before), y = explicitForm(b, p_.after);
    if (!isArray(x) || !isArray(y) || x.getArrayNItems() != y.getArrayNItems()) wrong("a link on " + name_ + " leads to the wrong place");
    for (int i = 1; i < x.getArrayNItems(); i++) same(x.getArrayItem(i), y.getArrayItem(i));
  }
  void sameChain(Object a, Object b) {
    std::vector<Object> x;
    for (auto &action : actionsFrom(a))
      if (!isLost(p_.before.pageOfAction(action))) x.push_back(action);
    auto y = actionsFrom(b);
    if (x.size() != y.size()) wrong("an action on " + name_ + " is missing");
    for (size_t i = 0; i < x.size(); i++) {
      Object s = x[i].getKey("/S");
      if (!s.isName() || !y[i].getKey("/S").isNameAndEquals(s.getName())) wrong("an action on " + name_ + " changed");
      if (s.isNameAndEquals("/GoTo")) {
        sameDestination(x[i].getKey("/D"), y[i].getKey("/D"), p_.before.pageOfAction(x[i]));
        continue;
      }
      // Fields can have new names.
      const bool namesFields = s.isNameAndEquals("/ResetForm") || s.isNameAndEquals("/SubmitForm") || s.isNameAndEquals("/Hide");
      keys(x[i], y[i], namesFields ? std::set<std::string>{"/Next", "/Fields", "/T"} : std::set<std::string>{"/Next"});
    }
  }
  void sameActions(Object a, Object b, const char *key) {
    Object x = a.getKey(key), y = b.getKey(key);
    std::set<std::string> events;
    if (isDict(x)) events = x.getKeys();
    if (isDict(y))
      for (auto &k : y.getKeys()) events.insert(k);
    for (auto &event : events) sameChain(get(x, event), get(y, event));
  }

  const Pair &p_;
  std::string name_;
  std::vector<std::pair<Object, Object>> lists_;
  std::set<std::pair<QPDFObjGen, QPDFObjGen>> compared_;
};

// The table of contents as qpdf sees it: titles and pages, in order and by level.
struct Title {
  int level, page;
  std::string text;
  bool operator==(const Title &) const = default;
};
void listTitles(const std::vector<Entry> &entries, int level, const std::function<int(int)> &page, std::vector<Title> &out) {
  for (auto &e : entries) {
    Object t = get(e.object, "/Title");
    out.push_back({level, page(e.page), t.isString() ? t.getStringValue() : ""});
    listTitles(e.kids, level + 1, page, out);
  }
}

// Form fields: which annotations belong to one, and its name and value.
struct Fields {
  std::set<QPDFObjGen> known;
  std::map<std::string, int> names;  // of the topmost fields

  std::set<QPDFObjGen> calculated;

  explicit Fields(QPDF &pdf) {
    Object form = pdf.getRoot().getKey("/AcroForm"), all = get(form, "/Fields");
    for (auto &f : listOf(get(form, "/CO"))) calculated.insert(f.getObjGen());
    if (!all.isArray()) return;
    auto todo = all.getArrayAsVector();
    for (auto &f : todo)
      if (Object t = get(f, "/T"); t.isString()) names[t.getUTF8Value()]++;
    while (!todo.empty()) {
      Object f = todo.back();
      todo.pop_back();
      if (!isDict(f) || !known.insert(f.getObjGen()).second) continue;
      if (Object kids = f.getKey("/Kids"); kids.isArray())
        for (auto &k : kids.getArrayAsVector()) todo.push_back(k);
    }
  }
  bool isCalculated(Object f) const {
    for (int i = 0; i < 100 && isDict(f); i++, f = f.getKey("/Parent"))
      if (calculated.count(f.getObjGen())) return true;
    return false;
  }
  static Object inherited(Object f, const char *key) {
    for (int i = 0; i < 100 && isDict(f); i++, f = f.getKey("/Parent"))
      if (f.hasKey(key)) return f.getKey(key);
    return Object::newNull();
  }
  // From the annotation up to the topmost name.
  static std::vector<std::string> path(Object f) {
    std::vector<std::string> out;
    for (int i = 0; i < 100 && isDict(f); i++, f = f.getKey("/Parent"))
      if (Object t = f.getKey("/T"); t.isString()) out.push_back(t.getUTF8Value());
    return out;
  }
  // A number may be added to the topmost name.
  static bool isSamePath(std::vector<std::string> a, std::vector<std::string> b, bool canChange) {
    if (a == b) return true;
    if (!canChange || a.size() != b.size() || a.empty() || b.back().rfind(a.back() + " ", 0) != 0) return false;
    a.pop_back(), b.pop_back();
    return a == b;
  }
  int doubles() const {
    int n = 0;
    for (auto &[name, count] : names) n += count - 1;
    return n;
  }
};

// The types of the tagged elements of a page, in the order of its marks.
std::vector<Object> marksOf(const std::map<long long, Object> &parents, Object page) {
  Object n = page.getKey("/StructParents");
  auto found = n.isInteger() ? parents.find(n.getIntValue()) : parents.end();
  return found != parents.end() && found->second.isArray() ? found->second.getArrayAsVector() : std::vector<Object>{};
}

std::map<long long, Object> parentsOf(QPDF &pdf) {
  auto all = readNumbers(get(pdf.getRoot().getKey("/StructTreeRoot"), "/ParentTree"));
  return {all.begin(), all.end()};
}

// The elements that hang in the tree. Programs also leave removed ones lying around.
std::set<QPDFObjGen> tagsIn(QPDF &pdf) {
  std::set<QPDFObjGen> out;
  std::vector<Object> todo{pdf.getRoot().getKey("/StructTreeRoot")};
  while (!todo.empty()) {
    Object e = todo.back();
    todo.pop_back();
    if (!isDict(e) || !e.isIndirect() || !out.insert(e.getObjGen()).second) continue;
    Object kids = e.getKey("/K");
    if (kids.isArray()) {
      for (auto &k : kids.getArrayAsVector()) todo.push_back(k);
    } else {
      todo.push_back(kids);
    }
  }
  return out;
}

struct Tags {
  std::map<long long, Object> parents;
  std::set<QPDFObjGen> attached;
  explicit Tags(QPDF &pdf) : parents(parentsOf(pdf)), attached(tagsIn(pdf)) {}

  Object of(Object annotation) const {
    Object n = annotation.getKey("/StructParent");
    auto found = n.isInteger() ? parents.find(n.getIntValue()) : parents.end();
    return found != parents.end() ? found->second : Object::newNull();
  }
};

void sameTag(const Tags &before, Object a, const Tags &after, Object b, const Pair &pair, int place) {
  const std::string name = pageName(size_t(place));
  if (!isDict(a) || !before.attached.count(a.getObjGen())) return;
  Object s = a.getKey("/S"), t = get(b, "/S");
  // A type gets a number when another document uses its name for something else.
  if (!s.isName() || !t.isName() || (s.getName() != t.getName() && t.getName().rfind(s.getName() + "_", 0) != 0))
    wrong("the tags of " + name + " changed");
  if (!after.attached.count(b.getObjGen())) wrong("the tags of " + name + " lost their place");
  auto page = pair.beforeIndex.find(a.getKey("/Pg").getObjGen());
  auto now = pair.afterIndex.find(b.getKey("/Pg").getObjGen());
  // An element can begin on a page that was left out.
  const bool isHere = page != pair.beforeIndex.end() && pair.isPlaceOf(place, page->second);
  if (isHere ? now == pair.afterIndex.end() || now->second != place
             : page != pair.beforeIndex.end() && !(now == pair.afterIndex.end() ? pair.first[page->second] < 0 : pair.isPlaceOf(now->second, page->second)))
    wrong("the tags of " + name + " belong to another page");
  for (const char *key : {"/T", "/Lang", "/Alt", "/ActualText", "/E"})
    if (Object t = b.getKey(key); t.isString() && a.hasKey(key) && !Twins().differs(a.getKey(key), t).empty()) wrong("the tags of " + name + " changed");
    else if (!pair.drops && a.hasKey(key) && t.isNull()) wrong("the tags of " + name + " changed");
}

struct Digest {
  size_t size, hash;
  auto operator<=>(const Digest &) const = default;
};
Digest digestOf(Object stream) {
  auto data = stream.getRawStreamData();
  std::string_view s(reinterpret_cast<const char *>(data->getBuffer()), data->getSize());
  return {s.size(), std::hash<std::string_view>{}(s)};
}

// What belongs only to the left-out pages must not be in the result, by whatever way it could have got there.
struct LeftOut {
  std::set<Digest> streams, allowedStreams;
  std::set<std::string> texts, allowedTexts, names;

  // The strings in a value, without following references. Names of places don't count as text that may stay.
  static void collect(Object o, std::set<std::string> &out, int depth = 0, bool skipsNames = false) {
    if (depth > 100 || (depth > 0 && o.isIndirect())) return;
    if (o.isString()) out.insert(o.getStringValue());
    if (o.isStream()) o = o.getDict();
    if (o.isArray())
      for (auto &v : o.getArrayAsVector()) collect(v, out, depth + 1, skipsNames);
    else if (o.isDictionary())
      for (auto &[key, v] : o.getDictAsMap())
        if (!skipsNames || (key != "/Names" && key != "/Limits" && key != "/Dest" && key != "/D")) collect(v, out, depth + 1, skipsNames);
  }

  void add(QPDF &pdf, const std::vector<Object> &pages, const Pair &pair, const std::vector<char> &kept, bool extract, bool attachments) {
    Object root = pdf.getRoot();
    Drawn stays, goes;
    std::map<QPDFObjGen, Object> gone;
    std::set<QPDFObjGen> here;
    for (size_t i = 0; i < pages.size(); i++) {
      (kept[i] ? stays : goes).add(pages[i]);
      for (auto &a : annotationsOf(pages[i]))
        if (kept[i]) here.insert(a.getObjGen());
    }
    for (size_t i = 0; i < pages.size(); i++)
      if (!kept[i])
        for (auto &a : annotationsOf(pages[i]))
          if (!here.count(a.getObjGen())) gone.emplace(a.getObjGen(), a);
    if (!extract)
      for (const char *key : {"/Templates", "/Pages"})
        for (auto &[name, page] : readNames(get(root.getKey("/Names"), key))) stays.add(page);
    // Pictures of a left-out page can also be files of the document.
    for (auto &[name, file] : readNames(get(root.getKey("/Names"), "/EmbeddedFiles")))
      if (Object data = get(file, "/EF"); isDict(data))
        for (auto &[key, stream] : data.getDictAsMap())
          if (stream.isStream()) (attachments ? stays : goes).streams.emplace(stream.getObjGen(), stream);
    for (auto &[id, s] : stays.streams) allowedStreams.insert(digestOf(s));
    for (auto &[id, s] : goes.streams)
      if (!stays.streams.count(id)) streams.insert(digestOf(s));

    // Fields without an annotation that stays.
    std::set<QPDFObjGen> seen;
    std::function<bool(Object, int)> isGone = [&](Object f, int depth) {
      if (!isDict(f) || depth > 100 || !seen.insert(f.getObjGen()).second) return false;
      auto kids = listOf(f.getKey("/Kids"));
      if (kids.empty()) return gone.count(f.getObjGen()) > 0;
      bool all = true;
      for (auto &k : kids) all &= isGone(k, depth + 1);
      if (all) gone.emplace(f.getObjGen(), f);
      return all;
    };
    for (auto &f : listOf(get(root.getKey("/AcroForm"), "/Fields"))) isGone(f, 0);
    // Entries of the table of contents.
    auto stillThere = [&](int page) { return kept[page] != 0; };
    std::function<void(const std::vector<Entry> &)> entries = [&](const std::vector<Entry> &list) {
      for (auto &e : list) {
        if (!keepsEntry(e, stillThere, extract)) gone.emplace(e.object.getObjGen(), e.object);
        entries(e.kids);
      }
    };
    entries(readOutline(root.getKey("/Outlines"), pair.before));
    // Tags that say themselves that they belong to such a page.
    auto isOnGonePage = [&](Object o) {
      auto page = pair.beforeIndex.find(get(o, "/Pg").getObjGen());
      return page != pair.beforeIndex.end() && !kept[page->second];
    };
    for (auto &o : pdf.getAllObjects()) {
      if (!o.isDictionary() || !o.hasKey("/S") || !isOnGonePage(o)) continue;
      bool all = true;
      for (auto &k : listOf(o.getKey("/K"))) all &= !isDict(k) || (!k.hasKey("/S") && (!k.hasKey("/Pg") || isOnGonePage(k)));
      if (all) gone.emplace(o.getObjGen(), o);
    }
    for (auto &[name, value] : pair.before.named)
      if (int page = pair.before.page(value); page >= 0 && !kept[page]) names.insert(name);
      else allowedTexts.insert(name);
    for (auto &[id, o] : gone) {
      collect(o, texts);
      if (Object v = get(o, "/V"); isDict(v)) collect(v, texts);  // who signed, and why
    }
    for (auto &o : pdf.getAllObjects())
      if (!gone.count(o.getObjGen())) collect(o, allowedTexts, 0, true);
  }

  void check(QPDF &result, bool isAlone) const {
    std::set<std::string> inside;
    for (auto &o : result.getAllObjects()) {
      collect(o, inside);
      if (!o.isStream()) continue;
      Digest d = digestOf(o);
      // Tiny ones, such as "q" or "Q", are everywhere.
      if (d.size >= 24 && streams.count(d) && !allowedStreams.count(d)) wrong("it still contains part of a page that was left out");
    }
    // Another document may have the same names.
    for (auto &name : names)
      if (isAlone && name.size() >= 6 && inside.count(name) && !allowedTexts.count(name)) wrong("it still contains the name of a place on a page that was left out");
    for (auto &t : texts)
      if (t.size() >= 6 && inside.count(t) && !allowedTexts.count(t)) wrong("it still contains text that belongs to a page that was left out");
  }
};

int layerCount(QPDF &pdf) { return int(listOf(get(pdf.getRoot().getKey("/OCProperties"), "/OCGs")).size()); }

// 1 shown, 0 hidden, -1 not a layer of this document.
int isShown(QPDF &pdf, Object layer) {
  Object all = pdf.getRoot().getKey("/OCProperties"), view = get(all, "/D");
  auto has = [&](Object list) {
    for (auto &o : listOf(list))
      if (o.getObjGen() == layer.getObjGen()) return true;
    return false;
  };
  if (!has(get(all, "/OCGs"))) return -1;
  return get(view, "/BaseState").isNameAndEquals("/OFF") ? has(get(view, "/ON")) : !has(get(view, "/OFF"));
}

// Layers that the contents of a page switch on and off, by the name in its resources.
std::map<std::string, Object> layersOf(Object page) {
  std::map<std::string, Object> out;
  if (Object all = get(get(page, "/Resources"), "/Properties"); isDict(all))
    for (auto &[key, o] : all.getDictAsMap())
      if (o.isIndirect() && get(o, "/Type").isNameAndEquals("/OCG")) out.emplace(key, o);
  return out;
}

// Returns where the entries of each table of contents led, by book.
std::map<int, std::vector<int>> checkStructure(const PagesCheck &in) {
  std::map<int, std::vector<int>> chapters;
  QPDF after;
  try {
    openPdf(after, *in.result, "");
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &) {
    wrong("it can't be opened");
  }
  auto pages = after.getAllPages();
  if (pages.size() != in.items.size()) wrong("it has the wrong number of pages");
  const auto index = indexOf(pages);
  Places places;
  places.read(after, pages);
  const Tags tags(after);
  const Fields fields(after);
  std::set<QPDFObjGen> threads;
  for (auto &t : listOf(after.getRoot().getKey("/Threads"))) threads.insert(t.getObjGen());

  int doubles = 0, layers = 0, rP = 0, rR = 0, used = 0;
  const bool isEncrypted = after.isEncrypted(rR, rP);
  LeftOut leftOut;
  bool anyLeftOut = false, fewerLayers = false;
  std::vector<Title> titles;
  std::vector<std::pair<int, std::vector<Title>>> added;
  for (auto &book : in.books) {
    const bool isUsed = std::any_of(in.items.begin(), in.items.end(), [&](auto &it) { return it.source == book->number; });
    if (!isUsed && book->number > 0) continue;
    used++;
    QPDF before;
    openPdf(before, *book->bytes, "");
    if (book->number == 0) {
      int p = 0, r = 0;
      if (before.isEncrypted(r, p) != isEncrypted || p != rP || r != rR) wrong("its protection changed");
    }
    before.getAllPages();
    before.pushInheritedAttributesToPage();
    auto sources = before.getAllPages();
    Pair pair{in, book->number, book->drops, {}, places, indexOf(sources), index, std::vector<int>(sources.size(), -1)};
    pair.before.read(before, sources);
    for (size_t i = in.items.size(); i-- > 0;)
      if (in.items[i].source == book->number) pair.first[in.items[i].page] = int(i);
    const Fields sourceFields(before);
    doubles += sourceFields.doubles();
    layers += layerCount(before);
    fewerLayers |= book->drops;
    const Tags sourceTags(before);
    SamePage same(pair);
    for (size_t i = 0; i < sources.size(); i++)
      if (!book->kept[i])
        for (auto &a : annotationsOf(sources[i])) same.gone.insert(a.getObjGen());
    for (size_t i = 0; i < sources.size(); i++)
      if (book->kept[i])
        for (auto &a : annotationsOf(sources[i])) same.gone.erase(a.getObjGen());
    for (size_t i = 0; i < in.items.size(); i++) {
      if (in.items[i].source != book->number) continue;
      Object a = sources[in.items[i].page], b = pages[i];
      const bool isFirst = pair.first[in.items[i].page] == int(i);
      same.check(a, b, i);
      // Fields keep their value and their place in the form.
      auto x = annotationsOf(a), y = annotationsOf(b);
      x.erase(std::remove_if(x.begin(), x.end(), [](Object &o) { return !isDict(o); }), x.end());
      for (size_t k = 0; k < x.size() && k < y.size(); k++) {
        if (!x[k].getKey("/Subtype").isNameAndEquals("/Widget") || !sourceFields.known.count(x[k].getObjGen())) continue;
        if (!fields.known.count(y[k].getObjGen())) wrong("a form field on " + pageName(i) + " is no longer part of the form");
        if (!Fields::isSamePath(Fields::path(x[k]), Fields::path(y[k]), book->number > 0 || !isFirst)) wrong("a form field on " + pageName(i) + " changed its name");
        if (sourceFields.isCalculated(x[k]) && !fields.isCalculated(y[k])) wrong("a form field on " + pageName(i) + " is no longer calculated");
        for (const char *key : {"/FT", "/Ff", "/V"}) {
          Object p = Fields::inherited(x[k], key), q = Fields::inherited(y[k], key);
          // A signature refers to the whole document, so only its own data counts.
          if (isDict(p)) p = p.getKey("/Contents"), q = get(q, "/Contents");
          if (!Twins().differs(p, q).empty()) wrong("a form field on " + pageName(i) + " changed its value");
        }
      }
      if (isFirst)
        for (auto &bead : listOf(a.getKey("/B")))
          if (isDict(bead) && threads.empty()) wrong("an article on " + pageName(i) + " is missing");
      for (auto &[name, layer] : layersOf(b)) {
        Object old = get(get(get(a, "/Resources"), "/Properties"), name);
        if (isShown(before, old) != isShown(after, layer)) wrong("a layer on " + pageName(i) + " changed");
      }
      if (book->warnings & QC_PAGES_WARN_TAGS) continue;
      for (size_t k = 0; k < x.size() && k < y.size(); k++) sameTag(sourceTags, sourceTags.of(x[k]), tags, tags.of(y[k]), pair, int(i));
      auto marks = marksOf(sourceTags.parents, a), newMarks = marksOf(tags.parents, b);
      newMarks.resize(marks.size(), Object::newNull());
      for (size_t k = 0; k < marks.size(); k++) sameTag(sourceTags, marks[k], tags, newMarks[k], pair, int(i));
    }
    leftOut.add(before, sources, pair, book->kept, in.extract, book->keepsAttachments);
    anyLeftOut |= book->drops;

    std::vector<Entry> entries = readOutline(before.getRoot().getKey("/Outlines"), pair.before);
    std::function<void(std::vector<Entry> &)> trim = [&](std::vector<Entry> &list) {
      std::vector<Entry> rest;
      for (auto &e : list) {
        if (book->drops && !keepsEntry(e, [&](int page) { return book->kept[page] != 0; }, in.extract)) continue;
        trim(e.kids);
        rest.push_back(std::move(e));
      }
      list = std::move(rest);
    };
    std::vector<Title> own;
    listTitles(entries, 0, [](int page) { return page; }, own);
    for (auto &t : own) chapters[book->number].push_back(std::max(t.page, -1));
    own.clear();
    trim(entries);
    listTitles(entries, 0, [&](int page) { return pair.expected(page); }, own);
    if (book->number == 0) titles = std::move(own);
    else if (auto start = in.outlineStarts.find(book->number); start != in.outlineStarts.end()) added.emplace_back(start->second, std::move(own));
    else if (!own.empty()) wrong("its table of contents is incomplete");
  }
  if (anyLeftOut) leftOut.check(after, used == 1);
  if (after.anyWarnings()) wrong("it isn't a well-formed file");
  if (fields.doubles() > doubles) wrong("two form fields have the same name");
  if (fewerLayers ? layerCount(after) > layers : layerCount(after) != layers) wrong("its layers changed");

  std::sort(added.begin(), added.end(), [](auto &a, auto &b) { return a.first < b.first; });
  for (auto &[start, list] : added) {
    // `start` counts entries of the first level.
    size_t at = 0;
    for (int top = 0; at < titles.size(); at++)
      if (titles[at].level == 0 && top++ == start) break;
    titles.insert(titles.begin() + long(at), list.begin(), list.end());
  }
  std::vector<Title> result;
  listTitles(readOutline(after.getRoot().getKey("/Outlines"), places), 0, [](int page) { return std::max(page, -1); }, result);
  if (result != titles) wrong("its table of contents changed");
  return chapters;
}

// ---- The looks, in PDFium --------------------------------------------------

std::string utf16(const std::string &ascii) {
  std::string out;
  for (char c : ascii) out += c, out += '\0';
  return out;
}

struct NewPlaces {
  const PagesCheck &in;
  // The first place of a source page in the result, or -1.
  std::map<std::pair<int, int>, int> first;
  explicit NewPlaces(const PagesCheck &c) : in(c) {
    for (size_t i = 0; i < in.items.size(); i++) first.emplace(std::make_pair(in.items[i].source, in.items[i].page), int(i));
  }
  int operator()(int source, int page) const {
    auto found = first.find({source, page});
    return found == first.end() ? -1 : found->second;
  }
};

std::vector<Chapter> expectedOutline(const PagesCheck &in, const NewPlaces &place, int source, std::vector<Chapter> all) {
  std::function<std::vector<Chapter>(std::vector<Chapter> &)> keep = [&](std::vector<Chapter> &list) {
    std::vector<Chapter> out;
    for (auto &c : list) {
      const bool hadKids = !c.kids.empty(), led = c.page >= 0;
      c.kids = keep(c.kids);
      if (led) c.page = place(source, c.page);
      const bool stays = c.page >= 0 || !c.kids.empty() || (!led && !hadKids && (!in.extract || c.hasAction));
      if (stays || !in.books[source]->drops) out.push_back(std::move(c));
    }
    return out;
  };
  return keep(all);
}

void sameOutline(const std::vector<Chapter> &a, const std::vector<Chapter> &b) {
  if (a.size() != b.size()) wrong("its table of contents is incomplete");
  for (size_t i = 0; i < a.size(); i++) {
    if (a[i].title != b[i].title) wrong("its table of contents changed");
    if (a[i].page != b[i].page) wrong("an entry of its table of contents leads to the wrong page");
    sameOutline(a[i].kids, b[i].kids);
  }
}

void sameLinks(const std::vector<Link> &a, const std::vector<Link> &b, int source, const NewPlaces &place, const std::string &name) {
  if (a.size() != b.size()) wrong("a link on " + name + " is missing");
  for (size_t i = 0; i < a.size(); i++) {
    const int target = a[i].page < 0 ? -1 : place(source, a[i].page);
    const FS_RECTF &p = a[i].area, &q = b[i].area;
    if (p.left != q.left || p.top != q.top || p.right != q.right || p.bottom != q.bottom) wrong("a link on " + name + " moved");
    // Where it led is gone, and another action may have come forward. Or PDFium didn't find the place by its name and
    // now does. Both are compared in checkStructure.
    if ((a[i].page >= 0) != (target >= 0) || (a[i].page < 0 && b[i].page >= 0)) continue;
    if (b[i].page != target || a[i].address != b[i].address || (target >= 0 && a[i].view != b[i].view) || a[i].leads != b[i].leads)
      wrong("a link on " + name + " leads to the wrong place");
  }
}

void checkPage(const PagesCheck &in, Papers &papers, const NewPlaces &place, size_t i, const std::vector<std::pair<Frame, Frame>> &frames, qc_pages_result &out) {
  const qc_page_item &item = in.items[i];
  Paper &after = *papers.result;
  const std::string name = pageName(i);
  if (!after.open(int(i))) wrong(name + " can't be opened");
  const double w = after.width(), h = after.height();
  if (item.source < 0) {
    const bool sideways = item.turn % 180 != 0;
    if (std::fabs(w - (sideways ? item.height : item.width)) > 0.1 || std::fabs(h - (sideways ? item.width : item.height)) > 0.1)
      wrong(name + " has the wrong size");
    if (!after.letters().empty()) wrong(name + " isn't blank");
    return;
  }
  Paper &before = papers.source(in, item.source);
  auto direction = [&](int source) { return get(in.books[source]->pdf.getRoot().getKey("/ViewerPreferences"), "/Direction").isNameAndEquals("/R2L"); };
  const bool isReadOtherwise = direction(item.source) != direction(0);
  auto cantTell = [&] {
    return PagesFailure{QC_PAGES_DAMAGED, "Page " + std::to_string(item.page + 1) + " of this file can't be drawn, so a copy of it couldn't be checked.", item.source};
  };
  if (!before.doc() || !before.open(item.page)) throw cantTell();
  const double sourceW = before.width(), sourceH = before.height();
  // Nothing of such a page shows, before or after.
  const bool isVisible = sourceW > 0 && sourceH > 0;
  if (!isVisible) out.warnings |= QC_PAGES_WARN_DAMAGED;
  const int turned = FPDFPage_GetRotation(before.page());
  if (item.turn % 360 || item.crop != QC_CROP_KEEP) {
    const auto &[own, f] = frames[i];
    const bool sideways = f.rotate % 180 != 0;
    const double wantedW = sideways ? f.y1 - f.y0 : f.x1 - f.x0, wantedH = sideways ? f.x1 - f.x0 : f.y1 - f.y0;
    if (FPDFPage_GetRotation(after.page()) != ((turned + item.turn / 90) % 4 + 4) % 4) wrong(name + " is turned the wrong way");
    if (std::fabs(w - wantedW) > 0.02 || std::fabs(h - wantedH) > 0.02) wrong(name + " has the wrong size");
    // Undone in memory, it has to look exactly as it did.
    FPDFPage_SetRotation(after.page(), turned);
    if (item.crop != QC_CROP_KEEP) {
      FPDFPage_SetCropBox(after.page(), float(own.x0), float(own.y0), float(own.x1), float(own.y1));
    }
  }
  if (isVisible && (after.width() != sourceW || after.height() != sourceH)) wrong(name + " changed its size");
  auto x = before.letters(), y = after.letters();
  if (x != y && isReadOtherwise) {
    // PDFium reads by the direction that is set for the whole document: it orders letters by it, adds or leaves out
    // spaces, and mirrors brackets. The contents themselves were compared byte by byte.
    static const std::map<unsigned, unsigned> opening = {{')', '('}, {']', '['}, {'}', '{'}, {'>', '<'}, {0xBB, 0xAB}, {0x203A, 0x2039}};
    for (auto *list : {&x, &y}) {
      list->erase(std::remove_if(list->begin(), list->end(), [](auto &l) { return l.isGenerated || isSpace(l.code); }), list->end());
      for (auto &l : *list)
        if (auto pair = opening.find(l.code); pair != opening.end()) l.code = pair->second;
      std::sort(list->begin(), list->end());
    }
  }
  if (x != y) wrong("the text of " + name + " changed");
  if (isVisible) {
    constexpr double kMostPixels = 1.5e6;
    const double scale = std::min(1.0, std::sqrt(kMostPixels / (sourceW * sourceH)));
    const int pw = int(std::clamp(std::ceil(sourceW * scale), 1.0, 16000.0)), ph = int(std::clamp(std::ceil(sourceH * scale), 1.0, 16000.0));
    auto p = before.draw(pw, ph), q = after.draw(pw, ph);
    if (p.empty()) throw cantTell();
    if (p != q) wrong(name + " looks different");
  }
  auto links = before.links();
  sameLinks(links, after.links(), item.source, place, name);
  out.links_checked += int(links.size());
}

}  // namespace

void checkPages(const PagesCheck &in, qc_pages_result &out) {
  const auto chapterPages = checkStructure(in);
  const NewPlaces place(in);
  std::vector<std::pair<Frame, Frame>> frames(in.items.size());  // in the source, and as asked for
  for (auto &book : in.books) {
    bool needed = false;
    for (auto &it : in.items) needed |= it.source == book->number && (it.turn % 360 || it.crop != QC_CROP_KEEP);
    if (!needed) continue;
    QPDF before;
    openPdf(before, *book->bytes, "");
    before.getAllPages();
    before.pushInheritedAttributesToPage();
    auto sources = before.getAllPages();
    for (size_t i = 0; i < in.items.size(); i++)
      if (in.items[i].source == book->number) {
        Object page = sources[in.items[i].page];
        frames[i] = {frameOf(page), framed(page, in.items[i])};
      }
  }

  Papers papers;
  {
    Guard g(engineLock());
    papers.result = std::make_unique<Paper>(in.result);
    if (!papers.result->doc()) wrong("PDFium can't open it");
    if (papers.result->pageCount() != int(in.items.size())) wrong("it has the wrong number of pages");
    // The table of contents, attached files and page labels.
    std::vector<Chapter> chapters;
    std::vector<std::pair<int, std::vector<Chapter>>> added;
    int files = 0;
    bool isOutlineClear = true;
    const bool labelled = std::any_of(in.books.begin(), in.books.end(), [&](auto &b) {
      return !b->labels.empty() && std::any_of(in.items.begin(), in.items.end(), [&](auto &it) { return it.source == b->number; });
    });
    std::vector<std::string> labels(in.items.size());
    for (size_t i = 0; i < labels.size(); i++)
      if (labelled && in.items[i].source >= 0) labels[i] = utf16(std::to_string(i + 1));
    for (auto &book : in.books) {
      const bool isUsed = std::any_of(in.items.begin(), in.items.end(), [&](auto &it) { return it.source == book->number; });
      if (!isUsed && book->number > 0) continue;
      Paper &source = papers.source(in, book->number);
      if (!source.doc()) throw PagesFailure{QC_PAGES_DAMAGED, "This file is damaged, so a copy of its pages can't be checked.", book->number};
      if (book->keepsAttachments) files += FPDFDoc_GetAttachmentCount(source.doc());
      auto all = source.outline();
      std::vector<int> led;
      std::function<void(const std::vector<Chapter> &)> list = [&](const std::vector<Chapter> &chapters) {
        for (auto &c : chapters) led.push_back(c.page), list(c.kids);
      };
      list(all);
      auto known = chapterPages.find(book->number);
      // PDFium doesn't find every place by its name.
      isOutlineClear &= led == (known == chapterPages.end() ? std::vector<int>{} : known->second);
      auto own = expectedOutline(in, place, book->number, std::move(all));
      if (book->number == 0) chapters = std::move(own);
      else if (auto start = in.outlineStarts.find(book->number); start != in.outlineStarts.end()) added.emplace_back(start->second, std::move(own));
      else if (!own.empty()) wrong("its table of contents is incomplete");
      if (!book->labels.empty())
        for (size_t i = 0; i < labels.size(); i++)
          if (in.items[i].source == book->number) labels[i] = source.label(in.items[i].page);
    }
    std::sort(added.begin(), added.end(), [](auto &a, auto &b) { return a.first < b.first; });
    for (auto &[start, list] : added) {
      if (start > int(chapters.size())) wrong("its table of contents is incomplete");
      chapters.insert(chapters.begin() + start, std::make_move_iterator(list.begin()), std::make_move_iterator(list.end()));
    }
    if (isOutlineClear) sameOutline(chapters, papers.result->outline());
    if (FPDFDoc_GetAttachmentCount(papers.result->doc()) != files) wrong("an attached file is missing");
    for (size_t i = 0; i < labels.size(); i++)
      if (papers.result->label(int(i)) != labels[i]) wrong("the label of " + pageName(i) + " changed");
  }
  const int count = int(in.items.size());
  for (int i = 0; i < count; i++) {
    {
      Guard g(engineLock());
      checkPage(in, papers, place, size_t(i), frames, out);
    }
    out.pages_checked = i + 1;
    if (in.progress && in.progress(in.context, i + 1, count)) throw PagesFailure{QC_PAGES_CANCELLED, "Cancelled."};
  }
}

}  // namespace qc
