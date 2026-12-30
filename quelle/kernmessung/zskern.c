/*
 * ZenStep-Kernmessung (Beta): Welcher Teil eines Rechenkerns macht Fehler, bei welcher Last und bei welchem Takt?
 *
 * Reicht die Spannung für den Takt nicht, kommt ein Signal im Kern zu spät an und ein Ergebnis wird falsch. Welcher Teil
 * zuerst versagt und bei welcher Last, zeigt, was fehlt. Jeder Abschnitt belastet deshalb einen anderen Teil des Kerns
 * mit Aufgaben, deren Ergebnis feststeht, und zählt jeden Fehler, statt beim ersten anzuhalten:
 *
 *   1 Befehle        2048 kleine Codestücke mit vielen Sprüngen: Befehle holen, übersetzen, Sprünge vorhersagen
 *   2 Ganzzahlen     Multiplizieren, Addieren, Schieben, Prüfsummen
 *   3 Gleitkomma     FMA mit AVX2, auf passenden Prozessoren auch AVX-512: die stärkste Last
 *   4 Vektoren       AES, Ganzzahlvektoren, Wurzeln: Befehle, die bei zu wenig Spannung früh versagen
 *   5 L1-Cache       schreiben und lesen im L1-Cache
 *   6 L2-Cache       schreiben und lesen im L2-Cache
 *   7 L3 und Ring    schreiben und lesen im L3-Cache, also über den Ring
 *   8 Lastwechsel    Ruhe und Volllast im Wechsel, alle Kerne im selben Augenblick
 *
 * Jede Runde prüft die gewählten Kerne zuerst allein, dabei laufen sie mit ihrem höchsten Takt, danach alle Kerne zugleich.
 * Stürzt ein Codestück ab, zählt das als Fehler, und es geht weiter. Den Takt misst das Programm selbst: Eine Kette aus
 * Befehlen, die je einen Takt dauern, gegen die Uhr.
 *
 * zskern --status <datei> --messen <liste> --last <liste> [--minuten M] [--runden N]
 * --messen: logische Prozessoren, die einzeln geprüft werden (0,2,4 oder - für keinen); --last: die der Volllast
 * Alle 0,5 s und vor jedem Schritt steht der Stand als JSON in <datei>, der Schritt zusätzlich absturzsicher in
 * <datei>.schritt. Liegt <datei>.stopp vor, hält das Programm an.
 * Rückgabe: 0 fertig (mit oder ohne Fehler), 2 abgebrochen, 3 Störung, 4 falscher Aufruf, 5 ein Kern hängt.
 *
 * Übersetzen mit MinGW-w64 (GCC 13):
 *   gcc -O2 -mavx2 -mfma -maes -mpclmul -mpopcnt -Wa,-muse-unaligned-vector-move -municode -static -s zskern.c -lwinmm -o ZenStep-Kernmessung.exe
 */
#define _GNU_SOURCE
#define __USE_MINGW_ANSI_STDIO 1
#ifdef _WIN32
#  define _WIN32_WINNT 0x0A00
#  define WIN32_LEAN_AND_MEAN
#  include <windows.h>
#  include <mmsystem.h>
#endif
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <immintrin.h>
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
#  include <semaphore.h>
#  include <setjmp.h>
#  include <signal.h>
#  include <sys/mman.h>
#  include <time.h>
#  include <unistd.h>
typedef char zeichen;
#  define TX(s) s
#  define text_gleich(a, b) (strcmp((a), (b)) == 0)
#  define text_zahl(s) strtod((s), NULL)
#  define text_laenge strlen
#endif

#define VERSION "0.01"
#define MAX_THREADS 64
#define PFAD 1024
#define KONST 0x9E3779B97F4A7C15ull

/* Eine Cachezeile: 64 Byte */
typedef uint64_t zeile_t __attribute__((vector_size(64)));

enum { AB_BEFEHLE, AB_GANZZAHL, AB_GLEITKOMMA, AB_VEKTOR, AB_L1, AB_L2, AB_L3, AB_WECHSEL, ABSCHNITTE };
enum { PH_ENDE = 100, PH_PROBE };
enum { RECHNUNGEN = 4, SAATEN = 8 };                /* die Abschnitte 1 bis 4 haben feste Ergebnisse */
enum { ART_RECHNUNG, ART_DATEN, ART_ABSTURZ, ART_HAENGER, ARTEN };
enum { ALLEIN, ALLE };

#define BUENDEL 0.020                   /* Fehler mit weniger Abstand (Sekunden) sind dasselbe Ereignis */
#define BUENDEL_LANG 1.0                /* länger dauert ein Ereignis nie */
#define GENUG_EREIGNISSE 200            /* danach endet der Schritt für diesen Kern vorzeitig */
#define MAX_BEISPIELE 24
#define HAENGT_NACH 200                 /* so oft 20 ms ohne Lebenszeichen, dann gilt ein Thread als hängend */

typedef struct Phase {
    int art, last;
    unsigned nummer;
    uint64_t saat;
    double beginn, ende;
} Phase;

typedef struct Arbeiter {
    int index, cpu, einzeln, voll;          /* einzeln: wird allein geprüft; voll: rechnet bei Volllast mit */
    size_t zeilen[3];                       /* Cachezeilen für L1, L2, L3 */
    zeile_t *puffer;
    _Atomic uint64_t leben;                 /* zählt jedes fertige Stück */
    atomic_int beschaeftigt;
    /* Statistik: nur dieser Thread schreibt */
    volatile unsigned fehler[2][ABSCHNITTE], arten[ARTEN], takt_n[2][ABSCHNITTE];
    volatile double zeit[2][ABSCHNITTE], takt[2][ABSCHNITTE];
    double ereignis_beginn, ereignis_zuletzt, takt_zuletzt;
    unsigned im_schritt;
    /* Ausnahmen */
    volatile int geschuetzt;
    volatile unsigned long ausnahme;
    void *volatile adresse;
#ifdef _WIN32
    HANDLE wecker;
    CONTEXT stelle __attribute__((aligned(16)));
#else
    sem_t wecker;
    sigjmp_buf stelle;
#endif
} __attribute__((aligned(128))) Arbeiter;

typedef struct Beispiel {
    double sekunden;
    int abschnitt, last, art, cpu, takt;
    uint64_t soll, ist;
} Beispiel;

/* Anteil an der Zeit: Gleitkomma und Lastwechsel finden am meisten */
static const double ANTEIL[ABSCHNITTE] = { 0.10, 0.12, 0.18, 0.13, 0.09, 0.10, 0.10, 0.18 };

static atomic_int g_stopp, g_grund, g_fertig;
static Phase g_phase;
static Arbeiter g_arbeiter[MAX_THREADS];
static int g_threads, g_avx512, g_abweichung;
static double g_start, g_gesamt, g_tsc_hz;
static double g_k[1024] __attribute__((aligned(64)));
static uint64_t g_soll[RECHNUNGEN][SAATEN], g_probe[MAX_THREADS][RECHNUNGEN][SAATEN];

static atomic_flag g_sperre = ATOMIC_FLAG_INIT;
static Beispiel g_beispiele[MAX_BEISPIELE];
static int g_beispiele_n;
static unsigned g_takt;
static int g_runde, g_runden, g_abschnitt = -1, g_last, g_lp = -1;
static double g_schritt_beginn, g_schritt_ende;
static zeichen g_pfad_status[PFAD], g_pfad_neu[PFAD], g_pfad_stopp[PFAD], g_pfad_schritt[PFAD];

static void arbeiter_lauf(Arbeiter *a);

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

