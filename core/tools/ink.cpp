// Turns strokes, text or a photo into one shape and writes it as SVG.
#include "ink.h"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <sstream>

#include "quire_ink.h"

static std::string slurp(const std::string &path) {
  std::ifstream f(path, std::ios::binary);
  return {std::istreambuf_iterator<char>(f), {}};
}

static std::string number(double v, int decimals) {
  char b[64];
  snprintf(b, sizeof b, "%.*f", decimals, v);
  std::string s = b;
  if (s.find('.') != std::string::npos) s.erase(s.find_last_not_of('0') + 1);
  if (!s.empty() && s.back() == '.') s.pop_back();
  return s == "-0" ? "0" : s;
}

// PGM, binary, 8 bits.
static bool readGray(const std::string &path, std::string &bytes, size_t &at, int &w, int &h) {
  bytes = slurp(path);
  int field[3], n = 0;
  if (bytes.compare(0, 2, "P5") != 0) return false;
  for (at = 2; n < 3 && at < bytes.size();) {
    if (bytes[at] == '#') at = bytes.find('\n', at);
    else if (bytes[at] >= '0' && bytes[at] <= '9') {
      char *end;
      const long v = strtol(bytes.c_str() + at, &end, 10);
      if (v > 1000000) return false;
      field[n++] = int(v), at = size_t(end - bytes.c_str());
    } else at++;
  }
  w = field[0], h = field[1], at++;
  return n == 3 && field[2] == 255 && w > 0 && h > 0 && at < bytes.size() && bytes.size() - at >= size_t(w) * size_t(h);
}

// A line "x y [time [force]]" for each point, an empty line between strokes, and first a line "nib WIDTH".
static void readStrokes(const std::string &path, std::vector<qc_ink_point> &points, std::vector<int> &lengths, double &nib) {
  std::ifstream f(path);
  int n = 0;
  for (std::string line; std::getline(f, line);) {
    std::istringstream in(line);
    std::string word;
    if (line.compare(0, 4, "nib ") == 0) {
      in >> word >> nib;
      continue;
    }
    qc_ink_point p{0, 0, 0, -1};
    if (in >> p.x >> p.y) {
      if (!(in >> p.time)) p.time = 0;
      else if (!(in >> p.force)) p.force = -1;
      points.push_back(p), n++;
    } else if (n) lengths.push_back(n), n = 0;
  }
  if (n) lengths.push_back(n);
}

static void writeSvg(const qc_ink *ink, const std::string &path) {
  double w, h;
  qc_ink_get_size(ink, &w, &h);
  std::vector<qc_ink_step> steps(size_t(qc_ink_step_count(ink)));
  qc_ink_get_steps(ink, steps.data());
  const int decimals = w + h < 10 ? 5 : w + h < 1000 ? 3 : 2;
  std::ofstream f(path, std::ios::binary);
  f << "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"" << number(w, decimals) << "\" height=\"" << number(h, decimals)
    << "\" viewBox=\"0 0 " << number(w, decimals) << " " << number(h, decimals) << "\"><path fill-rule=\"nonzero\" d=\"";
  for (auto &s : steps) {
    f << "MLCZ"[s.verb];
    for (int i = 0; i < (s.verb == QC_INK_CURVE ? 3 : s.verb == QC_INK_CLOSE ? 0 : 1); i++)
      f << (i ? " " : "") << number(s.x[i], decimals) << " " << number(s.y[i], decimals);
  }
  f << "\"/></svg>\n";
}

int inkCommand(const std::vector<std::string> &a) {
  static const char *const kStatus[] = {"ok", "argument", "nothing", "unclear", "missing_letter", "internal"};
  qc_ink *ink = nullptr;
  qc_ink_status status = QC_INK_ARGUMENT;
  char missing[8] = "";
  const auto now = [] { return std::chrono::steady_clock::now(); };
  auto start = now();
  if (a.size() == 3 && a[0] == "photo") {
    std::string bytes;
    size_t at;
    int w, h;
    if (!readGray(a[1], bytes, at, w, h)) return fprintf(stderr, "can't read %s: it isn't a binary 8-bit PGM\n", a[1].c_str()), 1;
    start = now();
    status = qc_ink_from_photo(reinterpret_cast<const uint8_t *>(bytes.data()) + at, w, h, w, &ink);
  } else if (a.size() == 4 && a[0] == "text") {
    const std::string font = slurp(a[1]);
    start = now();
    status = qc_ink_from_text(reinterpret_cast<const uint8_t *>(font.data()), font.size(), 0, a[2].c_str(), &ink, missing);
  } else if (a.size() == 3 && a[0] == "strokes") {
    std::vector<qc_ink_point> points;
    std::vector<int> lengths;
    double nib = 3;
    readStrokes(a[1], points, lengths, nib);
    start = now();
    status = qc_ink_from_strokes(points.data(), lengths.data(), int(lengths.size()), nib, &ink);
  } else {
    return 2;
  }
  const double ms = std::chrono::duration<double, std::milli>(now() - start).count();
  double w, h, x, y;
  qc_ink_get_size(ink, &w, &h);
  qc_ink_get_origin(ink, &x, &y);
  if (ink) writeSvg(ink, a.back());
  printf("{\"status\":\"%s\",\"missing\":\"%s\",\"width\":%.3f,\"height\":%.3f,\"x\":%.3f,\"y\":%.3f,\"steps\":%d,\"ms\":%.2f}\n",
         kStatus[status], missing, w, h, x, y, qc_ink_step_count(ink), ms);
  qc_ink_free(ink);
  return status != QC_INK_OK;
}
