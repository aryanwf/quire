#pragma once
#include <memory>
#include <string>
#include <vector>

#include "util.h"

struct fpdf_document_t__;
struct fpdf_page_t__;
struct fpdf_textpage_t__;
struct fpdf_form_handle_t__;

namespace qc {

struct Image {
  int w = 0, h = 0;
  std::vector<uint8_t> px;  // RGBA
  const uint8_t *at(int x, int y) const { return &px[(size_t(y) * w + x) * 4]; }
};

struct ViewChar {
  std::u32string text;
  Point origin;
  uint32_t color = 0;  // RGBA
  int index = 0;       // position in PDFium's reading order
  bool generated = false;
};

struct ViewObject {
  Rect box;
  Rect ink;  // without the margin PDFium adds around strokes
  bool image = false;
  uint32_t fill = 0;  // RGBA
};

// Of a picture, in pixels. A page can be a point wide and endlessly long.
constexpr double kLongestSide = 16000;

// One document opened in PDFium, used to draw and as a second, independent reader.
class View {
 public:
  View(std::shared_ptr<const std::string> bytes, const std::string &password);
  // `owner` keeps the data alive.
  View(std::shared_ptr<const void> owner, const char *data, size_t size, const std::string &password);
  ~View();
  bool ok() const { return doc_ != nullptr; }
  bool needsPassword() const;
  int pageCount() const;
  bool pageSize(int page, double &w, double &h);
  // The same without reading the page's content, so it is quick for every page of a long file.
  bool pageExtent(int page, double &w, double &h);
  enum Drawn { Done, Cancelled, Failed };
  // Draws part of the page at the given size in pixels straight into BGRX rows.
  Drawn draw(int page, int pageW, int pageH, int left, int top, uint8_t *px, int w, int h, int stride,
             int (*shouldCancel)(void *), void *context, const std::string &password);
  // The part of the page starting at (left, top), in displayed points.
  // Empty if it would be too large to draw.
  Image render(int page, double scale, double left, double top, int w, int h, bool annotations);
  std::vector<ViewChar> chars(int page);
  // Height of 1 em of a character in user space, as PDFium reads it.
  double charSize(int page, int charIndex);
  // Colour of the outline of a stroked character, RGBA.
  uint32_t strokeColor(int page, int charIndex);
  std::vector<ViewObject> objects(int page);
  // Form fields, stamps and the like, which are drawn over the page. Not marks that belong to text, such as highlights.
  std::vector<Rect> overlays(int page);
  // The shape PDFium draws for the character at an index, also when the font
  // isn't in the file and PDFium supplies one. Empty when it can't say.
  Outline outline(int page, int charIndex, char32_t letter);

 private:
  // PDFium draws form fields only through an interactive form, which may change the document in memory. So a
  // file with fields is opened once more for showing it, apart from the document that edits are checked against.
  struct Form;
  Form *form(const std::string &password, int page);
  std::unique_ptr<Form> form_;
  bool formTried_ = false;
  fpdf_page_t__ *load(int page);
  std::shared_ptr<const void> owner_;
  const char *data_;
  size_t size_;
  fpdf_document_t__ *doc_ = nullptr;
  fpdf_page_t__ *page_ = nullptr;
  fpdf_textpage_t__ *text_ = nullptr;
  fpdf_textpage_t__ *loadText(int page);
  int pageIndex_ = -1;
  unsigned long error_ = 0;
};

// Page user space to displayed points: top-left origin, after /Rotate.
Matrix viewMatrix(const Rect &crop, int rotate);

}  // namespace qc
