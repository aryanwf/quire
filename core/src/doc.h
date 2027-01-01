#pragma once
#include <memory>
#include <mutex>
#include <qpdf/QPDF.hh>
#include <string>
#include <type_traits>
#include <vector>

#include "edit.h"
#include "lock.h"
#include "quire_core.h"

namespace qc {

// Everything that belongs to one version of the file. It is built completely
// before it replaces the previous one, so a failure can't leave a mixture.
struct State {
  std::shared_ptr<const std::string> bytes;
  std::unique_ptr<QPDF> pdf;
  std::unique_ptr<View> view;
  FontCache fonts;
  int pages = 0;
  bool encrypted = false, canEdit = true, isSigned = false;

  static State open(std::shared_ptr<const std::string> bytes, const std::string &password);

 private:
  bool findSignature();
};
static_assert(std::is_nothrow_move_assignable_v<State>);

}  // namespace qc

struct qc_doc : qc::State {
  std::string password, error;
  std::vector<std::shared_ptr<const std::string>> undo, redo;
  qc::SuppliedFonts supplied;
  int revision = 1;

  void adopt(qc::State &&next) noexcept {
    static_cast<qc::State &>(*this) = std::move(next);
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

namespace qc {

// Runs one call. No exception may leave the C interface; PDFium's allocator can
// even throw types that aren't derived from the std::exception known here.
template <class R, class F>
R guarded(qc_doc *d, R failed, F &&f) noexcept {
  try {
    std::lock_guard<std::recursive_mutex> g(engineLock());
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

// From a page's user space to displayed points. False if there is no such page.
bool pageGeometry(qc_doc *d, int page, Matrix &m);

// Replaces the document's state as one change that can be undone.
void advance(qc_doc *d, State &&next);

}  // namespace qc
