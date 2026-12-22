/*
 * ZenStep RAM-Test
 * Ein Profil, ZenStep DDR5, aufgebaut auf anta777 Extreme und DDR5 Ryzen3D.
 * Ab 0.12 laufen die Schritte 1 bis 4 in zwei Abschnitten mit Zeilensprung (siehe zsr_kerne.h): Erst gemischt,
 * dabei springt etwa die Hälfte der Threads von Zeile zu Zeile, während die anderen am Stück lesen und schreiben
 * und den Datenbus voll halten sollen. Im letzten Drittel springen alle Threads.
 * In Schritt 7 erzeugen die Threads ihre Last ebenfalls gemischt.
 *
 * zsramtest --status <datei> [--zyklen N] [--minuten M] [--stopp 0|1] [--reserve-mb X]
 * Große Seiten (2 MB) braucht das Recht „Sperren von Seiten im Speicher“, sonst laufen normale Seiten (4 KB).
 * Nur zum Prüfen: [--mb X] [--threads N] [--test-fehler S] [--isa 256]
 *
 * Alle 0,5 s steht der Stand als JSON in <datei>. Liegt <datei>.stopp vor, hält der Test an.
 * Rückgabe: 0 bestanden, 1 Fehler gefunden, 2 abgebrochen, 3 Störung, 4 falscher Aufruf.
 *
 * Übersetzen mit MinGW-w64 (GCC 13):
 *   gcc -O2 -mavx512f -c zsr_k512.c
 *   gcc -O2 -mavx2 -c zsr_k256.c
 *   gcc -O2 -municode -c zsramtest.c
 *   gcc -municode -static -s zsramtest.o zsr_k512.o zsr_k256.o -o ZenStep-RAM-Test.exe
 */
#define _GNU_SOURCE
#define __USE_MINGW_ANSI_STDIO 1
#ifdef _WIN32
#  define _WIN32_WINNT 0x0A00
#  define WIN32_LEAN_AND_MEAN
#  include <windows.h>
#endif
#include "zsr_gemeinsam.h"
#include <stdio.h>
#include <stdlib.h>
#ifdef _WIN32
#  include <wchar.h>
typedef wchar_t zeichen;
#  define TX(s) L##s
#  define text_gleich(a, b) (wcscmp((a), (b)) == 0)
#  define text_zahl(s) wcstod((s), NULL)
#  define text_laenge wcslen
#else
#  include <pthread.h>
#  include <sched.h>
#  include <sys/mman.h>
#  include <time.h>
#  include <unistd.h>
typedef char zeichen;
#  define TX(s) s
#  define text_gleich(a, b) (strcmp((a), (b)) == 0)
#  define text_zahl(s) strtod((s), NULL)
#  define text_laenge strlen
#endif

#define VERSION "0.12"
#define MAX_THREADS 64
#define MB (1024ull * 1024ull)
#define PFAD 1024

enum { PH_ENDE, PH_VORBEREITUNG, PH_ZUFALL, PH_SPIEGEL, PH_BLOECKE, PH_BITMUSTER, PH_ZUGRIFFE, PH_ADRESSE, PH_REFRESH, PH_ZWISCHEN };
enum { GRUND_KEINER, GRUND_FEHLER, GRUND_ABBRUCH };

/* Abschnitte der Schritte 1 bis 4 */
enum { AB_KEINER, AB_GEMISCHT, AB_SPRUNG };

typedef struct Phase {
    int art, zyklus, schritt, zwischen, abschnitt, runde;
    uint64_t saat;
    double ende;
} Phase;

typedef struct ErsterFehler {
    double sekunden;
    int zyklus, schritt, zwischen, abschnitt, sprung, thread, cpu, kern, ccd, woerter, bits;
    uint64_t stelle, erwartet, gelesen;
} ErsterFehler;

/* Anteil der Zykluszeit je Schritt, Summe 1. */
static const double ANTEIL[7] = { 0.20, 0.20, 0.12, 0.14, 0.12, 0.06, 0.16 };
static const int ART[7] = { PH_ZUFALL, PH_SPIEGEL, PH_BLOECKE, PH_BITMUSTER, PH_ZUGRIFFE, PH_ADRESSE, PH_REFRESH };
/* Grundmuster für „Bitmuster mit vielen Wechseln“, je Wort verschieden rotiert. */
static const uint64_t BITMUSTER[8] = {
    0x5555555555555555ull, 0x3333333333333333ull, 0x0F0F0F0F0F0F0F0Full, 0x00FF00FF00FF00FFull,
    0x0000FFFF0000FFFFull, 0x00000000FFFFFFFFull, 0x0000000000000001ull, 0x7FFFFFFFFFFFFFFFull,
};
static const unsigned BLOCK_MB[5] = { 1, 4, 8, 16, 32 };
/* Durchgänge im Wechsel: am Stück auf und ab, dann mit Zeilensprung auf und ab. */
static const int FOLGE[4] = { F_AUF, F_AB, F_SPRUNG, F_SPRUNG | F_AB };
/* Anteil des gemischten Abschnitts an den Schritten 1 bis 4, der Rest läuft ganz mit Zeilensprung. */
#define ANTEIL_GEMISCHT (2.0 / 3.0)

