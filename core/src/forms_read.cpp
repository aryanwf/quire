// Reading the fields of a form, whatever state they are in.
#include <algorithm>
#include <cmath>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDFPageDocumentHelper.hh>
#include <unordered_map>

#include "forms.h"

namespace qc {

namespace {

constexpr int kDeepest = 64;                 // levels of fields
constexpr size_t kMostWidgets = 50000;
constexpr size_t kMostNodes = 400000;        // of the tree of fields
constexpr size_t kMostOptions = 200000;
constexpr size_t kMostText = 64u << 20;      // of all values and options
constexpr double kLargestBox = 20000;        // points

std::string utf8(const std::string &s) {
  std::u32string u;
  if (fromUtf8(s, u)) return s;
  return Object::newString(s).getUTF8Value();
}

std::string stateName(const std::string &name) { return name.empty() ? "" : name.substr(1); }

bool isScript(Object action) {
  for (auto &a : actionsFrom(action))
    if (get(a, "/S").isNameAndEquals("/JavaScript")) return true;
  return false;
}

struct ByObject {
  size_t operator()(const QPDFObjGen &g) const { return size_t(g.getObj()) * 65599u + size_t(g.getGen()); }
};

// Which fields a signature fixes.
struct Lock {
  bool all = false, except = false;
  std::set<std::string> names;
  explicit Lock(Object d) {
    const Object action = get(d, "/Action");
    all = action.isNameAndEquals("/All");
    except = action.isNameAndEquals("/Exclude");
    for (auto &n : listOf(get(d, "/Fields")))
      if (n.isString()) names.insert(n.getUTF8Value());
    // Not one of the three that exist: better too strict.
    if (!all && !except && !action.isNameAndEquals("/Include")) all = true;
  }
  bool covers(const std::string &field) const {
    if (all) return true;
    bool listed = names.count(field) > 0;
    for (size_t dot = field.find('.'); dot != std::string::npos && !listed; dot = field.find('.', dot + 1)) listed = names.count(field.substr(0, dot)) > 0;
    return listed != except;
  }
};

class FormReader {
 public:
  FormReader(QPDF &pdf, const std::string &bytes, bool allowed, FontCache &fonts) : pdf_(pdf), bytes_(bytes), allowed_(allowed), fonts_(fonts) {}

  Form run() {
    form_.root = pdf_.getRoot();
    form_.dict = form_.root.getKey("/AcroForm");
    form_.hasXfa = get(form_.dict, "/XFA").isStream() || isArray(get(form_.dict, "/XFA"));
    const Object flag = get(form_.dict, "/NeedAppearances");
    form_.needsLooks = flag.isBool() && flag.getBoolValue();
    const Object perms = form_.root.getKey("/Perms");
    form_.hasRights = isDict(get(perms, "/UR3")) || isDict(get(perms, "/UR"));
    const Object dynamic = form_.root.getKey("/NeedsRendering");
    climbDown();
    for (auto &p : QPDFPageDocumentHelper(pdf_).getAllPages()) pages_.push_back(p.getObjectHandle());
    for (size_t i = 0; i < pages_.size() && !tooMany_; i++) readPage(int(i));
    if (form_.widgets.empty() && !form_.hasXfa) {
      form_.message = "There is no form in this file.";
      return std::move(form_);
    }
    if (form_.hasXfa && (form_.widgets.empty() || (dynamic.isBool() && dynamic.getBoolValue()))) {
      form_.kind = QC_FORM_ONLY_XFA;
      form_.widgets.clear();
      form_.fields.clear();
      form_.message = "This is an XFA form, which only Adobe's programs can show and fill in.";
      return std::move(form_);
    }
    form_.kind = form_.hasXfa ? QC_FORM_WITH_XFA : QC_FORM_FIELDS;
    addStrays();
    form_.signatures = readSignatures(pdf_, bytes_);
    for (auto &f : form_.fields)
      if (!tooMany_) describe(f);
    if (form_.isSigned()) lock();
    for (size_t i = 0; i < pages_.size(); i++) sortPage(int(i));
    for (auto &f : form_.fields) {
      judge(f);
      bool seen = false;
      for (int w : f.widgets) seen |= form_.widgets[w].listed;
      f.canFill &= seen;
      form_.canFill |= f.canFill;
    }
    if (tooMany_) {
      form_.canFill = false;
      form_.message = "This form has too many fields to fill it in safely.";
    } else if (!allowed_) {
      form_.message = "The author of this file doesn't allow filling in the form.";
    } else if (!form_.canFill) {
      form_.message = "No field of this form takes a value.";
    }
    if (!form_.canFill)
      for (auto &f : form_.fields)
        if (f.canFill) f.canFill = false, f.detail = form_.message;
    return std::move(form_);
  }

