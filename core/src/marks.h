#pragma once
#include <cstring>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <qpdf/QPDF.hh>
#include <set>
#include <string>
#include <vector>

#include "doc.h"
#include "quire_marks.h"
#include "smooth.h"
#include "view.h"

namespace qc {

using Object = QPDFObjectHandle;

struct MarksFailure {
  qc_status status;
  std::string message;
};

// ---- What a mark looks like (marks_shape.cpp) ------------------------------

// Positions are on the page as displayed.
struct Mark {
  qc_mark_kind kind = QC_MARK_OTHER;
  std::string id, text, author;
  std::vector<Point> points;
  std::vector<int> lengths;
  uint32_t color = 0;
  double opacity = 1, width = 1, modified = 0;
  bool multiply = false;
  // A stamp that is new.
  Path steps;
  double boxWidth = 0, boxHeight = 0;
  const uint8_t *image = nullptr;  // the caller's
  size_t imageSize = 0;
  int imageWidth = 0, imageHeight = 0;
};

struct Layer {
  Path path;
  double pen = 0;  // 0 to fill it
  uint32_t color = 0;
};
struct Drawing {
  std::vector<Layer> layers;  // from the lowest
  double opacity = 1;
  bool multiply = false;
  Rect box() const;  // with the width of the lines
};

// What a caller put into an enum, which can be anything.
template <class E>
int number(const E &e) {
  int n = 0;
  static_assert(sizeof n == sizeof e);
  memcpy(&n, &e, sizeof n);
  return n;
}
qc_mark_kind kindOf(const qc_mark &mark);  // throws MarksFailure if there is no such kind

// Takes over what `fields` says (QC_MARK_*), or everything. Throws MarksFailure if it makes no sense.
constexpr uint32_t kWholeMark = ~0u;
Mark readCaller(const qc_mark &in, uint32_t fields, qc_mark_kind kind);
// Without anything for a stamp that is a picture, and for OTHER.
Drawing drawMark(const Mark &mark);
// The same lines, cut into pieces where programs would leave gaps in them.
Drawing drawForFile(const Mark &mark);
// The line of an underline and the like, if nobody chose a width.
double usualWidth(const Mark &mark);
constexpr double kNoteSize = 20;
Matrix inverse(const Matrix &m);
// From a box with its corner at 0,0 and y pointing down to the corners of a stamp.
Matrix stampMatrix(const std::vector<Point> &corners, double width, double height);

// ---- Reading (marks_read.cpp) ----------------------------------------------

// Every annotation of a page that has a kind, seen or not, in its order.
struct Annotation {
  int index = 0;       // in the page's list
  Object object;
  std::string id;      // the same however often the file is written anew
  uint64_t hash = 0;
};
std::vector<Annotation> annotationsOn(Object page);
void nameThem(std::vector<Annotation> &all);  // after one of them has changed
uint64_t hashOf(Object annotation);

struct Seen {
  Mark mark;
  std::string subtype;
  Rect bounds;
  bool canMove = false, canResize = false, canRecolor = false, canWrite = false, canDelete = false;
  bool isListed = false;  // it can be seen and isn't a link or a field
  bool isReply = false;
};
Seen readMark(Object annotation, const Matrix &toView);

bool isMark(Object annotation);  // not a link, a field or a popup
bool isHiddenLayer(Object root, Object layer);
// The appearance that is drawn, or null.
Object lookOf(Object annotation);
// From the appearance to the page. Nothing if there is no way.
std::optional<Matrix> placeOfLook(Object look, const Rect &rect);
std::vector<double> numbersIn(Object array);  // empty if one of them isn't
std::optional<Rect> rectOf(Object array);
// Blend modes that an appearance uses directly.
std::set<std::string> blendModes(Object look);
// Annotations that answer to one of these, and those that answer to them.
std::set<QPDFObjGen> answersTo(const std::vector<Annotation> &all, const std::set<QPDFObjGen> &objects, bool onlyOnes = false);

// ---- Writing (marks_write.cpp, marks_picture.cpp) --------------------------

Object numbers(const std::vector<double> &values);
// The keys for its place and lines.
void writeShape(Object annotation, const Mark &mark, const Matrix &toPage);
// The appearance with everything that depends on it: the rectangle, colour, width and opacity.
void writeLook(QPDF &pdf, Object annotation, const Mark &mark, const Matrix &toPage);
void writeText(Object annotation, const Mark &mark);
void writeTime(Object annotation, double modified);
Object newMark(QPDF &pdf, Object page, const Mark &mark, const Matrix &toPage);
// Checks a picture and gets it ready for the file. Throws MarksFailure.
struct Picture {
  int width = 0, height = 0;
  bool isJpeg = false, isGray = false;
};
Picture examinePicture(const Mark &mark);
std::string bareJpeg(const Mark &mark);
// Its colours and opacity, RGBA, not wider or higher than needed for `most` pixels.
Image readPicture(const Mark &mark, int most);

// What a mark leaves behind in the document's tags.
struct Tags {
  std::set<QPDFObjGen> lost;       // elements about nothing else
  std::set<QPDFObjGen> shortened;  // elements that lose a part
  std::set<long long> numbers;     // in the list of parents
};
Tags tagsOf(QPDF &pdf, const std::vector<Object> &annotations);
// Returns the objects that changed.
std::set<QPDFObjGen> cutTags(QPDF &pdf, const std::vector<Object> &annotations);

// ---- Checking (marks_check.cpp, marks_paint.cpp) ---------------------------

struct Expected {
  Mark mark;           // as it has to read
  int origin = -1;     // its index in the old list, or -1
  std::set<std::string> keys;  // that may have changed
  enum Look { Drawn, Pictured, Kept } look = Kept;
};
struct TextWindow {  // for the text of a mark
  std::optional<Rect> rect;  // where it went
  std::set<std::string> keys;
};
struct PageExpected {
  int page = 0;
  std::vector<Expected> marks;  // that are new or changed
  std::set<int> gone;           // indexes in the old list
  std::map<QPDFObjGen, TextWindow> windows;  // by the old object
};
struct MarksCheck {
  State &before, &after;
  const std::vector<PageExpected> &pages;
  const std::set<QPDFObjGen> &gone;    // annotations
  const std::set<QPDFObjGen> *changed; // objects that were written, if the file was continued
  qc_marks_result &out;
};
// Throws MarksFailure.
void checkMarks(const MarksCheck &in);
void checkPaint(const MarksCheck &in, const PageExpected &page);
// Empty if two states of a document differ in nothing but their marks, and what is filled in with `fields`.
std::string differsBeyondMarks(State &a, State &b, bool fields = false);
// Why `next` can't take the place of a document that may only be marked or filled in. Empty if it can.
std::string cantReplace(qc_doc *d, State &next);

// A document with one page that shows nothing but this annotation, seen through `frame`.
std::shared_ptr<const std::string> onItsOwn(Object annotation, const Rect &frame, int rotate);

}  // namespace qc
