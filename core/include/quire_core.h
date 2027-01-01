/*
 * Quire core: same-font line editing for PDF files.
 *
 * Plain C, callable from Swift. All strings are UTF-8 and NUL-terminated.
 * Strings returned from a handle stay valid until that handle is freed. Free
 * pages and plans in any order, but before their document. Coordinates are PDF user space
 * (origin bottom left, before page rotation) unless stated otherwise.
 *
 * Calls are serialised internally by one lock, because PDFium is not
 * thread-safe. A single handle must not be freed while another call uses it.
 */
#ifndef QUIRE_CORE_H
#define QUIRE_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__)
#define QC_API __attribute__((visibility("default")))
#else
#define QC_API
#endif

typedef struct qc_doc qc_doc;
typedef struct qc_page qc_page;
typedef struct qc_plan qc_plan;

typedef enum qc_status {
  QC_OK = 0,
  QC_ERR_ARGUMENT = 1,
  QC_ERR_FILE = 2,          /* unreadable or not a PDF */
  QC_ERR_PASSWORD = 3,      /* a password is needed or was wrong */
  QC_ERR_PERMISSION = 4,    /* the file forbids changes */
  QC_ERR_REFUSED = 5,       /* the edit can't be done honestly; nothing changed */
  QC_ERR_NEEDS_CONSENT = 6, /* possible, but the caller must accept a listed consequence */
  QC_ERR_STALE = 7,         /* the document changed since this page or plan was made */
  QC_ERR_VERIFY = 8,        /* the check of the saved file failed; the edit was undone */
  QC_ERR_INTERNAL = 9,
  QC_ERR_CANCELLED = 10     /* the caller stopped it */
} qc_status;

/* Why a line can't be edited. */
typedef enum qc_reason {
  QC_REASON_NONE = 0,
  QC_REASON_TYPE3_FONT,
  QC_REASON_INVISIBLE_TEXT,      /* hidden text layer, usually over a scan */
  QC_REASON_COMPLEX_SCRIPT,      /* right-to-left, Indic and other shaped scripts */
  QC_REASON_VERTICAL_TEXT,
  QC_REASON_FONT_NOT_EMBEDDED,
  QC_REASON_FONT_UNREADABLE,
  QC_REASON_UNKNOWN_LETTERS,     /* the file doesn't say which letters these are */
  QC_REASON_UNSUPPORTED_ENCODING,
  QC_REASON_READERS_DISAGREE,    /* PDFium and this engine read the line differently */
  QC_REASON_DRAWN_TWICE,         /* overprinted copies, e.g. a shadow */
  QC_REASON_CLIPPING_TEXT,
  QC_REASON_ALTERNATE_TEXT,      /* ActualText would go stale */
  QC_REASON_UNSUPPORTED_CONTENT, /* pattern fill, inherited state, unusual matrix ... */
  QC_REASON_NO_PERMISSION,
  QC_REASON_HIDDEN_LAYER,
  QC_REASON_NOT_VISIBLE          /* off the page, or the colour of its background */
} qc_reason;

typedef enum qc_page_kind {
  QC_PAGE_TEXT = 0,
  QC_PAGE_EMPTY,
  QC_PAGE_SCAN,          /* images only, or images with a hidden text layer */
  QC_PAGE_ARTWORK        /* shapes only: any words were converted to outlines */
} qc_page_kind;

/* Steps of the font ladder, for each letter of the new text. */
typedef enum qc_step {
  QC_STEP_KEPT = 0,      /* unchanged letter, original bytes kept */
  QC_STEP_ORIGINAL,      /* drawn by the font already in the file */
  QC_STEP_COMPLETED,     /* drawn by the full version of the same font */
  QC_STEP_MATCHED,       /* drawn by a different font that the caller chose */
  QC_STEP_REFUSED        /* nothing can draw it */
} qc_step;

