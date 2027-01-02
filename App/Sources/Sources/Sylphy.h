// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// One synchronous operation per session. UTF-8 strings are NUL-terminated.
// Free each non-null error or JSON result with shiori_syl_free. Close once.
typedef struct ShioriSylphy ShioriSylphy;
char *shiori_syl_open(const char *config, bool (*cancelled)(void), ShioriSylphy **out);
char *shiori_syl_list(ShioriSylphy *, const char *query, bool find, char **out);
char *shiori_syl_read(ShioriSylphy *, size_t index, uint64_t offset, size_t count, uint8_t *out);
char *shiori_syl_checksum(ShioriSylphy *, size_t index, uint8_t out[32]);
void shiori_syl_free(char *);
void shiori_syl_close(ShioriSylphy *);
