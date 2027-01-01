#pragma once
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <qpdf/QPDF.hh>
#include <set>
#include <string>
#include <vector>

#include "files.h"
#include "quire_pages.h"

namespace qc {

using Object = QPDFObjectHandle;

struct PagesFailure {
  qc_pages_status status;
  std::string message;
  int source = -1;
};

// ---- Helpers for the trees inside a PDF (pages_tree.cpp) -------------------

inline bool isArray(Object o) { return o.isInitialized() && o.isArray(); }
inline bool isDict(Object o) { return o.isInitialized() && o.isDictionary(); }
// The value of a key, or null if `o` has no keys at all.
Object get(Object o, const std::string &key);

// The entries of a name tree or a number tree, in the file's order. Loops and broken nodes are left out.
std::vector<std::pair<std::string, Object>> readNames(Object tree);
std::vector<std::pair<long long, Object>> readNumbers(Object tree);
Object writeNames(QPDF &pdf, std::vector<std::pair<std::string, Object>> entries);
Object writeNumbers(QPDF &pdf, std::vector<std::pair<long long, Object>> entries);

// Every dictionary in the file, also direct ones and those of streams.
void eachDictionary(QPDF &pdf, const std::function<void(Object)> &visit);

// "name", or "name 2", "name 3" ... if it is taken. Adds the result to `taken`.
std::string freeName(const std::string &name, std::set<std::string> &taken);

// What content streams use of the resources they share: the names they mention, such as /F1 or /Im3, and those that
// things drawn without resources of their own mention. Empty if one of them can't be read.
std::optional<std::set<std::string>> namesUsed(const std::vector<Object> &streams, Object resources);
std::vector<Object> contentsOf(Object page);

// The looks of an annotation, in all its states, with the icons of a button.
std::vector<Object> looksOf(Object annotation);

// Streams that belong to a page: its contents, images, masks, forms, patterns and drawn letters, the looks of its
// annotations and the files attached to them.
struct Drawn {
  std::map<QPDFObjGen, Object> streams;
  void add(Object page);

 private:
  void use(const std::vector<Object> &contents, Object resources, int depth);
  void stream(Object s, int depth);
};

// Compares two values with everything below them. Subclasses decide where to stop.
class Twins {
 public:
  virtual ~Twins() = default;
  // Empty if they are alike, else what differs.
  std::string differs(Object a, Object b);

 protected:
  // Before anything else is compared: true or false to decide, nothing to go on.
  virtual std::optional<bool> decide(Object, Object) { return {}; }
  virtual bool skips(Object, Object, const std::string &) { return false; }

 private:
  std::set<std::pair<QPDFObjGen, QPDFObjGen>> seen_;
};

// Where links lead.
class Places {
 public:
  void read(QPDF &pdf, const std::vector<Object> &pages);
  // The page of a destination in any of its forms, -1 if it has none, or kStray.
  int page(Object destination) const;
  // A page that exists, but isn't among the document's pages.
  static constexpr int kStray = -2;
  // The same for an action or an outline entry.
  int pageOfAction(Object action) const;
  int pageOfEntry(Object entry) const;
  // By name, from both kinds of lists.
  std::map<std::string, Object> named;

 private:
  std::map<QPDFObjGen, int> index_;
  int count_ = 0;
};

struct Entry {  // of an outline
  Object object;
  int page = -1;
  std::vector<Entry> kids;
};
constexpr int kDeepestOutline = 100;
// `cut` is set if entries below the deepest level were left out.
std::vector<Entry> readOutline(Object root, const Places &places, bool *cut = nullptr);
void writeOutline(QPDF &pdf, std::vector<Entry> &entries);
bool keepsEntry(const Entry &e, const std::function<bool(int)> &kept, bool extract);
// The page an entry or the first below it leads to, or -1.
int firstPage(const Entry &e);

// An action and those that follow it, in the order in which they run.
std::vector<Object> actionsFrom(Object action);

std::vector<Object> listOf(Object o);  // the items, or a single value as a list
std::vector<Object> annotationsOf(Object page);

// Gives fields their new names where actions in an annotation mention them. The actions are copied.
void renameInActions(Object annotation, const std::map<std::string, std::string> &names);
// The same for one action, in place.
void renameInAction(Object action, const std::map<std::string, std::string> &names);

// ---- One source (pages_book.cpp) -------------------------------------------

class Book {
 public:
  Book(int number, const char *path);

