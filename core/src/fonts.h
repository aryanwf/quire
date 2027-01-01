#pragma once
#include <qpdf/QPDF.hh>
#include <string>
#include <vector>

#include "pdffont.h"
#include "util.h"

namespace qc {

struct Gray {
  int w = 0, h = 0;
  std::vector<uint8_t> px;
};

// Draws one glyph. `m` maps 1-em glyph space to pixels with y pointing down.
// With a pen, so many pixels wide, its outline is traced instead of filled.
Gray drawGlyph(const Face &face, int gid, const Matrix &m, int w, int h, double pen = 0);
// The same as PDFium draws small letters, to the shade: hinted for 64 pixels if the font is TrueType, and a little darker.
Gray drawSmallGlyph(const Face &face, int gid, const Matrix &m, int w, int h);
void darken(Gray &ink);
Gray drawOutline(const Outline &outline, const Matrix &m, int w, int h, double pen = 0);
// Outline box in 1-em glyph space; empty for blank glyphs.
Rect glyphBox(const Face &face, int gid);

struct Comparison {
  int letters = 0;       // letters present in both fonts
  int agreeing = 0;      // of those, letters that are practically identical
  double shape = 1;      // mean ink difference, 0 when identical
  double worstShape = 0;
  double width = 1, worstWidth = 0;  // share of an em
  double weight = 1, slant = 1, xHeight = 1;
  double score() const {
    return 0.4 * std::min(shape, 1.0) + 0.2 * std::min(width * 5, 1.0) + 0.15 * std::min(weight, 1.0) +
           0.15 * std::min(slant * 2, 1.0) + 0.1 * std::min(xHeight * 5, 1.0);
  }
};
Comparison compareFonts(const PdfFont &embedded, const Face &other);

// True when `other` is the complete version of the embedded font. `why`
// explains the verdict either way.
bool isSameFont(const PdfFont &embedded, const Face &other, const Comparison &c, std::string &why);

// True when two embedded subsets come from the same font.
bool isSibling(const PdfFont &a, const PdfFont &b);

// True if the shape used for `letter` looks clearly more like another letter
// in the reference fonts.
bool looksLikeAnotherLetter(const Face &face, int gid, char32_t letter,
                            const std::vector<std::shared_ptr<Face>> &references, char32_t &other);

// True if this shape can't be the letter: a box, or the shape of other letters.
bool isStandIn(const Face &face, int gid, char32_t letter);
// Ink difference of two glyphs at the same size and place; 0 when identical.
double glyphDifference(const Face &a, int ga, const Face &b, int gb);
enum class Likeness { Unknown, Fits, Differs };
Likeness likeness(const Face &face, int gid, char32_t letter, const std::vector<std::shared_ptr<Face>> &references);

// Licence bits. `why` is filled when embedding for editing isn't allowed.
bool mayEmbed(int fsType, std::string &why);

struct NewGlyph {
  int gid = 0;
  std::u32string text;
  double width = 0;  // thousandths
};

struct NewFont {
  QPDFObjectHandle dict;
  std::vector<std::string> codes;  // for each NewGlyph, the bytes to show
};

// A second dictionary around the font program that is already in the file, for
// letters it can draw but its own encoding doesn't reach.
NewFont aliasFont(QPDF &pdf, const PdfFont &original, const std::vector<NewGlyph> &glyphs);
// Embeds the needed letters of a font supplied by the caller. Throws on failure.
NewFont embedFont(QPDF &pdf, const Face &face, const std::vector<NewGlyph> &glyphs);

QPDFObjectHandle newStream(QPDF &pdf, const std::string &data);

// Extra space between two letters from the font's own kerning, in thousandths.
double fontKerning(const Face &face, int left, int right);

}  // namespace qc
