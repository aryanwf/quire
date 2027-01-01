/* The public header has to work from plain C. */
#include "quire_core.h"
#include "quire_marks.h"

#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
  qc_doc *doc = NULL;
  qc_page *page = NULL;
  qc_doc_info info;
  qc_line_info line;
  static const qc_point ends[2] = {{10, 10}, {60, 40}};
  qc_mark_change change = {QC_MARK_ADD, 0, 0, {0}};
  qc_marks_result result;
  int ok;
  if (argc < 2 || qc_doc_open_file(argv[1], NULL, &doc) != QC_OK) {
    fprintf(stderr, "can't open the document\n");
    return 1;
  }
  ok = qc_doc_get_info(doc, &info) == QC_OK && info.page_count == 1 && qc_page_open(doc, 0, &page) == QC_OK &&
       qc_page_line_count(page) == 3 && qc_page_get_line(page, 1, &line) == QC_OK &&
       strcmp(line.text, "Invoice total 120") == 0;
  change.mark.kind = QC_MARK_ARROW;
  change.mark.id = "arrow";
  change.mark.points = ends;
  change.mark.point_count = 2;
  change.mark.opacity = change.mark.width = 1;
  ok = ok && qc_mark_get_path(&change.mark, NULL, 0, NULL) == 5 && qc_marks_apply(doc, &change, 1, 0, &result) == QC_OK;
  qc_page_free(page);
  qc_doc_free(doc);
  if (!ok) fprintf(stderr, "the document reads wrongly\n");
  return !ok;
}
