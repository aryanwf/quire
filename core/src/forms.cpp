// The C interface to forms.
#include "forms.h"

#include <cstring>

using namespace qc;

struct qc_form {
  qc_doc *doc;
  int revision;
  std::shared_ptr<const Form> read;
  const Form &form() const { return *read; }
  std::map<int, int> fieldNumbers;
};

struct qc_fill {
  qc_doc *doc;
  int revision;
  std::shared_ptr<const Form> form;
  FillRequest request;
  FillPlan plan;
  std::vector<std::string> letterText;
  std::string message;
};

namespace {

// Written on copies and checked, so that a failure can't leave anything behind.
struct Filled {
  std::shared_ptr<const std::string> bytes;
  CheckReport report;
  bool isBuilt = false;
};
Filled make(qc_fill *f) {
  qc_doc *d = f->doc;
  Filled out;
  std::shared_ptr<const std::string> blank;
  try {
    QPDF copy;
    openPdf(copy, *d->bytes, d->password);
    FontCache fonts;
    Form form = readForm(copy, *d->bytes, true, fonts);
    const FillPlan plan = planFill(copy, *d->bytes, form, f->request, f->plan.supplied, *d->view, fonts);
    if (!plan.possible || plan.flags != f->plan.flags || plan.looks.size() != f->plan.looks.size()) throw std::runtime_error("the plan couldn't be repeated");
    const Written written = writeFill(copy, form, plan);
    if (plan.flags & QC_FILL_APPENDED) {
      std::string why;
      out.bytes = appendChanges(*d->bytes, copy, written.objects, why);
      if (!out.bytes) throw std::runtime_error(why.empty() ? "the file can't be continued" : why);
    } else {
      out.bytes = std::make_shared<const std::string>(writePdf(copy));
    }
    for (auto &[look, content] : written.blanks) {
      Object stream = look;
      stream.replaceStreamData(content, Object::newNull(), Object::newNull());
    }
    blank = std::make_shared<const std::string>(writePdf(copy));
  } catch (std::bad_alloc &) {
    throw;
  } catch (std::exception &e) {
    out.report.message = std::string("The form couldn't be filled in: ") + e.what() + ".";
    return out;
  }
  out.isBuilt = true;
  out.report = checkFill({d->bytes, out.bytes, blank, d->password, *d->pdf, *f->form, f->plan});
  return out;
}

qc_rect toC(const Rect &r) { return {r.x0, r.y0, r.x1, r.y1}; }

const FormWidget *widgetAt(const qc_form *f, int i) {
  return f && i >= 0 && size_t(i) < f->form().order.size() ? &f->form().widgets[f->form().order[i]] : nullptr;
}

}  // namespace

