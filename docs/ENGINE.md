# Engine

`core/` is a portable C++20 library with a C interface (`core/include/quire_core.h`). It changes one line of text in a PDF and keeps the font.

## How an edit works

PDFium draws, reads and checks. qpdf changes the file. The engine never asks PDFium to write.

1. Read the page's content stream, including nested forms, and keep the byte range of every text operator. Read it again with PDFium and compare. A line on which the two disagree isn't editable.
2. Keep every letter common to the old and the new text. Find a source for the others: the embedded font, a sibling subset of it, the full font supplied by the caller, or a font the caller picked.
3. Replace only the text operators that hold changed or moved letters. Each new `TJ` array ends with an adjustment that puts the pen exactly where it was, so everything after it stays in place. A form used elsewhere is copied first, and so are shared resources.
4. Write to memory, reopen, and check:
   - every object outside the edit is identical;
   - every letter is where it should be, in this engine's reader and in PDFium's;
   - every new or moved letter has an outline and is visible. The page is drawn with and without them, and the difference has to match the expected outlines;
   - no pixel outside the changed part of the line differs.

   If any check fails, the edit is dropped and the document stays as it was.

### Size and colour

A whole line can get another size or fill colour (`qc_edit_options.size`, `has_color`, `color`), with or without new text.

- All letters, gaps and raised letters change by the same factor, about the baseline and the anchor. The size is the one seen on the page, of the first letter, as in `qc_line_info.font_size`.
- Only the operators that show the line are rewritten. Each letter is shown with a new font size, spacing and rise, and the colour as `rg`. Then the old state is written back as it was, colour space included, because what follows in the file relies on it.
- The check after saving also compares the size and colour of every letter on the page, and the colours of everything drawn, in this engine's reader and in PDFium's.
- Refused: outlined letters, and a new colour where the old one is a pattern or comes from outside a form whose resources give its name another meaning.
- The colour is device RGB. Where a file gives device RGB a profile of its own, readers may apply it.

## Showing an edit while it is typed

- `qc_plan_get_place` says where each letter of a plan stands, for the cursor and the selection. A letter that nothing can draw gets the usual width of its font, so it has a place too.
- `qc_page_draw_without_line` and `qc_plan_draw_letters` make a quick picture: the page without the line, and on top of it the new letters, drawn from their outlines with FreeType. Small letters are placed, hinted and shaded as PDFium does it, so nothing jumps when the checked picture follows. A few letters can sit a third of a pixel off. Nothing is checked. Blend modes, soft masks, patterns and dashed outlines are ignored, the letters lie over later content that covers the line, a frame that isn't a rectangle counts as its box, and a ligature of a font that isn't embedded is left out.
- `qc_plan_check` makes the whole edit on a copy and checks it as `qc_plan_apply` would; `qc_plan_draw` then draws that copy.
- The page without the line is a complete copy of the file, kept until the page is freed or another line is asked for. So is a checked plan.

## Unlocked copies

`core/include/quire_unlock.h` reports how a file is protected and writes an unlocked copy when it is given the right password. Nothing guesses a password or works around one. A file that opens freely but has restrictions needs its owner password.

1. Try the password as UTF-8, composed (NFC) and prepared as revisions 5 and 6 ask, and in PDFDocEncoding, Windows-1252 and Mac Roman, which older files use. These are spellings of one password, not guesses.
2. qpdf decrypts the file and writes it to memory without encryption. Nothing is unpacked or packed again.
3. Compare with the original: every object in qpdf, then letters, pixels and attached files of every page in PDFium, which decrypts the original with its own code.
4. Write a temporary file next to the destination, read it back, and rename it without ever replacing a file.

Limits:

- Certificates, rights management and encryption newer than revision 6 are reported and refused.
- A signature can't survive, so the result carries a warning. The copy isn't linearized, and earlier versions kept inside the file are gone.
- Files that encrypt only strings or only streams are refused, because PDFium can't open them. So are attached files with a separate filter that they don't name themselves.
- An Adobe extension entry in the catalogue is dropped if the header is newer or the entry is a list.
- PDFium can't read attached files that have their own encryption filter. They are accepted only if their recorded size, compression or padding is right, with a warning.
- A truncated file that has lost every trace of its encryption can be reported as not encrypted.
- Damage that the file format can't reveal, such as a changed byte in an uncompressed image, is copied without a warning.
- Compatibility characters beyond the common ones, such as Roman numeral signs or half-width katakana, aren't converted. Neither are old Cyrillic or Asian code pages.
- The engine overwrites its own copies of the password. qpdf and PDFium free theirs without overwriting them: after unlocking, one to five were still found in memory.
- If the process is killed while saving, a `.quire-unlock-*` file can stay in the destination folder. It holds unlocked content, so delete such files at the next start.