 private:
  struct Spot {
    int widget;
    double x, y, h;  // displayed middle and height
    long rank;
  };

  Object parentOf(Object o) const {
    Object p = get(o, "/Parent");
    if (isDict(p)) return p;
    if (!o.isIndirect()) return Object::newNull();
    auto it = parents_.find(o.getObjGen());
    return it == parents_.end() ? Object::newNull() : it->second;
  }

  Object inherited(Object o, const std::string &key) const {
    for (int i = 0; i < kDeepest && isDict(o); i++, o = parentOf(o))
      if (Object v = o.getKey(key); !v.isNull()) return v;
    return Object::newNull();
  }

  // Everything below /Fields: who belongs to whom, and widgets that are on no page.
  void climbDown() {
    std::vector<Object> todo;
    size_t count = 0;
    for (auto &f : listOf(get(form_.dict, "/Fields"))) todo.push_back(f);
    while (!todo.empty() && count < kMostNodes) {
      Object o = todo.back();
      todo.pop_back();
      if (!isDict(o) || (o.isIndirect() && !known_.insert(o.getObjGen()).second)) continue;
      count++;
      if (o.isIndirect() && o.getKey("/Subtype").isNameAndEquals("/Widget")) strays_.push_back(o);
      if (Object kids = o.getKey("/Kids"); kids.isArray())
        for (auto &k : kids.getArrayAsVector()) {
          if (k.isIndirect() && !known_.count(k.getObjGen())) parents_.emplace(k.getObjGen(), o);
          todo.push_back(k);
        }
    }
    if (count >= kMostNodes) tooMany_ = true;
  }

  // The dictionary that holds the value: the nearest with a name.
  Object holderOf(Object widget) const {
    Object best = widget;
    Object o = widget;
    for (int i = 0; i < kDeepest && isDict(o); i++, o = parentOf(o)) {
      if (o.getKey("/T").isString()) return o;
      if (o.hasKey("/FT")) best = o;
    }
    return best;
  }

  std::string nameOf(Object o) const {
    std::vector<std::string> parts;
    size_t length = 0;
    for (int i = 0; i < kDeepest && isDict(o); i++, o = parentOf(o))
      if (Object t = o.getKey("/T"); t.isString()) {
        parts.push_back(t.getUTF8Value());
        if ((length += parts.back().size()) > 10000) break;
      }
    std::string name;
    for (size_t i = parts.size(); i-- > 0;) name += (name.empty() ? "" : ".") + parts[i];
    return name;
  }