atomic_int g_stopp;
static atomic_int g_grund;
static atomic_uint g_generation;
static atomic_int g_fertig;
static atomic_int g_erster_belegt;
static atomic_int g_erster_da;
static ErsterFehler g_erster;
static Phase g_phase;
static Arbeiter g_arbeiter[MAX_THREADS];
static const Kerne *g_kerne;
static int g_threads, g_ccds, g_anhalten = 1, g_avx512, g_grosse_seiten;
/* Warum es ohne große Seiten läuft: 1 Recht „Sperren von Seiten im Speicher“ fehlt, 2 kein zusammenhängender Speicher frei */
static int g_seiten_grund;
static double g_start, g_gesamt, g_test_fehler = -1, g_vorbereitung;
static uint64_t g_bytes_gesamt;
static unsigned g_takt;
/* Anzeige: aktueller Zyklus und Schritt mit seinem Zeitfenster */
static int g_zyklus, g_zyklen, g_schritt, g_zwischen, g_abschnitt;
static double g_fenster_beginn, g_fenster_ende;
static zeichen g_pfad_status[PFAD], g_pfad_neu[PFAD], g_pfad_stopp[PFAD];

/* ---------------------------------------------------------------- Plattform */

#ifdef _WIN32
static double g_frequenz;
static double jetzt(void)
{
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return (double)c.QuadPart / g_frequenz;
}
static void schlafen_ms(unsigned ms) { Sleep(ms); }
static unsigned long prozess_id(void) { return GetCurrentProcessId(); }

static int datei_da(const zeichen *pfad) { return GetFileAttributesW(pfad) != INVALID_FILE_ATTRIBUTES; }

static int datei_ersetzen(const char *text, size_t n, int versuche)
{
    HANDLE h = CreateFileW(g_pfad_neu, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    DWORD geschrieben = 0;
    BOOL ok = WriteFile(h, text, (DWORD)n, &geschrieben, NULL) && geschrieben == n;
    CloseHandle(h);
    if (!ok) return 0;
    for (int i = 0; i < versuche; i++) {
        if (MoveFileExW(g_pfad_neu, g_pfad_status, MOVEFILE_REPLACE_EXISTING)) return 1;
        Sleep(15);
    }
    return 0;
}

static void speicherstand(uint64_t *gesamt, uint64_t *frei)
{
    MEMORYSTATUSEX m;
    m.dwLength = sizeof m;
    GlobalMemoryStatusEx(&m);
    *gesamt = m.ullTotalPhys;
    *frei = m.ullAvailPhys;
}

/* Große Seiten brauchen das Recht „Sperren von Seiten im Speicher“. Ohne dieses Recht geht es mit normalen Seiten weiter. */
static int sperrrecht_holen(void)
{
    HANDLE token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &token)) return 0;
    TOKEN_PRIVILEGES tp;
    tp.PrivilegeCount = 1;
    tp.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
    int ok = 0;
    if (LookupPrivilegeValueW(NULL, L"SeLockMemoryPrivilege", &tp.Privileges[0].Luid)) {
        AdjustTokenPrivileges(token, FALSE, &tp, 0, NULL, NULL);
        ok = GetLastError() == ERROR_SUCCESS;
    }
    CloseHandle(token);
    return ok && GetLargePageMinimum() == 2 * MB;
}

static void *speicher_holen(size_t bytes, int gross)
{
    if (gross) return VirtualAlloc(NULL, bytes, MEM_RESERVE | MEM_COMMIT | MEM_LARGE_PAGES, PAGE_READWRITE);
    return VirtualAlloc(NULL, bytes, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
}
static void speicher_frei(void *p, size_t bytes) { (void)bytes; VirtualFree(p, 0, MEM_RELEASE); }

/* Testspeicher im Arbeitssatz halten, damit Windows ihn nicht auslagert. */
static void arbeitssatz_halten(uint64_t bytes)
{
    SetProcessWorkingSetSizeEx(GetCurrentProcess(), (SIZE_T)(bytes + 256 * MB), (SIZE_T)(bytes + 1024 * MB),
                               QUOTA_LIMITS_HARDWS_MIN_ENABLE | QUOTA_LIMITS_HARDWS_MAX_DISABLE);
}

typedef struct { ULONG Version, ControlMask, StateMask; } DrosselStand;
static void plattform_vorbereiten(void)
{
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    g_frequenz = (double)f.QuadPart;
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
    SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
    /* Energiesparende Drosselung (EcoQoS) für diesen Prozess abschalten */
    typedef BOOL (WINAPI *SetzeInfo)(HANDLE, int, LPVOID, DWORD);
    SetzeInfo setze = (SetzeInfo)(void *)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "SetProcessInformation");
    if (setze) {
        DrosselStand s = { 1, 1, 0 };
        setze(GetCurrentProcess(), 4, &s, sizeof s);
    }
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
}

