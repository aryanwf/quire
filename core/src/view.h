#pragma once
#include <memory>
#include <string>
#include <vector>

#include "util.h"

struct fpdf_document_t__;
struct fpdf_page_t__;
struct fpdf_textpage_t__;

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
  bool image = false;
};

// One document opened in PDFium, used to draw and as a second, independent reader.
class View {
 public:
  View(std::shared_ptr<const std::string> bytes, const std::string &password);
  ~View();
  bool ok() const { return doc_ != nullptr; }
  unsigned long error() const { return error_; }
  int pageCount() const;
  bool pageSize(int page, double &w, double &h);
  // The part of the page starting at (left, top), in displayed points.
  Image render(int page, double scale, double left, double top, int w, int h, bool annotations);
  std::vector<ViewChar> chars(int page);
  std::vector<ViewObject> objects(int page);

 private:
  fpdf_page_t__ *load(int page);
  std::shared_ptr<const std::string> bytes_;
  fpdf_document_t__ *doc_ = nullptr;
  fpdf_page_t__ *page_ = nullptr;
  int pageIndex_ = -1;
  unsigned long error_ = 0;
};

// Page user space to displayed points: top-left origin, after /Rotate.
Matrix viewMatrix(const Rect &crop, int rotate);

}  // namespace qc
