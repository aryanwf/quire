#include "view.h"

#include <fpdf_annot.h>
#include <fpdf_edit.h>
#include <fpdf_formfill.h>
#include <fpdf_progressive.h>
#include <fpdf_text.h>
#include <fpdfview.h>

namespace qc {

struct View::Form {
  FPDF_FORMFILLINFO info{};
  FPDF_DOCUMENT doc = nullptr;
  FPDF_FORMHANDLE handle = nullptr;
  FPDF_PAGE page = nullptr;
  int index = -1;

  Form(const char *data, size_t size, const std::string &password) {
    doc = FPDF_LoadMemDocument64(data, size, password.empty() ? nullptr : password.c_str());
    if (!doc) return;
    // Nobody fills anything in here, so the callbacks have nothing to do.
    info.version = 1;
    info.FFI_Invalidate = [](FPDF_FORMFILLINFO *, FPDF_PAGE, double, double, double, double) {};
    info.FFI_SetCursor = [](FPDF_FORMFILLINFO *, int) {};
    info.FFI_SetTimer = [](FPDF_FORMFILLINFO *, int, TimerCallback) { return 0; };
    info.FFI_KillTimer = [](FPDF_FORMFILLINFO *, int) {};
    info.FFI_GetLocalTime = [](FPDF_FORMFILLINFO *) { return FPDF_SYSTEMTIME{}; };
    info.FFI_GetPage = [](FPDF_FORMFILLINFO *, FPDF_DOCUMENT, int) -> FPDF_PAGE { return nullptr; };
    info.FFI_GetCurrentPage = [](FPDF_FORMFILLINFO *, FPDF_DOCUMENT) -> FPDF_PAGE { return nullptr; };
    info.FFI_GetRotation = [](FPDF_FORMFILLINFO *, FPDF_PAGE) { return 0; };
    info.FFI_ExecuteNamedAction = [](FPDF_FORMFILLINFO *, FPDF_BYTESTRING) {};
    handle = FPDFDOC_InitFormFillEnvironment(doc, &info);
    if (handle) FPDF_SetFormFieldHighlightAlpha(handle, 0);
  }
  ~Form() {
    close();
    if (handle) FPDFDOC_ExitFormFillEnvironment(handle);
    if (doc) FPDF_CloseDocument(doc);
  }
  void close() {
    if (!page) return;
    FORM_OnBeforeClosePage(page, handle);
    FPDF_ClosePage(page);
    page = nullptr;
    index = -1;
  }
  FPDF_PAGE load(int n) {
    if (page && index == n) return page;
    close();
    page = FPDF_LoadPage(doc, n);
    if (!page) return nullptr;
    index = n;
    FORM_OnAfterLoadPage(page, handle);
    return page;
  }
};

template <class F>
static void eachAnnotation(FPDF_PAGE page, F &&f) {
  for (int i = 0, n = page ? FPDFPage_GetAnnotCount(page) : 0; i < n; i++)
    if (FPDF_ANNOTATION a = FPDFPage_GetAnnot(page, i)) {
      f(a);
      FPDFPage_CloseAnnot(a);
    }
}

// Takes annotations out of the picture for as long as it lives. PDFium looks at their flags each time it draws.
class Without {
 public:
  Without(FPDF_PAGE page, const std::vector<int> &places) : page_(page) {
    for (int i : places)
      if (FPDF_ANNOTATION a = FPDFPage_GetAnnot(page_, i)) {
        flags_.emplace_back(i, FPDFAnnot_GetFlags(a));
        FPDFAnnot_SetFlags(a, flags_.back().second | FPDF_ANNOT_FLAG_HIDDEN);
        FPDFPage_CloseAnnot(a);
      }
  }
  ~Without() {
    // Backwards, in case one is named twice.
    for (size_t k = flags_.size(); k-- > 0;)
      if (FPDF_ANNOTATION a = FPDFPage_GetAnnot(page_, flags_[k].first)) {
        FPDFAnnot_SetFlags(a, flags_[k].second);
        FPDFPage_CloseAnnot(a);
      }
  }
  Without(const Without &) = delete;
  Without &operator=(const Without &) = delete;

