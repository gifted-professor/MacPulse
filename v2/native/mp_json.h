#ifndef MP_JSON_H
#define MP_JSON_H
#include <stdio.h>

/* Emit one quoted UTF-8 string, escaping control bytes and delimiters.
 * Consumers must reject an invalid UTF-8 stream rather than replace paths. */
static inline void mp_json_string(const char *s) {
    if (!s) { fputs("null", stdout); return; }
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        if (*p < 0x20) printf("\\u%04x", *p);
        else {
            if (*p == '"' || *p == '\\') putchar('\\');
            putchar(*p);
        }
    }
    putchar('"');
}
#endif
