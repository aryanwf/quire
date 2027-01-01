// "marks" and "mark" commands.
#include "marks.h"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iterator>
#include <sstream>

#include "quire_marks.h"

static const char *const kKinds[] = {"other", "highlight", "underline", "strikeout", "squiggly", "ink", "line", "arrow", "rectangle", "ellipse", "note", "stamp"};
static const char *const kSignatures[] = {"unsigned", "kept", "broken"};

static std::string js(const char *s) {
  std::string o = "\"";
  for (const char *p = s ? s : ""; *p; p++) {
    const unsigned char c = (unsigned char)(*p);
    char b[8];
    if (c == '"' || c == '\\') o += '\\', o += char(c);
    else if (c < 32) snprintf(b, sizeof b, "\\u%04x", c), o += b;
    else o += char(c);
  }
  return o + "\"";
}
static const char *yes(int v) { return v ? "true" : "false"; }

int listMarksCommand(qc_doc *doc, int page) {
  qc_marks_permissions p;
  qc_marks_examine(doc, &p);
  qc_marks *marks = nullptr;
  const qc_status st = qc_marks_open(doc, page, &marks);
  printf("{\"status\":%d,\"can_mark\":%s,\"signature\":\"%s\",\"message\":%s,\"marks\":[", st, yes(p.can_mark), kSignatures[p.signature], js(p.message).c_str());
  for (int i = 0; i < qc_marks_count(marks); i++) {
    qc_mark_info m;
    qc_marks_get(marks, i, &m);
    printf("%s\n{\"id\":%s,\"kind\":\"%s\",\"subtype\":%s,\"color\":\"%06X\",\"opacity\":%.4g,\"width\":%.4g,\"multiply\":%s,\"bounds\":[%.3f,%.3f,%.3f,%.3f],\"text\":%s,\"author\":%s,"
           "\"modified\":%.0f,\"can\":\"%s%s%s%s%s\",\"replies\":%d,\"is_reply\":%s,\"points\":[",
           i ? "," : "", js(m.mark.id).c_str(), kKinds[m.mark.kind], js(m.subtype).c_str(), m.mark.color >> 8, m.mark.opacity, m.mark.width, yes(m.mark.multiply), m.bounds.x0,
           m.bounds.y0, m.bounds.x1, m.bounds.y1, js(m.mark.text).c_str(), js(m.mark.author).c_str(), m.mark.modified, m.can_move ? "m" : "", m.can_resize ? "r" : "",
           m.can_recolor ? "c" : "", m.can_write ? "w" : "", m.can_delete ? "d" : "", m.reply_count, yes(m.is_reply));
    for (int k = 0; k < m.mark.point_count; k++) printf("%s%.3f,%.3f", k ? "," : "", m.mark.points[k].x, m.mark.points[k].y);
    printf("],\"lengths\":[");
    for (int k = 0; k < m.mark.length_count; k++) printf("%s%d", k ? "," : "", m.mark.lengths[k]);
    printf("]}");
  }
  printf("]}\n");
  qc_marks_free(marks);
  return st == QC_OK ? 0 : 1;
}

namespace {

struct Change {
  qc_mark_change c{};
  std::string id, text, author, image;
  std::vector<qc_point> points;
  std::vector<int> lengths;
  std::vector<qc_ink_step> steps;
};

std::vector<double> numbers(const std::string &s) {
  std::vector<double> out;
  const char *p = s.c_str();
  for (char *end; *p; p = *end ? end + 1 : end) {
    out.push_back(strtod(p, &end));
    if (end == p) return {};
  }
  return out;
}

bool parse(const std::string &line, Change &o) {
  std::istringstream in(line);
  std::string word;
  in >> word;
  qc_mark &m = o.c.mark;
  m.opacity = 1, m.width = 2;
  if (word == "remove") {
    o.c.action = QC_MARK_REMOVE;
  } else if (word == "change") {
    o.c.action = QC_MARK_CHANGE;
  } else {
    if (word.compare(0, 4, "add:") != 0) return false;
    for (int k = QC_MARK_HIGHLIGHT; k <= QC_MARK_STAMP; k++)
      if (word.substr(4) == kKinds[k]) m.kind = qc_mark_kind(k);
    if (!m.kind) return false;
  }
  while (in >> word) {
    const size_t eq = word.find('=');
    if (eq == std::string::npos) return false;
    const std::string key = word.substr(0, eq);
    std::string value = word.substr(eq + 1);
    if (key == "page") o.c.page = atoi(value.c_str());
    else if (key == "id") o.id = value;
    else if (key == "at") {  // strokes of ink are separated by slashes
      o.c.fields |= QC_MARK_SHAPE;
      std::istringstream strokes(value);
      for (std::string part; std::getline(strokes, part, '/');) {
        const auto v = numbers(part);
        if (v.empty() || v.size() % 2) return false;
        for (size_t i = 0; i < v.size(); i += 2) o.points.push_back({v[i], v[i + 1]});
        o.lengths.push_back(int(v.size() / 2));
      }
    } else if (key == "box") {  // upright corners for text marks and stamps; can be repeated
      o.c.fields |= QC_MARK_SHAPE;
      const auto v = numbers(value);
      if (v.size() != 4) return false;
      for (qc_point p : {qc_point{v[0], v[1]}, qc_point{v[2], v[1]}, qc_point{v[2], v[3]}, qc_point{v[0], v[3]}}) o.points.push_back(p);
    } else if (key == "color") m.color = uint32_t(strtoul(value.c_str(), nullptr, 16)) << 8, o.c.fields |= QC_MARK_COLOR;
    else if (key == "opacity") m.opacity = atof(value.c_str()), o.c.fields |= QC_MARK_COLOR;
    else if (key == "width") m.width = atof(value.c_str()), o.c.fields |= QC_MARK_WIDTH;
    else if (key == "multiply") m.multiply = atoi(value.c_str());
    else if (key == "modified") m.modified = atof(value.c_str());
    else if (key == "author") o.author = value;
    else if (key == "jpeg" || key == "rgba") {  // rgba=WIDTHxHEIGHT:FILE
      if (key == "rgba") {
        int n = 0;
        if (sscanf(value.c_str(), "%dx%d:%n", &m.image_width, &m.image_height, &n) != 2 || !n) return false;
        value = value.substr(size_t(n));
      }
      std::ifstream f(value, std::ios::binary);
      o.image.assign(std::istreambuf_iterator<char>(f), {});
      if (o.image.empty()) return false;
    } else if (key == "shape") {  // WIDTHxHEIGHT:m,X,Y,l,X,Y,c,X,Y,X,Y,X,Y,h
      int n = 0;
      if (sscanf(value.c_str(), "%lfx%lf:%n", &m.box_width, &m.box_height, &n) != 2 || !n) return false;
      std::istringstream parts(value.substr(size_t(n)));
      std::string part;
      while (std::getline(parts, part, ',')) {
        const size_t verb = std::string("mlch").find(part);
        if (verb == std::string::npos || part.size() != 1) return false;
        qc_ink_step s{};
        s.verb = qc_ink_verb(verb);
        for (int i = 0, k = s.verb == QC_INK_CURVE ? 3 : s.verb == QC_INK_CLOSE ? 0 : 1; i < k; i++) {
          std::string x, y;
          if (!std::getline(parts, x, ',') || !std::getline(parts, y, ',')) return false;
          s.x[i] = atof(x.c_str()), s.y[i] = atof(y.c_str());
        }
        o.steps.push_back(s);
      }
    } else if (key == "text") {  // the rest of the line
      std::string rest;
      std::getline(in, rest);
      o.text = value + rest;
      o.c.fields |= QC_MARK_TEXT;
    } else {
      return false;
    }
  }
  return true;
}

}  // namespace

