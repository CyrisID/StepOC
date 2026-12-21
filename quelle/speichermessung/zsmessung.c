/*
 * ZenStep Speichermessung
 * Misst Latenz und Bandbreite des Arbeitsspeichers, damit sich BIOS-Einstellungen vergleichen lassen,
 * bei Intel Core Ultra 200S etwa der NGU- und der D2D-Takt. Die Messung ändert keine Einstellungen.
 *
 * zsmessung --status <datei> [--latenz-cpu N]
 * Nur zum Prüfen: [--mb-kette X] [--mb-strom X] [--threads N]
 *
 * Nach der Vorbereitung (Speicher anlegen, Zeigerkette bauen) folgen vier Schritte:
 *   1 Latenz             ein Thread folgt einer zufälligen Zeigerkette, die übrigen ruhen
 *   2 Latenz unter Last  derselbe Thread, während alle übrigen Threads lesen
 *   3 Lesen              alle Threads lesen ihren Bereich
 *   4 Kopieren           alle Threads kopieren innerhalb ihres Bereichs
 * Jede Messung läuft mehrmals, gemeldet wird der Median. Die Kette ist bei jedem Aufruf dieselbe und liegt
 * auf normalen 4-KB-Seiten, damit jede Messung unter denselben Bedingungen läuft.
 *
 * Alle 0,5 s steht der Stand als JSON in <datei>. Liegt <datei>.stopp vor, hält die Messung an.
 * Rückgabe: 0 fertig, 2 abgebrochen, 3 Störung, 4 falscher Aufruf.
 *
 * Übersetzen mit MinGW-w64 (GCC 13):
 *   gcc -O2 -fno-tree-loop-distribute-patterns -municode -static -s zsmessung.c -o ZenStep-Speichermessung.exe
 */
#define _GNU_SOURCE
#define __USE_MINGW_ANSI_STDIO 1
#ifdef _WIN32
#  define _WIN32_WINNT 0x0A00
#  define WIN32_LEAN_AND_MEAN
#  include <windows.h>
#  include <wchar.h>
#endif
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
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
#define FELD 128                 /* ein Kettenglied je 128-Byte-Paar von Cachezeilen */
#define FENSTER (4 * MB)         /* die Kette läuft fensterweise durch den Speicher, so bleiben die Seitentabellen-Zugriffe gering */
#define BLOCK (256 * 1024)       /* Lese- und Kopierblock, danach werden Zeit und Stopp geprüft */
#define RUNDEN_LATENZ 9
#define RUNDE_LATENZ 0.2
#define RUNDEN_BAND 5
#define RUNDE_BAND 0.6

enum { PH_ENDE, PH_BEREIT, PH_LATENZ, PH_LAST, PH_LESEN, PH_KOPIEREN };

typedef struct Arbeiter {
    int index, cpu;
    uint64_t *bereich;           /* eigener Bereich für Lesen und Kopieren */
    size_t bytes;                /* Größe des Bereichs, ein Vielfaches von 2 x BLOCK */
    _Atomic uint64_t bewegt;     /* in der laufenden Phase gelesene oder kopierte Bytes */
    double schluss;              /* Zeitpunkt, an dem der Thread die Phase beendet hat */
    uint64_t summe;              /* Prüfsumme, damit der Compiler das Lesen nicht streicht */
} __attribute__((aligned(128))) Arbeiter;

static atomic_int g_stopp;
static atomic_uint g_generation;
static atomic_int g_fertig;
static atomic_int g_last_aus;    /* der messende Thread ist fertig, die lesenden hören auf */
static struct { int art; double ende; } g_phase;
static Arbeiter g_arbeiter[MAX_THREADS];
static int g_threads, g_messer = -1, g_abgebrochen;
static char *g_kette;
static void **g_kette_pos;
static void *volatile g_senke;
static uint64_t g_kette_bytes, g_strom_bytes;
static double g_start, g_schritt_beginn, g_schritt_dauer;
static int g_schritt;            /* 0 Vorbereitung, dann 1 bis 4 */
static unsigned g_takt;
static double g_latenz = -1, g_latenz_spanne = -1, g_last = -1, g_last_spanne = -1, g_last_gbs = -1;
static double g_lesen = -1, g_kopieren = -1;
static double g_runden_latenz[RUNDEN_LATENZ], g_runden_last[RUNDEN_LATENZ];
static int g_n_latenz, g_n_last;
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

