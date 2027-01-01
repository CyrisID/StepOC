/* ZenStep Leerlauf-Test: Der Rechner ruht fast, und jeder Kern bekommt immer wieder eine kurze Aufgabe.
 *
 * Ein Curve-Optimizer-Wert senkt die Spannung über die ganze Kurve, auch bei niedrigem Takt und beim Aufwachen aus dem
 * Ruhezustand. Dauerlast kommt dort nie vorbei. Hier schläft jeder Kern, wird geweckt, rechnet zwischen einigen Mikrosekunden
 * und 70 Millisekunden und schläft weiter. Jede Aufgabe muss genau den beim Bauen errechneten Wert ergeben.
 *
 * Drei Arten von Aufgaben:
 *   Ganzzahl    Multiplikationen, Sprünge und eine Tabelle im L1-Cache
 *   Gleitkomma  AVX2 mit FMA, eine Folge, die jeden Rechenfehler bis zum Ende weiterträgt
 *   Speicher    eigene Daten im L2- und L3-Cache prüfen und neu schreiben: Was vor dem Schlafen dort stand, muss noch stimmen
 *
 * Vier Muster wechseln sich alle 15 Sekunden ab:
 *   Ruhe        selten wecken, nur Mikrosekunden Arbeit
 *   Kleinkram   etwa 150-mal je Sekunde und Kern wecken, wie Windows im Hintergrund
 *   Schübe      ausschlafen lassen, dann bis zu 70 ms rechnen, der Kern springt dabei auf vollen Takt
 *   Gemeinsam   alle Kerne im selben Augenblick wecken, aus der Ruhe in die Last und zurück
 *
 * Ausgabe zeilenweise in die Protokolldatei: START, STAND (alle 5 s), FEHLER LP n, KERN LP n und ENDE. Nach einem FEHLER endet das
 * Programm mit Exitcode 3. Exitcode 2 heißt: falscher Aufruf oder Protokoll nicht beschreibbar, gerechnet wurde dann nichts.
 * Den Takt misst jede Aufgabe an einer Kette von Multiplikationen, die auf jedem Ryzen drei Takte je Glied braucht.
 *
 * Bauen: erst cc -O2 -mavx2 -mfma -ffp-contract=off -DZL_REFERENZ für zsl_erwartet.h, dann x86_64-w64-mingw32-gcc -O2 -mavx2
 * -mfma -ffp-contract=off -Wa,-muse-unaligned-vector-move -Wno-psabi -municode -static -s zsleerlauf.c -o ZenStep-Leerlauf-Test.exe
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <immintrin.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <share.h>
#include <wchar.h>
#endif

#define VERSION "1.0"
typedef uint64_t u64;
#define FEST static __attribute__((noinline))

#define ARTEN       256u          /* verschiedene Aufgaben je Rechenart */
#define ZAHL_RUNDEN 1200u         /* je rund 3 bis 5 Mikrosekunden bei vollem Takt */
#define GLEIT_RUNDEN 2400u
#define BLOCK       2048u         /* 16 KB je Speicheraufgabe */
#define BLOECKE     48u           /* 768 KB je Kern */

static u64 splitmix(u64 x)
{
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}
static inline u64 rotl(u64 x, unsigned n) { return (x << n) | (x >> (64 - n)); }

/* ------------------------------------------------------------------------------------------------ Aufgaben */

static u64 g_tafel[1024];
static void tafel_fuellen(void) { for (unsigned i = 0; i < 1024; i++) g_tafel[i] = splitmix(0xA5A5000000000000ULL + i); }

FEST u64 rechne_zahl(unsigned s)
{
    u64 a = splitmix(s), b = splitmix(s + 1000u), c = a ^ rotl(b, 7);
    for (unsigned i = 0; i < ZAHL_RUNDEN; i++) {
        a = (a ^ g_tafel[b & 1023]) * 0x9E3779B97F4A7C15ULL;
        b = rotl(b + a, 23) ^ g_tafel[(a >> 40) & 1023];
        if (a & 0x10000) c += b; else c = rotl(c ^ a, 11);
    }
    return a ^ rotl(b, 17) ^ c;
}

