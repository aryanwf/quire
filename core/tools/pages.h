#pragma once
#include <string>
#include <vector>

int examineCommand(const char *path);
// "pages OUT.pdf ITEMS FILE..." See the usage text for ITEMS.
int pagesCommand(const std::vector<std::string> &arguments, bool extract, bool breakSignature);
