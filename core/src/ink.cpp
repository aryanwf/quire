// Signatures as shapes: the C interface.
#include "ink.h"

#include <exception>
#include <memory>

using namespace qc;

struct qc_ink {
  std::vector<qc_ink_step> steps;
  Rect box;
};

namespace {

int pointsOf(qc_ink_verb v) { return v == QC_INK_CURVE ? 3 : v == QC_INK_CLOSE ? 0 : 1; }

template <class F>
qc_ink_status make(qc_ink **out, F &&fill) {
  if (!out) return QC_INK_ARGUMENT;
  *out = nullptr;
  try {
    InkShape shape;
    const qc_ink_status status = fill(shape);
    if (status != QC_INK_OK) return status;
    const Rect box = shape.box();
    if (shape.steps.empty() || !(box.x1 > box.x0 && box.y1 > box.y0)) return QC_INK_NOTHING;
    if (!std::isfinite(box.x1 - box.x0) || !std::isfinite(box.y1 - box.y0) || shape.steps.size() > 10000000) return QC_INK_INTERNAL;
    for (auto &s : shape.steps)
      for (int i = 0; i < pointsOf(s.verb); i++) s.x[i] -= box.x0, s.y[i] -= box.y0;
    *out = new qc_ink{std::move(shape.steps), box};
    return QC_INK_OK;
  } catch (...) {
    return QC_INK_INTERNAL;
  }
}

}  // namespace

extern "C" {

qc_ink_status qc_ink_from_strokes(const qc_ink_point *points, const int *lengths, int stroke_count, double nib, qc_ink **out) {
  return make(out, [&](InkShape &s) { return inkFromStrokes(points, lengths, stroke_count, nib, s); });
}

qc_ink_status qc_ink_from_text(const uint8_t *font, size_t size, int face_index, const char *text, qc_ink **out, char *missing) {
  if (missing) *missing = 0;
  return make(out, [&](InkShape &s) { return inkFromText(font, size, face_index, text, s, missing); });
}

qc_ink_status qc_ink_from_photo(const uint8_t *gray, int width, int height, int stride, qc_ink **out) {
  return make(out, [&](InkShape &s) { return inkFromPhoto(gray, width, height, stride, s); });
}

void qc_ink_free(qc_ink *ink) { delete ink; }

void qc_ink_get_size(const qc_ink *ink, double *width, double *height) {
  if (width) *width = ink ? ink->box.x1 - ink->box.x0 : 0;
  if (height) *height = ink ? ink->box.y1 - ink->box.y0 : 0;
}

void qc_ink_get_origin(const qc_ink *ink, double *x, double *y) {
  if (x) *x = ink ? ink->box.x0 : 0;
  if (y) *y = ink ? ink->box.y0 : 0;
}

int qc_ink_step_count(const qc_ink *ink) { return ink ? int(ink->steps.size()) : 0; }

void qc_ink_get_steps(const qc_ink *ink, qc_ink_step *out) {
  if (ink && out) std::copy(ink->steps.begin(), ink->steps.end(), out);
}

}  // extern "C"
