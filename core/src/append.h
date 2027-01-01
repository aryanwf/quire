#pragma once
#include <memory>
#include <qpdf/QPDF.hh>
#include <set>
#include <string>

namespace qc {

// What the signatures of a file mean for changes that are written behind its present end.
struct Signatures {
  bool any = false;     // at least one that isn't broken already
  bool rights = false;  // only Adobe's usage rights, which nobody signed
  bool allowsForms = true, allowsMarks = true;
  std::string why;      // a sentence, if one of them is false
};
Signatures readSignatures(QPDF &pdf, const std::string &bytes);

// Writes the given objects of `pdf`, which was read from `original` and changed, behind the unchanged original. New
// objects are included by themselves. Null with a reason when the file can't be continued safely: it is encrypted, it
// needed repair, or its end can't be read.
std::shared_ptr<const std::string> appendChanges(const std::string &original, QPDF &pdf, const std::set<QPDFObjGen> &changed,
                                                 std::string &why);

}  // namespace qc
