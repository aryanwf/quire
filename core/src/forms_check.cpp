// Checking a filled-in form after saving, with what other readers make of the file.
#include <fpdf_annot.h>
#include <fpdf_formfill.h>
#include <fpdfview.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <qpdf/QPDFPageDocumentHelper.hh>

#include "forms.h"

namespace qc {

namespace {

std::string quoted(const std::string &s) { return "\u201C" + s + "\u201D"; }

// A document with its form opened in PDFium, for the values of its fields.
class Sheet {
 public:
  Sheet(const std::string &bytes, const std::string &password) {
    doc_ = FPDF_LoadMemDocument64(bytes.data(), bytes.size(), password.empty() ? nullptr : password.c_str());
    if (!doc_) return;
    info_.version = 1;
    info_.FFI_Invalidate = [](FPDF_FORMFILLINFO *, FPDF_PAGE, double, double, double, double) {};
    info_.FFI_SetCursor = [](FPDF_FORMFILLINFO *, int) {};
    info_.FFI_SetTimer = [](FPDF_FORMFILLINFO *, int, TimerCallback) { return 0; };
    info_.FFI_KillTimer = [](FPDF_FORMFILLINFO *, int) {};
    info_.FFI_GetLocalTime = [](FPDF_FORMFILLINFO *) { return FPDF_SYSTEMTIME{}; };
    info_.FFI_GetPage = [](FPDF_FORMFILLINFO *, FPDF_DOCUMENT, int) -> FPDF_PAGE { return nullptr; };
    info_.FFI_GetCurrentPage = [](FPDF_FORMFILLINFO *, FPDF_DOCUMENT) -> FPDF_PAGE { return nullptr; };
    info_.FFI_GetRotation = [](FPDF_FORMFILLINFO *, FPDF_PAGE) { return 0; };
    info_.FFI_ExecuteNamedAction = [](FPDF_FORMFILLINFO *, FPDF_BYTESTRING) {};
    form_ = FPDFDOC_InitFormFillEnvironment(doc_, &info_);
  }
  ~Sheet() {
    close();
    if (form_) FPDFDOC_ExitFormFillEnvironment(form_);
    if (doc_) FPDF_CloseDocument(doc_);
  }
  Sheet(const Sheet &) = delete;
  Sheet &operator=(const Sheet &) = delete;

  // Calls `use` with an annotation. False if there is none.
  template <class F>
  bool at(int page, int index, F &&use) {
    if (!form_) return false;
    if (index_ != page) {
      close();
      page_ = FPDF_LoadPage(doc_, page);
      if (!page_) return false;
      FORM_OnAfterLoadPage(page_, form_);
      index_ = page;
    }
    FPDF_ANNOTATION a = FPDFPage_GetAnnot(page_, index);
    if (!a) return false;
    use(a);
    FPDFPage_CloseAnnot(a);
    return true;
  }
  std::string value(FPDF_ANNOTATION a) const {
    const unsigned long size = FPDFAnnot_GetFormFieldValue(form_, a, nullptr, 0);
    std::vector<FPDF_WCHAR> buffer(size / 2 + 1);
    if (size > 0) FPDFAnnot_GetFormFieldValue(form_, a, buffer.data(), size);
    std::u32string out;
    for (size_t i = 0; i + 1 < size / 2; i++) {
      char32_t c = buffer[i];
      if (c >= 0xD800 && c < 0xDC00 && i + 2 < size / 2) c = 0x10000 + ((c - 0xD800) << 10) + (buffer[++i] - 0xDC00);
      if (c == U'\n' && i > 0 && buffer[i - 1] == '\r') continue;
      out += c == U'\r' ? U'\n' : c;
    }
    return toUtf8(out);
  }
  bool isChecked(FPDF_ANNOTATION a) const { return FPDFAnnot_IsChecked(form_, a); }
  int optionCount(FPDF_ANNOTATION a) const { return FPDFAnnot_GetOptionCount(form_, a); }
  bool isSelected(FPDF_ANNOTATION a, int option) const { return FPDFAnnot_IsOptionSelected(form_, a, option); }

