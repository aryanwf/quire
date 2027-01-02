// Planning new values for the fields of a form, and writing them.
#include <algorithm>
#include <cmath>
#include <qpdf/Buffer.hh>

#include "forms.h"

namespace qc {

namespace {

constexpr size_t kLongestText = 50000;
constexpr size_t kMostRefreshed = 1000;

std::string quoted(const std::string &s) { return "\u201C" + s + "\u201D"; }
std::string called(const FormField &f) { return f.name.empty() ? "This field" : "The field " + quoted(f.label.empty() ? f.name : f.label); }

// Composed letters and plain spaces, as in a line, but with line breaks and with all spaces.
bool cleanText(const std::string &utf8, bool multiline, std::u32string &out, std::string &why) {
  std::u32string raw;
  out.clear();
  if (!fromUtf8(utf8, raw)) {
    why = "The new text isn't valid UTF-8.";
    return false;
  }
  std::u32string line;
  auto flush = [&] {
    size_t lead = 0, trail = line.size();
    while (lead < line.size() && isSpace(line[lead])) lead++;
    while (trail > lead && isSpace(line[trail - 1])) trail--;
    std::u32string middle;
    if (!normalizeInput(toUtf8(line.substr(lead, trail - lead)), middle, why)) return false;
    out += std::u32string(lead, U' ') + middle + std::u32string(line.size() - trail, U' ');
    line.clear();
    return true;
  };
  for (size_t i = 0; i < raw.size(); i++) {
    const char32_t c = raw[i];
    if (c != U'\n' && c != U'\r' && c != 0x2028 && c != 0x2029) {
      line += c;
      continue;
    }
    if (c == U'\r' && i + 1 < raw.size() && raw[i + 1] == U'\n') i++;
    if (!multiline) {
      why = "This field holds a single line.";
      return false;
    }
    if (!flush()) return false;
    out += U'\n';
  }
  return flush();
}

// What an existing look shows, without spaces.
std::u32string shownBy(QPDF &pdf, Object look, FontCache &fonts) {
  Object page = Object::newDictionary();
  page.replaceKey("/Type", Object::newName("/Page"));
  page.replaceKey("/Contents", look);
  page.replaceKey("/Resources", get(look, "/Resources"));
  std::u32string out;
  for (auto &g : readPage(pdf, QPDFPageObjectHelper(page), fonts).glyphs) out += g.text;
  return fold(out);
}

class FillPlanner {
 public:
  FillPlanner(QPDF &pdf, const std::string &bytes, const Form &form, const FillRequest &request, const SuppliedFonts &supplied, View &view,
              FontCache &fonts)
      : pdf_(pdf), bytes_(bytes), form_(form), request_(request), view_(view), fonts_(fonts) {
    plan_.supplied = supplied;
  }

  FillPlan run() {
    if (!request_.problem.empty()) return refuse(request_.problem);
    if (form_.kind == QC_FORM_NONE || form_.kind == QC_FORM_ONLY_XFA || (!form_.canFill && !form_.message.empty())) return refuse(form_.message);
    std::set<int> seen;
    for (auto &c : request_.changes) {
      const FormField &f = form_.fields[c.field];
      if (!f.canFill) return refuse(f.detail.empty() ? "This field can't be filled in." : f.detail);
      if (!seen.insert(c.field).second) return refuse(called(f) + " is filled in twice.");
      if (!take(c)) return std::move(plan_);
    }
    if (!plan_.changes) {
      plan_.possible = true;
      plan_.message = "Nothing changed.";
      return std::move(plan_);
    }
    if (!missing_.empty()) {
      plan_.message = why_;
      if (std::none_of(plan_.letters.begin(), plan_.letters.end(), [](const PlanLetter &l) { return l.unsupported; }) && missingIn_)
        plan_.candidates = missingIn_->candidates(missing_);
      return std::move(plan_);
    }
    decideHow();
    if (!plan_.message.empty()) return std::move(plan_);
    plan_.possible = true;
    plan_.message = plan_.consent                       ? "Filling this in invalidates the digital signature: " + reason_
                    : isCut_                         ? "The letters are higher than the box, so a part of them doesn't show."
                    : plan_.flags & QC_FILL_TOO_LONG ? "The text is longer than its box, so a part of it doesn't show."
                    : isStandIn_                     ? "The form doesn't contain the font it asks for, so a standard font is used."
                                                     : "Ready.";
    return std::move(plan_);
  }

