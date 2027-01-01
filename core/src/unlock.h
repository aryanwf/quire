#pragma once
#include <memory>
#include <string>

#include "password.h"
#include "quire_unlock.h"

class QPDF;

namespace qc {

struct UnlockFailure {
  qc_unlock_status status;
  std::string message;
};

// A signature in a form field, or one that certifies the document.
bool hasSignature(QPDF &pdf);

// Compares the copy with the original, opened with the password. Throws an
// UnlockFailure at the first difference. Fills in the counts and warnings.
void checkUnlocked(const std::shared_ptr<const std::string> &original, const Password &password,
                   const std::shared_ptr<const std::string> &copy, qc_unlock_progress progress, void *context,
                   qc_unlock_result &out);

}  // namespace qc
