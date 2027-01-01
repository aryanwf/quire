/*
 * Quire core: new PDF files made of the pages of others.
 *
 * Reordering, rotating, deleting, duplicating, cropping, inserting, extracting, splitting, merging and interleaving are
 * all one call: a list of pages goes in, and one checked file comes out. Source files are only read.
 */
#ifndef QUIRE_PAGES_H
#define QUIRE_PAGES_H

#include "quire_core.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum qc_pages_status {
  QC_PAGES_OK = 0,
  QC_PAGES_ARGUMENT,
  QC_PAGES_CANT_READ,      /* a source can't be read from the disk */
  QC_PAGES_DAMAGED,        /* a source is too damaged, or isn't a PDF */
  QC_PAGES_PASSWORD,       /* a source needs a password: unlock it first */
  QC_PAGES_PERMISSION,     /* a source forbids this */
  QC_PAGES_NEEDS_CONSENT,  /* a digital signature would break, see QC_PAGES_BREAK_SIGNATURE */
  QC_PAGES_NO_PAGES,       /* a document needs at least one page */
  QC_PAGES_UNSUPPORTED,    /* the file is built in a way that can't be changed safely */
  QC_PAGES_CANT_WRITE,
  QC_PAGES_DISK_FULL,
  QC_PAGES_OUTPUT_EXISTS,
  QC_PAGES_CHECK_FAILED,   /* the result didn't match its sources and was dropped */
  QC_PAGES_CANCELLED,
  QC_PAGES_INTERNAL
} qc_pages_status;

enum { QC_BLANK_PAGE = -1 };

typedef enum qc_crop {
  QC_CROP_KEEP = 0,        /* as it is in the source */
  QC_CROP_SET,             /* show only the given part. The rest is hidden, not removed. */
  QC_CROP_NONE             /* show the whole page again */
} qc_crop;

typedef struct qc_page_item {
  int source;              /* index of the source, or QC_BLANK_PAGE */
  int page;                /* in the source, from 0 */
  int turn;                /* clockwise, added to the page's own rotation: a multiple of 90 */
  int crop;                /* qc_crop */
  double left, top, right, bottom; /* for QC_CROP_SET: fractions of the page as the source shows it, from its top left */
  double width, height;    /* of a blank page, in points */
} qc_page_item;

/* Options of qc_pages_write. */
enum {
  /* The result is a document of its own, not the next state of the first source: files attached to the document as a
   * whole stay behind when pages are left out. */
  QC_PAGES_EXTRACT = 1 << 0,
  /* A signed source is fine: its signatures won't be valid in the result. */
  QC_PAGES_BREAK_SIGNATURE = 1 << 1
};

/* Bits of qc_pages_result.warnings. */
enum {
  QC_PAGES_WARN_SIGNED = 1 << 0,      /* digital signatures in the result are not valid */
  QC_PAGES_WARN_DAMAGED = 1 << 1,     /* a source needed repair; the result may have the same faults */
  QC_PAGES_WARN_LINKS = 1 << 2,       /* some links led to pages that were left out. They lead nowhere now. */
  QC_PAGES_WARN_ATTACHMENTS = 1 << 3, /* files attached to a source were left out */
  QC_PAGES_WARN_FIELDS = 1 << 4,      /* form fields were renamed, because two had the same name */
  QC_PAGES_WARN_XFA = 1 << 5,         /* the second, program-specific version of a form was left out */
  QC_PAGES_WARN_TAGS = 1 << 6,        /* accessibility tags were too damaged to keep */
  QC_PAGES_WARN_CROPPED = 1 << 7      /* what a crop hides is still in the file */
};

typedef struct qc_pages_result {
  qc_pages_status status;
  uint32_t warnings;       /* QC_PAGES_WARN_* */
  int source;              /* the source that caused a failure, or -1 */
  int pages_checked;
  int links_checked;
  char message[256];       /* one or more plain sentences */
} qc_pages_result;

typedef struct qc_pages_info {
  int page_count;
  int can_change;          /* its pages can be rearranged */
  int can_crop;
  int can_copy;            /* its pages can be taken into another file */
  int is_restricted;       /* in any way. Its pages can't be added to another file then, see QC_PAGES_PERMISSION. */
  int is_signed;
  int needed_repair;
} qc_pages_info;

/* What can be done with the pages of a file. Returns QC_ERR_PASSWORD if it needs one. */
QC_API qc_status qc_pages_examine(const char *path, qc_pages_info *out);

/* Called with no lock held, on the calling thread. Return nonzero to cancel. */
typedef int (*qc_pages_progress)(void *context, int pages_done, int page_count);

/*
 * Writes a new file with the given pages in the given order to `output_path`, which must not exist yet. The result
 * continues the first source: its title, settings and restrictions stay. Links, outline entries, form fields, tags,
 * layers, page labels and attachments come along with the pages they belong to.
 *
 * Before the file appears, it is read back with two libraries and compared with its sources: pages, pixels, letters,
 * links, outline, fields and labels, and that nothing of the pages that were left out is still inside. On any failure
 * nothing is left behind. progress may be NULL. Returns out->status.
 */
QC_API qc_pages_status qc_pages_write(const char *const *sources, int source_count, const qc_page_item *items,
                                      int item_count, const char *output_path, uint32_t options,
                                      qc_pages_progress progress, void *context, qc_pages_result *out);

#ifdef __cplusplus
}
#endif
#endif