 private:
  FillPlan refuse(const std::string &why) {
    plan_.message = why;
    plan_.possible = false;
    return std::move(plan_);
  }
  bool no(const std::string &why) {
    plan_.message = why;
    return false;
  }

  Writer &writerFor(const Style &style) {
    const bool standIn = !isDict(style.dict);
    std::shared_ptr<PdfFont> font;
    if (standIn) {
      auto &known = standIns_[style.font];
      if (!known) known = PdfFont::load(standInFont(style.font));
      font = known;
    } else if (style.dict.isIndirect()) {
      font = loadFont(style.dict, fonts_);
    } else {
      for (auto &d : direct_)
        if (d->dict.isSameObjectAs(style.dict)) font = d;
      if (!font) direct_.push_back(font = PdfFont::load(style.dict));
    }
    auto &writer = plan_.writers[font.get()];
    if (writer) return *writer;
    // Other parts of the same font among the form's.
    std::vector<std::shared_ptr<PdfFont>> others;
    if (const Object all = get(get(form_.dict, "/DR"), "/Font"); isDict(all) && font->embedded())
      for (auto &[name, d] : all.getDictAsMap()) {
        const Object base = get(d, "/BaseFont");
        if (others.size() < 20 && d.isIndirect() && base.isName() && stripSubsetPrefix(base.getName().substr(1)) == font->name &&
            d.getObjGen() != font->dict.getObjGen())
          others.push_back(loadFont(d, fonts_));
      }
    writer = std::make_unique<Writer>(font, standIn, std::move(others), plan_.supplied, request_.matchFont, view_);
    return *writer;
  }

  // The look of a widget of a text field or list with this content.
  WidgetLook lookOf(int widget, const std::u32string &text, const std::vector<int> &selected) {
    const FormWidget &w = form_.widgets[widget];
    const FormField &f = form_.fields[w.field];
    WidgetLook l;
    l.widget = widget;
    l.style = styleOf(form_, f, w);
    l.frame = qc::frameOf(w);
    l.writer = &writerFor(l.style);
    if (l.frame.w < 1 || l.frame.h < 1) return l;
    const Object top = inheritedFrom(f.holders[0], "/TI");
    l.layout = layOut(f, l.frame, l.style.size, text, selected, top.isInteger() ? int(std::clamp<long long>(top.getIntValue(), 0, 1 << 30)) : 0, *l.writer);
    return l;
  }

  void report(const std::u32string &text, Writer &writer) {
    for (char32_t c : text) {
      if (c == U'\n') {
        plan_.letters.push_back({U"\n", QC_STEP_ORIGINAL, false, writer.font->name, ""});
        continue;
      }
      plan_.letters.push_back(writer.letter(c).report);
    }
  }

  // Letters without a shape, wherever they stand.
  void judge(const WidgetLook &l) {
    isStandIn_ |= l.writer && l.writer->isStandIn && !l.layout.letters.empty();
    for (auto &s : l.layout.letters) {
      const FormLetter &x = *s.letter;
      if (x.fresh.isSpace()) continue;
      if (!x.found) {
        if (missing_.empty()) why_ = x.report.detail, missingIn_ = l.writer;
        if (missingIn_ == l.writer) missing_.insert(x.fresh.text);
        continue;
      }
      if (x.report.step == QC_STEP_COMPLETED || x.report.step == QC_STEP_MATCHED) plan_.flags |= QC_FILL_FONT_CHANGED;
      else if (!x.font->embedded()) plan_.flags |= QC_FILL_NOT_EMBEDDED;
      isForeign_ |= x.fresh.source != NewLetter::Encoded || x.font != l.writer->font.get();
    }
  }

