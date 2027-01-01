#include "content.h"

#include <qpdf/QPDFNumberTreeObjectHelper.hh>

#include "lexer.h"

namespace qc {

namespace {

struct Graphics {
  Matrix ctm;
  std::shared_ptr<PdfFont> font;
  std::string fontResource;
  double size = 0, tc = 0, tw = 0, th = 1, tl = 0, rise = 0, lineWidth = 1;
  int mode = 0;
  std::string stroke, look;  // the last operators of each kind, as written
  // The same for the fill colour: one that chooses the colour space, and one that sets a colour in it, if any.
  std::string fillSpace = "0 g", fillValue, fillName;
  bool pattern = false;
  int fillContext = 0;
  std::string fill() const { return fillValue.empty() ? fillSpace : fillSpace + ' ' + fillValue; }
  Rect clip{-1e30, -1e30, 1e30, 1e30};
};

struct Mark {
  bool hidden = false, tagged = false;
  int alt = -1;
  void add(const Mark &m) {
    hidden |= m.hidden;
    tagged |= m.tagged;
    if (m.alt != -1) alt = alt == -1 ? m.alt : -2;
  }
};

class Reader {
 public:
  Reader(QPDF &pdf, PageContent &out, FontCache &fonts) : pdf_(pdf), out_(out), fonts_(fonts) {
    auto oc = pdf.getRoot().getKey("/OCProperties");
    if (!oc.isDictionary()) return;
    auto d = oc.getKey("/D");
    if (!d.isDictionary()) return;
    bool allOff = d.getKey("/BaseState").isName() && d.getKey("/BaseState").getName() == "/OFF";
    if (allOff && oc.getKey("/OCGs").isArray())
      for (auto &g : oc.getKey("/OCGs").getArrayAsVector()) off_.insert(g.getObjGen());
    if (d.getKey("/ON").isArray())
      for (auto &g : d.getKey("/ON").getArrayAsVector()) off_.erase(g.getObjGen());
    if (d.getKey("/OFF").isArray())
      for (auto &g : d.getKey("/OFF").getArrayAsVector()) off_.insert(g.getObjGen());
  }

  void run(int contextIndex, Graphics gs, int depth, Mark outer, QPDFObjectHandle owner);

 private:
  bool layerOff(QPDFObjectHandle oc) {
    if (off_.empty() || !oc.isDictionary()) return false;
    auto groups = oc.getKey("/OCGs");
    if (groups.isDictionary() || (groups.isArray() && groups.getArrayNItems() > 0)) {
      std::vector<QPDFObjectHandle> list;
      if (groups.isArray()) list = groups.getArrayAsVector(); else list.push_back(groups);
      size_t off = 0;
      for (auto &g : list) off += off_.count(g.getObjGen());
      const std::string rule = oc.getKey("/P").isName() ? oc.getKey("/P").getName() : "/AnyOn";
      if (rule == "/AllOn") return off > 0;
      if (rule == "/AnyOff") return off == 0;
      if (rule == "/AllOff") return off < list.size();
      return off == list.size();
    }
    return off_.count(oc.getObjGen()) > 0;
  }

  // Marked-content ids whose structure element carries replacement text.
  std::map<int, int> alternateIds(QPDFObjectHandle owner) {
    std::map<int, int> ids;
    auto key = owner.isStream() ? owner.getDict().getKey("/StructParents") : owner.getKey("/StructParents");
    auto root = pdf_.getRoot().getKey("/StructTreeRoot");
    if (!root.isDictionary()) return ids;
    if (!key.isInteger() || !root.getKey("/ParentTree").isDictionary()) {
      searchTree(root, owner, ids);
      return ids;
    }
    try {
      QPDFNumberTreeObjectHelper tree(root.getKey("/ParentTree"), pdf_);
      QPDFObjectHandle list;
      if (!tree.findObject(key.getIntValue(), list) || !list.isArray()) return ids;
      int i = 0;
      for (auto e : list.getArrayAsVector()) {
        if (int alt = altOfElement(e); alt != -1) ids[i] = alt;
        i++;
      }
    } catch (std::exception &) {
    }
    return ids;
  }