/* x = r * (x - x²): Schon ein falsches Bit verändert nach wenigen Runden den ganzen Wert. */
FEST u64 rechne_gleit(unsigned s)
{
    __m256d x[8];
    u64 start[4];
    const __m256d r = _mm256_set1_pd(3.9921875);
    for (unsigned i = 0; i < 8; i++) {
        /* Startwerte zwischen 0,5 und 1, aus Bits zusammengesetzt: So rundet hier kein Compiler anders. */
        for (unsigned j = 0; j < 4; j++) start[j] = 0x3FE0000000000000ULL | (splitmix(s * 64u + i * 4u + j) >> 12);
        x[i] = _mm256_loadu_pd((const double *)start);
    }
    __m256d a = x[0], b = x[1], c = x[2], d = x[3], e = x[4], f = x[5], g = x[6], h = x[7];
    for (unsigned i = 0; i < GLEIT_RUNDEN; i++) {
        a = _mm256_mul_pd(r, _mm256_fnmadd_pd(a, a, a)); b = _mm256_mul_pd(r, _mm256_fnmadd_pd(b, b, b));
        c = _mm256_mul_pd(r, _mm256_fnmadd_pd(c, c, c)); d = _mm256_mul_pd(r, _mm256_fnmadd_pd(d, d, d));
        e = _mm256_mul_pd(r, _mm256_fnmadd_pd(e, e, e)); f = _mm256_mul_pd(r, _mm256_fnmadd_pd(f, f, f));
        g = _mm256_mul_pd(r, _mm256_fnmadd_pd(g, g, g)); h = _mm256_mul_pd(r, _mm256_fnmadd_pd(h, h, h));
    }
    u64 w[32], summe = s;
    _mm256_storeu_pd((double *)w, a); _mm256_storeu_pd((double *)(w + 4), b); _mm256_storeu_pd((double *)(w + 8), c); _mm256_storeu_pd((double *)(w + 12), d);
    _mm256_storeu_pd((double *)(w + 16), e); _mm256_storeu_pd((double *)(w + 20), f); _mm256_storeu_pd((double *)(w + 24), g); _mm256_storeu_pd((double *)(w + 28), h);
    for (unsigned i = 0; i < 32; i++) summe = rotl(summe, 9) ^ (w[i] * 0xFF51AFD7ED558CCDULL);
    return summe;
}

#ifdef ZL_REFERENZ
int main(void)
{
    tafel_fuellen();
    printf("/* Erwartete Ergebnisse der Aufgaben, erzeugt mit -DZL_REFERENZ. */\n");
    printf("static const uint64_t SOLL_ZAHL[%u] = {\n", ARTEN);
    for (unsigned s = 0; s < ARTEN; s++) printf("0x%016llXULL,%s", (unsigned long long)rechne_zahl(s), s % 4 == 3 ? "\n" : "");
    printf("};\nstatic const uint64_t SOLL_GLEIT[%u] = {\n", ARTEN);
    for (unsigned s = 0; s < ARTEN; s++) printf("0x%016llXULL,%s", (unsigned long long)rechne_gleit(s), s % 4 == 3 ? "\n" : "");
    printf("};\n");
    return 0;
}
#else
#include "zsl_erwartet.h"

/* ------------------------------------------------------------------------------------------------ Zustand */

#define KERNE_MAX 64
#define TAKTE     80              /* Häufigkeit des Takts in Schritten von 100 MHz */
static const char *const MUSTER[4] = { "Ruhe", "Kleinkram", "Schübe", "Gemeinsam" };
#define MUSTER_S  15.0

typedef struct {
    int lp;
    HANDLE faden;
    DWORD id;
    u64 zufall;
    u64 *daten;
    u64 stand[BLOECKE];           /* Fassung, in der ein Block zuletzt geschrieben wurde */
    HANDLE wecker;
    volatile u64 aufwachen, aufgaben, arbeit, schlag;
    volatile LONG fertig;
    volatile uint32_t takte[TAKTE];
    const char *volatile art;
} __attribute__((aligned(128))) Kern;

static Kern *g_kerne;
static int g_zahl;
static FILE *g_log;
static CRITICAL_SECTION g_sperre;
static volatile LONG g_stopp, g_gemeldet;
static u64 g_start;               /* alle Zeiten in Schritten des TSC */
static double g_tsc_mhz;
static u64 g_ende;
static uintptr_t g_bild_von, g_bild_bis;
static int g_testfehler, g_testlp = -1;   /* nur zum Prüfen des Programms */
static double g_testab = 3.0;