  bool take(const FieldChange &change) {
    FieldChange c = change;
    const FormField &f = form_.fields[c.field];
    if (f.type == QC_FIELD_CHECKBOX || f.type == QC_FIELD_RADIO) return takeButton(c);
    std::u32string shown;
    if (f.type == QC_FIELD_TEXT) {
      if (!c.hasText) return no(called(f) + " needs a text.");
      if (f.maxLength > 0 && c.text.size() > size_t(f.maxLength))
        return no(called(f) + " holds at most " + std::to_string(f.maxLength) + (f.maxLength == 1 ? " letter." : " letters."));
      shown = c.text;
      c.value = toUtf8(c.text);
    } else {
      const auto &options = *f.options;
      if (c.hasText) {
        const std::string text = toUtf8(c.text);
        c.options.clear();
        for (size_t i = 0; i < options.size() && c.options.empty(); i++)
          if (options[i].shown == text) c.options.push_back(int(i));
        if (c.options.empty() && !(f.flags & QC_FIELD_CUSTOM_TEXT) && !text.empty()) return no(quoted(text) + " isn't among the choices of this field.");
        c.hasText = c.options.empty() && !text.empty();
        shown = c.text;
        c.value = text;
      }
      std::sort(c.options.begin(), c.options.end());
      c.options.erase(std::unique(c.options.begin(), c.options.end()), c.options.end());
      if (c.options.size() > 1 && !(f.flags & QC_FIELD_MULTI_SELECT)) return no(called(f) + " takes only one choice.");
      if (!c.options.empty()) {
        c.value = options[c.options[0]].shown;
        fromUtf8(c.value, shown);
        for (auto &x : shown)
          if (x == U'\n' || x == U'\t') x = U' ';
      }
    }
    if (shown.size() > kLongestText) return no("This text is too long.");
    bool same = c.value == f.value && (f.type == QC_FIELD_TEXT || c.options == f.selected) && !form_.needsLooks;
    for (int w : f.widgets) same &= get(form_.widgets[w].object.getKey("/AP"), "/N").isStream();
    if (same) return true;
    plan_.changes = true;
    bool isFirst = true;
    for (int w : f.widgets) {
      WidgetLook l = lookOf(w, shown, c.options);
      if (isFirst) {
        if (f.type == QC_FIELD_LIST) {
          for (int o : c.options) {
            std::u32string t;
            fromUtf8(options(f, o), t);
            report(t, *l.writer);
          }
        } else {
          report(shown, *l.writer);
        }
        isFirst = false;
      }
      judge(l);
      if (l.layout.tooLong && form_.widgets[w].listed && missing_.empty()) {
        if (f.type == QC_FIELD_TEXT && f.bits & kNoScroll) return no("This text is longer than its box, which this form doesn't allow.");
      }
      if ((l.layout.tooLong || l.layout.isCut) && form_.widgets[w].listed) plan_.flags |= QC_FILL_TOO_LONG, isCut_ |= l.layout.isCut;
      plan_.looks.push_back(std::move(l));
    }
    if (f.flags & QC_FIELD_FORMATTED) plan_.flags |= QC_FILL_SCRIPTS;
    plan_.fields.push_back(std::move(c));
    return true;
  }
  static const std::string &options(const FormField &f, int i) { return (*f.options)[i].shown; }

  // A name for the state of a button without a look.
  std::string newState(const FormField &f, size_t at) const {
    if (f.type == QC_FIELD_CHECKBOX) {
      for (int w : f.widgets)
        if (!form_.widgets[w].state.empty()) return form_.widgets[w].state;
      for (const char *key : {"/V", "/DV"})
        if (const Object v = inheritedFrom(f.holders[0], key); v.isName() && v.getName() != "/Off" && v.getName().size() > 1) return v.getName().substr(1);
      return "Yes";
    }
    for (std::string name = std::to_string(at);; name += "a")
      if (std::none_of(f.widgets.begin(), f.widgets.end(), [&](int w) { return form_.widgets[w].state == name; })) return name;
  }