  // For files without a usable parent tree: looks through the structure itself.
  void searchTree(QPDFObjectHandle root, QPDFObjectHandle owner, std::map<int, int> &ids) {
    std::vector<std::pair<QPDFObjectHandle, QPDFObjectHandle>> todo{{root, QPDFObjectHandle::newNull()}};
    std::set<QPDFObjGen> seen;
    while (!todo.empty() && seen.size() < 200000) {
      auto [e, page] = todo.back();
      todo.pop_back();
      if (!e.isDictionary() || (e.isIndirect() && !seen.insert(e.getObjGen()).second)) continue;
      if (e.getKey("/Pg").isDictionary()) page = e.getKey("/Pg");
      auto kids = e.getKey("/K");
      std::vector<QPDFObjectHandle> list;
      if (kids.isArray()) list = kids.getArrayAsVector(); else list.push_back(kids);
      for (auto &k : list) {
        auto at = page;
        auto id = k;
        if (k.isDictionary() && k.hasKey("/MCID")) {
          id = k.getKey("/MCID");
          if (k.getKey("/Pg").isDictionary()) at = k.getKey("/Pg");
          if (k.getKey("/Stm").isStream()) at = k.getKey("/Stm");
        }
        if (id.isInteger()) {
          if (at.getObjGen() != owner.getObjGen()) continue;
          if (int alt = altOfElement(e); alt != -1) ids[int(id.getIntValue())] = alt;
        } else {
          todo.push_back({k, page});
        }
      }
    }
  }

  // Index of the replacement text that covers a structure element, -1 for none.
  int altOfElement(QPDFObjectHandle e) {
        Mark found;
        for (int up = 0; up < 32 && e.isDictionary(); up++, e = e.getKey("/P")) {
          if (!e.hasKey("/ActualText") && !e.hasKey("/E")) continue;
          AltText a;
          auto k = e.getKey("/K");
          if (k.isArray() && k.getArrayNItems() == 1) k = k.getArrayItem(0);
          bool single = k.isInteger() || (k.isDictionary() && k.getKey("/MCID").isInteger());
          a.fixable = up == 0 && single && e.isIndirect() && !e.hasKey("/E") && e.getKey("/ActualText").isString();
          if (a.fixable) a.text = e.getKey("/ActualText").getUTF8Value();
          a.element = e;
          Mark m;
          m.alt = int(out_.alts.size());
          out_.alts.push_back(a);
          found.add(m);
        }
    return found.alt;
  }

