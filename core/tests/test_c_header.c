/* The public header has to work from plain C. */
#include "quire_core.h"

#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
  qc_doc *doc = NULL;
  qc_page *page = NULL;
  qc_doc_info info;
  qc_line_info line;
  int ok;
  if (argc < 2 || qc_doc_open_file(argv[1], NULL, &doc) != QC_OK) {
    fprintf(stderr, "can't open the document\n");
    return 1;
  }
  ok = qc_doc_get_info(doc, &info) == QC_OK && info.page_count == 1 && qc_page_open(doc, 0, &page) == QC_OK &&
       qc_page_line_count(page) == 3 && qc_page_get_line(page, 1, &line) == QC_OK &&
       strcmp(line.text, "Invoice total 120") == 0;
  qc_page_free(page);
  qc_doc_free(doc);
  if (!ok) fprintf(stderr, "the document reads wrongly\n");
  return !ok;
}
