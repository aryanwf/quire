#pragma once
#include <string>
#include <vector>

// "photo IN.pgm OUT.svg", "text FONT TEXT OUT.svg" or "strokes IN.txt OUT.svg". Returns 2 for anything else.
int inkCommand(const std::vector<std::string> &arguments);
