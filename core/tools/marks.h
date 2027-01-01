#pragma once
#include <string>
#include <vector>

#include "quire_core.h"

// "marks FILE PAGE", "marks FILE OUT.pdf CHANGE..." and "mark FILE PAGE ID SCALE OUT.pam". See the usage text.
int listMarksCommand(qc_doc *doc, int page);
int changeMarksCommand(qc_doc *doc, const std::string &out, const std::vector<std::string> &changes, uint32_t consent);
int drawMarkCommand(qc_doc *doc, int page, const std::string &id, double scale, const std::string &out);