 private:
  FPDF_PAGE page_;
  std::vector<std::pair<int, int>> flags_;
};

void View::hide(int page, std::vector<int> annotations) { hidden_[page] = std::move(annotations); }

View::Form *View::form(const std::string &password, int page) {
  if (!formTried_) {
    bool needed = doc_ && FPDF_GetFormType(doc_) != FORMTYPE_NONE;
    // Some files have fields but no form that lists them.
    if (!needed) eachAnnotation(load(page), [&](FPDF_ANNOTATION a) { needed |= FPDFAnnot_GetSubtype(a) == FPDF_ANNOT_WIDGET; });
    if (!needed) return nullptr;
    form_ = std::make_unique<Form>(data_, size_, password);
    if (!form_->handle) form_.reset();
    formTried_ = true;
  }
  return form_.get();
}

View::View(std::shared_ptr<const std::string> bytes, const std::string &password)
    : View(bytes, bytes->data(), bytes->size(), password) {}

View::View(std::shared_ptr<const void> owner, const char *data, size_t size, const std::string &password)
    : owner_(std::move(owner)), data_(data), size_(size) {
  static bool once = [] {
    FPDF_LIBRARY_CONFIG c{};
    c.version = 2;
    FPDF_InitLibraryWithConfig(&c);
    return true;
  }();
  (void)once;
  doc_ = FPDF_LoadMemDocument64(data_, size_,
                                password.empty() ? nullptr : password.c_str());
  if (!doc_) error_ = FPDF_GetLastError();
}

View::~View() {
  form_.reset();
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
                       int (*shouldCancel)(void *), void *context, const std::string &password) {
  Form *fields = form(password, page);
  auto *p = fields ? fields->load(page) : load(page);
  if (!p) return Failed;
  const auto found = hidden_.find(page);
  const Without without(p, found == hidden_.end() ? std::vector<int>{} : found->second);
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
                                                FPDF_ANNOT, &pause);
  FPDF_RenderPage_Close(p);
  if (state == FPDF_RENDER_DONE && fields)
    FPDF_FFLDraw(fields->handle, bmp, p, -left, -top, pageW, pageH, 0, FPDF_ANNOT);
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
  if (!p || w <= 0 || h <= 0 || w > 32768 || h > 32768 || int64_t(w) * h > 100000000) return img;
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

static bool isDrawable(int pageW, int pageH, int w, int h) {
  return pageW > 0 && pageH > 0 && pageW <= 1 << 20 && pageH <= 1 << 20 && w > 0 && h > 0 && w <= 32768 && h <= 32768 && int64_t(w) * h <= 100000000;
}

Image View::picture(int page, int pageW, int pageH, int left, int top, int w, int h, const std::vector<int> &hidden) {
  Image img;
  auto *p = load(page);
  if (!p || !isDrawable(pageW, pageH, w, h)) return img;
  const Without without(p, hidden);
  img.w = w;
  img.h = h;
  img.px.assign(size_t(w) * h * 4, 255);
  FPDF_BITMAP bmp = FPDFBitmap_CreateEx(w, h, FPDFBitmap_BGRx, img.px.data(), w * 4);
  if (!bmp) return Image();
  FPDF_RenderPageBitmap(bmp, p, -left, -top, pageW, pageH, 0, FPDF_ANNOT | FPDF_REVERSE_BYTE_ORDER);
  FPDFBitmap_Destroy(bmp);
  for (size_t i = 3; i < img.px.size(); i += 4) img.px[i] = 255;
  return img;
}

bool View::drawClear(int page, int pageW, int pageH, int left, int top, uint8_t *px, int w, int h, int stride) {
  auto *p = load(page);
  if (!p || !isDrawable(pageW, pageH, w, h)) return false;
  FPDF_BITMAP bmp = FPDFBitmap_CreateEx(w, h, FPDFBitmap_BGRA, px, stride);
  if (!bmp) return false;
  FPDFBitmap_FillRect(bmp, 0, 0, w, h, 0);
  FPDF_RenderPageBitmap(bmp, p, -left, -top, pageW, pageH, 0, FPDF_ANNOT);
  FPDFBitmap_Destroy(bmp);
  for (int y = 0; y < h; y++)
    for (uint8_t *q = px + size_t(y) * stride, *end = q + size_t(w) * 4; q < end; q += 4)
      for (int c = 0; c < 3; c++) q[c] = uint8_t((q[c] * q[3] + 127) / 255);
  return true;
}

std::vector<ViewMark> View::marks(int page) {
  std::vector<ViewMark> out;
  auto *p = load(page);
  for (int i = 0, n = p ? FPDFPage_GetAnnotCount(p) : 0; i < n; i++) {
    ViewMark m;
    m.subtype = -1;
    if (FPDF_ANNOTATION a = FPDFPage_GetAnnot(p, i)) {
      m.subtype = FPDFAnnot_GetSubtype(a);
      m.flags = FPDFAnnot_GetFlags(a);
      FS_RECTF r;
      if (FPDFAnnot_GetRect(a, &r)) m.rect.add(Point{r.left, r.bottom}), m.rect.add(Point{r.right, r.top});
      for (size_t k = 0, count = FPDFAnnot_HasAttachmentPoints(a) ? FPDFAnnot_CountAttachmentPoints(a) : 0; k < count; k++)
        if (FS_QUADPOINTSF q; FPDFAnnot_GetAttachmentPoints(a, k, &q)) m.quads.push_back({{q.x1, q.y1}, {q.x2, q.y2}, {q.x3, q.y3}, {q.x4, q.y4}});
      for (unsigned long k = 0, count = FPDFAnnot_GetInkListCount(a); k < count; k++) {
        std::vector<FS_POINTF> points(FPDFAnnot_GetInkListPath(a, k, nullptr, 0));
        FPDFAnnot_GetInkListPath(a, k, points.data(), (unsigned long)(points.size()));
        m.strokes.emplace_back();
        for (auto &q : points) m.strokes.back().push_back({q.x, q.y});
      }
      if (FS_POINTF from, to; FPDFAnnot_GetLine(a, &from, &to)) m.line = {{from.x, from.y}, {to.x, to.y}};
      if (const unsigned long bytes = FPDFAnnot_GetStringValue(a, "Contents", nullptr, 0); bytes > 2) {
        std::vector<FPDF_WCHAR> units(bytes / 2);
        FPDFAnnot_GetStringValue(a, "Contents", units.data(), bytes);
        std::u32string text;
        for (size_t k = 0; k + 1 < units.size(); k++) {
          char32_t u = units[k];
          if (u >= 0xD800 && u < 0xDC00 && k + 2 < units.size() && units[k + 1] >= 0xDC00 && units[k + 1] < 0xE000) u = 0x10000 + ((u - 0xD800) << 10) + (units[++k] - 0xDC00);
          text += u;
        }
        m.text = toUtf8(text);
      }
      FPDFPage_CloseAnnot(a);
    }
    out.push_back(std::move(m));
  }
  return out;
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

double View::charSize(int page, int charIndex) {
  FPDF_TEXTPAGE tp = loadText(page);
  FS_MATRIX m;
  if (!tp || !FPDFText_GetMatrix(tp, charIndex, &m)) return 0;
  return std::fabs(FPDFText_GetFontSize(tp, charIndex)) * std::hypot(m.c, m.d);
}

uint32_t View::strokeColor(int page, int charIndex) {
  FPDF_TEXTPAGE tp = loadText(page);
  unsigned r = 0, g = 0, b = 0, a = 255;
  if (tp) FPDFText_GetStrokeColor(tp, charIndex, &r, &g, &b, &a);
  return r << 24 | g << 16 | b << 8 | a;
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

// Box of a path's points and the width of its stroke; empty when it is too long to be a simple line.
static Rect pathInk(FPDF_PAGEOBJECT o, const Matrix &outer) {
  Rect r;
  FS_MATRIX f;
  const int n = FPDFPath_CountSegments(o);
  if (n <= 0 || n > 400 || !FPDFPageObj_GetMatrix(o, &f)) return r;
  const Matrix m = Matrix{f.a, f.b, f.c, f.d, f.e, f.f} * outer;
  for (int i = 0; i < n; i++) {
    float x = 0, y = 0;
    if (FPDFPathSegment_GetPoint(FPDFPath_GetPathSegment(o, i), &x, &y)) r.add(m.apply(x, y));
  }
  int fill = 0;
  FPDF_BOOL stroke = 0;
  float width = 0;
  if (FPDFPath_GetDrawMode(o, &fill, &stroke) && stroke && FPDFPageObj_GetStrokeWidth(o, &width))
    r = r.grown(width / 2 * std::sqrt(std::fabs(m.det())));
  return r;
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
  v.ink = v.image ? v.box : pathInk(o, m);
  if (v.ink.x1 < v.ink.x0) v.ink = v.box;
  unsigned red = 0, green = 0, blue = 0, alpha = 0;
  if (FPDFPageObj_GetFillColor(o, &red, &green, &blue, &alpha)) v.fill = red << 24 | green << 16 | blue << 8 | alpha;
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

std::vector<Rect> View::overlays(int page) {
  std::vector<Rect> out;
  eachAnnotation(load(page), [&](FPDF_ANNOTATION a) {
    switch (FPDFAnnot_GetSubtype(a)) {
      case FPDF_ANNOT_LINK: case FPDF_ANNOT_POPUP: case FPDF_ANNOT_HIGHLIGHT: case FPDF_ANNOT_UNDERLINE:
      case FPDF_ANNOT_SQUIGGLY: case FPDF_ANNOT_STRIKEOUT: return;
    }
    FS_RECTF r;
    if (FPDFAnnot_GetFlags(a) & (FPDF_ANNOT_FLAG_HIDDEN | FPDF_ANNOT_FLAG_NOVIEW) || !FPDFAnnot_GetRect(a, &r)) return;
    Rect box;
    box.add(Point{r.left, r.bottom});
    box.add(Point{r.right, r.top});
    out.push_back(box);
  });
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
