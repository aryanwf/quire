/*
 * Quire core: filling in the form fields a PDF already has.
 *
 * A form is read once per state of the document. A fill is planned, can be drawn, and is then written and checked like an
 * edited line: on any failure the document stays as it was. No script of a file is ever run.
 *
 * The rules of quire_core.h apply: UTF-8 strings that live as long as their handle, one lock, and handles are freed
 * before their document.
 */
#ifndef QUIRE_FORMS_H
#define QUIRE_FORMS_H

#include "quire_core.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct qc_form qc_form;
typedef struct qc_fill qc_fill;

typedef enum qc_form_kind {
  QC_FORM_NONE = 0,
  QC_FORM_FIELDS,          /* ordinary fields, which every reader knows */
  QC_FORM_WITH_XFA,        /* ordinary fields, and a second copy of the form (XFA) for Adobe's programs */
  QC_FORM_ONLY_XFA         /* a form that only Adobe's programs can show. Nothing can be filled in. */
} qc_form_kind;

typedef struct qc_form_info {
  qc_form_kind kind;
  int widget_count;        /* places on pages that can be seen; a field can have several */
  int can_fill;            /* the author allows it and at least one field takes a value */
  int has_scripts;         /* some values are calculated, formatted or checked by scripts, which don't run here */
  const char *message;     /* one plain sentence when nothing can be filled in, else "" */
} qc_form_info;

typedef enum qc_field_type {
  QC_FIELD_TEXT = 0,
  QC_FIELD_CHECKBOX,
  QC_FIELD_RADIO,          /* one widget per choice */
  QC_FIELD_DROPDOWN,
  QC_FIELD_LIST,
  QC_FIELD_SIGNATURE,      /* for a digital signature, which can't be made here */
  QC_FIELD_BUTTON          /* does something; has no value */
} qc_field_type;

/* Bits of qc_widget_info.flags. */
enum {
  QC_FIELD_READ_ONLY = 1 << 0,
  QC_FIELD_REQUIRED = 1 << 1,
  QC_FIELD_MULTILINE = 1 << 2,
  QC_FIELD_COMB = 1 << 3,        /* max_length cells of equal width */
  QC_FIELD_PASSWORD = 1 << 4,
  QC_FIELD_RICH_TEXT = 1 << 5,   /* the value has styles of its own, which a new value replaces */
  QC_FIELD_CUSTOM_TEXT = 1 << 6, /* a drop-down that also takes text that isn't among its options */
  QC_FIELD_MULTI_SELECT = 1 << 7,
  QC_FIELD_CALCULATED = 1 << 8,  /* a script would set it */
  QC_FIELD_FORMATTED = 1 << 9,   /* a script would format or check what is typed */
  QC_FIELD_LOCKED = 1 << 10,     /* a digital signature in the file fixes this field: filling it in breaks that signature */
  QC_FIELD_SIGNED = 1 << 11,     /* a signature field that holds a digital signature */
  QC_FIELD_NO_TOGGLE_OFF = 1 << 12, /* a radio group in which one choice always stays on */
  QC_FIELD_AUTO_SIZE = 1 << 13   /* the size follows from the text and the box */
};

typedef struct qc_widget_info {
  int field;               /* widgets with the same number belong to one field and show one value */
  int page;
  qc_field_type type;
  uint32_t flags;          /* QC_FIELD_* */
  int can_fill;
  const char *detail;      /* one plain sentence when it can't be filled in, else "" */
  const char *name;        /* full name, for example "address.street" */
  const char *label;       /* what the author calls it for people, or "" */
  qc_rect bounds;          /* user space */
  qc_rect view;            /* on the page as displayed, points from the top left */
  int rotation;            /* clockwise turn of its text on the page as displayed: 0, 90, 180 or 270 */
  const char *value;       /* text; for a choice, the displayed name of the (first) selected option */
  int is_on;               /* this check box or radio button */
  const char *choice;      /* what this radio button or check box stands for: its option or its state's name */
  int max_length;          /* letters, or 0 */
  qc_anchor alignment;     /* never QC_ANCHOR_AUTO */
  const char *font_name;
  double font_size;        /* the size it is shown with now, in points, also if that is automatic */
  uint32_t color_rgba;
  double padding;          /* from the box to the text, in points */
  int option_count;        /* of drop-downs and lists */
} qc_widget_info;

/* Reads all fields. Widgets come page by page, in the order in which Tab goes through them. */
QC_API qc_status qc_form_open(qc_doc *doc, qc_form **out);
QC_API void qc_form_free(qc_form *form);
QC_API qc_status qc_form_get_info(const qc_form *form, qc_form_info *out);
QC_API qc_status qc_form_get_widget(const qc_form *form, int widget, qc_widget_info *out);
/* An option of a drop-down or list, and whether it is selected. */
QC_API qc_status qc_form_get_option(const qc_form *form, int widget, int option, const char **text, int *is_selected);

/* A new value for the field that a widget belongs to. All its widgets show it. */
typedef struct qc_field_change {
  int widget;
  const char *text;        /* text fields, and drop-downs that take custom text; else NULL */
  int is_on;               /* check boxes and radio buttons */
  const int *options;      /* drop-downs and lists, if text is NULL: the selected ones */
  int option_count;
} qc_field_change;

/* Consequences found while planning (qc_fill_info.flags). */
enum {
  QC_FILL_BREAKS_SIGNATURE = 1 << 0, /* a digital signature in the file will be invalid */
  QC_FILL_APPENDED = 1 << 1,         /* written behind the existing file, so its signatures stay valid. Earlier values stay
                                        in the file, too. */
  QC_FILL_DROPS_XFA = 1 << 2,        /* the copy for Adobe's programs would still hold the old value, so it is left out */
  QC_FILL_DROPS_USAGE_RIGHTS = 1 << 3, /* extra functions in old versions of Adobe Reader end */
  QC_FILL_FONT_CHANGED = 1 << 4,     /* some letters are COMPLETED or MATCHED */
  QC_FILL_NOT_EMBEDDED = 1 << 5,     /* each viewer supplies the shapes of this font */
  QC_FILL_TOO_LONG = 1 << 6,         /* a part of the text doesn't show in its box. The value is complete. */
  QC_FILL_SCRIPTS = 1 << 7           /* a script of the form would react to this change */
};

typedef struct qc_fill_info {
  int can_apply;
  uint32_t flags;          /* QC_FILL_* */
  const char *message;     /* one plain sentence */
  int letter_count;        /* of all new values, one after the other; a line break is a letter, too */
  int candidate_count;
  uint32_t needs_consent;  /* QC_ALLOW_* bits that qc_fill_apply requires */
} qc_fill_info;

/* Plans new values without changing anything. match_font_id is the font picked for letters the field's font lacks, or -1. */
QC_API qc_status qc_form_plan(const qc_form *form, const qc_field_change *changes, int change_count, int match_font_id,
                              qc_fill **out);
QC_API void qc_fill_free(qc_fill *fill);
QC_API qc_status qc_fill_get_info(const qc_fill *fill, qc_fill_info *out);
QC_API qc_status qc_fill_get_letter(const qc_fill *fill, int index, qc_letter *out);
QC_API qc_status qc_fill_get_candidate(const qc_fill *fill, int index, qc_candidate *out);

/*
 * Writes the values, saves to memory, reads the saved file back with two libraries and checks it: the values, the letters
 * and shapes their looks draw, and that nothing else in the file and on its pages changed. Otherwise like qc_plan_apply.
 */
QC_API qc_status qc_fill_apply(qc_fill *fill, uint32_t consent, qc_edit_result *out);

#ifdef __cplusplus
}
#endif
#endif