  bool add(Object o, int page, int index) {
    const Object ft = inherited(o, "/FT");
    if (!ft.isName()) return false;
    Object holder = holderOf(o);
    const Object ff = inherited(holder, "/Ff");
    const long long bits = ff.isInteger() ? ff.getIntValue() : 0;
    qc_field_type type;
    if (ft.getName() == "/Tx") type = QC_FIELD_TEXT;
    else if (ft.getName() == "/Btn") type = bits & kPush ? QC_FIELD_BUTTON : bits & kRadio ? QC_FIELD_RADIO : QC_FIELD_CHECKBOX;
    else if (ft.getName() == "/Ch") type = bits & kCombo ? QC_FIELD_DROPDOWN : QC_FIELD_LIST;
    else if (ft.getName() == "/Sig") type = QC_FIELD_SIGNATURE;
    else return false;
    int field = -1;
    const bool shared = holder.isIndirect();
    if (auto it = byHolder_.find(holder.getObjGen()); shared && it != byHolder_.end()) field = it->second;
    std::string name;
    if (field < 0) {
      name = nameOf(holder);
      if ((text_ += name.size()) > kMostText) return tooMany_ = true, false;
      const std::string key = name + '\0' + char('0' + type);
      auto it = name.empty() ? byName_.end() : byName_.find(key);
      if (it != byName_.end()) {
        field = it->second;
        form_.fields[field].holders.push_back(holder);
      } else {
        field = int(form_.fields.size());
        FormField f;
        f.type = type;
        f.bits = bits;
        f.name = name;
        f.holders.push_back(holder);
        f.options = none_;
        form_.fields.push_back(std::move(f));
        if (!name.empty()) byName_[key] = field;
      }
      if (shared) byHolder_[holder.getObjGen()] = field;
      Object top = holder;
      for (int i = 0; i < kDeepest && isDict(parentOf(top)); i++) top = parentOf(top);
      if (!top.isIndirect() || !known_.count(top.getObjGen())) {
        const bool inside = !top.isIndirect() && std::any_of(top_.begin(), top_.end(), [&](const Object &t) { return t.isSameObjectAs(top); });
        if (!inside && (!top.isIndirect() || added_.insert(top.getObjGen()).second)) form_.unlisted.push_back(top);
      }
    }
    FormWidget w;
    w.object = o;
    w.field = field;
    w.page = page;
    w.annotation = index;
    form_.fields[field].widgets.push_back(int(form_.widgets.size()));
    form_.widgets.push_back(std::move(w));
    return true;
  }

  void readPage(int page) {
    if (page == 0)
      for (auto &f : listOf(get(form_.dict, "/Fields")))
        if (!f.isIndirect()) top_.push_back(f);
    const Object annots = get(pages_[page], "/Annots");
    if (!isArray(annots)) return;
    const Frame frame = qc::frameOf(pages_[page]);
    const Rect shown{frame.x0, frame.y0, frame.x1, frame.y1};
    const Matrix toView = viewMatrix(shown, frame.rotate);
    const int n = annots.getArrayNItems();
    for (int i = 0; i < n; i++) {
      Object a = annots.getArrayItem(i);
      if (!isDict(a) || !a.getKey("/Subtype").isNameAndEquals("/Widget")) continue;
      if (a.isIndirect() && !placed_.insert(a.getObjGen()).second) continue;
      if (form_.widgets.size() >= kMostWidgets) {
        tooMany_ = true;
        return;
      }
      if (!add(a, page, i)) continue;
      FormWidget &w = form_.widgets.back();
      readBox(w);
      const Object flags = a.getKey("/F");
      const long long f = flags.isInteger() ? flags.getIntValue() : 0;
      w.listed = !(f & (2 | 32)) && w.box.x1 - w.box.x0 >= 1 && w.box.y1 - w.box.y0 >= 1 && w.box.intersects(shown) && !inHiddenLayer(a);
      for (double x : {w.box.x0, w.box.x1})
        for (double y : {w.box.y0, w.box.y1}) w.view.add(toView.apply(x, y));
      w.rotation = (frame.rotate - w.turn + 360) % 360;
    }
  }