static int cpus_lesen(int *liste)
{
    DWORD_PTR prozess = 0, system = 0;
    int n = 0;
    if (!GetProcessAffinityMask(GetCurrentProcess(), &prozess, &system) || !prozess) prozess = 1;
    for (int b = 0; b < 64 && n < MAX_THREADS; b++)
        if ((prozess >> b) & 1) liste[n++] = b;
    return n;
}

static int niedrigstes_bit(KAFFINITY m) { return m ? __builtin_ctzll((unsigned long long)m) : 64; }
static int masken_vergleich(const void *a, const void *b)
{
    return niedrigstes_bit(*(const KAFFINITY *)a) - niedrigstes_bit(*(const KAFFINITY *)b);
}

/* Kern und CCD je logischem Prozessor: Kerne aus RelationProcessorCore, CCDs aus den L3-Caches. */
static void topologie_lesen(int *kern, int *ccd)
{
    for (int i = 0; i < 64; i++) { kern[i] = i / 2; ccd[i] = 0; }
    DWORD laenge = 0;
    GetLogicalProcessorInformationEx(RelationAll, NULL, &laenge);
    if (!laenge) return;
    char *puffer = malloc(laenge);
    if (!puffer) return;
    KAFFINITY kerne[64], caches[16];
    int nk = 0, nc = 0;
    if (GetLogicalProcessorInformationEx(RelationAll, (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)puffer, &laenge)) {
        for (DWORD pos = 0; pos < laenge;) {
            PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX e = (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)(puffer + pos);
            if (!e->Size) break;
            if (e->Relationship == RelationProcessorCore && e->Processor.GroupMask[0].Group == 0 && nk < 64)
                kerne[nk++] = e->Processor.GroupMask[0].Mask;
            else if (e->Relationship == RelationCache && e->Cache.Level == 3 && e->Cache.GroupMask.Group == 0 && nc < 16)
                caches[nc++] = e->Cache.GroupMask.Mask;
            pos += e->Size;
        }
    }
    free(puffer);
    qsort(kerne, nk, sizeof kerne[0], masken_vergleich);
    qsort(caches, nc, sizeof caches[0], masken_vergleich);
    for (int k = 0; k < nk; k++)
        for (int b = 0; b < 64; b++) if ((kerne[k] >> b) & 1) kern[b] = k;
    for (int c = 0; c < nc; c++)
        for (int b = 0; b < 64; b++) if ((caches[c] >> b) & 1) ccd[b] = c;
}

static void arbeiter_lauf(Arbeiter *a);
static DWORD WINAPI arbeiter_start(LPVOID p) { arbeiter_lauf((Arbeiter *)p); return 0; }
static HANDLE g_handles[MAX_THREADS];
static int threads_starten(void)
{
    for (int i = 0; i < g_threads; i++) {
        g_handles[i] = CreateThread(NULL, 256 * 1024, arbeiter_start, &g_arbeiter[i], CREATE_SUSPENDED, NULL);
        if (!g_handles[i]) return i;
        SetThreadAffinityMask(g_handles[i], (DWORD_PTR)1 << g_arbeiter[i].cpu);
        ResumeThread(g_handles[i]);
    }
    return g_threads;
}
static void threads_warten(int n)
{
    for (int i = 0; i < n; i++) { WaitForSingleObject(g_handles[i], INFINITE); CloseHandle(g_handles[i]); }
}

#else /* Linux, nur zum Prüfen der Testkerne */

static double jetzt(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + ts.tv_nsec * 1e-9;
}
static void schlafen_ms(unsigned ms)
{
    struct timespec ts = { ms / 1000, (long)(ms % 1000) * 1000000L };
    nanosleep(&ts, NULL);
}
static unsigned long prozess_id(void) { return (unsigned long)getpid(); }
static int datei_da(const zeichen *pfad) { return access(pfad, F_OK) == 0; }

static int datei_ersetzen(const char *text, size_t n, int versuche)
{
    (void)versuche;
    FILE *f = fopen(g_pfad_neu, "wb");
    if (!f) return 0;
    int ok = fwrite(text, 1, n, f) == n;
    ok &= fclose(f) == 0;
    return ok && rename(g_pfad_neu, g_pfad_status) == 0;
}

static void speicherstand(uint64_t *gesamt, uint64_t *frei)
{
    *gesamt = *frei = 0;
    FILE *f = fopen("/proc/meminfo", "r");
    if (!f) return;
    char zeile[256];
    unsigned long long kb;
    while (fgets(zeile, sizeof zeile, f)) {
        if (sscanf(zeile, "MemTotal: %llu kB", &kb) == 1) *gesamt = kb * 1024;
        if (sscanf(zeile, "MemAvailable: %llu kB", &kb) == 1) *frei = kb * 1024;
    }
    fclose(f);
}

static int sperrrecht_holen(void) { return 0; }
static void *speicher_holen(size_t bytes, int gross)
{
    (void)gross;
    void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return NULL;
    madvise(p, bytes, MADV_HUGEPAGE);
    return p;
}
static void speicher_frei(void *p, size_t bytes) { munmap(p, bytes); }
static void arbeitssatz_halten(uint64_t bytes) { (void)bytes; }
static void plattform_vorbereiten(void) {}