static inline u64 jetzt(void) { unsigned a; return __rdtscp(&a); }
static inline double sekunden(u64 von, u64 bis) { return (double)(int64_t)(bis - von) / g_tsc_mhz / 1e6; }
static inline u64 in_tsc(double s) { return (u64)(s * g_tsc_mhz * 1e6); }

static void melde(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    EnterCriticalSection(&g_sperre);
    if (g_log) { vfprintf(g_log, format, args); fputc('\n', g_log); fflush(g_log); }
    LeaveCriticalSection(&g_sperre);
    va_end(args);
}

static u64 zufall(Kern *k)
{
    u64 z = k->zufall;
    z ^= z >> 12; z ^= z << 25; z ^= z >> 27;
    k->zufall = z;
    return z * 0x2545F4914F6CDD1DULL;
}
/* Gleichmäßig zwischen von und bis, in Mikrosekunden. */
static double spanne(Kern *k, double von, double bis) { return von + (bis - von) * (double)(zufall(k) >> 11) / 9007199254740992.0; }

static int muster(u64 t) { return (int)(sekunden(g_start, t) / MUSTER_S) & 3; }

/* Der erste Fehler zählt, danach ist Schluss. */
static void fehler(Kern *k, const char *format, ...)
{
    char text[400];
    va_list args;
    va_start(args, format);
    vsnprintf(text, sizeof text, format, args);
    va_end(args);
    if (InterlockedExchange(&g_gemeldet, 1)) { Sleep(INFINITE); }
    melde("FEHLER LP %d %s", k->lp, text);
    TerminateProcess(GetCurrentProcess(), 3);
}

/* ------------------------------------------------------------------------------------------------ Ein Kern */

static void schlafe(Kern *k, double mikro)
{
    LARGE_INTEGER z;
    if (mikro < 1) return;
    z.QuadPart = -(LONGLONG)(mikro * 10.0);
    if (!k->wecker || !SetWaitableTimer(k->wecker, &z, 0, NULL, NULL, FALSE) || WaitForSingleObject(k->wecker, INFINITE) != WAIT_OBJECT_0)
        Sleep((DWORD)(mikro / 1000.0) + 1);
}

/* 2000 Multiplikationen, jede wartet auf die vorige: 6000 Takte. */
static void takt_messen(Kern *k)
{
    u64 x = 0x9E3779B97F4A7C15ULL;
    unsigned n = 200;
    _mm_lfence();
    u64 a = __rdtsc();
    _mm_lfence();
    __asm__ volatile("1:\n\t"
                     "imulq %0,%0\n\timulq %0,%0\n\timulq %0,%0\n\timulq %0,%0\n\timulq %0,%0\n\t"
                     "imulq %0,%0\n\timulq %0,%0\n\timulq %0,%0\n\timulq %0,%0\n\timulq %0,%0\n\t"
                     "decl %1\n\tjnz 1b" : "+r"(x), "+r"(n) : : "cc");
    u64 b = jetzt();
    _mm_lfence();
    double mhz = 6000.0 * g_tsc_mhz / (double)(b - a);
    int fach = (int)(mhz / 100.0 + 0.5);
    if (fach > 0 && fach < TAKTE) k->takte[fach]++;
}

static void block_schreiben(Kern *k, unsigned nr)
{
    u64 *d = k->daten + (size_t)nr * BLOCK, w = splitmix(k->stand[nr] * 64u + nr), schritt = splitmix(w) | 1;
    for (unsigned i = 0; i < BLOCK; i++) d[i] = w + schritt * i;
}

static void block_pruefen(Kern *k, unsigned nr, double wach)
{
    const u64 *d = k->daten + (size_t)nr * BLOCK;
    u64 w = splitmix(k->stand[nr] * 64u + nr), schritt = splitmix(w) | 1, anders = 0;
    for (unsigned i = 0; i < BLOCK; i++) anders |= d[i] ^ (w + schritt * i);
    if (anders) {
        for (unsigned i = 0; i < BLOCK; i++) {
            u64 ist = d[i], soll = w + schritt * i;
            if (ist != soll)
                fehler(k, "Falsche Daten im Cache nach dem Aufwachen (Muster %s, %.0f µs wach): erwartet %016llX, gelesen %016llX", MUSTER[muster(jetzt())],
                       wach, (unsigned long long)soll, (unsigned long long)ist);
        }
        fehler(k, "Falsche Daten im Cache nach dem Aufwachen (Muster %s, %.0f µs wach), beim zweiten Lesen stimmten sie", MUSTER[muster(jetzt())], wach);
    }
}