/* Consequences found while planning (qc_plan_flags). */
enum {
  QC_FLAG_COLLISION = 1 << 0,     /* new text runs over other content */
  QC_FLAG_OFF_PAGE = 1 << 1,      /* new text would leave the page or its frame; refused */
  QC_FLAG_PAST_COLUMN = 1 << 2,   /* new text is wider than the lines around it */
  QC_FLAG_SIGNED = 1 << 3,        /* the edit invalidates a digital signature */
  QC_FLAG_NOT_EMBEDDED = 1 << 4,  /* the viewer, not the file, supplies this font */
  QC_FLAG_FONT_RESTRICTED = 1 << 5, /* the embedded font's licence bits restrict editing */
  QC_FLAG_DECORATION = 1 << 6,    /* an underline or strike-through won't follow the text */
  QC_FLAG_FONT_CHANGED = 1 << 7,  /* at least one letter is COMPLETED or MATCHED */
  QC_FLAG_TAGGED = 1 << 8,        /* accessibility tags may describe the old text */
  QC_FLAG_UNCONFIRMED = 1 << 9    /* only the file's own table says which letter a new shape
                                     is; nothing else confirms or contradicts it */
};

/* Consent bits for qc_plan_apply. Without them the edit isn't made. */
enum {
  QC_ALLOW_COLLISION = 1 << 0,
  QC_ALLOW_BREAK_SIGNATURE = 1 << 1
};

typedef enum qc_anchor {
  QC_ANCHOR_AUTO = 0,    /* judged from neighbouring lines, left if unclear */
  QC_ANCHOR_LEFT,
  QC_ANCHOR_CENTER,
  QC_ANCHOR_RIGHT
} qc_anchor;

typedef struct qc_rect {
  double x0, y0, x1, y1;
} qc_rect;

typedef struct qc_doc_info {
  int page_count;
  int is_encrypted;
  int can_edit;          /* 0 when permissions forbid changes */
  int is_signed;
  int revision;          /* grows with every edit, undo or redo */
  int can_undo;
  int can_redo;
  int view_only;         /* from qc_doc_open_to_view: can't be edited */
} qc_doc_info;

typedef struct qc_line_info {
  const char *text;
  qc_rect bounds;        /* axis-aligned box around the line */
  double quad[8];        /* corners along the text: x,y from bottom left, counter-clockwise */
  double angle;          /* degrees, counter-clockwise */
  double baseline_x, baseline_y;
  const char *font_name; /* of the first letter, without the subset prefix */
  double font_size;      /* as seen on the page, in points */
  uint32_t color_rgba;   /* 0xRRGGBBAA fill colour, converted to RGB for display */
  int run_count;         /* number of font, size or colour changes plus one */
  int editable;
  qc_reason reason;
  const char *detail;    /* one plain sentence when not editable, else "" */
} qc_line_info;

typedef struct qc_letter {
  const char *text;      /* one letter, or a ligature's letters */
  qc_step step;
  const char *font_name;
  const char *detail;    /* why it was refused, or where the font came from */
  int unsupported;       /* refused, and no other font would change that: a script that needs shaping, an emoji */
} qc_letter;

typedef struct qc_candidate {
  int font_id;           /* from qc_doc_add_font */
  const char *font_name;
  double score;          /* 0 best; mean difference in shape, width, weight, slant, x-height */
  double shape, width, weight, slant, x_height; /* the parts of the score */
  int covers_all;        /* has every missing letter */
  int allowed;           /* 0 when its licence bits forbid embedding */
  const char *detail;
} qc_candidate;

typedef struct qc_edit_options {
  qc_anchor anchor;
  int match_font_id;     /* font the user picked for missing letters, or -1 */
  double size;           /* new font_size of the line, 1 to 1000, or 0 to keep it. All letters change in proportion. */
  int has_color;         /* nonzero to fill all letters of the line with color; their opacity stays */
  uint32_t color;        /* 0xRRGGBB00; the last byte is ignored */
  int is_draft;          /* nonzero while typing: text that runs over other content isn't tried out yet, which can take a
                            second. It may still turn out to be impossible, so call qc_plan_check before asking for
                            consent. qc_plan_apply checks in any case. */
} qc_edit_options;

