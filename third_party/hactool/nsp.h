#ifndef HACTOOL_NSP_H
#define HACTOOL_NSP_H

#include <stdio.h>
#include "types.h"
#include "utils.h"
#include "nca.h"

typedef struct {
    FILE *file;
    hactool_ctx_t *tool_ctx;
} nsp_ctx_t;

/* Walks the PFS0 table of an NSP and verifies every .nca entry in place.
 *
 * hactool could already verify a standalone .nca, and an XCI's header, but an
 * NSP was only ever listed: its NCAs were never opened, so a "-y -t pfs0" run
 * could not say whether the package was retail-signed. This walker seeks to
 * each entry instead of extracting it, which keeps a 15 GB package a read-only
 * operation on the original file.
 *
 * Output markers consumed by the app:
 *   NSP_NCA_BEGIN: <entry name>
 *   ...nca_print output for that entry...
 *   NSP_NCA_END: <entry name>
 *   NSP_RESULT: <processed> nca(s), <skipped> skipped
 */
void nsp_process(nsp_ctx_t *ctx);

/* Decrypts the title key wrapped in a .tik entry and registers it in the
 * keyset, so Titlekey-crypto NCAs (and update/patch NCAs) can be decrypted.
 * Returns 1 on success, 0 when the ticket is console-personalized, -1 on error.
 * Shared with the XCI walker: a repacked XCI carries .tik/.cert inside its
 * secure partition, and without registering those tickets its NCAs report
 * "Titlekey: Unknown" and every hash check fails. */
int register_ticket_key(hactool_ctx_t *tool_ctx, FILE *file, uint64_t offset, uint64_t size);

/* Retries an already-processed NCA whose section hashes failed, using the
 * key generation in the NCA header instead of the ticket's. Returns 1 when a
 * replacement key was installed (caller must re-run nca_process), 0 otherwise.
 * Used by both the NSP and XCI walkers. */
int nsp_retry_titlekey_with_header_gen(hactool_ctx_t *tool_ctx, nca_ctx_t *nca);

#endif
