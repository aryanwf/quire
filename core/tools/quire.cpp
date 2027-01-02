// Command-line front end for the engine. Prints JSON.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

#include "marks.h"
#include "forms.h"
#include "ink.h"
#include "pages.h"
#include "quire_core.h"
#include "unlock.h"

static std::string js(const char *s) {
  std::string o = "\"";
  for (const char *p = s ? s : ""; *p; p++) {
    unsigned char c = *p;
    if (c == '"' || c == '\\') {
      o += '\\';
      o += char(c);
    } else if (c < 32) {
      char b[8];
      snprintf(b, sizeof b, "\\u%04x", c);
      o += b;
    } else {
      o += char(c);
    }
  }
  return o + "\"";
}

static int usage() {
  fprintf(stderr,
          "usage: quire info FILE\n"
          "       quire lines FILE PAGE\n"
          "       quire render FILE PAGE SCALE OUT.ppm\n"
          "       quire plan FILE PAGE LINE TEXT\n"
          "       quire edit FILE PAGE LINE TEXT OUT.pdf\n"
          "       quire protection FILE\n"
          "       quire unlock FILE OUT.pdf   (reads the password from standard input)\n"
          "       quire examine FILE\n"
          "       quire pages OUT.pdf ITEMS FILE...   (ITEMS such as 0:0-4,1:z@90,0:5#0.1/0.1/0.9/0.9,blank:612x792)\n"
          "       quire marks FILE PAGE   (lists them)\n"
          "       quire marks FILE OUT.pdf CHANGE...   (each is one argument, or a line of a file given as @LIST:\n"
          "           add:KIND page=N id=ID at=X,Y,... color=RRGGBB [opacity= width= multiply=1 author= modified= text=...]\n"
          "           change page=N id=ID [at= color= opacity= width= text=...]   remove page=N id=ID\n"
          "           box=LEFT,TOP,RIGHT,BOTTOM instead of corners, / between strokes of ink, text= comes last,\n"
          "           for stamps jpeg=FILE, rgba=WxH:FILE or shape=WxH:m,X,Y,l,X,Y,c,X,Y,X,Y,X,Y,h)\n"
          "       quire mark FILE PAGE ID SCALE OUT.pam\n"
          "       quire fields FILE\n"
          "       quire fill FILE OUT.pdf NAME=VALUE...   (on or off for a check box, #N for widget N, @LIST for a file of these)\n"
          "       quire ink photo IN.pgm OUT.svg | text FONT TEXT OUT.svg | strokes IN.txt OUT.svg\n"
          "options: --password P  --font FILE[:INDEX] (repeatable)  --match FONT_ID\n"
          "         --anchor auto|left|center|right  --allow collision|signature (repeatable)\n"
          "         --size POINTS  --color RRGGBB\n"
          "         --extract   (pages: the result is a document of its own)\n"
          "         --skip   (fill: leaves out what can't be filled in)\n"
          "PAGE and LINE start at 0.\n");
  return 2;
}

static const char *const kSteps[] = {"kept", "original", "completed", "matched", "refused"};
static const char *const kKinds[] = {"text", "empty", "scan", "artwork"};
static const char *const kReasons[] = {
    "none", "type3_font", "invisible_text", "complex_script", "vertical_text", "font_not_embedded",
    "font_unreadable", "unknown_letters", "unsupported_encoding", "readers_disagree", "drawn_twice",
    "clipping_text", "alternate_text", "unsupported_content", "no_permission", "hidden_layer", "not_visible"};
static const char *const kFlags[] = {"collision", "off_page", "past_column", "signed", "not_embedded",
                                     "font_restricted", "decoration", "font_changed", "tagged", "unconfirmed"};

