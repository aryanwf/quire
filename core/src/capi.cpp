#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <mutex>
#include <qpdf/QPDFExc.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <set>
#include <type_traits>

#include "edit.h"
#include "lock.h"
#include "quire_core.h"

using namespace qc;

namespace {
std::recursive_mutex gLock;
using Guard = std::lock_guard<std::recursive_mutex>;
constexpr size_t kMaxHistory = 50;
constexpr size_t kMaxHistoryBytes = 128u << 20;

}  // namespace

std::recursive_mutex &qc::engineLock() { return gLock; }

namespace {

// Everything that belongs to one version of the file. It is built completely
// before it replaces the previous one, so a failure can't leave a mixture.
struct State {
  std::shared_ptr<const std::string> bytes;
  std::unique_ptr<QPDF> pdf;
  std::unique_ptr<View> view;
  FontCache fonts;
  int pages = 0;
  bool encrypted = false, canEdit = true, isSigned = false;

  static State open(std::shared_ptr<const std::string> b, const std::string &password) {
    State s;
    s.pdf = std::make_unique<QPDF>();
    openPdf(*s.pdf, *b, password);
    s.pages = int(QPDFPageDocumentHelper(*s.pdf).getAllPages().size());
    s.view = std::make_unique<View>(b, password);
    if (!s.view->ok()) throw std::runtime_error("PDFium can't open this file.");
    s.bytes = std::move(b);
    s.encrypted = s.pdf->isEncrypted();
    s.canEdit = !s.encrypted || s.pdf->ownerPasswordMatched() || s.pdf->allowModifyOther();
    s.isSigned = s.findSignature();
    return s;
  }

  bool findSignature() {
    auto root = pdf->getRoot();
    // Certification and usage-rights signatures.
    if (auto perms = root.getKey("/Perms"); perms.isDictionary())
      for (auto &k : perms.getKeys())
        if (perms.getKey(k).isDictionary() && perms.getKey(k).hasKey("/ByteRange")) return true;
    auto form = root.getKey("/AcroForm");
    if (!form.isDictionary() || !form.getKey("/Fields").isArray()) return false;
    std::vector<QPDFObjectHandle> todo = form.getKey("/Fields").getArrayAsVector();
    std::set<QPDFObjGen> seen;
    while (!todo.empty()) {
      auto f = todo.back();
      todo.pop_back();
      if (!f.isDictionary() || (f.isIndirect() && !seen.insert(f.getObjGen()).second)) continue;
      auto v = f.getKey("/V");
      if (v.isDictionary() && v.hasKey("/ByteRange")) return true;
      if (f.getKey("/Kids").isArray())
        for (auto &k : f.getKey("/Kids").getArrayAsVector()) todo.push_back(k);
    }
    return false;
  }
};
static_assert(std::is_nothrow_move_assignable_v<State>);

}  // namespace

struct qc_doc : State {
  std::string password, error;
  std::vector<std::shared_ptr<const std::string>> undo, redo;
  SuppliedFonts supplied;
  int revision = 1;

  void adopt(State &&next) noexcept {
    static_cast<State &>(*this) = std::move(next);
    revision++;
  }
  void note(const char *why) noexcept {
    try {
      error = why;
    } catch (...) {
      error.clear();
    }
  }
};

struct qc_page {
  qc_doc *doc;
  int index, revision;
  std::shared_ptr<const PageText> text;
  // The page without one of its lines, as last drawn. No view when that line can't be taken off.
  mutable int withoutLine = -1;
  mutable std::unique_ptr<View> without;
};

struct qc_plan {
  qc_doc *doc;
  int revision;
  std::shared_ptr<const PageText> page;
  EditRequest request;
  SuppliedFonts supplied;  // as they were when planning; the plan points into them
  Plan plan;
  uint32_t flags = 0, consent = 0;
  std::vector<std::string> letterText;
  std::string message;
  // Outcome of making and checking the edit, kept from planning when it was needed there.
  std::shared_ptr<const std::string> edited;
  CheckReport report;
  bool unbuildable = false;
  std::unique_ptr<View> shown;  // of the edited file, once it was drawn
};