typedef struct qc_plan_info {
  int can_apply;         /* every letter can be drawn */
  uint32_t flags;        /* QC_FLAG_* */
  qc_anchor anchor;      /* the anchor that will be used */
  qc_rect old_bounds, new_bounds;
  double width_change;   /* points along the line */
  const char *message;   /* one plain sentence */
  int letter_count;
  int candidate_count;
  int needs_consent;     /* QC_ALLOW_* bits that qc_plan_apply requires */
} qc_plan_info;

typedef struct qc_edit_result {
  qc_status status;
  const char *message;   /* what happened, or why it was refused or undone */
  int letters_checked;
  int pages_compared;
  int pixels_changed;    /* inside the edited area */
  int pixels_outside;    /* outside it; always 0 for a successful edit */
} qc_edit_result;

QC_API const char *qc_version(void);
QC_API const char *qc_status_text(qc_status status);

/* Documents. password may be NULL. The bytes are copied. */
QC_API qc_status qc_doc_open_file(const char *path, const char *password, qc_doc **out);
QC_API qc_status qc_doc_open_bytes(const uint8_t *data, size_t size, const char *password,
                                   qc_doc **out);
/*
 * Also opens files that are too damaged to edit, as long as their pages can be drawn. Then view_only is set, and only
 * the calls for information, page sizes and drawing work. With from_disk that is always so, and the file isn't loaded
 * into memory: for very large ones. It may be replaced in the meantime, but not written to.
 */
QC_API qc_status qc_doc_open_to_view(const char *path, const char *password, int from_disk, qc_doc **out);
QC_API void qc_doc_free(qc_doc *doc);
QC_API qc_status qc_doc_get_info(qc_doc *doc, qc_doc_info *out);
QC_API const char *qc_doc_last_error(qc_doc *doc);

/* Size as displayed (after /Rotate) and a rendering into 4-byte RGBA rows, at most 100 megapixels. */
QC_API qc_status qc_page_size(qc_doc *doc, int page, double *width, double *height, int *rotation);
QC_API qc_status qc_page_render(qc_doc *doc, int page, double scale, uint8_t *rgba, int width,
                                int height, int stride);
/* Return nonzero to stop. Called often, on the calling thread, while the engine's lock is held. */
typedef int (*qc_should_cancel)(void *context);
/*
 * Draws the part (left, top, width, height) of a page that is page_width by page_height pixels large,
 * straight into the caller's rows of 4 bytes per pixel: blue, green, red and 255, the order screens use. Same limits as qc_page_render, for the part. Parts of
 * the same page size fit together, except that a letter cut by an edge can be smoothed differently:
 * draw a margin and crop it. should_cancel may be NULL; QC_ERR_CANCELLED leaves the rows half drawn.
 */
QC_API qc_status qc_page_draw(qc_doc *doc, int page, int page_width, int page_height, int left, int top,
                              uint8_t *bgrx, int width, int height, int stride,
                              qc_should_cancel should_cancel, void *context);
/* Converts user space to displayed points with a top-left origin, and back. */
QC_API qc_status qc_page_to_view(qc_doc *doc, int page, double x, double y, double *vx, double *vy);
QC_API qc_status qc_view_to_page(qc_doc *doc, int page, double vx, double vy, double *x, double *y);

/* Lines of text on a page. */
QC_API qc_status qc_page_open(qc_doc *doc, int page, qc_page **out);
QC_API void qc_page_free(qc_page *page);
QC_API qc_page_kind qc_page_get_kind(const qc_page *page);
QC_API int qc_page_line_count(const qc_page *page);
QC_API qc_status qc_page_get_line(const qc_page *page, int line, qc_line_info *out);
/* Index of the line at a point in user space, or -1. */
QC_API int qc_page_line_at(const qc_page *page, double x, double y);

