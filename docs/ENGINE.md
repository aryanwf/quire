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
- Underlines and other drawn decoration don't follow the text. The plan flags them (`QC_FLAG_DECORATION`).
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

The tests need `python3` with fontTools, and the DejaVu, Lato and URW fonts. `core/tests/corpus_run.py` tries thousands of edits on the PDFs in `corpus/` and checks each saved file with poppler, MuPDF, qpdf and Chromium. Its glyph checks are strict and also flag correct results, so look at the pictures it saves.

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

**Untested until it has been built on macOS.** For the simulator, use `iphonesimulator` and another prefix.

```sh
IOS="-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0"
cmake -G Ninja -S core/deps -B third_party/build-ios -DCMAKE_INSTALL_PREFIX=$PWD/third_party/ios $IOS
cmake --build third_party/build-ios
cmake -G Ninja -S core -B core/build-ios $IOS -DQUIRE_DEPS=$PWD/third_party/ios \
  -DQUIRE_BUILD_TOOLS=OFF -DQUIRE_BUILD_TESTS=OFF
cmake --build core/build-ios
```

Link the app with `libquire_core.a`, `libqpdf.a`, `libharfbuzz-subset.a`, `libharfbuzz.a`, `libfreetype.a`, `libjpeg.a`, `libz.a` and `libc++`. Embed and sign `pdfium/lib/pdfium.framework`.

## Try it

```sh
python3 corpus/fetch.py
core/build/quire lines corpus/files/arxiv-resnet-pdftex.pdf 0
core/build/quire edit corpus/files/arxiv-resnet-pdftex.pdf 0 0 "Deep Residual Training" out.pdf
core/build/quire protection locked.pdf
core/build/quire unlock locked.pdf unlocked.pdf   # asks for the password
python3 core/tests/unlock_corpus.py core/build/quire corpus/files /tmp/unlock-corpus   # needs qpdf, mutool, poppler
```
