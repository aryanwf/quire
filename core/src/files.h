#pragma once
#include <memory>
#include <string>

namespace qc {

using Bytes = std::shared_ptr<const std::string>;

// The whole file without junk after its end, or null if it can't be read.
Bytes readPdf(const char *path);

// Writes a hidden file next to `path` (prefix and 16 hex digits), reads it back and renames it to `path`, without
// ever replacing a file. Returns 0 or an errno value. Nothing is left behind on failure.
int saveNew(const std::string &path, const std::string &bytes, const char *prefix);

}  // namespace qc