static int cpus_lesen(int *liste)
{
    cpu_set_t s;
    int n = 0;
    if (sched_getaffinity(0, sizeof s, &s) != 0) { liste[0] = 0; return 1; }
    for (int b = 0; b < CPU_SETSIZE && n < MAX_THREADS; b++)
        if (CPU_ISSET(b, &s)) liste[n++] = b;
    return n;
}

static void topologie_lesen(int *kern, int *ccd)
{
    for (int i = 0; i < 64; i++) {
        kern[i] = i;
        ccd[i] = 0;
        char pfad[128];
        snprintf(pfad, sizeof pfad, "/sys/devices/system/cpu/cpu%d/cache/index3/id", i);
        FILE *f = fopen(pfad, "r");
        if (f) { if (fscanf(f, "%d", &ccd[i]) != 1) ccd[i] = 0; fclose(f); }
    }
}

static void arbeiter_lauf(Arbeiter *a);
static void *arbeiter_start(void *p) { arbeiter_lauf((Arbeiter *)p); return NULL; }
static pthread_t g_handles[MAX_THREADS];
static int threads_starten(void)
{
    for (int i = 0; i < g_threads; i++) {
        pthread_attr_t at;
        pthread_attr_init(&at);
        cpu_set_t s;
        CPU_ZERO(&s);
        CPU_SET(g_arbeiter[i].cpu, &s);
        pthread_attr_setaffinity_np(&at, sizeof s, &s);
        int rc = pthread_create(&g_handles[i], &at, arbeiter_start, &g_arbeiter[i]);
        pthread_attr_destroy(&at);
        if (rc) return i;
    }
    return g_threads;
}
static void threads_warten(int n)
{
    for (int i = 0; i < n; i++) pthread_join(g_handles[i], NULL);
}
#endif

/* ---------------------------------------------------------------- Fehler */

void fehler_melden(Arbeiter *a, size_t index, const uint64_t gelesen[8], const uint64_t erwartet[8])
{
    atomic_fetch_add_explicit(&a->fehler, 1, memory_order_relaxed);
    int frei = 0;
    if (atomic_compare_exchange_strong(&g_erster_belegt, &frei, 1)) {
        ErsterFehler *e = &g_erster;
        int w = 0;
        while (w < 7 && gelesen[w] == erwartet[w]) w++;
        e->woerter = e->bits = 0;
        for (int k = 0; k < 8; k++) {
            if (gelesen[k] != erwartet[k]) {
                e->woerter++;
                e->bits += __builtin_popcountll(gelesen[k] ^ erwartet[k]);
            }
        }
        e->sekunden = jetzt() - g_start;
        e->zyklus = g_phase.zyklus;
        e->schritt = g_phase.schritt;
        e->zwischen = g_phase.zwischen;
        e->abschnitt = g_phase.abschnitt;
        e->sprung = (a->folge & F_SPRUNG) != 0;
        e->thread = a->index;
        e->cpu = a->cpu;
        e->kern = a->kern;
        e->ccd = a->ccd;
        e->stelle = (a->erste + index) * 64 + (uint64_t)w * 8;
        e->erwartet = erwartet[w];
        e->gelesen = gelesen[w];
        atomic_store_explicit(&g_erster_da, 1, memory_order_release);
    }
    if (g_anhalten && !atomic_load_explicit(&g_stopp, memory_order_relaxed)) {
        int keiner = GRUND_KEINER;
        atomic_compare_exchange_strong(&g_grund, &keiner, GRUND_FEHLER);
        atomic_store(&g_stopp, 1);
    }
}

/* Nur zum Prüfen: kippt nach einer festen Zeit einzelne Bits im Testbereich, bis der Test sie findet. */
static void fehler_einbauen(void)
{
    static uint64_t r = 0x2545F4914F6CDD1Dull;
    static int naechster;
    Arbeiter *a = &g_arbeiter[naechster++ % g_threads];
    r ^= r << 13; r ^= r >> 7; r ^= r << 17;
    uint64_t *wort = (uint64_t *)&a->zeilen[r % a->anzahl];
    __atomic_fetch_xor(&wort[3], 1ull << 17, __ATOMIC_RELAXED);
}

/* ---------------------------------------------------------------- Arbeiter */

static int gestoppt(void) { return atomic_load_explicit(&g_stopp, memory_order_relaxed); }

/* Reihenfolge des Durchgangs p für diesen Thread. Gemischt: Die Threads sind gegeneinander versetzt, sodass immer etwa
   die Hälfte springt. Die anderen lesen und schreiben am Stück und füllen die Lücken auf dem Datenbus, die beim
   Öffnen und Schließen der Zeilen entstehen. Im Abschnitt mit Zeilensprung springen alle. */
static int folge_fuer(const Arbeiter *a, const Phase *ph, uint64_t p)
{
    if (ph->abschnitt == AB_SPRUNG) return F_SPRUNG | (int)(p & 1);
    return FOLGE[(p + (uint64_t)a->index) & 3];
}

