#include "view.h"

#include <fpdf_edit.h>
#include <fpdf_progressive.h>
#include <fpdf_text.h>
#include <fpdfview.h>

namespace qc {

View::View(std::shared_ptr<const std::string> bytes, const std::string &password)
    : bytes_(std::move(bytes)) {
  static bool once = [] {
    FPDF_LIBRARY_CONFIG c{};
    c.version = 2;
    FPDF_InitLibraryWithConfig(&c);
    return true;
  }();
  (void)once;
  doc_ = FPDF_LoadMemDocument64(bytes_->data(), bytes_->size(),
                                password.empty() ? nullptr : password.c_str());
  if (!doc_) error_ = FPDF_GetLastError();
}

View::~View() {
  if (text_) FPDFText_ClosePage(text_);
  if (page_) FPDF_ClosePage(page_);
  if (doc_) FPDF_CloseDocument(doc_);
}

bool View::needsPassword() const { return !doc_ && error_ == FPDF_ERR_PASSWORD; }

int View::pageCount() const { return doc_ ? FPDF_GetPageCount(doc_) : 0; }

fpdf_page_t__ *View::load(int page) {
  if (pageIndex_ == page) return page_;
  if (text_) FPDFText_ClosePage(text_);
  text_ = nullptr;
  if (page_) FPDF_ClosePage(page_);
  page_ = doc_ ? FPDF_LoadPage(doc_, page) : nullptr;
  pageIndex_ = page_ ? page : -1;
  return page_;
}

fpdf_textpage_t__ *View::loadText(int page) {
  auto *p = load(page);
  if (p && !text_) text_ = FPDFText_LoadPage(p);
  return p ? text_ : nullptr;
}

bool View::pageSize(int page, double &w, double &h) {
  auto *p = load(page);
  if (!p) return false;
  w = FPDF_GetPageWidthF(p);
  h = FPDF_GetPageHeightF(p);
  return true;
}

bool View::pageExtent(int page, double &w, double &h) {
  FS_SIZEF size{};
  if (!doc_ || page < 0 || page >= pageCount() || !FPDF_GetPageSizeByIndexF(doc_, page, &size)) return false;
  w = size.width;
  h = size.height;
  return true;
}

View::Drawn View::draw(int page, int pageW, int pageH, int left, int top, uint8_t *px, int w, int h, int stride,
                       int (*shouldCancel)(void *), void *context) {
  auto *p = load(page);
  if (!p) return Failed;
  FPDF_BITMAP bmp = FPDFBitmap_CreateEx(w, h, FPDFBitmap_BGRx, px, stride);
  if (!bmp) return Failed;
  FPDFBitmap_FillRect(bmp, 0, 0, w, h, 0xFFFFFFFF);
  struct Pause : IFSDK_PAUSE {
    int (*ask)(void *);
    void *context;
  } pause{};
  pause.version = 1;
  pause.ask = shouldCancel;
  pause.context = context;
  pause.NeedToPauseNow = [](IFSDK_PAUSE *self) -> FPDF_BOOL {
    auto *me = static_cast<Pause *>(self);
    return me->ask && me->ask(me->context);
  };
  const int state = FPDF_RenderPageBitmap_Start(bmp, p, -left, -top, pageW, pageH, 0,
                                                FPDF_REVERSE_BYTE_ORDER | FPDF_ANNOT, &pause);
  FPDF_RenderPage_Close(p);
  FPDFBitmap_Destroy(bmp);
  if (state == FPDF_RENDER_TOBECONTINUED) return Cancelled;
  if (state != FPDF_RENDER_DONE) return Failed;
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) px[size_t(y) * stride + size_t(x) * 4 + 3] = 255;
  return Done;
}

Image View::render(int page, double scale, double left, double top, int w, int h, bool annotations) {
  Image img;
  auto *p = load(page);
  if (!p || w <= 0 || h <= 0) return img;
  img.w = w;
  img.h = h;
  img.px.assign(size_t(w) * h * 4, 255);
  FPDF_BITMAP bmp = FPDFBitmap_CreateEx(w, h, FPDFBitmap_BGRx, img.px.data(), w * 4);
  if (!bmp) return Image();
  FS_MATRIX m{float(scale), 0, 0, float(scale), float(-left * scale), float(-top * scale)};
  FS_RECTF clip{0, 0, float(w), float(h)};
  FPDF_RenderPageBitmapWithMatrix(bmp, p, &m, &clip,
                                  FPDF_REVERSE_BYTE_ORDER | (annotations ? FPDF_ANNOT : 0));
  FPDFBitmap_Destroy(bmp);
  for (size_t i = 3; i < img.px.size(); i += 4) img.px[i] = 255;
  return img;
}

