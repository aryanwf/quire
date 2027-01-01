#pragma once
#include <ft2build.h>
#include FT_FREETYPE_H

#include <map>
#include <memory>
#include <qpdf/QPDFObjectHandle.hh>
#include <string>
#include <unordered_map>
#include <vector>

#include "util.h"

namespace qc {

FT_Library freetype();

// A font program loaded with FreeType. Keeps its bytes alive.
class Face {
 public:
  static std::shared_ptr<Face> open(std::string bytes, int index = 0);
  ~Face();
  FT_Face ft() const { return face_; }
  const std::string &bytes() const { return bytes_; }
  int index() const { return index_; }

  // FreeType addresses the glyphs of a bare CID-keyed CFF program by CID.
  bool indexedByCid() const { return FT_IS_CID_KEYED(face_) && !FT_IS_SFNT(face_); }

  enum GlyphState { Good, Blank, Missing, Broken };
  // Good: has its own outline. Blank: exists but draws nothing. Missing: .notdef
  // or a stand-in. Broken: an accented letter whose parts were stripped.
  GlyphState glyphState(int gid) const;
  // True if two glyphs draw the same shape, wherever they place it.
  bool sameShape(int a, int b) const;
  // The usual stand-in for a missing letter: nothing but upright rectangles.
  bool isBox(int gid) const;
  double advance(int gid) const;  // thousandths of an em
  int gidForUnicode(char32_t c) const;
  const std::vector<char32_t> &unicodesForGid(int gid) const;
  int fsType() const;  // -1 when the program has no OS/2 table
  std::string postScriptName() const;
  std::string displayName() const;

 private:
  Face() = default;
  void loadUnicodeMap() const;
  std::vector<int64_t> outlineKey(int gid) const;
  bool partsComplete(int gid, int depth) const;
  std::string bytes_;
  int index_ = 0;
  FT_Face face_ = nullptr;
  mutable bool mapLoaded_ = false;
  mutable std::unordered_map<int, std::vector<char32_t>> byGid_;
  mutable std::unordered_map<char32_t, int> byUnicode_;
  mutable std::unordered_map<int, GlyphState> state_;
};

struct CodeInfo {
  int gid = -1;             // -1 when unknown (font not embedded)
  double width = 0;         // thousandths of text space
  bool explicitWidth = false;
  std::u32string text;      // what the letter is; empty when unknown
  bool readable = false;    // PDF readers can work out `text` from the file alone
  bool corroborated = false;  // the font program or encoding agrees with ToUnicode
  bool conflict = false;    // two sources name different letters
  std::string name;         // glyph name, simple fonts only
};

struct Code {
  uint32_t value = 0;
  int bytes = 1;
};

class PdfFont {
 public:
  enum Kind { Simple, Cid, Type3 };
  enum Program { None, Type1, TrueType, CffSimple, CffCid, OpenType };

  static std::shared_ptr<PdfFont> load(QPDFObjectHandle dict);

  std::vector<Code> split(const std::string &s) const;
  std::string encode(Code c) const;
  const CodeInfo &info(uint32_t code) const;
  // All codes of the current encoding that stand for this text.
  std::vector<Code> codesFor(const std::u32string &text) const;
  // Codes with a known, uncontested letter and a real outline.
  std::vector<std::pair<char32_t, Code>> drawableLetters() const;
  // Glyph of the embedded program for a letter that has no code, or -1.
  int programGid(char32_t c) const;
  std::string programGlyphName(int gid) const;

  QPDFObjectHandle dict;
  Kind kind = Simple;
  Program program = None;
  std::shared_ptr<Face> face;
  std::string name;  // without the subset prefix
  bool vertical = false;
  bool standard14 = false;
  bool decodable = true;
  std::string problem;
  bool embedded() const { return program != None; }

 private:
  CodeInfo resolve(uint32_t code) const;
  void loadSimple();
  void loadCid();
  void loadProgram(QPDFObjectHandle descriptor);
  int simpleGid(uint32_t code, const std::string &glyph) const;
  void indexCodes() const;

  struct Range {
    uint32_t lo, hi;
    int bytes;
  };
  std::vector<Range> codespace_;
  struct CidRange {
    uint32_t lo, hi, cid;
  };
  std::vector<CidRange> cidRanges_;
  bool identityCMap_ = false;
  std::map<uint32_t, std::u32string> toUnicode_;
  bool parseCMap(const std::string &data, bool unicode);

  std::vector<double> widths_;
  int firstChar_ = 0;
  bool hasWidths_ = false;
  double missingWidth_ = 0;
  std::map<uint32_t, double> cidWidths_;
  double defaultWidth_ = 1000;
  std::string cidToGid_;
  std::unordered_map<uint32_t, int> cffCidToGid_;
  std::vector<std::string> names_;  // from /Encoding, 256 entries
  std::vector<bool> fromDifferences_;
  bool namedBase_ = false;
  bool symbolic_ = false;
  mutable std::unordered_map<uint32_t, CodeInfo> cache_;
  mutable bool indexed_ = false;
  mutable std::map<std::u32string, std::vector<Code>> byText_;
};

}  // namespace qc