  void readBox(FormWidget &w) const {
    const Object r = w.object.getKey("/Rect");
    w.box = {0, 0, 0, 0};
    if (r.isArray() && r.getArrayNItems() == 4) {
      double v[4];
      bool sane = true;
      for (int i = 0; i < 4; i++) {
        v[i] = r.getArrayItem(i).isNumber() ? r.getArrayItem(i).getNumericValue() : NAN;
        sane &= std::isfinite(v[i]) && std::fabs(v[i]) < 1e6;
      }
      if (sane && std::fabs(v[2] - v[0]) <= kLargestBox && std::fabs(v[3] - v[1]) <= kLargestBox)
        w.box = {std::min(v[0], v[2]), std::min(v[1], v[3]), std::max(v[0], v[2]), std::max(v[1], v[3])};
    }
    const Object turn = get(w.object.getKey("/MK"), "/R");
    w.turn = turn.isNumber() ? quarterTurns(turn.getNumericValue()) : 0;
  }

  // Only the plain case of one layer that is off at the start.
  bool inHiddenLayer(Object annotation) {
    const Object layer = annotation.getKey("/OC");
    if (!isDict(layer) || !layer.isIndirect()) return false;
    if (!layersRead_) {
      layersRead_ = true;
      const Object d = get(form_.root.getKey("/OCProperties"), "/D");
      allOff_ = get(d, "/BaseState").isNameAndEquals("/OFF");
      for (auto &o : listOf(get(d, allOff_ ? "/ON" : "/OFF"))) layers_.insert(o.getObjGen());
    }
    if (!layer.getKey("/Type").isNameAndEquals("/OCG")) return false;
    return (layers_.count(layer.getObjGen()) > 0) != allOff_;
  }

  // Widgets that no page shows still hold the value of their field.
  void addStrays() {
    for (auto &o : strays_) {
      if (placed_.count(o.getObjGen()) || form_.widgets.size() >= kMostWidgets) continue;
      const Object holder = holderOf(o);
      if (!holder.isIndirect() || !byHolder_.count(holder.getObjGen())) continue;
      if (add(o, -1, -1)) readBox(form_.widgets.back());
    }
  }

  std::shared_ptr<const std::vector<FormOption>> readOptions(Object holder) {
    Object at = holder;
    for (int i = 0; i < kDeepest && isDict(at) && at.getKey("/Opt").isNull(); i++) at = parentOf(at);
    const Object list = get(at, "/Opt");
    if (!isArray(list)) return none_;
    const Object owner = list.isIndirect() ? list : at;
    if (auto it = options_.find(owner.getObjGen()); owner.isIndirect() && it != options_.end()) return it->second;
    auto out = std::make_shared<std::vector<FormOption>>();
    for (int i = 0, n = list.getArrayNItems(); i < n; i++) {
      if (++optionCount_ > kMostOptions || text_ > kMostText) {
        tooMany_ = true;
        break;
      }
      const Object o = list.getArrayItem(i);
      FormOption p;
      if (isArray(o)) {
        p.value = textOf(o.getArrayNItems() > 0 ? o.getArrayItem(0) : Object::newNull());
        p.shown = o.getArrayNItems() > 1 ? textOf(o.getArrayItem(1)) : p.value;
      } else {
        p.value = p.shown = textOf(o);
      }
      text_ += p.value.size() + p.shown.size();
      out->push_back(std::move(p));
    }
    if (owner.isIndirect()) options_[owner.getObjGen()] = out;
    return out;
  }

  Object valueOf(const FormField &f, const char *key = "/V") const {
    for (auto &h : f.holders)
      if (Object v = inherited(h, key); !v.isNull()) return v;
    // Some programs leave it with the widgets.
    for (int w : f.widgets)
      if (Object v = form_.widgets[w].object.getKey(key); !v.isNull()) return v;
    return Object::newNull();
  }