int changeMarksCommand(qc_doc *doc, const std::string &out, const std::vector<std::string> &arguments, uint32_t consent) {
  std::vector<std::string> lines;
  for (auto &a : arguments) {
    if (a[0] != '@') {
      lines.push_back(a);
      continue;
    }
    std::ifstream f(a.substr(1));
    for (std::string line; std::getline(f, line);)
      if (!line.empty()) lines.push_back(line);
  }
  std::deque<Change> changes;
  std::vector<qc_mark_change> all;
  for (auto &line : lines) {
    Change &o = changes.emplace_back();
    if (!parse(line, o)) {
      fprintf(stderr, "can't read: %s\n", line.c_str());
      return 2;
    }
    qc_mark &m = o.c.mark;
    m.id = o.id.c_str(), m.text = o.text.c_str(), m.author = o.author.c_str();
    m.points = o.points.data(), m.point_count = int(o.points.size());
    m.lengths = o.lengths.data(), m.length_count = int(o.lengths.size());
    m.steps = o.steps.data(), m.step_count = int(o.steps.size());
    m.image = reinterpret_cast<const uint8_t *>(o.image.data()), m.image_size = o.image.size();
    all.push_back(o.c);
  }
  qc_marks_result r;
  const auto start = std::chrono::steady_clock::now();
  qc_status st = qc_marks_apply(doc, all.data(), int(all.size()), consent, &r);
  const double seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
  if (st == QC_OK && qc_doc_save_file(doc, out.c_str()) != QC_OK) st = QC_ERR_FILE;
  printf("{\"status\":%d,\"signature\":\"%s\",\"marks_checked\":%d,\"pages_compared\":%d,\"pixels_outside\":%d,\"replies_removed\":%d,\"failed_change\":%d,\"seconds\":%.4f,\"message\":%s}\n", st,
         kSignatures[r.signature], r.marks_checked, r.pages_compared, r.pixels_outside, r.replies_removed, r.failed_change, seconds,
         js(st == QC_ERR_FILE ? qc_status_text(st) : r.message).c_str());
  return st == QC_OK ? 0 : 1;
}

int drawMarkCommand(qc_doc *doc, int page, const std::string &id, double scale, const std::string &out) {
  qc_marks *marks = nullptr;
  qc_marks_open(doc, page, &marks);
  int code = 1;
  for (int i = 0; i < qc_marks_count(marks); i++) {
    qc_mark_info m;
    qc_marks_get(marks, i, &m);
    if (id != m.mark.id) continue;
    const int w = int((m.bounds.x1 - m.bounds.x0) * scale + 0.5), h = int((m.bounds.y1 - m.bounds.y0) * scale + 0.5);
    std::vector<uint8_t> px(size_t(w > 0 ? w : 0) * size_t(h > 0 ? h : 0) * 4);
    if (qc_mark_draw(doc, page, id.c_str(), px.data(), w, h, w * 4) != QC_OK) break;
    for (size_t k = 0; k < px.size(); k += 4) std::swap(px[k], px[k + 2]);
    std::ofstream f(out, std::ios::binary);
    f << "P7\nWIDTH " << w << "\nHEIGHT " << h << "\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n";
    f.write(reinterpret_cast<const char *>(px.data()), std::streamsize(px.size()));
    code = 0;
  }
  qc_marks_free(marks);
  return code;
}
