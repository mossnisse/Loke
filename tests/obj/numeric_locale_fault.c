// standard-library "`core:fmt`": printed float text is the "C" locale's, and
// failing to create that locale panics rather than falling back to the process
// locale. A Loke program cannot make `_create_locale` or `newlocale` fail, so
// this host compiles its own copy of `runtime/format.c` with that call
// redirected and sets a decimal-comma locale. The fallible entry point behind
// `fmt.try_spell_f64` must report the failure, as out of memory when the
// creation failed to allocate and as unavailable otherwise; printing a float
// must then panic. `corpus_test.odin` runs it and expects exit 0: the panic
// stub exits with it; a print that returns exits 1, and a wrong fallible
// answer exits 5 or more.
#include <errno.h>
#include <locale.h>
#include <stdio.h>
#include <stdlib.h>

static int fail_with_enomem;

static void *failing_locale(void) {
    if (fail_with_enomem) {
        errno = ENOMEM;
    }
    return 0;
}

#if defined(_WIN32)
static _locale_t failing_create_locale(int category, const char *name) {
    (void)category;
    (void)name;
    return (_locale_t)failing_locale();
}

#define _create_locale failing_create_locale
#include "format.c"
#undef _create_locale
#else
static locale_t failing_newlocale(int mask, const char *name, locale_t base) {
    (void)mask;
    (void)name;
    (void)base;
    return (locale_t)failing_locale();
}

#define newlocale failing_newlocale
#include "format.c"
#undef newlocale
#endif

void loke_rt_v1_panic(const char *message) {
    printf("panic: %s\n", message);
    exit(0);
}

void loke_rt_v1_sink_write(const loke_rt_writer_v1 *w, const uint8_t *bytes, int64_t count) {
    (void)w;
    (void)bytes;
    (void)count;
    exit(2);
}

int64_t loke_rt_encode_rune(uint8_t *out, int32_t value) {
    (void)out;
    (void)value;
    exit(3);
}

void loke_rt_err_write(const char *bytes, size_t count) {
    (void)bytes;
    (void)count;
    exit(3);
}

int main(void) {
    // Any decimal-comma locale shows the fallback; without one a print would
    // still return, which fails the same way.
    const char *commas[] = {"de-DE", "fr-FR", "de_DE.UTF-8", "fr_FR.UTF-8"};
    for (size_t i = 0; i < sizeof commas / sizeof commas[0]; i++) {
        if (setlocale(LC_NUMERIC, commas[i]) != 0) {
            break;
        }
    }
    uint8_t spelled[LOKE_RT_FLOAT_SPELLING_MAX];
    if (loke_rt_v1_try_spell_f64(spelled, 1.5) != -LOKE_RT_NUMERIC_UNAVAILABLE) {
        return 5;
    }
    // NaN and the infinities need no locale.
    if (loke_rt_v1_try_spell_f64(spelled, NAN) != 3) {
        return 6;
    }
    fail_with_enomem = 1;
    if (loke_rt_v1_try_spell_f64(spelled, 1.5) != -LOKE_RT_NUMERIC_OUT_OF_MEMORY) {
        return 8;
    }
    // The panic comes before the writer is used.
    loke_rt_v1_fmt_f64(0, 1.5);
    printf("printing returned\n");
    return 1;
}