## Page tools

`core/include/quire_pages.h` writes a new file from a list of pages. Reordering, rotating, cropping, duplicating, deleting, inserting, extracting, splitting, merging and interleaving are all this one call.

1. Open every source with qpdf and check what its author allows. Restrictions of the first source stay in the result; any other restricted source is refused.
2. Cut each source down to the pages that are used: outline entries, links, named destinations, fields, tags and threads of the other pages go, and shared resource lists are reduced to what a page really uses.
3. Copy the pages of the other sources into the first one. Names that are taken get a number: destinations, fields, fonts of forms, tag types and ids, attached files.
4. Write to memory, reopen, and check:
   - every page and everything it draws is the same object by object and byte by byte, apart from what was asked for;
   - in PDFium, every page has the same letters, pixels and links as its source. Turned and cropped pages are compared after undoing that in memory;
   - outline, page labels, fields with their values, tags, layers and attached files are complete and lead to the right pages;
   - no data stream and no text that belongs only to left-out pages is inside: comments, field values, tags, outline titles, names of places.

Limits:

- A crop only hides. The rest of the page stays in the file, and the result says so.
- Signatures become invalid. They stay visible, so that readers report them as invalid.
- The XFA version of a form is dropped once the order changes, and forms that build their pages in Adobe's programs are refused.
- The font of a page can still show which letters the whole document uses.
- Files attached to the document as a whole stay out of an extracted file. The title and other metadata come along, without a picture of the first page if that is left out.
- Layers that only left-out pages use are removed, so that their names don't stay behind.
- Tags keep their order when pages are reordered, and a merged file can lose conformance to PDF/A or PDF/UA.
- A file whose pages PDFium and qpdf count differently is refused.

## Marks

`core/include/quire_marks.h` reads, adds, changes and removes standard PDF annotations: highlight, underline, strikethrough, squiggly, pen, line, arrow, rectangle, ellipse, note and stamp (a shape or a picture). Page contents are never rewritten.

1. Every mark gets its own appearance, drawn with paths and without a font, so that other programs show the same. Highlights multiply with the page, so the text under them stays readable. The preview in the app and the file use the same lines (`qc_mark_get_path`).
2. Marks of other programs can be moved and removed, and those of a known kind also resized and recoloured. Moving keeps their appearance. Everything that isn't changed stays as it is: answers, pop-ups, unknown kinds and unknown entries. Removing a mark takes its pop-up and its answers along.
3. Write to memory, reopen, and check:
   - every other object is identical;
   - each mark is where it was put, with its colour and text, in this engine's reader and in PDFium's;
   - inside its shape every pixel is the expected mix of the page and the colour, and nothing outside it changed. A removed mark leaves the page as if it had never been there.

### Signed files

Other changes rewrite the file, which breaks every signature. Marks are written behind the old bytes (`core/src/append.h`) if the file is signed and its signatures allow them:

| Signature | Marks |
|---|---|
| Without restrictions, or certified with annotations allowed (`/P 3`) | stays valid |
| Certified for filling in forms (`/P 2`), or for no changes (`/P 1`) | breaks, needs consent |
| Any, in a file that is encrypted, damaged or can't be continued for another reason | breaks, needs consent |
| Broken already | nothing to ask |

What is removed from a signed file this way is still in its earlier part. Whether a signature is intact is judged by its byte ranges, not by its cryptography.

### Limits

- Poppler shows the sign of a note sideways on a rotated page, as the standard describes it for notes. Others may do the same.
- Marks with a fill, dashes or other line ends than those made here can be moved and stretched, but not recoloured. Stamps can't be recoloured either.
- A mark that is shown on several pages can only be removed, one page at a time.
- Files whose author forbids annotations are refused.
- On a dark page a highlight only colours the letters, because it can darken but not brighten.
- The check can miss a picture that is off by half a point.
- New marks aren't in the tags of an accessible file, and transparency can end conformance to PDF/A-1.

## Why not FPDFPage_GenerateContent

