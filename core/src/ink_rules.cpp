// Printed lines on paper: long, straight, and all the same. They are divided out of the picture like the light, so that
// strokes that cross them stay whole.
#include <utility>

#include "ink_photo.h"

namespace qc {

namespace {

constexpr int kStrip = 100;      // a rule is straight for that many pixels
constexpr double kSlope = 0.015;  // step between the directions that are tried
constexpr int kSlopes = 24;      // to either side: 20 degrees

Plane turned(const Plane &p) {
  Plane out(p.h, p.w);
  for (int y0 = 0; y0 < p.h; y0 += 32)
    for (int y = y0; y < std::min(p.h, y0 + 32); y++)
      for (int x = 0; x < p.w; x++) out.at(y, x) = p.at(x, y);
  return out;
}

struct Node {
  double y, slope;  // in the middle of its strip
  int next = -1;
  bool used = false;
};

double median(std::vector<float> &v) {
  if (v.empty()) return 0;
  std::nth_element(v.begin(), v.begin() + long(v.size() / 2), v.end());
  return v[v.size() / 2];
}

// The distance of the points from the best parabola, or line, through them.
double bentness(const std::vector<Point> &p, bool parabola) {
  const double m = p[p.size() / 2].x, scale = std::max(1.0, p.back().x - p.front().x);
  double s[5] = {}, r[3] = {};
  for (auto &q : p) {
    const double x = (q.x - m) / scale;
    double k = 1;
    for (int i = 0; i < 5; i++, k *= x) {
      s[i] += k;
      if (i < 3) r[i] += k * q.y;
    }
  }
  const int n = parabola ? 3 : 2;
  double a[3][4];
  for (int i = 0; i < n; i++) {
    for (int j = 0; j < n; j++) a[i][j] = s[i + j];
    a[i][n] = r[i];
  }
  for (int i = 0; i < n; i++)
    for (int j = 0; j < n; j++) {
      if (i == j || std::fabs(a[i][i]) < 1e-12) continue;
      const double f = a[j][i] / a[i][i];
      for (int k = 0; k <= n; k++) a[j][k] -= f * a[i][k];
    }
  double sum = 0;
  for (auto &q : p) {
    const double x = (q.x - m) / scale;
    double y = 0, k = 1;
    for (int i = 0; i < n; i++, k *= x)
      if (std::fabs(a[i][i]) > 1e-12) y += k * a[i][n] / a[i][i];
    sum += (q.y - y) * (q.y - y);
  }
  return std::sqrt(sum / double(p.size()));
}

struct Found {
  Rule rule;
  std::vector<char> seen;  // in which strips it was really found
};

// The lines of a ruled sheet keep their distance. That tells where a line goes on that was lost under ink or in a shadow.
void completeFamily(std::vector<Found> &all) {
  if (all.size() < 4) return;
  const size_t strips = all[0].rule.at.size();
  std::sort(all.begin(), all.end(), [&](const Found &a, const Found &b) { return a.rule.at[strips / 2] < b.rule.at[strips / 2]; });
  // A stroke that runs along a line for a while can be mistaken for it. Then the line leaves its place between the others,
  // and seems to push its neighbours half as far out of theirs.
  std::vector<std::vector<double>> off(all.size(), std::vector<double>(strips, 0.0));
  for (size_t n = 1; n + 1 < all.size(); n++) {
    const auto &above = all[n - 1].rule.at, &at = all[n].rule.at, &below = all[n + 1].rule.at;
    std::vector<double> share;
    for (size_t i = 0; i < strips; i++)
      if (all[n].seen[i] && below[i] - above[i] > 8) share.push_back((at[i] - above[i]) / (below[i] - above[i]));
    if (share.size() < 5) continue;
    std::nth_element(share.begin(), share.begin() + long(share.size() / 2), share.end());
    const double usual = share[share.size() / 2];
    for (size_t i = 0; i < strips; i++) off[n][i] = std::fabs(above[i] + usual * (below[i] - above[i]) - at[i]);
  }
  for (size_t n = 1; n + 1 < all.size(); n++)
    for (size_t i = 0; i < strips; i++)
      if (off[n][i] > 1.5 && off[n][i] > 1.4 * std::max(off[n - 1][i], off[n + 1][i])) all[n].seen[i] = 0;
  // What is missing of a line, from the lines above and below.
  const std::vector<Found> sure = all;
  for (size_t n = 0; n < all.size(); n++)
    for (size_t i = 0; i < strips; i++) {
      if (sure[n].seen[i]) continue;
      double best = 1e9;
      for (size_t a = n - std::min<size_t>(n, 3); a < std::min(all.size(), n + 4); a++)
        for (size_t b = a + 1; b < std::min(all.size(), n + 4); b++)
          for (size_t j = 0; j < strips && sure[a].seen[i] && sure[b].seen[i]; j++) {
            if (!sure[a].seen[j] || !sure[b].seen[j]) continue;
            if (a == n || b == n || !sure[n].seen[j]) continue;
            const auto &ya = sure[a].rule.at, &yb = sure[b].rule.at;
            const double cost = double(b - a) + std::fabs(double(i) - double(j)) * 0.3 + (a > n || b < n ? 3 : 0);
            if (cost >= best || std::fabs(yb[j] - ya[j]) < 4) continue;
            best = cost;
            all[n].rule.at[i] = ya[i] + (sure[n].rule.at[j] - ya[j]) / (yb[j] - ya[j]) * (yb[i] - ya[i]);
          }
    }
  // Lines that are missing altogether.
  std::vector<double> gaps;
  for (size_t n = 1; n < all.size(); n++) gaps.push_back(all[n].rule.at[strips / 2] - all[n - 1].rule.at[strips / 2]);
  const size_t given = all.size();
  for (size_t n = 1; n < given; n++) {
    std::vector<double> close(gaps.begin() + long(n - 1 - std::min<size_t>(n - 1, 3)), gaps.begin() + long(std::min(gaps.size(), n + 3)));
    std::sort(close.begin(), close.end());
    const double usual = close[close.size() / 2], times = gaps[n - 1] / std::max(usual, 1.0);
    const int count = int(std::lround(times));
    if (usual < 8 || count < 2 || count > 6 || std::fabs(times - count) > 0.2) continue;
    for (int k = 1; k < count; k++) {
      Found f = all[n];
      for (size_t i = 0; i < strips; i++)
        f.rule.at[i] = all[n - 1].rule.at[i] + (all[n].rule.at[i] - all[n - 1].rule.at[i]) * k / count;
      all.push_back(std::move(f));
    }
  }
}

// `columns` holds the picture turned over, so that what lies above each other is together in memory.
void findLevel(const Plane &columns, double grain, bool upright, std::vector<Rule> &out) {
  const int w = columns.h, h = columns.w, strips = w / kStrip;
  constexpr int kSide = 5;  // where the paper next to a rule must be bare
  if (strips < 3 || h < 40) return;
  // 1 where the pixel is darker than what lies above and below it.
  const float faint = float(std::max(0.045, grain * 2));
  Plane ridge(h, w);
  for (int x = 0; x < w; x++) {
    const float *v = columns.row(x);
    float *r = ridge.row(x);
    for (int y = kSide; y < h - kSide; y++) r[y] = std::clamp((v[y] - std::max(v[y - kSide], v[y + kSide])) / faint, 0.f, 1.f);
  }
  std::vector<std::vector<Node>> nodes(size_t(strips), std::vector<Node>{});
  std::vector<float> sum(size_t(h), 0.f), best(size_t(h), 0.f);
  std::vector<int> slope(size_t(h), 0);
  for (int s = 0; s < strips; s++) {
    std::fill(best.begin(), best.end(), 0.f);
    for (int k = -kSlopes; k <= kSlopes; k++) {
      std::fill(sum.begin(), sum.end(), 0.f);
      for (int i = 0; i < kStrip; i += 2) {
        const int shift = int(std::lround((i - kStrip / 2) * k * kSlope));
        const float *r = ridge.row(s * kStrip + i);
        const int from = std::max(0, -shift), to = std::min(h, h - shift);
        for (int y = from; y < to; y++) sum[size_t(y)] += r[y + shift];
      }
      for (int y = 0; y < h; y++)
        if (sum[size_t(y)] > best[size_t(y)]) best[size_t(y)] = sum[size_t(y)], slope[size_t(y)] = k;
    }
    for (int y = kSide; y < h - kSide; y++) {
      const float v = best[size_t(y)] / (kStrip / 2);
      if (v < 0.62f) continue;
      bool top = true;
      for (int j = -4; j <= 4; j++) top &= j < 0 ? best[size_t(y + j)] < best[size_t(y)] : best[size_t(y + j)] <= best[size_t(y)];
      if (!top) continue;
      // The middle of the dark, between the pixels.
      double mass = 0, moment = 0;
      for (int i = 0; i < kStrip; i += 2) {
        const int at = y + int(std::lround((i - kStrip / 2) * slope[size_t(y)] * kSlope));
        const double off = at - (y + (i - kStrip / 2) * slope[size_t(y)] * kSlope);
        for (int j = -3; j <= 3; j++) {
          if (at + j < 0 || at + j >= h) continue;
          const double r = ridge.at(at + j, s * kStrip + i);
          mass += r, moment += r * (j + off);
        }
      }
      nodes[size_t(s)].push_back({y + (mass > 0 ? moment / mass : 0), slope[size_t(y)] * kSlope});
    }
  }
  // Pieces that continue each other make a line. One strip may be missing where a signature covers it.
  struct Chain {
    std::vector<Point> at;
    double share = 0;
  };
  std::vector<Chain> chains;
  for (int s = 0; s < strips; s++)
    for (auto &start : nodes[size_t(s)]) {
      if (start.used) continue;
      Chain c;
      Node now = start;
      start.used = true;
      c.at.push_back({double(s), now.y});
      for (int i = s, gap = 1; i + gap < strips && gap <= 2;) {
        Node *found = nullptr;
        double least = 3.0 * gap;
        for (auto &n : nodes[size_t(i + gap)]) {
          const double miss = std::fabs(now.y + (now.slope + n.slope) / 2 * kStrip * gap - n.y);
          if (!n.used && miss < least && std::fabs(now.slope - n.slope) < 0.05) least = miss, found = &n;
        }
        if (!found) {
          gap++;
          continue;
        }
        found->used = true;
        now = *found;
        i += gap, gap = 1;
        c.at.push_back({double(i), now.y});
      }
      if (c.at.size() < 2) continue;
      // Of the strips in which there is paper where the line would go on, how many does it have?
      int paper = 0;
      const Point a = c.at.front(), b = c.at.back();
      for (int i = 0; i < strips; i++) {
        const int y = int(std::lround(a.y + (b.y - a.y) * (i - a.x) / (b.x - a.x)));
        paper += y >= 0 && y < h && columns.at(y, i * kStrip + kStrip / 2) != 0;
      }
      c.share = double(c.at.size()) / std::max(1, paper);
      chains.push_back(std::move(c));
    }
  std::vector<Found> found;
  int family = 0;
  for (auto &c : chains) family += c.share > 0.35 && c.at.size() > 3 && bentness(c.at, true) < 1.2;
  for (auto &c : chains) {
    const bool one = family >= 3 && c.share > 0.35;
    const bool across = c.at.size() > 2 && c.share > 0.8 && bentness(c.at, true) < 0.8;
    const bool ruled = c.at.size() > 3 && bentness(c.at, false) < 0.3;  // no hand is that steady
    if (!one && !across && !ruled) continue;
    Rule r;
    r.upright = upright;
    r.step = kStrip;
    const bool whole = one || across;
    std::vector<char> seen;
    const int first = whole ? 0 : int(c.at.front().x), last = whole ? strips : int(c.at.back().x);
    r.from = first * kStrip + kStrip / 2;
    for (int i = first; i <= last; i++) {
      size_t j = 1;
      while (j + 1 < c.at.size() && c.at[j].x < i) j++;
      // Beyond its ends the line goes on as it did, judged by more than the last piece.
      size_t a = j - 1, b = j;
      if (i < c.at.front().x) b = std::min(c.at.size() - 1, a + 3);
      if (i > c.at.back().x) a = b >= 3 ? b - 3 : 0;
      seen.push_back(std::any_of(c.at.begin(), c.at.end(), [&](const Point &p) { return int(p.x) == i; }));
      r.at.push_back(c.at[a].y + (c.at[b].y - c.at[a].y) * (i - c.at[a].x) / (c.at[b].x - c.at[a].x));
    }
    if (one) found.push_back({std::move(r), std::move(seen)});
    else out.push_back(std::move(r));
  }
  completeFamily(found);
  for (auto &f : found) out.push_back(std::move(f.rule));
}

// Divides one level rule out of the picture.
void removeLevel(Plane &ink, const Rule &rule, double zoom, double x0, double y0) {
  const int reach = int(std::ceil(4.5 * zoom)) + 1, offsets = 2 * reach + 1;
  auto heightAt = [&](double x) {  // in pixels of this picture
    const double u = ((x + 0.5 + x0) / zoom - 0.5 - rule.from) / rule.step;
    const size_t i = size_t(std::clamp(u, 0.0, double(rule.at.size()) - 2));
    return (rule.at[i] + (rule.at[i + 1] - rule.at[i]) * (u - double(i)) + 0.5) * zoom - 0.5 - y0;
  };
  // Half a strip beyond both ends.
  const double a = ((rule.from - rule.step / 2) + 0.5) * zoom - 0.5 - x0;
  const double b = ((rule.from + rule.step * (double(rule.at.size()) - 0.5)) + 0.5) * zoom - 0.5 - x0;
  const int from = std::max(0, int(std::floor(a))), to = std::min(ink.w, int(std::ceil(b)));
  if (to - from < 8) return;
  std::vector<double> middle(size_t(ink.w));
  for (int x = 0; x < ink.w; x++) middle[size_t(x)] = heightAt(x);
  auto sample = [&](const Plane &p, double x, double y) -> float {
    const int i = int(std::lround(x)), j = int(std::floor(y));
    if (i < 0 || i >= p.w || j < 0 || j + 1 >= p.h) return 0;
    const float f = float(y - j);
    return p.at(i, j) * (1 - f) + p.at(i, j + 1) * f;
  };
  // The typical cut through the line, from `first` to `last`.
  auto profile = [&](int first, int last) {
    std::vector<float> q(size_t(offsets), 0.f), column;
    for (int o = 0; o < offsets; o++) {
      column.clear();
      for (int x = first; x < last; x += std::max(1, (last - first) / 400)) {
        const float v = sample(ink, x, middle[size_t(x)] + o - reach);
        if (v != 0) column.push_back(v);
      }
      q[size_t(o)] = float(std::max(0.0, median(column)));
    }
    return q;
  };
  // Each stretch of the line is moved to where it really is, and then they are all compared with the typical one.
  const int stretch = std::max(16, int(50 * zoom)), count = (to - from + stretch - 1) / stretch;
  std::vector<double> off(size_t(count), 0.0);
  auto centre = [&](const std::vector<float> &q, double &peak) {
    size_t top = 0;
    for (size_t i = 0; i < q.size(); i++)
      if (q[i] > q[top]) top = i;
    peak = q[top];
    double mass = 0, moment = 0;
    for (size_t i = 0; i < q.size(); i++) {
      const double v = std::max(0.0, q[i] - 0.3 * peak);
      if (std::fabs(double(i) - double(top)) <= 2.5 * zoom) mass += v, moment += v * (double(i) - reach);
    }
    return mass > 0 ? moment / mass : 0;
  };
  double peak = 0;
  const double shift = centre(profile(from, to), peak);
  if (peak < 0.015) return;
  for (int s = 0; s < count; s++) {
    double p = 0;
    const double c = centre(profile(from + s * stretch, std::min(to, from + (s + 1) * stretch)), p);
    off[size_t(s)] = p > peak * 0.4 && p < peak * 1.6 && std::fabs(c - shift) < 2 * zoom ? c : shift;
  }
  for (int x = 0; x < ink.w; x++) {
    const double u = std::clamp(double(x - from) / stretch - 0.5, 0.0, count - 1.0);
    const size_t i = size_t(u), j = std::min(i + 1, size_t(count - 1));
    middle[size_t(x)] += off[i] + (off[j] - off[i]) * (u - double(i));
  }
  const std::vector<float> line = profile(from, to);
  const float top = *std::max_element(line.begin(), line.end());
  int half = 0;  // of the band that the line darkens
  for (int o = 0; o < offsets; o++)
    if (line[size_t(o)] > std::max(0.12f * top, 0.012f)) half = std::max(half, std::abs(o - reach));
  half = std::min(half, reach - 1);

  const int margin = reach + 2;
  int low = ink.h, high = 0;
  for (int x = from; x < to; x++) {
    low = std::min(low, int(middle[size_t(x)]) - margin);
    high = std::max(high, int(middle[size_t(x)]) + margin + 1);
  }
  low = std::max(low, 0), high = std::min(high, ink.h);
  if (high - low < 3) return;
  Plane before(ink.w, high - low);
  std::copy(ink.row(low), ink.row(low) + before.v.size(), before.v.begin());
  // How dark the line is along its way: faded print, and ink of another density.
  std::vector<double> strength(size_t(count), 1.0);
  for (int s = 0; s < count; s++) {
    const auto q = profile(from + s * stretch, std::min(to, from + (s + 1) * stretch));
    strength[size_t(s)] = std::clamp(*std::max_element(q.begin(), q.end()) / double(top), 0.0, 1.35);
  }
  auto lineAt = [&](int x, double o) {
    const double at = o + reach;
    if (at < 0 || at >= offsets - 1) return 0.0;
    const size_t i = size_t(at);
    const double u = std::clamp(double(x - from) / stretch - 0.5, 0.0, count - 1.0);
    const size_t s = size_t(u), e = std::min(s + 1, size_t(count - 1));
    const double k = strength[s] + (strength[e] - strength[s]) * (u - double(s));
    return std::min(0.97, k * (line[i] * (1 - (at - double(i))) + line[i + 1] * (at - double(i))));
  };
  for (int x = from; x < to; x++) {
    const double m = middle[size_t(x)];
    for (int y = std::max(low, int(std::ceil(m - reach))); y <= std::min(high - 1, int(std::floor(m + reach))); y++) {
      float &v = ink.at(x, y);
      if (v == 0) continue;
      // A dark line leaves dashes if it is off by less than a pixel.
      double q = lineAt(x, y - m);
      if (top > 0.25f) q = std::max({q, lineAt(x, y - m - 0.5 * zoom), lineAt(x, y - m + 0.5 * zoom)});
      // Noise on a dark line would grow with it, so what is hardly darker than the line doesn't count.
      double left = std::max(-0.3, 1 - (1 - v) / (1 - q));
      if (left > 0) left *= std::min(1.0, left / (0.35 * q + 1e-6)) * std::clamp((v - q) / (0.5 * std::min(q, 0.3) + 1e-6), 0.0, 1.0);
      // Next to black, nothing is darker.
      if (left > 0) left *= std::clamp((0.85 - q) / 0.25, 0.0, 1.0);
      v = float(left == 0 ? 1e-6 : left);
    }
  }
  // Ink can't be told from a line as dark as itself. But what goes on on both sides also goes on in between.
  if (top < 0.1) return;
  Plane clean(ink.w, high - low);
  std::copy(ink.row(low), ink.row(low) + clean.v.size(), clean.v.begin());
  const double edge = half + 1;
  for (int x = from; x < to; x++) {
    const double m = middle[size_t(x)];
    for (int y = std::max(low, int(std::ceil(m - half))); y <= std::min(high - 1, int(std::floor(m + half))); y++) {
      const double o = y - m;
      const float had = before.at(x, y - low);
      float found = ink.at(x, y);
      if (had <= found || had < 0.1f) continue;
      const bool darker = had > lineAt(x, o) + 0.1;
      for (double lean : {0.0, -0.35, 0.35, -0.75, 0.75, -1.3, 1.3, -2.2, 2.2, -4.0, 4.0, -8.0, 8.0}) {
        if (std::fabs(lean) > 2 && !darker) break;
        auto beside = [&](double to) {
          const double at = x + lean * (to - o);
          return at < 0 || at > ink.w - 1 ? 0.f : sample(clean, at, middle[size_t(std::lround(at))] + to - low);
        };
        // A stroke keeps its direction for a while. Two edges that only happen to face each other don't.
        const float through = std::min({had, beside(-edge), beside(edge)});
        if (through > found && std::min(beside(-edge - 1.7 * zoom), beside(edge + 1.7 * zoom)) > 0.6f * through) found = through;
      }
      ink.at(x, y) = found;
    }
  }
}

}  // namespace

std::vector<Rule> findRules(const Plane &ink, double grain) {
  std::vector<Rule> out;
  findLevel(turned(ink), grain, false, out);
  findLevel(ink, grain, true, out);
  return out;
}

void removeRules(Plane &ink, const std::vector<Rule> &rules, double zoom, double x0, double y0) {
  bool upright = false;
  for (auto &r : rules)
    if (r.upright) upright = true;
    else removeLevel(ink, r, zoom, x0, y0);
  if (!upright) return;
  ink = turned(ink);
  for (auto &r : rules)
    if (r.upright) removeLevel(ink, r, zoom, y0, x0);
  ink = turned(ink);
}

}  // namespace qc