 private:
  void close() {
    if (!page_) return;
    FORM_OnBeforeClosePage(page_, form_);
    FPDF_ClosePage(page_);
    page_ = nullptr;
    index_ = -1;
  }
  FPDF_FORMFILLINFO info_{};
  FPDF_DOCUMENT doc_ = nullptr;
  FPDF_FORMHANDLE form_ = nullptr;
  FPDF_PAGE page_ = nullptr;
  int index_ = -1;
};

// Everything in the file but the keys that a fill may change.
class RestCheck : public Twins {
 public:
  explicit RestCheck(const FillCheck &in) : in_(in) {
    auto allow = [&](Object o, std::set<std::string> keys) {
      if (o.isIndirect()) shared_[o.getObjGen()].merge(keys);
      else direct_.emplace_back(o, std::move(keys));
    };
    for (auto &c : in.plan.fields) {
      const FormField &f = in.form.fields[c.field];
      const bool choice = f.type == QC_FIELD_DROPDOWN || f.type == QC_FIELD_LIST;
      std::set<std::string> keys{"/V", "/RV"};
      if (choice) keys.insert({"/I", "/TI"});
      for (auto &h : f.holders) allow(h, keys);
      for (int w : f.widgets) allow(in.form.widgets[w].object, {"/V", "/RV", "/I"});
    }
    for (auto &l : in.plan.looks) {
      const Object w = in.form.widgets[l.widget].object;
      if (l.writer) allow(w, {"/AP"});
      else if (l.isNew) allow(w, {"/AP", "/AS"});
      else allow(w, {"/AS"});
    }
    if (in.plan.flags & QC_FILL_DROPS_XFA) allow(in.form.dict, {"/XFA"}), allow(in.form.root, {"/NeedsRendering"});
    if (in.plan.clearsNeedsLooks) allow(in.form.dict, {"/NeedAppearances"});
    if (in.plan.flags & QC_FILL_DROPS_USAGE_RIGHTS) {
      const Object perms = in.form.root.getKey("/Perms");
      allow(perms, {"/UR", "/UR3"});
      bool others = false;
      for (auto &k : perms.getKeys()) others |= k != "/UR" && k != "/UR3";
      if (!others) allow(in.form.root, {"/Perms"});
    }
    if (!in.form.unlisted.empty()) {
      if (isDict(in.form.dict)) allow(in.form.dict, {"/Fields"});
      else allow(in.form.root, {"/AcroForm"});
    }
  }

  std::string compare(QPDF &after) {
    std::string why = differs(in_.form.root, after.getRoot());
    if (why.empty()) why = differs(in_.original.getTrailer().getKey("/Info"), after.getTrailer().getKey("/Info"));
    if (why.empty() && !in_.form.unlisted.empty() && isDict(in_.form.dict)) {
      const auto was = listOf(in_.form.dict.getKey("/Fields")), is = listOf(get(after.getRoot().getKey("/AcroForm"), "/Fields"));
      if (is.size() < was.size() || is.size() > was.size() + in_.form.unlisted.size()) return "the list of fields changed";
      for (size_t i = 0; i < was.size() && why.empty(); i++) why = differs(was[i], is[i]);
    }
    return why;
  }

 protected:
  bool skips(Object a, Object b, const std::string &key) override {
    // qpdf notes there that the encryption is newer than the version of the file.
    if (key == "/Extensions" && in_.original.isEncrypted() && a.isIndirect() && a.getObjGen() == in_.form.root.getObjGen()) {
      const Object p = a.getKey(key), q = b.getKey(key);
      std::set<std::string> others;
      for (const Object &o : {p, q})
        if (isDict(o)) others.merge(o.getKeys());
      others.erase("/ADBE");
      auto isSame = [&](const std::string &k) { return get(p, k).unparseResolved() == get(q, k).unparseResolved(); };
      if (std::all_of(others.begin(), others.end(), isSame)) return true;
    }
    if (a.isIndirect()) {
      auto it = shared_.find(a.getObjGen());
      return it != shared_.end() && it->second.count(key);
    }
    for (auto &[o, keys] : direct_)
      if (o.isSameObjectAs(a) && keys.count(key)) return true;
    return false;
  }