  void describe(FormField &f) {
    const Object holder = f.holders[0];
    if (const Object label = inherited(holder, "/TU"); label.isString()) f.label = textOf(label);
    auto flag = [&](long long bit, uint32_t ours) {
      if (f.bits & bit) f.flags |= ours;
    };
    flag(kReadOnly, QC_FIELD_READ_ONLY);
    flag(kRequired, QC_FIELD_REQUIRED);
    const Object q = inherited(f.widgets.empty() ? holder : form_.widgets[f.widgets[0]].object, "/Q"), all = get(form_.dict, "/Q");
    f.align = int(q.isInteger() ? q.getIntValue() : all.isInteger() ? all.getIntValue() : 0);
    if (f.align < 0 || f.align > 2) f.align = 0;
    for (const Object &o : {holder, form_.widgets[f.widgets[0]].object}) {
      const Object actions = get(o, "/AA");
      if (isScript(get(actions, "/C"))) f.flags |= QC_FIELD_CALCULATED;
      for (const char *k : {"/K", "/F", "/V"})
        if (isScript(get(actions, k))) f.flags |= QC_FIELD_FORMATTED;
    }
    if (f.flags & (QC_FIELD_CALCULATED | QC_FIELD_FORMATTED)) form_.hasScripts = true;
    if (f.flags & QC_FIELD_CALCULATED) form_.calculates = true;

    if (f.type == QC_FIELD_TEXT) {
      flag(kMultiline, QC_FIELD_MULTILINE);
      flag(kPassword, QC_FIELD_PASSWORD);
      const Object most = inherited(holder, "/MaxLen");
      f.maxLength = most.isInteger() ? int(std::clamp<long long>(most.getIntValue(), 0, 1 << 30)) : 0;
      if ((f.bits & kRich) || inherited(holder, "/RV").isString() || inherited(holder, "/RV").isStream()) f.flags |= QC_FIELD_RICH_TEXT;
      if ((f.bits & kComb) && f.maxLength > 0 && !(f.bits & (kMultiline | kPassword | kFile))) f.flags |= QC_FIELD_COMB;
      f.value = take(valueOf(f));
    } else if (f.type == QC_FIELD_DROPDOWN || f.type == QC_FIELD_LIST) {
      if (f.type == QC_FIELD_DROPDOWN) flag(kEdit, QC_FIELD_CUSTOM_TEXT);
      if (f.type == QC_FIELD_LIST) flag(kMultiSelect, QC_FIELD_MULTI_SELECT);
      f.options = readOptions(holder);
      readSelection(f);
    } else if (f.type == QC_FIELD_CHECKBOX || f.type == QC_FIELD_RADIO) {
      if (f.type == QC_FIELD_RADIO) flag(kNoToggleOff, QC_FIELD_NO_TOGGLE_OFF);
      readButtons(f);
    } else if (f.type == QC_FIELD_SIGNATURE) {
      if (get(valueOf(f), "/ByteRange").isArray()) f.flags |= QC_FIELD_SIGNED;
    }
    for (int i : f.widgets) {
      FormWidget &w = form_.widgets[i];
      if (f.type == QC_FIELD_SIGNATURE || f.type == QC_FIELD_BUTTON || w.page < 0) continue;
      const FieldBox frame = frameOf(w);
      w.padding = 2 * frame.border;
      if (f.type == QC_FIELD_CHECKBOX || f.type == QC_FIELD_RADIO) continue;
      const Style s = styleOf(form_, f, w);
      const auto font = loadFont(isDict(s.dict) ? s.dict : standInFont(s.font), fonts_);
      w.fontName = font->name;
      w.color = s.rgba;
      w.size = s.size;
      if (s.size > 0) continue;
      f.flags |= QC_FIELD_AUTO_SIZE;
      std::u32string text;
      fromUtf8(f.value, text);
      if (text.size() > 5000) text.resize(5000);
      w.size = fittingSize(f, frame, text, metricsOf(*font), [&](char32_t c) {
        const auto codes = font->codesFor(std::u32string(1, c));
        const double width = codes.empty() ? 0 : font->info(codes[0].value).width;
        return width > 0 ? width / 1000 : isSpace(c) ? 0.25 : 0.5;
      });
    }
  }

  std::string take(Object value) {
    std::string s = textOf(value);
    if ((text_ += s.size()) > kMostText) tooMany_ = true, s.clear();
    return s;
  }