static void refresh_runde(Arbeiter *a, const Phase *ph)
{
    const Kerne *k = g_kerne;
    /* Abwechselnd ruht eine Hälfte der Threads mit ihrem Bereich, die andere erzeugt Last. */
    int ruht = g_threads == 1 || ((a->index + ph->runde) & 1) == 0;
    if (ruht) {
        a->folge = F_AUF;
        k->fuellen(a, ph->saat);
        while (!gestoppt() && jetzt() < ph->ende) schlafen_ms(20);
        if (!gestoppt()) k->pruefen(a, ph->saat);
    } else {
        for (uint64_t p = 0; !gestoppt() && jetzt() < ph->ende; p++) {
            a->folge = folge_fuer(a, ph, p);
            k->zufall(a, ph->saat ^ (0xA0761D6478BD642Full + p), a->folge);
        }
    }
}

static void phase_laufen(Arbeiter *a, const Phase *ph)
{
    const Kerne *k = g_kerne;
    a->folge = F_AUF;
    switch (ph->art) {
    case PH_VORBEREITUNG: k->fuellen(a, ph->saat); return;
    case PH_ZWISCHEN: k->spiegel(a, ph->saat, F_AUF); return;
    case PH_REFRESH: refresh_runde(a, ph); return;
    }
    uint64_t p = 0;
    do {
        uint64_t s = ph->saat + p * 0xD1B54A32D192ED03ull;
        switch (ph->art) {
        case PH_ZUFALL: a->folge = folge_fuer(a, ph, p); k->zufall(a, s, a->folge); break;
        case PH_SPIEGEL: a->folge = folge_fuer(a, ph, p); k->spiegel(a, s, a->folge); break;
        /* Fünf Blockgrößen und vier Reihenfolgen: Nach 20 Durchgängen hatte jede Größe jede Reihenfolge. */
        case PH_BLOECKE: a->folge = folge_fuer(a, ph, p); k->bloecke(a, s, (size_t)BLOCK_MB[p % 5] * (MB / 64), a->folge); break;
        /* Je Grundmuster ein Durchgang. Mit p / 8 verschiebt sich die Reihenfolge von Runde zu Runde, sonst bekäme
           jedes der acht Grundmuster immer dieselbe. */
        case PH_BITMUSTER: a->folge = folge_fuer(a, ph, p + p / 8); k->bitmuster(a, BITMUSTER[p % 8], a->folge); break;
        case PH_ZUGRIFFE: k->zugriffe(a, s); break;
        case PH_ADRESSE: k->adresse(a, s); break;
        }
        p++;
    } while (!gestoppt() && jetzt() < ph->ende);
}

static void arbeiter_lauf(Arbeiter *a)
{
    unsigned bekannt = 0;
    for (;;) {
        unsigned neu;
        while ((neu = atomic_load_explicit(&g_generation, memory_order_acquire)) == bekannt) schlafen_ms(2);
        bekannt = neu;
        Phase ph = g_phase;
        if (ph.art == PH_ENDE) return;
        if (!gestoppt()) phase_laufen(a, &ph);
        atomic_fetch_add_explicit(&g_fertig, 1, memory_order_acq_rel);
    }
}

/* ---------------------------------------------------------------- Status */

static double g_mess_zeit[24];
static uint64_t g_mess_bytes[24];
static int g_mess_n, g_mess_pos;

static double durchsatz(double t, uint64_t bytes)
{
    g_mess_zeit[g_mess_pos] = t;
    g_mess_bytes[g_mess_pos] = bytes;
    g_mess_pos = (g_mess_pos + 1) % 24;
    if (g_mess_n < 24) g_mess_n++;
    int alt = (g_mess_pos - g_mess_n + 24) % 24;
    double dt = t - g_mess_zeit[alt];
    return dt >= 2 ? (double)(bytes - g_mess_bytes[alt]) / dt / 1e9 : 0;
}

static double g_letzter_durchsatz;

