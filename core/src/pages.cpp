// Makes new PDF files from a list of pages. What belongs to a page comes along; the result is checked before it is kept.
#include "pages.h"

#include <sys/stat.h>

#include <algorithm>
#include <cerrno>
#include <climits>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <qpdf/Buffer.hh>
#include <qpdf/PDFVersion.hh>
#include <qpdf/QPDFWriter.hh>

using namespace qc;

namespace {

void setText(char *to, size_t size, const std::string &s) { snprintf(to, size, "%s", s.c_str()); }

[[noreturn]] void cantWrite(int error) {
  if (error == ENOSPC || error == EDQUOT) throw PagesFailure{QC_PAGES_DISK_FULL, "There isn't enough free space for the new file."};
  if (error == EEXIST) throw PagesFailure{QC_PAGES_OUTPUT_EXISTS, "A file with that name already exists."};
  throw PagesFailure{QC_PAGES_CANT_WRITE, "The new file couldn't be written."};
}

constexpr double kLargestPage = 14400;  // points, the limit of most programs

void checkItems(const qc_page_item *items, int count, int sources) {
  for (int i = 0; i < count; i++) {
    const qc_page_item &it = items[i];
    bool ok = it.source >= QC_BLANK_PAGE && it.source < sources && it.turn % 90 == 0 && it.turn > -3600 && it.turn < 3600 &&
              it.crop >= QC_CROP_KEEP && it.crop <= QC_CROP_NONE;
    if (it.source == QC_BLANK_PAGE)
      ok = ok && it.width >= 3 && it.height >= 3 && it.width <= kLargestPage && it.height <= kLargestPage && it.crop == QC_CROP_KEEP;
    else
      ok = ok && it.page >= 0;
    if (it.crop == QC_CROP_SET)
      ok = ok && it.left >= 0 && it.top >= 0 && it.right <= 1 && it.bottom <= 1 && it.right - it.left >= 0.001 && it.bottom - it.top >= 0.001;
    if (!ok) throw PagesFailure{QC_PAGES_ARGUMENT, "Wrong argument."};
  }
}

// The author's restrictions hold, and a result can only carry those of the first source.
void checkPermissions(const std::vector<std::unique_ptr<Book>> &books, const qc_page_item *items, int count, bool extract) {
  for (auto &b : books) {
    auto refuse = [&](const char *why) { throw PagesFailure{QC_PAGES_PERMISSION, why, b->number}; };
    const bool used = std::find(b->kept.begin(), b->kept.end(), 1) != b->kept.end();
    if (b->number == 0) {
      if (!b->canChange) refuse("The author of this file doesn't allow changes to its pages.");
      if (extract && !b->canCopy) refuse("The author of this file doesn't allow copying its pages.");
    } else if (used && b->isRestricted) {
      refuse("The author of this file has restricted what may be done with it. Unlock it with its owner password first.");
    }
    for (int i = 0; i < count; i++)
      if (items[i].source == b->number && items[i].crop != QC_CROP_KEEP && !b->canCrop) refuse("The author of this file doesn't allow changes.");
  }
}

Object blankPage(QPDF &pdf, const qc_page_item &item) {
  const bool sideways = item.turn % 180 != 0;
  auto number = [](double v) { return Object::newReal(v, 2); };
  Object box = Object::newArray(std::vector<Object>{Object::newInteger(0), Object::newInteger(0), number(sideways ? item.height : item.width),
                                                    number(sideways ? item.width : item.height)});
  return pdf.makeIndirectObject(Object::newDictionary(
      {{"/Type", Object::newName("/Page")}, {"/MediaBox", box}, {"/Resources", Object::newDictionary()}}));
}

void frame(Object page, const qc_page_item &item) {
  const Frame f = framed(page, item);
  if (item.crop == QC_CROP_NONE) page.removeKey("/CropBox");
  if (item.crop == QC_CROP_SET) {
    auto number = [](double v) { return Object::newReal(v, 4); };
    page.replaceKey("/CropBox", Object::newArray(std::vector<Object>{number(f.x0), number(f.y0), number(f.x1), number(f.y1)}));
  }
  if (item.crop != QC_CROP_KEEP || item.turn % 360) page.removeKey("/Thumb");
  if (item.turn % 360) page.replaceKey("/Rotate", Object::newInteger(f.rotate));
}

std::string write(Book &base, const std::vector<std::unique_ptr<Book>> &books) {
  QPDF &pdf = base.pdf;
  // What is there stays byte for byte as it was packed. Only the lists of objects that the writer adds get packed.
  for (auto &o : pdf.getAllObjects())
    if (o.isStream()) o.setFilterOnWrite(false);
  QPDFWriter w(pdf);
  w.setOutputMemory();
  w.setDecodeLevel(qpdf_dl_none);
  w.setCompressStreams(true);
  const bool compact = std::any_of(books.begin(), books.end(), [](auto &b) { return b->compact; });
  w.setObjectStreamMode(compact ? qpdf_o_generate : qpdf_o_disable);
  for (auto &b : books) w.setMinimumPDFVersion(b->pdf.getVersionAsPDFVersion());
  w.write();
  auto b = w.getBufferSharedPointer();
  return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
}

std::string explain(uint32_t w) {
  std::string m;
  auto add = [&](uint32_t bit, const char *text) {
    if (!(w & bit)) return;
    if (!m.empty()) m += ' ';
    m += text;
  };
  add(QC_PAGES_WARN_SIGNED, "Its digital signatures are no longer valid.");
  add(QC_PAGES_WARN_CROPPED, "Cropping hides the rest of a page but doesn't remove it from the file.");
  add(QC_PAGES_WARN_LINKS, "Some links led to pages that aren't included.");
  add(QC_PAGES_WARN_ATTACHMENTS, "Attached files weren't included.");
  add(QC_PAGES_WARN_DAMAGED, "A file was damaged, so the result may have the same faults.");
  add(QC_PAGES_WARN_TAGS, "Its accessibility tags were damaged and couldn't be kept.");
  // Renamed fields and the dropped XFA copy of a form don't show, so they are only flagged.
  return m;
}

void make(const char *const *paths, int sourceCount, const qc_page_item *items, int count, const char *output, uint32_t options,
          qc_pages_progress progress, void *context, qc_pages_result &out) {
  struct stat st;
  if (lstat(output, &st) == 0) cantWrite(EEXIST);
  if (count < 1) throw PagesFailure{QC_PAGES_NO_PAGES, "A document needs at least one page."};
  checkItems(items, count, sourceCount);
  const bool extract = options & QC_PAGES_EXTRACT;
  auto pause = [&](int done) {
    if (progress && progress(context, done, count)) throw PagesFailure{QC_PAGES_CANCELLED, "Cancelled."};
  };

  std::vector<std::unique_ptr<Book>> books;
  for (int i = 0; i < sourceCount; i++) {
    books.push_back(std::make_unique<Book>(i, paths[i]));
    pause(0);
  }
  std::vector<std::vector<int>> wanted(books.size());
  std::vector<std::vector<int>> first(books.size());
  for (auto &b : books) first[b->number].assign(b->pages.size(), -1);
  for (int i = 0; i < count; i++) {
    if (items[i].source < 0) continue;
    Book &b = *books[items[i].source];
    if (items[i].page >= int(b.pages.size())) throw PagesFailure{QC_PAGES_ARGUMENT, "There is no such page.", b.number};
    wanted[b.number].push_back(items[i].page);
    if (int &at = first[b.number][items[i].page]; at < 0) at = i;
    if (items[i].crop == QC_CROP_SET) out.warnings |= QC_PAGES_WARN_CROPPED;
  }
  for (auto &b : books) {
    for (size_t i = 0; i < b->pages.size(); i++) b->kept[i] = first[b->number][i] >= 0;
    b->drops = std::find(b->kept.begin(), b->kept.end(), 0) != b->kept.end();
  }
  checkPermissions(books, items, count, extract);
  for (auto &b : books) {
    if (b->isSigned && !(options & QC_PAGES_BREAK_SIGNATURE) && (b->number == 0 || !wanted[b->number].empty()))
      throw PagesFailure{QC_PAGES_NEEDS_CONSENT, b->number == 0 ? "This document is digitally signed. Changing its pages makes the signature invalid."
                                                                : "An added document is digitally signed. Its signature won't be valid here.", b->number};
    if (b->isSigned && !wanted[b->number].empty()) out.warnings |= QC_PAGES_WARN_SIGNED;
  }

  Book &base = *books[0];
  bool inOrder = int(base.pages.size()) == count;
  for (int i = 0; inOrder && i < count; i++) inOrder = items[i].source == 0 && items[i].page == i;
  Object root = base.pdf.getRoot();
  if (Object form = root.getKey("/AcroForm"); !inOrder && isDict(form) && form.hasKey("/XFA")) {
    // It describes the form a second time, page by page, for Adobe's programs only.
    form.removeKey("/XFA");
    out.warnings |= QC_PAGES_WARN_XFA;
  }

  std::vector<std::vector<Object>> taken(books.size());
  for (auto &b : books) {
    if (b->number > 0 && wanted[b->number].empty()) continue;
    b->trim(extract);
    taken[b->number] = b->take(wanted[b->number], [&] { pause(0); });
    pause(0);
  }
  Joiner joiner(base, [&](int book, int page) { return first[book][page]; });
  for (auto &b : books)
    if (b->number > 0 && !wanted[b->number].empty()) {
      taken[b->number] = joiner.add(*b, taken[b->number]);
      pause(0);
    }
  const auto outlineStarts = joiner.joinOutlines();

  std::vector<Object> pages, labels;
  const bool labelled = std::any_of(books.begin(), books.end(), [&](auto &b) { return !b->labels.empty() && !wanted[b->number].empty(); });
  std::vector<size_t> next(books.size());
  for (int i = 0; i < count; i++) {
    const int s = items[i].source;
    Object page = s < 0 ? blankPage(base.pdf, items[i]) : taken[s][next[s]++];
    if (s >= 0) frame(page, items[i]);
    pages.push_back(page);
    labels.push_back(!labelled || (s >= 0 && books[s]->labels.empty()) ? Object::newNull()
                     : s < 0                                          ? Object::newDictionary()
                                                                      : books[s]->labels[items[i].page]);
  }
  if (!inOrder) {
    if (Object viewing = root.getKey("/ViewerPreferences"); isDict(viewing)) viewing.removeKey("/PrintPageRange");
    for (auto &l : labels)
      if (isDict(l) && l.isIndirect()) l = l.shallowCopy();
    writeLabels(base.pdf, labels);
  }
  Object tree = root.getKey("/Pages");
  for (auto &page : pages) page.replaceKey("/Parent", tree);
  tree.replaceKey("/Kids", Object::newArray(pages));
  tree.replaceKey("/Count", Object::newInteger(count));
  base.pdf.updateAllPagesCache();

  auto result = std::make_shared<const std::string>(write(base, books));
  for (auto &b : books) {
    if (b->pdf.anyWarnings()) b->warnings |= QC_PAGES_WARN_DAMAGED;
    if (!wanted[b->number].empty() || b->number == 0) out.warnings |= b->warnings;
  }
  checkPages({books, std::vector<qc_page_item>(items, items + count), result, extract, outlineStarts, progress, context}, out);
  if (int error = saveNew(output, *result, ".quire-pages-")) cantWrite(error);
}

}  // namespace

