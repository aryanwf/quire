#pragma once
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <vector>

#include "append.h"
#include "doc.h"
#include "edit.h"
#include "pages.h"
#include "quire_forms.h"

namespace qc {

// ---- Reading (forms_read.cpp) ----------------------------------------------

struct FormOption {
  std::string value, shown;  // what the file stores, and what people see
};

struct FormWidget {
  Object object;
  int field = -1;
  int page = -1, annotation = -1;  // place among the page's annotations; -1 if it is on no page
  bool listed = false;             // can be seen
  Rect box;                        // user space
  int turn = 0;                    // counter-clockwise, in the page's user space
  std::string state;               // of a button that is on, without the slash; empty if it has no look for that
  bool isOn = false;
  std::string choice;
  Rect view;
  int rotation = 0;
  std::string fontName;
  double size = 0, padding = 0;
  uint32_t color = 255;
};

struct FormField {
  std::vector<Object> holders;  // the dictionary with the field's value; several if more than one has the same name
  qc_field_type type = QC_FIELD_TEXT;
  uint32_t flags = 0;     // QC_FIELD_*
  long long bits = 0;     // /Ff
  std::string name, label, value;
  std::shared_ptr<const std::vector<FormOption>> options;
  std::vector<int> selected;
  int maxLength = 0;
  int align = 0;  // /Q
  std::vector<int> widgets;
  bool canFill = false;
  std::string detail;
};

struct Form {
  qc_form_kind kind = QC_FORM_NONE;
  std::string message;
  std::vector<FormField> fields;
  std::vector<FormWidget> widgets;
  std::vector<int> order;  // the listed widgets
  bool canFill = false, hasScripts = false, calculates = false;
  bool needsLooks = false;  // readers should draw all fields anew
  bool hasXfa = false, hasRights = false;
  Object root, dict;              // the catalogue and its /AcroForm
  std::vector<Object> unlisted;   // top fields that /Fields doesn't lead to
  Signatures signatures;
  // Why the file can't be continued behind its signature, or empty. Found out when it is first asked, as it takes a copy.
  mutable std::optional<std::string> appendProblem;
  bool isSigned() const { return signatures.any && !signatures.rights; }
};
// Field values and looks refer to objects of `pdf`. `bytes` is the file it was read from.
Form readForm(QPDF &pdf, const std::string &bytes, bool allowed, FontCache &fonts);

// Bits of /Ff.
enum : long long {
  kReadOnly = 1, kRequired = 2, kMultiline = 1 << 12, kPassword = 1 << 13, kNoToggleOff = 1 << 14, kRadio = 1 << 15, kPush = 1 << 16,
  kCombo = 1 << 17, kEdit = 1 << 18, kFile = 1 << 20, kMultiSelect = 1 << 21, kNoScroll = 1 << 23, kComb = 1 << 24, kRich = 1 << 25,
  kUnison = 1 << 25
};

// The value of a key of a field, also if it stands further up. `parents` knows the way up where /Parent is missing.
Object inheritedFrom(Object field, const std::string &key);
std::string textOf(Object value);  // UTF-8, with \n for every line break

// ---- Looks (forms_look.cpp) ------------------------------------------------

// What /DA says.
struct Style {
  std::string font;   // resource name with the slash
  double size = 0;    // 0 is automatic
  std::string color;  // operators
  uint32_t rgba = 255;
  Object dict;        // the font, null if the form doesn't have it
};
Style styleOf(const Form &form, const FormField &field, const FormWidget &widget);
std::shared_ptr<PdfFont> loadFont(Object dict, FontCache &fonts);
// The font for a name that leads nowhere: one of the standard ones, as its name suggests, else Helvetica.
Object standInFont(const std::string &name);

// Of the lines of a font, in em. Acrobat takes them from the font's box.
struct Metrics {
  double up = 0.949, down = -0.207;
  double line() const { return up - down; }
};
Metrics metricsOf(const PdfFont &font);

struct FieldBox {  // the box a look is drawn in, before it is turned
  double w = 0, h = 0;
  double border = 1;  // width that Acrobat counts with: a bevel counts twice
};
FieldBox frameOf(const FormWidget &widget);

// A letter of a field's text with its source.
struct FormLetter {
  NewLetter fresh;
  PlanLetter report;
  const PdfFont *font = nullptr;  // for letters under a code of its encoding, and for aliases
  bool found = false;
  bool loose = false;  // readers don't agree on its width, so the next letter is placed on its own
};

// All fonts that write the text of fields with the same /DA font.
class Writer {
 public:
  Writer(std::shared_ptr<PdfFont> font, bool isStandIn, std::vector<std::shared_ptr<PdfFont>> others, const SuppliedFonts &supplied,
         int matchFont, View &view);
  const FormLetter &letter(char32_t c);
  double width(char32_t c);  // in em
  std::shared_ptr<PdfFont> font;
  Metrics metrics;
  bool isStandIn;  // the form lacks the font it asks for
  std::vector<Candidate> candidates(const std::set<std::u32string> &missing);