namespace {

// Runs one call. No exception may leave the C interface; PDFium's allocator can
// even throw types that aren't derived from the std::exception known here.
template <class R, class F>
R guarded(qc_doc *d, R failed, F &&f) noexcept {
  try {
    Guard g(gLock);
    try {
      return f();
    } catch (std::exception &e) {
      if (d) d->note(e.what());
    } catch (...) {
      if (d) d->note("Out of memory or an unknown error.");
    }
  } catch (...) {
  }
  return failed;
}
template <class F>
qc_status guarded(qc_doc *d, F &&f) noexcept {
  return guarded(d, QC_ERR_INTERNAL, std::forward<F>(f));
}

bool pageGeometry(qc_doc *d, int page, Matrix &m) {
  if (!d->pdf) return false;
  auto pages = QPDFPageDocumentHelper(*d->pdf).getAllPages();
  if (page < 0 || page >= int(pages.size())) return false;
  auto box = [&](const char *key) {
    Rect r;
    auto a = pages[page].getAttribute(key, false);
    if (a.isArray() && a.getArrayNItems() == 4) {
      double v[4];
      for (int i = 0; i < 4; i++) v[i] = a.getArrayItem(i).isNumber() ? a.getArrayItem(i).getNumericValue() : 0;
      r.add(Point{v[0], v[1]});
      r.add(Point{v[2], v[3]});
    }
    return r;
  };
  Rect media = box("/MediaBox"), crop = box("/CropBox");
  if (media.empty()) media = {0, 0, 612, 792};
  Rect use = media;
  if (!crop.empty() && crop.intersects(media))
    use = {std::max(crop.x0, media.x0), std::max(crop.y0, media.y0), std::min(crop.x1, media.x1), std::min(crop.y1, media.y1)};
  auto rot = pages[page].getAttribute("/Rotate", false);
  int r = rot.isNumber() ? quarterTurns(rot.getNumericValue()) : 0;
  m = viewMatrix(use, r);
  return true;
}

// Makes the edit on fresh copies, so that a failure can't leave anything behind,
// and checks the result.
void rehearse(qc_plan *p) {
  qc_doc *d = p->doc;
  if (p->edited || !p->report.message.empty()) return;
  auto build = [&](bool omitNew) {
    QPDF copy;
    openPdf(copy, *d->bytes, d->password);
    FontCache fonts;
    PageText text = readLines(copy, p->request.page, fonts, *d->view);
    Plan plan = planEdit(text, p->request, p->supplied, *d->view);
    if (!plan.possible || plan.slots.size() != p->plan.slots.size())
      throw std::runtime_error("the plan couldn't be repeated");
    applyPlan(copy, text, p->request, plan, omitNew);
    return std::make_shared<const std::string>(writePdf(copy));
  };
  CheckInput in;
  try {
    in.after = build(false);
    in.withoutNew = build(true);
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &e) {
    p->unbuildable = true;
    p->report.message = std::string("The edit couldn't be made: ") + e.what() + ".";
    return;
  }
  in.before = d->bytes;
  in.password = d->password;
  in.page = p->page.get();
  in.request = &p->request;
  in.plan = &p->plan;
  in.beforeView = d->view.get();
  p->report = checkEdit(in);
  if (p->report.ok) p->edited = in.after;
}

void giveUp(qc_plan *p) {
  p->plan.message = p->report.message;
  p->plan.possible = false;
  p->consent = 0;
}

// Limits of all calls that draw part of a page.
bool drawable(int pageWidth, int pageHeight, int left, int top, const uint8_t *px, int width, int height, int stride) {
  if (!px || width <= 0 || height <= 0) return false;
  if (width > 32768 || height > 32768 || int64_t(width) * height > 100000000 || stride / 4 < width) return false;
  // PDFium places the page with 32-bit numbers.
  constexpr int kMost = 1 << 20;
  if (pageWidth <= 0 || pageHeight <= 0 || pageWidth > kMost || pageHeight > kMost) return false;
  return left >= 0 && top >= 0 && left <= pageWidth - width && top <= pageHeight - height;
}

qc_status drawView(qc_doc *d, View &view, int page, const Canvas &c, qc_should_cancel shouldCancel, void *context) {
  switch (view.draw(page, c.pageW, c.pageH, c.left, c.top, c.px, c.w, c.h, c.stride, shouldCancel, context, d->password)) {
    case View::Done: return QC_OK;
    case View::Cancelled: return QC_ERR_CANCELLED;
    default: d->note("This page can't be drawn."); return QC_ERR_FILE;
  }
}

// Replaces the document's state as one change that can be undone.
void advance(qc_doc *d, State &&next) {
  auto history = d->undo;
  history.push_back(d->bytes);
  size_t held = 0, keep = 0;
  for (size_t i = history.size(); i-- > 0 && keep < kMaxHistory; keep++) {
    held += history[i]->size();
    if (held > kMaxHistoryBytes && keep > 0) break;
  }
  history.erase(history.begin(), history.end() - long(keep));
  d->undo.swap(history);
  d->redo.clear();
  d->adopt(std::move(next));
}

std::shared_ptr<const std::string> readFile(const char *path) {
  std::ifstream f(path, std::ios::binary);
  struct stat info {};
  if (!f || stat(path, &info) != 0 || !S_ISREG(info.st_mode) || info.st_size <= 0) return nullptr;
  // Read once into its final place: these files can be large.
  auto bytes = std::make_shared<std::string>(size_t(info.st_size), '\0');
  f.read(bytes->data(), std::streamsize(bytes->size()));
  return size_t(f.gcount()) == bytes->size() ? bytes : nullptr;
}

}  // namespace