static uint64_t speicher_frei_gesamt(void)
{
    MEMORYSTATUSEX m;
    m.dwLength = sizeof m;
    GlobalMemoryStatusEx(&m);
    return m.ullAvailPhys;
}

static void *speicher_holen(uint64_t bytes) { return VirtualAlloc(NULL, (SIZE_T)bytes, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE); }
static void speicher_frei(void *p, uint64_t bytes) { (void)bytes; if (p) VirtualFree(p, 0, MEM_RELEASE); }

/* Messspeicher im Arbeitssatz halten, damit Windows ihn während der Messung nicht auslagert. */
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

/* Effizienzklasse je logischem Prozessor; bei Intel Core Ultra haben die P-Kerne die höhere Klasse. */
static void klassen_lesen(int *klasse)
{
    for (int i = 0; i < 64; i++) klasse[i] = 0;
    DWORD laenge = 0;
    GetLogicalProcessorInformationEx(RelationProcessorCore, NULL, &laenge);
    if (!laenge) return;
    char *puffer = malloc(laenge);
    if (!puffer) return;
    if (GetLogicalProcessorInformationEx(RelationProcessorCore, (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)puffer, &laenge)) {
        for (DWORD pos = 0; pos < laenge;) {
            PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX e = (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)(puffer + pos);
            if (!e->Size) break;
            if (e->Relationship == RelationProcessorCore && e->Processor.GroupMask[0].Group == 0) {
                /* EfficiencyClass steht direkt hinter Flags; ältere Header kennen das Feld noch nicht. */
                int k = ((const BYTE *)e)[9];
                KAFFINITY m = e->Processor.GroupMask[0].Mask;
                for (int b = 0; b < 64; b++) if ((m >> b) & 1) klasse[b] = k;
            }
            pos += e->Size;
        }
    }
    free(puffer);
}

/* Der steuernde Thread meidet den messenden Prozessor. */
static void steuerung_binden(int ausser)
{
    DWORD_PTR maske = 0;
    for (int i = 0; i < g_threads; i++) if (g_arbeiter[i].cpu != ausser) maske |= (DWORD_PTR)1 << g_arbeiter[i].cpu;
    if (maske) SetThreadAffinityMask(GetCurrentThread(), maske);
}

static SRWLOCK g_sperre = SRWLOCK_INIT;
static CONDITION_VARIABLE g_signal = CONDITION_VARIABLE_INIT;
static unsigned generation_abwarten(unsigned bekannt)
{
    unsigned neu;
    AcquireSRWLockExclusive(&g_sperre);
    while ((neu = atomic_load(&g_generation)) == bekannt) SleepConditionVariableSRW(&g_signal, &g_sperre, 100, 0);
    ReleaseSRWLockExclusive(&g_sperre);
    return neu;
}
static void generation_weiter(void)
{
    AcquireSRWLockExclusive(&g_sperre);
    atomic_fetch_add(&g_generation, 1);
    ReleaseSRWLockExclusive(&g_sperre);
    WakeAllConditionVariable(&g_signal);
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
        SetThreadPriority(g_handles[i], i == g_messer ? THREAD_PRIORITY_HIGHEST : THREAD_PRIORITY_ABOVE_NORMAL);
        ResumeThread(g_handles[i]);
    }
    return g_threads;
}
static void threads_warten(int n)
{
    for (int i = 0; i < n; i++) { WaitForSingleObject(g_handles[i], INFINITE); CloseHandle(g_handles[i]); }
}

#else /* Linux, nur zum Prüfen */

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

static uint64_t speicher_frei_gesamt(void)
{
    uint64_t frei = 0;
    FILE *f = fopen("/proc/meminfo", "r");
    if (!f) return 0;
    char zeile[256];
    unsigned long long kb;
    while (fgets(zeile, sizeof zeile, f))
        if (sscanf(zeile, "MemAvailable: %llu kB", &kb) == 1) frei = kb * 1024;
    fclose(f);
    return frei;
}