 private:
  const FillCheck &in_;
  std::map<QPDFObjGen, std::set<std::string>> shared_;
  std::vector<std::pair<Object, std::set<std::string>>> direct_;
};

struct Picture {
  int w = 0, h = 0;
  std::vector<uint8_t> px;  // BGRX
  const uint8_t *at(int x, int y) const { return &px[(size_t(y) * w + x) * 4]; }
};
int difference(const uint8_t *a, const uint8_t *b) { return std::max({std::abs(a[0] - b[0]), std::abs(a[1] - b[1]), std::abs(a[2] - b[2])}); }

// Part of a page as it is drawn: how large the page is in pixels, and which pixels are wanted.
struct Window {
  double scaleX = 1, scaleY = 1;
  int pageW = 0, pageH = 0, left = 0, top = 0, w = 0, h = 0;
  bool isClose = false;
  Matrix pixels() const { return {scaleX, 0, 0, scaleY, double(-left), double(-top)}; }
};

class FillChecker {
 public:
  explicit FillChecker(const FillCheck &in) : in_(in), form_(in.form), plan_(in.plan) {}

  CheckReport run() {
    try {
      report_.ok = structure() && values() && letters() && pictures();
    } catch (std::bad_alloc &) {
      throw;
    } catch (std::exception &e) {
      fail(std::string("The saved file couldn't be checked: ") + e.what());
    }
    return report_;
  }

 private:
  bool fail(std::string why) {
    report_.message = std::move(why);
    return report_.ok = false;
  }
  std::string nameOf(int field) const { return form_.fields[field].name.empty() ? "a field" : "the field " + quoted(form_.fields[field].name); }

  bool structure() {
    const std::string &old = *in_.before, &now = *in_.after;
    if (plan_.flags & QC_FILL_APPENDED && (now.size() <= old.size() || memcmp(now.data(), old.data(), old.size()) != 0))
      return fail("The signed part of the file changed.");
    openPdf(after_, now, in_.password);
    if (after_.isEncrypted() != in_.original.isEncrypted()) return fail("The protection of the file changed.");
    RestCheck rest(in_);
    if (const std::string why = rest.compare(after_); !why.empty()) return fail("Something outside the fields changed in the file: " + why + ".");
    if (!after_.getWarnings().empty() && in_.original.getWarnings().empty()) return fail("The saved file has a mistake in its structure.");
    now_ = readForm(after_, now, true, fonts_);
    if (plan_.flags & QC_FILL_DROPS_XFA ? now_.hasXfa : now_.hasXfa != form_.hasXfa) return fail("The second copy of the form is still there.");
    if (plan_.flags & QC_FILL_DROPS_USAGE_RIGHTS && now_.hasRights) return fail("The extra rights for Adobe Reader are still there.");
    return true;
  }