extern "C" {

const char *qc_version(void) { return "0.1.0"; }

const char *qc_status_text(qc_status s) {
  switch (s) {
    case QC_OK: return "OK";
    case QC_ERR_ARGUMENT: return "Wrong argument.";
    case QC_ERR_FILE: return "This file can't be read as a PDF.";
    case QC_ERR_PASSWORD: return "This file needs a password.";
    case QC_ERR_PERMISSION: return "The author of this file doesn't allow changes.";
    case QC_ERR_REFUSED: return "This edit can't be made without damage, so nothing was changed.";
    case QC_ERR_NEEDS_CONSENT: return "This edit has a consequence that has to be accepted first.";
    case QC_ERR_STALE: return "The document has changed since this was read.";
    case QC_ERR_VERIFY: return "The saved file failed its check, so the edit was undone.";
    case QC_ERR_INTERNAL: return "Internal error.";
    case QC_ERR_CANCELLED: return "Cancelled.";
  }
  return "Unknown.";
}

static qc_status openShared(std::shared_ptr<const std::string> bytes, const char *password, bool evenIfDamaged, qc_doc **out) {
  auto d = std::make_unique<qc_doc>();
  d->password = password ? password : "";
  bool complete = false;
  try {
    static_cast<State &>(*d) = State::open(bytes, d->password);
    complete = d->pages > 0 && d->view->pageCount() == d->pages;
  } catch (WrongPassword &) {
    return QC_ERR_PASSWORD;
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &) {
  }
  if (!complete) {
    // In a damaged file qpdf may trip over encrypted data before it gets to
    // the password.
    auto view = std::make_unique<View>(bytes, d->password);
    if (view->needsPassword()) return QC_ERR_PASSWORD;
    if (!evenIfDamaged || !view->ok() || view->pageCount() <= 0) return QC_ERR_FILE;
    State only;
    only.pages = view->pageCount();
    only.view = std::move(view);
    only.bytes = std::move(bytes);
    only.canEdit = false;
    static_cast<State &>(*d) = std::move(only);
  }
  *out = d.release();
  return QC_OK;
}

qc_status qc_doc_open_bytes(const uint8_t *data, size_t size, const char *password, qc_doc **out) {
  if (!data || !size || !out) return QC_ERR_ARGUMENT;
  *out = nullptr;
  return guarded(nullptr, [&] {
    return openShared(std::make_shared<const std::string>(reinterpret_cast<const char *>(data), size), password, false, out);
  });
}

static qc_status openFile(const char *path, const char *password, bool evenIfDamaged, qc_doc **out) {
  if (!path || !out) return QC_ERR_ARGUMENT;
  *out = nullptr;
  return guarded(nullptr, [&] {
    auto bytes = readFile(path);
    if (!bytes) return QC_ERR_FILE;
    return openShared(std::move(bytes), password, evenIfDamaged, out);
  });
}

qc_status qc_doc_open_file(const char *path, const char *password, qc_doc **out) { return openFile(path, password, false, out); }

qc_status qc_doc_open_to_view(const char *path, const char *password, int from_disk, qc_doc **out) {
  if (!from_disk) return openFile(path, password, true, out);
  if (!path || !out) return QC_ERR_ARGUMENT;
  *out = nullptr;
  return guarded(nullptr, [&] {
    const int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return QC_ERR_FILE;
    struct stat info {};
    const bool usable = fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0;
    const size_t size = usable ? size_t(info.st_size) : 0;
    void *data = usable ? mmap(nullptr, size, PROT_READ, MAP_PRIVATE, fd, 0) : MAP_FAILED;
    close(fd);
    if (data == MAP_FAILED) return QC_ERR_FILE;
    std::shared_ptr<const void> owner(data, [size](const void *p) { munmap(const_cast<void *>(p), size); });
    auto d = std::make_unique<qc_doc>();
    d->password = password ? password : "";
    d->view = std::make_unique<View>(owner, static_cast<const char *>(data), size, d->password);
    if (d->view->needsPassword()) return QC_ERR_PASSWORD;
    d->pages = d->view->pageCount();
    if (d->pages <= 0) return QC_ERR_FILE;
    d->canEdit = false;
    *out = d.release();
    return QC_OK;
  });
}

void qc_doc_free(qc_doc *doc) {
  guarded(nullptr, [&] {
    delete doc;
    return QC_OK;
  });
}

const char *qc_doc_last_error(qc_doc *doc) { return doc ? doc->error.c_str() : ""; }

qc_status qc_doc_get_info(qc_doc *d, qc_doc_info *out) {
  if (!d || !out) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    *out = {d->pages, d->encrypted, d->canEdit, d->isSigned, d->revision, !d->undo.empty(), !d->redo.empty(), !d->pdf};
    return QC_OK;
  });
}

