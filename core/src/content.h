#pragma once
#include <map>
#include <memory>
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFPageObjectHelper.hh>
#include <set>
#include <string>
#include <vector>

#include "pdffont.h"
#include "util.h"

namespace qc {

using FontCache = std::map<QPDFObjGen, std::shared_ptr<PdfFont>>;

// One content stream being drawn: the page itself, or one use of a form.
struct Context {
  int parent = -1;
  size_t doBegin = 0, doEnd = 0;  // the "/Name Do" that draws it, in the parent's data
  std::string data;
  struct Segment {
    size_t begin, end;  // the part of data that came from one /Contents entry
  };
  std::vector<Segment> segments;
  QPDFObjectHandle resources;
  QPDFObjectHandle form;  // null for the page
};

struct Glyph {
  int op = 0;
  Code code;
  PdfFont *font = nullptr;
  std::u32string text;
  double x = 0;        // pen position within the operator, unscaled text space
  double advance = 0;  // text space, with character and word spacing
  Matrix trm;          // glyph space (1 em) to page user space
  Point origin, end;   // user space
};

struct ShowElement {
  int glyph = -1;     // index into PageContent::glyphs, or -1 for an adjustment
  double adjust = 0;  // thousandths, as written
};

// Replacement text (/ActualText) that readers use instead of the letters.
struct AltText {
  bool fixable = false;       // can be rewritten to follow an edit
  std::string text;           // UTF-8
  int context = 0;
  size_t begin = 0, end = 0;  // the string in the content stream, when inline
  QPDFObjectHandle element;   // the structure element, when not inline
};

struct ShowOp {
  int context = 0;
  size_t begin = 0, end = 0;  // operands and operator
  std::string name;
  std::vector<ShowElement> elements;
  Matrix base;                // text space at the start of the operator to user space
  PdfFont *font = nullptr;
  std::string fontResource;   // "/F1", empty when set through ExtGState
  double size = 0, charSpace = 0, wordSpace = 0, scale = 1, rise = 0;
  double setWordSpace = 0, setCharSpace = 0;  // operands of the " operator
  int renderMode = 0;
  double lineWidth = 0;       // of stroked letters, user space
  std::string paint;          // operators that set the colour and transparency
  std::string fill;           // operators that set this fill colour again
  enum { Plain, Pattern, Elsewhere } fillKind = Plain;  // Elsewhere: `fill` means something else here
  Rect clip;                  // box around the clipping path, user space
  bool hidden = false;        // inside a switched-off layer
  int alt = -1;               // index into PageContent::alts, -2 when nested
  bool tagged = false;
};

struct PageContent {
  std::vector<Context> contexts;
  std::vector<ShowOp> ops;
  std::vector<Glyph> glyphs;
  std::vector<AltText> alts;
  Rect crop;
  int rotate = 0;
  int imageCount = 0, pathCount = 0;
  std::vector<size_t> looks;  // colours and transparency at every operator that draws something other than text
  double imageArea = 0;  // share of the page covered by the largest image
  bool truncated = false;
};

PageContent readPage(QPDF &pdf, QPDFPageObjectHelper page, FontCache &fonts);

}  // namespace qc