  // Values as qpdf and PDFium read them, of all fields.
  bool values() {
    std::map<std::pair<int, int>, int> places;
    for (size_t i = 0; i < now_.widgets.size(); i++) places[{now_.widgets[i].page, now_.widgets[i].annotation}] = int(i);
    std::map<int, const FieldChange *> changes;
    for (auto &c : plan_.fields) changes[c.field] = &c;
    std::map<int, const WidgetLook *> looks;
    for (auto &l : plan_.looks) looks[l.widget] = &l;
    Sheet sheet(*in_.after, in_.password);
    for (size_t i = 0; i < form_.widgets.size(); i++) {
      const FormWidget &w = form_.widgets[i];
      if (w.page < 0) continue;
      const FormField &was = form_.fields[w.field];
      auto it = places.find({w.page, w.annotation});
      if (it == places.end()) return fail("A field is missing in the saved file.");
      const FormWidget &v = now_.widgets[it->second];
      const FormField &is = now_.fields[v.field];
      nowAt_[int(i)] = it->second;
      const auto change = changes.find(w.field);
      const bool isButton = was.type == QC_FIELD_CHECKBOX || was.type == QC_FIELD_RADIO;
      const auto look = looks.find(int(i));
      const bool on = look != looks.end() && isButton ? look->second->on : w.isOn;
      if (is.type != was.type || is.name != was.name) return fail("Reading the file back, " + nameOf(w.field) + " isn't what it was.");
      bool same;
      if (isButton) same = v.isOn == on;
      else if (change == changes.end()) same = is.value == was.value && is.selected == was.selected;
      else same = is.value == change->second->value && (was.type == QC_FIELD_TEXT || is.selected == change->second->options);
      if (!same) return fail("Reading the file back, " + nameOf(w.field) + " doesn't have the expected value.");
      if (change == changes.end()) continue;
      for (auto &h : is.holders)
        if (!inheritedFrom(h, "/RV").isNull()) return fail("The formatted version of the old value is still there.");
      bool right = true;
      const bool found = sheet.at(w.page, w.annotation, [&](FPDF_ANNOTATION a) {
        if (isButton) {
          right = sheet.isChecked(a) == on;
        } else if (was.type == QC_FIELD_TEXT || change->second->hasText) {
          right = sheet.value(a) == change->second->value;
        } else {
          const auto &options = *was.options;
          const auto &picked = change->second->options;
          if (was.type == QC_FIELD_DROPDOWN) right = sheet.value(a) == (picked.empty() ? "" : options[picked[0]].value);
          if (sheet.optionCount(a) != int(options.size())) right = false;
          if (was.type == QC_FIELD_LIST)
            for (size_t o = 0; o < options.size() && o < 2000 && right; o++) {
              const bool want = std::binary_search(picked.begin(), picked.end(), int(o));
              // Entries with the same value can't be told apart.
              right = sheet.isSelected(a, int(o)) == want ||
                      (!want && std::any_of(picked.begin(), picked.end(), [&](int p) { return options[p].value == options[o].value; }));
            }
        }
      });
      if (!found || !right) return fail("PDFium doesn't read the expected value of " + nameOf(w.field) + ".");
    }
    return true;
  }