static int status_schreiben(const char *zustand, const char *meldung, int versuche)
{
    char b[4096];
    double t = jetzt();
    double sekunden = g_start > 0 ? t - g_start : 0;
    uint64_t fehler = 0, bytes = 0;
    for (int i = 0; i < g_threads; i++) {
        fehler += atomic_load_explicit(&g_arbeiter[i].fehler, memory_order_relaxed);
        bytes += atomic_load_explicit(&g_arbeiter[i].bytes, memory_order_relaxed);
    }
    if (g_start > 0 && !strcmp(zustand, "laeuft")) g_letzter_durchsatz = durchsatz(t, bytes);
    double anteil = 0;
    if (g_fenster_ende > g_fenster_beginn) {
        anteil = (t - g_fenster_beginn) / (g_fenster_ende - g_fenster_beginn);
        if (anteil < 0) anteil = 0;
        if (anteil > 1) anteil = 1;
    }
    int n = snprintf(b, sizeof b,
        "{\"version\":\"%s\",\"pid\":%lu,\"takt\":%u,\"zustand\":\"%s\",\"meldung\":%s%s%s,"
        "\"profil\":\"ZenStep DDR5\",\"zyklus\":%d,\"zyklen\":%d,\"schritt\":%d,\"schritte\":7,\"zwischen\":%s,\"abschnitt\":%d,"
        "\"schrittAnteil\":%.3f,\"sekunden\":%.1f,\"gesamtSekunden\":%.0f,\"vorbereitungSekunden\":%.1f,"
        "\"fehler\":%llu,\"durchsatzGBs\":%.1f,\"bewegtGB\":%.1f,\"mbImTest\":%llu,\"threads\":%d,\"ccds\":%d,"
        "\"grosseSeiten\":%s,\"seitenGrund\":%s,\"avx512\":%s,\"anhalten\":%s,\"ersterFehler\":",
        VERSION, prozess_id(), ++g_takt, zustand, meldung ? "\"" : "", meldung ? meldung : "null", meldung ? "\"" : "",
        g_zyklus, g_zyklen, g_schritt, g_zwischen ? "true" : "false", g_abschnitt, anteil, sekunden, g_gesamt, g_vorbereitung,
        (unsigned long long)fehler, g_letzter_durchsatz, (double)bytes / 1e9, (unsigned long long)(g_bytes_gesamt / MB), g_threads, g_ccds,
        g_grosse_seiten ? "true" : "false", g_seiten_grund == 1 ? "\"recht\"" : g_seiten_grund == 2 ? "\"speicher\"" : "null",
        g_avx512 ? "true" : "false", g_anhalten ? "true" : "false");
    if (atomic_load_explicit(&g_erster_da, memory_order_acquire)) {
        const ErsterFehler *e = &g_erster;
        n += snprintf(b + n, sizeof b - n,
            "{\"sekunden\":%.1f,\"zyklus\":%d,\"schritt\":%d,\"zwischen\":%s,\"abschnitt\":%d,\"sprung\":%s,"
            "\"thread\":%d,\"cpu\":%d,\"kern\":%d,\"ccd\":%d,"
            "\"stelle\":%llu,\"erwartet\":\"%016llX\",\"gelesen\":\"%016llX\",\"woerter\":%d,\"bits\":%d}}",
            e->sekunden, e->zyklus, e->schritt, e->zwischen ? "true" : "false", e->abschnitt, e->sprung ? "true" : "false",
            e->thread, e->cpu, e->kern, e->ccd,
            (unsigned long long)e->stelle, (unsigned long long)e->erwartet, (unsigned long long)e->gelesen,
            e->woerter, e->bits);
    } else {
        n += snprintf(b + n, sizeof b - n, "null}");
    }
    return datei_ersetzen(b, (size_t)n, versuche);
}

/* ---------------------------------------------------------------- Ablauf */

static double g_letzte_ausgabe, g_letzte_stoppdatei, g_letzter_einbau;

static void bedienen(void)
{
    double t = jetzt();
    if (t - g_letzte_stoppdatei >= 0.25) {
        g_letzte_stoppdatei = t;
        if (!gestoppt() && datei_da(g_pfad_stopp)) {
            int keiner = GRUND_KEINER;
            atomic_compare_exchange_strong(&g_grund, &keiner, GRUND_ABBRUCH);
            atomic_store(&g_stopp, 1);
        }
    }
    if (g_test_fehler >= 0 && g_start > 0 && t - g_start >= g_test_fehler && !atomic_load(&g_erster_belegt)
        && t - g_letzter_einbau >= 0.05) {
        g_letzter_einbau = t;
        fehler_einbauen();
    }
    if (t - g_letzte_ausgabe >= 0.5) {
        g_letzte_ausgabe = t;
        status_schreiben(g_start > 0 ? "laeuft" : "vorbereitung", NULL, 3);
    }
}

/* Gibt die Phase an alle Threads und wartet, bis jeder sie beendet hat. */
static void phase_alle(int art, int runde, double ende)
{
    static uint64_t saat = 0x6A09E667F3BCC909ull;
    saat = saat * 6364136223846793005ull + 1442695040888963407ull;
    g_phase.art = art;
    g_phase.zyklus = g_zyklus;
    g_phase.schritt = g_schritt;
    g_phase.zwischen = g_zwischen;
    g_phase.abschnitt = g_abschnitt;
    g_phase.runde = runde;
    g_phase.saat = saat;
    g_phase.ende = ende;
    atomic_store_explicit(&g_fertig, 0, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_generation, 1, memory_order_release);
    while (atomic_load_explicit(&g_fertig, memory_order_acquire) < g_threads) {
        schlafen_ms(20);
        bedienen();
    }
}

