// "protection" and "unlock" commands. Everything printed here is ASCII from
// the engine, without quotes, so it needs no escaping.
#include "unlock.h"

#include <signal.h>
#include <termios.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <initializer_list>

#include "quire_core.h"

static const char *const kStates[] = {"none", "password", "restricted", "unsupported", "damaged"};
static const char *const kCiphers[] = {"none", "rc4", "aes", "unknown"};
static const char *const kForbids[] = {"printing", "printing_well", "changes", "copying", "comments", "forms",
                                       "page_changes"};
static const char *const kStatuses[] = {
    "ok",         "argument",  "wrong_password", "needs_owner_password", "not_encrypted", "unsupported", "damaged",
    "cant_read", "cant_write", "disk_full",      "output_exists",        "check_failed",  "cancelled",   "internal"};

static const char *yes(int v) { return v ? "true" : "false"; }

int protectionCommand(const char *path) {
  qc_protection p;
  qc_status st = qc_protection_read(path, &p);
  if (st != QC_OK) {
    printf("{\"status\":%d,\"message\":\"%s\"}\n", st,
           st == QC_ERR_FILE ? "This file can't be opened." : qc_status_text(st));
    return 1;
  }
  printf("{\"status\":0,\"state\":\"%s\",\"cipher\":\"%s\",\"key_bits\":%d,\"revision\":%d,\"handler\":\"%s\",\"forbids\":[",
         kStates[p.state], kCiphers[p.cipher], p.key_bits, p.revision, p.handler);
  bool first = true;
  for (int i = 0; i < 7; i++)
    if (p.forbids >> i & 1) printf("%s\"%s\"", first ? "" : ",", kForbids[i]), first = false;
  printf("],\"metadata_encrypted\":%s,\"attachments_only\":%s,\"owner_password_empty\":%s,\"needed_repair\":%s,"
         "\"signed\":%s,\"pages\":%d,\"message\":\"%s\"}\n",
         yes(p.metadata_encrypted), yes(p.attachments_only), yes(p.owner_password_empty), yes(p.needed_repair),
         p.is_signed < 0 ? "null" : yes(p.is_signed), p.page_count, p.message);
  return 0;
}

static volatile sig_atomic_t gSignal = 0;

// Reads one line from standard input, unbuffered, so no copy stays in stdio.
static ssize_t readPassword(char *to, size_t size) {
  termios before, quiet;
  static const int kStops[] = {SIGINT, SIGTERM, SIGHUP};
  struct sigaction catcher = {}, old[3];
  bool terminal = isatty(0) && tcgetattr(0, &before) == 0;
  if (terminal) {
    // Leaving has to turn the echo back on first.
    catcher.sa_handler = [](int s) { gSignal = s; };
    for (int i = 0; i < 3; i++) sigaction(kStops[i], &catcher, &old[i]);
    quiet = before;
    quiet.c_lflag &= ~tcflag_t(ECHO);
    tcsetattr(0, TCSAFLUSH, &quiet);
    fputs("Password: ", stderr);
  }
  size_t n = 0;
  bool ok = true;
  for (;;) {
    char c;
    ssize_t got = read(0, &c, 1);
    if (got < 0 && errno == EINTR && !gSignal) continue;
    if (got < 0) ok = false;
    if (got <= 0 || c == '\n') break;
    if (n == size) {
      ok = false;
      break;
    }
    to[n++] = c;
  }
  if (n && to[n - 1] == '\r') n--;
  if (terminal) {
    tcsetattr(0, TCSAFLUSH, &before);
    fputc('\n', stderr);
    for (int i = 0; i < 3; i++) sigaction(kStops[i], &old[i], nullptr);
    if (gSignal) raise(gSignal);
  }
  return ok ? ssize_t(n) : -1;
}

int unlockCommand(const char *path, const char *output) {
  char password[4096];
  ssize_t n = readPassword(password, sizeof password);
  qc_unlock_result r{};
  if (n >= 0) qc_unlock_file(path, output, reinterpret_cast<uint8_t *>(password), size_t(n), nullptr, nullptr, &r);
  for (volatile char *p = password; p < password + sizeof password; p++) *p = 0;
  if (n < 0) {
    fputs("can't read the password from standard input\n", stderr);
    return 2;
  }
  const char *matched = r.matched == (QC_MATCHED_OPEN | QC_MATCHED_OWNER) ? "both"
                        : r.matched == QC_MATCHED_OWNER                  ? "owner"
                        : r.matched == QC_MATCHED_OPEN                   ? "open"
                                                                         : "none";
  printf("{\"status\":\"%s\",\"matched\":\"%s\",\"signed\":%s,\"damaged\":%s,\"attachments_unchecked\":%s,\"pages_checked\":%d,"
         "\"objects_checked\":%d,\"attachments_checked\":%d,\"message\":\"%s\"}\n",
         kStatuses[r.status], matched, yes(r.warnings & QC_UNLOCK_WARN_SIGNED),
         yes(r.warnings & QC_UNLOCK_WARN_DAMAGED), yes(r.warnings & QC_UNLOCK_WARN_ATTACHMENTS), r.pages_checked,
         r.objects_checked, r.attachments_checked, r.message);
  return r.status == QC_UNLOCK_OK ? 0 : 1;
}