  void readSelection(FormField &f) {
    const auto &options = *f.options;
    std::vector<std::string> values;
    for (auto &v : listOf(valueOf(f))) {
      if (values.size() > options.size() + 1) break;
      values.push_back(take(v));
    }
    const auto indexes = listOf(valueOf(f, "/I"));
    std::vector<int> picked;
    for (auto &i : indexes)
      if (i.isInteger() && i.getIntValue() >= 0 && i.getIntValue() < (long long)(options.size()) && picked.size() <= options.size())
        picked.push_back(int(i.getIntValue()));
    // The list of numbers counts only as long as it says the same as the value.
    bool agree = !picked.empty() && picked.size() == values.size();
    for (size_t i = 0; agree && i < picked.size(); i++) {
      const auto &o = options[picked[i]];
      agree = std::find(values.begin(), values.end(), o.value) != values.end() || std::find(values.begin(), values.end(), o.shown) != values.end();
    }
    if (agree) {
      f.selected = picked;
    } else {
      // Many fields can share one list.
      auto &[byValue, byShown] = places_[f.options.get()];
      if (byValue.empty() && !values.empty())
        for (size_t i = 0; i < options.size(); i++) byValue.emplace(options[i].value, int(i)), byShown.emplace(options[i].shown, int(i));
      for (auto &v : values) {
        auto it = byValue.find(v);
        if (it == byValue.end() && (it = byShown.find(v)) == byShown.end()) continue;
        f.selected.push_back(it->second);
      }
    }
    std::sort(f.selected.begin(), f.selected.end());
    f.selected.erase(std::unique(f.selected.begin(), f.selected.end()), f.selected.end());
    f.value = !f.selected.empty() ? options[f.selected[0]].shown : values.empty() ? "" : values[0];
  }

  void readButtons(FormField &f) {
    const auto exports = readOptions(f.holders[0]);
    const Object v = valueOf(f);
    const std::string value = v.isName() ? stateName(v.getName()) : v.isString() ? v.getStringValue() : "";
    std::map<QPDFObjGen, int> place;
    if (!exports->empty()) {
      const auto kids = listOf(f.holders[0].getKey("/Kids"));
      for (size_t i = 0; i < kids.size(); i++) place.emplace(kids[i].getObjGen(), int(i));
    }
    for (size_t k = 0; k < f.widgets.size(); k++) {
      FormWidget &w = form_.widgets[f.widgets[k]];
      const Object looks = get(w.object.getKey("/AP"), "/N"), as = w.object.getKey("/AS");
      if (isDict(looks) && !looks.isStream())
        for (auto &key : looks.getKeys())
          if (key != "/Off" && looks.getKey(key).isStream()) {
            w.state = stateName(key);
            break;
          }
      const std::string now = as.isName() ? stateName(as.getName()) : value;
      w.isOn = !now.empty() && now != "Off" && (w.state.empty() || now == w.state);
      const std::string state = w.state.empty() && w.isOn ? now : w.state;
      size_t at = k;
      if (auto it = place.find(w.object.getObjGen()); it != place.end()) at = size_t(it->second);
      if (!state.empty() && state.size() < 7 && state.find_first_not_of("0123456789") == std::string::npos) at = size_t(std::stol(state));
      w.choice = at < exports->size() ? (*exports)[at].shown : utf8(state);
      if (w.isOn && f.value.empty()) f.value = w.choice;
    }
  }