  bool takeButton(FieldChange &c) {
    const FormField &f = form_.fields[c.field];
    if (c.hasText || !c.options.empty()) return no(called(f) + " can only be switched on or off.");
    if (!c.on && f.flags & QC_FIELD_NO_TOGGLE_OFF && form_.widgets[c.widget].isOn) return no("One of these choices always has to be on.");
    std::vector<WidgetLook> looks;
    std::string chosen;
    for (size_t k = 0; k < f.widgets.size(); k++) {
      WidgetLook l;
      l.widget = f.widgets[k];
      const FormWidget &w = form_.widgets[l.widget];
      l.frame = qc::frameOf(w);
      l.isNew = w.state.empty();
      l.state = l.isNew ? newState(f, k) : w.state;
      if (l.widget == c.widget) chosen = l.state;
      looks.push_back(std::move(l));
    }
    bool same = true;
    const bool together = f.type == QC_FIELD_CHECKBOX || f.bits & kUnison;
    for (auto &l : looks) {
      const FormWidget &w = form_.widgets[l.widget];
      // Switching off one of several takes the whole field off: it has only one value.
      if (c.on) l.on = l.widget == c.widget || (together && l.state == chosen);
      else l.on = !form_.widgets[c.widget].isOn && w.isOn;
      same &= l.on == w.isOn;
    }
    c.value.clear();
    for (auto &l : looks)
      if (l.on && c.value.empty()) c.value = l.state;
    if (same && !form_.needsLooks) return true;
    plan_.changes = true;
    for (auto &l : looks) {
      if (l.on && l.isNew) plan_.flags |= QC_FILL_NOT_EMBEDDED;
      plan_.looks.push_back(std::move(l));
    }
    if (f.flags & QC_FIELD_FORMATTED) plan_.flags |= QC_FILL_SCRIPTS;
    plan_.fields.push_back(c);
    return true;
  }

  // Whether signatures survive, and what has to go.
  void decideHow() {
    if (form_.calculates) plan_.flags |= QC_FILL_SCRIPTS;
    if (form_.isSigned()) {
      if (reason_ = whyBroken(); reason_.empty()) {
        plan_.flags |= QC_FILL_APPENDED;
        return;
      }
      reason_[0] = char(tolower(uint8_t(reason_[0])));
      plan_.flags |= QC_FILL_BREAKS_SIGNATURE;
      plan_.consent |= QC_ALLOW_BREAK_SIGNATURE;
    }
    if (form_.hasXfa) plan_.flags |= QC_FILL_DROPS_XFA;
    if (form_.hasRights) plan_.flags |= QC_FILL_DROPS_USAGE_RIGHTS;
    if (form_.needsLooks) refresh();
  }

  std::string whyBroken() {
    if (!form_.signatures.allowsForms) return form_.signatures.why.empty() ? "it doesn't allow any change." : form_.signatures.why;
    std::set<QPDFObjGen> objects;
    for (auto &c : plan_.fields) {
      const FormField &f = form_.fields[c.field];
      if (f.flags & QC_FIELD_LOCKED) return "it fixes this field.";
      if (needsNumbers(f, c)) return "some programs take a change of this list for a forbidden one.";
      for (auto &h : f.holders) {
        if (!inheritedFrom(h, "/RV").isNull()) return "the field also has a formatted text, which would have to go.";
        if (!h.isIndirect() || topIsUnlisted(h)) return "the field isn't connected to the form as it should be.";
        objects.insert(h.getObjGen());
      }
      for (int w : f.widgets)
        if (!form_.widgets[w].object.isIndirect()) return "the field isn't connected to the form as it should be.";
    }
    if (form_.hasXfa) return "the form has a second copy for Adobe's programs, which would no longer agree.";
    if (form_.hasRights) return "the file has extra rights for Adobe Reader, which would end.";
    if (form_.needsLooks && isForeign_) return "readers draw the fields of this form with its own fonts, which lack some of these letters.";
    if (!form_.appendProblem) {
      std::string why;
      const bool works = appendChanges(bytes_, pdf_, objects, why) != nullptr;
      form_.appendProblem = works ? "" : why.empty() ? "the file can't be continued safely." : why;
    }
    return *form_.appendProblem;
  }

  // Whether the value alone doesn't say which entries are chosen. Otherwise a list of their numbers (/I) can stay as it is:
  // where the two differ, the value counts. Programs that check signatures don't expect that list to change.
  static bool needsNumbers(const FormField &f, const FieldChange &c) {
    if (c.hasText || (f.type != QC_FIELD_DROPDOWN && f.type != QC_FIELD_LIST)) return false;
    if (c.options.size() != 1) return c.options.size() > 1 || !inheritedFrom(f.holders[0], "/I").isNull();
    const auto &options = *f.options;
    return std::count_if(options.begin(), options.end(), [&](const FormOption &o) { return o.value == options[c.options[0]].value; }) > 1;
  }

  bool topIsUnlisted(Object o) const {
    for (int i = 0; i < 64 && isDict(o); i++, o = o.getKey("/Parent"))
      for (auto &u : form_.unlisted)
        if (u.isSameObjectAs(o)) return true;
    return false;
  }

