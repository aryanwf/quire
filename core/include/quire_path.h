/*
 * Quire core: shapes made of lines and curves.
 */
#ifndef QUIRE_PATH_H
#define QUIRE_PATH_H

typedef enum qc_ink_verb { QC_INK_MOVE = 0, QC_INK_LINE, QC_INK_CURVE, QC_INK_CLOSE } qc_ink_verb;

typedef struct qc_ink_step {
  qc_ink_verb verb;
  double x[3], y[3];       /* MOVE and LINE use the first point; CURVE has two control points and the end */
} qc_ink_step;

#endif
