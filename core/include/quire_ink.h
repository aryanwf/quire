/*
 * Quire core: signatures as shapes.
 *
 * Whether it was drawn, typed or photographed, a signature becomes one filled shape made of lines and curves, which stays
 * sharp at every size. The non-zero winding rule applies. No document is needed, and nothing is kept.
 */
#ifndef QUIRE_INK_H
#define QUIRE_INK_H

#include "quire_core.h"
#include "quire_path.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct qc_ink qc_ink;

typedef enum qc_ink_status {
  QC_INK_OK = 0,
  QC_INK_ARGUMENT,
  QC_INK_NOTHING,          /* nothing was drawn, typed or found on the photo */
  QC_INK_UNCLEAR,          /* the photo is too dark, blurred or full of other things */
  QC_INK_MISSING_LETTER,   /* the font can't draw the text */
  QC_INK_INTERNAL
} qc_ink_status;

typedef struct qc_ink_point {
  double x, y;             /* any unit, y pointing down */
  double time;             /* seconds from the start of the stroke; the faster, the thinner */
  double force;            /* 0 to 1, or -1 if it isn't known */
} qc_ink_point;

/* Strokes one after the other; lengths says how many points each has. nib is the usual width of the line. A single point
 * is a dot. */
QC_API qc_ink_status qc_ink_from_strokes(const qc_ink_point *points, const int *lengths, int stroke_count, double nib,
                                         qc_ink **out);
/* A line of text in a font given as TrueType or OpenType bytes, shaped and kerned. missing gets the first letter that the
 * font lacks (UTF-8, at least 8 bytes), and may be NULL. */
QC_API qc_ink_status qc_ink_from_text(const uint8_t *font, size_t size, int face_index, const char *text, qc_ink **out,
                                      char *missing);
/* Finds dark ink on light paper: 8-bit grey rows. Uneven light, shadows and the grain of the paper are taken out, and so
 * are ruled lines and the edges of the sheet where that is clear. */
QC_API qc_ink_status qc_ink_from_photo(const uint8_t *gray, int width, int height, int stride, qc_ink **out);
QC_API void qc_ink_free(qc_ink *ink);

/* The shape fits its box exactly: it starts at 0, 0 and is so large, in the units of its source. */
QC_API void qc_ink_get_size(const qc_ink *ink, double *width, double *height);
/* Where that corner of the box was in the source: the points, the photo, or the text with its baseline starting at 0, 0. */
QC_API void qc_ink_get_origin(const qc_ink *ink, double *x, double *y);
QC_API int qc_ink_step_count(const qc_ink *ink);
/* Copies all steps. */
QC_API void qc_ink_get_steps(const qc_ink *ink, qc_ink_step *out);

#ifdef __cplusplus
}
#endif
#endif