  // Readers draw every field of this form anew, and not all of them as it was written here. So that they show the looks
  // that are checked, the request for it goes, provided that no other field depends on it.
  void refresh() {
    std::set<int> changed;
    for (auto &c : plan_.fields) changed.insert(c.field);
    std::vector<WidgetLook> looks;
    const uint32_t flags = plan_.flags;
    const bool foreign = isForeign_, standIn = isStandIn_;
    plan_.flags = 0;
    bool all = form_.widgets.size() <= kMostRefreshed;
    for (size_t i = 0; i < form_.fields.size() && all; i++) {
      const FormField &f = form_.fields[i];
      if (changed.count(int(i)) || f.type == QC_FIELD_SIGNATURE || f.type == QC_FIELD_BUTTON || f.flags & QC_FIELD_PASSWORD) continue;
      std::u32string text;
      fromUtf8(f.value, text);
      if (text.size() > kLongestText) all = false;
      for (size_t k = 0; k < f.widgets.size() && all; k++) {
        const FormWidget &w = form_.widgets[f.widgets[k]];
        const Object look = get(w.object.getKey("/AP"), "/N");
        if (!w.listed) continue;
        if (f.type == QC_FIELD_CHECKBOX || f.type == QC_FIELD_RADIO) {
          if (!w.state.empty()) continue;
          WidgetLook l;
          l.widget = f.widgets[k];
          l.frame = qc::frameOf(w);
          l.isNew = l.refreshed = true;
          l.state = newState(f, k);
          l.on = w.isOn;
          looks.push_back(std::move(l));
          continue;
        }
        if (look.isStream() && f.flags & (QC_FIELD_FORMATTED | QC_FIELD_CALCULATED)) continue;
        if (look.isStream() && f.type != QC_FIELD_LIST && shownBy(pdf_, look, fonts_) == fold(text)) continue;
        WidgetLook l = lookOf(f.widgets[k], text, f.selected);
        l.refreshed = true;
        missing_.clear();
        judge(l);
        // Another font would be a change nobody asked for.
        all = missing_.empty() && !(plan_.flags & QC_FILL_FONT_CHANGED);
        looks.push_back(std::move(l));
      }
    }
    missing_.clear();
    plan_.flags = flags, isForeign_ = foreign, isStandIn_ = standIn;
    if (all) {
      plan_.clearsNeedsLooks = true;
      for (auto &l : looks) plan_.looks.push_back(std::move(l));
    } else if (isForeign_) {
      plan_.message = "Readers draw the fields of this form with its own fonts, which lack some of these letters.";
    }
  }

  QPDF &pdf_;
  const std::string &bytes_;
  const Form &form_;
  const FillRequest &request_;
  View &view_;
  FontCache &fonts_;
  FillPlan plan_;
  std::map<std::string, std::shared_ptr<PdfFont>> standIns_;
  std::vector<std::shared_ptr<PdfFont>> direct_;
  std::set<std::u32string> missing_;
  Writer *missingIn_ = nullptr;
  std::string why_, reason_;
  bool isCut_ = false, isStandIn_ = false;
  bool isForeign_ = false;  // a letter comes from elsewhere than the field's own font
};

// ---- Writing ---------------------------------------------------------------

std::string hexString(const std::string &s) {
  static const char *d = "0123456789ABCDEF";
  std::string o = "<";
  for (unsigned char c : s) o += d[c >> 4], o += d[c & 15];
  return o + ">";
}

Object textObject(const std::string &utf8) {
  std::string s;
  for (char c : utf8) s += c == '\n' ? '\r' : c;
  Object o = Object::newUnicodeString(s);
  if (o.getUTF8Value() == s) return o;
  // The bytes of a short encoding would be taken for a mark of another one.
  std::u32string u;
  fromUtf8(s, u);
  std::string wide = "\xFE\xFF";
  auto unit = [&](uint32_t v) { wide += char(v >> 8 & 255), wide += char(v & 255); };
  for (char32_t c : u) {
    if (c >= 0x10000) unit(0xD800 + ((c - 0x10000) >> 10)), unit(0xDC00 + ((c - 0x10000) & 0x3FF));
    else unit(c);
  }
  return Object::newString(wide);
}

class FillWriter {
 public:
  FillWriter(QPDF &pdf, Form &form, const FillPlan &plan) : pdf_(pdf), form_(form), plan_(plan) {}