  // Puts every new look on a page of its own, where two readers say which letters it draws.
  bool letters() {
    QPDF proof;
    proof.emptyPDF();
    std::vector<size_t> shown;
    for (size_t i = 0; i < plan_.looks.size(); i++) {
      const WidgetLook &l = plan_.looks[i];
      if (!l.writer || l.frame.w < 1 || l.frame.h < 1) continue;
      const auto at = nowAt_.find(l.widget);
      if (at == nowAt_.end()) continue;
      Object look = get(get(now_.widgets[at->second].object, "/AP"), "/N");
      if (!look.isStream()) return fail("The look of a field is missing in the saved file.");
      if (const Object all = now_.widgets[at->second].object.getKey("/AP"); all.getKeys().size() != 1) return fail("An old look is still there.");
      Rect reach{-20, -20, l.frame.w + 20, l.frame.h + 20};
      for (auto &s : l.layout.letters) reach.add(Point{s.x - 20, s.y - 2 * l.layout.size}), reach.add(Point{s.x + 2 * l.layout.size + 20, s.y + 2 * l.layout.size});
      Object copy = proof.copyForeignObject(look);
      copy.getDict().removeKey("/Matrix");
      Object page = Object::parse("<< /Type /Page /Resources << /XObject << >> >> >>"), box = Object::newArray();
      for (double v : {reach.x0, reach.y0, reach.x1, reach.y1}) box.appendItem(Object::newReal(formatNumber(v, 2)));
      page.replaceKey("/MediaBox", box);
      page.getKey("/Resources").getKey("/XObject").replaceKey("/Look", copy);
      page.replaceKey("/Contents", newStream(proof, "/Look Do"));
      QPDFPageDocumentHelper(proof).addPage(QPDFPageObjectHelper(proof.makeIndirectObject(page)), false);
      shown.push_back(i);
    }
    if (shown.empty()) return true;
    proof_ = std::make_unique<View>(std::make_shared<const std::string>(writePdf(proof)), "");
    if (!proof_->ok() || proof_->pageCount() != int(shown.size())) return fail("The new looks couldn't be read.");
    FontCache fonts;
    const auto pages = QPDFPageDocumentHelper(proof).getAllPages();
    for (size_t p = 0; p < shown.size(); p++) {
      const WidgetLook &l = plan_.looks[shown[p]];
      const PageContent content = readPage(proof, pages[p], fonts);
      const double reach = 0.02 + 0.03 * l.layout.size;
      using Cell = std::pair<int64_t, int64_t>;
      auto cell = [](double x, double y) { return Cell{int64_t(std::floor(x)), int64_t(std::floor(y))}; };
      std::multimap<Cell, std::pair<const ViewChar *, const Glyph *>> there;
      const auto chars = proof_->chars(int(p));
      size_t seen = 0, read = 0, want = 0;
      for (auto &c : chars)
        if (!c.generated && !isSpace(c.text[0])) there.emplace(cell(c.origin.x, c.origin.y), std::make_pair(&c, nullptr)), seen++;
      for (auto &g : content.glyphs)
        if (g.text.empty() || !isSpace(g.text[0])) there.emplace(cell(g.origin.x, g.origin.y), std::make_pair(nullptr, &g)), read++;
      for (size_t k = 0; k < l.layout.letters.size(); k++) {
        const ShownLetter &s = l.layout.letters[k];
        const std::u32string &text = s.letter->fresh.text;
        if (s.letter->fresh.isSpace()) continue;
        want++;
        const ViewChar *byPdfium = nullptr;
        const Glyph *byUs = nullptr;
        for (int dx = -1; dx <= 1; dx++)
          for (int dy = -1; dy <= 1; dy++)
            for (auto [at, end] = there.equal_range(cell(s.x + dx, s.y + dy)); at != end; ++at) {
              const auto [c, g] = at->second;
              if (c && sameLetter(c->text, text) && std::hypot(c->origin.x - s.x, c->origin.y - s.y) <= reach) byPdfium = c;
              if (g && sameLetter(g->text, text) && std::hypot(g->origin.x - s.x, g->origin.y - s.y) <= 0.01 + 0.004 * l.layout.size) byUs = g;
            }
        const std::string name = quoted(toUtf8(text));
        if (!byUs) return fail("Reading the file back, " + name + " isn't where it should be.");
        if (!byPdfium) return fail("PDFium doesn't read " + name + " where it was filled in.");
        if (std::fabs(byUs->trm.d - l.layout.size) > 0.01 || std::fabs(byUs->trm.a - l.layout.size) > 0.01) return fail(name + " has another size than expected.");
        const CodeInfo &info = byUs->font->info(byUs->code.value);
        if (byUs->font->embedded() && (!byUs->font->face || byUs->font->face->glyphState(info.gid) != Face::Good))
          return fail(name + " has no outline in the saved font.");
        if (l.style.color.back() != 'k')
          for (int shift : {24, 16, 8})
            if (std::abs(int(byPdfium->color >> shift & 255) - int(l.style.rgba >> shift & 255)) > 2)
              return fail(name + " doesn't have the expected colour.");
        Outline &shape = shapes_[s.letter];
        if (!s.letter->fresh.face && shape.contours.empty()) shape = proof_->outline(int(p), byPdfium->index, text[0]);
        report_.letters++;
      }
      if (seen != want || read != want) return fail("The look of " + nameOf(form_.widgets[l.widget].field) + " holds other letters, too.");
    }
    return true;
  }

  std::shared_ptr<const std::string> unflagged(const std::shared_ptr<const std::string> &bytes) const {
    QPDF pdf;
    openPdf(pdf, *bytes, in_.password);
    if (Object f = pdf.getRoot().getKey("/AcroForm"); isDict(f)) f.removeKey("/NeedAppearances");
    return std::make_shared<const std::string>(writePdf(pdf));
  }

  Picture draw(View &view, int page, const Window &v) const {
    Picture p{v.w, v.h, std::vector<uint8_t>(size_t(v.w) * v.h * 4)};
    if (view.draw(page, v.pageW, v.pageH, v.left, v.top, p.px.data(), v.w, v.h, v.w * 4, nullptr, nullptr, in_.password) != View::Done)
      throw std::runtime_error("a page can't be drawn");
    return p;
  }