extern "C" {

qc_status qc_form_open(qc_doc *d, qc_form **out) {
  if (!d || !out) return QC_ERR_ARGUMENT;
  *out = nullptr;
  return guarded(d, [&] {
    if (!d->pdf || !d->bytes) {
      d->note("This file can only be read.");
      return QC_ERR_REFUSED;
    }
    auto f = std::make_unique<qc_form>();
    f->doc = d;
    f->revision = d->revision;
    f->read = std::make_shared<const Form>(readForm(*d->pdf, *d->bytes, d->canFill(), d->fonts));
    for (int w : f->form().order) f->fieldNumbers.emplace(f->form().widgets[w].field, int(f->fieldNumbers.size()));
    *out = f.release();
    return QC_OK;
  });
}

void qc_form_free(qc_form *f) {
  guarded(nullptr, [&] {
    delete f;
    return QC_OK;
  });
}

qc_status qc_form_get_info(const qc_form *f, qc_form_info *out) {
  if (!f || !out) return QC_ERR_ARGUMENT;
  *out = {f->form().kind, int(f->form().order.size()), f->form().canFill, f->form().hasScripts, f->form().message.c_str()};
  return QC_OK;
}

qc_status qc_form_get_widget(const qc_form *f, int i, qc_widget_info *out) {
  const FormWidget *w = widgetAt(f, i);
  if (!w || !out) return QC_ERR_ARGUMENT;
  const FormField &field = f->form().fields[w->field];
  *out = {};
  out->field = f->fieldNumbers.at(w->field);
  out->page = w->page;
  out->type = field.type;
  out->flags = field.flags;
  out->can_fill = field.canFill;
  out->detail = field.detail.c_str();
  out->name = field.name.c_str();
  out->label = field.label.c_str();
  out->bounds = toC(w->box);
  out->view = toC(w->view);
  out->rotation = w->rotation;
  out->value = field.value.c_str();
  out->is_on = w->isOn;
  out->choice = w->choice.c_str();
  out->max_length = field.maxLength;
  out->alignment = field.align == 1 ? QC_ANCHOR_CENTER : field.align == 2 ? QC_ANCHOR_RIGHT : QC_ANCHOR_LEFT;
  out->font_name = w->fontName.c_str();
  out->font_size = w->size;
  out->color_rgba = w->color;
  out->padding = w->padding;
  if (field.type == QC_FIELD_DROPDOWN || field.type == QC_FIELD_LIST) out->option_count = int(field.options->size());
  return QC_OK;
}

qc_status qc_form_get_option(const qc_form *f, int i, int option, const char **text, int *selected) {
  const FormWidget *w = widgetAt(f, i);
  if (!w || option < 0) return QC_ERR_ARGUMENT;
  const FormField &field = f->form().fields[w->field];
  if ((field.type != QC_FIELD_DROPDOWN && field.type != QC_FIELD_LIST) || size_t(option) >= field.options->size()) return QC_ERR_ARGUMENT;
  if (text) *text = (*field.options)[option].shown.c_str();
  if (selected) *selected = std::binary_search(field.selected.begin(), field.selected.end(), option);
  return QC_OK;
}

qc_status qc_form_plan(const qc_form *form, const qc_field_change *changes, int count, int matchFont, qc_fill **out) {
  if (!form || !out || count < 0 || (count > 0 && !changes)) return QC_ERR_ARGUMENT;
  *out = nullptr;
  qc_doc *d = form->doc;
  return guarded(d, [&] {
    if (form->revision != d->revision) return QC_ERR_STALE;
    auto f = std::make_unique<qc_fill>();
    f->doc = d;
    f->revision = d->revision;
    f->form = form->read;
    if (!readRequest(*f->form, changes, count, matchFont, f->request)) return QC_ERR_ARGUMENT;
    f->plan = planFill(*d->pdf, *d->bytes, *f->form, f->request, d->supplied, *d->view, d->fonts);
    for (auto &l : f->plan.letters) f->letterText.push_back(toUtf8(l.text));
    *out = f.release();
    return QC_OK;
  });
}

void qc_fill_free(qc_fill *f) {
  guarded(nullptr, [&] {
    delete f;
    return QC_OK;
  });
}

qc_status qc_fill_get_info(const qc_fill *f, qc_fill_info *out) {
  if (!f || !out) return QC_ERR_ARGUMENT;
  *out = {f->plan.possible, f->plan.flags, f->plan.message.c_str(), int(f->plan.letters.size()), int(f->plan.candidates.size()), f->plan.consent};
  return QC_OK;
}

qc_status qc_fill_get_letter(const qc_fill *f, int i, qc_letter *out) {
  if (!f || !out || i < 0 || size_t(i) >= f->plan.letters.size()) return QC_ERR_ARGUMENT;
  const PlanLetter &l = f->plan.letters[i];
  *out = {f->letterText[i].c_str(), l.step, l.font.c_str(), l.detail.c_str(), l.unsupported};
  return QC_OK;
}

qc_status qc_fill_get_candidate(const qc_fill *f, int i, qc_candidate *out) {
  if (!f || !out || i < 0 || size_t(i) >= f->plan.candidates.size()) return QC_ERR_ARGUMENT;
  const Candidate &c = f->plan.candidates[i];
  *out = {c.id, c.name.c_str(), c.match.score(), c.match.shape, c.match.width, c.match.weight,
          c.match.slant, c.match.xHeight, c.coversAll, c.allowed, c.detail.c_str()};
  return QC_OK;
}

qc_status qc_fill_apply(qc_fill *f, uint32_t consent, qc_edit_result *out) {
  if (!f || !out) return QC_ERR_ARGUMENT;
  *out = {};
  qc_doc *d = f->doc;
  auto finish = [&](qc_status s, std::string message) {
    f->message = std::move(message);
    out->status = s;
    out->message = f->message.c_str();
    return s;
  };
  const qc_status s = guarded(d, [&] {
    if (f->revision != d->revision) return finish(QC_ERR_STALE, qc_status_text(QC_ERR_STALE));
    if (!d->canFill()) return finish(QC_ERR_PERMISSION, "The author of this file doesn't allow filling in the form.");
    if (!f->plan.possible) return finish(QC_ERR_REFUSED, f->plan.message);
    if (!f->plan.changes) return finish(QC_OK, "Nothing changed.");
    if (f->plan.consent & ~consent) return finish(QC_ERR_NEEDS_CONSENT, f->plan.message);
    const Filled filled = make(f);
    if (!filled.isBuilt) return finish(QC_ERR_REFUSED, filled.report.message);
    const CheckReport &r = filled.report;
    out->letters_checked = r.letters;
    out->pages_compared = r.pages;
    out->pixels_changed = r.inside;
    out->pixels_outside = r.outside;
    if (!r.ok) return finish(QC_ERR_VERIFY, r.message);
    State next = State::open(filled.bytes, d->password);
    finish(QC_OK, "Saved and checked.");
    advance(d, std::move(next));
    return QC_OK;
  });
  if (s != out->status || !out->message) {
    out->status = s;
    out->message = "Out of memory or an internal error. Nothing was changed.";
  }
  return s;
}

}  // extern "C"