  QPDF &pdf_;
  PageContent &out_;
  FontCache &fonts_;
  std::set<QPDFObjGen> off_;
  std::vector<QPDFObjGen> formStack_;
  size_t operators_ = 0;
};

QPDFObjectHandle resource(QPDFObjectHandle res, const char *kind, const std::string &name) {
  if (!res.isDictionary()) return QPDFObjectHandle::newNull();
  auto d = res.getKey(kind);
  return d.isDictionary() ? d.getKey(name) : QPDFObjectHandle::newNull();
}

// Whether a colour set in one content stream means the same in another.
bool sameColours(QPDFObjectHandle a, QPDFObjectHandle b, const std::string &space) {
  for (const std::string &name : {space, std::string("/DefaultGray"), std::string("/DefaultRGB"), std::string("/DefaultCMYK")})
    if (!name.empty() && resource(a, "/ColorSpace", name).unparse() != resource(b, "/ColorSpace", name).unparse()) return false;
  return true;
}

double numberAt(QPDFObjectHandle a, int i) {
  auto v = a.getArrayItem(i);
  return v.isNumber() ? v.getNumericValue() : 0;
}

void Reader::run(int ci, Graphics gs, int depth, Mark outer, QPDFObjectHandle owner) {
  const std::string data = out_.contexts[ci].data;
  auto res = out_.contexts[ci].resources;
  const std::map<int, int> alternates = alternateIds(owner);
  std::vector<Graphics> stack;
  std::vector<Mark> marks{outer};
  Matrix tm, tlm;
  std::vector<Token> args;
  Lexer lx(data);
  Rect path;
  bool clipping = false;
  auto endPath = [&] {
    if (clipping) gs.clip = gs.clip.cut(path);
    clipping = false;
    path = Rect();
  };

  auto num = [&](size_t i) { return i < args.size() ? args[i].num : 0.0; };
  auto numbers = [&](size_t n) {
    if (args.size() < n) return false;
    if (args.size() > n) args.erase(args.begin(), args.end() - n);
    return std::all_of(args.begin(), args.end(), [](const Token &t) { return t.type == Token::Number; });
  };
  auto setFont = [&](QPDFObjectHandle f, const std::string &name) {
    gs.fontResource = name;
    if (!f.isDictionary()) {
      gs.font = nullptr;
      return;
    }
    if (!f.isIndirect()) {
      gs.font = PdfFont::load(f);
      fonts_[QPDFObjGen(-1 - int(fonts_.size()), 0)] = gs.font;  // keeps it alive
      return;
    }
    auto &slot = fonts_[f.getObjGen()];
    if (!slot) slot = PdfFont::load(f);
    gs.font = slot;
  };
  auto nextLine = [&](double x, double y) {
    tlm = Matrix{1, 0, 0, 1, x, y} * tlm;
    tm = tlm;
  };
  auto setFill = [&](size_t begin, size_t end, const std::string &name) {
    gs.fillSpace = data.substr(begin, end - begin);
    gs.fillValue.clear();
    gs.fillName = name;
    gs.fillContext = ci;
    const auto space = resource(res, "/ColorSpace", name);
    gs.pattern = name == "/Pattern" || (space.isArray() && space.getArrayNItems() > 0 && space.getArrayItem(0).isNameAndEquals("/Pattern"));
  };
  auto note = [&](const std::string &op) { out_.looks.push_back(std::hash<std::string>()(op + ' ' + gs.fill() + '|' + gs.stroke + '|' + gs.look)); };
  auto show = [&](const std::string &op, size_t begin, size_t end) {
    if (!gs.font || !gs.font->decodable) return;
    ShowOp so;
    so.context = ci;
    so.begin = begin;
    so.end = end;
    so.name = op;
    so.base = tm * gs.ctm;
    so.font = gs.font.get();
    so.fontResource = gs.fontResource;
    so.size = gs.size;
    so.charSpace = gs.tc;
    so.wordSpace = gs.tw;
    so.scale = gs.th;
    so.rise = gs.rise;
    so.renderMode = gs.mode;
    so.lineWidth = gs.lineWidth * std::sqrt(std::fabs(gs.ctm.det()));
    so.clip = gs.clip;
    so.fill = gs.fill();
    so.fillKind = gs.pattern ? ShowOp::Pattern
                  : gs.fillContext == ci || sameColours(out_.contexts[gs.fillContext].resources, res, gs.fillName) ? ShowOp::Plain
                                                                                                                   : ShowOp::Elsewhere;
    so.paint = so.fill + '|' + gs.stroke + '|' + gs.look;
    if (op == "\"") so.setWordSpace = gs.tw, so.setCharSpace = gs.tc;
    Mark all;
    for (auto &m : marks) all.add(m);
    so.hidden = all.hidden;
    so.alt = all.alt;
    so.tagged = all.tagged;
    const int opIndex = int(out_.ops.size());
    double x = 0;
    for (auto &t : args) {
      if (t.type == Token::Number && op == "TJ") {
        so.elements.push_back({-1, t.num});
        x -= t.num / 1000 * gs.size * gs.th;
      } else if (t.type == Token::String) {
        for (Code c : gs.font->split(t.text)) {
          const CodeInfo &info = gs.font->info(c.value);
          Glyph g;
          g.op = opIndex;
          g.code = c;
          g.font = gs.font.get();
          g.text = info.text;
          g.x = x;
          g.advance = (info.width / 1000 * gs.size + gs.tc +
                       (c.bytes == 1 && c.value == 32 ? gs.tw : 0)) * gs.th;
          g.trm = Matrix{gs.size * gs.th, 0, 0, gs.size, x, gs.rise} * so.base;
          g.origin = {g.trm.e, g.trm.f};
          g.end = so.base.apply(x + g.advance, gs.rise);
          x += g.advance;
          so.elements.push_back({int(out_.glyphs.size()), 0});
          out_.glyphs.push_back(std::move(g));
        }
      }
    }
    tm = Matrix{1, 0, 0, 1, x, 0} * tm;
    out_.ops.push_back(std::move(so));
  };

  for (Token t = lx.next(); t.type != Token::End; t = lx.next()) {
    if (t.type != Token::Word) {
      args.push_back(std::move(t));
      if (args.size() > 100000) args.clear();
      continue;
    }
    if (++operators_ > 5000000) {
      out_.truncated = true;
      return;
    }
    const std::string &o = t.text;
    const size_t begin = args.empty() ? t.begin : args[0].begin;
    if (o == "true" || o == "false" || o == "null") continue;
    if (o == "q") {
      stack.push_back(gs);
    } else if (o == "Q") {
      if (!stack.empty()) {
        gs = stack.back();
        stack.pop_back();
      }
    } else if (o == "cm") {
      if (numbers(6)) gs.ctm = Matrix{num(0), num(1), num(2), num(3), num(4), num(5)} * gs.ctm;
    } else if (o == "BT") {
      tm = tlm = Matrix();
    } else if (o == "Tf") {
      if (args.size() >= 2 && args[args.size() - 2].type == Token::Name) {
        const std::string name = args[args.size() - 2].text;
        gs.size = args.back().num;
        setFont(resource(res, "/Font", name), name);
      }
    } else if (o == "gs") {
      if (!args.empty()) {
        auto e = resource(res, "/ExtGState", args.back().text);
        gs.look += args.back().text;
        if (e.isDictionary() && e.getKey("/LW").isNumber()) gs.lineWidth = e.getKey("/LW").getNumericValue();
        if (e.isDictionary() && e.getKey("/Font").isArray() && e.getKey("/Font").getArrayNItems() == 2) {
          gs.size = numberAt(e.getKey("/Font"), 1);
          setFont(e.getKey("/Font").getArrayItem(0), "");
        }
      }
    } else if (o == "Tc") {
      if (numbers(1)) gs.tc = num(0);
    } else if (o == "Tw") {
      if (numbers(1)) gs.tw = num(0);
    } else if (o == "Tz") {
      if (numbers(1)) gs.th = num(0) / 100;
    } else if (o == "TL") {
      if (numbers(1)) gs.tl = num(0);
    } else if (o == "Ts") {
      if (numbers(1)) gs.rise = num(0);
    } else if (o == "Tr") {
      if (numbers(1)) gs.mode = int(num(0));
    } else if (o == "Td") {
      if (numbers(2)) nextLine(num(0), num(1));
    } else if (o == "TD") {
      if (numbers(2)) {
        gs.tl = -num(1);
        nextLine(num(0), num(1));
      }
    } else if (o == "Tm") {
      if (numbers(6)) tm = tlm = Matrix{num(0), num(1), num(2), num(3), num(4), num(5)};
    } else if (o == "T*") {
      nextLine(0, -gs.tl);
    } else if (o == "Tj" || o == "TJ") {
      show(o, begin, t.end);
    } else if (o == "'") {
      nextLine(0, -gs.tl);
      show(o, begin, t.end);
    } else if (o == "\"") {
      if (args.size() == 3) {
        gs.tw = num(0);
        gs.tc = num(1);
        nextLine(0, -gs.tl);
        show(o, begin, t.end);
      }
    } else if (o == "BMC") {
      marks.push_back({});
    } else if (o == "BDC") {
      Mark m;
      if (args.size() >= 2) {
        if (args[1].type == Token::Name) {
          auto p = resource(res, "/Properties", args[1].text);
          if (args[0].text == "/OC") m.hidden = layerOff(p);
          if (p.isDictionary()) {
            if (p.hasKey("/ActualText") || p.hasKey("/E")) {
              m.alt = int(out_.alts.size());
              out_.alts.push_back({});
            }
            if (p.getKey("/MCID").isInteger()) {
              Mark tag;
              tag.tagged = true;
              if (auto it = alternates.find(int(p.getKey("/MCID").getIntValue())); it != alternates.end()) tag.alt = it->second;
              m.add(tag);
            }
          }
        } else {
          for (size_t i = 1; i + 1 < args.size(); i++) {
            Mark tag;
            if (args[i].type == Token::Name && (args[i].text == "/ActualText" || args[i].text == "/E")) {
              AltText a;
              a.fixable = args[i].text == "/ActualText" && args[i + 1].type == Token::String;
              if (a.fixable) a.text = QPDFObjectHandle::newString(args[i + 1].text).getUTF8Value();
              a.context = ci;
              a.begin = args[i + 1].begin;
              a.end = args[i + 1].end;
              tag.alt = int(out_.alts.size());
              out_.alts.push_back(a);
            } else if (args[i].text == "/MCID" && args[i + 1].type == Token::Number) {
              tag.tagged = true;
              if (auto it = alternates.find(int(args[i + 1].num)); it != alternates.end()) tag.alt = it->second;
            }
            m.add(tag);
          }
        }
      }
      marks.push_back(m);
    } else if (o == "EMC") {
      if (marks.size() > 1) marks.pop_back();
    } else if (o == "ID") {
      note(o);
      out_.imageCount++;
      if (!lx.skipInlineImage()) {
        out_.truncated = true;
        return;
      }
    } else if (o == "Do" && !args.empty()) {
      note(o);
      auto x = resource(res, "/XObject", args.back().text);
      if (x.isStream()) {
        auto d = x.getDict();
        std::string sub = d.getKey("/Subtype").isName() ? d.getKey("/Subtype").getName() : "";
        if (sub == "/Image") {
          out_.imageCount++;
          double page = (out_.crop.x1 - out_.crop.x0) * (out_.crop.y1 - out_.crop.y0);
          if (page > 0) out_.imageArea = std::max(out_.imageArea, std::fabs(gs.ctm.det()) / page);
        } else if (sub == "/Form") {
          bool loop = std::count(formStack_.begin(), formStack_.end(), x.getObjGen()) > 0;
          if (loop || depth >= 16) {
            out_.truncated = true;
          } else {
            Context c;
            c.parent = ci;
            c.doBegin = args.back().begin;
            c.doEnd = t.end;
            try {
              auto b = x.getStreamData(qpdf_dl_generalized);
              c.data.assign(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
            } catch (std::exception &) {
              args.clear();
              continue;
            }
            c.segments.push_back({0, c.data.size()});
            c.resources = d.getKey("/Resources").isDictionary() ? d.getKey("/Resources") : res;
            c.form = x;
            Graphics inner = gs;
            auto m = d.getKey("/Matrix");
            if (m.isArray() && m.getArrayNItems() == 6)
              inner.ctm = Matrix{numberAt(m, 0), numberAt(m, 1), numberAt(m, 2),
                                 numberAt(m, 3), numberAt(m, 4), numberAt(m, 5)} * gs.ctm;
            auto bb = d.getKey("/BBox");
            if (bb.isArray() && bb.getArrayNItems() == 4) {
              Rect frame;
              for (int i : {0, 2})
                for (int j : {1, 3}) frame.add(inner.ctm.apply(numberAt(bb, i), numberAt(bb, j)));
              inner.clip = gs.clip.cut(frame);
            }
            Mark mk;
            for (auto &k : marks) mk.add(k);
            mk.hidden |= layerOff(d.getKey("/OC"));
            out_.contexts.push_back(std::move(c));
            formStack_.push_back(x.getObjGen());
            run(int(out_.contexts.size()) - 1, inner, depth + 1, mk, x);
            formStack_.pop_back();
          }
        }
      }
    } else if (o == "f" || o == "F" || o == "f*" || o == "S" || o == "s" || o == "B" || o == "B*" ||
               o == "b" || o == "b*" || o == "sh") {
      out_.pathCount++;
      note(o);
      if (o != "sh") endPath();
    } else if (o == "g" || o == "rg" || o == "k") {
      setFill(begin, t.end, "");
    } else if (o == "cs") {
      setFill(begin, t.end, args.empty() ? "" : args.back().text);
    } else if (o == "sc" || o == "scn") {
      gs.fillValue = data.substr(begin, t.end - begin);
      gs.pattern |= !args.empty() && args.back().type == Token::Name;
    } else if (o == "G" || o == "RG" || o == "K" || o == "CS" || o == "SC" || o == "SCN" || o == "w") {
      gs.stroke = data.substr(begin, t.end - begin);
      if (o == "w" && numbers(1)) gs.lineWidth = num(0);
    } else if (o == "n") {
      endPath();
    } else if (o == "W" || o == "W*") {
      clipping = true;
    } else if (o == "re") {
      if (numbers(4))
        for (double x : {num(0), num(0) + num(2)})
          for (double y : {num(1), num(1) + num(3)}) path.add(gs.ctm.apply(x, y));
    } else if (o == "m" || o == "l" || o == "c" || o == "v" || o == "y") {
      for (size_t i = 0; i + 1 < args.size(); i += 2)
        if (args[i].type == Token::Number && args[i + 1].type == Token::Number) path.add(gs.ctm.apply(num(i), num(i + 1)));
    }
    args.clear();
  }
}

}  // namespace

PageContent readPage(QPDF &pdf, QPDFPageObjectHelper page, FontCache &fonts) {
  PageContent out;
  auto obj = page.getObjectHandle();
  auto rectOf = [](QPDFObjectHandle a) {
    Rect r;
    if (a.isArray() && a.getArrayNItems() == 4) {
      r.add(Point{numberAt(a, 0), numberAt(a, 1)});
      r.add(Point{numberAt(a, 2), numberAt(a, 3)});
    }
    return r;
  };
  Rect media = rectOf(page.getAttribute("/MediaBox", false));
  if (media.empty()) media = {0, 0, 612, 792};
  Rect crop = rectOf(page.getAttribute("/CropBox", false));
  out.crop = media;
  if (!crop.empty() && crop.intersects(media))
    out.crop = {std::max(crop.x0, media.x0), std::max(crop.y0, media.y0),
                std::min(crop.x1, media.x1), std::min(crop.y1, media.y1)};
  auto rot = page.getAttribute("/Rotate", false);
  if (rot.isNumber()) out.rotate = quarterTurns(rot.getNumericValue());

  Context c;
  c.resources = page.getAttribute("/Resources", false);
  auto contents = obj.getKey("/Contents");
  std::vector<QPDFObjectHandle> parts;
  if (contents.isStream()) parts.push_back(contents);
  if (contents.isArray()) parts = contents.getArrayAsVector();
  for (auto &p : parts) {
    size_t begin = c.data.size();
    if (p.isStream()) {
      auto b = p.getStreamData(qpdf_dl_generalized);
      c.data.append(reinterpret_cast<const char *>(b->getBuffer()), b->getSize());
    }
    c.segments.push_back({begin, c.data.size()});
    c.data += '\n';
  }
  out.contexts.push_back(std::move(c));
  Reader(pdf, out, fonts).run(0, Graphics(), 0, Mark(), obj);
  return out;
}

}  // namespace qc