static void aufgabe(Kern *k, u64 beginn)
{
    u64 z = zufall(k);
    unsigned s = (unsigned)(z >> 8) % ARTEN, art = (unsigned)(z >> 32) % 5;
    u64 ist, soll;
    int test = g_testfehler && k->lp == g_testlp && sekunden(g_start, jetzt()) > g_testab;
    if (art == 4) {
        unsigned nr = (unsigned)(z >> 40) % BLOECKE;
        k->art = "Speicher";
        if (test && g_testfehler == 3) k->daten[(size_t)nr * BLOCK + 77] ^= 1ULL << 13;
        block_pruefen(k, nr, sekunden(beginn, jetzt()) * 1e6);
        k->stand[nr]++;
        block_schreiben(k, nr);
    } else {
        if (art < 2) { k->art = "Ganzzahl"; ist = rechne_zahl(s); soll = SOLL_ZAHL[s]; if (test && g_testfehler == 1) ist ^= 4; }
        else { k->art = "Gleitkomma"; ist = rechne_gleit(s); soll = SOLL_GLEIT[s]; if (test && g_testfehler == 2) ist ^= 1ULL << 40; }
        if (ist != soll)
            fehler(k, "Falsch gerechnet: %s-Aufgabe %u (Muster %s, %.0f µs wach), erwartet %016llX, erhalten %016llX", k->art, s, MUSTER[muster(jetzt())],
                   sekunden(beginn, jetzt()) * 1e6, (unsigned long long)soll, (unsigned long long)ist);
    }
    if (test && g_testfehler == 4) { volatile uintptr_t leer = 16; *(volatile int *)leer = 1; }
    if (test && g_testfehler == 5) for (;;) _mm_pause();
    k->aufgaben++;
}

/* Rechnet so viele Mikrosekunden lang, mindestens eine Aufgabe. */
static void schub(Kern *k, double mikro)
{
    u64 a = jetzt(), bis = a + in_tsc(mikro / 1e6);
    k->aufwachen++;
    takt_messen(k);
    do { aufgabe(k, a); k->schlag = jetzt(); } while (jetzt() < bis && !g_stopp);
    if (mikro > 200) takt_messen(k);
    k->arbeit += jetzt() - a;
}

static DWORD WINAPI kern_faden(LPVOID p)
{
    Kern *k = (Kern *)p;
    SetThreadAffinityMask(GetCurrentThread(), (DWORD_PTR)1 << k->lp);
    SwitchToThread();
    k->daten = (u64 *)VirtualAlloc(NULL, (size_t)BLOECKE * BLOCK * 8, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!k->daten) { k->fertig = 2; return 1; }
    for (unsigned i = 0; i < BLOECKE; i++) { k->stand[i] = zufall(k) >> 20; block_schreiben(k, i); }
    k->schlag = jetzt();
    while (!g_stopp) {
        u64 t = jetzt();
        double rest = sekunden(t, g_ende) * 1e6, pause, arbeit;
        if (rest <= 0) break;
        switch (muster(t)) {
        case 0: pause = spanne(k, 80000, 900000); arbeit = spanne(k, 5, 80); break;
        case 1: pause = spanne(k, 500, 12000); arbeit = zufall(k) % 50 ? spanne(k, 5, 250) : spanne(k, 2000, 8000); break;
        case 2: pause = spanne(k, 100000, 600000); arbeit = spanne(k, 3000, 70000); break;
        default: {
            /* Gemeinsamer Zeitplan: alle 0,4 bis 0,6 s ein Weckruf, für alle Kerne derselbe Augenblick und dieselbe Dauer. */
            double s = sekunden(g_start, t);
            u64 n = (u64)(s / 0.5) + 1;
            double wann = (double)n * 0.5 + (double)(splitmix(n) % 1000) / 10000.0;
            if (wann - s > 0.55) { n--; wann = (double)n * 0.5 + (double)(splitmix(n) % 1000) / 10000.0; }
            if (wann <= s) { n++; wann = (double)n * 0.5 + (double)(splitmix(n) % 1000) / 10000.0; }
            pause = (wann - s) * 1e6;
            arbeit = 200.0 + (double)(splitmix(n + 77777u) % 19800);
        } }
        if (pause > rest) pause = rest;
        schlafe(k, pause);
        if (g_stopp || jetzt() >= g_ende) break;
        schub(k, arbeit);
    }
    /* Zum Schluss noch einmal alles, was im Cache liegen muss. */
    for (unsigned i = 0; i < BLOECKE && !g_stopp; i++) block_pruefen(k, i, 0);
    InterlockedExchange(&k->fertig, 1);
    return 0;
}

