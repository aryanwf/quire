// Finds a signature on a photo of paper. Every picture in here says how much light the ink takes away: 0 is bare paper,
// 1 is black.
#include <array>
#include <numeric>

#include "ink.h"
#include "ink_photo.h"

namespace qc {

namespace {

constexpr int kOverview = 1600;     // the longer side of the picture in which the signature is searched
constexpr double kMostDetail = 3e6;  // pixels of the picture that is traced

// ---- Pictures --------------------------------------------------------------

// Light is added up as light, not as the values of the file, or blurred edges end up in the wrong place.
const std::array<float, 256> &lightOf() {
  static const std::array<float, 256> table = [] {
    std::array<float, 256> t{};
    for (int i = 0; i < 256; i++) t[size_t(i)] = float(std::pow(i / 255.0, 2.2));
    return t;
  }();
  return table;
}

// The mean of every `k` x `k` pixels from x0, y0 on.
Plane reduced(const uint8_t *gray, int stride, int x0, int y0, int w, int h, int k) {
  Plane out(w / k, h / k);
  const auto &light = lightOf();
  for (int y = 0; y < out.h; y++) {
    float *to = out.row(y);
    for (int j = 0; j < k; j++) {
      const uint8_t *from = gray + size_t(stride) * size_t(y0 + y * k + j) + x0;
      for (int x = 0; x < out.w; x++) {
        float sum = 0;
        for (int i = 0; i < k; i++) sum += light[*from++];
        to[x] += sum;
      }
    }
    for (int x = 0; x < out.w; x++) to[x] /= float(k * k);
  }
  return out;
}

Plane turned(const Plane &p) {
  Plane out(p.h, p.w);
  for (int y0 = 0; y0 < p.h; y0 += 32)
    for (int y = y0; y < std::min(p.h, y0 + 32); y++)
      for (int x = 0; x < p.w; x++) out.at(y, x) = p.at(x, y);
  return out;
}

// The mean of 2r + 1 pixels across, for every row.
void boxRows(Plane &p, int r) {
  std::vector<float> line(size_t(p.w));
  for (int y = 0; y < p.h; y++) {
    float *v = p.row(y);
    std::copy(v, v + p.w, line.begin());
    auto get = [&](int x) { return line[size_t(std::clamp(x, 0, p.w - 1))]; };
    double sum = 0;
    for (int x = -r; x <= r; x++) sum += get(x);
    for (int x = 0; x < p.w; x++) {
      v[x] = float(sum / (2 * r + 1));
      sum += get(x + r + 1) - get(x - r);
    }
  }
}
void box(Plane &p, int r) {
  if (r < 1) return;
  boxRows(p, r);
  Plane t = turned(p);
  boxRows(t, r);
  p = turned(t);
}

// The largest (or smallest) of 2r + 1 pixels across, for every row (van Herk).
void extremeRows(Plane &p, int r, bool largest) {
  const int n = 2 * r + 1, w = p.w + 2 * r;
  const float none = largest ? -1e30f : 1e30f;
  std::vector<float> line(size_t(w + n), none), ahead(line.size()), back(line.size());
  auto pick = [&](float a, float b) { return largest ? std::max(a, b) : std::min(a, b); };
  for (int y = 0; y < p.h; y++) {
    float *v = p.row(y);
    std::fill(line.begin(), line.end(), none);
    std::copy(v, v + p.w, line.begin() + r);
    for (size_t i = 0; i < line.size(); i++) ahead[i] = i % size_t(n) ? pick(ahead[i - 1], line[i]) : line[i];
    for (size_t i = line.size(); i-- > 0;)
      back[i] = i + 1 < line.size() && (i + 1) % size_t(n) ? pick(back[i + 1], line[i]) : line[i];
    for (int x = 0; x < p.w; x++) v[x] = pick(back[size_t(x)], ahead[size_t(x + 2 * r)]);
  }
}
void extreme(Plane &p, int r, bool largest) {
  extremeRows(p, r, largest);
  Plane t = turned(p);
  extremeRows(t, r, largest);
  p = turned(t);
}

void soften(Plane &p, double sigma) {
  const int r = int(std::ceil(sigma * 2.6));
  std::vector<float> k;
  double sum = 0;
  for (int i = -r; i <= r; i++) k.push_back(float(std::exp(-i * i / (2 * sigma * sigma)))), sum += k.back();
  for (auto &v : k) v = float(v / sum);
  for (int pass = 0; pass < 2; pass++) {
    std::vector<float> line(size_t(p.w + 2 * r));
    for (int y = 0; y < p.h; y++) {
      float *v = p.row(y);
      std::fill(line.begin(), line.begin() + r, v[0]);
      std::copy(v, v + p.w, line.begin() + r);
      std::fill(line.end() - r, line.end(), v[p.w - 1]);
      std::fill(v, v + p.w, 0.f);
      for (int i = 0; i <= 2 * r; i++) {
        const float f = k[size_t(i)], *from = &line[size_t(i)];
        for (int x = 0; x < p.w; x++) v[x] += f * from[x];
      }
    }
    p = turned(p);
  }
}

double quantile(std::vector<float> v, double q) {
  if (v.empty()) return 0;
  const size_t i = std::min(v.size() - 1, size_t(q * double(v.size())));
  std::nth_element(v.begin(), v.begin() + long(i), v.end());
  return v[i];
}

// ---- Paper -----------------------------------------------------------------

struct Paper {
  Plane light;        // of bare paper, in cells
  Plane sheet;        // 1 where paper is, in cells
  Plane sharp;        // the light again, in pixels of the overview, where a shadow has a hard edge; 0 elsewhere
  double cell = 1, pixel = 1;  // in pixels of the photo
};

// The light on the paper: what remains after everything dark and thin is taken away.
Paper findPaper(const Plane &view, int scale) {
  constexpr int kCell = 4;
  Paper p;
  p.cell = kCell * scale, p.pixel = scale;
  Plane small((view.w + kCell - 1) / kCell, (view.h + kCell - 1) / kCell);
  for (int y = 0; y < small.h; y++)
    for (int x = 0; x < small.w; x++) {
      float sum = 0, n = 0;
      for (int j = y * kCell; j < std::min(view.h, (y + 1) * kCell); j++)
        for (int i = x * kCell; i < std::min(view.w, (x + 1) * kCell); i++) sum += view.at(i, j), n++;
      small.at(x, y) = sum / n;
    }
  p.light = small;
  const int reach = std::max(3, std::max(small.w, small.h) / 56);
  extreme(p.light, reach, true);
  extreme(p.light, reach, false);
  box(p.light, 1);
  for (auto &v : p.light.v) v = std::max(v, 1e-4f);

  // The brightest noise isn't the paper. Where there is no ink, the photo itself says how bright it is.
  Plane share(small.w, small.h), weight(small.w, small.h);
  for (size_t i = 0; i < small.v.size(); i++) {
    const float s = small.v[i] / p.light.v[i];
    weight.v[i] = s > 0.85f ? 1.f : 0.002f;
    share.v[i] = std::min(s, 1.2f) * weight.v[i];
  }
  box(share, 4), box(weight, 4);
  for (size_t i = 0; i < small.v.size(); i++) p.light.v[i] *= std::clamp(share.v[i] / weight.v[i], 0.8f, 1.1f);

  // The light in cells is blurred. Where it changes at once, it is taken from the pixels.
  Plane least = p.light, most = p.light;
  extreme(least, 1, false), extreme(most, 1, true);
  for (size_t i = 0; i < small.v.size(); i++) most.v[i] = most.v[i] > least.v[i] * 1.22f;
  extreme(most, 2, true);  // wide enough to leave no gap in the edge of the sheet
  const int w = small.w, h = small.h;
  {
    p.sharp = view;
    box(p.sharp, 1);
    extreme(p.sharp, reach * kCell, true);
    extreme(p.sharp, reach * kCell, false);
    std::vector<float> ratio;
    for (int y = 0; y < h; y++)
      for (int x = 0; x < w; x += 3)
        if (most.at(x, y) == 0) ratio.push_back(p.light.at(x, y) / std::max(1e-4f, p.sharp.at(x * kCell, y * kCell)));
    const float even = ratio.empty() ? 1.f : float(quantile(std::move(ratio), 0.5));
    for (int y = 0; y < view.h; y++)
      for (int x = 0; x < view.w; x++) {
        float &v = p.sharp.at(x, y);
        v = most.at(x / kCell, y / kCell) > 0 ? std::max(1e-4f, v * even) : 0;
      }
  }

  // Paper is a large area without steps in its light. A table is usually darker, or has a grain.
  auto step = [&](int i) { return most.v[size_t(i)] > 0; };
  std::vector<int> area(small.v.size(), -1);
  std::vector<double> bright, rough, size;
  std::vector<int> todo;
  auto lit = [&](int i) { return p.light.v[size_t(i)]; };
  for (int start = 0; start < w * h; start++) {
    if (area[size_t(start)] >= 0 || step(start)) continue;
    const int id = int(size.size());
    double sum = 0, uneven = 0, n = 0;
    todo.assign(1, start);
    area[size_t(start)] = id;
    while (!todo.empty()) {
      const int i = todo.back(), x = i % w;
      todo.pop_back();
      sum += lit(i), n++;
      uneven += std::fabs(small.v[size_t(i)] / lit(i) - 1) > 0.1;
      for (int to : {x ? i - 1 : -1, x + 1 < w ? i + 1 : -1, i - w, i + w < w * h ? i + w : -1}) {
        if (to < 0 || area[size_t(to)] >= 0 || step(to)) continue;
        area[size_t(to)] = id;
        todo.push_back(to);
      }
    }
    size.push_back(n), bright.push_back(sum / n), rough.push_back(uneven / n);
  }
  if (size.empty()) return p;
  const double whole = w * h;
  size_t best = 0;
  for (size_t i = 0; i < size.size(); i++)
    if (size[i] * bright[i] * bright[i] > size[best] * bright[best] * bright[best]) best = i;
  // A shadow with a hard edge divides the sheet. Its other part is as smooth, and not black.
  const double smooth = std::clamp(rough[best] * 1.5 + 0.05, 0.1, 0.33);  // squares make paper rough, too
  p.sheet = Plane(w, h);
  for (size_t i = 0; i < small.v.size(); i++) {
    if (area[i] < 0) continue;
    const size_t a = size_t(area[i]);
    const bool paper = a == best || (size[a] > whole * 0.01 && rough[a] < smooth && bright[a] > bright[best] * 0.25);
    p.sheet.v[i] = paper ? 1.f : 0.f;
  }
  // A strip of the table at the border of the photo is too narrow to have a light of its own.
  Plane dim(w, h);
  for (size_t i = 0; i < small.v.size(); i++) dim.v[i] = small.v[i] < p.light.v[i] * 0.72f;
  Plane broad = dim;
  extreme(broad, 2, false), extreme(broad, 2, true);
  todo.clear();
  std::vector<char> taken(small.v.size(), 0);
  auto take = [&](int i) {
    if (broad.v[size_t(i)] > 0 && !taken[size_t(i)]) taken[size_t(i)] = 1, todo.push_back(i);
  };
  for (int x = 0; x < w; x++) take(x), take((h - 1) * w + x);
  for (int y = 0; y < h; y++) take(y * w), take(y * w + w - 1);
  while (!todo.empty()) {
    const int i = todo.back(), x = i % w;
    todo.pop_back();
    if (x) take(i - 1);
    if (x + 1 < w) take(i + 1);
    if (i >= w) take(i - w);
    if (i + w < w * h) take(i + w);
  }
  for (size_t i = 0; i < small.v.size(); i++) broad.v[i] = taken[i];
  extreme(broad, 1, true);
  // The cells on the edge of a shadow belong to neither part.
  extreme(p.sheet, 6, true), extreme(p.sheet, 6, false);
  for (size_t i = 0; i < small.v.size(); i++)
    if (broad.v[i] > 0) p.sheet.v[i] = 0;
  // Ink, a stain or a finger leaves holes; what is cut off from the frame by paper counts as paper.
  todo.clear();
  std::vector<char> outside(small.v.size(), 0);
  auto enter = [&](int i) {
    if (p.sheet.v[size_t(i)] > 0 || outside[size_t(i)]) return;
    outside[size_t(i)] = 1;
    todo.push_back(i);
  };
  for (int x = 0; x < w; x++) enter(x), enter((h - 1) * w + x);
  for (int y = 0; y < h; y++) enter(y * w), enter(y * w + w - 1);
  while (!todo.empty()) {
    const int i = todo.back(), x = i % w;
    todo.pop_back();
    if (x) enter(i - 1);
    if (x + 1 < w) enter(i + 1);
    if (i >= w) enter(i - w);
    if (i + w < w * h) enter(i + w);
  }
  for (size_t i = 0; i < small.v.size(); i++) p.sheet.v[i] = outside[i] ? 0.f : 1.f;
  extreme(p.sheet, 3, false);  // the edge of the sheet and its own shadow
  return p;
}

// How much darker than the paper every pixel is, and 0 beside the sheet unless it is wanted `everywhere`. `k` pixels of the
// photo make one of `view`, which starts at x0, y0.
Plane inkOf(const Plane &view, const Paper &paper, int x0, int y0, int k, bool everywhere = false) {
  Plane out(view.w, view.h);
  const Plane &l = paper.light;
  for (int y = 0; y < view.h; y++) {
    const double v = std::clamp((y0 + (y + 0.5) * k) / paper.cell - 0.5, 0.0, l.h - 1.0);
    const int j = std::min(int(v), std::max(0, l.h - 2)), j1 = std::min(j + 1, l.h - 1);
    const float fy = float(v - j);
    const int sheetY = std::min(int((y0 + (y + 0.5) * k) / paper.cell), l.h - 1);
    for (int x = 0; x < view.w; x++) {
      const double u = std::clamp((x0 + (x + 0.5) * k) / paper.cell - 0.5, 0.0, l.w - 1.0);
      const int i = std::min(int(u), std::max(0, l.w - 2)), i1 = std::min(i + 1, l.w - 1);
      const float fx = float(u - i);
      const int sheetX = std::min(int((x0 + (x + 0.5) * k) / paper.cell), l.w - 1);
      if (!everywhere && paper.sheet.at(sheetX, sheetY) == 0) continue;
      float light = (l.at(i, j) * (1 - fx) + l.at(i1, j) * fx) * (1 - fy) + (l.at(i, j1) * (1 - fx) + l.at(i1, j1) * fx) * fy;
      const double su = std::clamp((x0 + (x + 0.5) * k) / paper.pixel - 0.5, 0.0, paper.sharp.w - 1.0);
      const double sv = std::clamp((y0 + (y + 0.5) * k) / paper.pixel - 0.5, 0.0, paper.sharp.h - 1.0);
      const int si = std::min(int(su), paper.sharp.w - 2), sj = std::min(int(sv), paper.sharp.h - 2);
      const float a = paper.sharp.at(si, sj), b = paper.sharp.at(si + 1, sj);
      const float c = paper.sharp.at(si, sj + 1), e = paper.sharp.at(si + 1, sj + 1);
      if (std::min({a, b, c, e}) > 0) {
        const float gx = float(su - si), gy = float(sv - sj);
        light = (a * (1 - gx) + b * gx) * (1 - gy) + (c * (1 - gx) + e * gx) * gy;
      }
      out.at(x, y) = std::clamp(1 - view.at(x, y) / light, -0.3f, 1.f);
    }
  }
  return out;
}

// Makes bare paper 0 on average, and returns its grain as a standard deviation. Ink is too rare to matter to the median.
double settle(Plane &ink) {
  std::vector<float> some;
  for (size_t i = 0; i < ink.v.size(); i += 7)
    if (ink.v[i] != 0) some.push_back(ink.v[i]);
  const float middle = std::clamp(float(quantile(some, 0.5)), -0.15f, 0.15f);
  for (auto &v : some) v = std::fabs(v - middle);
  for (auto &v : ink.v)
    if (v != 0) v = v == middle ? 1e-6f : (v - middle) / (1 - middle);
  return quantile(std::move(some), 0.5) * 1.48;
}

// ---- Parts -----------------------------------------------------------------

struct Part {
  int x0 = 1 << 30, y0 = 1 << 30, x1 = -1, y1 = -1;  // inclusive
  int size = 0, edge = 0;
  double ink = 0, peak = 0;
  bool outer = false;  // touches where the paper ends
  int w() const { return x1 - x0 + 1; }
  int h() const { return y1 - y0 + 1; }
  double thick() const { return 2.0 * size / std::max(1, edge); }
};

// Connected pixels above `low`, if one of them is above `high`. `label` is the part, or -1.
std::vector<Part> partsOf(const Plane &ink, float low, float high, std::vector<int> &label) {
  const int w = ink.w, h = ink.h;
  label.assign(ink.v.size(), -1);
  std::vector<Part> parts;
  std::vector<int> todo;
  for (int start = 0; start < w * h; start++) {
    if (ink.v[size_t(start)] < high || label[size_t(start)] >= 0) continue;
    const int id = int(parts.size());
    Part p;
    todo.assign(1, start);
    label[size_t(start)] = id;
    while (!todo.empty()) {
      const int i = todo.back(), x = i % w, y = i / w;
      todo.pop_back();
      p.size++, p.ink += ink.v[size_t(i)], p.peak = std::max(p.peak, double(ink.v[size_t(i)]));
      p.x0 = std::min(p.x0, x), p.x1 = std::max(p.x1, x), p.y0 = std::min(p.y0, y), p.y1 = std::max(p.y1, y);
      bool rim = false;
      for (int dy = -1; dy <= 1; dy++)
        for (int dx = -1; dx <= 1; dx++) {
          const int nx = x + dx, ny = y + dy;
          if (nx < 0 || ny < 0 || nx >= w || ny >= h) {
            rim = true;
            continue;
          }
          const size_t n = size_t(ny) * size_t(w) + size_t(nx);
          if (ink.v[n] == 0) p.outer = true;
          if (ink.v[n] < low) {
            rim |= !dx || !dy;
            continue;
          }
          if (label[n] < 0) label[n] = id, todo.push_back(int(n));
        }
      p.edge += rim;
    }
    parts.push_back(p);
  }
  return parts;
}

// -1 if most of the part is above the line (or left of it), 1 if it is below, and 0 if it is on the line.
int sideOf(const Rule &r, const Part &p) {
  const double along = r.upright ? (p.y0 + p.y1) / 2.0 : (p.x0 + p.x1) / 2.0;
  const double low = r.upright ? p.x0 : p.y0, high = r.upright ? p.x1 : p.y1;
  const double u = std::clamp((along - r.from) / r.step, 0.0, double(r.at.size()) - 1.001);
  const double at = r.at[size_t(u)] + (r.at[size_t(u) + 1] - r.at[size_t(u)]) * (u - std::floor(u));
  const double slack = (high - low) * 0.3;
  return high < at + slack ? -1 : low > at - slack ? 1 : 0;
}

}  // namespace

qc_ink_status inkFromPhoto(const uint8_t *gray, int width, int height, int stride, InkShape &out) {
  if (!gray || width < 1 || height < 1 || stride < width || int64_t(width) * height > 250000000) return QC_INK_ARGUMENT;
  if (std::min(width, height) < 24) return QC_INK_NOTHING;

  // ---- Where is it? ----
  const int k = (std::max(width, height) + kOverview - 1) / kOverview;
  if (std::min(width, height) / k < 8) return QC_INK_NOTHING;
  const Plane view = reduced(gray, stride, 0, 0, width, height, k);
  if (quantile(view.v, 0.9) < 0.02) return QC_INK_UNCLEAR;  // too dark
  const Paper paper = findPaper(view, k);
  if (paper.sheet.v.empty()) return QC_INK_UNCLEAR;
  Plane ink = inkOf(view, paper, 0, 0, k);
  const std::vector<Rule> rules = findRules(ink, settle(ink));
  removeRules(ink, rules, 1, 0, 0);
  const double grain = settle(ink);
  if (grain > 0.12) return QC_INK_UNCLEAR;
  const double longer = std::max(view.w, view.h);
  const float least = float(std::max(0.12, grain * 6));
  std::vector<int> label;
  std::vector<Part> parts = partsOf(ink, least * 0.6f, least, label);
  auto onBorder = [&](const Part &p) { return p.x0 == 0 || p.y0 == 0 || p.x1 == ink.w - 1 || p.y1 == ink.h - 1; };
  std::vector<char> good(parts.size(), 0);
  std::vector<float> dark;
  for (size_t i = 0; i < parts.size(); i++) {
    const Part &p = parts[i];
    good[i] = p.size >= 4 && !p.outer && p.thick() < longer / 28;
    // The corner of a printed line that is hardly on the photo isn't found as a line.
    const int narrow = std::min(p.w(), p.h());
    if (rules.size() > 2 && onBorder(p) && narrow < 14 && std::max(p.w(), p.h()) > narrow * 4) good[i] = 0;
  }
  double most = 0;
  for (size_t i = 0; i < parts.size(); i++)
    if (good[i]) most = std::max(most, parts[i].ink * parts[i].peak);
  for (size_t i = 0; i < ink.v.size(); i++)
    if (const int l = label[i]; l >= 0 && good[size_t(l)] && parts[size_t(l)].ink * parts[size_t(l)].peak > most * 0.1)
      dark.push_back(ink.v[i]);
  const double full = quantile(dark, 0.9);
  // Something large and dark is there, but it can't be told from the edge of the sheet or a thing that lies on it.
  const Part *large = nullptr;
  for (size_t i = 0; i < parts.size(); i++)
    if (!good[i] && parts[i].size > longer && parts[i].peak > 0.35 && parts[i].ink > most * 4) large = &parts[i];
  if (large && (dark.empty() || full < 0.25)) return QC_INK_UNCLEAR;
  if (dark.empty() || (rules.size() > 2 && full < 0.25)) return QC_INK_NOTHING;  // remains of the lines
  // What is much paler than the ink is a stain, a fold or print showing through.
  for (size_t i = 0; i < parts.size(); i++)
    if (parts[i].peak < full * 0.45) good[i] = 0;

  // The signature is the part with the most ink and what stands close to it.
  double typical = 0, inkOfLarge = 0;
  for (size_t i = 0; i < parts.size(); i++)
    if (good[i] && parts[i].size > 30) typical += parts[i].thick() * parts[i].ink, inkOfLarge += parts[i].ink;
  if (inkOfLarge == 0) return QC_INK_NOTHING;
  typical /= inkOfLarge;
  size_t first = parts.size();
  for (size_t i = 0; i < parts.size(); i++)
    if (good[i] && (first == parts.size() || parts[i].ink > parts[first].ink)) first = i;
  for (size_t i = 0; i < parts.size(); i++) {
    const Part &p = parts[i];
    // The next line of writing, cut off by the border of the photo.
    if (i != first && onBorder(p) && p.ink < parts[first].ink * 0.2) good[i] = 0;
    // A line to sign on has its caption on the other side.
    if (i != first && good[i] && rules.size() < 3)
      for (auto &r : rules)
        if (sideOf(r, parts[first]) * sideOf(r, p) < 0 || (!sideOf(r, p) && (r.upright ? p.w() : p.h()) < 7)) good[i] = 0;
  }
  std::vector<char> chosen(parts.size(), 0);
  chosen[first] = 1;
  Part all = parts[first];
  int count = 1;
  for (bool more = true; more;) {
    if (count > 60) return QC_INK_UNCLEAR;  // a page of writing
    more = false;
    for (size_t i = 0; i < parts.size(); i++) {
      if (!good[i] || chosen[i]) continue;
      const Part &p = parts[i];
      const double gx = std::max({0, p.x0 - all.x1, all.x0 - p.x1}), gy = std::max({0, p.y0 - all.y1, all.y0 - p.y1});
      const double tall = all.h(), reach = std::max(tall * 0.9, longer * 0.02);
      const bool speck = p.size < typical * typical * 0.35;
      if (speck || gx > std::min(reach, longer * 0.12) || gy > std::min(tall * 0.45 + typical * 2, longer * 0.06)) continue;
      chosen[i] = 1, more = true, count++;
      all.x0 = std::min(all.x0, p.x0), all.x1 = std::max(all.x1, p.x1);
      all.y0 = std::min(all.y0, p.y0), all.y1 = std::max(all.y1, p.y1);
    }
  }
  double inside = 0, beside = 0;
  for (size_t i = 0; i < parts.size(); i++) {
    if (chosen[i]) inside += parts[i].ink;
    else if (good[i] && parts[i].size > typical * typical) beside += parts[i].ink;
  }
  if (std::max(all.w(), all.h()) < std::max(12.0, longer * 0.012)) return QC_INK_NOTHING;
  if (beside > inside * 0.7) return QC_INK_UNCLEAR;
  // Half a signature is worse than none: something as dark that runs into the signature, but is no line, spoils it.
  for (size_t i = 0; i < parts.size(); i++) {
    const Part &p = parts[i];
    if (good[i] || p.size < 30 || p.ink < inside * 0.1 || p.peak < full * 0.6) continue;
    if (p.x0 <= all.x1 + typical * 4 && p.x1 >= all.x0 - typical * 4 && p.y0 <= all.y1 + typical * 4 && p.y1 >= all.y0 - typical * 4)
      return QC_INK_UNCLEAR;
  }
  // The same goes for a signature that runs on where the paper couldn't be recognized.
  const int around = int(std::clamp(all.h() * 0.6, longer * 0.025, longer * 0.05));
  const int ax = std::max(0, all.x0 - around), ay = std::max(0, all.y0 - around);
  const int bx = std::min(ink.w, all.x1 + around), by = std::min(ink.h, all.y1 + around);
  bool leaves = false;
  for (int y = ay; y < by; y += 4)
    for (int x = ax; x < bx; x += 4) leaves |= ink.at(x, y) == 0;
  if (leaves) {
    const Plane raw = inkOf(view, paper, 0, 0, k, true);
    double beyond = 0;
    for (int y = ay; y < by; y++)
      for (int x = ax; x < bx; x++) beyond += ink.at(x, y) == 0 && raw.at(x, y) > full * 0.65;
    if (beyond > typical * typical * 4) return QC_INK_UNCLEAR;
  }
  if (full < grain * 11 || full < 0.15) return QC_INK_UNCLEAR;
  if (inside > 0.45 * full * all.w() * all.h() && all.h() > typical * 4) return QC_INK_UNCLEAR;

  // ---- What does it look like? ----
  const int margin = int(std::ceil(typical * 2)) + 4;
  const int left = std::max(0, (all.x0 - margin) * k), top = std::max(0, (all.y0 - margin) * k);
  const int right = std::min(width, (all.x1 + 1 + margin) * k), bottom = std::min(height, (all.y1 + 1 + margin) * k);
  int d = std::clamp(int(typical * k / 11), 1, std::max(1, k));
  while (double(right - left) / d * ((bottom - top) / d) > kMostDetail) d++;
  Plane fine = inkOf(reduced(gray, stride, left, top, right - left, bottom - top, d), paper, left, top, d);
  removeRules(fine, rules, double(k) / d, double(left) / d, double(top) / d);
  const double fineGrain = settle(fine);
  // Only the chosen parts stay.
  Plane near(view.w, view.h);
  for (size_t i = 0; i < near.v.size(); i++) near.v[i] = label[i] >= 0 && chosen[size_t(label[i])] ? 1.f : 0.f;
  extreme(near, 2, true);
  for (int y = 0; y < fine.h; y++)
    for (int x = 0; x < fine.w; x++)
      if (near.at(std::min((left + x * d) / k, view.w - 1), std::min((top + y * d) / k, view.h - 1)) == 0) fine.at(x, y) = 0;
  double size = 0, rim = 0;
  for (int y = 1; y + 1 < fine.h; y++)
    for (int x = 1; x + 1 < fine.w; x++) {
      auto dark = [&](int i, int j) { return fine.at(i, j) > full * 0.5; };
      if (!dark(x, y)) continue;
      size++, rim += !dark(x - 1, y) || !dark(x + 1, y) || !dark(x, y - 1) || !dark(x, y + 1);
    }
  const double pen = std::clamp(2 * size / std::max(1.0, rim), 1.5, 1.5 * typical * k / d + 1);
  soften(fine, std::clamp(0.55 + fineGrain * 4, 0.55, std::max(0.56, std::min(1.1, pen * 0.2))));
  // The edge of a line is where half of its ink is left, and pale lines have pale edges.
  Plane level = fine;
  extreme(level, std::max(1, int(std::lround(pen * 0.6))), true);
  box(level, std::max(1, int(std::lround(pen * 0.7))));
  for (size_t i = 0; i < fine.v.size(); i++) {
    // A thin line looks paler than its ink because it is blurred, so its own darkness counts only by half.
    const float l = std::clamp(level.v[i], float(full * 0.4), float(full * 1.05));
    fine.v[i] -= std::min(0.25f * (l + float(full)), 0.7f * l);
  }
  const double steep = traceInk(fine, pen, Point{double(left), double(top)}, d, out);
  if (out.steps.empty()) return QC_INK_NOTHING;
  // A line whose edges are as wide as itself is out of focus.
  if (steep < full * std::min(0.16, 1.65 / pen)) return QC_INK_UNCLEAR;
  return QC_INK_OK;
}

}  // namespace qc