Measured with PDFium chromium/8244 on 160 pages of 77 public PDFs, by setting one text object to its own, unchanged text:

| Result | Pages |
|---|---|
| Visible change outside that object | 71 |
| Characters lost | 19 |
| Page fully intact | 42 |

All calls reported success. Lost along the way: non-RGB colours (whole pages turned black), Type 3 text, inline images, character and word spacing, and parts of pages with several content streams. On 122 of 129 pages, a letter missing from the font was dropped, left blank or drawn as a box. Edits to text inside forms were never saved.

## Limits

- One line at a time. A longer line isn't re-wrapped. Running over other content needs the caller's consent. Leaving the page or a clip frame is refused, and so is any edit that would hide a letter.
- Refused: Type 3 fonts, hidden text over scans, invisible and mirrored text, outlined text, right-to-left, Indic and vertical text, predefined CJK character maps, overprinted copies (fake bold), letters with several shapes in one font (small capitals), and fonts whose OS/2 bits don't allow editing.
- Underlines and other drawn decoration don't follow the text, its size or its colour. The plan flags them (`QC_FLAG_DECORATION`). It is judged by the drawn line itself, filled or stroked, so a fraction bar or a letter drawn as a shape can count as one.
- Accents drawn apart from their letter, as in TeX files, move with it but can't be edited.
- Horizontal words inside vertical text are lines of their own: the characters around them don't move.
- The alignment is guessed from the lines around (`QC_ANCHOR_AUTO`). A line on its own counts as left-aligned, so the app should offer the choice.
- Some readers break the line at a font change or around raised letters when copying text. The order in the file is kept wherever the styles allow it.
- If only the file's own `ToUnicode` table says which letter a shape is, a wrong table can't be detected. The plan says so (`QC_FLAG_UNCONFIRMED`). Supplying reference fonts reduces these cases.
- For fonts that aren't embedded, each viewer supplies the shapes. The plan says so (`QC_FLAG_NOT_EMBEDDED`).
- Saving rewrites the file, so an edit invalidates digital signatures and needs consent.

## Build

Linux arm64, with `cmake`, `ninja` and a C++20 compiler:

```sh
cmake -G Ninja -S core/deps -B third_party/build-linux -DCMAKE_INSTALL_PREFIX=$PWD/third_party/linux
cmake --build third_party/build-linux
cmake -G Ninja -S core -B core/build
cmake --build core/build
ctest --test-dir core/build --output-on-failure
```

The tests need `python3` with fontTools, `qpdf`, and the DejaVu, Lato and URW fonts. `core/tests/corpus_run.py` tries thousands of edits on the PDFs in `corpus/` and checks each saved file with poppler, MuPDF, qpdf and Chromium. Its glyph checks are strict and also flag correct results, so look at the pictures it saves. With `--styles` it tries other sizes and colours instead.

`core/deps/CMakeLists.txt` pins every version and SHA-256. PDFium is a shared library; the others are static.

| Library | Version | Licence |
|---|---|---|
| PDFium | chromium/8244 | BSD-3-Clause, Apache-2.0 |
| qpdf | 12.4.4 | Apache-2.0 |
| FreeType | 2.14.3 | FreeType Licence |
| HarfBuzz | 15.2.0 | MIT |
| libjpeg-turbo (needed by qpdf) | 3.2.2 | IJG, BSD-3-Clause |
| zlib | 1.3.2 | zlib |

### iOS

On a Mac with Xcode, CMake and Ninja:

```sh
scripts/build-ios-deps.sh   # once, and after changing core/deps: fills third_party/
xcodegen
```

`project.yml` compiles `core/src` as a static library and links the static libraries of `third_party/<platform>/lib`. CI caches `third_party` by the hash of `core/deps`.

PDFium stays a framework, `Quire.app/Frameworks/pdfium.framework`. The pinned release has no static build, and building PDFium ourselves would take a toolchain of several gigabytes. The IPA is unsigned, which suits both ways to install it: SideStore signs the nested frameworks together with the app, and LiveContainer signs every arm64 Mach-O file it finds in the bundle. LiveContainer also loads the app as a library and redirects `@executable_path` to it; the extra `@loader_path/Frameworks` search path works even without that redirection. `scripts/release/check_app.py` checks the packaged app for what both need. This comes from reading their source code; it hasn't been tried on an iPhone.

The licences of all libraries are collected in `ThirdPartyLicences.txt` in the app.

