/* Nur zum Prüfen von zskern.c (Übersetzen mit -DZSK_PRUEFEN): baut gezielt Fehler ein.
 * --haken rechnung|absturz|befehl|haenger, --haken-ab <1..8>, --haken-lp <nr>, --haken-last 0|1|2 (allein, alle, beides),
 * --haken-abstand <Sekunden zwischen zwei Fehlern im Mittel>. Das ausgelieferte Programm enthält davon nichts. */
enum { HA_KEIN, HA_RECHNUNG, HA_ABSTURZ, HA_BEFEHL, HA_HAENGER };
static int h_art, h_ab = -1, h_lp = -1, h_last = 2;
static double h_abstand = 0.3;
static _Thread_local double h_naechster;
static _Thread_local uint64_t h_zustand;

static int h_gleich(const char *a, const zeichen *w) { while (*a && (zeichen)*a == *w) { a++; w++; } return !*a && !*w; }
static int haken_option(const zeichen *o, const zeichen *w)
{
    static const char *const namen[] = { "kein", "rechnung", "absturz", "befehl", "haenger" };
    if (text_gleich(o, TX("--haken-ab"))) { h_ab = (int)text_zahl(w) - 1; return 1; }
    if (text_gleich(o, TX("--haken-lp"))) { h_lp = (int)text_zahl(w); return 1; }
    if (text_gleich(o, TX("--haken-last"))) { h_last = (int)text_zahl(w); return 1; }
    if (text_gleich(o, TX("--haken-abstand"))) { h_abstand = text_zahl(w); return 1; }
    if (!text_gleich(o, TX("--haken"))) return 0;
    for (int i = 0; i < 5; i++) if (h_gleich(namen[i], w)) { h_art = i; return 1; }
    return 0;
}
static int h_jetzt(const Arbeiter *a, int ab)
{
    if ((h_ab >= 0 && ab != h_ab) || (h_lp >= 0 && a->cpu != h_lp) || (h_last < 2 && g_phase.last != h_last)) return 0;
    const double t = jetzt();
    if (!h_zustand) { h_zustand = misch((uint64_t)a->cpu + 99); h_naechster = t + h_abstand / 2; }
    if (t < h_naechster) return 0;
    h_zustand = misch(h_zustand + KONST);
    h_naechster = t + h_abstand * (0.5 + (double)(h_zustand % 1000) / 1000);
    return 1;
}
static uint64_t haken_ergebnis(const Arbeiter *a, int ab, uint64_t w) { return h_art == HA_RECHNUNG && h_jetzt(a, ab) ? w ^ (1ull << (h_zustand % 64)) : w; }
static void haken_zeile(const Arbeiter *a, int ab, char *p) { if (((uintptr_t)p & 0x3fff) == 0 && h_jetzt(a, ab)) p[13] ^= 4; }
static void haken_stueck(const Arbeiter *a, int ab)
{
    if (h_art < HA_ABSTURZ || !h_jetzt(a, ab)) return;
    if (h_art == HA_ABSTURZ) *(volatile int *)(uintptr_t)(64 + (h_zustand & 0)) = 1;
    if (h_art == HA_BEFEHL) __asm__ __volatile__("ud2");
    if (h_art == HA_HAENGER) for (;;) _mm_pause();
}
#define H_ERGEBNIS(a, ab, wert) haken_ergebnis(a, ab, wert)
#define H_ZEILE(a, ab, p) do { if (h_art == HA_RECHNUNG) haken_zeile(a, ab, p); } while (0)
#define H_STUECK(a, ab) haken_stueck(a, ab)