  Written run() {
    makeFonts();
    // First the looks, which still need the old ones.
    for (auto &l : plan_.looks) writeLook(l);
    for (auto &c : plan_.fields) writeValue(c);
    if (plan_.flags & QC_FILL_DROPS_XFA) {
      form_.dict.removeKey("/XFA");
      form_.root.removeKey("/NeedsRendering");
    }
    if (plan_.flags & QC_FILL_DROPS_USAGE_RIGHTS) {
      Object perms = form_.root.getKey("/Perms");
      perms.removeKey("/UR3");
      perms.removeKey("/UR");
      if (perms.getKeys().empty()) form_.root.removeKey("/Perms");
    }
    if (plan_.clearsNeedsLooks) form_.dict.removeKey("/NeedAppearances");
    return std::move(out_);
  }

 private:
  struct Bundle {
    std::vector<NewGlyph> glyphs;
    std::map<std::u32string, size_t> index;
    NewFont font;
  };

  void touch(Object o) {
    if (o.isIndirect()) out_.objects.insert(o.getObjGen());
  }

  void makeFonts() {
    for (auto &l : plan_.looks)
      for (auto &s : l.layout.letters) {
        const NewLetter &n = s.letter->fresh;
        if (!s.letter->found || n.source == NewLetter::Gap || n.source == NewLetter::Encoded) continue;
        Bundle &b = n.source == NewLetter::Supplied ? supplied_[n.face] : aliases_[s.letter->font];
        if (b.index.emplace(n.text, b.glyphs.size()).second) b.glyphs.push_back({n.gid, n.text, n.width});
      }
    for (auto &a : aliases_) a.second.font = aliasFont(pdf_, *a.first, a.second.glyphs);
    for (auto &a : supplied_) a.second.font = embedFont(pdf_, *a.first, a.second.glyphs);
  }

  // The font's object and the bytes that show a letter.
  std::pair<Object, std::string> codeOf(const FormLetter &l) {
    const NewLetter &n = l.fresh;
    if (n.source != NewLetter::Encoded) {
      const Bundle &b = n.source == NewLetter::Supplied ? supplied_.at(n.face) : aliases_.at(l.font);
      return {b.font.dict, b.font.codes[b.index.at(n.text)]};
    }
    Object dict = l.font->dict;
    if (!dict.isIndirect()) {
      auto &made = direct_[l.font];
      if (!isDict(made)) made = pdf_.makeIndirectObject(dict.shallowCopy());
      dict = made;
    }
    return {dict, l.font->encode(n.code)};
  }