  bool pictures() {
    // PDFium would draw all fields by itself as long as the file asks for it. Without that it shows the looks.
    auto before = form_.needsLooks ? unflagged(in_.before) : in_.before, after = now_.needsLooks ? unflagged(in_.after) : in_.after,
         blank = now_.needsLooks ? unflagged(in_.blank) : in_.blank;
    View was(before, in_.password), is(after, in_.password), empty(blank, in_.password);
    if (!was.ok() || !is.ok() || !empty.ok()) return fail("PDFium can't open the saved file.");
    if (is.pageCount() != was.pageCount()) return fail("The number of pages changed.");
    std::map<int, std::vector<const WidgetLook *>> byPage;
    for (auto &l : plan_.looks)
      if (const FormWidget &w = form_.widgets[l.widget]; w.page >= 0) byPage[w.page].push_back(&l);
    const auto pages = QPDFPageDocumentHelper(in_.original).getAllPages();
    for (auto &[page, looks] : byPage) {
      double vw, vh, bw, bh;
      if (!is.pageExtent(page, vw, vh) || !was.pageExtent(page, bw, bh) || vw != bw || vh != bh) return fail("The page size changed.");
      if (!(vw > 0 && vh > 0)) return fail("This page has no size.");
      const Frame f = qc::frameOf(pages.at(size_t(page)).getObjectHandle());
      const double fw = f.rotate % 180 ? f.y1 - f.y0 : f.x1 - f.x0, fh = f.rotate % 180 ? f.x1 - f.x0 : f.y1 - f.y0;
      const Matrix toView = viewMatrix({f.x0, f.y0, f.x1, f.y1}, f.rotate) * Matrix{vw / fw, 0, 0, vh / fh, 0, 0};
      if (!surroundings(page, looks, was, is, toView, vw, vh)) return false;
      std::vector<const WidgetLook *> unsure;
      for (auto *l : looks)
        if (form_.widgets[l->widget].listed) unsure.push_back(l);
      if (unsure.size() > 6) {
        const double scale = std::min({4.0, std::sqrt(16e6 / (vw * vh)), kLongestSide / vw, kLongestSide / vh});
        Window v;
        v.pageW = v.w = std::max(1, int(vw * scale)), v.pageH = v.h = std::max(1, int(vh * scale));
        v.scaleX = v.w / vw, v.scaleY = v.h / vh;
        const Picture x = draw(is, page, v), y = draw(empty, page, v);
        std::vector<const WidgetLook *> rest;
        for (auto *l : unsure)
          if (!ink(*l, looks, x, y, v, toView)) rest.push_back(l);
        unsure = std::move(rest);
      }
      for (auto *l : unsure) {
        const Rect area = areaOf(*l, toView);
        const double ax = area.x1 - area.x0, ay = area.y1 - area.y0;
        const double em = l->writer && l->layout.size > 0 ? l->layout.size : std::min(ax, ay);
        const double scale = std::min({64 / em, 6000 / ax, 6000 / ay, std::sqrt(12e6 / (ax * ay)), (1 << 19) / vw, (1 << 19) / vh});
        Window v;
        v.pageW = std::max(1, int(vw * scale)), v.pageH = std::max(1, int(vh * scale));
        v.scaleX = v.pageW / vw, v.scaleY = v.pageH / vh;
        v.left = std::clamp(int(area.x0 * v.scaleX) - 2, 0, v.pageW - 1), v.top = std::clamp(int(area.y0 * v.scaleY) - 2, 0, v.pageH - 1);
        v.w = std::clamp(int(std::ceil(area.x1 * v.scaleX)) + 2, v.left + 1, v.pageW) - v.left;
        v.h = std::clamp(int(std::ceil(area.y1 * v.scaleY)) + 2, v.top + 1, v.pageH) - v.top;
        v.isClose = true;
        if (!ink(*l, looks, draw(is, page, v), draw(empty, page, v), v, toView)) return fail(why_);
      }
      report_.pages++;
    }
    return true;
  }

  // From the box a look is drawn in to user space.
  Matrix placeOf(const WidgetLook &l) const {
    const FormWidget &w = form_.widgets[l.widget];
    switch (w.turn) {
      case 90: return {0, 1, -1, 0, w.box.x1, w.box.y0};
      case 180: return {-1, 0, 0, -1, w.box.x1, w.box.y1};
      case 270: return {0, -1, 1, 0, w.box.x0, w.box.y1};
      default: return {1, 0, 0, 1, w.box.x0, w.box.y0};
    }
  }
  static Rect moved(const Rect &r, const Matrix &m) {
    Rect out;
    for (double x : {r.x0, r.x1})
      for (double y : {r.y0, r.y1}) out.add(m.apply(x, y));
    return out;
  }
  Rect areaOf(const WidgetLook &l, const Matrix &toView) const { return moved(form_.widgets[l.widget].box, toView); }