std::vector<ViewChar> View::chars(int page) {
  std::vector<ViewChar> out;
  FPDF_TEXTPAGE tp = loadText(page);
  if (!tp) return out;
  int n = FPDFText_CountChars(tp);
  for (int i = 0; i < n; i++) {
    ViewChar c;
    char32_t u = FPDFText_GetUnicode(tp, i);
    c.text = std::u32string(1, u);
    c.index = i;
    c.generated = FPDFText_IsGenerated(tp, i) == 1;
    FPDFText_GetCharOrigin(tp, i, &c.origin.x, &c.origin.y);
    unsigned r = 0, g = 0, b = 0, a = 0;
    if (!c.generated && FPDFText_GetFillColor(tp, i, &r, &g, &b, &a))
      c.color = r << 24 | g << 16 | b << 8 | a;
    // Letters outside the basic plane arrive as two UTF-16 halves.
    if (u >= 0xDC00 && u < 0xE000 && !out.empty() && out.back().text.size() == 1 &&
        out.back().text[0] >= 0xD800 && out.back().text[0] < 0xDC00) {
      char32_t hi = out.back().text[0];
      out.back().text[0] = 0x10000 + ((hi - 0xD800) << 10) + (u - 0xDC00);
      continue;
    }
    out.push_back(std::move(c));
  }
  return out;
}

Outline View::outline(int page, int charIndex, char32_t letter) {
  Outline out;
  FPDF_TEXTPAGE tp = loadText(page);
  if (!tp) return out;
  FPDF_PAGEOBJECT object = FPDFText_GetTextObject(tp, charIndex);
  FPDF_FONT font = object ? FPDFTextObj_GetFont(object) : nullptr;
  FPDF_GLYPHPATH path = font ? FPDFFont_GetGlyphPath(font, letter, 1) : nullptr;
  const int n = path ? FPDFGlyphPath_CountGlyphSegments(path) : 0;
  int controls = 0;
  for (int i = 0; i < n; i++) {
    FPDF_PATHSEGMENT s = FPDFGlyphPath_GetGlyphPathSegment(path, i);
    float x = 0, y = 0;
    if (!s || !FPDFPathSegment_GetPoint(s, &x, &y)) continue;
    const int type = FPDFPathSegment_GetType(s);
    if (type == FPDF_SEGMENT_MOVETO || out.contours.empty()) out.contours.emplace_back();
    // Three Bezier points in a row: two controls, then the end.
    const bool control = type == FPDF_SEGMENT_BEZIERTO && controls++ % 3 != 2;
    if (type != FPDF_SEGMENT_BEZIERTO) controls = 0;
    out.contours.back().push_back({{x, y}, !control});
  }
  return out;
}

static void collect(FPDF_PAGEOBJECT o, const Matrix &m, int depth, std::vector<ViewObject> &out) {
  int type = FPDFPageObj_GetType(o);
  if (type == FPDF_PAGEOBJ_FORM) {
    FS_MATRIX f;
    if (depth > 8 || !FPDFPageObj_GetMatrix(o, &f)) return;
    Matrix inner = Matrix{f.a, f.b, f.c, f.d, f.e, f.f} * m;
    int n = FPDFFormObj_CountObjects(o);
    for (int i = 0; i < n; i++) collect(FPDFFormObj_GetObject(o, i), inner, depth + 1, out);
    return;
  }
  if (type != FPDF_PAGEOBJ_PATH && type != FPDF_PAGEOBJ_IMAGE) return;
  if (type == FPDF_PAGEOBJ_PATH) {
    int fill = 0;
    FPDF_BOOL stroke = 0;
    if (FPDFPath_GetDrawMode(o, &fill, &stroke) && !fill && !stroke) return;
  }
  float l, b, r, t;
  if (!FPDFPageObj_GetBounds(o, &l, &b, &r, &t)) return;
  ViewObject v;
  v.image = type == FPDF_PAGEOBJ_IMAGE;
  v.box.add(m.apply(l, b));
  v.box.add(m.apply(r, b));
  v.box.add(m.apply(l, t));
  v.box.add(m.apply(r, t));
  out.push_back(v);
}

std::vector<ViewObject> View::objects(int page) {
  std::vector<ViewObject> out;
  auto *p = load(page);
  if (!p) return out;
  int n = FPDFPage_CountObjects(p);
  for (int i = 0; i < n; i++) collect(FPDFPage_GetObject(p, i), Matrix(), 0, out);
  return out;
}

Matrix viewMatrix(const Rect &c, int rotate) {
  switch (rotate) {
    case 90: return {0, 1, 1, 0, -c.y0, -c.x0};
    case 180: return {-1, 0, 0, 1, c.x1, -c.y0};
    case 270: return {0, -1, -1, 0, c.y1, c.x1};
    default: return {1, 0, 0, -1, -c.x0, c.y1};
  }
}

}  // namespace qc