/* ------------------------------------------------------------------------------------------------ Ausnahmen */

static const char *ausnahme_name(DWORD code)
{
    switch (code) {
    case EXCEPTION_ACCESS_VIOLATION:      return "Zugriffsverletzung";
    case EXCEPTION_ILLEGAL_INSTRUCTION:   return "unzulässige Anweisung";
    case EXCEPTION_PRIV_INSTRUCTION:      return "privilegierte Anweisung";
    case EXCEPTION_INT_DIVIDE_BY_ZERO:    return "Division durch null";
    case EXCEPTION_IN_PAGE_ERROR:         return "Fehler beim Einlesen einer Seite";
    case EXCEPTION_DATATYPE_MISALIGNMENT: return "Ausrichtungsfehler";
    case EXCEPTION_STACK_OVERFLOW:        return "Stapelüberlauf";
    default:                              return NULL;
    }
}

/* Gezählt wird nur, was in einem eigenen Faden im eigenen Code passiert oder als Sprung an eine Stelle ohne Code. Was fremde
 * Software in den Prozess bringt (Overlays, Virenschutz), fängt sie meist selbst ab. */
static LONG CALLBACK ausnahme(PEXCEPTION_POINTERS info)
{
    const EXCEPTION_RECORD *rec = info->ExceptionRecord;
    const char *name = ausnahme_name(rec->ExceptionCode);
    uintptr_t ip = (uintptr_t)rec->ExceptionAddress;
    DWORD id = GetCurrentThreadId();
    Kern *k = NULL;
    MEMORY_BASIC_INFORMATION m;
    if (!name) return EXCEPTION_CONTINUE_SEARCH;
    for (int i = 0; i < g_zahl; i++) if (g_kerne[i].id == id) k = &g_kerne[i];
    if (!k) return EXCEPTION_CONTINUE_SEARCH;
    if ((ip < g_bild_von || ip >= g_bild_bis) && VirtualQuery((LPCVOID)ip, &m, sizeof m) && m.State == MEM_COMMIT &&
        (m.Protect & (PAGE_EXECUTE | PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY))) return EXCEPTION_CONTINUE_SEARCH;
    if (!InterlockedExchange(&g_gemeldet, 1)) {
        melde("FEHLER LP %d Ausnahme 0x%08lX (%s) bei einer %s-Aufgabe, Muster %s, Stelle +0x%llX", k->lp, (unsigned long)rec->ExceptionCode, name,
              k->art ? k->art : "unbekannten", MUSTER[muster(jetzt())], (unsigned long long)(ip - g_bild_von));
        TerminateProcess(GetCurrentProcess(), 3);
    }
    Sleep(INFINITE);
    return EXCEPTION_CONTINUE_SEARCH;
}

/* ------------------------------------------------------------------------------------------------ Hauptprogramm */

/* Bereich, in dem der gemessene Takt meist lag: ohne die untersten und obersten zwei Prozent, dort stören Unterbrechungen. */
static void taktbereich(const Kern *k, int alle, int *tief, int *hoch)
{
    u64 n = 0, summe = 0;
    *tief = *hoch = 0;
    u64 je[TAKTE] = { 0 };
    for (int i = 0; i < (alle ? g_zahl : 1); i++) for (int f = 0; f < TAKTE; f++) je[f] += (alle ? g_kerne[i] : *k).takte[f];
    for (int f = 0; f < TAKTE; f++) n += je[f];
    if (n < 20) return;
    for (int f = 0; f < TAKTE; f++) {
        u64 vorher = summe;
        summe += je[f];
        if (!*tief && summe * 50 > n) *tief = f * 100;
        if (vorher * 50 < n * 49 && summe * 50 >= n * 49) *hoch = f * 100;
    }
}