  void writeLook(const WidgetLook &l) {
    FormWidget &w = form_.widgets[l.widget];
    const FormField &f = form_.fields[w.field];
    if (!l.writer) return writeButton(l, w, f);
    touch(w.object);
    if (l.frame.w < 1 || l.frame.h < 1) return w.object.removeKey("/AP");
    const Decor decor = decorOf(f, w, l.frame, form_.needsLooks);
    const double b = l.frame.border;
    auto box = [](double x0, double y0, double x1, double y1) {
      return formatNumber(x0, 4) + " " + formatNumber(y0, 4) + " " + formatNumber(x1 - x0, 4) + " " + formatNumber(y1 - y0, 4) + " re";
    };
    std::string head = decor.before + (decor.before.empty() || decor.before.back() == '\n' ? "" : "\n") + "/Tx BMC\n", marks;
    std::string tail = "EMC\n" + decor.after;
    const std::string frame = "q\n" + box(b, b, l.frame.w - b, l.frame.h - b) + " W n\n";
    if (!l.layout.marked.empty()) {
      marks = "0.60001 0.75687 0.8549 rg\n";
      for (auto &r : l.layout.marked) marks += box(r.x0, r.y0, r.x1, r.y1) + " f\n";
    }
    Object fonts = Object::newDictionary();
    std::string text;
    // Every word starts at a place of its own, as in looks by Acrobat: readers round the widths of letters.
    std::map<QPDFObjGen, std::string> names;
    std::string now, bytes;
    size_t run = 0;
    double startX = 0, startY = 0, penX = 0, penY = 0, x = 0, y = 0;
    bool isFresh = true;
    auto flush = [&] {
      if (bytes.empty()) return;
      const std::string dx = formatNumber(startX - x, 4), dy = formatNumber(startY - y, 4);
      text += dx + " " + dy + " Td\n" + hexString(bytes) + " Tj\n";
      x += strtod(dx.c_str(), nullptr), y += strtod(dy.c_str(), nullptr);
      bytes.clear();
    };
    for (auto &s : l.layout.letters) {
      const NewLetter &n = s.letter->fresh;
      if (n.source == NewLetter::Gap || !s.letter->found) {
        isFresh = true;
        continue;
      }
      const auto [font, code] = codeOf(*s.letter);
      std::string &name = names[font.getObjGen()];
      if (name.empty()) {
        const bool own = s.letter->font == l.writer->font.get() && n.source == NewLetter::Encoded && l.style.font.size() > 1;
        int i = 1;
        name = own ? l.style.font : "/QF1";
        while (fonts.hasKey(name) || (!own && name == l.style.font)) name = "/QF" + std::to_string(++i);
        fonts.replaceKey(name, font);
      }
      if (isFresh || name != now || std::fabs(s.x - penX) > 1e-6 || s.y != penY) {
        flush();
        startX = s.x, startY = s.y, run = 0;
        if (name != now) text += escaped(name) + " " + formatNumber(l.layout.size, 4) + " Tf\n";
        now = name;
      }
      bytes += code;
      penX = s.x + n.width / 1000 * l.layout.size, penY = s.y;
      isFresh = n.isSpace() || s.letter->loose || ++run >= 24;
    }
    flush();
    std::string content = head, blank = head;
    if (!text.empty() || !marks.empty()) {
      content += frame + marks + (text.empty() ? "" : "BT\n" + l.style.color + "\n" + text + "ET\n") + "Q\n";
      blank += frame + marks + "Q\n";
    }
    Object resources = Object::newDictionary();
    if (!fonts.getKeys().empty()) resources.replaceKey("/Font", fonts);
    const Object look = newLook(pdf_, w, l.frame, content + tail, resources);
    out_.blanks.emplace_back(look, blank + tail);
    Object looks = Object::newDictionary();
    looks.replaceKey("/N", look);
    w.object.replaceKey("/AP", looks);
  }
  static std::string escaped(const std::string &name) { return Object::newName(name).unparse(); }

  void writeButton(const WidgetLook &l, FormWidget &w, const FormField &f) {
    touch(w.object);
    if (l.isNew && l.frame.w >= 1 && l.frame.h >= 1) {
      std::string blank;
      Object states = Object::newDictionary(), looks = Object::newDictionary();
      const Object old = get(w.object.getKey("/AP"), "/N");
      const Object on = buttonLook(pdf_, form_, f, w, true, &blank);
      if (l.on) out_.blanks.emplace_back(on, blank);
      states.replaceKey("/" + l.state, on);
      const bool hasOff = isDict(old) && old.getKey("/Off").isStream();
      states.replaceKey("/Off", hasOff ? old.getKey("/Off") : buttonLook(pdf_, form_, f, w, false, nullptr));
      looks.replaceKey("/N", states);
      w.object.replaceKey("/AP", looks);
    }
    w.object.replaceKey("/AS", Object::newName(l.on ? "/" + l.state : "/Off"));
  }

  // Sets or removes a value, also where a group above the field has one.
  void put(Object holder, const std::string &key, Object value, Object empty) {
    if (!value.isNull()) return holder.replaceKey(key, value);
    holder.removeKey(key);
    if (!inheritedFrom(holder, key).isNull()) holder.replaceKey(key, empty);
  }