qc_status qc_page_size(qc_doc *d, int page, double *w, double *h, int *rotation) {
  if (!d || !w || !h) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    if (!d->view->pageExtent(page, *w, *h)) return QC_ERR_ARGUMENT;
    if (rotation) *rotation = 0;
    if (rotation && d->pdf) {
      auto r = QPDFPageDocumentHelper(*d->pdf).getAllPages().at(page).getAttribute("/Rotate", false);
      *rotation = r.isNumber() ? quarterTurns(r.getNumericValue()) : 0;
    }
    return QC_OK;
  });
}

qc_status qc_page_render(qc_doc *d, int page, double scale, uint8_t *rgba, int width, int height, int stride) {
  if (!d || !rgba || width <= 0 || height <= 0 || !(scale > 0)) return QC_ERR_ARGUMENT;
  if (width > 32768 || height > 32768 || int64_t(width) * height > 100000000 || stride < width * 4) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    Image i = d->view->render(page, scale, 0, 0, width, height, true);
    if (i.px.empty()) return QC_ERR_ARGUMENT;
    for (int y = 0; y < height; y++) memcpy(rgba + size_t(y) * stride, i.at(0, y), size_t(width) * 4);
    return QC_OK;
  });
}

qc_status qc_page_draw(qc_doc *d, int page, int pageWidth, int pageHeight, int left, int top, uint8_t *bgrx,
                       int width, int height, int stride, qc_should_cancel shouldCancel, void *context) {
  if (!d || page < 0 || page >= d->pages) return QC_ERR_ARGUMENT;
  if (!drawable(pageWidth, pageHeight, left, top, bgrx, width, height, stride)) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    if (shouldCancel && shouldCancel(context)) return QC_ERR_CANCELLED;
    return drawView(d, *d->view, page, {pageWidth, pageHeight, left, top, bgrx, width, height, stride}, shouldCancel, context);
  });
}

qc_status qc_page_to_view(qc_doc *d, int page, double x, double y, double *vx, double *vy) {
  if (!d || !vx || !vy) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    Matrix m;
    if (!pageGeometry(d, page, m)) return QC_ERR_ARGUMENT;
    Point p = m.apply(x, y);
    *vx = p.x;
    *vy = p.y;
    return QC_OK;
  });
}

qc_status qc_view_to_page(qc_doc *d, int page, double vx, double vy, double *x, double *y) {
  if (!d || !x || !y) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    Matrix m;
    if (!pageGeometry(d, page, m)) return QC_ERR_ARGUMENT;
    double u = vx - m.e, v = vy - m.f, det = m.det();
    *x = (u * m.d - v * m.c) / det;
    *y = (v * m.a - u * m.b) / det;
    return QC_OK;
  });
}

qc_status qc_page_open(qc_doc *d, int page, qc_page **out) {
  if (!d || !out || page < 0 || page >= d->pages) return QC_ERR_ARGUMENT;
  *out = nullptr;
  return guarded(d, [&] {
    if (!d->pdf) {
      d->note("This file can only be read.");
      return QC_ERR_REFUSED;
    }
    auto p = std::make_unique<qc_page>();
    p->doc = d;
    p->index = page;
    p->revision = d->revision;
    auto text = std::make_shared<PageText>(readLines(*d->pdf, page, d->fonts, *d->view));
    if (!d->canEdit)
      for (auto &l : text->lines) {
        l.reason = QC_REASON_NO_PERMISSION;
        l.detail = "The author of this file doesn't allow changes.";
      }
    p->text = std::move(text);
    *out = p.release();
    return QC_OK;
  });
}

