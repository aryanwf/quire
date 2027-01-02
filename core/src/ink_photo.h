#pragma once
#include "ink.h"

namespace qc {

// One number for each pixel.
struct Plane {
  int w = 0, h = 0;
  std::vector<float> v;
  Plane() = default;
  Plane(int width, int height) : w(width), h(height), v(size_t(width) * size_t(height)) {}
  float *row(int y) { return &v[size_t(y) * size_t(w)]; }
  const float *row(int y) const { return &v[size_t(y) * size_t(w)]; }
  float &at(int x, int y) { return v[size_t(y) * size_t(w) + size_t(x)]; }
  float at(int x, int y) const { return v[size_t(y) * size_t(w) + size_t(x)]; }
};

// A printed line across the paper: its height at every `step` pixels from `from` on. An upright one is given for the
// picture turned over its diagonal.
struct Rule {
  bool upright = false;
  double from = 0, step = 1, thick = 1;
  std::vector<double> at;
};
std::vector<Rule> findRules(const Plane &ink, double grain);
// Takes them out of a picture that is `zoom` times as large as the one they were found in and starts at x0, y0.
void removeRules(Plane &ink, const std::vector<Rule> &rules, double zoom, double x0, double y0);

// Draws smooth curves where the picture changes its sign, and returns how steep it typically is there, for each pixel. `pen`
// is the width of the lines. The picture starts at `origin`, and its pixels are `scale` wide.
double traceInk(const Plane &picture, double pen, Point origin, double scale, InkShape &out);

}  // namespace qc