  void writeValue(const FieldChange &c) {
    FormField &f = form_.fields[c.field];
    Object value = Object::newNull(), numbers = Object::newNull();
    const bool isChoice = f.type == QC_FIELD_DROPDOWN || f.type == QC_FIELD_LIST;
    if (f.type == QC_FIELD_TEXT || (isChoice && c.hasText)) {
      value = textObject(c.value);
    } else if (isChoice) {
      const auto &options = *f.options;
      if (c.options.size() == 1) value = textObject(options[c.options[0]].value);
      if (c.options.size() > 1) {
        value = Object::newArray();
        for (int o : c.options) value.appendItem(textObject(options[o].value));
      }
      if (!c.options.empty()) {
        numbers = Object::newArray();
        for (int o : c.options) numbers.appendItem(Object::newInteger(o));
      } else if (f.type == QC_FIELD_DROPDOWN) {
        value = Object::newString("");
      }
    } else {
      value = Object::newName(c.value.empty() ? "/Off" : "/" + c.value);
    }
    int top = -1;
    for (auto &l : plan_.looks)
      if (f.type == QC_FIELD_LIST && top < 0 && form_.widgets[l.widget].field == c.field) top = l.layout.top;
    for (auto &h : f.holders) {
      connect(h, f);
      touch(h);
      put(h, "/V", value, f.type == QC_FIELD_LIST ? Object::newArray() : Object::newString(""));
      h.removeKey("/RV");
      if (!isChoice || plan_.flags & QC_FILL_APPENDED) continue;
      put(h, "/I", numbers, Object::newArray());
      if (top > 0 || h.hasKey("/TI")) h.replaceKey("/TI", Object::newInteger(top));
    }
    for (int i : f.widgets) {
      Object w = form_.widgets[i].object;
      if (std::any_of(f.holders.begin(), f.holders.end(), [&](const Object &h) { return h.isSameObjectAs(w); })) continue;
      for (const char *key : {"/V", "/RV"}) w.removeKey(key);
      if (!(plan_.flags & QC_FILL_APPENDED)) w.removeKey("/I");
    }
  }

  // Programs that go by the form's list of fields wouldn't find the value of one that is missing there.
  void connect(Object holder, const FormField &f) {
    Object top = holder;
    for (int i = 0; i < 64 && isDict(top.getKey("/Parent")); i++) top = top.getKey("/Parent");
    auto it = std::find_if(form_.unlisted.begin(), form_.unlisted.end(), [&](const Object &u) { return u.isSameObjectAs(top); });
    if (it == form_.unlisted.end()) return;
    form_.unlisted.erase(it);
    if (!top.isIndirect()) {
      for (int i : f.widgets) {
        FormWidget &w = form_.widgets[i];
        if (!w.object.isSameObjectAs(top) || w.page < 0) continue;
        top = pdf_.makeIndirectObject(top);
        pdf_.getAllPages().at(size_t(w.page)).getKey("/Annots").setArrayItem(w.annotation, top);
        break;
      }
      if (!top.isIndirect()) return;
    }
    if (!isDict(form_.dict)) {
      form_.dict = pdf_.makeIndirectObject(Object::newDictionary());
      form_.root.replaceKey("/AcroForm", form_.dict);
    }
    if (!form_.dict.getKey("/Fields").isArray()) form_.dict.replaceKey("/Fields", Object::newArray());
    form_.dict.getKey("/Fields").appendItem(top);
  }

  QPDF &pdf_;
  Form &form_;
  const FillPlan &plan_;
  Written out_;
  std::map<const PdfFont *, Bundle> aliases_;
  std::map<const Face *, Bundle> supplied_;
  std::map<const PdfFont *, Object> direct_;
};

}  // namespace

bool readRequest(const Form &form, const qc_field_change *changes, int count, int matchFont, FillRequest &out) {
  out.matchFont = matchFont;
  for (int i = 0; i < count; i++) {
    const qc_field_change &c = changes[i];
    if (c.widget < 0 || size_t(c.widget) >= form.order.size() || c.option_count < 0 || (c.option_count > 0 && !c.options && !c.text)) return false;
    FieldChange f;
    f.widget = form.order[c.widget];
    f.field = form.widgets[f.widget].field;
    f.on = c.is_on != 0;
    const FormField &field = form.fields[f.field];
    if (c.text) {
      f.hasText = true;
      std::string why;
      if (!cleanText(c.text, field.flags & QC_FIELD_MULTILINE, f.text, why) && out.problem.empty()) out.problem = why;
    } else {
      for (int k = 0; k < c.option_count; k++) {
        if (c.options[k] < 0 || size_t(c.options[k]) >= field.options->size()) return false;
        f.options.push_back(c.options[k]);
      }
    }
    out.changes.push_back(std::move(f));
  }
  return true;
}

FillPlan planFill(QPDF &pdf, const std::string &bytes, const Form &form, const FillRequest &request, const SuppliedFonts &supplied,
                  View &view, FontCache &fonts) {
  return FillPlanner(pdf, bytes, form, request, supplied, view, fonts).run();
}

Written writeFill(QPDF &pdf, Form &form, const FillPlan &plan) { return FillWriter(pdf, form, plan).run(); }

}  // namespace qc