  void lock() {
    std::vector<Lock> locks;
    for (auto &f : form_.fields) {
      if (!(f.flags & QC_FIELD_SIGNED)) continue;
      const Object v = valueOf(f);
      for (auto &r : listOf(get(v, "/Reference")))
        if (get(r, "/TransformMethod").isNameAndEquals("/FieldMDP")) locks.emplace_back(get(r, "/TransformParams"));
      if (const Object own = inherited(f.holders[0], "/Lock"); isDict(own)) locks.emplace_back(own);
    }
    // Signatures needn't have a place on a page.
    for (auto &g : known_) {
      const Object o = pdf_.getObject(g);
      if (!get(o, "/FT").isNameAndEquals("/Sig") || byHolder_.count(g) || !get(get(o, "/V"), "/ByteRange").isArray()) continue;
      for (auto &r : listOf(get(get(o, "/V"), "/Reference")))
        if (get(r, "/TransformMethod").isNameAndEquals("/FieldMDP")) locks.emplace_back(get(r, "/TransformParams"));
      if (const Object own = get(o, "/Lock"); isDict(own)) locks.emplace_back(own);
    }
    for (auto &f : form_.fields) {
      bool fixed = !form_.signatures.allowsForms;
      for (auto &l : locks) fixed |= l.covers(f.name);
      if (fixed) f.flags |= QC_FIELD_LOCKED;
    }
  }

  void judge(FormField &f) {
    auto no = [&](const char *why) { f.detail = why; };
    f.canFill = false;
    bool fixed = false;
    for (int w : f.widgets) {
      const Object flags = form_.widgets[w].object.getKey("/F");
      fixed |= flags.isInteger() && flags.getIntValue() & 512;
    }
    if (f.type == QC_FIELD_BUTTON) return no("This button does something in other programs. It has no value.");
    if (f.type == QC_FIELD_SIGNATURE)
      return no(f.flags & QC_FIELD_SIGNED ? "This field holds a digital signature." : "This field is for a digital signature, which can't be made here.");
    if (!allowed_) return no("The author of this file doesn't allow filling in the form.");
    if (f.flags & QC_FIELD_READ_ONLY || fixed) return no("The author of this form has locked this field.");
    if (f.flags & QC_FIELD_PASSWORD) return no("This field is for a password, which would be readable in the file.");
    if (f.type == QC_FIELD_TEXT && f.bits & kFile) return no("This field sends a file along, which can't be done here.");
    if ((f.type == QC_FIELD_LIST || (f.type == QC_FIELD_DROPDOWN && !(f.flags & QC_FIELD_CUSTOM_TEXT))) && f.options->empty())
      return no("This list has no entries.");
    if (f.name.empty() && !f.holders[0].isIndirect()) return no("This field isn't connected to the form.");
    f.canFill = true;
  }

  // The order in which Tab goes through a page: by rows or columns, or as the tags or the file have them.
  void sortPage(int page) {
    std::vector<Spot> spots;
    if (firstOfPage_.empty()) {
      firstOfPage_.resize(pages_.size());
      for (size_t i = 0; i < form_.widgets.size(); i++)
        if (const auto &w = form_.widgets[i]; w.listed && w.page >= 0) firstOfPage_[w.page].push_back(int(i));
    }
    for (int i : firstOfPage_[page]) {
      const Rect &v = form_.widgets[i].view;
      spots.push_back({i, (v.x0 + v.x1) / 2, (v.y0 + v.y1) / 2, v.y1 - v.y0, 0});
    }
    const Object tabs = get(pages_[page], "/Tabs");
    const bool rows = tabs.isNameAndEquals("/R"), columns = tabs.isNameAndEquals("/C");
    if (rows || columns) {
      if (columns)
        for (auto &s : spots) {
          const Rect &v = form_.widgets[s.widget].view;
          std::swap(s.x, s.y), s.h = v.x1 - v.x0;
        }
      std::stable_sort(spots.begin(), spots.end(), [](const Spot &a, const Spot &b) { return a.y < b.y; });
      for (size_t i = 0; i < spots.size();) {
        // A row ends where the next middle is further away than half of its first field.
        size_t end = i + 1;
        while (end < spots.size() && spots[end].y - spots[i].y < std::min(spots[i].h, spots[end].h) / 2) end++;
        std::stable_sort(spots.begin() + long(i), spots.begin() + long(end), [](const Spot &a, const Spot &b) { return a.x < b.x; });
        i = end;
      }
    } else if (tabs.isNameAndEquals("/S")) {
      readTags();
      for (auto &s : spots) {
        auto it = tagged_.find(form_.widgets[s.widget].object.getObjGen());
        s.rank = it == tagged_.end() ? long(tagged_.size()) : it->second;
      }
      std::stable_sort(spots.begin(), spots.end(), [](const Spot &a, const Spot &b) { return a.rank < b.rank; });
    }
    for (auto &s : spots) form_.order.push_back(s.widget);
  }