extern "C" {

qc_status qc_pages_examine(const char *path, qc_pages_info *out) {
  if (!path || !out) return QC_ERR_ARGUMENT;
  *out = {};
  try {
    Book b(0, path);
    *out = {int(b.pages.size()), b.canChange, b.canCrop, b.canCopy, b.isRestricted, b.isSigned, b.pdf.anyWarnings()};
    return QC_OK;
  } catch (PagesFailure &f) {
    return f.status == QC_PAGES_PASSWORD ? QC_ERR_PASSWORD : f.status == QC_PAGES_UNSUPPORTED ? QC_ERR_REFUSED : QC_ERR_FILE;
  } catch (...) {
    return QC_ERR_INTERNAL;
  }
}

qc_pages_status qc_pages_write(const char *const *sources, int source_count, const qc_page_item *items, int item_count,
                               const char *output_path, uint32_t options, qc_pages_progress progress, void *context,
                               qc_pages_result *out) {
  if (!out) return QC_PAGES_ARGUMENT;
  *out = {};
  out->source = -1;
  auto finish = [&](qc_pages_status s, const std::string &message) {
    setText(out->message, sizeof out->message, message);
    return out->status = s;
  };
  try {
    if (!sources || source_count < 1 || (!items && item_count) || item_count > 100000 || !output_path || !*output_path)
      return finish(QC_PAGES_ARGUMENT, "Wrong argument.");
    make(sources, source_count, items, item_count, output_path, options, progress, context, *out);
    return finish(QC_PAGES_OK, explain(out->warnings));
  } catch (PagesFailure &f) {
    out->source = f.source;
    return finish(f.status, f.message);
  } catch (std::bad_alloc &) {
    return finish(QC_PAGES_INTERNAL, "There isn't enough memory for this.");
  } catch (std::exception &) {
    return finish(QC_PAGES_CHECK_FAILED, "The new file couldn't be made or checked, so it was dropped.");
  } catch (...) {
    // PDFium brings its own operator new, whose exception has a type of its own.
    return finish(QC_PAGES_INTERNAL, "There may not be enough memory for this.");
  }
}

}  // extern "C"