static void *speicher_holen(uint64_t bytes)
{
    void *p = mmap(NULL, (size_t)bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return NULL;
    madvise(p, (size_t)bytes, MADV_NOHUGEPAGE);
    return p;
}
static void speicher_frei(void *p, uint64_t bytes) { if (p) munmap(p, (size_t)bytes); }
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

static void klassen_lesen(int *klasse) { for (int i = 0; i < 64; i++) klasse[i] = 0; }

static void steuerung_binden(int ausser)
{
    cpu_set_t s;
    CPU_ZERO(&s);
    int n = 0;
    for (int i = 0; i < g_threads; i++) if (g_arbeiter[i].cpu != ausser) { CPU_SET(g_arbeiter[i].cpu, &s); n++; }
    if (n) sched_setaffinity(0, sizeof s, &s);
}

static pthread_mutex_t g_sperre = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_signal = PTHREAD_COND_INITIALIZER;
static unsigned generation_abwarten(unsigned bekannt)
{
    unsigned neu;
    pthread_mutex_lock(&g_sperre);
    while ((neu = atomic_load(&g_generation)) == bekannt) pthread_cond_wait(&g_signal, &g_sperre);
    pthread_mutex_unlock(&g_sperre);
    return neu;
}
static void generation_weiter(void)
{
    pthread_mutex_lock(&g_sperre);
    atomic_fetch_add(&g_generation, 1);
    pthread_cond_broadcast(&g_signal);
    pthread_mutex_unlock(&g_sperre);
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

static int gestoppt(void) { return atomic_load_explicit(&g_stopp, memory_order_relaxed); }

/* ---------------------------------------------------------------- Zeigerkette */

static uint64_t zufall(uint64_t *z)
{
    uint64_t x = *z;
    x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
    *z = x;
    return x * 0x2545F4914F6CDD1Dull;
}

static void mischen(uint32_t *feld, size_t n, uint64_t *z)
{
    for (size_t i = n - 1; i > 0; i--) {
        size_t j = (size_t)(zufall(z) % (i + 1));
        uint32_t t = feld[i]; feld[i] = feld[j]; feld[j] = t;
    }
}

/* Jedes Glied zeigt auf das nächste. Die Fenster kommen in zufälliger Folge, innerhalb eines Fensters die
   Glieder ebenfalls. Jedes Glied wird je Umlauf einmal besucht; zwischen zwei Besuchen liegt der ganze
   Speicherbereich, also kommt jeder Zugriff aus dem DRAM. Fester Startwert: jede Messung folgt derselben Kette. */
static int kette_bauen(void)
{
    size_t glieder = (size_t)(g_kette_bytes / FELD), je_fenster = FENSTER / FELD, fenster = glieder / je_fenster;
    uint32_t *reihe = malloc(glieder * sizeof *reihe), *folge = malloc(fenster * sizeof *folge);
    if (!reihe || !folge) { free(reihe); free(folge); return 0; }
    uint64_t z = 0x9E3779B97F4A7C15ull;
    for (size_t f = 0; f < fenster; f++) folge[f] = (uint32_t)f;
    mischen(folge, fenster, &z);
    for (size_t f = 0, k = 0; f < fenster; f++, k += je_fenster) {
        uint32_t basis = folge[f] * (uint32_t)je_fenster;
        for (size_t s = 0; s < je_fenster; s++) reihe[k + s] = basis + (uint32_t)s;
        mischen(reihe + k, je_fenster, &z);
    }
    for (size_t i = 0; i < glieder; i++) {
        void **glied = (void **)(g_kette + (size_t)reihe[i] * FELD);
        *glied = g_kette + (size_t)reihe[(i + 1) % glieder] * FELD;
    }
    g_kette_pos = (void **)(g_kette + (size_t)reihe[0] * FELD);
    free(reihe);
    free(folge);
    return 1;
}

#define GLIED(p) p = (void **)*p
#define GLIEDER8(p) GLIED(p); GLIED(p); GLIED(p); GLIED(p); GLIED(p); GLIED(p); GLIED(p); GLIED(p)

/* Folgt der Kette etwa 'dauer' Sekunden lang und liefert die Nanosekunden je Zugriff. */
static double kette_messen(double dauer)
{
    void **p = g_kette_pos;
    uint64_t n = 0;
    double t0 = jetzt(), t;
    do {
        for (int i = 0; i < 2048; i++) { GLIEDER8(p); GLIEDER8(p); GLIEDER8(p); GLIEDER8(p); }
        n += 2048 * 32;
        t = jetzt();
    } while (t - t0 < dauer && !gestoppt());
    g_kette_pos = p;
    g_senke = p;
    return (t - t0) * 1e9 / (double)n;
}

/* ---------------------------------------------------------------- Lesen und Kopieren */

static uint64_t lesen(const uint64_t *p, size_t woerter)
{
    uint64_t a = 0, b = 0, c = 0, d = 0, e = 0, f = 0, g = 0, h = 0;
    for (size_t i = 0; i < woerter; i += 8) {
        a += p[i]; b += p[i + 1]; c += p[i + 2]; d += p[i + 3];
        e += p[i + 4]; f += p[i + 5]; g += p[i + 6]; h += p[i + 7];
    }
    return a ^ b ^ c ^ d ^ e ^ f ^ g ^ h;
}

static void kopieren(uint64_t *ziel, const uint64_t *quelle, size_t woerter)
{
    for (size_t i = 0; i < woerter; i += 8) {
        ziel[i] = quelle[i]; ziel[i + 1] = quelle[i + 1]; ziel[i + 2] = quelle[i + 2]; ziel[i + 3] = quelle[i + 3];
        ziel[i + 4] = quelle[i + 4]; ziel[i + 5] = quelle[i + 5]; ziel[i + 6] = quelle[i + 6]; ziel[i + 7] = quelle[i + 7];
    }
}

static void bereich_fuellen(Arbeiter *a)
{
    size_t woerter = a->bytes / 8;
    for (size_t i = 0; i < woerter; i++) a->bereich[i] = (uint64_t)i * 0x9E3779B97F4A7C15ull ^ (uint64_t)a->index;
}

/* Liest den eigenen Bereich blockweise im Kreis, bis die Zeit um ist oder (unter Last) der Messer fertig ist. */
static void strom_lesen(Arbeiter *a, double ende, int bis_messer_fertig)
{
    const size_t woerter = BLOCK / 8, bloecke = a->bytes / BLOCK;
    size_t i = 0;
    uint64_t s = 0;
    while (!gestoppt()) {
        s += lesen(a->bereich + i * woerter, woerter);
        atomic_fetch_add_explicit(&a->bewegt, BLOCK, memory_order_relaxed);
        if (++i == bloecke) i = 0;
        if (bis_messer_fertig && atomic_load_explicit(&g_last_aus, memory_order_relaxed)) break;
        if (jetzt() >= ende) break;
    }
    a->summe += s;
}

/* Kopiert die erste Hälfte des Bereichs blockweise in die zweite, bis die Zeit um ist. */
static void strom_kopieren(Arbeiter *a, double ende)
{
    const size_t woerter = BLOCK / 8, bloecke = a->bytes / 2 / BLOCK;
    uint64_t *quelle = a->bereich, *ziel = a->bereich + a->bytes / 2 / 8;
    size_t i = 0;
    while (!gestoppt()) {
        kopieren(ziel + i * woerter, quelle + i * woerter, woerter);
        atomic_fetch_add_explicit(&a->bewegt, BLOCK, memory_order_relaxed);
        if (++i == bloecke) i = 0;
        if (jetzt() >= ende) break;
    }
}

/* ---------------------------------------------------------------- Phasen */

static void latenz_messen(void)
{
    kette_messen(0.25);
    for (int r = 0; r < RUNDEN_LATENZ && !gestoppt(); r++) {
        g_runden_latenz[r] = kette_messen(RUNDE_LATENZ);
        g_n_latenz = r + 1;
    }
}

static void last_messen(void)
{
    kette_messen(0.4);   /* die lesenden Threads kommen in dieser Zeit auf volle Last */
    for (int r = 0; r < RUNDEN_LATENZ && !gestoppt(); r++) {
        g_runden_last[r] = kette_messen(RUNDE_LATENZ);
        g_n_last = r + 1;
    }
    atomic_store(&g_last_aus, 1);
}

static void phase_laufen(Arbeiter *a, int art, double ende)
{
    int messer = a->index == g_messer;
    switch (art) {
    case PH_BEREIT: bereich_fuellen(a); break;
    case PH_LATENZ: if (messer) latenz_messen(); break;
    case PH_LAST: if (messer) last_messen(); else strom_lesen(a, ende, 1); break;
    case PH_LESEN: strom_lesen(a, ende, 0); break;
    case PH_KOPIEREN: strom_kopieren(a, ende); break;
    }
    a->schluss = jetzt();
}

static void arbeiter_lauf(Arbeiter *a)
{
    unsigned bekannt = 0;
    for (;;) {
        bekannt = generation_abwarten(bekannt);
        int art = g_phase.art;
        double ende = g_phase.ende;
        if (art == PH_ENDE) return;
        if (!gestoppt()) phase_laufen(a, art, ende);
        atomic_fetch_add_explicit(&g_fertig, 1, memory_order_acq_rel);
    }
}

/* ---------------------------------------------------------------- Status */

static int zahl(char *b, size_t n, const char *name, double wert, int stellen)
{
    if (wert < 0) return snprintf(b, n, ",\"%s\":null", name);
    return snprintf(b, n, ",\"%s\":%.*f", name, stellen, wert);
}

static int status_schreiben(const char *zustand, const char *meldung, int versuche)
{
    char b[2048];
    double t = jetzt();
    double anteil = 0;
    if (g_schritt >= 1 && g_schritt_dauer > 0) {
        anteil = (t - g_schritt_beginn) / g_schritt_dauer;
        if (anteil < 0) anteil = 0;
        if (anteil > 0.99) anteil = 0.99;
    }
    if (!strcmp(zustand, "fertig")) anteil = 1;
    int n = snprintf(b, sizeof b,
        "{\"version\":\"%s\",\"pid\":%lu,\"takt\":%u,\"zustand\":\"%s\",\"meldung\":%s%s%s,"
        "\"schritt\":%d,\"schritte\":4,\"anteil\":%.3f,\"sekunden\":%.1f,\"threads\":%d,\"latenzCpu\":%d,"
        "\"mbKette\":%llu,\"mbStrom\":%llu",
        VERSION, prozess_id(), ++g_takt, zustand, meldung ? "\"" : "", meldung ? meldung : "null", meldung ? "\"" : "",
        g_schritt, anteil, g_start > 0 ? t - g_start : 0.0, g_threads, g_messer >= 0 ? g_arbeiter[g_messer].cpu : -1,
        (unsigned long long)(g_kette_bytes / MB), (unsigned long long)(g_strom_bytes / MB));
    n += zahl(b + n, sizeof b - n, "latenzNs", g_latenz, 2);
    n += zahl(b + n, sizeof b - n, "latenzSpanneNs", g_latenz_spanne, 2);
    n += zahl(b + n, sizeof b - n, "latenzLastNs", g_last, 2);
    n += zahl(b + n, sizeof b - n, "latenzLastSpanneNs", g_last_spanne, 2);
    n += zahl(b + n, sizeof b - n, "lastGBs", g_last_gbs, 2);
    n += zahl(b + n, sizeof b - n, "lesenGBs", g_lesen, 2);
    n += zahl(b + n, sizeof b - n, "kopierenGBs", g_kopieren, 2);
    n += snprintf(b + n, sizeof b - n, "}");
    return datei_ersetzen(b, (size_t)n, versuche);
}

/* ---------------------------------------------------------------- Ablauf */

static double g_letzte_ausgabe, g_letzte_stoppdatei;

static void bedienen(void)
{
    double t = jetzt();
    if (t - g_letzte_stoppdatei >= 0.25) {
        g_letzte_stoppdatei = t;
        if (!gestoppt() && datei_da(g_pfad_stopp)) { g_abgebrochen = 1; atomic_store(&g_stopp, 1); }
    }
    if (t - g_letzte_ausgabe >= 0.5) {
        g_letzte_ausgabe = t;
        status_schreiben(g_schritt > 0 ? "laeuft" : "vorbereitung", NULL, 3);
    }
}

/* Gibt die Phase an alle Threads und wartet, bis jeder sie beendet hat. Rückgabe: Beginn der Phase. */
static double phase_alle(int art, double ende)
{
    g_phase.art = art;
    g_phase.ende = ende;
    atomic_store(&g_fertig, 0);
    atomic_store(&g_last_aus, 0);
    for (int i = 0; i < g_threads; i++) atomic_store(&g_arbeiter[i].bewegt, 0);
    double beginn = jetzt();
    generation_weiter();
    while (atomic_load_explicit(&g_fertig, memory_order_acquire) < g_threads) {
        schlafen_ms(10);
        bedienen();
    }
    return beginn;
}

/* GB/s der Phase: alle bewegten Bytes (ohne den messenden Thread, falls gewünscht) durch die Dauer bis zum letzten Thread. */
static double phase_gbs(double beginn, int ohne_messer)
{
    uint64_t bytes = 0;
    double schluss = beginn;
    for (int i = 0; i < g_threads; i++) {
        if (ohne_messer && i == g_messer) continue;
        bytes += atomic_load(&g_arbeiter[i].bewegt);
        if (g_arbeiter[i].schluss > schluss) schluss = g_arbeiter[i].schluss;
    }
    return schluss > beginn ? (double)bytes / (schluss - beginn) / 1e9 : -1;
}

static int vergleich(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double median(const double *werte, int n, double *spanne)
{
    double s[RUNDEN_LATENZ > RUNDEN_BAND ? RUNDEN_LATENZ : RUNDEN_BAND];
    if (n <= 0) { if (spanne) *spanne = -1; return -1; }
    memcpy(s, werte, (size_t)n * sizeof *s);
    qsort(s, (size_t)n, sizeof *s, vergleich);
    if (spanne) *spanne = s[n - 1] - s[0];
    return n % 2 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2;
}

static void schritt_beginnen(int schritt, double dauer)
{
    g_schritt = schritt;
    g_schritt_beginn = jetzt();
    g_schritt_dauer = dauer;
    status_schreiben("laeuft", NULL, 3);
}

static void bereiche_freigeben(void)
{
    for (int i = 0; i < g_threads; i++) { speicher_frei(g_arbeiter[i].bereich, g_arbeiter[i].bytes); g_arbeiter[i].bereich = NULL; }
    if (g_kette) speicher_frei(g_kette, g_kette_bytes);
    g_kette = NULL;
}

static int beenden(const char *zustand, const char *meldung, int rc)
{
    status_schreiben(zustand, meldung, 60);
    return rc;
}

#ifdef _WIN32
int wmain(int argc, wchar_t **argv)
#else
int main(int argc, char **argv)
#endif
{
    const zeichen *status = NULL;
    double latenz_cpu = -1, mb_kette = -1, mb_strom = -1, threads = -1;
    if ((argc - 1) % 2) return 4;
    for (int i = 1; i < argc; i += 2) {
        const zeichen *o = argv[i], *w = argv[i + 1];
        if (text_gleich(o, TX("--status"))) status = w;
        else if (text_gleich(o, TX("--latenz-cpu"))) latenz_cpu = text_zahl(w);
        else if (text_gleich(o, TX("--mb-kette"))) mb_kette = text_zahl(w);
        else if (text_gleich(o, TX("--mb-strom"))) mb_strom = text_zahl(w);
        else if (text_gleich(o, TX("--threads"))) threads = text_zahl(w);
        else return 4;
    }
    if (!status || text_laenge(status) + 8 >= PFAD) return 4;
    size_t l = text_laenge(status);
    memcpy(g_pfad_status, status, (l + 1) * sizeof(zeichen));
    memcpy(g_pfad_neu, status, l * sizeof(zeichen));
    memcpy(g_pfad_neu + l, TX(".neu"), 5 * sizeof(zeichen));
    memcpy(g_pfad_stopp, status, l * sizeof(zeichen));
    memcpy(g_pfad_stopp + l, TX(".stopp"), 7 * sizeof(zeichen));

    plattform_vorbereiten();
    g_start = jetzt();

    /* Threads: einer je logischem Prozessor. Gemessen wird auf dem gewünschten Prozessor, sonst auf dem
       ersten der höchsten Effizienzklasse außer Prozessor 0. */
    int cpus[MAX_THREADS], klasse[64];
    int n = cpus_lesen(cpus);
    if (threads >= 1 && threads < n) n = (int)threads;
    g_threads = n;
    klassen_lesen(klasse);
    int hoechste = 0;
    for (int i = 0; i < n; i++) if (klasse[cpus[i]] > hoechste) hoechste = klasse[cpus[i]];
    for (int i = 0; i < n; i++) {
        g_arbeiter[i].index = i;
        g_arbeiter[i].cpu = cpus[i];
        if (latenz_cpu >= 0 && cpus[i] == (int)latenz_cpu) g_messer = i;
    }
    for (int i = 0; i < n && g_messer < 0; i++) if (klasse[cpus[i]] == hoechste && (cpus[i] != 0 || n == 1)) g_messer = i;
    if (g_messer < 0) g_messer = 0;
    status_schreiben("vorbereitung", NULL, 20);

    /* Speicher: 512 MB Kette und 1 GB zum Lesen und Kopieren, bei wenig freiem Speicher weniger. */
    uint64_t frei = speicher_frei_gesamt();
    uint64_t kette = mb_kette > 0 ? (uint64_t)mb_kette * MB : 512 * MB;
    uint64_t strom = mb_strom > 0 ? (uint64_t)mb_strom * MB : 1024 * MB;
    if (mb_kette <= 0 && mb_strom <= 0) {
        while (kette + strom + 512 * MB > frei && (strom > 256 * MB || kette > 256 * MB)) {
            if (strom > kette) strom /= 2; else kette /= 2;
        }
    }
    kette = kette / FENSTER * FENSTER;
    uint64_t je = strom / (uint64_t)g_threads / (2 * BLOCK) * (2 * BLOCK);
    if (kette < FENSTER || je < 2 * BLOCK || (frei && kette + je * (uint64_t)g_threads + 256 * MB > frei)) {
        char m[256];
        snprintf(m, sizeof m, "Zu wenig freier Arbeitsspeicher f\\u00fcr die Messung (%llu MB frei).", (unsigned long long)(frei / MB));
        return beenden("stoerung", m, 3);
    }
    g_kette_bytes = kette;
    g_strom_bytes = je * (uint64_t)g_threads;
    g_kette = speicher_holen(kette);
    int ok = g_kette != NULL;
    for (int i = 0; i < g_threads && ok; i++) {
        g_arbeiter[i].bereich = speicher_holen(je);
        g_arbeiter[i].bytes = (size_t)je;
        ok = g_arbeiter[i].bereich != NULL;
    }
    if (!ok) { bereiche_freigeben(); return beenden("stoerung", "Der Speicher f\\u00fcr die Messung lie\\u00df sich nicht anlegen.", 3); }
    arbeitssatz_halten(g_kette_bytes + g_strom_bytes);
    if (!kette_bauen()) { bereiche_freigeben(); return beenden("stoerung", "Die Zeigerkette lie\\u00df sich nicht anlegen.", 3); }

    int gestartet = threads_starten();
    if (gestartet < g_threads) {
        atomic_store(&g_stopp, 1);
        g_phase.art = PH_ENDE;
        generation_weiter();
        threads_warten(gestartet);
        bereiche_freigeben();
        return beenden("stoerung", "Die Mess-Threads lie\\u00dfen sich nicht starten.", 3);
    }
    steuerung_binden(g_arbeiter[g_messer].cpu);
    phase_alle(PH_BEREIT, 0);

    /* 1 Latenz */
    if (!gestoppt()) {
        schritt_beginnen(1, 0.25 + RUNDEN_LATENZ * RUNDE_LATENZ);
        phase_alle(PH_LATENZ, 0);
        g_latenz = median(g_runden_latenz, g_n_latenz, &g_latenz_spanne);
    }
    /* 2 Latenz unter Last */
    if (!gestoppt() && g_threads > 1) {
        schritt_beginnen(2, 0.4 + RUNDEN_LATENZ * RUNDE_LATENZ);
        double beginn = phase_alle(PH_LAST, jetzt() + 10);
        g_last = median(g_runden_last, g_n_last, &g_last_spanne);
        g_last_gbs = phase_gbs(beginn, 1);
    }
    /* 3 Lesen und 4 Kopieren */
    double band[RUNDEN_BAND];
    for (int art = PH_LESEN; art <= PH_KOPIEREN && !gestoppt(); art++) {
        schritt_beginnen(art == PH_LESEN ? 3 : 4, RUNDEN_BAND * RUNDE_BAND);
        int runden = 0;
        for (int r = 0; r < RUNDEN_BAND && !gestoppt(); r++) {
            double t = jetzt();
            double beginn = phase_alle(art, t + RUNDE_BAND);
            double gbs = phase_gbs(beginn, 0);
            if (gbs > 0) band[runden++] = gbs;
        }
        if (!gestoppt()) {
            if (art == PH_LESEN) g_lesen = median(band, runden, NULL);
            else g_kopieren = median(band, runden, NULL);
        }
    }

    g_phase.art = PH_ENDE;
    generation_weiter();
    threads_warten(g_threads);
    uint64_t summe = 0;
    for (int i = 0; i < g_threads; i++) summe += g_arbeiter[i].summe;
    g_senke = (void *)(uintptr_t)summe;
    bereiche_freigeben();
    if (g_abgebrochen || gestoppt()) return beenden("abgebrochen", NULL, 2);
    return beenden("fertig", NULL, 0);
}