void qc_page_free(qc_page *p) {
  guarded(nullptr, [&] {
    delete p;
    return QC_OK;
  });
}

qc_page_kind qc_page_get_kind(const qc_page *p) { return p ? p->text->kind : QC_PAGE_EMPTY; }
int qc_page_line_count(const qc_page *p) { return p ? int(p->text->lines.size()) : 0; }

qc_status qc_page_get_line(const qc_page *p, int i, qc_line_info *out) {
  if (!p || !out || i < 0 || i >= int(p->text->lines.size())) return QC_ERR_ARGUMENT;
  const Line &l = p->text->lines[i];
  *out = {};
  out->text = l.text.c_str();
  out->bounds = {l.bounds.x0, l.bounds.y0, l.bounds.x1, l.bounds.y1};
  std::copy(l.quad, l.quad + 8, out->quad);
  out->angle = std::atan2(l.uy, l.ux) * 180 / 3.14159265358979323846;
  out->baseline_x = l.origin.x;
  out->baseline_y = l.origin.y;
  out->font_name = l.font.c_str();
  out->font_size = l.size;
  out->color_rgba = l.color;
  out->run_count = l.runs;
  out->editable = l.reason == QC_REASON_NONE;
  out->reason = l.reason;
  out->detail = l.detail.c_str();
  return QC_OK;
}

int qc_page_line_at(const qc_page *p, double x, double y) {
  if (!p) return -1;
  int best = -1;
  double least = 1e30;
  for (size_t i = 0; i < p->text->lines.size(); i++) {
    const Line &l = p->text->lines[i];
    const double *q = l.quad;
    double wx = q[2] - q[0], wy = q[3] - q[1], hx = q[6] - q[0], hy = q[7] - q[1];
    double w2 = wx * wx + wy * wy, h2 = hx * hx + hy * hy;
    if (w2 <= 0 || h2 <= 0) continue;
    double u = ((x - q[0]) * wx + (y - q[1]) * wy) / w2, v = ((x - q[0]) * hx + (y - q[1]) * hy) / h2;
    double slack = 0.15 * l.size / std::sqrt(w2);
    if (u < -slack || u > 1 + slack || v < -0.1 || v > 1.1) continue;
    double d = std::fabs(v - 0.45);
    if (d < least) least = d, best = int(i);
  }
  return best;
}

int qc_doc_add_font(qc_doc *d, const uint8_t *data, size_t size, int face) {
  if (!d || !data || !size) return -1;
  return guarded(d, -1, [&] {
    auto f = Face::open(std::string(reinterpret_cast<const char *>(data), size), face);
    if (!f || !FT_IS_SFNT(f->ft())) return -1;
    d->supplied.push_back(f);
    return int(d->supplied.size()) - 1;
  });
}

qc_status qc_doc_clear_fonts(qc_doc *d) {
  if (!d) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    d->supplied.clear();
    return QC_OK;
  });
}

qc_status qc_plan_edit(const qc_page *page, int line, const char *text, const qc_edit_options *options, qc_plan **out) {
  if (!page || !text || !out || line < 0 || line >= int(page->text->lines.size())) return QC_ERR_ARGUMENT;
  *out = nullptr;
  qc_doc *d = page->doc;
  return guarded(d, [&] {
    if (page->revision != d->revision) return QC_ERR_STALE;
    auto p = std::make_unique<qc_plan>();
    p->doc = d;
    p->revision = d->revision;
    p->page = page->text;
    p->supplied = d->supplied;
    p->request.page = page->index;
    p->request.line = line;
    if (options) {
      p->request.anchor = options->anchor;
      p->request.matchFont = options->match_font_id;
      p->request.size = options->size;
      p->request.recolor = options->has_color != 0;
      p->request.color = options->color & ~255u;
    }
    std::string why;
    if (!normalizeInput(text, p->request.text, why)) {
      p->plan.message = why;
    } else {
      p->plan = planEdit(*page->text, p->request, p->supplied, *d->view);
    }
    // Don't ask for consent to something that then turns out to be impossible.
    if (p->plan.possible && p->plan.changes && p->plan.flags & QC_FLAG_COLLISION && !(options && options->is_draft)) {
      rehearse(p.get());
      if (!p->edited) giveUp(p.get());
    }
    p->flags = p->plan.flags;
    if (d->isSigned) p->flags |= QC_FLAG_SIGNED;
    if (p->plan.possible && p->plan.changes) {
      if (p->flags & QC_FLAG_COLLISION) p->consent |= QC_ALLOW_COLLISION;
      if (p->flags & QC_FLAG_SIGNED) p->consent |= QC_ALLOW_BREAK_SIGNATURE;
    }
    for (auto &l : p->plan.letters) p->letterText.push_back(toUtf8(l.text));
    *out = p.release();
    return QC_OK;
  });
}