static void schritt_laufen(int zyklus, int schritt, double beginn, double ende)
{
    g_zyklus = zyklus;
    g_schritt = schritt;
    g_fenster_beginn = beginn;
    g_fenster_ende = ende;
    /* Zwischen den Schritten kurz die Spiegelkopie, wie im Profil DDR5 Ryzen3D von anta777.
       Vor Schritt 2 und 3 entfällt sie, weil Schritt 2 selbst die Spiegelkopie ist. */
    if (schritt >= 4 || (schritt == 1 && zyklus > 1)) {
        g_zwischen = 1;
        phase_alle(PH_ZWISCHEN, 0, 0);
        g_zwischen = 0;
        if (gestoppt()) return;
    }
    const int art = ART[schritt - 1];
    if (art == PH_ZUFALL || art == PH_SPIEGEL || art == PH_BLOECKE || art == PH_BITMUSTER) {
        /* Zwei Abschnitte: erst gemischt, im letzten Drittel springen alle Threads. */
        double t = jetzt();
        g_abschnitt = AB_GEMISCHT;
        phase_alle(art, 0, t + (ende - t) * ANTEIL_GEMISCHT);
        if (!gestoppt()) {
            g_abschnitt = AB_SPRUNG;
            phase_alle(art, 0, ende);
        }
        g_abschnitt = AB_KEINER;
        return;
    }
    if (art != PH_REFRESH) {
        phase_alle(art, 0, ende);
        return;
    }
    /* Refresh unter Last: Ruhezeit je Runde, mindestens zwei Runden, damit jeder Bereich einmal ruht. */
    double rest = ende - jetzt();
    double ruhe = rest / 4;
    if (ruhe > 90) ruhe = 90;
    if (ruhe < 15) ruhe = rest / 2 > 2 ? rest / 2 : 2;
    for (int runde = 0; !gestoppt(); runde++) {
        double t = jetzt();
        if (runde >= 2 && t + ruhe > ende + 1) break;
        phase_alle(PH_REFRESH, runde, t + ruhe);
    }
}

static void bereiche_freigeben(void)
{
    for (int i = 0; i < g_threads; i++) {
        if (g_arbeiter[i].zeilen) speicher_frei(g_arbeiter[i].zeilen, g_arbeiter[i].anzahl * 64);
        g_arbeiter[i].zeilen = NULL;
    }
}

/* Teilt den Testbereich gleichmäßig auf die Threads auf, je Thread ein Vielfaches von 2 MB. */
static int bereiche_anlegen(uint64_t bytes, int gross)
{
    uint64_t je = bytes / (uint64_t)g_threads / (2 * MB) * (2 * MB);
    if (je < 2 * MB) return 0;
    for (int i = 0; i < g_threads; i++) {
        g_arbeiter[i].zeilen = speicher_holen((size_t)je, gross);
        if (!g_arbeiter[i].zeilen) { bereiche_freigeben(); return 0; }
        g_arbeiter[i].anzahl = (size_t)(je / 64);
        g_arbeiter[i].erste = (uint64_t)i * (je / 64);
    }
    g_bytes_gesamt = je * (uint64_t)g_threads;
    return 1;
}

