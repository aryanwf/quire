// "fields" and "fill" commands.
#include "forms.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>

#include "quire_forms.h"

static const char *const kKinds[] = {"none", "fields", "with_xfa", "only_xfa"};
static const char *const kTypes[] = {"text", "checkbox", "radio", "dropdown", "list", "signature", "button"};
static const char *const kFieldFlags[] = {"read_only", "required", "multiline", "comb", "password", "rich_text", "custom_text", "multi_select",
                                          "calculated", "formatted", "locked", "signed", "no_toggle_off", "auto_size"};
static const char *const kFillFlags[] = {"breaks_signature", "appended", "drops_xfa", "drops_usage_rights", "font_changed", "not_embedded", "too_long", "scripts"};
static const char *const kSteps[] = {"kept", "original", "completed", "matched", "refused"};

static std::string js(const std::string &s) {
  std::string o = "\"";
  for (unsigned char c : s) {
    char b[8];
    if (c == '"' || c == '\\') o += '\\', o += char(c);
    else if (c < 32) snprintf(b, sizeof b, "\\u%04x", c), o += b;
    else o += char(c);
  }
  return o + "\"";
}

template <size_t N>
static std::string names(uint32_t flags, const char *const (&all)[N]) {
  std::string o = "[";
  for (size_t i = 0; i < N; i++)
    if (flags >> i & 1) o += (o.size() > 1 ? ",\"" : "\"") + std::string(all[i]) + "\"";
  return o + "]";
}

static qc_form *openForm(qc_doc *doc, qc_form_info &info) {
  qc_form *form = nullptr;
  if (const qc_status st = qc_form_open(doc, &form); st != QC_OK) {
    printf("{\"status\":%d,\"message\":%s}\n", st, js(qc_doc_last_error(doc)).c_str());
    return nullptr;
  }
  qc_form_get_info(form, &info);
  return form;
}

int fieldsCommand(qc_doc *doc) {
  qc_form_info info;
  qc_form *form = openForm(doc, info);
  if (!form) return 1;
  printf("{\"status\":0,\"kind\":\"%s\",\"can_fill\":%s,\"has_scripts\":%s,\"message\":%s,\"widgets\":[", kKinds[info.kind], info.can_fill ? "true" : "false",
         info.has_scripts ? "true" : "false", js(info.message).c_str());
  for (int i = 0; i < info.widget_count; i++) {
    qc_widget_info w;
    qc_form_get_widget(form, i, &w);
    printf("%s\n{\"widget\":%d,\"field\":%d,\"page\":%d,\"type\":\"%s\",\"flags\":%s,\"can_fill\":%s,\"detail\":%s,\"name\":%s,\"label\":%s,"
           "\"bounds\":[%.2f,%.2f,%.2f,%.2f],\"view\":[%.2f,%.2f,%.2f,%.2f],\"rotation\":%d,\"value\":%s,\"on\":%s,\"choice\":%s,\"max_length\":%d,"
           "\"alignment\":%d,\"font\":%s,\"size\":%.3f,\"color\":\"%08X\",\"padding\":%.2f,\"options\":[",
           i ? "," : "", i, w.field, w.page, kTypes[w.type], names(w.flags, kFieldFlags).c_str(), w.can_fill ? "true" : "false", js(w.detail).c_str(),
           js(w.name).c_str(), js(w.label).c_str(), w.bounds.x0, w.bounds.y0, w.bounds.x1, w.bounds.y1, w.view.x0, w.view.y0, w.view.x1, w.view.y1,
           w.rotation, js(w.value).c_str(), w.is_on ? "true" : "false", js(w.choice).c_str(), w.max_length, w.alignment, js(w.font_name).c_str(),
           w.font_size, w.color_rgba, w.padding);
    for (int o = 0; o < w.option_count; o++) {
      const char *text;
      int selected;
      qc_form_get_option(form, i, o, &text, &selected);
      printf("%s[%s,%s]", o ? "," : "", js(text).c_str(), selected ? "true" : "false");
    }
    printf("]}");
  }
  printf("]}\n");
  qc_form_free(form);
  return 0;
}

