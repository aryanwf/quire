#pragma once
#include <functional>
#include <vector>

#include "quire_ink.h"
#include "util.h"

namespace qc {

inline Point operator+(Point a, Point b) { return {a.x + b.x, a.y + b.y}; }
inline Point operator-(Point a, Point b) { return {a.x - b.x, a.y - b.y}; }
inline Point operator*(Point a, double k) { return {a.x * k, a.y * k}; }
inline double dot(Point a, Point b) { return a.x * b.x + a.y * b.y; }
inline double cross(Point a, Point b) { return a.x * b.y - a.y * b.x; }
inline double length(Point a) { return std::sqrt(dot(a, a)); }
inline Point unit(Point a, Point otherwise = {1, 0}) {
  const double l = length(a);
  return l > 1e-12 ? a * (1 / l) : otherwise;
}

struct InkShape {
  std::vector<qc_ink_step> steps;
  Point pen;
  void move(Point p);
  void line(Point p);
  void curve(Point a, Point b, Point end);
  void close();
  // A piece of a circle from the pen on, turning by `sweep` radians.
  void arc(Point centre, double radius, double from, double sweep);
  void disc(Point centre, double radius);
  Rect box() const;  // of the curves themselves, not of their control points
};

// A curve given by many points and its direction in each of them.
struct Trail {
  std::vector<Point> at, along;
  void add(Point p, Point direction) { at.push_back(p), along.push_back(direction); }
};
// Draws it from the pen on with as few curves as stay within `tolerance`.
void fitCurves(const Trail &trail, double tolerance, InkShape &out);

// The smoothest curve that passes the points closely: a cubic spline with a continuous bend.
struct Spline {
  std::vector<double> t;
  std::vector<Point> at, bend;  // places and second derivatives
  Point place(size_t i, double u) const;  // u from 0 to 1 between points i and i + 1
  Point speed(size_t i, double u) const;
};
// Waves shorter than `waves` says for each point are evened out, but hardly any point moves by more than `slack`. The ends
// stay if they are `fixed`.
Spline smoothSpline(const std::vector<Point> &points, std::vector<double> t, const std::vector<double> &waves, double slack,
                    bool fixed);

// Each of these returns a status and fills the shape.
qc_ink_status inkFromStrokes(const qc_ink_point *points, const int *lengths, int strokes, double nib, InkShape &out);
qc_ink_status inkFromText(const uint8_t *font, size_t size, int index, const char *text, InkShape &out, char *missing);
qc_ink_status inkFromPhoto(const uint8_t *gray, int width, int height, int stride, InkShape &out);

}  // namespace qc