static void stand(u64 *letzte_arbeit, u64 *letzte_zeit)
{
    u64 wach = 0, aufg = 0, arbeit = 0, t = jetzt();
    int tief, hoch;
    for (int i = 0; i < g_zahl; i++) { wach += g_kerne[i].aufwachen; aufg += g_kerne[i].aufgaben; arbeit += g_kerne[i].arbeit; }
    double last = t > *letzte_zeit ? 1000.0 * (double)(arbeit - *letzte_arbeit) / (double)(t - *letzte_zeit) / g_zahl : 0;
    taktbereich(NULL, 1, &tief, &hoch);
    melde("STAND %s aufwachen=%llu aufgaben=%llu last=%.0f takt=%d-%d", MUSTER[muster(t)], (unsigned long long)wach, (unsigned long long)aufg, last, tief, hoch);
    *letzte_arbeit = arbeit;
    *letzte_zeit = t;
}

/* Der TSC läuft auf jedem Ryzen mit festem Takt, gemessen an der Uhr von Windows. */
static void tsc_messen(void)
{
    LARGE_INTEGER f, a, b;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&a);
    u64 x = jetzt();
    Sleep(200);
    QueryPerformanceCounter(&b);
    u64 y = jetzt();
    g_tsc_mhz = (double)(y - x) / ((double)(b.QuadPart - a.QuadPart) / (double)f.QuadPart) / 1e6;
}

