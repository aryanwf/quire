#pragma once
#include <mutex>

namespace qc {

// PDFium isn't thread-safe: every call into it holds this lock.
std::recursive_mutex &engineLock();

}  // namespace qc
