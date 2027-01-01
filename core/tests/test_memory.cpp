// Lets every kind of allocation fail once, with an exception that isn't derived
// from std::exception, as PDFium's own allocator does. No call may let it out,
// and the document has to stay usable and unchanged.
#include <dlfcn.h>
#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

#include "quire_core.h"

struct NoMemory {};
static long countdown = -1;  // allocations left before one fails; -1 when off

// PDFium is built without exceptions and handles its own failures.
static bool fromPdfium(void *caller) {
  Dl_info i;
  return dladdr(caller, &i) && i.dli_fname && strstr(i.dli_fname, "libpdfium");
}
static void *allocate(size_t n, void *caller) {
  if (countdown > 0 && !fromPdfium(caller) && --countdown == 0) {
    countdown = -1;
    throw NoMemory();
  }
  void *p = malloc(n ? n : 1);
  if (!p) abort();
  return p;
}
void *operator new(size_t n) { return allocate(n, __builtin_return_address(0)); }
void *operator new[](size_t n) { return allocate(n, __builtin_return_address(0)); }
void operator delete(void *p) noexcept { free(p); }
void operator delete[](void *p) noexcept { free(p); }
void operator delete(void *p, size_t) noexcept { free(p); }
void operator delete[](void *p, size_t) noexcept { free(p); }