## In the app

`Quire/Core/Engine` wraps the C interface. `QuireEngine` opens a file, `LineEditor` is the editing model, `PDFUnlocker` makes unlocked copies and `PageWriter` makes files out of pages.

- One thread with an 8 MB stack makes all calls. Edits go ahead of drawing, and cancelled work is dropped before it starts; a drawing also stops halfway.
- A page is drawn with at most 16 megapixels. To zoom further, draw regions.
- Pages and plans keep their document alive, and all handles are freed on the engine's thread.
- Files over 150 MB open for reading only, straight from the disk, and can't be unlocked: an edit takes about six times the size of the file in memory, unlocking eight times. Files that are too damaged to edit but can still be drawn open for reading only, too.
- `EditSaver` applies an edit and stores it as the new working copy, with the state before it as a version. `WriteGate` keeps readers of the file waiting until that is done.
- `PageSaver` prepares a new arrangement of the pages, and `VersionStore` keeps it in the same history as edited lines. Every stored state knows which page is which (`PageOrder`), so that bookmarks and the place in the book follow their pages on every way through the history.
- Changes on the light table are kept as a `PageDraft` from the first one on. If the app ends before they are stored, that happens when the document is opened again.
- Marks go to `Marks/` in the document's folder with every touch, and into the file in quiet moments and before anything else changes it. `MarkSaver` stores several at once. One that is refused stays on the page with its reason.
- Each mark is a step of its own for undo, without a file of its own: a version can have a list of the marks made after it (`VersionStore`), and the states in between are made again from the version and the first marks of its list.
- Undo and redo lead through the stored versions, so they work after the document was closed. `Versions/History.json` holds the order. Before the working copy is replaced, it gets an entry with the digest of the coming file; if the app ends in between, the file itself shows whether the change was made.
- Undo, redo and restoring replace the state of the open document with `replace(with:)`. When the pages differ, `EngineError.needsReopening` asks the caller to use `VersionStore` and open the file again.
- The engine's own undo history is in memory and only takes back what couldn't be stored. `save(to:)` writes a new file, flushes it and renames it over the old one.

```swift
let document = try await QuireEngine().open(file)
guard let editor = document.lineEditor, let line = try await editor.line(at: point, onPage: 0) else { return }
let plan = try await editor.plan(line, text: "New text", options: EditOptions())
if plan.canApply { _ = try await editor.apply(plan, accepting: plan.requiredConsent) }  // after asking the user
try await editor.save(to: file)
```

### Fonts

To complete or match a font, the engine gets the fonts the user imported, then the iPhone's, then the app's own.

- iOS lists only its built-in fonts. Their data is read table by table through Core Text, not from their files.
- A font installed with a configuration profile isn't listed, but reports say it can be had by its exact PostScript name, so the engine asks for the name in the PDF. Not tried on an iPhone.
- Fonts from font apps need the `com.apple.developer.user-fonts` entitlement, and inside LiveContainer the host's entitlements count, so these have to be imported as files.
- Variable fonts are skipped: their tables describe only the default style.
- A font is refused at import if its OS/2 bits don't allow editing, by the same rule as `mayEmbed` in `core/src/fonts.cpp`. Of a collection, the allowed fonts are kept. A test compares both sides.
- The picker's types (`public.font` and the types of .ttf, .otf, .ttc and .otc) are declared by iOS, so `Info.plist` has none.

### Tests

```sh
scripts/test-engine.sh core/build third_party/linux   # Linux, with Docker
```

CI runs the same tests in the simulator.

## Try it

```sh
python3 corpus/fetch.py
core/build/quire lines corpus/files/arxiv-resnet-pdftex.pdf 0
core/build/quire edit corpus/files/arxiv-resnet-pdftex.pdf 0 0 "Deep Residual Training" out.pdf
core/build/quire protection locked.pdf
core/build/quire unlock locked.pdf unlocked.pdf   # asks for the password
core/build/quire pages out.pdf 0:z-0,1:0-2@90,blank:595x842 first.pdf second.pdf   # first.pdf in reverse, three turned pages, a blank one
python3 core/tests/unlock_corpus.py core/build/quire corpus/files /tmp/unlock-corpus   # needs qpdf, mutool, poppler
python3 core/tests/pages_corpus.py core/build/quire corpus/files /tmp/pages-corpus     # the same, and numpy; takes most of an hour
```
