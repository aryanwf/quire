#pragma once
#include <map>
#include <memory>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#include "fonts.h"
#include "lines.h"

namespace qc {

// A letter that isn't on the line yet.
struct NewLetter {
  enum Source { Encoded, Alias, Supplied, Gap };
  std::u32string text;
  Source source = Gap;
  Code code;               // Encoded
  const PdfFont *sibling = nullptr;  // another subset of the same font, if the letter is there
  int gid = 0;             // Alias, Supplied; also set for Encoded when embedded
  const Face *face = nullptr;  // outline to expect; null when not embedded
  double width = 0;        // thousandths
  int style = -1;          // glyph on the page whose font state is used
  int anchor = -1;         // glyph next to which it is written, in an operator of the same style
  bool restyle = false;    // the anchor's style differs, so it is switched and restored
  bool before = false;     // written before the anchor rather than after it
  double advance = 0;      // user space, along the line
  bool isSpace() const { return text == U" "; }
};

struct Slot {
  int kept = -1;  // index into Line::items, or -1 for a new letter
  NewLetter fresh;
  double pos = 0, end = 0;  // new position along the line
};

struct PlanLetter {
  std::u32string text;
  qc_step step = QC_STEP_KEPT;
  bool unsupported = false;  // no font would help
  std::string font, detail;
};

struct Candidate {
  int id = -1;
  std::string name, detail;
  Comparison match;
  bool coversAll = false, allowed = false;
};

using SuppliedFonts = std::vector<std::shared_ptr<Face>>;

constexpr double kLeastSize = 1, kGreatestSize = 1000;  // points, as seen

struct EditRequest {
  int page = 0, line = 0;
  std::u32string text;
  qc_anchor anchor = QC_ANCHOR_AUTO;
  int matchFont = -1;
  double size = 0;       // of the first letter as seen on the page, 0 to keep it
  bool recolor = false;  // the whole line gets `color`, 0xRRGGBB00
  uint32_t color = 0;
};

struct Plan {
  bool possible = false, changes = false;
  std::string message;
  uint32_t flags = 0;
  qc_anchor anchor = QC_ANCHOR_LEFT;
  std::vector<PlanLetter> letters;
  std::vector<Candidate> candidates;
  std::vector<Slot> slots;
  std::vector<bool> deleted;  // per item of the line
  Rect newBounds;
  double widthChange = 0;
  double scale = 1;      // of the whole line, about its baseline
  bool recolor = false;  // some letter has another colour than the one asked for
  bool restyled() const { return scale != 1 || recolor; }  // every letter of the line is written anew
  bool placed = false;  // the slots have positions, even if the edit isn't possible
  double tailShift(const Line &line) const { return slots.empty() ? 0 : slots.back().end - line.end(); }
};

// Puts text into the form used for comparison: composed letters, plain spaces.
// Returns false and a reason when it holds something a line can't.
bool normalizeInput(const std::string &utf8, std::u32string &out, std::string &why);

Plan planEdit(const PageText &page, const EditRequest &request, const SuppliedFonts &fonts, View &view);

// The steps from planEdit that find a shape for a letter, for text that isn't on a page yet, such as the value of a
// form field. `others` are fonts of the file in which parts of `font` may be found. All fonts have to outlive it.
class LetterFinder {
 public:
  LetterFinder(const PdfFont &font, const std::vector<PdfFont *> &others, const SuppliedFonts &supplied, int matchFont, View &view);
  ~LetterFinder();
  bool find(NewLetter &letter, PlanLetter &report);
  // Supplied fonts for letters that weren't found, best first.
  std::vector<Candidate> candidates(const std::set<std::u32string> &missing);
  uint32_t flags() const;  // QC_FLAG_*

 private:
  struct Parts;
  std::unique_ptr<Parts> parts_;
};

// Operators for a colour given as 0xRRGGBB00. Readers that cut off instead of rounding find the same values.
std::string fillOperators(uint32_t rgb);

// Changes the page inside `pdf`. With `omitNew`, new and moved letters leave
// their space but aren't drawn; the check uses that to isolate their ink.
void applyPlan(QPDF &pdf, const PageText &page, const EditRequest &request, const Plan &plan, bool omitNew);

// Takes all letters of a line off the page. Only for showing the page: hidden
// replacement text stays.
void eraseLine(QPDF &pdf, const PageText &page, int pageIndex, int line);

std::string writePdf(QPDF &pdf);
// The same bytes each time. `seed` stands for what changed.
std::string writeRepeatably(QPDF &pdf, uint64_t seed);

// Where a letter of the new line stands, in displayed points.
struct Place {
  Point from, to, up;
};
Place placeOf(const PageText &page, const EditRequest &request, const Plan &plan, const Slot &slot);

// Part of a page that is pageW by pageH pixels large, in BGRX rows.
struct Canvas {
  int pageW, pageH, left, top;
  uint8_t *px;
  int w, h, stride;
};
// Draws the new line from the outlines of its letters over what is there. `view` shows the unedited page.
void drawLetters(View &view, const PageText &page, const EditRequest &request, const Plan &plan, const Canvas &canvas);

struct CheckReport {
  bool ok = false;
  std::string message;
  int letters = 0, pages = 0, inside = 0, outside = 0;
};

struct CheckInput {
  std::shared_ptr<const std::string> before, after, withoutNew;
  std::string password;
  const PageText *page = nullptr;
  const EditRequest *request = nullptr;
  const Plan *plan = nullptr;
  View *beforeView = nullptr;
};
CheckReport checkEdit(const CheckInput &in);

struct WrongPassword : std::runtime_error {
  WrongPassword() : std::runtime_error("The password is missing or wrong.") {}
};
// Throws WrongPassword, or another std::exception when the file is unreadable.
void openPdf(QPDF &pdf, const std::string &bytes, const std::string &password);

}  // namespace qc
