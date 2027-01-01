/*
 * Quire core: marks on a page, which are standard PDF annotations.
 *
 * All positions are on the page as displayed, in points from its top left, whatever its rotation and crop. Strings are
 * UTF-8. What a caller passes in is only read during the call.
 */
#ifndef QUIRE_MARKS_H
#define QUIRE_MARKS_H

#include "quire_core.h"
#include "quire_path.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum qc_mark_kind {
  QC_MARK_OTHER = 0,       /* made by another program, of a kind that can't be made here */
  QC_MARK_HIGHLIGHT,
  QC_MARK_UNDERLINE,
  QC_MARK_STRIKEOUT,
  QC_MARK_SQUIGGLY,
  QC_MARK_INK,
  QC_MARK_LINE,
  QC_MARK_ARROW,
  QC_MARK_RECTANGLE,
  QC_MARK_ELLIPSE,
  QC_MARK_NOTE,
  QC_MARK_STAMP
} qc_mark_kind;

typedef struct qc_point {
  double x, y;
} qc_point;

typedef struct qc_mark {
  qc_mark_kind kind;
  const char *id;          /* Unique on its page. Of a new mark: chosen by the caller, plain ASCII, kept in the file.
                              Marks of other programs without a name get one that stays the same from file to file. */
  /*
   * HIGHLIGHT, UNDERLINE, STRIKEOUT, SQUIGGLY: four corners for every piece of text, as the reader of the text sees them:
   *   top left, top right, bottom right, bottom left.
   * INK: the points of all strokes, one stroke after the other. lengths says how many points each has; one is a dot.
   * LINE: both ends. ARROW: from, to, with the head at the second.
   * RECTANGLE, ELLIPSE: two opposite corners, in the middle of the line that is drawn.
   * NOTE: the top left corner of its sign. STAMP: the corners, as for text, so it can be turned.
   */
  const qc_point *points;
  int point_count;
  const int *lengths;
  int length_count;
  uint32_t color;          /* 0xRRGGBB00 */
  double opacity;          /* 0 to 1 */
  double width;            /* of lines, in points. 0 for one that suits the text: UNDERLINE, STRIKEOUT and SQUIGGLY. */
  int multiply;            /* darkens what is below, like a felt marker, instead of covering it. Always so for HIGHLIGHT. */
  const char *text;        /* of a note, or a comment or description of any other mark. May be NULL. */
  const char *author;      /* May be NULL. */
  double modified;         /* seconds since 1970, 0 if unknown */
  /* STAMP: a shape filled with color by the non-zero winding rule, in a box from 0,0 at the top left to box_width,
   * box_height ... */
  const qc_ink_step *steps;
  int step_count;
  double box_width, box_height;
  /* ... or a picture: JPEG data, or rows of 4 bytes, red, green, blue and opacity (not premultiplied). JPEG data is drawn
   * as it is, without regard to a turn that its Exif part asks for, and that part isn't written. */
  const uint8_t *image;
  size_t image_size;
  int image_width, image_height;
} qc_mark;

/* What can be done with the marks of a document. */
typedef enum qc_marks_signature {
  QC_MARKS_UNSIGNED = 0,   /* or its signatures are broken already */
  QC_MARKS_KEEPS_SIGNATURE,/* changes are written behind the signed part, which its signatures allow */
  QC_MARKS_BREAKS_SIGNATURE
} qc_marks_signature;

typedef struct qc_marks_permissions {
  int can_mark;            /* 0 when the author forbids it, or the file can only be read */
  qc_marks_signature signature;
  char message[256];       /* why not, or what breaks, as a sentence. Can be empty. */
} qc_marks_permissions;

QC_API qc_status qc_marks_examine(qc_doc *doc, qc_marks_permissions *out);

/* The marks of a page, from the lowest to the topmost, without links, form fields and hidden ones. */
typedef struct qc_marks qc_marks;

typedef struct qc_mark_info {
  qc_mark mark;            /* steps and image aren't read back; qc_mark_draw shows them */
  const char *subtype;     /* as in the file, such as "FreeText" */
  qc_rect bounds;          /* of what is drawn, y0 at the top */
  int can_move, can_resize, can_recolor, can_write, can_delete; /* can_write: its text. All 0 if it is locked. */
  int reply_count;         /* answers by others. They go when the mark is deleted. */
  int is_reply;
} qc_mark_info;

QC_API qc_status qc_marks_open(qc_doc *doc, int page, qc_marks **out);
/* Independent of the document: it may be freed later, and stays as it is when the document changes. */
QC_API void qc_marks_free(qc_marks *marks);
QC_API int qc_marks_count(const qc_marks *marks);
QC_API qc_status qc_marks_get(const qc_marks *marks, int index, qc_mark_info *out);

typedef enum qc_mark_action { QC_MARK_ADD = 0, QC_MARK_CHANGE, QC_MARK_REMOVE } qc_mark_action;

/* What a QC_MARK_CHANGE takes from the new description. Everything else stays as it is. */
enum {
  QC_MARK_SHAPE = 1 << 0,  /* points and lengths. For OTHER: two opposite corners of its new bounds. */
  QC_MARK_COLOR = 1 << 1,  /* color and opacity */
  QC_MARK_WIDTH = 1 << 2,
  QC_MARK_TEXT = 1 << 3
};

typedef struct qc_mark_change {
  qc_mark_action action;
  int page;
  uint32_t fields;         /* of a CHANGE */
  qc_mark mark;            /* id says which one; a REMOVE needs nothing else */
} qc_mark_change;

typedef struct qc_marks_result {
  qc_status status;
  qc_marks_signature signature; /* what became of it */
  int marks_checked;
  int pages_compared;
  int pixels_outside;      /* that changed beside the marks; always 0 after a success */
  int replies_removed;
  int failed_change;       /* the index of the change that was the reason, or -1 */
  char message[256];
} qc_marks_result;

/*
 * Makes all changes in their order, as one, or none of them. The saved file is read back and checked like an edit, see
 * docs/ENGINE.md. The same changes of the same document always give the same file. consent: QC_ALLOW_BREAK_SIGNATURE.
 * Returns out->status.
 */
QC_API qc_status qc_marks_apply(qc_doc *doc, const qc_mark_change *changes, int count, uint32_t consent,
                                qc_marks_result *out);

/*
 * For showing marks before they are stored. The lines of a mark exactly as they will be drawn: stroked with *width and
 * round ends, or filled if *width is 0. Returns the number of steps and copies at most `capacity` of them. 0 for a mark without
 * a shape of its own, such as a picture. Of a NOTE these are its dark lines; its sheet is the first, closed part of them,
 * filled with the color. Needs no document, takes no lock, and is quick enough for every movement of a finger.
 */
QC_API int qc_mark_get_path(const qc_mark *mark, qc_ink_step *out, int capacity, double *width);

/* From now on these marks of a page are left out when it is drawn, until the next call for that page or the next change
 * of the document. */
QC_API qc_status qc_marks_hide(qc_doc *doc, int page, const char *const *ids, int count);

/* One mark alone on a transparent ground: premultiplied blue, green, red, opacity. Its bounds fill the picture. */
QC_API qc_status qc_mark_draw(qc_doc *doc, int page, const char *id, uint8_t *bgra, int width, int height, int stride);

#ifdef __cplusplus
}
#endif
#endif
