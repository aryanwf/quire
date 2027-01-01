#pragma once
#include <string>
#include <vector>

#include "content.h"
#include "quire_core.h"
#include "view.h"

namespace qc {

// A letter on a line, or a word gap that has no space character behind it.
struct Item {
  int glyph = -1;
  std::u32string text;
  double pos = 0, end = 0;  // distance along the line, user space units
  // Set when this letter must not be replaced on its own.
  bool locked = false;
  double lead = 0;  // for an accent: where it starts relative to the letter after it
  std::u32string seen;  // what PDFium reads here; empty if nothing
  int seenIndex = -1;
  bool isGap() const { return glyph < 0; }
  bool isSpace() const { return isGap() || (text.size() == 1 && qc::isSpace(text[0])); }
};

struct Line {
  std::vector<Item> items;
  std::vector<int> tail;  // space characters after the last letter; they move with it
  Point origin;           // baseline start
  double ux = 1, uy = 0;  // direction of the text
  double size = 0;        // height of 1 em
  Rect bounds;
  double quad[8] = {};
  uint32_t color = 0x000000FF;
  int runs = 1;
  std::string text, font;
  qc_reason reason = QC_REASON_NONE;
  std::string detail;
  double start() const { return items.front().pos; }
  double end() const { return items.back().end; }
  Point at(double along, double up) const {
    return {origin.x + ux * along - uy * up, origin.y + uy * along + ux * up};
  }
  double along(Point p) const { return (p.x - origin.x) * ux + (p.y - origin.y) * uy; }
  double above(Point p) const { return -(p.x - origin.x) * uy + (p.y - origin.y) * ux; }
};

struct PageText {
  PageContent content;
  std::vector<Line> lines;
  std::vector<ViewChar> chars;
  qc_page_kind kind = QC_PAGE_TEXT;
};

// True when replacement text says the same as the letters it stands for.
bool altMatches(const PageContent &content, int alt);

PageText readLines(QPDF &pdf, int page, FontCache &fonts, View &view);

constexpr double kAscent = 0.92, kDescent = 0.25;  // share of the em around a baseline

}  // namespace qc
