/* ZenStep RAM-Test: gemeinsame Typen für Steuerung und Testkerne. */
#ifndef ZSR_GEMEINSAM_H
#define ZSR_GEMEINSAM_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdatomic.h>
#include <immintrin.h>

/* Eine Zeile entspricht einer Cachezeile: 64 Byte, also 8 Wörter zu 64 Bit. */
typedef uint64_t zeile_t __attribute__((vector_size(64)));

typedef struct Arbeiter {
    zeile_t *zeilen;            /* eigener Bereich */
    size_t anzahl;              /* Zeilen im Bereich */
    uint64_t erste;             /* Nummer der ersten Zeile im gesamten Testbereich */
    uint64_t zufall;            /* Zustand der Zufallszugriffe */
    int index, cpu, kern, ccd;
    _Atomic uint64_t bytes;     /* bewegte Daten */
    _Atomic uint64_t fehler;    /* fehlerhafte Zeilen */
} __attribute__((aligned(128))) Arbeiter;

typedef struct Kerne {
    void (*zufall)(Arbeiter *, uint64_t, int);
    void (*fuellen)(Arbeiter *, uint64_t);
    void (*pruefen)(Arbeiter *, uint64_t);
    void (*spiegel)(Arbeiter *, uint64_t);
    void (*bloecke)(Arbeiter *, uint64_t, size_t, int);
    void (*bitmuster)(Arbeiter *, uint64_t);
    void (*zugriffe)(Arbeiter *, uint64_t);
    void (*adresse)(Arbeiter *, uint64_t);
} Kerne;

extern atomic_int g_stopp;
extern const Kerne kerne512, kerne256;

void fehler_melden(Arbeiter *a, size_t index, const uint64_t gelesen[8], const uint64_t erwartet[8]);

static inline void zaehlen(Arbeiter *a, uint64_t zeilen)
{
    atomic_fetch_add_explicit(&a->bytes, zeilen * 64, memory_order_relaxed);
}

#endif