 private:
  View &view_;
  std::vector<std::shared_ptr<PdfFont>> others_;
  std::shared_ptr<PdfFont> latin_;  // the same font with the usual Latin letters, if viewers supply it
  std::unique_ptr<LetterFinder> finder_, latinFinder_;
  std::map<char32_t, FormLetter> letters_;
};

struct ShownLetter {
  const FormLetter *letter;
  double x, y;
};
struct Layout {
  double size = 0;
  std::vector<ShownLetter> letters;  // also spaces
  std::vector<Rect> marked;          // selected rows of a list
  int top = 0;                       // first row of a list
  bool tooLong = false;
  bool isCut = false;  // the letters are higher than the box
};
using Widths = std::function<double(char32_t)>;
// The size for automatic text.
double fittingSize(const FormField &field, const FieldBox &frame, const std::u32string &text, const Metrics &metrics, const Widths &width);
Layout layOut(const FormField &field, const FieldBox &frame, double size, const std::u32string &text, const std::vector<int> &selected,
              int top, Writer &writer);

// Background and border of a widget, before and after its text.
struct Decor {
  std::string before, after;
};
// `anew`: readers don't go by the existing look, because the form asks them to draw all fields anew.
Decor decorOf(const FormField &field, const FormWidget &widget, const FieldBox &frame, bool anew);
// A look without text, or the one of a button that is on.
Object newLook(QPDF &pdf, const FormWidget &widget, const FieldBox &frame, const std::string &content, Object resources);
Object buttonLook(QPDF &pdf, const Form &form, const FormField &field, const FormWidget &widget, bool on, std::string *blank);

// ---- Filling in (forms_fill.cpp) -------------------------------------------

struct FieldChange {
  int field = -1, widget = -1;
  bool hasText = false, on = false;
  std::u32string text;
  std::vector<int> options;
  std::string value;  // as it reads afterwards
};

struct WidgetLook {
  int widget = -1;
  Style style;
  FieldBox frame;
  Writer *writer = nullptr;  // null for buttons
  Layout layout;
  std::string state;  // of a button: the new /AS, without the slash
  bool on = false, isNew = false;  // isNew: there was no look for a button that is on, so one is drawn
  bool refreshed = false;  // of a field that isn't changed
};

struct FillPlan {
  bool possible = false, changes = false;
  std::string message;
  uint32_t flags = 0, consent = 0;
  bool clearsNeedsLooks = false;
  std::vector<FieldChange> fields;
  std::vector<PlanLetter> letters;
  std::vector<Candidate> candidates;
  std::vector<WidgetLook> looks;
  std::map<const PdfFont *, std::unique_ptr<Writer>> writers;
  std::vector<std::shared_ptr<PdfFont>> fonts;
  SuppliedFonts supplied;
};
struct FillRequest {
  std::vector<FieldChange> changes;
  std::string problem;  // why it can't even be planned
  int matchFont = -1;
};
// False if a change names something that doesn't exist.
bool readRequest(const Form &form, const qc_field_change *changes, int count, int matchFont, FillRequest &out);
FillPlan planFill(QPDF &pdf, const std::string &bytes, const Form &form, const FillRequest &request, const SuppliedFonts &supplied,
                  View &view, FontCache &fonts);
struct Written {
  std::set<QPDFObjGen> objects;                         // changed ones; new ones aren't listed
  std::vector<std::pair<Object, std::string>> blanks;  // the new looks, and their content without letters
};
// `form` and `plan` have to belong to `pdf`.
Written writeFill(QPDF &pdf, Form &form, const FillPlan &plan);

// ---- Checking (forms_check.cpp) --------------------------------------------

struct FillCheck {
  std::shared_ptr<const std::string> before, after, blank;
  std::string password;
  QPDF &original;    // `before`, to which `form` belongs
  const Form &form;  // as it was
  const FillPlan &plan;
};
CheckReport checkFill(const FillCheck &in);

}  // namespace qc