  // The place of every annotation in the structure tree.
  void readTags() {
    if (tagsRead_) return;
    tagsRead_ = true;
    std::vector<Object> todo{form_.root.getKey("/StructTreeRoot")};
    std::set<QPDFObjGen> seen;
    size_t steps = 0;
    while (!todo.empty() && steps++ < 2000000) {
      const Object o = todo.back();
      todo.pop_back();
      if (!isDict(o) || (o.isIndirect() && !seen.insert(o.getObjGen()).second)) continue;
      if (o.getKey("/Type").isNameAndEquals("/OBJR")) {
        if (const Object target = o.getKey("/Obj"); target.isIndirect()) tagged_.emplace(target.getObjGen(), long(tagged_.size()));
        continue;
      }
      const auto kids = listOf(o.getKey("/K"));
      todo.insert(todo.end(), kids.rbegin(), kids.rend());
    }
  }

  QPDF &pdf_;
  const std::string &bytes_;
  const bool allowed_;
  FontCache &fonts_;
  Form form_;
  std::vector<Object> pages_, strays_, top_;
  std::set<QPDFObjGen> known_, placed_, added_, layers_;
  std::unordered_map<QPDFObjGen, Object, ByObject> parents_;
  std::unordered_map<QPDFObjGen, int, ByObject> byHolder_;
  std::unordered_map<std::string, int> byName_;
  std::map<QPDFObjGen, std::shared_ptr<const std::vector<FormOption>>> options_;
  const std::shared_ptr<const std::vector<FormOption>> none_ = std::make_shared<std::vector<FormOption>>();
  using Names = std::unordered_map<std::string, int>;
  std::map<const void *, std::pair<Names, Names>> places_;
  std::map<QPDFObjGen, long> tagged_;
  std::vector<std::vector<int>> firstOfPage_;
  size_t optionCount_ = 0, text_ = 0;
  bool tooMany_ = false, layersRead_ = false, allOff_ = false, tagsRead_ = false;
};

}  // namespace

Object inheritedFrom(Object o, const std::string &key) {
  for (int i = 0; i < kDeepest && isDict(o); i++, o = o.getKey("/Parent"))
    if (Object v = o.getKey(key); !v.isNull()) return v;
  return Object::newNull();
}

std::string textOf(Object v) {
  std::string s;
  if (v.isArray()) v = v.getArrayNItems() > 0 ? v.getArrayItem(0) : Object::newNull();
  if (v.isString()) {
    s = v.getUTF8Value();
  } else if (v.isName()) {
    s = utf8(stateName(v.getName()));
  } else if (v.isNumber()) {
    s = v.unparse();
  } else if (v.isStream()) {
    try {
      const auto data = v.getStreamData(qpdf_dl_generalized);
      if (data->getSize() < kMostText) s = Object::newString(std::string(reinterpret_cast<const char *>(data->getBuffer()), data->getSize())).getUTF8Value();
    } catch (std::bad_alloc &) {
      throw;
    } catch (std::exception &) {
    }
  }
  std::string out;
  for (size_t i = 0; i < s.size(); i++) {
    if (s[i] == '\r') {
      out += '\n';
      if (i + 1 < s.size() && s[i + 1] == '\n') i++;
    } else if (s[i] != '\0') {
      out += s[i];
    }
  }
  std::u32string check;
  return fromUtf8(out, check) ? out : "";
}

Form readForm(QPDF &pdf, const std::string &bytes, bool allowed, FontCache &fonts) { return FormReader(pdf, bytes, allowed, fonts).run(); }

}  // namespace qc