void qc_plan_free(qc_plan *p) {
  guarded(nullptr, [&] {
    delete p;
    return QC_OK;
  });
}

qc_status qc_plan_get_info(const qc_plan *p, qc_plan_info *out) {
  if (!p || !out) return QC_ERR_ARGUMENT;
  *out = {};
  out->can_apply = p->plan.possible;
  out->flags = p->flags;
  out->anchor = p->plan.anchor;
  const Rect &o = p->page->lines[p->request.line].bounds;
  out->old_bounds = {o.x0, o.y0, o.x1, o.y1};
  const Rect &n = p->plan.possible ? p->plan.newBounds : o;
  out->new_bounds = {n.x0, n.y0, n.x1, n.y1};
  out->width_change = p->plan.widthChange;
  out->message = p->plan.message.c_str();
  out->letter_count = int(p->plan.letters.size());
  out->candidate_count = int(p->plan.candidates.size());
  out->needs_consent = int(p->consent);
  return QC_OK;
}

qc_status qc_plan_get_letter(const qc_plan *p, int i, qc_letter *out) {
  if (!p || !out || i < 0 || i >= int(p->plan.letters.size())) return QC_ERR_ARGUMENT;
  const PlanLetter &l = p->plan.letters[i];
  *out = {p->letterText[i].c_str(), l.step, l.font.c_str(), l.detail.c_str(), l.unsupported};
  return QC_OK;
}

qc_status qc_plan_get_candidate(const qc_plan *p, int i, qc_candidate *out) {
  if (!p || !out || i < 0 || i >= int(p->plan.candidates.size())) return QC_ERR_ARGUMENT;
  const Candidate &c = p->plan.candidates[i];
  *out = {c.id, c.name.c_str(), c.match.score(), c.match.shape, c.match.width, c.match.weight,
          c.match.slant, c.match.xHeight, c.coversAll, c.allowed, c.detail.c_str()};
  return QC_OK;
}

qc_status qc_plan_get_place(const qc_plan *p, int i, qc_place *out) {
  if (!p || !out || i < 0 || i >= int(p->plan.letters.size())) return QC_ERR_ARGUMENT;
  if (!p->plan.placed) return QC_ERR_REFUSED;
  const Place at = placeOf(*p->page, p->request, p->plan, p->plan.slots[i]);
  *out = {at.from.x, at.from.y, at.to.x, at.to.y, at.up.x, at.up.y};
  return QC_OK;
}

qc_status qc_page_draw_without_line(const qc_page *p, int line, int pageWidth, int pageHeight, int left, int top, uint8_t *bgrx,
                                    int width, int height, int stride) {
  if (!p || line < 0 || line >= int(p->text->lines.size())) return QC_ERR_ARGUMENT;
  if (!drawable(pageWidth, pageHeight, left, top, bgrx, width, height, stride)) return QC_ERR_ARGUMENT;
  qc_doc *d = p->doc;
  return guarded(d, [&] {
    if (p->revision != d->revision) return QC_ERR_STALE;
    if (const Line &l = p->text->lines[line]; l.reason != QC_REASON_NONE) {
      d->note(l.detail.c_str());
      return QC_ERR_REFUSED;
    }
    if (p->withoutLine != line) {
      std::unique_ptr<View> view;
      try {
        QPDF copy;
        openPdf(copy, *d->bytes, d->password);
        FontCache fonts;
        PageText text;
        text.content = readPage(copy, QPDFPageDocumentHelper(copy).getAllPages().at(p->index), fonts);
        if (text.content.glyphs.size() != p->text->content.glyphs.size()) throw std::runtime_error("the page reads differently");
        text.lines = {p->text->lines[line]};
        eraseLine(copy, text, p->index, 0);
        view = std::make_unique<View>(std::make_shared<const std::string>(writePdf(copy)), d->password);
        if (!view->ok() || view->pageCount() != d->pages) view.reset();
      } catch (std::bad_alloc &) {
        throw;
      } catch (std::exception &e) {
        d->note(e.what());
      }
      p->without = std::move(view);
      p->withoutLine = line;
    }
    if (!p->without) return QC_ERR_REFUSED;
    return drawView(d, *p->without, p->index, {pageWidth, pageHeight, left, top, bgrx, width, height, stride}, nullptr, nullptr);
  });
}

