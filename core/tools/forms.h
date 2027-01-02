#pragma once
#include <string>
#include <vector>

#include "quire_core.h"

// "fields" prints the form of an open document.
int fieldsCommand(qc_doc *doc);
// "fill OUT.pdf NAME=VALUE..." See the usage text for the values. With `skip`, what can't be filled in is left out.
int fillCommand(qc_doc *doc, const std::vector<std::string> &arguments, int matchFont, uint32_t consent, bool skip);