  const int number;
  Bytes bytes;
  QPDF pdf;
  std::vector<Object> pages;
  std::vector<Object> labels;   // one per page; empty if the file has none
  std::vector<char> kept;       // pages that are used
  bool drops = false;           // some aren't
  bool encrypted = false, owner = true, isSigned = false;
  bool canChange = true, canCrop = true, canCopy = true, isRestricted = false;
  bool compact = false;         // uses object streams
  bool keepsAttachments = true;
  bool leavesStrays = false;    // pages that exist, but aren't among the document's, stay behind
  uint32_t warnings = 0;
  Places places;

  // Takes everything out that belongs only to pages that aren't used.
  void trim(bool extract);
  // The pages for a list of page numbers. The second time a page is used, it is a copy with its own annotations, fields
  // and tags. `pause` is called in between and may throw.
  std::vector<Object> take(const std::vector<int> &numbers, const std::function<void()> &pause);

 private:
  struct Tags;
  void cutLinks();
  void trimOutline(bool extract);
  void trimNames();
  void trimFields(bool extract);
  void trimTags();
  void trimThreads();
  void trimCatalog(bool extract);
  void trimLayers();
  void trimResources();
  Object copyPage(Object page);
  void copyFields(std::map<QPDFObjGen, Object> &twins);
  void copyTags(Object page, Object copy, std::map<QPDFObjGen, Object> &twins);
  void forget(Object o);

  std::set<QPDFObjGen> gone_;
  std::set<std::string> fieldNames_;
  // While pages are copied. They are written once, at the end.
  struct Copies {
    std::vector<Object> fields, order;
    std::set<QPDFObjGen> calculated;
    std::map<long long, Object> parents;
    long long nextParent = 0;
    std::map<QPDFObjGen, std::vector<Object>> tagged;  // elements by page, if the file has no list of parents
  } copies_;
};

// ---- Putting them together (pages_join.cpp) --------------------------------

// Brings the chosen pages of other books, and what belongs to them, into the first one.
class Joiner {
 public:
  // `position` gives the first place of a page in the result, or -1.
  Joiner(Book &base, std::function<int(int book, int page)> position);
  ~Joiner();
  // Returns the pages as objects of the first book. `book` has to stay until the result is written.
  std::vector<Object> add(Book &book, const std::vector<Object> &pages);
  // Call once, after the last book. Returns where the outline of each book starts in the joined one.
  std::map<int, int> joinOutlines();

 private:
  class Graft;
  struct Chapters {
    int book, position;
    std::vector<Entry> entries;
  };
  struct Renumbered {  // tags, ready to be copied
    std::vector<Object> top;
    std::vector<std::pair<long long, Object>> parents;
    std::vector<std::pair<std::string, Object>> ids;
    long long next = 0;
  };
  void renameDestinations(Book &b);
  Renumbered renumberTags(Book &b);
  void joinNames(Book &b, Graft &graft);
  void joinFields(Book &b, Graft &graft);
  void joinTags(Book &b, Graft &graft, const Renumbered &tags);
  void joinLayers(Book &b, Graft &graft);

  Book &base_;
  std::function<int(int, int)> position_;
  std::vector<std::unique_ptr<Graft>> grafts_;
  std::vector<Chapters> chapters_;
  std::set<std::string> destinations_;
};

// One label per page of the result; null for a page that is numbered by its place.
void writeLabels(QPDF &pdf, std::vector<Object> labels);

// ---- Checking (pages_check.cpp) --------------------------------------------

struct PagesCheck {
  const std::vector<std::unique_ptr<Book>> &books;  // only their bytes and flags are used
  const std::vector<qc_page_item> &items;
  const Bytes &result;
  bool extract;
  std::map<int, int> outlineStarts;
  qc_pages_progress progress;
  void *context;
};
void checkPages(const PagesCheck &check, qc_pages_result &out);

// The box a page is shown in, as PDFium sees it, and its rotation.
struct Frame {
  double x0 = 0, y0 = 0, x1 = 612, y1 = 792;
  int rotate = 0;
};
Frame frameOf(Object page, bool whole = false);
// The part of a page that an item shows.
Frame framed(Object page, const qc_page_item &item);

}  // namespace qc
