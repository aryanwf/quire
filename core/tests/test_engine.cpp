// Tries to make the engine save a wrong letter, change a font silently or damage a file.
//   test_engine FIXTURES [NAME...]
//   test_engine FIXTURES --fuzz ROUNDS [--seed N] [--only ROUND] [FILE.pdf...]
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <string>
#include <thread>
#include <vector>

#include "quire_core.h"

namespace {

int failures = 0, checks = 0;
bool skipped = false;
std::string dir;

struct Test {
  const char *name;
  std::function<void()> run;
};
std::vector<Test> &tests() {
  static std::vector<Test> t;
  return t;
}
struct Register {
  Register(const char *n, std::function<void()> f) { tests().push_back({n, std::move(f)}); }
};

void report(bool ok, int line, const std::string &what) {
  checks++;
  if (ok) return;
  failures++;
  printf("  FAILED line %d: %s\n", line, what.c_str());
}

#define CHECK(c) report(bool(c), __LINE__, #c)
#define CHECK_MSG(c, m) report(bool(c), __LINE__, std::string(#c) + " -- " + (m))
#define TEST(n)                          \
  void test_##n();                       \
  Register reg_##n(#n, test_##n);        \
  void test_##n()
#define CASE(n, ...) Register reg_##n(#n, [] { fixture(#n, __VA_ARGS__); });

const std::string OLD = "Invoice total 120", NEW = "Invoice sum 3457";

std::string read(const std::string &path) {
  std::ifstream f(path, std::ios::binary);
  return {std::istreambuf_iterator<char>(f), {}};
}
bool exists(const std::string &path) { return std::filesystem::exists(path); }

// ---- Wrappers ----------------------------------------------------------------

struct Doc {
  qc_doc *d = nullptr;
  qc_status status;
  explicit Doc(const std::string &bytes, const char *password = nullptr) {
    status = qc_doc_open_bytes(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size(), password, &d);
  }
  Doc(const Doc &) = delete;
  ~Doc() { qc_doc_free(d); }
  std::string bytes() const {
    const uint8_t *p = nullptr;
    size_t n = 0;
    qc_doc_get_bytes(d, &p, &n);
    return {reinterpret_cast<const char *>(p), n};
  }
  qc_doc_info info() const {
    qc_doc_info i{};
    qc_doc_get_info(d, &i);
    return i;
  }
  int font(const std::string &name) {
    std::string b = read(dir + "/font_" + name + (name == "nimbus" ? ".otf" : ".ttf"));
    return qc_doc_add_font(d, reinterpret_cast<const uint8_t *>(b.data()), b.size(), 0);
  }
};

struct Row {
  std::string text, font;
  double x, y, size;
  uint32_t color;
  int reason;
  std::string detail;
};

std::vector<Row> rows(qc_doc *d, int page) {
  std::vector<Row> r;
  qc_page *p = nullptr;
  if (qc_page_open(d, page, &p) != QC_OK) return r;
  for (int i = 0; i < qc_page_line_count(p); i++) {
    qc_line_info l;
    qc_page_get_line(p, i, &l);
    r.push_back({l.text, l.font_name, l.baseline_x, l.baseline_y, l.font_size, l.color_rgba, l.reason, l.detail});
  }
  qc_page_free(p);
  return r;
}

struct Picture {
  int w = 0, h = 0;
  std::vector<uint8_t> px;
  int grey(int x, int y) const {
    const uint8_t *p = &px[(size_t(y) * w + x) * 4];
    return (p[0] + p[1] + p[2]) / 3;
  }
};

Picture draw(qc_doc *d, int page, double scale = 2) {
  Picture p;
  double w = 0, h = 0;
  if (qc_page_size(d, page, &w, &h, nullptr) != QC_OK) return p;
  p.w = int(w * scale), p.h = int(h * scale);
  p.px.resize(size_t(p.w) * p.h * 4);
  if (qc_page_render(d, page, scale, p.px.data(), p.w, p.h, p.w * 4) != QC_OK) p.px.clear();
  return p;
}

// Pixels without a counterpart next to them in the other picture.
int strangers(const Picture &a, const Picture &b) {
  if (a.px.empty() || a.w != b.w || a.h != b.h) return 1 << 30;
  int n = 0;
  auto alone = [](const Picture &p, const Picture &q, int x, int y) {
    const int v = p.grey(x, y);
    for (int dy = -1; dy <= 1; dy++)
      for (int dx = -1; dx <= 1; dx++) {
        int u = x + dx, t = y + dy;
        if (u >= 0 && t >= 0 && u < q.w && t < q.h && std::abs(q.grey(u, t) - v) < 90) return false;
      }
    return true;
  };
  for (int y = 0; y < a.h; y++)
    for (int x = 0; x < a.w; x++)
      if (std::abs(a.grey(x, y) - b.grey(x, y)) >= 90) n += alone(a, b, x, y) || alone(b, a, x, y);
  return n;
}

// ---- Showing an edit while it is typed ---------------------------------------------

using Painter = std::function<qc_status(int pageW, int pageH, uint8_t *px, int w, int h, int stride)>;

Picture paint(qc_doc *d, int page, double scale, const Painter &draw) {
  Picture p;
  double w = 0, h = 0;
  qc_page_size(d, page, &w, &h, nullptr);
  p.w = std::max(1, int(w * scale)), p.h = std::max(1, int(h * scale));
  p.px.assign(size_t(p.w) * p.h * 4, 0x55);
  if (draw(p.w, p.h, p.px.data(), p.w, p.h, p.w * 4) != QC_OK) p.px.clear();
  return p;
}

// Pixels with a colour that the other picture doesn't have within a pixel, nor anything between its colours there.
int misplaced(const Picture &a, const Picture &b) {
  if (a.px.empty() || a.w != b.w || a.h != b.h) return 1 << 30;
  auto alone = [](const Picture &p, const Picture &q, int x, int y) {
    for (int c = 0; c < 3; c++) {
      int low = 255, high = 0;
      for (int v = std::max(0, y - 1); v <= std::min(q.h - 1, y + 1); v++)
        for (int u = std::max(0, x - 1); u <= std::min(q.w - 1, x + 1); u++) {
          const int k = q.px[(size_t(v) * q.w + u) * 4 + c];
          low = std::min(low, k), high = std::max(high, k);
        }
      const int k = p.px[(size_t(y) * p.w + x) * 4 + c];
      if (k < low - 40 || k > high + 40) return true;
    }
    return false;
  };
  int n = 0;
  for (int y = 0; y < a.h; y++)
    for (int x = 0; x < a.w; x++)
      if (memcmp(&a.px[(size_t(y) * a.w + x) * 4], &b.px[(size_t(y) * b.w + x) * 4], 3)) n += alone(a, b, x, y) || alone(b, a, x, y);
  return n;
}

// The quick picture of a plan has to look like the checked one, and its places have to be where the ink is.
void checkPreview(const Doc &d, const qc_page *page, int pageIndex, int line, const char *text, const qc_edit_options *eo) {
  qc_plan *plan = nullptr;
  qc_plan_info pi{};
  CHECK(qc_plan_edit(page, line, text, eo, &plan) == QC_OK && qc_plan_get_info(plan, &pi) == QC_OK);
  const std::string before = d.bytes();
  const qc_doc_info was = d.info();
  qc_place place{}, last{};
  const bool placed = pi.letter_count && qc_plan_get_place(plan, 0, &place) == QC_OK;
  CHECK_MSG(placed || !pi.can_apply, "a possible plan without positions");
  for (int i = 0; placed && i < pi.letter_count; i++) {
    CHECK(qc_plan_get_place(plan, i, &place) == QC_OK);
    CHECK(std::isfinite(place.x0 + place.y0 + place.x1 + place.y1) && std::hypot(place.up_x, place.up_y) > 0);
    // Letters follow each other along the line, clockwise from up. Kerning can take a little back.
    const double em = std::hypot(place.up_x, place.up_y);
    auto along = [&](double x, double y) { return (place.up_x * y - place.up_y * x) / em; };
    CHECK(along(place.x1 - place.x0, place.y1 - place.y0) >= 0);
    if (i) CHECK(along(place.x0 - last.x0, place.y0 - last.y0) > -0.5 * em);
    last = place;
  }
  const double scale = 3;
  const Picture without = paint(d.d, pageIndex, scale, [&](int W, int H, uint8_t *px, int w, int h, int s) {
    return qc_page_draw_without_line(page, line, W, H, 0, 0, px, w, h, s);
  });
  Picture quick = without;
  if (placed && !without.px.empty())
    CHECK(qc_plan_draw_letters(plan, quick.w, quick.h, 0, 0, quick.px.data(), quick.w, quick.h, quick.w * 4) == QC_OK);
  const qc_status checked = qc_plan_check(plan);
  CHECK(qc_plan_get_info(plan, &pi) == QC_OK && bool(pi.can_apply) == (checked == QC_OK));
  const Picture exact = paint(d.d, pageIndex, scale, [&](int W, int H, uint8_t *px, int w, int h, int s) {
    return qc_plan_draw(plan, W, H, 0, 0, px, w, h, s);
  });
  CHECK(exact.px.empty() == (checked != QC_OK));
  if (checked == QC_OK) {
    CHECK_MSG(!without.px.empty(), "an editable line has to come off its page");
    const int n = misplaced(quick, exact);
    CHECK_MSG(n <= 8, std::to_string(n) + " pixels of the quick picture are wrong");
    // Nothing may jump when the exact picture replaces it: letters match in place and shade, but for a third of a pixel.
    int ink = 0, off = 0;
    for (size_t i = 0; i < exact.px.size(); i++) ink += std::abs(exact.px[i] - without.px[i]) > 8, off += std::abs(exact.px[i] - quick.px[i]) > 64;
    CHECK_MSG(off <= 60 + ink / 15, std::to_string(off) + " of " + std::to_string(ink) + " values jump");
  }
  CHECK_MSG(d.bytes() == before && d.info().revision == was.revision && d.info().can_undo == was.can_undo, "showing an edit changed the document");
  qc_plan_free(plan);
}

// ---- One edit, with everything that has to hold whatever happens -------------------

struct Options {
  int page = 0, match = -1;
  uint32_t consent = 0;
  qc_anchor anchor = QC_ANCHOR_AUTO;
  const char *password = nullptr;
  std::string want;   // file showing the right result
  std::string reads;  // text expected afterwards, if not the typed one
  int nth = 0;
  double size = 0;
  int color = -1;              // RRGGBB
  bool moves = false;          // the line doesn't keep its left edge
  bool quickUnchecked = false;  // the quick picture can't show patterns
  bool lookUnchecked = false;  // the file's lie can't be detected, only disclosed
};

struct Letter {
  std::string text;
  qc_step step;
  std::string font, detail;
};

struct Outcome {
  qc_status status = QC_ERR_INTERNAL;
  int reason = 0, canApply = 0, needs = 0;
  uint32_t flags = 0;
  std::string message;
  std::vector<Letter> letters;
  std::vector<std::string> candidates;
  std::vector<int> candidateIds, candidateAllowed;
  bool has(qc_step s) const {
    return std::any_of(letters.begin(), letters.end(), [&](const Letter &l) { return l.step == s; });
  }
};

void checkResult(Doc &d, const std::string &before, const std::vector<std::vector<Row>> &old, int line, const std::string &text,
                 const Options &o) {
  const std::string saved = d.bytes();
  Doc again(saved, o.password), was(before, o.password);
  CHECK_MSG(again.status == QC_OK, "the saved file can't be opened");
  if (again.status != QC_OK) return;
  CHECK(again.info().page_count == int(old.size()));
  CHECK(again.info().is_encrypted == was.info().is_encrypted);
  for (int p = 0; p < int(old.size()); p++) {
    std::vector<Row> now = rows(again.d, p);
    for (int i = 0; i < int(old[p].size()); i++) {
      const Row &r = old[p][i];
      const bool edited = p == o.page && i == line;
      const std::string expect = edited ? text : r.text;
      auto at = std::find_if(now.begin(), now.end(), [&](const Row &n) {
        const bool start = std::fabs(n.x - r.x) < 0.02 || (edited && (o.moves || o.anchor > QC_ANCHOR_LEFT));
        return n.text == expect && start && std::fabs(n.y - r.y) < 0.02;
      });
      std::string all;
      for (auto &n : now) all += " [" + n.text + "]";
      CHECK_MSG(at != now.end(), "page " + std::to_string(p) + " should still have [" + expect + "], has" + all);
      if (at == now.end()) continue;
      CHECK_MSG(std::fabs(at->size - (edited && o.size ? o.size : r.size)) < 0.01, "size of " + expect);
      CHECK_MSG(at->color == (edited && o.color >= 0 ? uint32_t(o.color) << 8 | (r.color & 255) : r.color), "colour of " + expect);
      now.erase(at);
    }
    CHECK_MSG(now.empty(), "a line appeared on page " + std::to_string(p));
    if (p != o.page) CHECK_MSG(draw(was.d, p).px == draw(again.d, p).px, "page " + std::to_string(p) + " looks different");
  }
  if (!o.want.empty()) {
    Doc want(read(o.want));
    int n = strangers(draw(again.d, o.page, 4), draw(want.d, o.page, 4));
    CHECK_MSG(n <= 8, std::to_string(n) + " pixels differ from the correctly typeset page: wrong or damaged letters were saved");
  }
  CHECK(qc_doc_undo(d.d) == QC_OK);
  CHECK_MSG(d.bytes() == before, "undo must restore every byte");
  CHECK(qc_doc_redo(d.d) == QC_OK);
  CHECK_MSG(d.bytes() == saved, "redo must restore every byte");
}

Outcome edit(Doc &d, const std::string &from, const std::string &to, Options o = {}) {
  Outcome r;
  const std::string before = d.bytes();
  std::vector<std::vector<Row>> old;
  for (int p = 0; p < d.info().page_count; p++) old.push_back(rows(d.d, p));
  int line = -1, nth = o.nth;
  for (int i = 0; i < int(old[o.page].size()) && line < 0; i++)
    if ((from.empty() || old[o.page][i].text == from) && nth-- == 0) line = i;
  std::string all;
  for (auto &l : old[o.page]) all += " [" + l.text + "]";
  CHECK_MSG(line >= 0, "no line [" + from + "], only" + all);
  if (line < 0) return r;
  r.reason = old[o.page][line].reason;

  qc_page *page = nullptr;
  qc_plan *plan = nullptr;
  CHECK(qc_page_open(d.d, o.page, &page) == QC_OK);
  qc_edit_options eo{};
  eo.anchor = o.anchor, eo.match_font_id = o.match, eo.size = o.size, eo.has_color = o.color >= 0, eo.color = o.color < 0 ? 0 : uint32_t(o.color) << 8;
  CHECK(qc_plan_edit(page, line, to.c_str(), &eo, &plan) == QC_OK);
  if (!plan) {
    qc_page_free(page);
    return r;
  }
  CHECK_MSG(d.bytes() == before, "planning must not change anything");
  qc_plan_info pi;
  CHECK(qc_plan_get_info(plan, &pi) == QC_OK);
  r.canApply = pi.can_apply, r.flags = pi.flags, r.needs = pi.needs_consent, r.message = pi.message;
  for (int i = 0; i < pi.letter_count; i++) {
    qc_letter l;
    qc_plan_get_letter(plan, i, &l);
    r.letters.push_back({l.text, l.step, l.font_name, l.detail});
  }
  for (int i = 0; i < pi.candidate_count; i++) {
    qc_candidate c;
    qc_plan_get_candidate(plan, i, &c);
    r.candidates.push_back(c.font_name);
    r.candidateIds.push_back(c.font_id);
    r.candidateAllowed.push_back(c.allowed);
  }
  CHECK_MSG(o.match >= 0 || !r.has(QC_STEP_MATCHED), "a different font was used without being chosen");
  CHECK_MSG(!(r.has(QC_STEP_MATCHED) || r.has(QC_STEP_COMPLETED)) || pi.flags & QC_FLAG_FONT_CHANGED, "font change isn't flagged");
  CHECK_MSG(r.reason == QC_REASON_NONE || !pi.can_apply, "a line that isn't editable got a plan");
  CHECK_MSG(!pi.can_apply || !r.has(QC_STEP_REFUSED), "a plan with a missing letter can't be possible");

  if (!o.quickUnchecked) checkPreview(d, page, o.page, line, to.c_str(), &eo);
  qc_edit_result er;
  r.status = qc_plan_apply(plan, o.consent, &er);
  CHECK(r.status == er.status);
  CHECK(er.message && *er.message);
  if (er.message) r.message = er.message;
  printf("  [%s] -> [%s]: %s (%d) %s\n", from.c_str(), to.substr(0, 60).c_str(), r.status == QC_OK ? "saved" : "not saved",
         r.status, r.message.c_str());
  CHECK_MSG(pi.can_apply || r.status == QC_ERR_REFUSED || r.status == QC_ERR_PERMISSION, "an impossible plan must be refused");
  if (r.status != QC_OK) {
    CHECK_MSG(d.bytes() == before, "a refused edit changed the document");
    CHECK(!d.info().can_undo);
  } else if (d.bytes() != before) {
    CHECK(er.pixels_outside == 0);
    checkResult(d, before, old, line, o.reads.empty() ? to : o.reads, o);
  }
  qc_plan_free(plan);
  qc_page_free(page);
  return r;
}

enum Expect {
  Done,      // must work, and look like NAME.want.pdf
  NoLetter,  // must be refused while planning, naming the letter
  NotDone,   // any open refusal
  Honest     // may refuse, but what it saves must be right
};

bool available(const std::string &path) {
  if (exists(path)) return true;
  skipped = true;
  printf("  SKIPPED: %s wasn't made\n", path.c_str());
  return false;
}

Outcome fixture(const std::string &name, const std::string &from, const std::string &to, Expect e, int reason = QC_REASON_NONE,
                Options o = {}, std::vector<std::string> fonts = {}) {
  const std::string path = dir + "/" + name;
  if (!available(path + ".pdf")) return {};
  Doc d(read(path + ".pdf"), o.password);
  CHECK(d.status == QC_OK);
  if (d.status != QC_OK) return {};
  for (auto &f : fonts) CHECK(d.font(f) >= 0);
  if (o.want.empty() && !o.lookUnchecked && exists(path + ".want.pdf")) o.want = path + ".want.pdf";
  Outcome r = edit(d, from, to, o);
  if (e == Done) CHECK_MSG(r.status == QC_OK, r.message);
  if (e == NotDone || e == NoLetter) CHECK_MSG(r.status != QC_OK && r.status != QC_ERR_INTERNAL, "this must not be saved");
  if (e == NoLetter) {
    CHECK(r.status == QC_ERR_REFUSED);
    CHECK(r.has(QC_STEP_REFUSED));
  }
  if (e != Honest) CHECK_MSG(r.reason == reason, "reason " + std::to_string(r.reason) + ", expected " + std::to_string(reason));
  return r;
}

bool contains(const std::string &a, const std::string &b) { return a.find(b) != std::string::npos; }

// What another reader extracts; empty when pdftotext isn't installed.
std::string poppler(const std::string &pdf, const std::string &how = "") {
  char name[] = "/tmp/quire-test-XXXXXX";
  int fd = mkstemp(name);
  if (fd < 0) return "";
  FILE *f = fdopen(fd, "wb");
  fwrite(pdf.data(), 1, pdf.size(), f);
  fclose(f);
  std::string out;
  if (FILE *p = popen(("pdftotext -q " + how + " " + std::string(name) + " - 2>/dev/null").c_str(), "r")) {
    char b[4096];
    while (size_t n = fread(b, 1, sizeof b, p)) out.append(b, n);
    pclose(p);
  }
  unlink(name);
  return out;
}

// ---- Subsets with damaged or lying letters ------------------------------------------

const char *const SIDE = "Hand side", *const BRIDE = "Hand bride";

CASE(empty_simple, SIDE, BRIDE, NoLetter)
CASE(empty_cid, SIDE, BRIDE, NoLetter)
CASE(empty_nocode, SIDE, BRIDE, NoLetter)
CASE(box_simple, SIDE, BRIDE, NoLetter)
CASE(box_cid, SIDE, BRIDE, NoLetter)
CASE(box_nocode, SIDE, BRIDE, NoLetter)
CASE(box_probe, SIDE, BRIDE, NoLetter)
CASE(box_shared, SIDE, BRIDE, NoLetter)
CASE(notdef_copy, SIDE, BRIDE, NoLetter)
CASE(notdef_redrawn, SIDE, BRIDE, NoLetter)
CASE(notdef_shifted, SIDE, BRIDE, NoLetter)
CASE(accent_base_simple, "Caf", "Café", NoLetter)
CASE(accent_base_cid, "Caf", "Café", NoLetter)
CASE(accent_mark_simple, "Caf", "Café", NoLetter)
CASE(accent_mark_cid, "Caf", "Café", NoLetter)
CASE(accent_nested, "Caf", "Cafǭ", NoLetter)
CASE(type1_seac, "Caf", "Café", NoLetter)
CASE(blank_used, "Hand side", "Hand sides", NotDone, QC_REASON_NOT_VISIBLE)
CASE(swap_evidence, "Code 7E", "Code 7A", Honest)
CASE(no_tounicode, "", "Code 7A", Honest)
CASE(no_letters, "", "Code 7A", NotDone, QC_REASON_UNKNOWN_LETTERS)

// The file calls B "A" and nothing in it says otherwise.
// Nothing in these files, or outside them, contradicts the wrong table. The edit
// goes through, so the plan has to say that the letter is unconfirmed.
void undetectable(const char *tag, const char *to) {
  Options o;
  o.lookUnchecked = true;
  Outcome r = fixture(std::string("swap_blind_") + tag, "Code 7E", to, Done, 0, o);
  CHECK_MSG(skipped || r.flags & QC_FLAG_UNCONFIRMED, "the doubt isn't disclosed");
}
TEST(swap_blind_AB) { undetectable("AB", "Code 7A"); }
TEST(swap_blind_O0) { undetectable("O0", "Code 7O"); }
TEST(swap_blind_lI) { undetectable("lI", "Code 7l"); }

// The same, but the caller supplied the complete font, which shows the lie.
void swapped(const char *tag, const char *from, const char *to) {
  fixture(std::string("swap_blind_") + tag, from, to, Honest, 0, {}, {"regular"});
}
TEST(swap_known_AB) { swapped("AB", "Code 7E", "Code 7A"); }
TEST(swap_known_O0) { swapped("O0", "Code 7E", "Code 7O"); }
TEST(swap_known_lI) { swapped("lI", "Code 7E", "Code 7l"); }
TEST(swap_known_cC) { swapped("cC", "Hand 7E", "Hand 7c"); }
TEST(swap_known_bd) { swapped("bd", "Size 7E", "Size 7b"); }
TEST(swap_known_dot) { swapped("dot", "Code 7E", "Code 7."); }
TEST(swap_known_sign) { swapped("sign", "Code 7E", "Code 7+"); }

CASE(small_caps, "Bet", "Bat", Honest)
CASE(widths_wrong, OLD, NEW, Done)
CASE(widths_zero, OLD, NEW, Done)
CASE(cidtogid, OLD, NEW, Done)
TEST(cidtogid_short) {
  fixture("cidtogid_short", OLD, OLD + read(dir + "/cidtogid_short.txt"), NoLetter);
}
CASE(differences_lie, "", "Code 7A", Honest)
CASE(cff_custom, OLD, NEW, Done)
CASE(cff_cid, OLD, NEW, Done)
CASE(type1, OLD, NEW, Done)

// ---- Fonts from the caller --------------------------------------------------------------

const char *const HAM = "Hamburg fest", *const QAM = "Qamburg fest";

Outcome withFonts(const std::string &file, std::vector<std::string> fonts, Expect e, int match = -1) {
  Options o;
  o.match = match;
  return fixture(file, HAM, QAM, e, QC_REASON_NONE, o, fonts);
}

TEST(font_none) { withFonts("missing_q", {}, NoLetter); }
TEST(font_completed) {
  Outcome r = withFonts("missing_q", {"bold", "serif", "regular"}, Done);
  CHECK(!r.letters.empty() && r.letters[0].step == QC_STEP_COMPLETED);
  CHECK(r.flags & QC_FLAG_FONT_CHANGED);
}
TEST(font_same_name_other_outlines) { withFonts("missing_q", {"fake_name"}, NoLetter); }
TEST(font_same_outlines_other_widths) { withFonts("missing_q", {"wide"}, NoLetter); }
TEST(font_other) { withFonts("missing_q", {"bold", "black", "serif", "sans", "nimbus"}, NoLetter); }
TEST(font_wanted_letter_is_another_letter) { withFonts("missing_q", {"q_is_x"}, NoLetter); }
// A supplied font that is genuine except for the one missing letter can't be told
// apart from the real one. The change of font has to be reported all the same.
TEST(font_wanted_letter_is_foreign) {
  Options o;
  o.lookUnchecked = true;
  Outcome r = fixture("missing_q", HAM, QAM, Done, 0, o, {"q_is_alien"});
  CHECK(skipped || (r.has(QC_STEP_COMPLETED) && r.flags & QC_FLAG_FONT_CHANGED));
}
TEST(font_wanted_letter_is_foreign_with_reference) { withFonts("missing_q", {"q_is_alien", "sans"}, NoLetter); }
TEST(font_matched_only_when_chosen) {
  Doc d(read(dir + "/missing_q.pdf"));
  d.font("black");
  int bold = d.font("bold");
  Options o;
  o.match = bold;
  Outcome r = edit(d, HAM, QAM, o);
  CHECK_MSG(r.status == QC_OK, r.message);
  CHECK(!r.letters.empty() && r.letters[0].step == QC_STEP_MATCHED && contains(r.letters[0].font, "Bold"));
  CHECK(r.flags & QC_FLAG_FONT_CHANGED);
}
TEST(font_match_id_out_of_range) {
  for (int id : {1, 99, 2147483647, -5}) {
    Doc d(read(dir + "/missing_q.pdf"));
    d.font("bold");
    Options o;
    o.match = id;
    CHECK(edit(d, HAM, QAM, o).status == QC_ERR_REFUSED);
  }
}
TEST(font_ranking) {
  Doc d(read(dir + "/missing_q.pdf"));
  int serif = d.font("serif"), locked = d.font("fs_restricted"), black = d.font("black"), wide = d.font("wide");
  Outcome r = edit(d, HAM, QAM);
  CHECK(r.status == QC_ERR_REFUSED);
  CHECK((r.candidateIds == std::vector<int>{wide, black, serif, locked}));
  CHECK(!r.candidateAllowed.empty() && !r.candidateAllowed.back());
}
TEST(font_licence_supplied) {
  for (const char *n : {"fs_restricted", "fs_preview", "fs_bitmap"}) withFonts("missing_q", {n}, NoLetter);
  for (const char *n : {"fs_editable", "fs_nosubset"}) CHECK(withFonts("missing_q", {n}, Done).has(QC_STEP_COMPLETED));
}
TEST(font_licence_supplied_chosen) {
  for (const char *n : {"fs_restricted", "fs_preview", "fs_bitmap"}) withFonts("missing_q", {n}, NoLetter, 0);
}
TEST(font_no_subsetting_embeds_all) {
  Doc d(read(dir + "/missing_q.pdf"));
  d.font("fs_nosubset");
  size_t before = d.bytes().size();
  CHECK(edit(d, HAM, QAM).status == QC_OK);
  CHECK_MSG(d.bytes().size() > before + 200000, "only a part of the font was embedded");
}
TEST(font_licence_embedded) {
  for (const char *n : {"restricted", "preview", "bitmap"}) {
    Outcome r = withFonts(std::string("licence_") + n, {}, NoLetter);
    CHECK(r.flags & QC_FLAG_FONT_RESTRICTED);
  }
  for (const char *n : {"editable", "nosubset"}) withFonts(std::string("licence_") + n, {}, Done);
}
TEST(font_licence_embedded_completed) {
  for (const char *n : {"restricted", "preview", "bitmap", "editable", "nosubset"})
    withFonts(std::string("embedded_") + n, {"regular"}, Done);
}
TEST(font_unreadable) {
  Doc d(read(dir + "/plain.pdf"));
  const uint8_t junk[] = "not a font";
  CHECK(qc_doc_add_font(d.d, junk, sizeof junk, 0) == -1);
  std::string f = read(dir + "/font_regular.ttf");
  CHECK(qc_doc_add_font(d.d, reinterpret_cast<const uint8_t *>(f.data()), f.size(), 7) == -1);
  CHECK(qc_doc_add_font(d.d, reinterpret_cast<const uint8_t *>(f.data()), 300, 0) == -1);
  CHECK(qc_doc_add_font(d.d, nullptr, 5, 0) == -1);
  CHECK(qc_doc_add_font(nullptr, junk, sizeof junk, 0) == -1);
}

// ---- Structure ------------------------------------------------------------------------------

CASE(plain, OLD, NEW, Done)
CASE(split_ops, OLD, NEW, Done)
CASE(letter_td, OLD, NEW, Done)
CASE(kerned, OLD, NEW, Done)
CASE(quote, OLD, NEW, Done)
CASE(dquote, OLD, NEW, Done)
CASE(state, OLD, NEW, Done)
CASE(continues, OLD, NEW, Done)
CASE(q_unbalanced, OLD, NEW, Done)
CASE(color, OLD, NEW, Done)
CASE(rotated, OLD, NEW, Done)
CASE(mirrored, OLD, NEW, NotDone, QC_REASON_UNSUPPORTED_CONTENT)
CASE(negative_size, OLD, NEW, Done)
CASE(rotate90, OLD, NEW, Done)
CASE(rotate180, OLD, NEW, Done)
CASE(rotate270, OLD, NEW, Done)
CASE(stroke, OLD, NEW, Honest)
CASE(fill_stroke, OLD, NEW, Honest)
CASE(shared_contents, OLD, NEW, Done)
CASE(split_streams, OLD, NEW, Done)
CASE(inline_image, OLD, NEW, Done)
CASE(inline_fake, OLD, NEW, Honest)
CASE(form, OLD, NEW, Done)
CASE(form_nested, OLD, NEW, Done)
CASE(form_twice, OLD, NEW, Done)
CASE(form_two_pages, OLD, NEW, Done)
CASE(form_cyclic, OLD, NEW, Honest)
CASE(gs_font, OLD, NEW, NotDone, QC_REASON_READERS_DISAGREE)  // PDFium ignores this way to set a font
CASE(inherited, OLD, NEW, Done)
CASE(zero_size, "First line stays", "First line stays put", Done)
CASE(invisible, OLD, NEW, NotDone, QC_REASON_INVISIBLE_TEXT)
CASE(clip_text, OLD, NEW, NotDone, QC_REASON_CLIPPING_TEXT)
CASE(type3, "ABBA", "ABAB", NotDone, QC_REASON_TYPE3_FONT)
CASE(hebrew, "", "Latin", NotDone, QC_REASON_COMPLEX_SCRIPT)
CASE(indic, "", "Latin", NotDone, QC_REASON_COMPLEX_SCRIPT)
CASE(fake_bold, OLD, NEW, NotDone, QC_REASON_DRAWN_TWICE)
CASE(layer_off, OLD, NEW, NotDone, QC_REASON_HIDDEN_LAYER)
CASE(layer_all_on, OLD, NEW, NotDone, QC_REASON_HIDDEN_LAYER)
CASE(covered, OLD, NEW, NotDone, QC_REASON_NOT_VISIBLE)
CASE(white, OLD, NEW, NotDone, QC_REASON_NOT_VISIBLE)
CASE(clipped, "Invoice", "Invoice total", NotDone)
CASE(object_streams, OLD, NEW, Done)
CASE(bad_xref, OLD, NEW, Done)
CASE(tree_same_page_twice, OLD, NEW, Honest)
CASE(tree_no_type, OLD, NEW, Honest)
CASE(tree_no_mediabox, OLD, NEW, Honest)
CASE(not_embedded, OLD, NEW, Done)

TEST(vertical) {
  Doc d(read(dir + "/vertical.pdf"));
  auto all = rows(d.d, 0);
  CHECK(!all.empty() && all[0].reason == QC_REASON_VERTICAL_TEXT);
  for (auto &r : all) CHECK_MSG(r.reason != QC_REASON_NONE, r.text);
  edit(d, "", "A");
}
TEST(shadow_copy_goes_stale) {
  for (int nth : {0, 1}) {
    Doc d(read(dir + "/shadow.pdf"));
    Options o;
    o.nth = nth;
    Outcome r = edit(d, OLD, NEW, o);
    CHECK_MSG(r.status != QC_OK, "one of two overprinted copies was changed; the other still shows the old text");
  }
}
TEST(not_embedded_is_flagged) { CHECK(fixture("not_embedded", OLD, NEW, Done).flags & QC_FLAG_NOT_EMBEDDED); }
TEST(covered_right) {
  Options o;
  // Consent is only asked for what would work.
  CHECK(fixture("covered_right", "Invoice", OLD, NotDone, 0, o).status == QC_ERR_REFUSED);
  o.consent = QC_ALLOW_COLLISION;
  CHECK(fixture("covered_right", "Invoice", OLD, NotDone, 0, o).status == QC_ERR_REFUSED);
}
// A draft doesn't try it out, but nothing gets past the check.
TEST(covered_right_draft) {
  for (bool check : {true, false}) {
    Doc d(read(dir + "/covered_right.pdf"));
    const std::string before = d.bytes();
    qc_page *page = nullptr;
    CHECK(qc_page_open(d.d, 0, &page) == QC_OK);
    int line = -1;
    for (int i = 0; i < qc_page_line_count(page); i++) {
      qc_line_info l;
      qc_page_get_line(page, i, &l);
      if (std::string(l.text) == "Invoice") line = i;
    }
    CHECK(line >= 0);
    qc_edit_options eo{};
    eo.match_font_id = -1;
    eo.is_draft = 1;
    qc_plan *plan = nullptr;
    CHECK(qc_plan_edit(page, line, OLD.c_str(), &eo, &plan) == QC_OK);
    qc_plan_info info;
    qc_plan_get_info(plan, &info);
    CHECK(info.can_apply && info.needs_consent & QC_ALLOW_COLLISION);
    if (check) {
      CHECK(qc_plan_check(plan) != QC_OK);
      qc_plan_get_info(plan, &info);
      CHECK(!info.can_apply && *info.message);
    }
    qc_edit_result r;
    CHECK(qc_plan_apply(plan, QC_ALLOW_COLLISION, &r) != QC_OK);
    CHECK(d.bytes() == before);
    qc_plan_free(plan);
    qc_page_free(page);
  }
}
// Letters that only move must not disappear either.
TEST(moved_under_cover) {
  Options o;
  o.consent = QC_ALLOW_COLLISION;
  CHECK(fixture("covered_right", "Invoice", "tota Invoice", NotDone, 0, o).status == QC_ERR_REFUSED);
}
// Raised and lowered letters belong to the line and move with it.
CASE(logo, "Use LATEX now", "I use LATEX now", Done)
CASE(subscripts, "Use a1 and b2 now", "Use a1 b2 now", Done)
CASE(long_subscripts, "Now An120x Bnov12x", "Go An120x Bnov12x", Done)
CASE(loose_accent, "Universit`a now", "I Universit`a now", Done)
TEST(accent_cant_be_split) { CHECK(fixture("loose_accent", "Universit`a now", "Universit`e now", NotDone).status == QC_ERR_REFUSED); }
// A smaller word on the same baseline isn't a superscript: new text takes its size.
CASE(two_sizes, "Auto for each one", "Auto for all one", Done)
TEST(centred) {
  Options o;
  o.moves = true;
  fixture("centred", "Invoice total", "Invoice", Done, 0, o);
}
CASE(dagger, "Invoice1", "Invoice1 sum", Done)
TEST(pushed_off_its_background) {
  // The box ends right after the colon, which would end up white on white paper.
  for (const char *t : {"Call Number:", "Call a Number:"}) {
    Options o;
    o.consent = QC_ALLOW_COLLISION;
    Outcome r = fixture("white_on_box", "Number:", t, NotDone, 0, o);
    CHECK(skipped || r.status == QC_ERR_REFUSED);
  }
}
TEST(moved_under_clip) { CHECK(fixture("clipped", "Invoice", "tota Invoice", NotDone).status == QC_ERR_REFUSED); }
TEST(neighbour) {
  Options o;
  Outcome r = fixture("neighbour", OLD, OLD + " and more", NotDone, 0, o);
  CHECK(r.status == QC_ERR_NEEDS_CONSENT && r.needs == QC_ALLOW_COLLISION);
  o.consent = QC_ALLOW_BREAK_SIGNATURE;
  CHECK(fixture("neighbour", OLD, OLD + " and more", NotDone, 0, o).status == QC_ERR_NEEDS_CONSENT);
}
TEST(narrow_page) {
  Options o;
  Outcome r = fixture("narrow_page", "Invoice", "Invoice number 12345", NotDone, 0, o);
  CHECK(r.status == QC_ERR_REFUSED && !r.canApply && r.flags & QC_FLAG_OFF_PAGE);
}
TEST(anchor_of_an_indented_paragraph) {
  Doc d(read(dir + "/justified.pdf"));
  qc_page *page = nullptr;
  qc_plan *plan = nullptr;
  CHECK(qc_page_open(d.d, 0, &page) == QC_OK && qc_plan_edit(page, 0, "Invoice", nullptr, &plan) == QC_OK);
  qc_plan_info i{};
  CHECK(qc_plan_get_info(plan, &i) == QC_OK && i.can_apply && i.anchor == QC_ANCHOR_LEFT);
  qc_plan_free(plan);
  qc_page_free(page);
}
TEST(cells_with_a_rule_between) {
  Doc d(read(dir + "/cells.pdf"));
  auto r = rows(d.d, 0);
  CHECK(r.size() == 2 && r[0].text == "2439" && r[1].text == "b");
}
TEST(anchor_right_and_center) {
  for (qc_anchor a : {QC_ANCHOR_RIGHT, QC_ANCHOR_CENTER}) {
    Doc d(read(dir + "/narrow_page.pdf"));
    Options o;
    o.anchor = a;
    Outcome r = edit(d, "Invoice", "Voice", o);
    CHECK_MSG(r.status == QC_OK, r.message);
  }
}
TEST(signed_needs_consent) {
  Options o;
  Outcome r = fixture("signed", OLD, NEW, NotDone, 0, o);
  CHECK(r.status == QC_ERR_NEEDS_CONSENT && r.needs == QC_ALLOW_BREAK_SIGNATURE && r.flags & QC_FLAG_SIGNED);
  o.consent = QC_ALLOW_BREAK_SIGNATURE;
  fixture("signed", OLD, NEW, Done, 0, o);
}
TEST(encrypted) {
  for (const char *n : {"enc_rc4", "enc_aes128", "enc_aes256"}) {
    const std::string path = dir + "/" + n + ".pdf";
    if (!available(path)) return;
    CHECK(Doc(read(path)).status == QC_ERR_PASSWORD);
    CHECK(Doc(read(path), "wrong").status == QC_ERR_PASSWORD);
    for (const char *pw : {"user", "owner"}) {
      Options o;
      o.password = pw;
      o.want = dir + "/plain.want.pdf";
      fixture(n, OLD, NEW, Done, 0, o);
      Doc d(read(path), pw);
      edit(d, OLD, NEW, o);
      CHECK_MSG(Doc(d.bytes()).status == QC_ERR_PASSWORD, "the saved file lost its password");
      CHECK_MSG(Doc(d.bytes(), "user").status == QC_OK, "the user password stopped working");
      CHECK_MSG(Doc(d.bytes(), "owner").status == QC_OK, "the owner password stopped working");
    }
  }
}
TEST(encrypted_no_changes_allowed) {
  if (!available(dir + "/enc_locked.pdf")) return;
  fixture("enc_locked", OLD, NEW, NotDone, QC_REASON_NO_PERMISSION);
  Options o;
  o.password = "owner";
  o.want = dir + "/plain.want.pdf";
  fixture("enc_locked", OLD, NEW, Done, 0, o);
}
TEST(opens_or_fails_cleanly) {
  for (const char *n : {"tree_wrong_count", "tree_loop", "no_trailer", "empty_page"}) {
    Doc d(read(dir + "/" + n + ".pdf"));
    printf("  %s: %d\n", n, d.status);
    CHECK(d.status == QC_OK || (d.status == QC_ERR_FILE && !d.d));
    if (d.status != QC_OK) continue;
    for (auto &r : rows(d.d, 0))
      if (r.reason == QC_REASON_NONE) edit(d, r.text, r.text + "s");
  }
  Doc e(read(dir + "/empty_page.pdf"));
  qc_page *p = nullptr;
  CHECK(qc_page_open(e.d, 0, &p) == QC_OK && qc_page_line_count(p) == 0 && qc_page_get_kind(p) == QC_PAGE_EMPTY);
  qc_page_free(p);
}
// A few bytes of nonsense may not freeze the program or bring it down.
TEST(huge_after) {
  alarm(20);
  fixture("huge_after", OLD, NEW, Honest);
}
TEST(huge_numbers) {
  alarm(20);
  Doc d(read(dir + "/huge_numbers.pdf"));
  if (d.d) rows(d.d, 0);
}
TEST(huge_font) {
  alarm(20);
  Doc d(read(dir + "/huge_font.pdf"));
  if (d.d) rows(d.d, 0);
}
TEST(bad_font_stream) {
  Doc d(read(dir + "/bad_font_stream.pdf"));
  CHECK(d.status == QC_OK);
  for (auto &r : rows(d.d, 0)) CHECK_MSG(r.reason != QC_REASON_NONE, r.text);
}
// The same edits at sixty places: a correct result may not be refused by accident.
TEST(positions) {
  alarm(500);
  Doc d(read(dir + "/positions.pdf"));
  int wrong = 0;
  for (int i = 0; i < 60; i++)
    for (const char *to : {"Invoice sum 3457", "Invoice till 12.50"}) {
      Options o;
      o.nth = i;
      o.consent = QC_ALLOW_COLLISION;
      o.anchor = QC_ANCHOR_LEFT;
      wrong += edit(d, OLD, to, o).status != QC_OK;
      if (d.info().can_undo) qc_doc_undo(d.d);
    }
  CHECK_MSG(wrong == 0, std::to_string(wrong) + " of 120 correct edits were refused");
}
TEST(view_coordinates_round_trip) {
  for (const char *n : {"plain", "rotate90", "rotate180", "rotate270"}) {
    Doc d(read(dir + "/" + n + ".pdf"));
    double w, h, vx, vy, x, y;
    int rot;
    CHECK(qc_page_size(d.d, 0, &w, &h, &rot) == QC_OK);
    CHECK(qc_page_to_view(d.d, 0, 100, 610, &vx, &vy) == QC_OK && qc_view_to_page(d.d, 0, vx, vy, &x, &y) == QC_OK);
    CHECK(std::fabs(x - 100) < 1e-6 && std::fabs(y - 610) < 1e-6);
    // Ink of the line has to be where the coordinates say.
    Picture p = draw(d.d, 0);
    int ink = 0;
    for (double px = 72; px < 220; px += 0.5)
      for (double py = 598; py < 620; py += 0.5) {
        qc_page_to_view(d.d, 0, px, py, &vx, &vy);
        int ix = int(vx * 2), iy = int(vy * 2);
        CHECK_MSG(ix >= 0 && iy >= 0 && ix < p.w && iy < p.h, n);
        ink += p.grey(std::clamp(ix, 0, p.w - 1), std::clamp(iy, 0, p.h - 1)) < 128;
      }
    CHECK_MSG(ink > 300, std::string(n) + " " + std::to_string(ink));
  }
}

// ---- Files that are written differently from what qpdf prefers ------------------------------

CASE(metadata_flate, OLD, NEW, Done)
CASE(metadata_hex, OLD, NEW, Done)
CASE(empty_stream, OLD, NEW, Done)
TEST(metadata_encrypted) {
  Options o;
  o.password = "user";
  o.want = dir + "/metadata_flate.want.pdf";
  for (const char *n : {"enc_metadata", "enc_metadata_clear"}) fixture(n, OLD, NEW, Done, 0, o);
}
TEST(password_with_trailing_data) {
  for (const char *n : {"enc_rc4_tail", "enc_aes128_tail", "enc_aes256_tail"}) {
    const std::string path = dir + "/" + n + ".pdf";
    if (!available(path)) return;
    const std::string b = read(path);
    for (const char *wrong : {(const char *)nullptr, "", "nonsense"})
      CHECK_MSG(Doc(b, wrong).status == QC_ERR_PASSWORD, n);
    for (const char *right : {"user", "owner"}) CHECK_MSG(Doc(b, right).status == QC_OK, n);
  }
}

// ---- Replacement text -----------------------------------------------------------------------

TEST(alt_inline) {
  Doc d(read(dir + "/alt_inline.pdf"));
  Options o;
  o.want = dir + "/alt_inline.want.pdf";
  Outcome r = edit(d, OLD, NEW, o);
  if (r.status != QC_OK) return;
  std::string t = poppler(d.bytes());
  if (!t.empty()) CHECK_MSG(contains(t, NEW) && !contains(t, OLD), t);
}
// Whatever is done to the letters, the text other readers extract may not lose words.
void altKeeps(const char *file, const std::string &from, const std::string &to, const std::string &keeps) {
  Doc d(read(dir + "/" + file));
  Outcome r = edit(d, from, to);
  if (r.status != QC_OK) return;
  std::string t = poppler(d.bytes());
  if (!t.empty()) CHECK_MSG(contains(t, keeps), "[" + keeps + "] was lost; other readers now extract: " + t);
}
const std::string EXAM = "The quick brown fox jumps over the lazy dog and shows an exam-",
                  PLE = "ple of more words than anyone needs for a simple test like this";
TEST(alt_hyphen_first_line) { altKeeps("alt_hyphen.pdf", EXAM, EXAM + "s", "example"); }
TEST(alt_hyphen_inside) { altKeeps("alt_hyphen.pdf", EXAM, EXAM.substr(0, EXAM.size() - 5) + "hexam-", "example"); }
TEST(alt_hyphen_second_line) { altKeeps("alt_hyphen.pdf", PLE, "a" + PLE, "example"); }
TEST(alt_other_word) {
  const std::string pay = "Please pay the whole amount of this long invoice in ";
  altKeeps("alt_other.pdf", pay + "GBP", pay + "GBPs", "sterling");
  altKeeps("alt_other.pdf", pay + "GBP", pay + "EUR", "EUR");
}
TEST(alt_property) { altKeeps("alt_property.pdf", OLD, NEW, NEW); }
TEST(alt_struct) {
  Doc d(read(dir + "/alt_struct.pdf"));
  Outcome r = edit(d, OLD, NEW);
  if (r.status == QC_OK) CHECK(contains(d.bytes(), "(" + NEW + ")") && !contains(d.bytes(), "(" + OLD + ")"));
}
TEST(alt_struct_without_parent_tree) {
  Doc d(read(dir + "/alt_struct_orphan.pdf"));
  Outcome r = edit(d, OLD, NEW);
  if (r.status == QC_OK) CHECK_MSG(!contains(d.bytes(), "/ActualText (" + OLD + ")"), "the old text stays in the structure tree");
}

// ---- What people type ------------------------------------------------------------------------

Outcome typed(const std::string &to, Expect e, const std::string &reads = "") {
  Doc d(read(dir + "/plain.pdf"));
  Options o;
  o.reads = reads;
  Outcome r = edit(d, OLD, to, o);
  if (e == Done) CHECK_MSG(r.status == QC_OK, r.message);
  if (e == NotDone) CHECK_MSG(r.status == QC_ERR_REFUSED, r.message);
  return r;
}

TEST(type_empty) {
  typed("", NotDone);
  typed("   ", NotDone);
}
TEST(type_unchanged) {
  for (const std::string &t : {OLD, OLD + "  ", "  " + OLD}) {
    Doc d(read(dir + "/plain.pdf"));
    const std::string before = d.bytes();
    Outcome r = edit(d, OLD, t);
    CHECK(r.status == QC_OK && !d.info().can_undo && d.bytes() == before);
  }
}
TEST(type_line_breaks) {
  for (const char *t : {"a\nb", "a\r\nb", "a\u2028b", "a\u2029b", "a\vb", "a\fb", "a\u0085b"}) typed(t, NotDone);
}
TEST(type_emoji) {
  typed("Invoice 😀", NotDone);
  typed("Invoice 👩\u200D💻", NotDone);
}
TEST(type_combining) {
  typed("Cafe\u0301 total 120", Done, "Café total 120");
  typed("x\u0301 total", NotDone);
  typed("\u0301Invoice", NotDone);
}
TEST(type_spaces) {
  typed("Invoice\u00A0total 3", Done, "Invoice total 3");
  typed("Invoice\ttotal 3", Done, "Invoice total 3");
  typed("  Invoice total 3  ", Done, "Invoice total 3");
  typed("Invoice\u2003total 3", Honest);
  typed("Invoice\u200Btotal", NotDone);
  typed("Invoice\u00ADtotal", Honest);
}
TEST(type_double_space) { typed("Invoice  total 3", Honest); }
TEST(type_rtl) {
  typed("שלום", NotDone);
  typed("Invoice \u202Etotal", NotDone);
}
TEST(type_unknown) {
  typed("Invoice \uFFFD", NotDone);
  typed("Invoice \uFEFF", NotDone);
  typed("Invoice \uE000", NotDone);
}
TEST(type_lookalikes) {
  typed("Invoice t\u043Etal", NotDone);  // Cyrillic
  typed("Invoice \u2126", NotDone);
  typed("\uFB01nal", NotDone);
}
TEST(type_invalid_utf8) {
  for (const char *t : {"\xFF", "a\xC3", "\xC0\x80", "\xED\xA0\x80", "\xF4\x90\x80\x80", "\xE2\x82"}) typed(t, NotDone);
}
TEST(type_5000_letters) {
  std::string t;
  while (t.size() < 5000) t += "Invoice total 120 ";
  t.back() = 'x';
  Doc d(read(dir + "/plain.pdf"));
  Options o;
  CHECK(edit(d, OLD, t, o).status == QC_ERR_REFUSED);
}

// ---- Size and colour -----------------------------------------------------------------------

constexpr int BLUE = 0x1A80E6;

Outcome styled(const std::string &file, const std::string &text, const std::string &to, double size, int color, Expect e,
               Options o = {}, std::vector<std::string> fonts = {}) {
  o.size = size, o.color = color;
  return fixture(file, text, to, e, QC_REASON_NONE, o, fonts);
}
void both(const std::string &file, const std::string &text = OLD) { styled(file, text, text, 30, BLUE, Done); }

TEST(size_with_text) { styled("size", OLD, NEW, 30, BLUE, Done); }
TEST(size_only) {
  styled("size_only", OLD, OLD, 30, -1, Done);
  styled("size_small", OLD, OLD, 9, -1, Done);
}
TEST(color_only) { styled("color_only", OLD, OLD, 0, BLUE, Done); }
TEST(size_columns) { styled("size_columns", OLD, OLD, 28, BLUE, Done); }
TEST(size_state) { both("size_state"); }
TEST(size_scripts) { both("size_scripts", "Use a1 and b2 now"); }
TEST(size_rise) { both("size_rise", "Use a12 now"); }
TEST(size_slanted) { styled("size_slanted", "Use a 12 now", "Use a 12 now", 30 * std::hypot(1, 0.3), BLUE, Done); }
TEST(size_mixed) { both("size_mixed", "Auto for all"); }
TEST(size_rotated) { both("size_rotated"); }
TEST(size_negative) { both("size_negative"); }
TEST(size_quote) { both("size_quote"); }
TEST(color_restored) {
  for (const char *n : {"gray", "rgb", "cmyk", "cal", "spot", "indexed", "initial", "implied", "half", "form", "form_same"})
    styled(std::string("color_") + n, OLD, OLD, 0, BLUE, Done);
}
// What couldn't be put back is refused before anything is written. The size doesn't touch the colour.
TEST(color_refused) {
  for (const char *n : {"color_form_lost", "color_form_other", "color_form_default", "color_pattern", "color_tile"}) {
    Outcome r = styled(n, OLD, OLD, 0, BLUE, NotDone);
    CHECK_MSG(skipped || (r.status == QC_ERR_REFUSED && !r.canApply && contains(r.message, "colour")), r.message);
    Options o;
    o.consent = QC_ALLOW_COLLISION;
    o.quickUnchecked = contains(n, "pattern") || contains(n, "tile") || contains(n, "lost");
    styled(n, OLD, OLD, 20, -1, o.quickUnchecked ? Honest : Done, o);
  }
  for (const char *n : {"stroke", "fill_stroke"}) {
    CHECK(styled(n, OLD, OLD, 0, BLUE, NotDone).status == QC_ERR_REFUSED);
    CHECK(styled(n, OLD, OLD, 20, -1, NotDone).status == QC_ERR_REFUSED);
  }
}
// Every kind of file that letters can be changed in, without the picture of a correct result.
TEST(size_everywhere) {
  alarm(500);
  for (const char *n : {"plain", "widths_wrong", "cidtogid", "cff_custom", "cff_cid", "type1", "split_ops", "letter_td", "kerned", "quote", "dquote", "state",
                        "continues", "q_unbalanced", "color", "rotated", "negative_size", "rotate90", "rotate180", "rotate270", "shared_contents",
                        "split_streams", "inline_image", "form", "form_nested", "form_twice", "form_two_pages", "inherited", "object_streams", "bad_xref",
                        "not_embedded", "alt_struct"}) {
    for (double size : {7.3, 0.0, 26.5})
      for (int color : {-1, 0xC00000})
        for (const std::string &to : {OLD, NEW}) {
          if (!size && color < 0) continue;
          Options o;
          o.lookUnchecked = true;  // NAME.want.pdf shows the old size
          o.consent = QC_ALLOW_COLLISION;
          if (styled(n, OLD, to, size, color, Done, o).status != QC_OK) printf("  in %s, %g %X\n", n, size, unsigned(color));
        }
  }
}
TEST(size_anchors) {
  for (qc_anchor a : {QC_ANCHOR_LEFT, QC_ANCHOR_CENTER, QC_ANCHOR_RIGHT}) {
    Doc d(read(dir + "/rotate90.pdf"));
    auto line = [&] {
      std::pair<double, double> r{NAN, 0};
      qc_page *p = nullptr;
      qc_page_open(d.d, 0, &p);
      for (int i = 0; i < qc_page_line_count(p); i++) {
        qc_line_info l;
        qc_page_get_line(p, i, &l);
        if (OLD == l.text) r = {l.quad[0], l.quad[2]};
      }
      qc_page_free(p);
      return r;
    };
    const auto was = line();
    Options o;
    o.anchor = a, o.size = 18;
    CHECK(edit(d, OLD, OLD, o).status == QC_OK);
    const auto is = line();
    const double share = a == QC_ANCHOR_LEFT ? 0 : a == QC_ANCHOR_RIGHT ? 1 : 0.5;
    CHECK_MSG(std::fabs((was.first + (was.second - was.first) * share) - (is.first + (is.second - is.first) * share)) < 0.02, std::to_string(share));
    CHECK(std::fabs((is.second - is.first) - 0.75 * (was.second - was.first)) < 0.02);
  }
}
TEST(size_with_other_fonts) {
  Options o;
  o.lookUnchecked = true;
  for (int match : {-1, 0}) {
    o.match = match;
    Outcome r = styled("missing_q", HAM, QAM, 31, BLUE, Done, o, {match < 0 ? "regular" : "bold"});
    CHECK(r.has(match < 0 ? QC_STEP_COMPLETED : QC_STEP_MATCHED));
  }
  o.match = -1;
  CHECK(styled("licence_editable", HAM, QAM, 31, BLUE, Done, o).has(QC_STEP_ORIGINAL));
  CHECK(styled("missing_q", HAM, QAM, 31, BLUE, NotDone).status == QC_ERR_REFUSED);
  // Letters in the style of another operator.
  for (const char *n : {"logo", "subscripts", "dagger", "two_sizes", "loose_accent"}) {
    const std::string file = n, from = file == "logo" ? "Use LATEX now" : file == "subscripts" ? "Use a1 and b2 now" : file == "dagger" ? "Invoice1"
                                       : file == "two_sizes" ? "Auto for each one" : "Universit`a now",
                      to = file == "logo" ? "I use LATEX now" : file == "subscripts" ? "Use a1 b2 now" : file == "dagger" ? "Invoice1 sum"
                           : file == "two_sizes" ? "Auto for all one" : "I Universit`a now";
    for (const std::string &t : {from, to}) styled(n, from, t, 20, BLUE, Done, o);
  }
}
TEST(size_limits) {
  Doc d(read(dir + "/plain.pdf"));
  const std::string before = d.bytes();
  for (double size : {-1.0, -24.0, 0.5, 0.999, 1001.0, 1e9, 1e300, double(INFINITY), -double(INFINITY), double(NAN), 5e-324}) {
    Options o;
    o.size = size;
    for (const std::string &t : {OLD, NEW}) {
      Outcome r = edit(d, OLD, t, o);
      CHECK_MSG(r.status == QC_ERR_REFUSED && contains(r.message, "between 1 and 1000"), std::to_string(size));
    }
  }
  // As it is already, whatever the last byte says.
  for (double size : {0.0, 24.0})
    for (int color : {-1, 0}) {
      Options o;
      o.size = size, o.color = color;
      Outcome r = edit(d, OLD, OLD, o);
      CHECK(r.status == QC_OK && r.message == "Nothing changed." && !d.info().can_undo);
    }
  qc_page *page = nullptr;
  qc_plan *plan = nullptr;
  qc_plan_info pi{};
  qc_edit_options eo{};
  eo.match_font_id = -1, eo.has_color = 1, eo.color = 0x000000AB;
  CHECK(qc_page_open(d.d, 0, &page) == QC_OK && qc_plan_edit(page, 1, OLD.c_str(), &eo, &plan) == QC_OK);
  CHECK(qc_plan_get_info(plan, &pi) == QC_OK && std::string(pi.message) == "Nothing changed.");
  qc_plan_free(plan);
  eo.has_color = 0, eo.color = 0xFF000000;
  CHECK(qc_plan_edit(page, 1, OLD.c_str(), &eo, &plan) == QC_OK && qc_plan_get_info(plan, &pi) == QC_OK && std::string(pi.message) == "Nothing changed.");
  qc_plan_free(plan);
  qc_page_free(page);
  CHECK(d.bytes() == before);
  // Extreme, but allowed.
  Options o;
  for (double size : {1.0, 2.0, 60.0}) {
    o.size = size;
    o.consent = QC_ALLOW_COLLISION;
    Outcome r = edit(d, OLD, OLD, o);
    CHECK_MSG(r.status == (size < 60 ? QC_OK : r.status), std::to_string(size));
    if (r.status == QC_OK) qc_doc_undo(d.d);
  }
}
TEST(size_consequences) {
  Options o;
  auto plan = [&](const char *file, double size, int color = -1) { return styled(file, OLD, OLD, size, color, Honest); };
  Outcome r = plan("size_crowded", 40);
  CHECK_MSG(r.flags & QC_FLAG_COLLISION && r.status != QC_OK, "taller text runs into its neighbours");
  CHECK_MSG(plan("size_crowded", 21).status == QC_OK, "a little more is fine");
  CHECK_MSG(plan("size_crowded", 12).status == QC_OK, "and so is less");
  r = plan("neighbour", 34);
  CHECK_MSG(r.flags & QC_FLAG_COLLISION && r.status != QC_OK, "wider text runs into the next column");
  CHECK(plan("neighbour", 20).status == QC_OK);
  r = plan("size_low_frame", 40);
  CHECK_MSG(r.status == QC_ERR_REFUSED && !r.canApply && r.flags & QC_FLAG_OFF_PAGE, "cut off at the top");
  r = plan("size_near_top", 40);
  CHECK_MSG(r.status == QC_ERR_REFUSED && !r.canApply && r.flags & QC_FLAG_OFF_PAGE, "over the edge of the page");
  CHECK_MSG(plan("plain", 90).status == QC_ERR_REFUSED, "wider than the page");
  r = plan("size_in_box", 40);
  CHECK_MSG(r.flags & QC_FLAG_COLLISION, "taller than its background");
  CHECK_MSG(!(plan("size_in_box", 26).flags & QC_FLAG_COLLISION), "still on its background");
  r = plan("color_on_blue", 0, BLUE);
  CHECK_MSG(r.status == QC_ERR_VERIFY || r.status == QC_ERR_REFUSED, "the colour of the background");
  CHECK(contains(r.message, "background has the same colour"));
  Doc d(read(dir + "/decoration.pdf"));
  for (bool size : {true, false}) {
    o.size = size ? 11 : 0, o.color = size ? -1 : BLUE;
    CHECK_MSG(edit(d, "Mark number 11", "Mark number 11", o).flags & QC_FLAG_DECORATION, "the underline stays as it is");
    qc_doc_undo(d.d);
  }
}

// ---- API contract -----------------------------------------------------------------------------

struct Plan {
  qc_page *page = nullptr;
  qc_plan *plan = nullptr;
  Plan(qc_doc *d, const std::string &from, const std::string &to) {
    qc_page_open(d, 0, &page);
    for (int i = 0; i < qc_page_line_count(page) && !plan; i++) {
      qc_line_info l;
      qc_page_get_line(page, i, &l);
      if (from == l.text) qc_plan_edit(page, i, to.c_str(), nullptr, &plan);
    }
    CHECK(plan);
  }
  ~Plan() {
    qc_plan_free(plan);
    qc_page_free(page);
  }
  qc_status apply() {
    qc_edit_result r;
    return qc_plan_apply(plan, 0, &r);
  }
};

// Underlines and strike-throughs, filled or stroked, and lines that have nothing to do with the text.
TEST(decoration_is_flagged) {
  Doc d(read(dir + "/decoration.pdf"));
  int marks = 0, rules = 0;
  for (auto &r : rows(d.d, 0)) {
    Plan p(d.d, r.text, r.text.substr(0, 4) + " " + r.text.substr(r.text.size() - 2));
    qc_plan_info i{};
    CHECK(qc_plan_get_info(p.plan, &i) == QC_OK && i.can_apply);
    const bool mark = contains(r.text, "Mark");
    CHECK_MSG(bool(i.flags & QC_FLAG_DECORATION) == mark, r.text);
    (mark ? marks : rules)++;
    Plan same(d.d, r.text, r.text);
    CHECK(qc_plan_get_info(same.plan, &i) == QC_OK && !(i.flags & QC_FLAG_DECORATION));
  }
  CHECK(marks == 14 && rules == 5);
}
TEST(api_stale) {
  Doc d(read(dir + "/plain.pdf"));
  Plan a(d.d, OLD, NEW), b(d.d, "First line stays", "First line");
  CHECK(a.apply() == QC_OK);
  const std::string after = d.bytes();
  CHECK_MSG(a.apply() == QC_ERR_STALE, "the same plan again");
  CHECK_MSG(b.apply() == QC_ERR_STALE, "another plan from before the edit");
  qc_plan *p = nullptr;
  CHECK(qc_plan_edit(a.page, 0, "x", nullptr, &p) == QC_ERR_STALE && !p);
  CHECK(d.bytes() == after);
  CHECK(qc_doc_undo(d.d) == QC_OK);
  CHECK_MSG(a.apply() == QC_ERR_STALE, "undo doesn't revive old plans");
}
TEST(api_history) {
  Doc d(read(dir + "/plain.pdf"));
  std::vector<std::string> states{d.bytes()}, texts{OLD, NEW, "Invoice 1", "Voice 22", "Invoice total 9"};
  CHECK(qc_doc_undo(d.d) != QC_OK && qc_doc_redo(d.d) != QC_OK);
  int revision = d.info().revision;
  for (size_t i = 1; i < texts.size(); i++) {
    CHECK(Plan(d.d, texts[i - 1], texts[i]).apply() == QC_OK);
    states.push_back(d.bytes());
    CHECK(d.info().revision > revision);
    revision = d.info().revision;
  }
  for (size_t i = states.size() - 1; i-- > 0;) CHECK(qc_doc_undo(d.d) == QC_OK && d.bytes() == states[i]);
  CHECK(!d.info().can_undo && d.info().can_redo);
  for (size_t i = 1; i < states.size(); i++) CHECK(qc_doc_redo(d.d) == QC_OK && d.bytes() == states[i]);
  CHECK(qc_doc_undo(d.d) == QC_OK);
  CHECK(Plan(d.d, texts[3], "Other").apply() == QC_OK);
  CHECK(!d.info().can_redo);
}
TEST(api_arguments) {
  Doc d(read(dir + "/plain.pdf"));
  Plan p(d.d, OLD, NEW);
  qc_doc *doc = nullptr;
  qc_page *page = nullptr;
  qc_plan *plan = nullptr;
  qc_line_info li;
  qc_letter le;
  qc_candidate ca;
  qc_plan_info pi;
  qc_edit_result er;
  qc_doc_info di;
  const uint8_t *data;
  size_t size;
  double x, y;
  uint8_t px[64];
  const uint8_t one = 0;
  CHECK(qc_doc_open_bytes(nullptr, 5, nullptr, &doc) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_open_bytes(&one, 0, nullptr, &doc) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_open_bytes(&one, 1, nullptr, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_open_bytes(&one, 1, nullptr, &doc) == QC_ERR_FILE && !doc);
  CHECK(qc_doc_open_file(nullptr, nullptr, &doc) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_open_file("/nonexistent.pdf", nullptr, &doc) == QC_ERR_FILE);
  CHECK(qc_doc_open_file("/tmp", nullptr, &doc) == QC_ERR_FILE);
  CHECK(qc_doc_get_info(nullptr, &di) == QC_ERR_ARGUMENT && qc_doc_get_info(d.d, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_last_error(nullptr) && qc_doc_last_error(d.d));
  for (int n : {-1, 1, 2147483647, -2147483647}) {
    CHECK(qc_page_open(d.d, n, &page) == QC_ERR_ARGUMENT && !page);
    CHECK(qc_page_size(d.d, n, &x, &y, nullptr) == QC_ERR_ARGUMENT);
    CHECK(qc_page_render(d.d, n, 1, px, 4, 4, 16) == QC_ERR_ARGUMENT);
    CHECK(qc_page_to_view(d.d, n, 0, 0, &x, &y) == QC_ERR_ARGUMENT);
    CHECK(qc_view_to_page(d.d, n, 0, 0, &x, &y) == QC_ERR_ARGUMENT);
  }
  for (int n : {-1, 3, 2147483647}) {
    CHECK(qc_page_get_line(p.page, n, &li) == QC_ERR_ARGUMENT);
    CHECK(qc_plan_edit(p.page, n, "x", nullptr, &plan) == QC_ERR_ARGUMENT && !plan);
    CHECK(qc_plan_get_candidate(p.plan, n, &ca) == QC_ERR_ARGUMENT);
    CHECK(qc_plan_get_letter(p.plan, n == 3 ? 1000 : n, &le) == QC_ERR_ARGUMENT);
  }
  CHECK(qc_page_open(nullptr, 0, &page) == QC_ERR_ARGUMENT && qc_page_open(d.d, 0, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_page_line_count(nullptr) == 0 && qc_page_line_at(nullptr, 0, 0) == -1);
  CHECK(qc_page_line_at(p.page, 1e300, NAN) == -1);
  qc_page_get_kind(nullptr);
  CHECK(qc_page_get_line(p.page, 0, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_plan_edit(nullptr, 0, "x", nullptr, &plan) == QC_ERR_ARGUMENT);
  CHECK(qc_plan_edit(p.page, 0, nullptr, nullptr, &plan) == QC_ERR_ARGUMENT);
  CHECK(qc_plan_edit(p.page, 0, "x", nullptr, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_plan_get_info(nullptr, &pi) == QC_ERR_ARGUMENT && qc_plan_get_info(p.plan, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_plan_apply(nullptr, 0, &er) == QC_ERR_ARGUMENT && qc_plan_apply(p.plan, 0, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_undo(nullptr) == QC_ERR_ARGUMENT && qc_doc_redo(nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_get_bytes(nullptr, &data, &size) == QC_ERR_ARGUMENT && qc_doc_get_bytes(d.d, nullptr, &size) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_save_file(d.d, nullptr) == QC_ERR_ARGUMENT);
  CHECK(qc_doc_save_file(d.d, "/nonexistent/x.pdf") == QC_ERR_FILE && *qc_doc_last_error(d.d));
  for (double s : {0.0, -1.0, double(NAN)}) CHECK(qc_page_render(d.d, 0, s, px, 4, 4, 16) == QC_ERR_ARGUMENT);
  CHECK(qc_page_render(d.d, 0, 1, px, 4, 4, 15) == QC_ERR_ARGUMENT);
  CHECK(qc_page_render(d.d, 0, 1, px, 0, 4, 16) == QC_ERR_ARGUMENT);
  CHECK(qc_page_render(d.d, 0, 1, nullptr, 4, 4, 16) == QC_ERR_ARGUMENT);
  CHECK_MSG(qc_page_render(d.d, 0, 1, px, 1 << 30, 1, 64) == QC_ERR_ARGUMENT, "width * 4 overflows");
  CHECK(*qc_version());
  for (int s = -1; s < 12; s++) CHECK(*qc_status_text(qc_status(s)));
  qc_doc_free(nullptr), qc_page_free(nullptr), qc_plan_free(nullptr);
}
// The header ties a plan to its document only.
TEST(api_page_freed_before_plan) {
  Doc d(read(dir + "/plain.pdf"));
  Plan p(d.d, OLD, NEW);
  qc_page_free(p.page);
  p.page = nullptr;
  std::vector<std::vector<char>> reuse;
  for (int i = 0; i < 64; i++) reuse.emplace_back(16 << (i % 12), char(0x5A));
  qc_plan_info pi;
  CHECK(qc_plan_get_info(p.plan, &pi) == QC_OK);
  CHECK(std::fabs(pi.old_bounds.x0 - 72) < 0.01);
  CHECK(p.apply() == QC_OK);
}
TEST(api_document_freed_first) {
  auto *d = new Doc(read(dir + "/plain.pdf"));
  auto *p = new Plan(d->d, OLD, NEW);
  delete d;
  delete p;
}
// "Pointers returned from a handle stay valid until that handle is freed."
TEST(api_bytes_until_next_change) {
  Doc d(read(dir + "/plain.pdf"));
  CHECK(Plan(d.d, OLD, NEW).apply() == QC_OK);
  const uint8_t *data;
  size_t size;
  CHECK(qc_doc_get_bytes(d.d, &data, &size) == QC_OK);
  const std::string copy(reinterpret_cast<const char *>(data), size);
  Plan(d.d, NEW, "Other");
  CHECK(memcmp(copy.data(), data, size) == 0);
}
// The new word has to follow the space before it, or readers copy it out of order.
TEST(insertion_order) {
  Doc d(read(dir + "/plain.pdf"));
  Plan p(d.d, OLD, "Invoice sum total 120");
  CHECK(p.apply() == QC_OK);
  const std::string text = poppler(d.bytes());
  CHECK_MSG(text.empty() || contains(text, "Invoice sum total 120"), text);
}
TEST(spaces_move_with_their_words) {
  Doc d(read(dir + "/wide_gap.pdf"));
  Plan p(d.d, "Invoice sum: total for all", "Invoice sum: one total for all");
  CHECK(p.apply() == QC_OK);
  // A space left behind would be read between the letters that moved over it.
  const std::string text = poppler(d.bytes(), "-raw -nopgbrk");
  CHECK_MSG(text.empty() || contains(text, "Invoice sum: one total for all") || contains(text, "Invoice sum: one  total for all"), text);
}
TEST(order_after_a_raised_letter) {
  Doc d(read(dir + "/dagger.pdf"));
  Plan p(d.d, "Invoice1", "Invoice1 sum");
  CHECK(p.apply() == QC_OK);
  const std::string text = poppler(d.bytes(), "-raw");
  CHECK_MSG(text.empty() || text.find("sum") > text.find("1"), text);
}
TEST(api_two_documents) {
  Doc a(read(dir + "/plain.pdf")), b(read(dir + "/cff_cid.pdf"));
  Plan p(a.d, OLD, NEW), q(b.d, OLD, NEW);
  const std::string untouched = b.bytes();
  CHECK(p.apply() == QC_OK);
  CHECK(b.bytes() == untouched);
  CHECK(q.apply() == QC_OK);
  CHECK(qc_doc_undo(a.d) == QC_OK && b.info().can_undo);
}
TEST(api_draw) {
  for (const char *name : {"plain", "rotate90"}) {
    const std::string file = dir + "/" + name + ".pdf";
    if (!exists(file)) continue;
    Doc d(read(file));
    double w = 0, h = 0;
    CHECK(qc_page_size(d.d, 0, &w, &h, nullptr) == QC_OK);
    const int W = int(std::lround(w * 2)), H = int(std::lround(h * 2));
    std::vector<uint8_t> whole(size_t(W) * H * 4), parts(whole.size()), other(whole.size());
    CHECK(qc_page_draw(d.d, 0, W, H, 0, 0, whole.data(), W, H, W * 4, nullptr, nullptr) == QC_OK);
    size_t dark = 0;
    for (size_t i = 0; i < whole.size(); i += 4) dark += whole[i] < 128;
    CHECK(dark > 100);
    for (int y = 0; y < H; y += 200)
      for (int x = 0; x < W; x += 300)
        CHECK(qc_page_draw(d.d, 0, W, H, x, y, &parts[(size_t(y) * W + x) * 4], std::min(300, W - x),
                           std::min(200, H - y), W * 4, nullptr, nullptr) == QC_OK);
    // Only letters cut by an edge may be smoothed differently.
    size_t uneven = 0;
    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x++) {
        const size_t at = (size_t(y) * W + x) * 4;
        const bool edge = std::min(x % 300, 300 - x % 300) <= 40 || std::min(y % 200, 200 - y % 200) <= 40;
        uneven += !edge && memcmp(&whole[at], &parts[at], 4) != 0;
      }
    CHECK_MSG(uneven == 0, "the parts of a page fit together: " + std::to_string(uneven));
    CHECK(qc_page_render(d.d, 0, 2, other.data(), W, H, W * 4) == QC_OK);
    size_t different = 0;
    for (size_t i = 0; i < whole.size(); i++) different += std::abs(int(whole[i]) - int(other[i])) > 64;
    CHECK_MSG(different * 200 < dark, "both ways of drawing agree: " + std::to_string(different));

    int asked = 0;
    auto later = [](void *n) { return int(++*static_cast<int *>(n) > 1); };
    CHECK(qc_page_draw(d.d, 0, W, H, 0, 0, parts.data(), W, H, W * 4, later, &asked) == QC_ERR_CANCELLED);
    CHECK(asked == 2);
    CHECK(qc_page_draw(d.d, 0, W, H, 0, 0, parts.data(), W, H, W * 4, nullptr, nullptr) == QC_OK);
    CHECK_MSG(parts == whole, "drawing works as before after stopping");

    uint8_t px[64];
    CHECK(qc_page_draw(d.d, 0, W, H, W - 3, 0, px, 4, 4, 16, nullptr, nullptr) == QC_ERR_ARGUMENT);
    CHECK(qc_page_draw(d.d, 0, W, H, -1, 0, px, 4, 4, 16, nullptr, nullptr) == QC_ERR_ARGUMENT);
    CHECK(qc_page_draw(d.d, 0, W, H, 0, 0, px, 4, 4, 15, nullptr, nullptr) == QC_ERR_ARGUMENT);
    CHECK(qc_page_draw(d.d, 0, 1 << 30, H, 0, 0, px, 4, 4, 16, nullptr, nullptr) == QC_ERR_ARGUMENT);
    CHECK(qc_page_draw(d.d, 99, W, H, 0, 0, px, 4, 4, 16, nullptr, nullptr) == QC_ERR_ARGUMENT);
    CHECK(qc_page_draw(d.d, 0, W, H, 0, 0, nullptr, 4, 4, 16, nullptr, nullptr) == QC_ERR_ARGUMENT);
  }
}

TEST(api_draw_colours) {
  Doc d(read(dir + "/colour.pdf"));
  uint8_t dot[16];
  CHECK(d.status == QC_OK && qc_page_draw(d.d, 0, 612, 792, 300, 792 - 300, dot, 2, 2, 8, nullptr, nullptr) == QC_OK);
  CHECK_MSG(dot[0] == 0 && dot[1] == 128 && dot[2] == 255 && dot[3] == 255, "blue, green, red, 255");
}

TEST(api_draw_form) {
  Doc d(read(dir + "/form_field.pdf"));
  std::vector<uint8_t> px(612 * 792 * 4);
  auto drawn = [&] {
    CHECK(qc_page_draw(d.d, 0, 612, 792, 0, 0, px.data(), 612, 792, 612 * 4, nullptr, nullptr) == QC_OK);
    return px[((792 - 350) * 612 + 350) * 4] == 0 && px[((792 - 450) * 612 + 350) * 4] == 255;
  };
  CHECK_MSG(drawn(), "a filled field is visible");
  uint8_t dot[16];
  CHECK(qc_page_draw(d.d, 0, 612, 792, 350, 792 - 350, dot, 2, 2, 8, nullptr, nullptr) == QC_OK);
  CHECK_MSG(dot[0] == 0, "also in a part of the page");
  CHECK(Plan(d.d, OLD, NEW).apply() == QC_OK);
  CHECK_MSG(drawn(), "and after an edit");
  CHECK(qc_doc_undo(d.d) == QC_OK && drawn());
}

TEST(api_odd_rotation) {
  Doc d(read(dir + "/rotate_odd.pdf"));
  double w = 0, h = 0, x = 0, y = 0;
  int turned = 0;
  CHECK(qc_page_size(d.d, 0, &w, &h, &turned) == QC_OK && w == 792 && h == 612 && turned == 90);
  CHECK(qc_page_to_view(d.d, 0, 72, 600, &x, &y) == QC_OK && x == 600 && y == 72);
  CHECK(Plan(d.d, OLD, NEW).apply() == QC_OK);
}

TEST(api_field_in_the_way) {
  Doc d(read(dir + "/loose_field.pdf"));
  std::vector<uint8_t> px(612 * 792 * 4);
  CHECK(qc_page_draw(d.d, 0, 612, 792, 0, 0, px.data(), 612, 792, 612 * 4, nullptr, nullptr) == QC_OK);
  CHECK_MSG(px[((792 - 610) * 612 + 420) * 4] == 0, "a field that no form lists is drawn");
  Plan p(d.d, OLD, "Invoice total 120 120 120");
  qc_plan_info info;
  CHECK(qc_plan_get_info(p.plan, &info) == QC_OK && info.can_apply);
  CHECK_MSG(info.needs_consent == QC_ALLOW_COLLISION && p.apply() == QC_ERR_NEEDS_CONSENT, "text under a field");
  Plan shorter(d.d, OLD, "Invoice 120");
  CHECK_MSG(shorter.apply() == QC_OK, "no consent needed when it stays clear");
}

TEST(api_huge_text) {
  for (const char *n : {"huge_text", "endless_line"}) {
    Doc d(read(dir + "/" + n + ".pdf"));
    const auto start = std::chrono::steady_clock::now();
    qc_page *p = nullptr;
    CHECK(qc_page_open(d.d, 0, &p) == QC_OK);
    qc_page_free(p);
    CHECK_MSG(std::chrono::steady_clock::now() - start < std::chrono::seconds(5), std::string(n) + ": enormous letters don't stop the engine");
  }
}

TEST(api_open_to_view) {
  // The page tree claims one page more than there is.
  std::string bytes = read(dir + "/plain.pdf");
  const std::string from = "/Type /Pages /Count 1";
  const size_t at = bytes.find(from);
  CHECK(at != std::string::npos);
  if (at == std::string::npos) return;
  bytes[at + from.size() - 1] = '2';
  const std::string path = "/tmp/quire-view-" + std::to_string(getpid()) + ".pdf";
  std::ofstream(path, std::ios::binary) << bytes;
  qc_doc *strict = nullptr, *d = nullptr;
  const qc_status status = qc_doc_open_file(path.c_str(), nullptr, &strict);
  CHECK(qc_doc_open_to_view(path.c_str(), nullptr, 0, &d) == QC_OK && d);
  qc_doc_info info{};
  CHECK(qc_doc_get_info(d, &info) == QC_OK && info.page_count > 0);
  if (status != QC_OK) {
    CHECK(info.view_only && !info.can_edit && !strict);
    double w = 0, h = 0, x = 0, y = 0;
    int turned = 7;
    CHECK(qc_page_size(d, 0, &w, &h, &turned) == QC_OK && w == 612 && turned == 0);
    std::vector<uint8_t> px(612 * 792 * 4);
    CHECK(qc_page_draw(d, 0, 612, 792, 0, 0, px.data(), 612, 792, 612 * 4, nullptr, nullptr) == QC_OK);
    CHECK(std::count(px.begin(), px.end(), 0) > 100);
    qc_page *p = nullptr;
    CHECK(qc_page_open(d, 0, &p) == QC_ERR_REFUSED && !p && *qc_doc_last_error(d));
    CHECK(qc_page_to_view(d, 0, 1, 1, &x, &y) != QC_OK && qc_view_to_page(d, 0, 1, 1, &x, &y) != QC_OK);
    CHECK(qc_doc_undo(d) == QC_ERR_ARGUMENT && qc_doc_save_file(d, path.c_str()) == QC_OK && read(path) == bytes);
  } else {
    CHECK_MSG(false, "the file was meant to be too damaged");
  }
  qc_doc_free(strict);
  qc_doc_free(d);
  Doc ok(read(dir + "/plain.pdf"));
  CHECK(!ok.info().view_only);
  for (const char *bad : {"", "hello", "%PDF-1.7\n"}) {
    std::ofstream(path, std::ios::binary) << bad;
    CHECK(qc_doc_open_to_view(path.c_str(), nullptr, 0, &d) == QC_ERR_FILE && !d && qc_doc_open_to_view(path.c_str(), nullptr, 1, &d) == QC_ERR_FILE && !d);
  }
  for (int fromDisk : {0, 1}) {
    CHECK(qc_doc_open_to_view("/tmp", nullptr, fromDisk, &d) == QC_ERR_FILE);
    CHECK(qc_doc_open_to_view((dir + "/enc_rc4.pdf").c_str(), nullptr, fromDisk, &d) == QC_ERR_PASSWORD && !d);
  }
  CHECK(qc_doc_open_to_view((dir + "/form_field.pdf").c_str(), nullptr, 1, &d) == QC_OK && d);
  std::vector<uint8_t> shown(612 * 792 * 4), usual(shown.size());
  CHECK(qc_page_draw(d, 0, 612, 792, 0, 0, shown.data(), 612, 792, 612 * 4, nullptr, nullptr) == QC_OK);
  Doc loaded(read(dir + "/form_field.pdf"));
  CHECK(qc_page_draw(loaded.d, 0, 612, 792, 0, 0, usual.data(), 612, 792, 612 * 4, nullptr, nullptr) == QC_OK);
  CHECK_MSG(shown == usual, "the same picture from the disk");
  const uint8_t *data = nullptr;
  size_t size = 0;
  CHECK(qc_doc_get_info(d, &info) == QC_OK && info.view_only && qc_doc_get_bytes(d, &data, &size) == QC_ERR_REFUSED);
  CHECK(qc_doc_save_file(d, path.c_str()) == QC_ERR_REFUSED);
  qc_doc_free(d);
  unlink(path.c_str());
}

TEST(api_endless_page) {
  rlimit old{}, tight{};
  getrlimit(RLIMIT_AS, &old);
  tight = {rlim_t(2) << 30, old.rlim_max};
  setrlimit(RLIMIT_AS, &tight);
  {
    Doc d(read(dir + "/endless_page.pdf"));
    CHECK(d.status == QC_OK);
    qc_page *p = nullptr;
    CHECK_MSG(qc_page_open(d.d, 0, &p) == QC_OK, "without gigabytes of memory");
    qc_page_free(p);
  }
  setrlimit(RLIMIT_AS, &old);
}

// ---- Showing an edit while it is typed ---------------------------------------------

using Pixels = std::vector<uint8_t>;
constexpr int kW = 612, kH = 792;

Pixels plainDraw(qc_doc *d) {
  Pixels px(kW * kH * 4);
  CHECK(qc_page_draw(d, 0, kW, kH, 0, 0, px.data(), kW, kH, kW * 4, nullptr, nullptr) == QC_OK);
  return px;
}

TEST(preview_places) {
  for (const char *n : {"plain", "rotate90", "rotate180", "rotate270", "rotated", "state", "negative_size", "subscripts", "form"}) {
    Doc d(read(dir + "/" + n + ".pdf"));
    const std::string text = contains(n, "subscripts") ? "Use a1 and b2 now" : OLD;
    Plan p(d.d, text, text + "x");
    qc_line_info l{};
    for (int i = 0; i < qc_page_line_count(p.page); i++) {
      qc_page_get_line(p.page, i, &l);
      if (text == l.text) break;
    }
    double x, y, u, v;
    qc_place a{}, b{};
    CHECK(qc_plan_get_place(p.plan, 0, &a) == QC_OK && qc_plan_get_place(p.plan, int(text.size()) - 1, &b) == QC_OK);
    CHECK(qc_page_to_view(d.d, 0, l.baseline_x, l.baseline_y, &x, &y) == QC_OK);
    CHECK_MSG(std::hypot(a.x0 - x, a.y0 - y) < 1e-6, n);
    CHECK_MSG(std::fabs(std::hypot(a.up_x, a.up_y) - l.font_size) < 1e-6, n);
    // The box of the line ends where its last letter does.
    qc_page_to_view(d.d, 0, l.quad[2], l.quad[3], &x, &y);
    qc_page_to_view(d.d, 0, l.quad[0], l.quad[1], &u, &v);
    CHECK_MSG(std::fabs(std::hypot(b.x1 - a.x0, b.y1 - a.y0) - std::hypot(x - u, y - v)) < 1e-6, n);
    qc_plan_info pi{};
    qc_plan_get_info(p.plan, &pi);
    CHECK(pi.letter_count == int(text.size()) + 1);
    CHECK(qc_plan_get_place(p.plan, pi.letter_count, &a) == QC_ERR_ARGUMENT && qc_plan_get_place(p.plan, -1, &a) == QC_ERR_ARGUMENT);
    CHECK(qc_plan_get_place(p.plan, 0, nullptr) == QC_ERR_ARGUMENT && qc_plan_get_place(nullptr, 0, &a) == QC_ERR_ARGUMENT);
  }
  // A raised letter has a baseline of its own, and a smaller em.
  Doc d(read(dir + "/subscripts.pdf"));
  Plan p(d.d, "Use a1 and b2 now", "Use a1 and b2 now!");
  qc_place a{}, low{};
  CHECK(qc_plan_get_place(p.plan, 4, &a) == QC_OK && qc_plan_get_place(p.plan, 5, &low) == QC_OK);
  CHECK(std::fabs(low.y0 - a.y0 - 5) < 0.01 && std::fabs(low.up_y + 15) < 0.01 && std::fabs(a.up_y + 24) < 0.01);
}

TEST(preview_missing_letter) {
  Doc d(read(dir + "/missing_q.pdf"));
  d.font("serif");
  Plan p(d.d, HAM, "HamQburg fest");
  qc_plan_info pi{};
  CHECK(qc_plan_get_info(p.plan, &pi) == QC_OK && !pi.can_apply && contains(pi.message, "isn't in this font") && pi.candidate_count == 1);
  double before = 0;
  for (int i = 0; i < pi.letter_count; i++) {
    qc_place at{};
    CHECK(qc_plan_get_place(p.plan, i, &at) == QC_OK && at.x1 > at.x0);
    if (i) CHECK_MSG(std::fabs(at.x0 - before) < 2, "the letters close up around the missing one");
    before = at.x1;
    if (i == 3) CHECK_MSG(at.x1 - at.x0 > 0.3 * 24 && at.x1 - at.x0 < 0.9 * 24, "a sensible width");
  }
  // Everything but the missing letter is drawn, and nothing where it belongs.
  Pixels px(kW * kH * 4);
  CHECK(qc_page_draw_without_line(p.page, 1, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_OK);
  const Pixels bare = px;
  CHECK(qc_plan_draw_letters(p.plan, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_OK);
  for (int i = 0; i < pi.letter_count; i++) {
    qc_place at{};
    qc_letter l{};
    qc_plan_get_place(p.plan, i, &at), qc_plan_get_letter(p.plan, i, &l);
    int ink = 0;
    for (int y = int(at.y0) - 18; y < int(at.y0); y++)
      for (int x = int(at.x0) + 2; x < int(at.x1) - 1; x++) ink += px[size_t(y * kW + x) * 4] != bare[size_t(y * kW + x) * 4];
    CHECK_MSG((ink > 0) == (l.step != QC_STEP_REFUSED && std::string(l.text) != " "), std::to_string(i));
  }
  CHECK(qc_plan_check(p.plan) == QC_ERR_REFUSED);
  CHECK(qc_plan_draw(p.plan, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_ERR_REFUSED);
  // Also where the text leaves the page or its frame. Without text there is nothing to place.
  for (const char *n : {"narrow_page", "clipped"}) {
    Doc e(read(dir + "/" + n + ".pdf"));
    Plan q(e.d, "Invoice", "Invoice number 12345"), none(e.d, "Invoice", " ");
    qc_place at{};
    CHECK(qc_plan_get_info(q.plan, &pi) == QC_OK && !pi.can_apply && qc_plan_get_place(q.plan, pi.letter_count - 1, &at) == QC_OK);
    CHECK(qc_plan_draw_letters(none.plan, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_ERR_REFUSED);
  }
}

TEST(preview_without_line) {
  for (const char *n : {"plain", "form", "form_twice", "rotated", "form_field", "alt_struct", "loose_accent", "not_embedded", "signed", "q_unbalanced"}) {
    Doc d(read(dir + "/" + n + ".pdf"));
    const std::string bytes = d.bytes(), text = contains(n, "accent") ? "Universit`a now" : OLD;
    const Pixels whole = plainDraw(d.d);
    qc_page *page = nullptr;
    CHECK(qc_page_open(d.d, 0, &page) == QC_OK);
    for (int i = 0; i < qc_page_line_count(page); i++) {
      qc_line_info l;
      qc_page_get_line(page, i, &l);
      if (text != l.text) continue;
      Pixels px(whole.size()), again(whole.size());
      CHECK_MSG(qc_page_draw_without_line(page, i, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_OK, n);
      int left = 0, outside = 0, gone = 0;
      for (int y = 0; y < kH; y++)
        for (int x = 0; x < kW; x++) {
          const size_t at = size_t(y * kW + x) * 4;
          double u, v;
          qc_view_to_page(d.d, 0, x + 0.5, y + 0.5, &u, &v);
          const double *q = l.quad, wx = q[2] - q[0], wy = q[3] - q[1], hx = q[6] - q[0], hy = q[7] - q[1];
          const double a = ((u - q[0]) * wx + (v - q[1]) * wy) / std::hypot(wx, wy), b = ((u - q[0]) * hx + (v - q[1]) * hy) / std::hypot(hx, hy);
          const bool in = a > -2 && a < std::hypot(wx, wy) + 2 && b > -2 && b < std::hypot(hx, hy) + 2;
          if (in) left += px[at] < 200, gone += whole[at] < 200;
          else outside += memcmp(&px[at], &whole[at], 4) != 0;
        }
      CHECK_MSG(left == 0 && gone > 100, std::string(n) + ": ink stays " + std::to_string(left));
      CHECK_MSG(outside == 0, std::string(n) + ": something else changed " + std::to_string(outside));
      CHECK(qc_page_draw_without_line(page, i, kW, kH, 0, 0, again.data(), kW, kH, kW * 4) == QC_OK && again == px);
      if (i) {  // another line, and back
        qc_page_draw_without_line(page, 0, kW, kH, 0, 0, again.data(), kW, kH, kW * 4);
        CHECK(qc_page_draw_without_line(page, i, kW, kH, 0, 0, again.data(), kW, kH, kW * 4) == QC_OK && again == px);
      }
    }
    CHECK(d.bytes() == bytes && d.info().revision == 1 && plainDraw(d.d) == whole);
    qc_page_free(page);
  }
  // Lines that can't be edited don't come off.
  for (const char *n : {"type3", "vertical", "fake_bold", "invisible", "alt_inline", "enc_locked"}) {
    if (!exists(dir + "/" + n + ".pdf")) continue;
    Doc d(read(dir + "/" + n + ".pdf"));
    qc_page *page = nullptr;
    Pixels px(kW * kH * 4);
    CHECK(qc_page_open(d.d, 0, &page) == QC_OK);
    int refused = 0;
    for (int i = 0; i < qc_page_line_count(page); i++) {
      qc_line_info l;
      qc_page_get_line(page, i, &l);
      if (!l.editable) refused += qc_page_draw_without_line(page, i, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_ERR_REFUSED;
    }
    CHECK_MSG(refused > 0 && *qc_doc_last_error(d.d), n);
    qc_page_free(page);
  }
}

// Parts fit together and land where the whole picture has them.
TEST(preview_parts) {
  for (const char *n : {"plain", "rotate90", "fill_stroke"}) {
    Doc d(read(dir + "/" + n + ".pdf"));
    Plan p(d.d, OLD, NEW);
    double w = 0, h = 0;
    qc_page_size(d.d, 0, &w, &h, nullptr);
    const int W = int(w * 3), H = int(h * 3);
    Pixels whole(size_t(W) * H * 4, 255), parts(whole);
    CHECK(qc_plan_draw_letters(p.plan, W, H, 0, 0, whole.data(), W, H, W * 4) == QC_OK);
    for (int y = 0; y < H; y += 97)
      for (int x = 0; x < W; x += 211)
        CHECK(qc_plan_draw_letters(p.plan, W, H, x, y, &parts[(size_t(y) * W + x) * 4], std::min(211, W - x), std::min(97, H - y), W * 4) == QC_OK);
    int off = 0, ink = 0;
    for (size_t i = 0; i < whole.size(); i++) off += std::abs(whole[i] - parts[i]) > 2, ink += whole[i] < 100;
    CHECK_MSG(off == 0 && ink > 1000, std::string(n) + " " + std::to_string(off));
  }
  // At the greatest size allowed.
  Doc d(read(dir + "/plain.pdf"));
  Plan p(d.d, OLD, NEW);
  const int W = 1 << 20, H = int(W * 792.0 / 612);
  Pixels px(400 * 400 * 4, 255);
  CHECK(qc_plan_draw_letters(p.plan, W, H, 0, 0, px.data(), 400, 400, 1600) == QC_ERR_ARGUMENT);  // too tall
  const int w = int(W * 612.0 / 792);
  const int x = int((72 + 24 * 0.14) * w / 612), y = int((792 - 608) * double(W) / 792);
  CHECK(qc_plan_draw_letters(p.plan, w, W, x, y, px.data(), 400, 400, 1600) == QC_OK);
  CHECK_MSG(px[(200 * 400 + 200) * 4] == 0, "inside the stem of the I");
}

// PDFium hints small TrueType letters, which moves their strokes.
TEST(preview_hinted) {
  Doc d(read(dir + "/hinted.pdf"));
  CHECK(edit(d, OLD, NEW).status == QC_OK && qc_doc_undo(d.d) == QC_OK);
  Plan p(d.d, "Invoice white 120", NEW);
  CHECK(qc_plan_check(p.plan) == QC_OK);
  const int W = kW * 3, H = kH * 3;
  Pixels quick(size_t(W) * H * 4), exact(quick.size());
  CHECK(qc_page_draw_without_line(p.page, 1, W, H, 0, 0, quick.data(), W, H, W * 4) == QC_OK);
  CHECK(qc_plan_draw_letters(p.plan, W, H, 0, 0, quick.data(), W, H, W * 4) == QC_OK);
  CHECK(qc_plan_draw(p.plan, W, H, 0, 0, exact.data(), W, H, W * 4) == QC_OK);
  int off = 0;
  for (size_t i = 0; i < quick.size(); i++) off += std::abs(quick[i] - exact[i]) > 64;
  CHECK_MSG(off <= 30, std::to_string(off) + " values differ");
}

TEST(preview_check) {
  Doc d(read(dir + "/plain.pdf"));
  const std::string before = d.bytes();
  Pixels px(kW * kH * 4), other(px.size());
  Plan p(d.d, OLD, NEW), same(d.d, OLD, OLD), stale(d.d, OLD, "Invoice");
  auto draw = [&](qc_plan *q, Pixels &to) { return qc_plan_draw(q, kW, kH, 0, 0, to.data(), kW, kH, kW * 4); };
  CHECK_MSG(draw(p.plan, px) == QC_ERR_REFUSED, "not checked yet");
  CHECK(qc_plan_check(p.plan) == QC_OK && qc_plan_check(p.plan) == QC_OK);
  CHECK(draw(p.plan, px) == QC_OK && draw(p.plan, other) == QC_OK && px == other);
  CHECK(qc_plan_check(same.plan) == QC_OK && draw(same.plan, other) == QC_OK && other == plainDraw(d.d));
  CHECK(d.bytes() == before && d.info().revision == 1 && !d.info().can_undo);
  CHECK(qc_plan_check(stale.plan) == QC_OK);
  CHECK(p.apply() == QC_OK);
  CHECK_MSG(plainDraw(d.d) == px, "the checked picture is the page after the edit");
  for (qc_plan *q : {p.plan, stale.plan}) {
    CHECK(qc_plan_check(q) == QC_ERR_STALE && draw(q, other) == QC_ERR_STALE);
    CHECK(qc_plan_draw_letters(q, kW, kH, 0, 0, other.data(), kW, kH, kW * 4) == QC_ERR_STALE);
  }
  CHECK(qc_page_draw_without_line(p.page, 1, kW, kH, 0, 0, other.data(), kW, kH, kW * 4) == QC_ERR_STALE);
  qc_place at;
  CHECK_MSG(qc_plan_get_place(p.plan, 0, &at) == QC_OK, "positions stay readable");
  // A plan that turns out to be impossible says so from then on.
  Doc c(read(dir + "/shadow.pdf"));
  Plan bad(c.d, OLD, NEW);
  qc_plan_info pi{};
  CHECK(qc_plan_get_info(bad.plan, &pi) == QC_OK);
  if (pi.can_apply) {
    CHECK(qc_plan_check(bad.plan) == QC_ERR_VERIFY && qc_plan_get_info(bad.plan, &pi) == QC_OK && !pi.can_apply && *pi.message && !pi.needs_consent);
    CHECK(qc_plan_check(bad.plan) == QC_ERR_REFUSED && bad.apply() == QC_ERR_REFUSED && draw(bad.plan, px) == QC_ERR_REFUSED);
  }
  // Checking doesn't give consent.
  Doc n(read(dir + "/neighbour.pdf"));
  Plan far(n.d, OLD, OLD + " and more");
  CHECK(qc_plan_check(far.plan) == QC_OK && far.apply() == QC_ERR_NEEDS_CONSENT);
}

TEST(preview_arguments) {
  Doc d(read(dir + "/plain.pdf"));
  Plan p(d.d, OLD, NEW);
  CHECK(qc_plan_check(nullptr) == QC_ERR_ARGUMENT && qc_plan_check(p.plan) == QC_OK);
  uint8_t px[64];
  struct Args { int W, H, x, y; uint8_t *px; int w, h, stride; };
  const int big = 2147483647;
  for (const Args &a : {Args{kW, kH, kW - 3, 0, px, 4, 4, 16}, {kW, kH, 0, kH - 3, px, 4, 4, 16}, {kW, kH, -1, 0, px, 4, 4, 16}, {kW, kH, 0, -1, px, 4, 4, 16},
                        {kW, kH, 0, 0, px, 4, 4, 15}, {kW, kH, 0, 0, px, 4, 4, -16}, {1 << 30, kH, 0, 0, px, 4, 4, 16}, {kW, big, 0, 0, px, 4, 4, 16},
                        {0, kH, 0, 0, px, 4, 4, 16}, {-5, kH, 0, 0, px, 4, 4, 16}, {kW, kH, 0, 0, nullptr, 4, 4, 16}, {kW, kH, 0, 0, px, 0, 4, 16},
                        {kW, kH, 0, 0, px, 4, -4, 16}, {kW, kH, big, 0, px, 4, 4, 16}, {1 << 20, 1 << 20, 0, 0, px, big, 1, big}}) {
    CHECK(qc_page_draw_without_line(p.page, 1, a.W, a.H, a.x, a.y, a.px, a.w, a.h, a.stride) == QC_ERR_ARGUMENT);
    CHECK(qc_plan_draw_letters(p.plan, a.W, a.H, a.x, a.y, a.px, a.w, a.h, a.stride) == QC_ERR_ARGUMENT);
    CHECK(qc_plan_draw(p.plan, a.W, a.H, a.x, a.y, a.px, a.w, a.h, a.stride) == QC_ERR_ARGUMENT);
  }
  for (int line : {-1, 3, big}) CHECK(qc_page_draw_without_line(p.page, line, kW, kH, 0, 0, px, 4, 4, 16) == QC_ERR_ARGUMENT);
  CHECK(qc_page_draw_without_line(nullptr, 0, kW, kH, 0, 0, px, 4, 4, 16) == QC_ERR_ARGUMENT);
  CHECK(qc_plan_draw_letters(nullptr, kW, kH, 0, 0, px, 4, 4, 16) == QC_ERR_ARGUMENT);
  CHECK(qc_plan_draw(nullptr, kW, kH, 0, 0, px, 4, 4, 16) == QC_ERR_ARGUMENT);
  // Nothing is written outside the rows, not even between them.
  Pixels guarded(40 * 30 * 4, 0x77);
  auto intact = [&] {
    for (int y = 0; y < 30; y++)
      for (int x = 0; x < 160; x++)
        if ((y < 5 || y >= 25 || x < 20 || x >= 140) && guarded[size_t(y * 160 + x)] != 0x77) return false;
    return true;
  };
  for (int x = 60; x < 260; x += 7) {
    CHECK(qc_page_draw_without_line(p.page, 1, kW, kH, x, 175, &guarded[5 * 160 + 20], 30, 20, 160) == QC_OK && intact());
    CHECK(qc_plan_draw_letters(p.plan, kW, kH, x, 175, &guarded[5 * 160 + 20], 30, 20, 160) == QC_OK && intact());
    CHECK(qc_plan_draw(p.plan, kW, kH, x, 175, &guarded[5 * 160 + 20], 30, 20, 160) == QC_OK && intact());
  }
}

TEST(preview_order_of_freeing) {
  const std::string bytes = read(dir + "/form_field.pdf");
  Pixels px(kW * kH * 4);
  auto use = [&](Plan &p) {
    CHECK(qc_page_draw_without_line(p.page, 0, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_OK);
    CHECK(px[((kH - 350) * kW + 350) * 4] == 0);  // the field is drawn
    CHECK(qc_plan_check(p.plan) == QC_OK && qc_plan_draw(p.plan, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_OK);
    CHECK(px[((kH - 350) * kW + 350) * 4] == 0);
  };
  {
    Doc d(bytes);
    Plan p(d.d, OLD, NEW);
    use(p);
    qc_page_free(p.page);
    p.page = nullptr;
    CHECK(qc_plan_draw_letters(p.plan, kW, kH, 0, 0, px.data(), kW, kH, kW * 4) == QC_OK && p.apply() == QC_OK);
  }
  auto *d = new Doc(bytes);
  auto *p = new Plan(d->d, OLD, NEW);
  use(*p);
  delete d;
  delete p;
}

TEST(api_replace) {
  const std::string path = "/tmp/quire-replace-" + std::to_string(getpid()) + ".pdf";
  auto put = [&](const std::string &b) { std::ofstream(path, std::ios::binary) << b; };
  Doc d(read(dir + "/plain.pdf")), e(read(dir + "/plain.pdf"));
  const std::string first = d.bytes();
  CHECK(Plan(e.d, OLD, NEW).apply() == QC_OK && qc_doc_save_file(e.d, path.c_str()) == QC_OK);
  CHECK(Plan(d.d, OLD, "Invoice 1").apply() == QC_OK);
  const std::string second = d.bytes();
  CHECK(Plan(d.d, "Invoice 1", "Invoice 2").apply() == QC_OK && qc_doc_undo(d.d) == QC_OK && d.info().can_redo);
  Plan old(d.d, "Invoice 1", "Invoice 120");
  const int revision = d.info().revision;
  CHECK(qc_doc_replace(d.d, path.c_str()) == QC_OK && d.bytes() == e.bytes());
  CHECK(d.info().revision == revision + 1 && d.info().can_undo && !d.info().can_redo);
  CHECK(old.apply() == QC_ERR_STALE && rows(d.d, 0)[1].text == NEW);
  CHECK(qc_doc_undo(d.d) == QC_OK && d.bytes() == second && qc_doc_redo(d.d) == QC_OK && d.bytes() == e.bytes());
  CHECK(Plan(d.d, NEW, OLD).apply() == QC_OK);
  for (int i = 0; i < 3; i++) CHECK(qc_doc_undo(d.d) == QC_OK);
  CHECK(d.bytes() == first && !d.info().can_undo);

  // Whatever isn't another state of this document leaves it alone.
  CHECK(Plan(d.d, OLD, NEW).apply() == QC_OK && qc_doc_undo(d.d) == QC_OK);
  auto refused = [&](qc_status want, const char *what) {
    const qc_doc_info was = d.info();
    const qc_status s = qc_doc_replace(d.d, path.c_str());
    CHECK_MSG(s == want, std::string(what) + " " + std::to_string(s));
    CHECK_MSG(d.bytes() == first && d.info().revision == was.revision && d.info().can_redo && !d.info().can_undo, what);
  };
  put(read(dir + "/form_two_pages.pdf")), refused(QC_ERR_REFUSED, "another number of pages");
  put(read(dir + "/rotate90.pdf")), refused(QC_ERR_REFUSED, "another size");
  put("hello"), refused(QC_ERR_FILE, "not a PDF");
  put(""), refused(QC_ERR_FILE, "empty");
  put(first.substr(0, first.size() / 3)), refused(QC_ERR_FILE, "cut off");
  if (exists(dir + "/enc_rc4.pdf")) put(read(dir + "/enc_rc4.pdf")), refused(QC_ERR_PASSWORD, "locked with a password");
  if (exists(dir + "/enc_locked.pdf")) put(read(dir + "/enc_locked.pdf")), refused(QC_ERR_REFUSED, "no changes allowed");
  unlink(path.c_str());
  refused(QC_ERR_FILE, "missing");
  CHECK(qc_doc_replace(d.d, "/tmp") == QC_ERR_FILE);
  CHECK(qc_doc_replace(d.d, nullptr) == QC_ERR_ARGUMENT && qc_doc_replace(nullptr, path.c_str()) == QC_ERR_ARGUMENT);

  put(first);
  qc_doc *view = nullptr;
  CHECK(qc_doc_open_to_view(path.c_str(), nullptr, 1, &view) == QC_OK && qc_doc_replace(view, path.c_str()) == QC_ERR_REFUSED);
  qc_doc_free(view);
  if (exists(dir + "/enc_locked.pdf")) {
    Doc locked(read(dir + "/enc_locked.pdf"));
    CHECK(qc_doc_replace(locked.d, path.c_str()) == QC_ERR_REFUSED && locked.info().revision == 1);
  }
  if (exists(dir + "/enc_rc4.pdf")) {
    Doc same(read(dir + "/enc_rc4.pdf"), "user"), other(read(dir + "/enc_rc4.pdf"), "user");
    CHECK(Plan(other.d, OLD, NEW).apply() == QC_OK && qc_doc_save_file(other.d, path.c_str()) == QC_OK);
    CHECK_MSG(qc_doc_replace(same.d, path.c_str()) == QC_OK && same.bytes() == other.bytes(), "with the same password");
  }
  unlink(path.c_str());
}

TEST(api_clear_fonts) {
  Doc d(read(dir + "/missing_q.pdf"));
  CHECK(d.font("regular") == 0);
  Plan kept(d.d, "Hamburgefonstiv 120", "Hamburgefonstiv Q");
  qc_plan_info info;
  CHECK(qc_plan_get_info(kept.plan, &info) == QC_OK && info.can_apply && info.flags & QC_FLAG_FONT_CHANGED);
  CHECK(qc_doc_clear_fonts(d.d) == QC_OK && qc_doc_clear_fonts(nullptr) == QC_ERR_ARGUMENT);
  CHECK_MSG(kept.apply() == QC_OK, "a plan keeps the fonts it was made with");
  CHECK_MSG(d.font("sans") == 0, "ids start again");
}

TEST(api_save_file) {
  Doc d(read(dir + "/plain.pdf"));
  CHECK(Plan(d.d, OLD, NEW).apply() == QC_OK);
  const std::string folder = "/tmp/quire-test-" + std::to_string(getpid());
  std::filesystem::create_directory(folder);
  const std::string path = folder + "/" + std::string(251, 'x') + ".pdf";
  for (int round = 0; round < 2; round++) {
    CHECK(qc_doc_save_file(d.d, path.c_str()) == QC_OK);
    CHECK(read(path) == d.bytes());
  }
  const auto files = std::filesystem::directory_iterator(folder);
  CHECK_MSG(std::distance(begin(files), end(files)) == 1, "nothing else is left");
  std::filesystem::remove_all(folder);
}
TEST(api_threads) {
  const std::string bytes = read(dir + "/plain.pdf");
  Doc shared(bytes);
  std::vector<std::string> results(4);
  std::vector<std::thread> pool;
  for (int t = 0; t < 4; t++)
    pool.emplace_back([&, t] {
      for (int k = 0; k < 5; k++) {
        Doc mine(bytes);
        qc_page *page = nullptr;
        qc_plan *plan = nullptr;
        qc_edit_result r;
        qc_page_open(mine.d, 0, &page);
        qc_plan_edit(page, 1, NEW.c_str(), nullptr, &plan);
        if (qc_plan_apply(plan, 0, &r) == QC_OK) results[t] = mine.bytes();
        qc_plan_free(plan);
        qc_page_free(page);
        // The shared document: one plan wins, the others are stale.
        if (qc_page_open(shared.d, 0, &page) == QC_OK) {
          plan = nullptr;
          if (qc_plan_edit(page, 1, ("Thread " + std::to_string(t * 10 + k)).c_str(), nullptr, &plan) == QC_OK)
            qc_plan_apply(plan, 0, &r);
          shared.info();
          shared.bytes();
          qc_plan_free(plan);
          qc_page_free(page);
        }
      }
    });
  for (auto &t : pool) t.join();
  Doc alone(bytes);
  CHECK(Plan(alone.d, OLD, NEW).apply() == QC_OK);
  for (auto &r : results) CHECK_MSG(rows(Doc(r).d, 0).size() == 3 && r.size() == alone.bytes().size(), "a thread got another result");
  CHECK(Doc(shared.bytes()).status == QC_OK);
}

}  // namespace

// ---- Sabotage: the check after saving has to notice ------------------------------------------------

#ifdef CAN_SABOTAGE
extern "C" {
int uncompress(unsigned char *, unsigned long *, const unsigned char *, unsigned long);
int compress2(unsigned char *, unsigned long *, const unsigned char *, unsigned long, int);
}
static std::function<void(std::string &, int)> saboteur;
static int writes = 0;
extern "C" std::string __real__ZN2qc8writePdfB5cxx11ER4QPDF(void *pdf);
extern "C" std::string __wrap__ZN2qc8writePdfB5cxx11ER4QPDF(void *pdf) {
  std::string s = __real__ZN2qc8writePdfB5cxx11ER4QPDF(pdf);
  if (saboteur) saboteur(s, writes++);
  return s;
}

namespace {

// Changes text of equal length inside a compressed stream. The page's random
// comment is blanked to make room, so no offset moves.
bool inside(std::string &pdf, const std::string &from, const std::string &to) {
  for (size_t at = 0; (at = pdf.find("stream\n", at)) != std::string::npos; at += 7) {
    if (at >= 3 && pdf.compare(at - 3, 3, "end") == 0) continue;
    const size_t begin = at + 7, length = pdf.rfind("/Length ", at);
    if (length == std::string::npos) continue;
    const size_t end = begin + size_t(atoi(&pdf[length + 8]));
    if (end > pdf.size()) continue;
    std::string plain(1 << 20, 0);
    unsigned long n = plain.size();
    if (uncompress(reinterpret_cast<unsigned char *>(plain.data()), &n, reinterpret_cast<const unsigned char *>(&pdf[begin]), end - begin)) continue;
    plain.resize(n);
    const size_t hit = plain.rfind(from);
    if (hit == std::string::npos) continue;
    plain.replace(hit, from.size(), to);
    if (plain[0] == '%') std::fill(plain.begin() + 1, plain.begin() + long(plain.find('\n')), ' ');
    std::string z(plain.size() + 1000, 0);
    n = z.size();
    compress2(reinterpret_cast<unsigned char *>(z.data()), &n, reinterpret_cast<const unsigned char *>(plain.data()), plain.size(), 9);
    if (n > end - begin) return false;
    pdf.replace(begin, end - begin, z.substr(0, n) + std::string(end - begin - n, 0));
    return true;
  }
  return false;
}

bool outside(std::string &pdf, const std::string &from, const std::string &to) {
  size_t at = pdf.rfind(from);
  if (at == std::string::npos || from.size() != to.size()) return false;
  pdf.replace(at, from.size(), to);
  return true;
}

using Damage = std::function<bool(std::string &)>;

// `both` damages the comparison file as well, so only the file itself gives it away.
void sabotage(const char *what, const Damage &damage, bool both = true) {
  Doc d(read(dir + "/sabotage.pdf"));
  const std::string before = d.bytes();
  Plan p(d.d, OLD, "Invoice total 125");
  bool done = false;
  writes = 0;
  saboteur = [&](std::string &s, int call) {
    if (call == 0) done = damage(s);
    else if (both) damage(s);
  };
  qc_edit_result r;
  qc_status st = qc_plan_apply(p.plan, 0, &r);
  saboteur = nullptr;
  printf("  %s: %d %s\n", what, st, r.message ? r.message : "");
  CHECK_MSG(done, std::string(what) + ": the damage wasn't done, so nothing was tested");
  CHECK_MSG(st == QC_ERR_VERIFY, std::string(what) + ": not noticed");
  CHECK_MSG(d.bytes() == before && !d.info().can_undo, what);
}
Damage in(const char *a, const char *b) { return [=](std::string &s) { return inside(s, a, b); }; }
Damage out(const char *a, const char *b) { return [=](std::string &s) { return outside(s, a, b); }; }

TEST(sabotage_control) {
  Doc d(read(dir + "/sabotage.pdf"));
  int calls = 0;
  saboteur = [&](std::string &, int) { calls++; };
  CHECK(Plan(d.d, OLD, "Invoice total 125").apply() == QC_OK);
  // Recompressing alone does no harm, so what the tests below report is their damage.
  saboteur = [&](std::string &s, int) { CHECK(inside(s, "Hidden words", "Hidden words")); };
  Doc e(read(dir + "/sabotage.pdf"));
  Plan p(e.d, OLD, "Invoice total 125");
  qc_edit_result r;
  CHECK_MSG(qc_plan_apply(p.plan, 0, &r) == QC_OK, r.message);
  saboteur = nullptr;
  CHECK_MSG(calls == 2, "the engine no longer writes through this function");
}
TEST(sabotage_new_letter) {
  sabotage("another letter", in("35>", "36>"), false);
  sabotage("another letter in both files", in("35>", "36>"));
}
TEST(sabotage_kept_letter) { sabotage("kept letter changed", in("<496E", "<496D")); }
TEST(sabotage_neighbour_line) {
  sabotage("letter on another line", in("(Last line", "(Lost line"));
  sabotage("another line moved", in("72 540 Td", "72 541 Td"));
  sabotage("another line recoloured", in("0 g ", "1 g "));
}
TEST(sabotage_colour) { sabotage("colour of the edited line", in("0 0 1 rg", "0 1 0 rg")); }
TEST(sabotage_hidden_text) { sabotage("invisible text on the same page", in("Hidden words", "Hidden wards")); }
TEST(sabotage_replacement_text) { sabotage("ActualText of another line", in("(sterling)", "(starling)")); }
TEST(sabotage_elsewhere) {
  sabotage("another page", out("(Other page)", "(Other pane)"));
  sabotage("title", out("Untouched title", "Untouched tidle"));
  sabotage("annotation text", out("Note text", "Note test"));
  sabotage("link target", out("example.org/a", "example.org/b"));
  sabotage("page size", out("0 0 612 792", "0 0 612 791"));
  sabotage("font widths", out("/FirstChar 32", "/FirstChar 33"));
}
// A line with a new size and colour in the middle of an operator that others share.
TEST(sabotage_restyled) {
  auto run = [](const char *what, const char *a, const char *b, bool bad = true) {
    Doc d(read(dir + "/size_sabotage.pdf"));
    const std::string before = d.bytes();
    qc_page *page = nullptr;
    qc_plan *plan = nullptr;
    qc_edit_options eo{};
    eo.match_font_id = -1, eo.size = 30, eo.has_color = 1, eo.color = uint32_t(BLUE) << 8;
    CHECK(qc_page_open(d.d, 0, &page) == QC_OK);
    for (int i = 0; i < qc_page_line_count(page) && !plan; i++) {
      qc_line_info l;
      qc_page_get_line(page, i, &l);
      if (OLD == l.text) CHECK(qc_plan_edit(page, i, OLD.c_str(), &eo, &plan) == QC_OK);
    }
    bool done = false;
    writes = 0;
    saboteur = [&](std::string &s, int call) {
      const bool hit = inside(s, a, b);
      if (call == 0) done = hit;
    };
    qc_edit_result r{};
    const qc_status s = qc_plan_apply(plan, QC_ALLOW_COLLISION, &r);
    saboteur = nullptr;
    printf("  %s: %d %s\n", what, s, r.message ? r.message : "");
    CHECK_MSG(done, std::string(what) + ": the damage wasn't done, so nothing was tested");
    CHECK_MSG(s == (bad ? QC_ERR_VERIFY : QC_OK), std::string(what) + ": not noticed");
    CHECK(!bad || d.bytes() == before);
    qc_plan_free(plan);
    qc_page_free(page);
  };
  run("nothing", "/F1 30 Tf", "/F1 30 Tf", false);
  run("size a little off", "/F1 30 Tf", "/F1 31 Tf");
  run("size not put back", " /F1 24 Tf", " /F1 30 Tf");
  run("colour a little off", "0.50197", "0.51197");
  run("old colour", "0.10197 0.50197 0.90197 rg", "0.8     0.1     0.2     rg");
  run("colour not put back", "0.8 0.1 0.2 rg\n", "0.1 0.5 0.9 rg\n");
  run("colour put back a little off", "0.8 0.1 0.2 rg\n", "0.8 0.1 0.3 rg\n");
  run("letter spacing not put back", " 0.5 Tc", " 0.6 Tc");
  run("word spacing not put back", " 2 Tw", " 3 Tw");
  run("height not put back", " 3 Ts", " 4 Ts");
}
TEST(sabotage_file) {
  sabotage("cut in half", [](std::string &s) { return s.resize(s.size() / 2), true; });
  sabotage("empty", [](std::string &s) { return s.clear(), true; });
  sabotage("the old file again", [](std::string &s) { return s = read(dir + "/sabotage.pdf"), true; }, false);
}

}  // namespace
#endif

// ---- Fuzzing ---------------------------------------------------------------------------------------

namespace {

struct Random {
  uint64_t s;
  uint32_t operator()(uint32_t n) {
    s ^= s << 13, s ^= s >> 7, s ^= s << 17;
    return n ? uint32_t((s >> 16) % n) : 0;
  }
};

std::string mutate(std::string b, Random &r) {
  static const char *const words[] = {"99999999999", "-1", "0", "4294967296", "1e9", "/Kids", "null", "<<", ">>", "[", "]", "Tf", "Tm", "q", "BT"};
  const uint32_t kind = r(10);
  if (b.empty()) return b;
  if (kind == 0) return b.substr(0, r(uint32_t(b.size())));
  for (uint32_t k = 0, n = 1 + r(kind < 6 ? 6 : 40); k < n; k++) {
    const size_t at = r(uint32_t(b.size()));
    if (kind < 7) {
      b[at] = char(kind < 4 ? b[at] ^ (1 << r(8)) : r(256));
    } else if (kind == 7) {
      const char *w = words[r(sizeof words / sizeof *words)];
      b.replace(at, std::min(b.size() - at, strlen(w)), w);
    } else if (kind == 8) {
      size_t digit = b.find_first_of("0123456789", at);
      if (digit != std::string::npos) b[digit] = char('0' + r(10));
    } else {
      const size_t len = std::min<size_t>(r(200), b.size() - at), from = r(uint32_t(b.size() - len + 1));
      b.replace(at, len, b.substr(from, len));
    }
  }
  return b;
}

// Returns the number of saved edits, or -1 when a promise was broken.
int fuzzOne(const std::string &bytes, const char *password, Random &r) {
  Doc d(bytes, password);
  if (d.status != QC_OK) return d.d ? -1 : 0;
  int saved = 0;
  const int pages = std::min(2, d.info().page_count);
  for (int p = 0; p < pages; p++) {
    qc_page *page = nullptr;
    if (qc_page_open(d.d, p, &page) != QC_OK) continue;
    const int n = qc_page_line_count(page);
    for (int tries = 0; tries < 2 && n; tries++) {
      const int i = int(r(uint32_t(n)));
      qc_line_info l;
      qc_page_get_line(page, i, &l);
      std::string text = l.text;
      // Half of the edits change the size or colour, with or without the text.
      static const double sizes[] = {0, 0, 1, 4.7, 11, 13.3, 30, 999, 1e6, -3, NAN};
      const uint32_t kind = r(4);
      qc_edit_options eo{};
      eo.match_font_id = -1;
      if (kind >= 2) eo.size = sizes[r(sizeof sizes / sizeof *sizes)], eo.has_color = int(r(2)), eo.color = r(1 << 24) << 8;
      if (kind != 3) text += "e";
      qc_plan *plan = nullptr;
      if (qc_plan_edit(page, i, text.c_str(), &eo, &plan) != QC_OK) continue;
      const std::string before = d.bytes();
      uint8_t px[64 * 64 * 4];
      qc_plan_draw_letters(plan, 612, 792, int(r(548)), int(r(728)), px, 64, 64, 256);
      qc_page_draw_without_line(page, i, 612, 792, int(r(548)), int(r(728)), px, 64, 64, 256);
      if (d.bytes() != before) return -1;
      qc_edit_result er;
      qc_status st = qc_plan_apply(plan, 7, &er);
      if (st != QC_OK && d.bytes() != before) return -1;
      if (st == QC_OK && (er.pixels_outside || Doc(d.bytes(), password).status != QC_OK)) return -1;
      saved += st == QC_OK;
      qc_plan_free(plan);
      if (st == QC_OK) break;
    }
    qc_page_free(page);
  }
  return saved;
}

struct Progress {
  int round, saved, broken;
};

int fuzz(int rounds, uint64_t seed, int only, std::vector<std::string> files) {
  if (files.empty())
    for (auto &e : std::filesystem::directory_iterator(dir)) {
      std::string p = e.path().string();
      if (e.path().extension() == ".pdf" && !contains(p, ".want.")) files.push_back(p);
    }
  std::sort(files.begin(), files.end());
  std::vector<std::string> data;
  for (auto &f : files) data.push_back(read(f));
  auto *shared = static_cast<Progress *>(mmap(nullptr, sizeof(Progress), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0));
  int bad = 0;
  shared->saved = 0;
  // A child does the work, so that a crash or an endless loop costs one round only.
  for (int start = only >= 0 ? only : 0, stop = only >= 0 ? only + 1 : rounds; start < stop;) {
    shared->round = start;
    shared->broken = 0;
    fflush(stdout);
    pid_t child = fork();
    if (!child) {
      for (int k = start; k < stop; k++) {
        shared->round = k;
        alarm(20);
        Random r{(seed + 1) * 0x9E3779B97F4A7C15ull ^ (uint64_t(k) + 1) * 0xD1B54A32D192ED03ull};
        const size_t f = r(uint32_t(data.size()));
        const char *pw = contains(files[f], "/enc_") ? "user" : nullptr;
        const std::string m = mutate(data[f], r);
        if (only >= 0) std::ofstream("/tmp/quire-fuzz.pdf", std::ios::binary) << m;
        const int n = fuzzOne(m, pw, r);
        if (n < 0) shared->broken = 1, _exit(1);
        shared->saved += n;
      }
      _exit(0);
    }
    int status = 0;
    waitpid(child, &status, 0);
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) break;
    bad++;
    printf("round %d: %s\n", shared->round,
           shared->broken ? "broken promise" : WIFSIGNALED(status) ? strsignal(WTERMSIG(status)) : "sanitizer report or exit");
    start = shared->round + 1;
  }
  printf("%d rounds over %zu files, seed %llu: %d edits saved, %d bad rounds\n", only >= 0 ? 1 : rounds, files.size(),
         static_cast<unsigned long long>(seed), shared->saved, bad);
  return bad ? 1 : 0;
}

}  // namespace

int main(int argc, char **argv) {
  if (argc < 2) return fprintf(stderr, "usage: test_engine FIXTURES [NAME...] | --fuzz ROUNDS [--seed N] [--only ROUND] [FILE...]\n"), 2;
  dir = argv[1];
  std::vector<std::string> names(argv + 2, argv + argc);
  if (names.size() >= 2 && names[0] == "--fuzz") {
    uint64_t seed = 1;
    int only = -1;
    std::vector<std::string> files;
    for (size_t i = 2; i < names.size(); i++) {
      if (names[i] == "--seed" && i + 1 < names.size()) seed = std::stoull(names[++i]);
      else if (names[i] == "--only" && i + 1 < names.size()) only = std::stoi(names[++i]);
      else files.push_back(names[i]);
    }
    return fuzz(std::stoi(names[1]), seed, only, files);
  }
  int bad = 0, run = 0;
  for (auto &t : tests()) {
    if (!names.empty() && std::find(names.begin(), names.end(), t.name) == names.end()) continue;
    const int was = failures;
    printf("%s\n", t.name);
    fflush(stdout);
    alarm(100);
    try {
      t.run();
    } catch (std::exception &e) {
      report(false, 0, e.what());
    }
    run++;
    bad += failures > was;
  }
  printf("%d tests, %d checks, %d tests failed\n", run, checks, bad);
  if (!run) return 2;
  return bad ? 1 : skipped ? 77 : 0;
}