/* Immer gleich lang und an derselben Stelle überschrieben, am Schreibcache vorbei: steht auch nach einem Absturz da. */
static void schritt_merken(const char *text, size_t n)
{
    HANDLE h = CreateFileW(g_pfad_schritt, GENERIC_WRITE, FILE_SHARE_READ, NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH, NULL);
    if (h == INVALID_HANDLE_VALUE) return;
    DWORD geschrieben = 0;
    if (WriteFile(h, text, (DWORD)n, &geschrieben, NULL)) FlushFileBuffers(h);
    CloseHandle(h);
}

static void *speicher_holen(size_t bytes) { return VirtualAlloc(NULL, bytes, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE); }

static DWORD g_tls = TLS_OUT_OF_INDEXES;
static int absturzcode(DWORD c)
{
    return c == EXCEPTION_ACCESS_VIOLATION || c == EXCEPTION_ILLEGAL_INSTRUCTION || c == EXCEPTION_PRIV_INSTRUCTION || c == EXCEPTION_INT_DIVIDE_BY_ZERO ||
           c == EXCEPTION_IN_PAGE_ERROR || c == EXCEPTION_DATATYPE_MISALIGNMENT || c == EXCEPTION_BREAKPOINT || c == EXCEPTION_SINGLE_STEP ||
           (c >= EXCEPTION_FLT_DENORMAL_OPERAND && c <= EXCEPTION_FLT_UNDERFLOW);
}
/* Stürzt ein Prüfstück ab, geht es in geschuetzt_laufen() weiter, als wäre RtlCaptureContext gerade zurückgekehrt. */
static LONG CALLBACK ausnahme_behandeln(EXCEPTION_POINTERS *e)
{
    Arbeiter *a = g_tls == TLS_OUT_OF_INDEXES ? NULL : (Arbeiter *)TlsGetValue(g_tls);
    if (!a || !a->geschuetzt || !absturzcode(e->ExceptionRecord->ExceptionCode)) return EXCEPTION_CONTINUE_SEARCH;
    a->geschuetzt = 0;
    a->ausnahme = e->ExceptionRecord->ExceptionCode;
    a->adresse = e->ExceptionRecord->ExceptionAddress;
    *e->ContextRecord = a->stelle;
    return EXCEPTION_CONTINUE_EXECUTION;
}
#define STELLE_MERKEN(a) RtlCaptureContext(&(a)->stelle)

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
    timeBeginPeriod(1);
    g_tls = TlsAlloc();
    AddVectoredExceptionHandler(1, ausnahme_behandeln);
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
}

static uint64_t cpus_lesen(void)
{
    DWORD_PTR prozess = 0, system = 0;
    if (!GetProcessAffinityMask(GetCurrentProcess(), &prozess, &system) || !prozess) prozess = 1;
    return (uint64_t)prozess;
}

/* Größe der Caches je logischem Prozessor in Byte: die ganze Größe geteilt durch alle, die ihn benutzen */
static void caches_lesen(size_t groesse[3][64])
{
    DWORD laenge = 0;
    GetLogicalProcessorInformationEx(RelationCache, NULL, &laenge);
    char *puffer = laenge ? malloc(laenge) : NULL;
    if (!puffer) return;
    if (GetLogicalProcessorInformationEx(RelationCache, (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)puffer, &laenge)) {
        for (DWORD pos = 0; pos < laenge;) {
            PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX e = (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)(puffer + pos);
            if (!e->Size) break;
            const uint64_t m = (uint64_t)e->Cache.GroupMask.Mask;
            if (e->Relationship == RelationCache && e->Cache.GroupMask.Group == 0 && m && e->Cache.Level >= 1 && e->Cache.Level <= 3 &&
                e->Cache.Type != CacheInstruction && e->Cache.Type != CacheTrace)
                for (int b = 0; b < 64; b++) if ((m >> b) & 1) groesse[e->Cache.Level - 1][b] = e->Cache.CacheSize / (size_t)__builtin_popcountll(m);
            pos += e->Size;
        }
    }
    free(puffer);
}

