/*
 * Quire core: unlocked copies of password-protected PDF files.
 *
 * Nothing here guesses or bypasses a password. The original file is only read.
 * Messages are plain sentences and never contain a password.
 */
#ifndef QUIRE_UNLOCK_H
#define QUIRE_UNLOCK_H

#include "quire_core.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum qc_protection_state {
  QC_PROTECTION_NONE = 0,       /* not encrypted */
  QC_PROTECTION_PASSWORD,       /* needs a password to open */
  QC_PROTECTION_RESTRICTED,     /* opens freely, but only the owner password lifts its restrictions */
  QC_PROTECTION_UNSUPPORTED,    /* certificates, rights management or an unknown scheme */
  QC_PROTECTION_DAMAGED         /* can't be read as a PDF */
} qc_protection_state;

typedef enum qc_cipher {
  QC_CIPHER_NONE = 0,
  QC_CIPHER_RC4,
  QC_CIPHER_AES,
  QC_CIPHER_UNKNOWN
} qc_cipher;

/* What the file forbids without its owner password. */
enum {
  QC_FORBIDS_PRINTING = 1 << 0,
  QC_FORBIDS_PRINTING_WELL = 1 << 1, /* only low quality is allowed, or none */
  QC_FORBIDS_CHANGES = 1 << 2,
  QC_FORBIDS_COPYING = 1 << 3,
  QC_FORBIDS_COMMENTS = 1 << 4,
  QC_FORBIDS_FORMS = 1 << 5,
  QC_FORBIDS_PAGE_CHANGES = 1 << 6
};

typedef struct qc_protection {
  qc_protection_state state;
  qc_cipher cipher;
  int key_bits;              /* 40 to 256, 0 if unknown */
  int revision;              /* of the standard password scheme, 2 to 6; 0 if it isn't used */
  uint32_t forbids;          /* QC_FORBIDS_* */
  int metadata_encrypted;
  int attachments_only;      /* only attached files are encrypted */
  int owner_password_empty;  /* RESTRICTED, and its owner password is empty too */
  int needed_repair;         /* readable only after rebuilding its index; parts may be missing */
  int is_signed;             /* -1 if unknown until it is unlocked */
  int page_count;            /* -1 if unknown until it is unlocked */
  char handler[64];          /* name of the protection scheme in the file, ASCII */
  char message[256];
} qc_protection;

/* Reads the state without a password. QC_ERR_FILE only if the file can't be read from disk.
 * out describes the file only when QC_OK is returned. */
QC_API qc_status qc_protection_read(const char *path, qc_protection *out);

typedef enum qc_unlock_status {
  QC_UNLOCK_OK = 0,
  QC_UNLOCK_ARGUMENT,
  QC_UNLOCK_WRONG_PASSWORD,  /* ask again; nothing was written */
  QC_UNLOCK_NEEDS_OWNER,     /* that opens the file, but lifting its restrictions takes the owner password */
  QC_UNLOCK_NOT_ENCRYPTED,
  QC_UNLOCK_UNSUPPORTED,
  QC_UNLOCK_DAMAGED,
  QC_UNLOCK_CANT_READ,
  QC_UNLOCK_CANT_WRITE,
  QC_UNLOCK_DISK_FULL,
  QC_UNLOCK_OUTPUT_EXISTS,
  QC_UNLOCK_CHECK_FAILED,    /* the copy differed from the original and was dropped */
  QC_UNLOCK_CANCELLED,
  QC_UNLOCK_INTERNAL
} qc_unlock_status;

/* Bits of qc_unlock_result.matched. */
enum {
  QC_MATCHED_OPEN = 1 << 0,
  QC_MATCHED_OWNER = 1 << 1
};

/* Bits of qc_unlock_result.warnings. */
enum {
  QC_UNLOCK_WARN_SIGNED = 1 << 0,  /* the copy's digital signatures are no longer valid */
  QC_UNLOCK_WARN_DAMAGED = 1 << 1, /* the original is damaged or needed repair; the copy may have the same faults */
  QC_UNLOCK_WARN_ATTACHMENTS = 1 << 2 /* parts such as attached files could be read by only one reader */
};

typedef struct qc_unlock_result {
  qc_unlock_status status;
  uint32_t matched;          /* QC_MATCHED_*, also set with QC_UNLOCK_NEEDS_OWNER */
  uint32_t warnings;         /* QC_UNLOCK_WARN_* */
  int pages_checked;         /* same letters and same pixels as the original */
  int objects_checked;
  int attachments_checked;   /* also read by PDFium */
  char message[256];
} qc_unlock_result;

/* Called after each checked page. Return nonzero to cancel. It may run on any thread that calls
 * qc_unlock_file, with no lock held. */
typedef int (*qc_unlock_progress)(void *context, int pages_done, int page_count);

/*
 * Writes an unlocked copy of `path` to `output_path`, which must not exist yet.
 * The copy is compared with the original, opened with the password, before it
 * appears there. On any failure nothing is left behind.
 *
 * password is UTF-8 without a terminating NUL; it may be empty. The caller
 * should overwrite its buffer afterwards. This library overwrites its own
 * copies. qpdf and PDFium keep copies while they have the file open and free
 * them without overwriting, so traces can stay in memory until it is reused.
 *
 * progress may be NULL. Returns out->status.
 */
QC_API qc_unlock_status qc_unlock_file(const char *path, const char *output_path,
                                       const uint8_t *password, size_t password_length,
                                       qc_unlock_progress progress, void *context,
                                       qc_unlock_result *out);

#ifdef __cplusplus
}
#endif
#endif