int main(int argc, char **argv) {
  std::vector<std::string> a, fonts;
  std::string password;
  qc_edit_options opt{};
  opt.match_font_id = -1;
  uint32_t consent = 0;
  bool extract = false, skip = false;
  for (int i = 1; i < argc; i++) {
    std::string s = argv[i];
    auto value = [&]() -> std::string { return i + 1 < argc ? argv[++i] : ""; };
    if (s == "--password") password = value();
    else if (s == "--extract") extract = true;
    else if (s == "--skip") skip = true;
    else if (s == "--font") fonts.push_back(value());
    else if (s == "--size") opt.size = atof(value().c_str());
    else if (s == "--color") opt.has_color = 1, opt.color = uint32_t(strtoul(value().c_str(), nullptr, 16)) << 8;
    else if (s == "--match") opt.match_font_id = atoi(value().c_str());
    else if (s == "--anchor") {
      std::string v = value();
      opt.anchor = v == "left" ? QC_ANCHOR_LEFT : v == "center" ? QC_ANCHOR_CENTER : v == "right" ? QC_ANCHOR_RIGHT : QC_ANCHOR_AUTO;
    } else if (s == "--allow") {
      std::string v = value();
      if (v == "collision") consent |= QC_ALLOW_COLLISION;
      else if (v == "signature") consent |= QC_ALLOW_BREAK_SIGNATURE;
      else return usage();
    } else a.push_back(s);
  }
  if (a.size() < 2) return usage();
  if (a[0] == "protection" && a.size() == 2) return protectionCommand(a[1].c_str());
  if (a[0] == "unlock" && a.size() == 3) return unlockCommand(a[1].c_str(), a[2].c_str());
  if (a[0] == "examine" && a.size() == 2) return examineCommand(a[1].c_str());
  if (a[0] == "ink") {
    const int code = inkCommand({a.begin() + 1, a.end()});
    return code == 2 ? usage() : code;
  }
  if (a[0] == "pages") {
    const int code = pagesCommand({a.begin() + 1, a.end()}, extract, consent & QC_ALLOW_BREAK_SIGNATURE);
    return code == 2 ? usage() : code;
  }
  qc_doc *doc = nullptr;
  qc_status st = qc_doc_open_file(a[1].c_str(), password.empty() ? nullptr : password.c_str(), &doc);
  if (st != QC_OK) {
    printf("{\"status\":%d,\"message\":%s}\n", st, js(qc_status_text(st)).c_str());
    return 1;
  }
  qc_doc_info info;
  qc_doc_get_info(doc, &info);
  int code = 0;
  if (a[0] == "info") {
    printf("{\"status\":0,\"pages\":%d,\"encrypted\":%s,\"can_edit\":%s,\"signed\":%s}\n", info.page_count,
           info.is_encrypted ? "true" : "false", info.can_edit ? "true" : "false", info.is_signed ? "true" : "false");
  } else if (a[0] == "render" && a.size() == 5) {
    double w, h, scale = atof(a[3].c_str());
    if (qc_page_size(doc, atoi(a[2].c_str()), &w, &h, nullptr) != QC_OK) return usage();
    int pw = int(w * scale), ph = int(h * scale);
    std::vector<uint8_t> px(size_t(pw) * ph * 4);
    if (qc_page_render(doc, atoi(a[2].c_str()), scale, px.data(), pw, ph, pw * 4) != QC_OK) return 1;
    std::ofstream f(a[4], std::ios::binary);
    f << "P6\n" << pw << " " << ph << "\n255\n";
    for (size_t i = 0; i < px.size(); i += 4) f.write(reinterpret_cast<char *>(&px[i]), 3);
  } else if (a[0] == "marks" && a.size() == 3) {
    code = listMarksCommand(doc, atoi(a[2].c_str()));
  } else if (a[0] == "marks" && a.size() > 3) {
    code = changeMarksCommand(doc, a[2], {a.begin() + 3, a.end()}, consent);
    if (code == 2) usage();
  } else if (a[0] == "mark" && a.size() == 6) {
    code = drawMarkCommand(doc, atoi(a[2].c_str()), a[3], atof(a[4].c_str()), a[5]);
  } else if (a[0] == "lines" && a.size() == 3) {
    qc_page *page = nullptr;
    if (qc_page_open(doc, atoi(a[2].c_str()), &page) != QC_OK) return 1;
    printf("{\"status\":0,\"kind\":\"%s\",\"lines\":[", kKinds[qc_page_get_kind(page)]);
    for (int i = 0; i < qc_page_line_count(page); i++) {
      qc_line_info l;
      qc_page_get_line(page, i, &l);
      printf("%s\n{\"line\":%d,\"text\":%s,\"font\":%s,\"size\":%.3f,\"color\":\"%08X\",\"angle\":%.2f,"
             "\"bounds\":[%.2f,%.2f,%.2f,%.2f],\"baseline\":[%.3f,%.3f],\"runs\":%d,\"editable\":%s,"
             "\"reason\":\"%s\",\"detail\":%s}",
             i ? "," : "", i, js(l.text).c_str(), js(l.font_name).c_str(), l.font_size, l.color_rgba, l.angle,
             l.bounds.x0, l.bounds.y0, l.bounds.x1, l.bounds.y1, l.baseline_x, l.baseline_y, l.run_count,
             l.editable ? "true" : "false", kReasons[l.reason], js(l.detail).c_str());
    }
    printf("]}\n");
    qc_page_free(page);
  } else if (a[0] == "fields" && a.size() == 2) {
    code = fieldsCommand(doc);
  } else if ((a[0] == "plan" && a.size() == 5) || (a[0] == "edit" && a.size() == 6) || (a[0] == "fill" && a.size() > 3)) {
    for (auto &f : fonts) {
      int index = 0;
      std::string path = f;
      if (size_t c = f.rfind(':'); c != std::string::npos) index = atoi(f.c_str() + c + 1), path = f.substr(0, c);
      std::ifstream in(path, std::ios::binary);
      std::string b{std::istreambuf_iterator<char>(in), {}};
      if (qc_doc_add_font(doc, reinterpret_cast<const uint8_t *>(b.data()), b.size(), index) < 0)
        fprintf(stderr, "can't read font %s\n", f.c_str());
    }
    if (a[0] == "fill") {
      code = fillCommand(doc, {a.begin() + 2, a.end()}, opt.match_font_id, consent, skip);
      qc_doc_free(doc);
      return code == 2 ? usage() : code;
    }
    qc_page *page = nullptr;
    if (qc_page_open(doc, atoi(a[2].c_str()), &page) != QC_OK) return 1;
    qc_plan *plan = nullptr;
    st = qc_plan_edit(page, atoi(a[3].c_str()), a[4].c_str(), &opt, &plan);
    if (st != QC_OK) {
      printf("{\"status\":%d,\"message\":%s}\n", st, js(qc_status_text(st)).c_str());
      return 1;
    }
    qc_plan_info pi;
    qc_plan_get_info(plan, &pi);
    printf("{\"can_apply\":%s,\"plan_message\":%s,\"width_change\":%.3f,\"anchor\":%d,\"needs_consent\":%d,\"flags\":[",
           pi.can_apply ? "true" : "false", js(pi.message).c_str(), pi.width_change, pi.anchor, pi.needs_consent);
    bool first = true;
    for (int i = 0; i < 10; i++)
      if (pi.flags >> i & 1) printf("%s\"%s\"", first ? "" : ",", kFlags[i]), first = false;
    printf("],\"letters\":[");
    first = true;
    for (int i = 0; i < pi.letter_count; i++) {
      qc_letter l;
      qc_plan_get_letter(plan, i, &l);
      if (l.step == QC_STEP_KEPT) continue;
      printf("%s{\"text\":%s,\"step\":\"%s\",\"font\":%s,\"detail\":%s}", first ? "" : ",", js(l.text).c_str(),
             kSteps[l.step], js(l.font_name).c_str(), js(l.detail).c_str());
      first = false;
    }
    printf("],\"candidates\":[");
    for (int i = 0; i < pi.candidate_count; i++) {
      qc_candidate c;
      qc_plan_get_candidate(plan, i, &c);
      printf("%s{\"id\":%d,\"font\":%s,\"score\":%.4f,\"shape\":%.4f,\"width\":%.4f,\"weight\":%.4f,\"slant\":%.4f,"
             "\"x_height\":%.4f,\"covers_all\":%s,\"allowed\":%s,\"detail\":%s}",
             i ? "," : "", c.font_id, js(c.font_name).c_str(), c.score, c.shape, c.width, c.weight, c.slant,
             c.x_height, c.covers_all ? "true" : "false", c.allowed ? "true" : "false", js(c.detail).c_str());
    }
    printf("]");
    if (a[0] == "edit") {
      qc_edit_result r;
      st = qc_plan_apply(plan, consent, &r);
      if (st == QC_OK && qc_doc_save_file(doc, a[5].c_str()) != QC_OK) st = QC_ERR_FILE;
      printf(",\"status\":%d,\"message\":%s,\"letters_checked\":%d,\"pixels_changed\":%d,\"pixels_outside\":%d", st,
             js(st == QC_ERR_FILE ? qc_status_text(st) : r.message).c_str(), r.letters_checked, r.pixels_changed,
             r.pixels_outside);
      code = st == QC_OK ? 0 : 1;
    } else {
      printf(",\"status\":0");
      code = pi.can_apply ? 0 : 1;
    }
    printf("}\n");
    qc_plan_free(plan);
    qc_page_free(page);
  } else {
    code = usage();
  }
  qc_doc_free(doc);
  return code;
}
