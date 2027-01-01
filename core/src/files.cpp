#include "files.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <random>
#include <vector>

using namespace qc;

namespace {

struct File {
  explicit File(int f) : fd(f) {}
  ~File() {
    if (fd >= 0) close(fd);
  }
  File(const File &) = delete;
  File &operator=(const File &) = delete;
  int fd;
};

Bytes readAll(const char *path) {
  // Without O_NONBLOCK, opening a pipe would wait for a writer.
  File file(open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK));
  const int fd = file.fd;
  if (fd < 0) return nullptr;
  auto out = std::make_shared<std::string>();
  struct stat st;
  bool ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode);
  if (ok) out->resize(size_t(st.st_size));
  for (size_t at = 0; ok && at < out->size();) {
    ssize_t n = read(fd, &(*out)[at], out->size() - at);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) ok = false;
    else at += size_t(n);
  }
  return ok ? out : nullptr;
}

// Moves a file without ever replacing another one.
int moveNew(const std::string &from, const std::string &to) {
#if defined(__APPLE__)
  if (renamex_np(from.c_str(), to.c_str(), RENAME_EXCL) == 0) return 0;
#elif defined(RENAME_NOREPLACE)
  if (renameat2(AT_FDCWD, from.c_str(), AT_FDCWD, to.c_str(), RENAME_NOREPLACE) == 0) return 0;
#else
  errno = ENOTSUP;
#endif
  if (errno != ENOTSUP && errno != EINVAL && errno != ENOSYS) return errno;
  // Some file systems can't do that in one step.
  struct stat st;
  if (lstat(to.c_str(), &st) == 0) return EEXIST;
  return rename(from.c_str(), to.c_str()) == 0 ? 0 : errno;
}

}  // namespace

// Some downloads carry junk after their end. qpdf looks for the end only in the
// last kilobyte, so leave out a long tail that holds no objects.
Bytes qc::readPdf(const char *path) {
  Bytes b = readAll(path);
  size_t end = b ? b->rfind("%%EOF") : std::string::npos;
  if (end == std::string::npos || b->size() - end < 1000 || b->find("obj", end) != std::string::npos ||
      b->find("xref", end) != std::string::npos)
    return b;
  return std::make_shared<const std::string>(b->substr(0, end + 5) + "\n");
}

int qc::saveNew(const std::string &path, const std::string &bytes, const char *prefix) {
  size_t slash = path.rfind('/');
  const std::string dir = slash == std::string::npos ? "." : slash == 0 ? "/" : path.substr(0, slash);
  std::random_device random;
  std::string temp;
  int fd = -1;
  for (int tries = 0; fd < 0 && tries < 16; tries++) {
    char name[20];
    snprintf(name, sizeof name, "%08x%08x", random(), random());
    temp = dir + "/" + prefix + name;
    fd = open(temp.c_str(), O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0 && errno != EEXIST) return errno;
  }
  if (fd < 0) return EIO;
  struct Remover {
    const std::string &path;
    bool armed = true;
    ~Remover() {
      if (armed) unlink(path.c_str());
    }
  } remover{temp};
  {
    File file(fd);
    for (size_t at = 0; at < bytes.size();) {
      ssize_t n = write(fd, bytes.data() + at, std::min(bytes.size() - at, size_t(1) << 20));
      if (n >= 0) at += size_t(n);
      else if (errno != EINTR) return errno;
    }
    if (fsync(fd) != 0) return errno;
    std::vector<char> back(1 << 16);
    size_t at = 0;
    for (;;) {
      ssize_t n = pread(fd, back.data(), back.size(), off_t(at));
      if (n < 0 && errno == EINTR) continue;
      if (n < 0 || size_t(n) > bytes.size() - at || memcmp(back.data(), bytes.data() + at, size_t(n)) != 0) return EIO;
      if (n == 0) break;
      at += size_t(n);
    }
    if (at != bytes.size()) return EIO;
    file.fd = -1;
    if (close(fd) != 0) return errno;
  }
  if (int error = moveNew(temp, path)) return error;
  remover.armed = false;
  // Best effort: makes the new name survive a power cut.
  if (int d = open(dir.c_str(), O_RDONLY | O_CLOEXEC); d >= 0) {
    fsync(d);
    close(d);
  }
  return 0;
}