qc_status qc_plan_draw_letters(const qc_plan *p, int pageWidth, int pageHeight, int left, int top, uint8_t *bgrx, int width,
                               int height, int stride) {
  if (!p || !drawable(pageWidth, pageHeight, left, top, bgrx, width, height, stride)) return QC_ERR_ARGUMENT;
  qc_doc *d = p->doc;
  return guarded(d, [&] {
    if (p->revision != d->revision) return QC_ERR_STALE;
    if (!p->plan.placed) return QC_ERR_REFUSED;
    drawLetters(*d->view, *p->page, p->request, p->plan, {pageWidth, pageHeight, left, top, bgrx, width, height, stride});
    return QC_OK;
  });
}

qc_status qc_plan_check(qc_plan *p) {
  if (!p) return QC_ERR_ARGUMENT;
  qc_doc *d = p->doc;
  return guarded(d, [&] {
    if (p->revision != d->revision) return QC_ERR_STALE;
    if (!d->canEdit) return QC_ERR_PERMISSION;
    if (!p->plan.possible) return QC_ERR_REFUSED;
    if (!p->plan.changes) return QC_OK;
    rehearse(p);
    if (p->edited) return QC_OK;
    giveUp(p);
    return p->unbuildable ? QC_ERR_REFUSED : QC_ERR_VERIFY;
  });
}

qc_status qc_plan_draw(qc_plan *p, int pageWidth, int pageHeight, int left, int top, uint8_t *bgrx, int width, int height,
                       int stride) {
  if (!p || !drawable(pageWidth, pageHeight, left, top, bgrx, width, height, stride)) return QC_ERR_ARGUMENT;
  qc_doc *d = p->doc;
  return guarded(d, [&] {
    if (p->revision != d->revision) return QC_ERR_STALE;
    const bool same = p->plan.possible && !p->plan.changes;
    if (!same && !p->edited) return QC_ERR_REFUSED;
    if (!same && !p->shown) p->shown = std::make_unique<View>(p->edited, d->password);
    return drawView(d, same ? *d->view : *p->shown, p->request.page,
                    {pageWidth, pageHeight, left, top, bgrx, width, height, stride}, nullptr, nullptr);
  });
}

qc_status qc_plan_apply(qc_plan *p, uint32_t consent, qc_edit_result *out) {
  if (!p || !out) return QC_ERR_ARGUMENT;
  *out = {};
  qc_doc *d = p->doc;
  auto finish = [&](qc_status s, std::string message) {
    p->message = std::move(message);
    out->status = s;
    out->message = p->message.c_str();
    return s;
  };
  qc_status s = guarded(d, [&] {
    if (p->revision != d->revision) return finish(QC_ERR_STALE, qc_status_text(QC_ERR_STALE));
    if (!d->canEdit) return finish(QC_ERR_PERMISSION, qc_status_text(QC_ERR_PERMISSION));
    if (!p->plan.possible) return finish(QC_ERR_REFUSED, p->plan.message);
    if (!p->plan.changes) return finish(QC_OK, "Nothing changed.");
    if (p->consent & ~consent) {
      std::string m;
      if (p->consent & ~consent & QC_ALLOW_COLLISION) m += "The new text runs over other content. ";
      if (p->consent & ~consent & QC_ALLOW_BREAK_SIGNATURE) m += "This edit invalidates the digital signature. ";
      m.pop_back();
      return finish(QC_ERR_NEEDS_CONSENT, m);
    }
    rehearse(p);
    const CheckReport &r = p->report;
    if (p->unbuildable) return finish(QC_ERR_REFUSED, r.message);
    out->letters_checked = r.letters;
    out->pages_compared = r.pages;
    out->pixels_changed = r.inside;
    out->pixels_outside = r.outside;
    if (!r.ok) return finish(QC_ERR_VERIFY, r.message);
    // Prepare everything that can fail, then switch.
    State next = State::open(p->edited, d->password);
    finish(QC_OK, "Saved and checked.");
    advance(d, std::move(next));
    return QC_OK;
  });
  if (s != out->status || !out->message) {
    out->status = s;
    out->message = "Out of memory or an internal error. Nothing was changed.";
  }
  return s;
}