int fillCommand(qc_doc *doc, const std::vector<std::string> &a, int matchFont, uint32_t consent, bool skip) {
  if (a.size() < 2) return 2;
  // "@FILE" stands for lines of a file, in which \n is a line break.
  std::vector<std::string> wishes;
  for (size_t i = 1; i < a.size(); i++) {
    if (a[i][0] != '@') {
      wishes.push_back(a[i]);
      continue;
    }
    std::ifstream f(a[i].substr(1));
    for (std::string line; std::getline(f, line);) {
      for (size_t at = 0; (at = line.find("\\n", at)) != std::string::npos;) line.replace(at, 2, "\n");
      wishes.push_back(line);
    }
  }
  qc_form_info info;
  qc_form *form = openForm(doc, info);
  if (!form) return 1;
  std::vector<qc_field_change> changes;
  std::deque<std::string> texts;
  std::deque<std::vector<int>> lists;
  std::string problem;
  for (auto &wish : wishes) {
    const size_t equals = wish.find('=');
    if (equals == std::string::npos) {
      qc_form_free(form);
      return 2;
    }
    const std::string name = wish.substr(0, equals), value = wish.substr(equals + 1);
    qc_field_change c{-1, nullptr, 0, nullptr, 0};
    qc_widget_info w{};
    for (int i = 0; i < info.widget_count && c.widget < 0; i++) {
      qc_form_get_widget(form, i, &w);
      // A radio button is named by its choice.
      if (name[0] == '#' ? atoi(name.c_str() + 1) == i : name == w.name && (w.type != QC_FIELD_RADIO || value == w.choice || (value == "off" && w.is_on)))
        c.widget = i;
    }
    if (c.widget < 0) {
      problem = "There is no field " + name + (value.empty() ? "." : " with the choice " + value + ".");
      break;
    }
    if (w.type == QC_FIELD_CHECKBOX || w.type == QC_FIELD_RADIO) {
      c.is_on = value != "off" && !value.empty();
    } else if (w.type == QC_FIELD_LIST && value.find('|') != std::string::npos) {
      auto &picked = lists.emplace_back();
      for (size_t at = 0; at <= value.size();) {
        const size_t bar = std::min(value.find('|', at), value.size());
        for (int o = 0; o < w.option_count; o++) {
          const char *text;
          qc_form_get_option(form, c.widget, o, &text, nullptr);
          if (value.compare(at, bar - at, text) == 0) picked.push_back(o);
        }
        at = bar + 1;
      }
      c.options = picked.data();
      c.option_count = int(picked.size());
    } else {
      c.text = texts.emplace_back(value).c_str();
    }
    changes.push_back(c);
  }
  int code = 1;
  qc_fill *fill = nullptr;
  std::string skipped;
  for (size_t i = 0; skip && i < changes.size();) {
    qc_fill_info p{};
    std::string why;
    if (qc_form_plan(form, &changes[i], 1, matchFont, &fill) == QC_OK) qc_fill_get_info(fill, &p), why = p.message;
    qc_fill_free(fill);
    fill = nullptr;
    if (p.can_apply) {
      i++;
      continue;
    }
    skipped += (skipped.empty() ? "[" : ",[") + std::to_string(changes[i].widget) + "," + js(why) + "]";
    changes.erase(changes.begin() + long(i));
  }
  if (!problem.empty()) {
    printf("{\"status\":%d,\"message\":%s}\n", QC_ERR_ARGUMENT, js(problem).c_str());
  } else if (const qc_status st = qc_form_plan(form, changes.data(), int(changes.size()), matchFont, &fill); st != QC_OK) {
    printf("{\"status\":%d,\"message\":%s}\n", st, js(st == QC_ERR_INTERNAL ? qc_doc_last_error(doc) : qc_status_text(st)).c_str());
  } else {
    qc_fill_info p;
    qc_fill_get_info(fill, &p);
    printf("{\"skipped\":[%s],\"can_apply\":%s,\"plan_message\":%s,\"needs_consent\":%u,\"flags\":%s,\"letters\":[", skipped.c_str(),
           p.can_apply ? "true" : "false", js(p.message).c_str(), p.needs_consent, names(p.flags, kFillFlags).c_str());
    std::string last;
    for (int i = 0; i < p.letter_count; i++) {
      qc_letter l;
      qc_fill_get_letter(fill, i, &l);
      // Only what differs from the letter before.
      const std::string now = std::string("\"step\":\"") + kSteps[l.step] + "\",\"font\":" + js(l.font_name) + ",\"detail\":" + js(l.detail);
      if (now != last) printf("%s{\"text\":%s,%s}", last.empty() ? "" : ",", js(l.text).c_str(), now.c_str());
      last = now;
    }
    printf("],\"candidates\":[");
    for (int i = 0; i < p.candidate_count; i++) {
      qc_candidate c;
      qc_fill_get_candidate(fill, i, &c);
      printf("%s{\"id\":%d,\"font\":%s,\"score\":%.4f,\"covers_all\":%s}", i ? "," : "", c.font_id, js(c.font_name).c_str(), c.score, c.covers_all ? "true" : "false");
    }
    qc_edit_result r;
    qc_status done = qc_fill_apply(fill, consent, &r);
    if (done == QC_OK && qc_doc_save_file(doc, a[0].c_str()) != QC_OK) done = QC_ERR_FILE;
    printf("],\"status\":%d,\"message\":%s,\"letters_checked\":%d,\"pages_compared\":%d,\"pixels_changed\":%d,\"pixels_outside\":%d}\n", done,
           js(done == QC_ERR_FILE ? qc_doc_last_error(doc) : r.message).c_str(), r.letters_checked, r.pages_compared, r.pixels_changed, r.pixels_outside);
    code = done == QC_OK ? 0 : 1;
  }
  qc_fill_free(fill);
  qc_form_free(form);
  return code;
}