static int failures = 0;
#define CHECK(c)                                                 \
  do {                                                           \
    if (!(c)) failures++, printf("FAILED line %d: %s\n", __LINE__, #c); \
  } while (0)

static std::vector<uint8_t> file;

static qc_doc *open() {
  qc_doc *d = nullptr;
  CHECK(qc_doc_open_bytes(file.data(), file.size(), nullptr, &d) == QC_OK);
  return d;
}
static std::string bytes(qc_doc *d) {
  const uint8_t *p = nullptr;
  size_t n = 0;
  CHECK(qc_doc_get_bytes(d, &p, &n) == QC_OK);
  return {reinterpret_cast<const char *>(p), n};
}
static qc_plan *plan(qc_page *page, const char *text) {
  qc_plan *p = nullptr;
  for (int i = 0; i < qc_page_line_count(page) && !p; i++) {
    qc_line_info l;
    qc_page_get_line(page, i, &l);
    if (!strcmp(l.text, "Invoice total 120")) CHECK(qc_plan_edit(page, i, text, nullptr, &p) == QC_OK);
  }
  CHECK(p);
  return p;
}

// Fails the 1st, 2nd, 3rd ... allocation of a call until it gets through.
static void sweep(const char *name, const std::function<bool()> &call) {
  int refused = 0, rounds = 0;
  for (long n = 1;; n += 1 + n / 40, rounds++) {
    countdown = n;
    const bool ok = call();
    const bool fired = countdown == -1;
    countdown = -1;
    refused += !ok;
    if (!fired) {
      CHECK(ok);
      break;
    }
  }
  printf("%s: %d rounds, %d failed cleanly\n", name, rounds, refused);
  CHECK(refused > 0);
}

int main(int argc, char **argv) {
  FILE *f = argc > 1 ? fopen(argv[1], "rb") : nullptr;
  if (!f) return 2;
  for (int c; (c = fgetc(f)) != EOF;) file.push_back(uint8_t(c));
  fclose(f);

  sweep("open", [] {
    qc_doc *d = nullptr;
    const bool ok = qc_doc_open_bytes(file.data(), file.size(), nullptr, &d) == QC_OK;
    CHECK(ok == (d != nullptr));
    qc_doc_free(d);
    return ok;
  });
  sweep("open file", [&] {
    qc_doc *d = nullptr;
    const bool ok = qc_doc_open_file(argv[1], nullptr, &d) == QC_OK;
    CHECK(ok == (d != nullptr));
    qc_doc_free(d);
    return ok;
  });
  qc_doc *d = open();
  sweep("page", [&] {
    qc_page *p = nullptr;
    const bool ok = qc_page_open(d, 0, &p) == QC_OK;
    CHECK(ok == (p != nullptr));
    qc_page_free(p);
    return ok;
  });
  sweep("render", [&] {
    std::vector<uint8_t> px;
    const long armed = countdown;
    countdown = -1;
    px.resize(64 * 64 * 4);
    countdown = armed;
    return qc_page_render(d, 0, 0.1, px.data(), 64, 64, 64 * 4) == QC_OK;
  });
  sweep("coordinates", [&] {
    double x, y;
    return qc_page_to_view(d, 0, 1, 1, &x, &y) == QC_OK;
  });
  qc_page *page = nullptr;
  CHECK(qc_page_open(d, 0, &page) == QC_OK);
  sweep("plan", [&] {
    qc_plan *p = nullptr;
    const bool ok = qc_plan_edit(page, 1, "Invoice sum", nullptr, &p) == QC_OK;
    CHECK(ok == (p != nullptr));
    qc_plan_free(p);
    return ok;
  });
  static std::vector<uint8_t> px(64 * 64 * 4);
  sweep("letters", [&] {
    const long armed = countdown;
    countdown = -1;
    qc_plan *p = plan(page, "Invoice sum 3457");
    countdown = armed;
    const bool ok = qc_plan_draw_letters(p, 612, 792, 72, 170, px.data(), 64, 64, 64 * 4) == QC_OK;
    const bool fired = countdown == -1;
    countdown = -1;
    qc_plan_free(p);
    countdown = fired ? -1 : armed;
    return ok;
  });
  sweep("without line", [&] {
    const long armed = countdown;
    countdown = -1;
    qc_page *fresh = nullptr;
    CHECK(qc_page_open(d, 0, &fresh) == QC_OK);
    countdown = armed;
    const qc_status s = qc_page_draw_without_line(fresh, 1, 612, 792, 72, 170, px.data(), 64, 64, 64 * 4);
    const bool fired = countdown == -1;
    countdown = -1;
    if (s != QC_OK) CHECK(qc_page_draw_without_line(fresh, 1, 612, 792, 72, 170, px.data(), 64, 64, 64 * 4) == QC_OK);
    qc_page_free(fresh);
    countdown = fired ? -1 : armed;
    return s == QC_OK;
  });
  sweep("check", [&] {
    const long armed = countdown;
    countdown = -1;
    const std::string before = bytes(d);
    qc_plan *p = plan(page, "Invoice sum 3457");
    countdown = armed;
    const qc_status s = qc_plan_check(p);
    const bool ok = s == QC_OK && qc_plan_draw(p, 612, 792, 72, 170, px.data(), 64, 64, 64 * 4) == QC_OK;
    const bool fired = countdown == -1;
    countdown = -1;
    if (s != QC_OK) CHECK(qc_plan_draw(p, 612, 792, 72, 170, px.data(), 64, 64, 64 * 4) == QC_ERR_REFUSED);
    CHECK(bytes(d) == before);
    qc_plan_free(p);
    countdown = fired ? -1 : armed;
    return ok;
  });
  qc_page_free(page);
  qc_doc_free(d);

  // Each round needs a fresh document, because the last one succeeds.
  auto step = [&](const char *name, bool edited, const std::function<qc_status(qc_doc *, qc_plan *)> &call) {
    sweep(name, [&] {
      const long armed = countdown;
      countdown = -1;
      qc_doc *d = open();
      qc_page *page = nullptr;
      CHECK(qc_page_open(d, 0, &page) == QC_OK);
      qc_plan *p = plan(page, "Invoice sum 3457");
      if (edited) {
        qc_edit_result r;
        CHECK(qc_plan_apply(p, 0, &r) == QC_OK);
      }
      const std::string before = bytes(d);
      qc_doc_info a, b;
      CHECK(qc_doc_get_info(d, &a) == QC_OK);
      countdown = armed;
      const qc_status s = call(d, p);
      const bool fired = countdown == -1;
      countdown = -1;
      CHECK(qc_doc_get_info(d, &b) == QC_OK);
      if (s != QC_OK) {
        CHECK(bytes(d) == before);
        CHECK(a.revision == b.revision && a.can_undo == b.can_undo && a.can_redo == b.can_redo);
        CHECK(call(d, p) == QC_OK);  // still works once there is memory again
      }
      CHECK(bytes(d) != before);
      qc_plan_free(p);
      qc_page_free(page);
      qc_doc_free(d);
      countdown = fired ? -1 : armed;
      return s == QC_OK;
    });
  };
  step("apply", false, [](qc_doc *, qc_plan *p) {
    qc_edit_result r;
    const qc_status s = qc_plan_apply(p, 0, &r);
    CHECK(s == r.status && r.message && *r.message);
    return s;
  });
  step("undo", true, [](qc_doc *d, qc_plan *) { return qc_doc_undo(d); });

  const std::string other = "/tmp/quire-memory-" + std::to_string(getpid()) + ".pdf";
  {
    qc_doc *d = open();
    qc_page *page = nullptr;
    CHECK(qc_page_open(d, 0, &page) == QC_OK);
    qc_plan *p = plan(page, "Invoice 1");
    qc_edit_result r;
    CHECK(qc_plan_apply(p, 0, &r) == QC_OK && qc_doc_save_file(d, other.c_str()) == QC_OK);
    qc_plan_free(p);
    qc_page_free(page);
    qc_doc_free(d);
  }
  step("replace", true, [&](qc_doc *d, qc_plan *) { return qc_doc_replace(d, other.c_str()); });
  unlink(other.c_str());

  printf("%d failures\n", failures);
  return failures != 0;
}