static qc_status step(qc_doc *d, std::vector<std::shared_ptr<const std::string>> &from,
                      std::vector<std::shared_ptr<const std::string>> &to) {
  return guarded(d, [&] {
    if (from.empty()) return QC_ERR_ARGUMENT;
    State next = State::open(from.back(), d->password);
    to.push_back(d->bytes);
    from.pop_back();
    d->adopt(std::move(next));
    return QC_OK;
  });
}

qc_status qc_doc_undo(qc_doc *d) { return d ? step(d, d->undo, d->redo) : QC_ERR_ARGUMENT; }
qc_status qc_doc_redo(qc_doc *d) { return d ? step(d, d->redo, d->undo) : QC_ERR_ARGUMENT; }

qc_status qc_doc_replace(qc_doc *d, const char *path) {
  if (!d || !path) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    auto refuse = [&](const char *why) {
      d->note(why);
      return QC_ERR_REFUSED;
    };
    if (!d->pdf) return refuse("This file can only be read.");
    if (!d->canEdit) return refuse(qc_status_text(QC_ERR_PERMISSION));
    auto bytes = readFile(path);
    if (!bytes) return QC_ERR_FILE;
    State next;
    try {
      next = State::open(std::move(bytes), d->password);
    } catch (WrongPassword &) {
      return QC_ERR_PASSWORD;
    } catch (std::bad_alloc &) {
      throw;
    } catch (std::exception &e) {
      d->note(e.what());
      return QC_ERR_FILE;
    }
    if (!next.canEdit) return refuse(qc_status_text(QC_ERR_PERMISSION));
    if (next.pages != d->pages || next.view->pageCount() != d->pages) return refuse("The other file has another number of pages.");
    for (int i = 0; i < d->pages; i++) {
      double w = 0, h = 0, u = 0, v = 0;
      if (!d->view->pageExtent(i, w, h) || !next.view->pageExtent(i, u, v) || w != u || h != v)
        return refuse("The pages of the other file have other sizes.");
    }
    advance(d, std::move(next));
    return QC_OK;
  });
}

qc_status qc_doc_get_bytes(qc_doc *d, const uint8_t **data, size_t *size) {
  if (!d || !data || !size) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    if (!d->bytes) return QC_ERR_REFUSED;
    *data = reinterpret_cast<const uint8_t *>(d->bytes->data());
    *size = d->bytes->size();
    return QC_OK;
  });
}

qc_status qc_doc_save_file(qc_doc *d, const char *path) {
  if (!d || !path) return QC_ERR_ARGUMENT;
  return guarded(d, [&] {
    if (!d->bytes) return QC_ERR_REFUSED;
    // A short name of its own: the file's name may be as long as a name can be, and nothing may be overwritten.
    const char *slash = strrchr(path, '/');
    std::string tmp = (slash ? std::string(path, size_t(slash + 1 - path)) : std::string()) + ".quire-save-XXXXXX";
    // Without fsync, a power cut after the rename could leave an empty file in place of the old one.
    const int fd = mkstemp(tmp.data());
    struct stat old {};
    bool written = fd >= 0 && fchmod(fd, stat(path, &old) == 0 ? old.st_mode & 0777 : 0644) == 0;
    for (size_t at = 0; written && at < d->bytes->size();) {
      const ssize_t n = write(fd, d->bytes->data() + at, std::min<size_t>(d->bytes->size() - at, 1u << 30));
      if (n > 0) at += size_t(n);
      else if (n == 0 || errno != EINTR) written = false;
    }
    written = written && fsync(fd) == 0;
    if (fd >= 0) written = close(fd) == 0 && written;
    if (!written) {
      if (fd >= 0) std::remove(tmp.c_str());
      d->error = "The file couldn't be written.";
      return QC_ERR_FILE;
    }
    if (std::rename(tmp.c_str(), path) != 0) {
      std::remove(tmp.c_str());
      d->error = "The file couldn't be replaced.";
      return QC_ERR_FILE;
    }
    return QC_OK;
  });
}

}  // extern "C"