  // The difference to the same page without the new letters has to have exactly their shape, as far as they are inside
  // the box. So a letter that is missing, covered, of the colour of its background or simply another one is noticed.
  bool ink(const WidgetLook &l, const std::vector<const WidgetLook *> &all, const Picture &x, const Picture &y, const Window &v, const Matrix &toView) {
    auto no = [&](std::string why) {
      why_ = std::move(why);
      return false;
    };
    const Matrix toPixels = toView * v.pixels();
    Rect mine = moved(form_.widgets[l.widget].box, toPixels);
    const int x0 = std::clamp(int(mine.x0), 0, v.w), x1 = std::clamp(int(std::ceil(mine.x1)), 0, v.w), y0 = std::clamp(int(mine.y0), 0, v.h),
              y1 = std::clamp(int(std::ceil(mine.y1)), 0, v.h);
    const int w = x1 - x0, h = y1 - y0;
    if (w <= 0 || h <= 0) return no("The field is outside the page.");
    std::vector<uint8_t> drawn(size_t(w) * h), expected(size_t(w) * h);
    size_t ink = 0;
    for (int r = 0; r < h; r++)
      for (int c = 0; c < w; c++) ink += (drawn[size_t(r) * w + c] = uint8_t(difference(x.at(x0 + c, y0 + r), y.at(x0 + c, y0 + r)))) > 40;
    if (!l.writer) {
      if (l.on && l.isNew && ink < 4) return no("The mark of " + nameOf(form_.widgets[l.widget].field) + " couldn't be seen there.");
      return true;
    }
    auto drawnAt = [&](int a, int b) { return a >= 0 && b >= 0 && a < w && b < h ? drawn[size_t(b) * w + a] : 0; };
    for (auto *other : all) {
      if (!other->writer || (other != &l && !moved(form_.widgets[other->widget].box, toPixels).intersects(mine))) continue;
      const Matrix place = placeOf(*other) * toPixels * Matrix{1, 0, 0, 1, double(-x0), double(-y0)};
      const double b = other->frame.border, size = other->layout.size;
      const Rect clip = moved({b, b, other->frame.w - b, other->frame.h - b}, place);
      for (auto &s : other->layout.letters) {
        const NewLetter &n = s.letter->fresh;
        if (n.isSpace()) continue;
        const Outline &outline = shapes_[s.letter];
        const Rect em = n.face ? glyphBox(*n.face, n.gid) : outline.box();
        if (em.empty()) return no("The shape of " + quoted(toUtf8(n.text)) + " is unknown, so the result can't be checked.");
        const Matrix m = Matrix{size, 0, 0, size, s.x, s.y} * place;
        const Rect box = moved(em, m);
        if (!box.grown(3).intersects(clip) || !box.grown(3).intersects({0, 0, double(w), double(h)})) continue;
        const int left = std::max(0, int(box.x0) - 2), top = std::max(0, int(box.y0) - 2);
        const int cw = std::min(w, int(box.x1) + 3) - left, ch = std::min(h, int(box.y1) + 3) - top;
        if (cw <= 0 || ch <= 0) continue;
        const Matrix local = m * Matrix{1, 0, 0, 1, double(-left), double(-top)};
        const Gray g = n.face ? drawGlyph(*n.face, n.gid, local, cw, ch) : drawOutline(outline, local, cw, ch);
        const uint8_t darkest = *std::max_element(g.px.begin(), g.px.end());
        const int solid = std::min(170, int(darkest * 0.8));
        const auto all = std::count_if(g.px.begin(), g.px.end(), [&](uint8_t p) { return p >= solid; });
        const int reach = all < 100 ? 2 : 1;
        int total = 0, hit = 0, covered = 0;
        double color[3] = {};
        std::vector<std::pair<int, int>> missed;
        for (int r = 0; r < ch; r++)
          for (int c = 0; c < cw; c++) {
            const uint8_t want = g.px[size_t(r) * cw + c];
            const int a = left + c, d = top + r;
            uint8_t &e = expected[size_t(d) * w + a];
            e = std::max(e, want);
            if (!darkest || want < solid || other != &l) continue;
            // Along the edge of the clip it depends on rounding.
            if (a < clip.x0 + reach + 1 || a > clip.x1 - reach - 2) continue;
            if (d < clip.y0 + reach + 1 || d > clip.y1 - reach - 2) continue;
            total++;
            bool found = false;
            for (int dy = -reach; dy <= reach && !found; dy++)
              for (int dx = -reach; dx <= reach && !found; dx++) found = drawnAt(a + dx, d + dy) > 6;
            if (found) {
              hit++;
              for (int k = 0; k < 3; k++) color[k] += x.at(x0 + a, y0 + d)[k];
            } else {
              missed.emplace_back(x0 + a, y0 + d);
            }
          }
        // Where a letter crosses something of its own colour nothing changes, but the ink is there.
        if (hit * 3 > total)
          for (auto [a, d] : missed) {
            bool same = true;
            for (int k = 0; k < 3; k++) same &= std::abs(x.at(a, d)[k] - color[k] / hit) < 60;
            covered += same;
          }
        // Letters of a few pixels are looked at again from close up.
        if (!v.isClose && all < 12 && total > 0 && hit < total) return no("");
        if (total >= 3 && hit + covered < 0.9 * total)
          return no(quoted(toUtf8(n.text)) + (hit == 0 ? " couldn't be seen there. It would be covered, or have the colour of its background."
                                                       : " would be partly covered there."));
      }
    }
    int stray = 0, solid = 0;
    for (int r = 0; r < h; r++)
      for (int c = 0; c < w; c++) {
        solid += expected[size_t(r) * w + c] > 127;
        if (drawnAt(c, r) <= 8) continue;  // elsewhere the two pictures are the same
        bool near = false;
        for (int dy = -2; dy <= 2 && !near; dy++)
          for (int dx = -2; dx <= 2 && !near; dx++) {
            const int a = c + dx, d = r + dy;
            near = a >= 0 && d >= 0 && a < w && d < h && expected[size_t(d) * w + a] > 0;
          }
        stray += !near;
      }
    if (stray > std::max(4, solid / 100)) return no("The letters of " + nameOf(form_.widgets[l.widget].field) + " are drawn with a different shape than expected.");
    return true;
  }