static int lauf(int argc, char **argv)
{
    const char *log = NULL, *lps = NULL;
    double dauer = 60;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *w = i + 1 < argc ? argv[i + 1] : NULL;
        if (!strcmp(a, "--log") && w) { log = w; i++; }
        else if (!strcmp(a, "--dauer") && w) { dauer = atof(w); i++; }
        else if (!strcmp(a, "--lps") && w) { lps = w; i++; }
        else if (!strcmp(a, "--test-lp") && w) { g_testlp = atoi(w); i++; }
        else if (!strcmp(a, "--test-ab") && w) { g_testab = atof(w); i++; }
        else if (!strcmp(a, "--test-fehler") && w) {
            g_testfehler = !strcmp(w, "zahl") ? 1 : !strcmp(w, "gleit") ? 2 : !strcmp(w, "speicher") ? 3 : !strcmp(w, "ausnahme") ? 4 : !strcmp(w, "haenger") ? 5 : 0;
            i++;
        } else { fprintf(stderr, "ZenStep Leerlauf-Test " VERSION "\n  --log DATEI  --dauer SEKUNDEN  --lps 0,2,4\n"); return 2; }
    }
    if (!lps || dauer < 1) { fprintf(stderr, "Es fehlt --lps.\n"); return 2; }
    InitializeCriticalSection(&g_sperre);
    if (log) {
        wchar_t w[1100];
        if (!MultiByteToWideChar(CP_UTF8, 0, log, -1, w, 1100) || !(g_log = _wfsopen(w, L"ab", _SH_DENYNO))) { fprintf(stderr, "Protokoll nicht beschreibbar: %s\n", log); return 2; }
    } else g_log = stdout;
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
    HMODULE m = GetModuleHandleW(NULL);
    const IMAGE_NT_HEADERS *nt = (const IMAGE_NT_HEADERS *)((const char *)m + ((const IMAGE_DOS_HEADER *)m)->e_lfanew);
    g_bild_von = (uintptr_t)m;
    g_bild_bis = g_bild_von + nt->OptionalHeader.SizeOfImage;
    if (!__builtin_cpu_supports("avx2") || !__builtin_cpu_supports("fma")) { melde("HINWEIS Der Prozessor kennt AVX2 und FMA nicht."); return 2; }
    tafel_fuellen();
    tsc_messen();
    g_kerne = (Kern *)_aligned_malloc(sizeof(Kern) * KERNE_MAX, 128);
    if (!g_kerne) return 2;
    memset((void *)g_kerne, 0, sizeof(Kern) * KERNE_MAX);
    for (const char *p = lps; *p && g_zahl < KERNE_MAX;) {
        char *e;
        long lp = strtol(p, &e, 10);
        if (e == p || lp < 0 || lp > 63) { fprintf(stderr, "--lps ist ungültig.\n"); return 2; }
        g_kerne[g_zahl++].lp = (int)lp;
        p = *e == ',' ? e + 1 : e;
        if (*e && *e != ',') { fprintf(stderr, "--lps ist ungültig.\n"); return 2; }
    }
    AddVectoredExceptionHandler(1, ausnahme);
    melde("START Leerlauf-Test " VERSION ": %d Kerne, %.0f s, TSC %.0f MHz", g_zahl, dauer, g_tsc_mhz);
    g_start = jetzt();
    g_ende = g_start + in_tsc(dauer);
    LARGE_INTEGER q;
    QueryPerformanceCounter(&q);
    for (int i = 0; i < g_zahl; i++) {
        Kern *k = &g_kerne[i];
        k->zufall = splitmix((u64)q.QuadPart + (u64)i * 7919u) | 1;
        k->schlag = jetzt();
        k->wecker = CreateWaitableTimerExW(NULL, NULL, 0x00000002 /* CREATE_WAITABLE_TIMER_HIGH_RESOLUTION */, TIMER_ALL_ACCESS);
        if (!k->wecker) k->wecker = CreateWaitableTimerExW(NULL, NULL, 0, TIMER_ALL_ACCESS);
        k->faden = CreateThread(NULL, 0, kern_faden, k, CREATE_SUSPENDED, &k->id);
        if (!k->faden) { melde("HINWEIS Für LP %d ließ sich kein Faden starten.", k->lp); return 2; }
    }
    for (int i = 0; i < g_zahl; i++) ResumeThread(g_kerne[i].faden);
    u64 letzte_arbeit = 0, letzte_zeit = g_start, naechster = g_start + in_tsc(5);
    for (;;) {
        u64 vorher = jetzt();
        Sleep(500);
        u64 t = jetzt();
        int offen = 0;
        /* War der ganze Rechner im Standby, sind alle Zeiten alt. Dann hängt kein Kern. */
        double luecke = sekunden(vorher, t);
        if (luecke < 0 || luecke > 5) for (int i = 0; i < g_zahl; i++) g_kerne[i].schlag = t;
        for (int i = 0; i < g_zahl; i++) {
            Kern *k = &g_kerne[i];
            if (k->fertig == 2) { melde("HINWEIS Für LP %d fehlt der Arbeitsspeicher.", k->lp); return 2; }
            if (k->fertig) continue;
            offen++;
            /* Länger als 1 s schläft kein Kern, und jede Aufgabe dauert nur Mikrosekunden. */
            double still = sekunden(k->schlag, t);
            if (still > 20) fehler(k, "Der Kern meldet sich seit %.0f s nicht mehr (Muster %s, zuletzt %s-Aufgabe)", still, MUSTER[muster(t)], k->art ? k->art : "keine");
        }
        if (!offen) break;
        if (t >= naechster) { stand(&letzte_arbeit, &letzte_zeit); naechster = t + in_tsc(5); }
    }
    stand(&letzte_arbeit, &letzte_zeit);
    for (int i = 0; i < g_zahl; i++) {
        int tief, hoch;
        taktbereich(&g_kerne[i], 0, &tief, &hoch);
        melde("KERN LP %d aufwachen=%llu aufgaben=%llu takt=%d-%d", g_kerne[i].lp, (unsigned long long)g_kerne[i].aufwachen, (unsigned long long)g_kerne[i].aufgaben, tief, hoch);
    }
    melde("ENDE ohne Fehler");
    return 0;
}

int wmain(int argc, wchar_t **wargv)
{
    char **argv = (char **)calloc((size_t)argc + 1, sizeof(char *));
    for (int i = 0; i < argc; i++) {
        int n = WideCharToMultiByte(CP_UTF8, 0, wargv[i], -1, NULL, 0, NULL, NULL);
        argv[i] = (char *)malloc((size_t)n);
        WideCharToMultiByte(CP_UTF8, 0, wargv[i], -1, argv[i], n, NULL, NULL);
    }
    return lauf(argc, argv);
}
#endif