/*
 * Fonts the caller can offer: installed, imported or downloaded with consent.
 * TrueType or OpenType bytes, copied. Returns a font id, or -1 if unreadable.
 */
QC_API int qc_doc_add_font(qc_doc *doc, const uint8_t *data, size_t size, int face_index);
/* Forgets them; ids start at 0 again. Plans made before keep the fonts they were made with. */
QC_API qc_status qc_doc_clear_fonts(qc_doc *doc);

/* Plans an edit without changing anything. options may be NULL. */
QC_API qc_status qc_plan_edit(const qc_page *page, int line, const char *new_text,
                              const qc_edit_options *options, qc_plan **out);
QC_API void qc_plan_free(qc_plan *plan);
QC_API qc_status qc_plan_get_info(const qc_plan *plan, qc_plan_info *out);
QC_API qc_status qc_plan_get_letter(const qc_plan *plan, int index, qc_letter *out);
QC_API qc_status qc_plan_get_candidate(const qc_plan *plan, int index, qc_candidate *out);

/*
 * Showing an edit while it is being typed. Positions are on the page as displayed, in points from the top left.
 * A letter that nothing can draw has a place too, with a guessed width, as long as every other step of planning works.
 */
typedef struct qc_place {
  double x0, y0, x1, y1; /* where its baseline starts and ends */
  double up_x, up_y;     /* from the baseline to 1 em above it */
} qc_place;
/* QC_ERR_REFUSED when the plan has no positions, for example because the text is empty. */
QC_API qc_status qc_plan_get_place(const qc_plan *plan, int letter, qc_place *out);
/*
 * A quick picture: first the page without the letters of one line, then on top of it the letters of a plan for that
 * line, drawn from their outlines. Letters that nothing can draw are left out. Nothing is checked, so replace it with
 * qc_plan_draw as soon as typing pauses. The arguments are those of qc_page_draw.
 */
QC_API qc_status qc_page_draw_without_line(const qc_page *page, int line, int page_width, int page_height, int left,
                                           int top, uint8_t *bgrx, int width, int height, int stride);
QC_API qc_status qc_plan_draw_letters(const qc_plan *plan, int page_width, int page_height, int left, int top,
                                      uint8_t *bgrx, int width, int height, int stride);
/*
 * Makes the edit on a copy and checks it, as qc_plan_apply would, but leaves the document as it is. If the check
 * fails, can_apply becomes 0 and message says why. qc_plan_apply doesn't repeat it.
 */
QC_API qc_status qc_plan_check(qc_plan *plan);
/* Draws the page from the checked copy. QC_ERR_REFUSED without a successful qc_plan_check. */
QC_API qc_status qc_plan_draw(qc_plan *plan, int page_width, int page_height, int left, int top, uint8_t *bgrx,
                              int width, int height, int stride);

/*
 * Makes the edit, saves to memory, reads the saved file back and checks it.
 * On any failure the document is left exactly as it was. The page and other
 * plans made before a successful edit become stale. The strings in out belong
 * to the plan. Returns out->status.
 */
QC_API qc_status qc_plan_apply(qc_plan *plan, uint32_t consent, qc_edit_result *out);

QC_API qc_status qc_doc_undo(qc_doc *doc);
QC_API qc_status qc_doc_redo(qc_doc *doc);

/* Takes another state of the same document from a file, as one change that qc_doc_undo takes back. Refused if the file
 * can't be edited or its pages have other sizes. On failure the document stays as it was. */
QC_API qc_status qc_doc_replace(qc_doc *doc, const char *path);

/* The current, already checked file. data stays valid until the next edit, undo, redo or free. */
QC_API qc_status qc_doc_get_bytes(qc_doc *doc, const uint8_t **data, size_t *size);
/* Writes a hidden file next to path (.quire-save- and 6 characters), flushes it and renames it to path. Only if the
 * process is killed in between does the hidden file stay. */
QC_API qc_status qc_doc_save_file(qc_doc *doc, const char *path);

#ifdef __cplusplus
}
#endif

#include "quire_unlock.h"
#endif