  bool surroundings(int page, const std::vector<const WidgetLook *> &looks, View &was, View &is, const Matrix &toView, double vw, double vh) {
    const double scale = std::min({2.0, std::sqrt(6e6 / (vw * vh)), kLongestSide / vw, kLongestSide / vh});
    Window v;
    v.pageW = v.w = std::max(1, int(vw * scale)), v.pageH = v.h = std::max(1, int(vh * scale));
    v.scaleX = v.w / vw, v.scaleY = v.h / vh;
    const Picture a = draw(was, page, v), b = draw(is, page, v);
    std::vector<bool> inside(size_t(v.w) * v.h);
    for (auto *l : looks) {
      const Rect r = moved(areaOf(*l, toView), v.pixels()).grown(1.5);
      for (int y = std::max(0, int(r.y0)); y < std::min(v.h, int(std::ceil(r.y1))); y++)
        for (int x = std::max(0, int(r.x0)); x < std::min(v.w, int(std::ceil(r.x1))); x++) inside[size_t(y) * v.w + x] = true;
    }
    for (int y = 0; y < v.h; y++)
      for (int x = 0; x < v.w; x++)
        if (difference(a.at(x, y), b.at(x, y)) > 2) (inside[size_t(y) * v.w + x] ? report_.inside : report_.outside)++;
    if (report_.outside) return fail("The page changed outside the fields (" + std::to_string(report_.outside) + " pixels).");
    return true;
  }

  const FillCheck &in_;
  const Form &form_;
  const FillPlan &plan_;
  QPDF after_;
  FontCache fonts_;
  Form now_;
  std::map<int, int> nowAt_;  // widgets of the form as it was, in the saved one
  std::unique_ptr<View> proof_;
  std::map<const FormLetter *, Outline> shapes_;  // of letters whose font viewers supply
  std::string why_;
  CheckReport report_;
};

}  // namespace

CheckReport checkFill(const FillCheck &in) { return FillChecker(in).run(); }

}  // namespace qc
