# Test corpus

Public PDFs used to test the editor. Only the list is committed; the files are downloaded.

    python3 corpus/fetch.py                     # everything, into corpus/files/<id>.pdf
    python3 corpus/fetch.py bitcoin-paper-openoffice   # only the given ids

Each file is checked against its SHA-256. Valid files are kept, and any failure gives a nonzero exit code.

`manifest.json` holds `url`, `sha256`, `bytes`, `pages`, `producer`, `creator`, `categories` and `notes`.
Feature categories describe text that is really drawn on a page, not just resources that exist in the file.
`missing-tounicode` means a font used for text has no /ToUnicode; it may still be readable through its encoding.
A SHA-256 mismatch means the publisher changed the file: inspect the new one before updating the entry.
The documents belong to their publishers. Do not commit them.
