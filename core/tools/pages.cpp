// "examine" and "pages" commands.
#include "pages.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "quire_pages.h"

static const char *const kStatuses[] = {"ok",        "argument",   "cant_read", "damaged",       "password",     "permission", "needs_consent", "no_pages",
                                        "unsupported", "cant_write", "disk_full", "output_exists", "check_failed", "cancelled",  "internal"};
static const char *const kWarnings[] = {"signed", "damaged", "links", "attachments", "fields", "xfa", "tags", "cropped"};

static const char *yes(int v) { return v ? "true" : "false"; }

int examineCommand(const char *path) {
  qc_pages_info i;
  const qc_status st = qc_pages_examine(path, &i);
  printf("{\"status\":%d,\"pages\":%d,\"can_change\":%s,\"can_crop\":%s,\"can_copy\":%s,\"restricted\":%s,\"signed\":%s,\"needed_repair\":%s}\n", st,
         i.page_count, yes(i.can_change), yes(i.can_crop), yes(i.can_copy), yes(i.is_restricted), yes(i.is_signed), yes(i.needed_repair));
  return st == QC_OK ? 0 : 1;
}

// SOURCE:PAGE[-PAGE][@TURN][#LEFT/TOP/RIGHT/BOTTOM or #all], or blank:WIDTHxHEIGHT[@TURN]. "z" is the last page; a
// range can run backwards.
static bool parse(const std::string &text, const std::vector<std::string> &files, std::vector<qc_page_item> &items) {
  qc_page_item item{};
  const char *s = text.c_str();
  char *end;
  int from = 0, to = 0;
  if (strncmp(s, "blank:", 6) == 0) {
    item.source = QC_BLANK_PAGE;
    item.width = strtod(s + 6, &end);
    if (*end != 'x') return false;
    item.height = strtod(end + 1, &end);
    s = end;
  } else {
    item.source = int(strtol(s, &end, 10));
    if (end == s || *end != ':' || item.source < 0 || size_t(item.source) >= files.size()) return false;
    s = end + 1;
    auto page = [&](int &out) {
      if (*s == 'z') {
        qc_pages_info info;
        qc_pages_examine(files[size_t(item.source)].c_str(), &info);
        out = info.page_count - 1, s++;
        return true;
      }
      out = int(strtol(s, &end, 10));
      const bool ok = end != s;
      s = end;
      return ok;
    };
    if (!page(from)) return false;
    to = from;
    if (*s == '-' && (s++, !page(to))) return false;
  }
  if (*s == '@') item.turn = int(strtol(s + 1, &end, 10)), s = end;
  if (strcmp(s, "#all") == 0) item.crop = QC_CROP_NONE, s += 4;
  else if (*s == '#') {
    item.crop = QC_CROP_SET;
    if (sscanf(s, "#%lf/%lf/%lf/%lf", &item.left, &item.top, &item.right, &item.bottom) != 4) return false;
    s += strlen(s);
  }
  if (*s) return false;
  for (int p = from;; p += from <= to ? 1 : -1) {
    item.page = p;
    items.push_back(item);
    if (p == to || item.source < 0) return true;
  }
}

int pagesCommand(const std::vector<std::string> &a, bool extract, bool breakSignature) {
  if (a.size() < 3) return 2;
  const std::vector<std::string> files(a.begin() + 2, a.end());
  std::vector<qc_page_item> items;
  for (size_t at = 0; at < a[1].size();) {
    const size_t comma = std::min(a[1].find(',', at), a[1].size());
    if (!parse(a[1].substr(at, comma - at), files, items)) return 2;
    at = comma + 1;
  }
  std::vector<const char *> paths;
  for (auto &f : files) paths.push_back(f.c_str());
  qc_pages_result r;
  qc_pages_write(paths.data(), int(paths.size()), items.data(), int(items.size()), a[0].c_str(),
                 (extract ? QC_PAGES_EXTRACT : 0u) | (breakSignature ? QC_PAGES_BREAK_SIGNATURE : 0u), nullptr, nullptr, &r);
  printf("{\"status\":\"%s\",\"source\":%d,\"pages_checked\":%d,\"links_checked\":%d,\"warnings\":[", kStatuses[r.status], r.source,
         r.pages_checked, r.links_checked);
  bool first = true;
  for (int i = 0; i < 8; i++)
    if (r.warnings >> i & 1) printf("%s\"%s\"", first ? "" : ",", kWarnings[i]), first = false;
  printf("],\"message\":\"%s\"}\n", r.message);
  return r.status == QC_PAGES_OK ? 0 : 1;
}