static DWORD WINAPI arbeiter_start(LPVOID p) { TlsSetValue(g_tls, p); arbeiter_lauf((Arbeiter *)p); return 0; }
static HANDLE g_handles[MAX_THREADS];
static int threads_starten(void)
{
    for (int i = 0; i < g_threads; i++) {
        g_arbeiter[i].wecker = CreateEventW(NULL, FALSE, FALSE, NULL);
        g_handles[i] = g_arbeiter[i].wecker ? CreateThread(NULL, 256 * 1024, arbeiter_start, &g_arbeiter[i], CREATE_SUSPENDED, NULL) : NULL;
        if (!g_handles[i]) return i;
        SetThreadAffinityMask(g_handles[i], (DWORD_PTR)1 << g_arbeiter[i].cpu);
        SetThreadPriority(g_handles[i], THREAD_PRIORITY_BELOW_NORMAL);
        ResumeThread(g_handles[i]);
    }
    return g_threads;
}
static void wecken(Arbeiter *a) { SetEvent(a->wecker); }
static void warten(Arbeiter *a) { WaitForSingleObject(a->wecker, INFINITE); }
static void threads_warten(int n)
{
    for (int i = 0; i < n; i++) { WaitForSingleObject(g_handles[i], INFINITE); CloseHandle(g_handles[i]); }
}
/* Der Hauptthread soll den Kern nicht stören, der gerade allein geprüft wird. */
static void ausweichen(uint64_t alle, int cpu)
{
    uint64_t m = cpu >= 0 ? alle & ~(1ull << cpu) : alle;
    SetThreadAffinityMask(GetCurrentThread(), (DWORD_PTR)(m ? m : alle));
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
static void schritt_merken(const char *text, size_t n)
{
    FILE *f = fopen(g_pfad_schritt, "wb");
    if (f) { fwrite(text, 1, n, f); fclose(f); }
}
static void *speicher_holen(size_t bytes)
{
    void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}

static _Thread_local Arbeiter *t_arbeiter;
static void ausnahme_behandeln(int sig, siginfo_t *info, void *x)
{
    (void)x;
    Arbeiter *a = t_arbeiter;
    if (!a || !a->geschuetzt) _exit(99);
    a->geschuetzt = 0;
    a->ausnahme = sig == SIGSEGV ? 0xC0000005ul : sig == SIGILL ? 0xC000001Dul : 0xC0000094ul;
    a->adresse = info->si_addr;
    siglongjmp(a->stelle, 1);
}
#define STELLE_MERKEN(a) (void)sigsetjmp((a)->stelle, 1)

static void plattform_vorbereiten(void)
{
    struct sigaction s;
    memset(&s, 0, sizeof s);
    s.sa_sigaction = ausnahme_behandeln;
    s.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigaction(SIGSEGV, &s, NULL); sigaction(SIGILL, &s, NULL); sigaction(SIGFPE, &s, NULL); sigaction(SIGBUS, &s, NULL);
}
static uint64_t cpus_lesen(void)
{
    cpu_set_t s;
    uint64_t m = 0;
    if (sched_getaffinity(0, sizeof s, &s) != 0) return 1;
    for (int b = 0; b < 64; b++) if (CPU_ISSET(b, &s)) m |= 1ull << b;
    return m;
}
static void caches_lesen(size_t groesse[3][64])
{
    for (int b = 0; b < 64; b++) { groesse[0][b] = 24 * 1024; groesse[1][b] = 1024 * 1024; groesse[2][b] = 2048 * 1024; }
}
static void *arbeiter_start(void *p) { t_arbeiter = p; arbeiter_lauf((Arbeiter *)p); return NULL; }
static pthread_t g_handles[MAX_THREADS];
static int threads_starten(void)
{
    for (int i = 0; i < g_threads; i++) {
        pthread_attr_t at;
        pthread_attr_init(&at);
        cpu_set_t s;
        CPU_ZERO(&s);
        CPU_SET(g_arbeiter[i].cpu, &s);
        sem_init(&g_arbeiter[i].wecker, 0, 0);
        pthread_attr_setaffinity_np(&at, sizeof s, &s);
        int rc = pthread_create(&g_handles[i], &at, arbeiter_start, &g_arbeiter[i]);
        pthread_attr_destroy(&at);
        if (rc) return i;
    }
    return g_threads;
}
static void wecken(Arbeiter *a) { sem_post(&a->wecker); }
static void warten(Arbeiter *a) { while (sem_wait(&a->wecker) != 0) { } }
static void threads_warten(int n) { for (int i = 0; i < n; i++) pthread_join(g_handles[i], NULL); }
static void ausweichen(uint64_t alle, int cpu) { (void)alle; (void)cpu; }
#endif

static int gestoppt(void) { return atomic_load_explicit(&g_stopp, memory_order_relaxed); }
/* Stirbt ein Thread mit der Sperre in der Hand, darf der Rest nicht ewig warten. */
static void sperren(void) { for (unsigned n = 0; atomic_flag_test_and_set_explicit(&g_sperre, memory_order_acquire) && n < 50000000; n++) _mm_pause(); }
static void freigeben(void) { atomic_flag_clear_explicit(&g_sperre, memory_order_release); }

/* ---------------------------------------------------------------- Prüfstücke
 * Jedes rechnet aus einem Startwert ein Ergebnis, das auf jedem Prozessor auf das Bit gleich ist. */

static inline uint64_t dreh(uint64_t x, unsigned n) { n &= 63; return n ? (x << n) | (x >> (64 - n)) : x; }
static uint64_t misch(uint64_t x) { x ^= x >> 30; x *= 0xBF58476D1CE4E5B9ull; x ^= x >> 27; x *= 0x94D049BB133111EBull; return x ^ (x >> 31); }
static uint64_t falten(const void *p, size_t woerter)
{
    uint64_t s = 0, w;
    for (size_t i = 0; i < woerter; i++) { memcpy(&w, (const char *)p + i * 8, 8); s = misch(s ^ w) + KONST; }
    return s;
}

/* 1: 2048 Codestücke, zusammen größer als der L1-Cache für Befehle. Meist geht es zum nächsten weiter, jedes achte Mal zu
 * einem, das erst das Ergebnis bestimmt. */
#define E1(M, n) M(n)
#define E4(M, n) E1(M, n##0) E1(M, n##1) E1(M, n##2) E1(M, n##3)
#define E16(M, n) E4(M, n##0) E4(M, n##1) E4(M, n##2) E4(M, n##3)
#define E64(M, n) E16(M, n##0) E16(M, n##1) E16(M, n##2) E16(M, n##3)
#define E256(M, n) E64(M, n##0) E64(M, n##1) E64(M, n##2) E64(M, n##3)
#define E1024(M, n) E256(M, n##0) E256(M, n##1) E256(M, n##2) E256(M, n##3)
#define E2048(M) E1024(M, 0) E1024(M, 1)
/* Die Nummer besteht aus Ziffern zur Basis 4; als Achtzahl gelesen ist sie eindeutig und für jedes Stück eine andere Konstante. */
#define NR(n) (0##n##ull)
#define STUECK(n) \
    S_##n: x = dreh(x ^ (NR(n) * 0x2545F4914F6CDD1Dull), (unsigned)(NR(n) % 61 + 1)) + y; \
    if (x & (1ull << (NR(n) % 37))) y ^= x >> 9; else y += x << 3; \
    y = y * (NR(n) * 4 + 3) + 0x1B873593u; \
    if (--schritte == 0) goto fertig; \
    if (!(y & 0x70000)) goto *tafel[(x >> 33) & 2047];
#define MARKE(n) &&S_##n,

static __attribute__((noinline)) uint64_t befehle(uint64_t saat)
{
    static const void *const tafel[2048] = { E2048(MARKE) };
    uint64_t x = saat, y = ~saat;
    uint32_t schritte = 40000;
    goto *tafel[(x >> 33) & 2047];
anfang:
    E2048(STUECK)
    goto anfang;
fertig:
    return misch(x) ^ dreh(misch(y), 17);
}

/* 2: Multiplikationen in drei Ketten, dazu Addierer, Schieber und Prüfsummen */
static __attribute__((noinline)) uint64_t ganzzahl(uint64_t saat)
{
    uint64_t a = saat | 1, b = saat ^ KONST, c = dreh(saat, 21) | 1, d = ~saat, e = 0, f = saat * 3 + 1;
    for (int i = 0; i < 30000; i++) {
        a = a * 0x5851F42D4C957F2Dull + b;
        unsigned __int128 p = (unsigned __int128)c * (d | 1);
        c = (uint64_t)p ^ (uint64_t)(p >> 64);
        f = f * 0xDA942042E4DD58B5ull + (a >> 32);
        b = dreh(b, 13) ^ c;
        d += a ^ (d >> 7);
        e = _mm_crc32_u64(e, a + f) + ((uint64_t)__builtin_popcountll(b) << 32);
        if (d & 0x100) b += e; else c += 0x632BE59BD9B4E019ull;
        c |= 1;
    }
    const uint64_t z[6] = { a, b, c, d, e, f };
    return falten(z, 6);
}

/* 3: acht FMA-Ketten mit Zahlen aus dem L1-Cache. Jedes Zwischenergebnis fließt in eine Prüfsumme, denn in der Kette selbst
 * würde ein Fehler mit der Zeit kleiner. AVX-512 rechnet acht Bahnen zugleich, AVX2 erst die vier vorderen und dann die
 * vier hinteren: dasselbe Ergebnis. */
#define FMA_RUNDEN 700
static __attribute__((target("avx512f"), noinline)) void fma512(double v[8][8], uint64_t h[4][8], const double c[8])
{
    __m512d a0 = _mm512_loadu_pd(v[0]), a1 = _mm512_loadu_pd(v[1]), a2 = _mm512_loadu_pd(v[2]), a3 = _mm512_loadu_pd(v[3]);
    __m512d a4 = _mm512_loadu_pd(v[4]), a5 = _mm512_loadu_pd(v[5]), a6 = _mm512_loadu_pd(v[6]), a7 = _mm512_loadu_pd(v[7]);
    __m512i h0 = _mm512_loadu_si512(h[0]), h1 = _mm512_loadu_si512(h[1]), h2 = _mm512_loadu_si512(h[2]), h3 = _mm512_loadu_si512(h[3]);
    const __m512d k = _mm512_loadu_pd(c);
    for (int r = 0; r < FMA_RUNDEN; r++) {
        for (const double *q = g_k; q < g_k + 1024; q += 64) {
            a0 = _mm512_fmadd_pd(a0, _mm512_loadu_pd(q), k); a1 = _mm512_fmadd_pd(a1, _mm512_loadu_pd(q + 8), k);
            a2 = _mm512_fmadd_pd(a2, _mm512_loadu_pd(q + 16), k); a3 = _mm512_fmadd_pd(a3, _mm512_loadu_pd(q + 24), k);
            a4 = _mm512_fmadd_pd(a4, _mm512_loadu_pd(q + 32), k); a5 = _mm512_fmadd_pd(a5, _mm512_loadu_pd(q + 40), k);
            a6 = _mm512_fmadd_pd(a6, _mm512_loadu_pd(q + 48), k); a7 = _mm512_fmadd_pd(a7, _mm512_loadu_pd(q + 56), k);
            h0 = _mm512_add_epi64(h0, _mm512_castpd_si512(a0)); h1 = _mm512_add_epi64(h1, _mm512_castpd_si512(a1));
            h2 = _mm512_add_epi64(h2, _mm512_castpd_si512(a2)); h3 = _mm512_add_epi64(h3, _mm512_castpd_si512(a3));
            h0 = _mm512_xor_si512(h0, _mm512_castpd_si512(a4)); h1 = _mm512_xor_si512(h1, _mm512_castpd_si512(a5));
            h2 = _mm512_xor_si512(h2, _mm512_castpd_si512(a6)); h3 = _mm512_xor_si512(h3, _mm512_castpd_si512(a7));
        }
    }
    _mm512_storeu_pd(v[0], a0); _mm512_storeu_pd(v[1], a1); _mm512_storeu_pd(v[2], a2); _mm512_storeu_pd(v[3], a3);
    _mm512_storeu_pd(v[4], a4); _mm512_storeu_pd(v[5], a5); _mm512_storeu_pd(v[6], a6); _mm512_storeu_pd(v[7], a7);
    _mm512_storeu_si512(h[0], h0); _mm512_storeu_si512(h[1], h1); _mm512_storeu_si512(h[2], h2); _mm512_storeu_si512(h[3], h3);
}
static __attribute__((noinline)) void fma256(double v[8][8], uint64_t h[4][8], const double c[8], int o)
{
#define LV(n) _mm256_loadu_pd(v[n] + o)
#define LH(n) _mm256_loadu_si256((const __m256i *)(h[n] + o))
    __m256d a0 = LV(0), a1 = LV(1), a2 = LV(2), a3 = LV(3), a4 = LV(4), a5 = LV(5), a6 = LV(6), a7 = LV(7);
    __m256i h0 = LH(0), h1 = LH(1), h2 = LH(2), h3 = LH(3);
    const __m256d k = _mm256_loadu_pd(c + o);
    for (int r = 0; r < FMA_RUNDEN; r++) {
        for (const double *q = g_k + o; q < g_k + 1024; q += 64) {
            a0 = _mm256_fmadd_pd(a0, _mm256_loadu_pd(q), k); a1 = _mm256_fmadd_pd(a1, _mm256_loadu_pd(q + 8), k);
            a2 = _mm256_fmadd_pd(a2, _mm256_loadu_pd(q + 16), k); a3 = _mm256_fmadd_pd(a3, _mm256_loadu_pd(q + 24), k);
            a4 = _mm256_fmadd_pd(a4, _mm256_loadu_pd(q + 32), k); a5 = _mm256_fmadd_pd(a5, _mm256_loadu_pd(q + 40), k);
            a6 = _mm256_fmadd_pd(a6, _mm256_loadu_pd(q + 48), k); a7 = _mm256_fmadd_pd(a7, _mm256_loadu_pd(q + 56), k);
            h0 = _mm256_add_epi64(h0, _mm256_castpd_si256(a0)); h1 = _mm256_add_epi64(h1, _mm256_castpd_si256(a1));
            h2 = _mm256_add_epi64(h2, _mm256_castpd_si256(a2)); h3 = _mm256_add_epi64(h3, _mm256_castpd_si256(a3));
            h0 = _mm256_xor_si256(h0, _mm256_castpd_si256(a4)); h1 = _mm256_xor_si256(h1, _mm256_castpd_si256(a5));
            h2 = _mm256_xor_si256(h2, _mm256_castpd_si256(a6)); h3 = _mm256_xor_si256(h3, _mm256_castpd_si256(a7));
        }
    }
#define SV(n, r) _mm256_storeu_pd(v[n] + o, r)
#define SH(n, r) _mm256_storeu_si256((__m256i *)(h[n] + o), r)
    SV(0, a0); SV(1, a1); SV(2, a2); SV(3, a3); SV(4, a4); SV(5, a5); SV(6, a6); SV(7, a7);
    SH(0, h0); SH(1, h1); SH(2, h2); SH(3, h3);
}
static uint64_t gleitkomma(uint64_t saat, int breit)
{
    double v[8][8], c[8];
    uint64_t h[4][8];
    for (int i = 0; i < 64; i++) v[i / 8][i % 8] = 1.0 + (double)(misch(saat + (uint64_t)i) >> 12) / 4503599627370496.0;
    for (int i = 0; i < 8; i++) c[i] = 0.25 + (double)(misch(saat * 5 + (uint64_t)i) >> 12) / 9007199254740992.0;
    for (int i = 0; i < 32; i++) h[i / 8][i % 8] = misch(saat * 7 + (uint64_t)i);
    if (breit) fma512(v, h, c); else { fma256(v, h, c, 0); fma256(v, h, c, 4); }
    return falten(v, 64) ^ falten(h, 32);
}

/* 4: Verschlüsselung, Multiplizieren und Umordnen in Vektoren, Wurzeln und Divisionen */
static __attribute__((noinline)) uint64_t vektor(uint64_t saat)
{
    uint64_t s[28];
    for (int i = 0; i < 28; i++) s[i] = misch(saat + (uint64_t)i * 11);
    __m128i a = _mm_loadu_si128((__m128i *)s), b = _mm_loadu_si128((__m128i *)(s + 2)), c = _mm_loadu_si128((__m128i *)(s + 4)), d = _mm_loadu_si128((__m128i *)(s + 6));
    __m256i x = _mm256_loadu_si256((__m256i *)(s + 8)), y = _mm256_loadu_si256((__m256i *)(s + 12)), z = _mm256_loadu_si256((__m256i *)(s + 16)), w = _mm256_loadu_si256((__m256i *)(s + 20));
    const __m256i ordnung = _mm256_setr_epi8(7, 2, 13, 8, 0, 15, 10, 5, 3, 14, 9, 4, 12, 1, 6, 11, 11, 6, 1, 12, 4, 9, 14, 3, 5, 10, 15, 0, 8, 13, 2, 7);
    const __m256i mantisse = _mm256_set1_epi64x(0x000FFFFFFFFFFFFFll), eins = _mm256_set1_epi64x(0x3FF0000000000000ll), weite = _mm256_set1_epi64x(31);
    __m256d q = _mm256_castsi256_pd(_mm256_or_si256(_mm256_and_si256(_mm256_loadu_si256((__m256i *)(s + 24)), mantisse), eins));
    for (int i = 0; i < 6000; i++) {
        a = _mm_aesenc_si128(a, b); b = _mm_aesenc_si128(b, c); c = _mm_aesenc_si128(c, d); d = _mm_aesenc_si128(d, a);
        d = _mm_xor_si128(d, _mm_clmulepi64_si128(a, c, 0x10));
        x = _mm256_add_epi64(_mm256_mul_epu32(x, y), _mm256_srli_epi64(x, 32));
        y = _mm256_shuffle_epi8(_mm256_xor_si256(y, x), ordnung);
        z = _mm256_add_epi64(_mm256_sllv_epi64(z, _mm256_and_si256(x, weite)), y);
        w = _mm256_sub_epi32(_mm256_xor_si256(w, z), _mm256_cmpgt_epi32(x, z));
        x = _mm256_xor_si256(x, _mm256_permute4x64_epi64(w, 0x39));
        a = _mm_xor_si128(a, _mm256_castsi256_si128(w));
        if ((i & 3) == 0) {
            q = _mm256_div_pd(_mm256_sqrt_pd(q), _mm256_castsi256_pd(_mm256_or_si256(_mm256_and_si256(z, mantisse), eins)));
            w = _mm256_add_epi64(w, _mm256_castpd_si256(q));
            q = _mm256_castsi256_pd(_mm256_or_si256(_mm256_and_si256(w, mantisse), eins));
        }
    }
    _mm_storeu_si128((__m128i *)s, a); _mm_storeu_si128((__m128i *)(s + 2), b); _mm_storeu_si128((__m128i *)(s + 4), c); _mm_storeu_si128((__m128i *)(s + 6), d);
    _mm256_storeu_si256((__m256i *)(s + 8), x); _mm256_storeu_si256((__m256i *)(s + 12), y); _mm256_storeu_si256((__m256i *)(s + 16), z); _mm256_storeu_si256((__m256i *)(s + 20), w);
    _mm256_storeu_si256((__m256i *)(s + 24), _mm256_castpd_si256(q));
    return falten(s, 28);
}

static uint64_t rechnen(int ab, int nr)
{
    const uint64_t saat = misch((uint64_t)(ab * 100 + nr) + KONST);
    switch (ab) {
    case AB_BEFEHLE: return befehle(saat);
    case AB_GANZZAHL: return ganzzahl(saat);
    case AB_GLEITKOMMA: return gleitkomma(saat, g_avx512 && (nr & 1) == 0);
    default: return vektor(saat);
    }
}

/* Geprüfte Ergebnisse. Bestimmt mit --ergebnisse auf einem Rechner ohne Übertaktung, mit AVX2 und mit AVX-512 gleich. */
static const uint64_t SOLL[RECHNUNGEN][SAATEN] = {
    { 0x778476C0C01E3DB6ull, 0x114F9CCBF64DA5BCull, 0x40E34E21573DCB57ull, 0x253F8A41DC734631ull, 0x4C3BF87E75C7C7D8ull, 0x7EB6E52619DB1515ull, 0x96818696A3372459ull, 0xE51A6F94E36D8975ull },
    { 0xA491AED56AE0886Full, 0x2CA78DF53ABE6C33ull, 0x1403382BDA254DC0ull, 0xFF5BDD5860ED6730ull, 0xA41BC8C058114771ull, 0x109A04AAFFC1E8D0ull, 0x44B786185FA08256ull, 0x00EAE3E53FCBFB45ull },
    { 0x41CC8E166F4C129Bull, 0xF593EC6A1701DDD1ull, 0xC64F91DA752B5AD0ull, 0xA2131E41C93D1377ull, 0xE25D8016F7C40BF5ull, 0x1BB8F8CA33F69908ull, 0x2868631884CD456Eull, 0x023C573A0CE416B3ull },
    { 0xAB70980AE3B752BCull, 0xF0C2E99CE6570D55ull, 0x0CEEF92FB2106AB4ull, 0xE2E304968F8B9E9Eull, 0x592BFBB0C6893C82ull, 0x660F70E74D5F90BEull, 0x00FF01517F8BEBABull, 0x2F7938135F0B0A5Eull }
};

/* Takt in MHz: 100 abhängige Befehle zu je einem Takt je Durchlauf. Die beste von drei Messungen, damit eine Unterbrechung
 * nicht stört. */
static int takt_messen(void)
{
    uint64_t beste = ~0ull, x = 1;
    unsigned aux;
    for (int v = 0; v < 3; v++) {
        uint64_t n = 160;
        const uint64_t t0 = __rdtscp(&aux);
        __asm__ __volatile__(
            "1:\n\t"
            ".rept 50\n\t"
            "add %[b], %[x]\n\t"
            "xor %[c], %[x]\n\t"
            ".endr\n\t"
            "dec %[n]\n\t"
            "jnz 1b\n\t"
            : [x] "+r"(x), [n] "+r"(n) : [b] "r"(KONST), [c] "r"(~KONST) : "cc");
        const uint64_t t = __rdtscp(&aux) - t0;
        if (t < beste) beste = t;
    }
    return beste ? (int)(16000.0 * g_tsc_hz / (double)beste / 1e6 + 0.5) : 0;
}

#ifdef ZSK_PRUEFEN
#  include "pruefhaken.h"
#else
#  define H_ERGEBNIS(a, ab, wert) (wert)
#  define H_ZEILE(a, ab, p) ((void)0)
#  define H_STUECK(a, ab) ((void)0)
#endif

/* ---------------------------------------------------------------- Fehler zählen */

static void melden(Arbeiter *a, int ab, int art, uint64_t soll, uint64_t ist)
{
    const double t = jetzt();
    const int last = g_phase.last;
    /* Dicht aufeinanderfolgende Fehler haben dieselbe Ursache und zählen einmal. */
    if (t - a->ereignis_zuletzt < BUENDEL && t - a->ereignis_beginn < BUENDEL_LANG) { a->ereignis_zuletzt = t; return; }
    a->ereignis_beginn = a->ereignis_zuletzt = t;
    a->arten[art]++;
    a->fehler[last][ab]++;
    a->im_schritt++;
    sperren();
    if (g_beispiele_n < MAX_BEISPIELE) {
        Beispiel *b = &g_beispiele[g_beispiele_n++];
        b->sekunden = g_start > 0 ? t - g_start : 0;
        b->abschnitt = ab; b->last = last; b->art = art; b->cpu = a->cpu; b->takt = (int)a->takt_zuletzt; b->soll = soll; b->ist = ist;
    }
    freigeben();
}

static int weiter(const Arbeiter *a, const Phase *ph)
{
    return !gestoppt() && a->im_schritt < GENUG_EREIGNISSE && jetzt() < ph->ende;
}
static void lebt(Arbeiter *a) { atomic_fetch_add_explicit(&a->leben, 1, memory_order_relaxed); }

static void takt_zaehlen(Arbeiter *a, const Phase *ph, int ab)
{
    const int mhz = takt_messen();
    if (mhz < 200 || mhz > 12000) return;
    a->takt_zuletzt = mhz;
    a->takt[ph->last][ab] += mhz;
    a->takt_n[ph->last][ab]++;
}

static void rechnung_pruefen(Arbeiter *a, int melde_ab, int ab, int nr)
{
    H_STUECK(a, melde_ab);
    const uint64_t ist = H_ERGEBNIS(a, melde_ab, rechnen(ab, nr));
    if (ist != g_soll[ab][nr]) melden(a, melde_ab, ART_RECHNUNG, g_soll[ab][nr], ist);
    lebt(a);
}

/* ---------------------------------------------------------------- Abschnitte */

static void rechnen_lauf(Arbeiter *a, const Phase *ph)
{
    for (unsigned k = 0; weiter(a, ph); k++) {
        rechnung_pruefen(a, ph->art, ph->art, (int)(k % SAATEN));
        if (k % 32 == 0) takt_zaehlen(a, ph, ph->art);
    }
}

/* Muster einer halben Cachezeile: fortlaufend, gemischt und in jeder zweiten Zeile umgekehrt, damit möglichst viele
 * Leitungen gleichzeitig umschalten. */
static inline __m256i muster(__m256i v, __m256i kehrt) { return _mm256_xor_si256(_mm256_xor_si256(v, _mm256_srli_epi64(v, 29)), kehrt); }

static void cache_lauf(Arbeiter *a, const Phase *ph)
{
    const int ab = ph->art;
    const size_t n = a->zeilen[ab - AB_L1];
    const int male = ab == AB_L1 ? 40 : 1;
    char *p = (char *)a->puffer;
    const __m256i schritt = _mm256_set1_epi64x((long long)(KONST * 8)), alles = _mm256_set1_epi64x(-1);
    double takt_um = 0;
    for (uint64_t lauf = 0; weiter(a, ph); lauf++) {
        H_STUECK(a, ab);
        for (int m = 0; m < male; m++) {
            const uint64_t saat = misch(ph->saat + lauf * 64 + (uint64_t)m + ((uint64_t)a->cpu << 40));
            const __m256i start = _mm256_setr_epi64x((long long)saat, (long long)(saat + KONST), (long long)(saat + 2 * KONST), (long long)(saat + 3 * KONST));
            const __m256i vier = _mm256_set1_epi64x((long long)(4 * KONST));
            __m256i v = start;
            for (size_t i = 0; i < n; i++, v = _mm256_add_epi64(v, schritt)) {
                const __m256i kehrt = i & 1 ? alles : _mm256_setzero_si256();
                _mm256_store_si256((__m256i *)(p + i * 64), muster(v, kehrt));
                _mm256_store_si256((__m256i *)(p + i * 64 + 32), muster(_mm256_add_epi64(v, vier), kehrt));
            }
            __asm__ __volatile__("" ::: "memory");
            for (int mal = 0; mal < 3; mal++) {
                v = start;
                for (size_t i = 0; i < n; i++, v = _mm256_add_epi64(v, schritt)) {
                    const __m256i kehrt = i & 1 ? alles : _mm256_setzero_si256();
                    H_ZEILE(a, ab, p + i * 64);
                    const __m256i s0 = muster(v, kehrt), s1 = muster(_mm256_add_epi64(v, vier), kehrt);
                    const __m256i l0 = _mm256_load_si256((const __m256i *)(p + i * 64)), l1 = _mm256_load_si256((const __m256i *)(p + i * 64 + 32));
                    const __m256i d = _mm256_or_si256(_mm256_xor_si256(l0, s0), _mm256_xor_si256(l1, s1));
                    if (__builtin_expect(!_mm256_testz_si256(d, d), 0)) {
                        uint64_t soll[8], ist[8];
                        int k = 0;
                        _mm256_storeu_si256((__m256i *)soll, s0); _mm256_storeu_si256((__m256i *)(soll + 4), s1);
                        _mm256_storeu_si256((__m256i *)ist, l0); _mm256_storeu_si256((__m256i *)(ist + 4), l1);
                        while (k < 7 && soll[k] == ist[k]) k++;
                        melden(a, ab, ART_DATEN, soll[k], ist[k]);
                        /* Richtigstellen, sonst zählt dieselbe Stelle beim nächsten Lesen noch einmal. */
                        memcpy(p + i * 64, soll, 64);
                    }
                }
                __asm__ __volatile__("" ::: "memory");
            }
        }
        lebt(a);
        if (jetzt() - takt_um > 0.002) { takt_zaehlen(a, ph, ab); takt_um = jetzt(); }
    }
}

/* Alle Threads folgen demselben Plan: schlafen bis zum gemeinsamen Augenblick, dann für 0,3 bis 4 ms volle Last. So springt
 * der Strom des ganzen Prozessors auf einmal. */
static void wechsel_lauf(Arbeiter *a, const Phase *ph)
{
    double start = ph->beginn;
    for (uint64_t k = 0; weiter(a, ph); k++) {
        const uint64_t z = misch(ph->saat + k);
        const double last = 0.0003 + (double)(z % 1000) * 3.7e-6, ruhe = 0.001 + (double)(z / 1000 % 1000) * 14e-6;
        start += ruhe;
        double rest = start - jetzt();
        if (rest < -0.05) { start = jetzt(); rest = 0; }        /* zu weit zurück, etwa nach einer Unterbrechung */
        if (rest > 0.001) schlafen_ms((unsigned)(rest * 1000));
        while (jetzt() < start) _mm_pause();                    /* auf den Punkt genau zusammen */
        const double bis = jetzt() + last;
        unsigned nr = (unsigned)(z >> 32);
        do rechnung_pruefen(a, AB_WECHSEL, AB_GLEITKOMMA, (int)(nr++ % SAATEN)); while (jetzt() < bis);
        rechnung_pruefen(a, AB_WECHSEL, (z >> 40) & 1 ? AB_BEFEHLE : AB_GANZZAHL, (int)(nr % SAATEN));
        if (k % 8 == 0) takt_zaehlen(a, ph, AB_WECHSEL);
        start += last;
    }
}

static void abschnitt_lauf(Arbeiter *a, const Phase *ph)
{
    if (ph->art < RECHNUNGEN) rechnen_lauf(a, ph);
    else if (ph->art < AB_WECHSEL) cache_lauf(a, ph);
    else wechsel_lauf(a, ph);
}

/* Stürzt ein Prüfstück ab, geht es hinter STELLE_MERKEN weiter: Der Absturz zählt als Fehler, der Rest der Zeit läuft. */
static __attribute__((noinline)) void geschuetzt_laufen(Arbeiter *a, const Phase *ph)
{
    a->ausnahme = 0;
    STELLE_MERKEN(a);
    if (a->ausnahme) {
        const unsigned long code = a->ausnahme;
        a->ausnahme = 0;
        melden(a, ph->art, ART_ABSTURZ, code, (uint64_t)(uintptr_t)a->adresse);
    }
    a->geschuetzt = 1;
    abschnitt_lauf(a, ph);
    a->geschuetzt = 0;
}

static void arbeiter_lauf(Arbeiter *a)
{
    for (;;) {
        warten(a);
        Phase ph = g_phase;
        if (ph.art == PH_ENDE) return;
        if (ph.art == PH_PROBE) {
            for (int ab = 0; ab < RECHNUNGEN; ab++) for (int s = 0; s < SAATEN; s++) { g_probe[a->index][ab][s] = rechnen(ab, s); lebt(a); }
        } else if (!gestoppt()) {
            const double t0 = jetzt();
            a->im_schritt = 0;
            a->ereignis_zuletzt = 0;
            geschuetzt_laufen(a, &ph);
            a->zeit[ph.last][ph.art] += jetzt() - t0;
        }
        atomic_store_explicit(&a->beschaeftigt, 0, memory_order_release);
        atomic_fetch_add_explicit(&g_fertig, 1, memory_order_acq_rel);
    }
}

/* ---------------------------------------------------------------- Status */

static char g_puffer[131072];
static size_t g_puffer_n;
static void an(const char *form, ...)
{
    va_list l;
    va_start(l, form);
    int n = vsnprintf(g_puffer + g_puffer_n, sizeof g_puffer - g_puffer_n, form, l);
    va_end(l);
    if (n > 0 && g_puffer_n + (size_t)n < sizeof g_puffer) g_puffer_n += (size_t)n;
}

static int status_schreiben(const char *zustand, const char *meldung, int versuche)
{
    const double t = jetzt();
    double anteil = 0;
    if (g_schritt_ende > g_schritt_beginn) {
        anteil = (t - g_schritt_beginn) / (g_schritt_ende - g_schritt_beginn);
        if (anteil < 0) anteil = 0;
        if (anteil > 1) anteil = 1;
    }
    sperren();
    g_puffer_n = 0;
    an("{\"version\":\"%s\",\"pid\":%lu,\"takt\":%u,\"zustand\":\"%s\",\"meldung\":%s%s%s,", VERSION, prozess_id(), ++g_takt, zustand,
       meldung ? "\"" : "", meldung ? meldung : "null", meldung ? "\"" : "");
    an("\"runde\":%d,\"runden\":%d,\"abschnitt\":%d,\"last\":%d,\"lp\":%d,\"anteil\":%.3f,\"sekunden\":%.1f,\"gesamtSekunden\":%.0f,\"avx512\":%s,\"abweichung\":%s,",
       g_runde, g_runden, g_abschnitt + 1, g_last, g_lp, anteil, g_start > 0 ? t - g_start : 0, g_gesamt, g_avx512 ? "true" : "false", g_abweichung ? "true" : "false");
    unsigned summe = 0;
    for (int i = 0; i < g_threads; i++) for (int l = 0; l < 2; l++) for (int s = 0; s < ABSCHNITTE; s++) summe += g_arbeiter[i].fehler[l][s];
    an("\"ereignisse\":%u,", summe);
    /* Je Prozessor eine Zeile, durch Strichpunkte getrennt: Nummer, Sekunden, mittlerer Takt in MHz, Fehler (je 16 Werte, erst
       allein, dann unter Volllast), Fehlerarten. Als Text, damit das Lesen in PowerShell schnell bleibt. */
    an("\"cpus\":[");
    for (int i = 0; i < g_threads; i++) {
        const Arbeiter *a = &g_arbeiter[i];
        an("%s\"%d;", i ? "," : "", a->cpu);
        for (int p = 0; p < 2 * ABSCHNITTE; p++) an(p ? " %.1f" : "%.1f", a->zeit[p / ABSCHNITTE][p % ABSCHNITTE]);
        an(";");
        for (int p = 0; p < 2 * ABSCHNITTE; p++) { const int l = p / ABSCHNITTE, s = p % ABSCHNITTE; an(p ? " %.0f" : "%.0f", a->takt_n[l][s] ? a->takt[l][s] / a->takt_n[l][s] : 0); }
        an(";");
        for (int p = 0; p < 2 * ABSCHNITTE; p++) an(p ? " %u" : "%u", a->fehler[p / ABSCHNITTE][p % ABSCHNITTE]);
        an(";%u %u %u %u\"", a->arten[0], a->arten[1], a->arten[2], a->arten[3]);
    }
    an("],\"beispiele\":[");
    for (int i = 0; i < g_beispiele_n; i++) {
        const Beispiel *b = &g_beispiele[i];
        an("%s{\"sekunden\":%.1f,\"abschnitt\":%d,\"last\":%d,\"art\":%d,\"lp\":%d,\"takt\":%d,\"soll\":\"%016llX\",\"ist\":\"%016llX\"}", i ? "," : "",
           b->sekunden, b->abschnitt + 1, b->last, b->art, b->cpu, b->takt, (unsigned long long)b->soll, (unsigned long long)b->ist);
    }
    an("]}");
    freigeben();
    return datei_ersetzen(g_puffer, g_puffer_n, versuche);
}

/* ---------------------------------------------------------------- Ablauf */

static double g_letzte_ausgabe, g_letzte_stoppdatei;
static void bedienen(void)
{
    double t = jetzt();
    if (t - g_letzte_stoppdatei >= 0.25) {
        g_letzte_stoppdatei = t;
        if (!gestoppt() && datei_da(g_pfad_stopp)) { atomic_store(&g_grund, 1); atomic_store(&g_stopp, 1); }
    }
    if (t - g_letzte_ausgabe >= 0.5) {
        g_letzte_ausgabe = t;
        status_schreiben(g_start > 0 ? "laeuft" : "vorbereitung", NULL, 3);
    }
}

/* Gibt eine Phase an einen Thread oder an alle der Volllast und wartet auf das Ende. Rückgabe: Nummer eines Threads, der
 * hängt, sonst -1. */
static int phase_geben(int art, int last, int wer, double dauer)
{
    static uint64_t saat = 0x6A09E667F3BCC909ull;
    uint64_t leben[MAX_THREADS];
    int still[MAX_THREADS] = { 0 }, dabei = 0;
    saat = saat * 6364136223846793005ull + 1442695040888963407ull;
    g_phase.art = art;
    g_phase.last = last;
    g_phase.nummer++;
    g_phase.saat = saat | 1;
    g_phase.beginn = jetzt() + 0.002;
    g_phase.ende = g_phase.beginn + dauer;
    atomic_store_explicit(&g_fertig, 0, memory_order_relaxed);
    for (int i = 0; i < g_threads; i++) {
        Arbeiter *a = &g_arbeiter[i];
        const int mit = wer >= 0 ? i == wer : art == PH_PROBE || a->voll;
        leben[i] = atomic_load(&a->leben);
        atomic_store(&a->beschaeftigt, mit);
        dabei += mit;
    }
    atomic_thread_fence(memory_order_seq_cst);
    for (int i = 0; i < g_threads; i++) if (atomic_load(&g_arbeiter[i].beschaeftigt)) wecken(&g_arbeiter[i]);
    while (atomic_load_explicit(&g_fertig, memory_order_acquire) < dabei) {
        schlafen_ms(20);
        bedienen();
        for (int i = 0; i < g_threads; i++) {
            Arbeiter *a = &g_arbeiter[i];
            if (!atomic_load_explicit(&a->beschaeftigt, memory_order_acquire)) continue;
            const uint64_t l = atomic_load_explicit(&a->leben, memory_order_relaxed);
            if (l != leben[i]) { leben[i] = l; still[i] = 0; }
            else if (++still[i] >= HAENGT_NACH) return i;
        }
    }
    return -1;
}

static int schritt_laufen(int ab, int last, int wer, double dauer)
{
    sperren();
    g_abschnitt = ab;
    g_last = last;
    g_lp = wer >= 0 ? g_arbeiter[wer].cpu : -1;
    freigeben();
    g_schritt_beginn = jetzt();
    g_schritt_ende = g_schritt_beginn + dauer;
    char zeile[65];
    memset(zeile, ' ', sizeof zeile);
    int n = snprintf(zeile, sizeof zeile, "runde=%d last=%d lp=%d abschnitt=%d sekunden=%.1f", g_runde, last, g_lp, ab + 1, g_schritt_beginn - g_start);
    if (n > 0 && n < 63) zeile[n] = ' ';
    zeile[63] = '\n';
    schritt_merken(zeile, 64);
    status_schreiben("laeuft", NULL, 3);
    return phase_geben(ab, last, wer, dauer);
}

/* Häufigstes Ergebnis aller Kerne. Weicht es vom fest eingebauten ab, gilt es trotzdem: Dann stimmt das Programm nicht zum
 * Prozessor, und nicht alle Kerne sind defekt. */
static void soll_bestimmen(void)
{
    for (int ab = 0; ab < RECHNUNGEN; ab++) {
        for (int s = 0; s < SAATEN; s++) {
            int bester = 0;
            g_soll[ab][s] = SOLL[ab][s];
            for (int i = 0; i < g_threads; i++) {
                int zahl = 0;
                for (int k = 0; k < g_threads; k++) zahl += g_probe[i][ab][s] == g_probe[k][ab][s];
                if (zahl > bester) { bester = zahl; if (zahl * 3 >= g_threads * 2) g_soll[ab][s] = g_probe[i][ab][s]; }
            }
            if (g_soll[ab][s] != SOLL[ab][s]) g_abweichung = 1;
        }
    }
}

static int stoerung(const char *text)
{
    status_schreiben("stoerung", text, 50);
    return 3;
}

/* Liste „0,2,4“ als Bitmaske, „-“ ist leer */
static uint64_t liste_lesen(const zeichen *t)
{
    uint64_t m = 0;
    int zahl = -1;
    for (;; t++) {
        if (*t >= '0' && *t <= '9') { zahl = (zahl < 0 ? 0 : zahl * 10) + (int)(*t - '0'); if (zahl > 63) return 0; continue; }
        if (zahl >= 0) m |= 1ull << zahl;
        zahl = -1;
        if (!*t) return m;
    }
}

#ifdef _WIN32
int wmain(int argc, wchar_t **argv)
#else
int main(int argc, char **argv)
#endif
{
    const zeichen *status = NULL;
    double minuten = 12, runden = 2;
    uint64_t messen = 0, voll = 0;
    __builtin_cpu_init();
    for (int i = 0; i < 1024; i++) g_k[i] = 0.75 + (double)(misch((uint64_t)i + 4711) >> 12) / 18014398509481984.0;
    if (argc == 2 && text_gleich(argv[1], TX("--ergebnisse"))) {
        for (int breit = 0; breit <= (__builtin_cpu_supports("avx512f") ? 1 : 0); breit++) {
            g_avx512 = breit;
            for (int ab = 0; ab < RECHNUNGEN; ab++) {
                printf("    {");
                for (int s = 0; s < SAATEN; s++) printf(" 0x%016llXull%s", (unsigned long long)(ab == AB_GLEITKOMMA && breit ? gleitkomma(misch((uint64_t)(ab * 100 + s) + KONST), 1) : rechnen(ab, s)), s < SAATEN - 1 ? "," : "");
                printf(" }%s\n", ab < RECHNUNGEN - 1 ? "," : "");
            }
        }
        return 0;
    }
    if ((argc - 1) % 2) return 4;
    for (int i = 1; i < argc; i += 2) {
        const zeichen *o = argv[i], *w = argv[i + 1];
        if (text_gleich(o, TX("--status"))) status = w;
        else if (text_gleich(o, TX("--minuten"))) minuten = text_zahl(w);
        else if (text_gleich(o, TX("--runden"))) runden = text_zahl(w);
        else if (text_gleich(o, TX("--messen"))) messen = liste_lesen(w);
        else if (text_gleich(o, TX("--last"))) voll = liste_lesen(w);
#ifdef ZSK_PRUEFEN
        else if (haken_option(o, w)) continue;
#endif
        else return 4;
    }
    if (!status || text_laenge(status) + 10 >= PFAD || runden < 1 || runden > 99 || minuten < 0.05 || minuten > 1440) return 4;
    const size_t l = text_laenge(status);
#define PFAD_MIT(ziel, endung) memcpy(ziel, status, l * sizeof(zeichen)); memcpy(ziel + l, TX(endung), sizeof TX(endung))
    memcpy(g_pfad_status, status, (l + 1) * sizeof(zeichen));
    PFAD_MIT(g_pfad_neu, ".neu");
    PFAD_MIT(g_pfad_stopp, ".stopp");
    PFAD_MIT(g_pfad_schritt, ".schritt");

    plattform_vorbereiten();
    g_runden = (int)runden;
    g_gesamt = minuten * 60;
    const uint64_t da = cpus_lesen();
    messen &= da;
    voll &= da;
    if (__builtin_popcountll(voll) < 2) voll = 0;       /* ein Kern allein ist keine Volllast */
    if (!(messen | voll)) return stoerung("Keiner der gew\\u00e4hlten Prozessoren ist verf\\u00fcgbar.");
    if (!__builtin_cpu_supports("avx2") || !__builtin_cpu_supports("fma") || !__builtin_cpu_supports("aes") || !__builtin_cpu_supports("pclmul") || !__builtin_cpu_supports("popcnt"))
        return stoerung("Der Prozessor unterst\\u00fctzt AVX2, FMA oder AES nicht.");
    g_avx512 = __builtin_cpu_supports("avx512f") != 0;

    size_t groesse[3][64];
    for (int b = 0; b < 64; b++) { groesse[0][b] = 24 * 1024; groesse[1][b] = 512 * 1024; groesse[2][b] = 1024 * 1024; }
    caches_lesen(groesse);
    for (int b = 0; b < 64; b++) {
        if (!(((messen | voll) >> b) & 1)) continue;
        Arbeiter *a = &g_arbeiter[g_threads];
        a->index = g_threads++;
        a->cpu = b;
        a->einzeln = (int)((messen >> b) & 1);
        a->voll = (int)((voll >> b) & 1);
        /* L1 zu drei Vierteln, L2 zu 60 %. Für den L3 der Anteil am L2 und die Hälfte des Anteils am L3: groß genug, dass
           die Daten aus dem L2 verdrängt werden, klein genug, dass sie nicht in den RAM müssen. */
        a->zeilen[0] = groesse[0][b] * 3 / 4 / 64;
        a->zeilen[1] = groesse[1][b] * 6 / 10 / 64;
        a->zeilen[2] = (groesse[1][b] + groesse[2][b] / 2) / 64;
        for (int k = 0; k < 3; k++) { if (a->zeilen[k] < 64) a->zeilen[k] = 64; if (a->zeilen[k] > (64u << 20) / 64) a->zeilen[k] = (64u << 20) / 64; }
        a->puffer = speicher_holen(a->zeilen[2] * 64 + 4096);
        if (!a->puffer) return stoerung("Der Arbeitsspeicher reicht f\\u00fcr die Messung nicht.");
        memset(a->puffer, 1, a->zeilen[2] * 64);
    }
    status_schreiben("vorbereitung", NULL, 20);

    /* Taktzähler des Prozessors gegen die Uhr */
    unsigned aux;
    const double u0 = jetzt();
    const uint64_t c0 = __rdtscp(&aux);
    schlafen_ms(200);
    const double u1 = jetzt();
    g_tsc_hz = (double)(__rdtscp(&aux) - c0) / (u1 - u0);

    const int gestartet = threads_starten();
    if (gestartet < g_threads) return stoerung("Die Test-Threads konnten nicht gestartet werden.");
    int haengt = phase_geben(PH_PROBE, 0, -1, 0);
    if (haengt < 0) soll_bestimmen();

    /* Je Runde die Hälfte der Zeit für die Kerne allein, die andere für alle zugleich */
    int einzeln = 0;
    for (int i = 0; i < g_threads; i++) einzeln += g_arbeiter[i].einzeln;
    const double runde = g_gesamt / g_runden, allein = einzeln ? (voll ? runde / 2 : runde) / einzeln : 0, alle = voll ? (einzeln ? runde / 2 : runde) : 0;
    g_start = jetzt();
    double plan = g_start;
    /* Jeder Schritt hat ein festes Ende im Plan; was einer überzieht, fehlt dem nächsten, mindestens die Hälfte behält jeder. */
#define SCHRITT(ab, last, wer, teil) do { plan += (teil); const double rest = plan - jetzt(); haengt = schritt_laufen(ab, last, wer, rest > (teil) / 2 ? rest : (teil) / 2); } while (0)
    for (int r = 1; r <= g_runden && haengt < 0 && !gestoppt(); r++) {
        g_runde = r;
        for (int i = 0; i < g_threads && haengt < 0 && !gestoppt(); i++) {
            if (!g_arbeiter[i].einzeln) continue;
            ausweichen(da, g_arbeiter[i].cpu);
            for (int ab = 0; ab < ABSCHNITTE && haengt < 0 && !gestoppt(); ab++) SCHRITT(ab, ALLEIN, i, allein * ANTEIL[ab]);
        }
        ausweichen(da, -1);
        for (int ab = 0; ab < ABSCHNITTE && voll && haengt < 0 && !gestoppt(); ab++) SCHRITT(ab, ALLE, -1, alle * ANTEIL[ab]);
    }

    if (haengt >= 0) {
        /* Der Thread lässt sich nicht mehr beenden: Der Hänger zählt für seinen Kern, das Programm endet hart. */
        Arbeiter *a = &g_arbeiter[haengt];
        a->arten[ART_HAENGER]++;
        if (g_abschnitt >= 0) a->fehler[g_last][g_abschnitt]++;
        g_lp = a->cpu;
        status_schreiben("haenger", NULL, 60);
#ifdef _WIN32
        TerminateProcess(GetCurrentProcess(), 5);
#endif
        _Exit(5);
    }
    g_phase.art = PH_ENDE;
    atomic_thread_fence(memory_order_seq_cst);
    for (int i = 0; i < g_threads; i++) wecken(&g_arbeiter[i]);
    threads_warten(g_threads);
    const int abbruch = atomic_load(&g_grund);
    status_schreiben(abbruch ? "abgebrochen" : "fertig", NULL, 60);
    return abbruch ? 2 : 0;
}
