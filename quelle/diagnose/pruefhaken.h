/* Nur zum Prüfen von zsdiagnose.c (Übersetzen mit -DZSD_PRUEFEN): baut gezielt Fehler ein.
 * --haken <art> und --haken-rate <Zugriffe je Fehler>. Das ausgelieferte Programm enthält davon nichts. */
enum { HA_KEIN, HA_LESEN, HA_LEITUNG, HA_GRUPPE, HA_ZEILE, HA_SCHREIBEN, HA_SCHREIBZEILE, HA_ALT, HA_FREMD, HA_HALTEN, HA_FEST, HA_RECHNEN, HA_RING, HA_LESEKERN, HA_LAST, HA_BEREICH };
static const char *const HA_NAMEN[] = { "kein", "lesen", "leitung", "gruppe", "zeile", "schreiben", "schreibzeile", "alt", "fremd", "halten", "fest", "rechnen", "ring", "lesekern", "last", "bereich" };
static int h_art;
static uint64_t h_rate = 20000000;
static _Thread_local uint64_t h_zustand, h_naechster;

static int h_name(const char *a, const zeichen *w)
{
    while (*a && (zeichen)*a == *w) { a++; w++; }
    return !*a && !*w;
}
static int haken_option(const zeichen *o, const zeichen *w)
{
    if (text_gleich(o, TX("--haken-rate"))) { h_rate = (uint64_t)text_zahl(w); return 1; }
    if (!text_gleich(o, TX("--haken"))) return 0;
    for (int i = 0; i < (int)(sizeof HA_NAMEN / sizeof *HA_NAMEN); i++) if (h_name(HA_NAMEN[i], w)) { h_art = i; return 1; }
    return 0;
}
static uint64_t h_zufall(void)
{
    if (!h_zustand) h_zustand = (uint64_t)(uintptr_t)&h_zustand * KONST | 1;
    h_zustand ^= h_zustand << 13; h_zustand ^= h_zustand >> 7; h_zustand ^= h_zustand << 17;
    return h_zustand;
}
static int h_jetzt(void)    /* im Mittel einmal je h_rate Aufrufe */
{
    if (!h_naechster) { h_naechster = 1 + h_zufall() % (2 * h_rate); return 0; }
    if (--h_naechster) return 0;
    h_naechster = 1 + h_zufall() % (2 * h_rate);
    return 1;
}
static void h_kippen(uint64_t *z, int art)
{
    uint8_t *b = (uint8_t *)z;
    uint64_t r = h_zufall();
    if (art == HA_LEITUNG) b[(r % 16) * 4 + 1] ^= 1u << 5;
    else if (art == HA_GRUPPE) for (int k = 2; k < 64; k += 4) b[k] ^= (uint8_t)(h_zufall() >> 20);
    else if (art == HA_ZEILE || art == HA_SCHREIBZEILE) for (int k = 0; k < 8; k++) z[k] ^= h_zufall();
    else z[r % 8] ^= 1ull << ((r >> 8) % 64);
}
static void haken_lesen(const Arbeiter *a, size_t i, uint64_t *z, int erneut)
{
    if (h_art == HA_FEST) { if (a->b == &g_bereiche[0] && i == 4711) z[2] ^= 1ull << 9; return; }
    if (erneut) return;
    if (h_art == HA_LAST) { if (g_last && h_jetzt()) h_kippen(z, HA_LESEN); return; }
    if (h_art == HA_LESEKERN && a->index != 0) return;
    if (h_art == HA_BEREICH) { if (a->b == &g_bereiche[1] && h_jetzt()) h_kippen(z, HA_LESEN); return; }
    if ((h_art == HA_LESEN || h_art == HA_LEITUNG || h_art == HA_GRUPPE || h_art == HA_ZEILE || h_art == HA_LESEKERN) && h_jetzt()) h_kippen(z, h_art);
}
static int haken_schreiben(Arbeiter *a, size_t i, uint64_t *z)
{
    if ((h_art != HA_SCHREIBEN && h_art != HA_SCHREIBZEILE && h_art != HA_ALT && h_art != HA_FREMD) || !h_jetzt()) return 1;
    if (h_art == HA_ALT) return 0;
    if (h_art == HA_FREMD) { zeile_t w; memcpy(&w, z, 64); size_t j = i ^ 1024; if (j < a->b->anzahl) strom(&a->b->zeilen[j], w); return 0; }
    h_kippen(z, h_art);
    return 1;
}
static uint64_t haken_rechnen(const Arbeiter *a, uint64_t wert) { return h_art == HA_RECHNEN && a->index == 1 && h_zufall() % 20000 == 0 ? wert ^ 1 : wert; }
static void haken_ruhe(Arbeiter *a)
{
    if (h_art != HA_HALTEN) return;
    for (int k = 0; k < 3; k++) { uint64_t *z = (uint64_t *)&a->b->zeilen[h_zufall() % a->b->anzahl]; z[3] ^= 5ull << 20; _mm_clflush(z); }
}
#define H_LESEN(a, i, z, erneut) haken_lesen((a), (i), (uint64_t *)&(z), (erneut))
#define H_SCHREIBEN(a, i, z) haken_schreiben((a), (i), (uint64_t *)&(z))
#define H_RECHNEN(a, wert) haken_rechnen((a), (wert))
#define H_RING(a, i, z) do { if (h_art == HA_RING && h_jetzt()) h_kippen((uint64_t *)&(z), HA_LESEN); } while (0)
#define H_RUHE(a) haken_ruhe(a)
/* Unter Linux gibt es das Recht für große Seiten nicht. Zum Prüfen von --karte und --kanal gelten sie trotzdem. */
#define H_GROSS(da) ((void)(da), 1)