#ifdef _WIN32
int wmain(int argc, wchar_t **argv)
#else
int main(int argc, char **argv)
#endif
{
    const zeichen *status = NULL;
    double zyklen = 3, minuten = 30, reserve_mb = -1, mb = -1, threads = -1, anhalten = 1, isa = 512;
    if ((argc - 1) % 2) return 4;
    for (int i = 1; i < argc; i += 2) {
        const zeichen *o = argv[i], *w = argv[i + 1];
        if (text_gleich(o, TX("--status"))) status = w;
        else if (text_gleich(o, TX("--zyklen"))) zyklen = text_zahl(w);
        else if (text_gleich(o, TX("--minuten"))) minuten = text_zahl(w);
        else if (text_gleich(o, TX("--stopp"))) anhalten = text_zahl(w);
        else if (text_gleich(o, TX("--reserve-mb"))) reserve_mb = text_zahl(w);
        else if (text_gleich(o, TX("--mb"))) mb = text_zahl(w);
        else if (text_gleich(o, TX("--threads"))) threads = text_zahl(w);
        else if (text_gleich(o, TX("--test-fehler"))) g_test_fehler = text_zahl(w);
        else if (text_gleich(o, TX("--isa"))) isa = text_zahl(w);
        else return 4;
    }
    if (!status || text_laenge(status) + 8 >= PFAD || zyklen < 1 || zyklen > 99 || minuten < 0.05 || minuten > 1440) return 4;
    size_t l = text_laenge(status);
    memcpy(g_pfad_status, status, (l + 1) * sizeof(zeichen));
    memcpy(g_pfad_neu, status, l * sizeof(zeichen));
    memcpy(g_pfad_neu + l, TX(".neu"), 5 * sizeof(zeichen));
    memcpy(g_pfad_stopp, status, l * sizeof(zeichen));
    memcpy(g_pfad_stopp + l, TX(".stopp"), 7 * sizeof(zeichen));

    plattform_vorbereiten();
    g_zyklen = (int)zyklen;
    g_anhalten = anhalten != 0;
    g_gesamt = g_zyklen * minuten * 60;

    int cpus[MAX_THREADS], kern[64], ccd[64];
    int n = cpus_lesen(cpus);
    if (threads >= 1 && threads < n) n = (int)threads;
    g_threads = n;
    topologie_lesen(kern, ccd);
    int gesehen[64] = { 0 };
    for (int i = 0; i < n; i++) {
        Arbeiter *a = &g_arbeiter[i];
        a->index = i;
        a->cpu = cpus[i];
        a->kern = kern[cpus[i]];
        a->ccd = ccd[cpus[i]];
        a->zufall = 0x9E3779B97F4A7C15ull * (uint64_t)(i + 1) | 1;
        if (a->ccd >= 0 && a->ccd < 64 && !gesehen[a->ccd]) { gesehen[a->ccd] = 1; g_ccds++; }
    }
    status_schreiben("vorbereitung", NULL, 20);

    __builtin_cpu_init();
    g_avx512 = isa == 512 && __builtin_cpu_supports("avx512f");
    if (g_avx512) g_kerne = &kerne512;
    else if (__builtin_cpu_supports("avx2")) g_kerne = &kerne256;
    else {
        status_schreiben("stoerung", "Der Prozessor unterst\\u00fctzt weder AVX-512 noch AVX2.", 50);
        return 3;
    }

    uint64_t gesamt, frei;
    speicherstand(&gesamt, &frei);
    /* Windows behält 10 %, mindestens 4 GB: Sonst lagert es während des Tests eigene Daten aus oder komprimiert sie,
       und die wandern dann ständig durch den belasteten Speicher. */
    uint64_t reserve = reserve_mb >= 0 ? (uint64_t)reserve_mb * MB : gesamt / 10;
    if (reserve_mb < 0 && reserve < 4096 * MB) reserve = 4096 * MB;
    uint64_t bytes = mb > 0 ? (uint64_t)mb * MB : (frei > reserve ? frei - reserve : 0);
    int ok = 0;
    /* Große Seiten (2 MB): Die Seitentabellen des Testbereichs passen dann in den Cache. Mit 4-KB-Seiten liest die CPU
       ständig Tabelleneinträge aus dem RAM; ist so ein Eintrag verfälscht, schreibt der Test an eine fremde Stelle, etwa in
       den Speicher von Windows, und das System stürzt ab, statt dass der Test den Fehler meldet. Bis 81 % der Größe lohnt
       der Versuch, danach geht es mit normalen Seiten weiter. */
    if (sperrrecht_holen()) {
        uint64_t b = bytes;
        for (int versuch = 0; versuch < 3 && !ok && b >= (uint64_t)g_threads * 2 * MB; versuch++) {
            if (bereiche_anlegen(b, 1)) { ok = 1; g_grosse_seiten = 1; }
            else b = b / 10 * 9;
        }
        if (!ok) g_seiten_grund = 2;
    } else {
        g_seiten_grund = 1;
    }
    for (int versuch = 0; versuch < 6 && !ok && bytes >= (uint64_t)g_threads * 2 * MB; versuch++) {
        ok = bereiche_anlegen(bytes, 0);
        if (!ok) bytes = bytes / 10 * 9;
    }
    if (!ok) {
        char m[256];
        snprintf(m, sizeof m, "Zu wenig freier Arbeitsspeicher f\\u00fcr den Test (%llu MB frei).",
                 (unsigned long long)(frei / MB));
        status_schreiben("stoerung", m, 50);
        return 3;
    }
    if (!g_grosse_seiten) arbeitssatz_halten(g_bytes_gesamt);

    int gestartet = threads_starten();
    if (gestartet < g_threads) {
        atomic_store(&g_stopp, 1);
        g_phase.art = PH_ENDE;
        atomic_fetch_add_explicit(&g_generation, 1, memory_order_release);
        threads_warten(gestartet);
        status_schreiben("stoerung", "Die Test-Threads konnten nicht gestartet werden.", 50);
        return 3;
    }

    /* Vorbereitung: jeder Thread beschreibt seinen Bereich einmal, damit alle Seiten im Speicher liegen. */
    double t0 = jetzt();
    phase_alle(PH_VORBEREITUNG, 0, 0);
    g_vorbereitung = jetzt() - t0;

    g_start = jetzt();
    double dauer = minuten * 60;
    for (int z = 1; z <= g_zyklen && !gestoppt(); z++) {
        double kum = 0;
        for (int s = 1; s <= 7 && !gestoppt(); s++) {
            double beginn = g_start + ((z - 1) + kum) * dauer;
            kum += ANTEIL[s - 1];
            schritt_laufen(z, s, beginn, g_start + ((z - 1) + kum) * dauer);
        }
    }

    g_phase.art = PH_ENDE;
    atomic_fetch_add_explicit(&g_generation, 1, memory_order_release);
    threads_warten(g_threads);

    uint64_t fehler = 0;
    for (int i = 0; i < g_threads; i++) fehler += atomic_load(&g_arbeiter[i].fehler);
    int rc;
    const char *zustand;
    if (fehler) { zustand = "fehler"; rc = 1; }
    else if (atomic_load(&g_grund) == GRUND_ABBRUCH) { zustand = "abgebrochen"; rc = 2; }
    else { zustand = "bestanden"; rc = 0; }
    status_schreiben(zustand, NULL, 60);
    bereiche_freigeben();
    return rc;
}
