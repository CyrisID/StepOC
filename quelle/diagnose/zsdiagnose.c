/*
 * ZenStep-Diagnose (Beta): Wo auf dem Weg zwischen Prozessorkern und RAM gehen Daten verloren?
 *
 * Jede Spannung versorgt nur einen Teil des Signalwegs, und jeder Teil macht andere Fehler. Das Programm belastet die Teile
 * nacheinander und untersucht jeden Fehler, statt ihn nur zu zählen:
 *
 *   Erneut lesen      Acht weitere Male, jedes Mal am Cache vorbei aus dem RAM. Stimmen die Daten dann, war das Lesen gestört.
 *                     Bleiben sie falsch, stehen sie falsch im RAM: Das Schreiben war gestört, oder eine Zelle hat nach
 *                     bestandener Prüfung ihren Inhalt verloren.
 *   Umfang            Wenige falsche Bits sprechen für die Datenleitungen. Ist die ganze Cachezeile unlesbar, wurde ein
 *                     Befehl oder eine Adresse falsch verstanden: Der Speichercontroller verwürfelt alle Daten abhängig von
 *                     der Adresse, eine fremde Zeile kommt deshalb als Datensalat zurück.
 *   Inhalt            Das Testmuster lässt sich zurückrechnen. Steht noch das Muster des vorigen Durchgangs dort, ging der
 *                     Schreibbefehl verloren. Steht das Muster einer anderen Zeile dort, war die Adresse falsch.
 *   Leitung, Kern     Je Ereignis zählen die betroffenen Datenleitungen und der Prozessor, der den Fehler bemerkt hat. Trifft
 *                     es immer dieselbe Leitung oder denselben Kern, liegt es nicht am gemeinsamen Teil des Weges.
 *
 * Abschnitte je Runde:
 *   1 Rechenkerne   AVX2-Rechnung und Kopien im L2-Cache, ohne RAM
 *   2 Ring und L3   ein Kern schreibt, ein anderer liest; bei zwei CCDs auch über das Infinity Fabric, ohne RAM
 *   3 Lesen         geprüften Inhalt immer wieder lesen
 *   4 Schreiben     ganze Bereiche schreiben, danach prüfen
 *   5 Wechsel       die Hälfte der Threads liest, die andere schreibt
 *   6 Befehle       Zugriffe kreuz und quer, fast jeder öffnet eine andere Zeile im DRAM
 *   7 Halten        geprüfte Bereiche ruhen, während andere den RAM belasten
 * Jede zweite Runde rechnet dabei ein Teil der Threads mit voller Last, damit sich zeigt, ob Fehler an der gemeinsamen
 * Versorgung oder Wärme hängen. In den Runden ohne Last ruhen diese Threads, der RAM bekommt also immer gleich viel zu tun.
 * Mit --fremdlast 1 ruhen sie auch in den Runden mit Last: Dann rechnet auf ihren Prozessoren solange ein anderes Programm.
 * Mit --nachlauf S folgt auf die letzte Runde Abschnitt 8: Dieses Programm gibt seinen Speicher frei und wartet S Sekunden,
 * während ein anderes auf allen Prozessoren rechnet.
 *
 * Gehämmert wird nicht: Eine Zeile im DRAM wird je Durchgang nur so oft geöffnet, wie sie Cachezeilen hat, und nach einem
 * Fehler achtmal erneut gelesen.
 *
 * Speicherkanal eines Fehlers: Der Speichercontroller verteilt die Cachezeilen nach ihrer Adresse auf die Kanäle. Mit großen
 * Seiten (2 MB) sind die Adressbits 0 bis 20 im Programm dieselben wie im RAM, und mehr braucht es dafür nicht. Welche Bits
 * zählen, misst CoreStep einmal je Programmstart mit --karte: Dieses Programm schreibt auf Zuruf viele verschiedene Zeilen,
 * die alle an derselben Stelle ihrer Seite liegen, und CoreStep liest dabei die Schreibzähler des Speichercontrollers. Jede
 * Zeile kommt dabei nur einige Dutzend Mal an die Reihe, einzelne Zeilen werden nie auf Dauer angesprochen.
 *
 * zsdiagnose --status <datei> [--minuten M] [--runden N] [--bus 32|64] [--reserve-mb X] [--last-cpus 0,1,…] [--fremdlast 0|1]
 *            [--nachlauf S] [--kanal <16 Ziffern>]
 * zsdiagnose --karte <Seiten>
 * --bus: Breite eines Teilkanals in Bit, DDR5 32, DDR4 64. --last-cpus: Prozessoren für die Last, sonst jeder dritte.
 * --kanal: das Ergebnis von --karte. Die erste Ziffer ist der Kanal der Stelle 0, die weiteren sagen, was die Adressbits 6 bis
 * 20 daran ändern (Bit 1: Speichercontroller, Bit 0: Teilkanal). Zählt nur mit großen Seiten.
 * Nur zum Prüfen: [--mb X] [--threads N]
 * Alle 0,5 s steht der Stand als JSON in <datei>. Liegt <datei>.stopp vor, hält das Programm an. Liegt <datei>.eigen vor,
 * fällt die fremde Last aus, und es rechnet wieder selbst.
 * Rückgabe: 0 fertig (mit oder ohne Fehler), 2 abgebrochen, 3 Störung, 4 falscher Aufruf.
 *
 * Übersetzen mit MinGW-w64 (GCC 13):
 *   gcc -O2 -mavx2 -mfma -Wa,-muse-unaligned-vector-move -municode -static -s zsdiagnose.c -o ZenStep-Diagnose.exe
 */
#define _GNU_SOURCE
#define __USE_MINGW_ANSI_STDIO 1
#ifdef _WIN32
#  define _WIN32_WINNT 0x0A00
#  define WIN32_LEAN_AND_MEAN
#  include <windows.h>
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
#  include <sys/mman.h>
#  include <time.h>
#  include <unistd.h>
typedef char zeichen;
#  define TX(s) s
#  define text_gleich(a, b) (strcmp((a), (b)) == 0)
#  define text_zahl(s) strtod((s), NULL)
#  define text_laenge strlen
#endif

#define VERSION "0.04"
#define MAX_THREADS 64
#define MB (1024ull * 1024ull)
#define PFAD 1024

/* Eine Cachezeile: 64 Byte, also 8 Wörter zu 64 Bit. */
typedef uint64_t zeile_t __attribute__((vector_size(64)));

enum { AB_KERN, AB_RING, AB_LESEN, AB_SCHREIBEN, AB_WECHSEL, AB_BEFEHLE, AB_HALTEN, ABSCHNITTE };
enum { PH_ENDE = 100, PH_VORBEREITUNG };
enum { GRUND_KEINER, GRUND_ABBRUCH };

/* Fehlerarten. Die Reihenfolge steht so auch in der Statusdatei. */
enum {
    K_LESEN_BIT,        /* beim erneuten Lesen richtig, einzelne Bits */
    K_LESEN_ZEILE,      /* beim erneuten Lesen richtig, aber die ganze Zeile war unlesbar */
    K_SCHREIB_BIT,      /* steht falsch im RAM, einzelne Bits */
    K_SCHREIB_ZEILE,    /* steht falsch im RAM, ganze Zeile unlesbar */
    K_SCHREIB_ALT,      /* steht noch der alte Inhalt: Schreibbefehl verloren */
    K_FREMD,            /* Inhalt einer anderen Zeile: Adresse falsch */
    K_HALTEN,           /* nach bestandener Prüfung von allein verändert */
    K_RECHNEN,          /* der Kern hat falsch gerechnet oder verglichen */
    K_RING,             /* falsch von einem anderen Kern hinter demselben L3-Cache */
    K_IF,               /* falsch von einem Kern hinter einem anderen L3-Cache (anderes CCD) */
    KLASSEN
};

/* Zustand eines Bereichs vor der Prüfung */
enum { Z_FRISCH, Z_GEPRUEFT, Z_RUHE };
/* Reihenfolge eines Durchgangs, wie im RAM-Test: aufwärts oder abwärts, am Stück oder mit Zeilensprung */
enum { F_AUF = 0, F_AB = 1, F_SPRUNG = 2 };
#define FENSTER ((size_t)16384)         /* Cachezeilen je Sprungfenster: 1 MB */
#define SPRUNG ((size_t)10127)          /* Abstand zweier Zugriffe im Fenster, ungerade */
#define VORAUS ((size_t)48)             /* so viele Lesezugriffe sind beim Zeilensprung unterwegs */

#define KLEIN_ZEILEN ((size_t)8192)     /* 512 KB je Thread für die Abschnitte 1 und 2, passt in den L2-Cache */
#define BUENDEL 0.020                   /* Fehler mit weniger Abstand (Sekunden) sind dasselbe Ereignis */
#define BUENDEL_LANG 1.0                /* länger dauert ein Ereignis nie */
#define GENUG_EREIGNISSE 200            /* danach endet ein Abschnitt vorzeitig */
#define GENUG_ZEILEN 200000
#define MAX_BEISPIELE 24
#define KARTE 16                        /* Stelle 0 und die Adressbits 6 bis 20 */
#define MAX_HART 64

/* Ein Stück des Testbereichs mit allem, was über seinen Inhalt bekannt ist */
typedef struct Bereich {
    zeile_t *zeilen;
    size_t anzahl;
    uint64_t erste;             /* Nummer der ersten Zeile im gesamten Testbereich */
    uint64_t *stand;            /* Abschnitt 6: ein Bit je Zeile, welches der zwei Muster dort steht */
    uint64_t saat;              /* Startwert des Musters im ganzen Bereich, 0 = gemischt */
    uint64_t alt[2];            /* Startwerte dessen, was vorher dort stand, 0 = keiner */
    size_t hart[MAX_HART];      /* Stellen, die auch nach neuem Schreiben falsch bleiben: nur einmal melden */
    int hart_n;
} __attribute__((aligned(128))) Bereich;

typedef struct Arbeiter {
    Bereich *b;                 /* Bereich in dieser Phase, NULL bei einem Lastthread */
    zeile_t *klein;             /* 512 KB für die Abschnitte 1 und 2 */
    uint64_t zufall;
    int index, ram_index, cpu, kern, ccd;
    _Atomic uint64_t bytes;
} __attribute__((aligned(128))) Arbeiter;

typedef struct Phase {
    int art, runde, last, haelfte;
    unsigned nummer;
    uint64_t saat;
    double ende;
} Phase;

/* Was eine Untersuchung ergeben hat */
typedef struct Blick {
    int bits, woerter, wieder, hart;
    uint64_t leitungen;         /* betroffene Datenleitungen, über alle Takte zusammengefasst */
    unsigned gruppen, takte;    /* betroffene 8er-Gruppen und Takte des Bursts */
    uint64_t soll, ist, stelle;
} Blick;

typedef struct Buendel {
    int offen, abschnitt, last;
    double beginn, zuletzt;
    uint64_t leitungen;
    unsigned gruppen, takte;
} Buendel;

typedef struct Beispiel {
    double sekunden;
    int abschnitt, last, klasse, cpu, kanal;
    Blick b;
} Beispiel;

typedef struct Leitungen {
    unsigned ereignisse, einzeln, eine_gruppe;
    unsigned leitung[64], gruppe[8], takt[16];
} Leitungen;

static const double ANTEIL[ABSCHNITTE] = { 0.07, 0.07, 0.17, 0.17, 0.17, 0.17, 0.18 };

static atomic_int g_stopp, g_grund, g_fertig, g_genug, g_fremdlast;
static atomic_uint g_generation;
static Phase g_phase;
static Arbeiter g_arbeiter[MAX_THREADS];
static Bereich g_bereiche[MAX_THREADS];        /* je RAM-Thread einer, in jeder Phase eins weitergegeben */
static int g_threads, g_ram_threads, g_ccds, g_grosse_seiten, g_seiten_grund, g_bus = 32;
static double g_start, g_gesamt, g_vorbereitung;
static uint64_t g_bytes_gesamt, g_rechen_soll;
static double g_feld[2048] __attribute__((aligned(64)));
static unsigned g_takt;

static atomic_flag g_sperre = ATOMIC_FLAG_INIT;
static unsigned g_ereignisse[2][ABSCHNITTE][KLASSEN];
static uint64_t g_zeilen[KLASSEN];
static uint64_t g_abschnitt_zeilen;
static unsigned g_abschnitt_ereignisse;
static unsigned g_hart, g_wieder;
static Buendel g_buendel[KLASSEN];
static Beispiel g_beispiele[MAX_BEISPIELE];
static int g_beispiele_n;
static Leitungen g_leitungen[2];                /* 0 Lesen, 1 Schreiben */
static unsigned g_cpu[MAX_THREADS][5];          /* Ereignisse je Thread: Lesen, Schreiben, Befehl, Rechnen, Ring */
static uint64_t g_stellen[256];                 /* zuletzt bleibend falsche Stellen, um Wiederholungen zu erkennen */
static unsigned g_stellen_n;
static unsigned char g_karte[KARTE];
static int g_karte_da, g_karte_gilt;
static unsigned g_kanal[K_RECHNEN][4];          /* Ereignisse je Speicherkanal, nur mit --kanal und großen Seiten */
static double g_zeit[2][ABSCHNITTE];
static double g_gb[2][ABSCHNITTE];

static int g_runde, g_runden, g_abschnitt = -1, g_last;
static double g_fenster_beginn, g_fenster_ende;
static zeichen g_pfad_status[PFAD], g_pfad_neu[PFAD], g_pfad_stopp[PFAD], g_pfad_eigen[PFAD];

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

static void abgeben(void)
{
#ifdef _WIN32
    Sleep(0);
#else
    sched_yield();
#endif
}

/* ---------------------------------------------------------------- Testmuster
 * Wie im RAM-Test aus Zeilennummer und Startwert berechnet. Alle Schritte sind umkehrbar: Aus einem gelesenen Wort
 * lässt sich zurückrechnen, zu welcher Zeile es gehört. */

#define KONST 0x9E3779B97F4A7C15ull

static inline zeile_t muster(uint64_t zeile, uint64_t saat)
{
    const zeile_t spuren = { 0, 1, 2, 3, 4, 5, 6, 7 };
    zeile_t x = spuren + zeile * 8;
    x ^= saat;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    x += KONST;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return x;
}

static uint64_t misch(uint64_t x) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x; }
static uint64_t entmisch(uint64_t x)
{
    uint64_t y = x;
    for (int i = 0; i < 4; i++) y = x ^ (y << 17);
    x = y;
    for (int i = 0; i < 10; i++) y = x ^ (y >> 7);
    x = y;
    for (int i = 0; i < 5; i++) y = x ^ (y << 13);
    return y;
}
/* Ein einzelnes Wort des Musters, bewusst ohne Vektorbefehle: So fällt auf, wenn sich der Kern beim Vektor verrechnet. */
static uint64_t wort(uint64_t nummer, uint64_t saat) { return misch(misch(nummer ^ saat) + KONST); }
static uint64_t wort_nummer(uint64_t w, uint64_t saat) { return entmisch(entmisch(w) - KONST) ^ saat; }

/* Wie viele der acht Wörter gehören mit diesem Startwert zu ein und derselben Zeile? Nummern außerhalb des Testbereichs
   zählen nicht: Mit einem falschen Startwert kommt oft eine in sich stimmige, aber unmögliche Nummer heraus. */
static int passt_zu_zeile(const uint64_t z[8], uint64_t saat, uint64_t *zeile)
{
    uint64_t nr[8];
    int gueltig[8], bester = 0;
    for (int k = 0; k < 8; k++) {
        uint64_t n = wort_nummer(z[k], saat);
        gueltig[k] = (n & 7) == (uint64_t)k && (n >> 3) < g_bytes_gesamt / 64;
        nr[k] = n >> 3;
    }
    for (int k = 0; k < 8; k++) {
        if (!gueltig[k]) continue;
        int zahl = 0;
        for (int m = 0; m < 8; m++) zahl += gueltig[m] && nr[m] == nr[k];
        if (zahl > bester) { bester = zahl; *zeile = nr[k]; }
    }
    return bester;
}

static inline int gleich(zeile_t a, zeile_t b)
{
    union { zeile_t v; __m256i h[2]; } u;
    u.v = a ^ b;
    return _mm256_testz_si256(u.h[0], u.h[0]) & _mm256_testz_si256(u.h[1], u.h[1]);
}

/* Schreiben am Cache vorbei direkt in den Speicher */
static inline void strom(zeile_t *ziel, zeile_t wert)
{
    union { zeile_t v; __m256i h[2]; } u;
    u.v = wert;
    _mm256_stream_si256((__m256i *)ziel, u.h[0]);
    _mm256_stream_si256((__m256i *)ziel + 1, u.h[1]);
}

#define SPERRE() __asm__ volatile("" ::: "memory")

static inline void zeile_holen(const zeile_t *p, uint64_t z[8])
{
    SPERRE();
    _mm256_storeu_si256((__m256i *)z, _mm256_load_si256((const __m256i *)p));
    _mm256_storeu_si256((__m256i *)(z + 4), _mm256_load_si256((const __m256i *)p + 1));
}

static inline size_t folge(size_t k, size_t L, int art)
{
    size_t i = k;
    if (art & F_SPRUNG) {
        size_t f = k & ~(FENSTER - 1);
        if (f + FENSTER <= L) i = f | (((k - f) * SPRUNG) & (FENSTER - 1));
    }
    return (art & F_AB) ? L - 1 - i : i;
}

static inline void zaehlen(Arbeiter *a, uint64_t zeilen)
{
    atomic_fetch_add_explicit(&a->bytes, zeilen * 64, memory_order_relaxed);
}

static int gestoppt(void) { return atomic_load_explicit(&g_stopp, memory_order_relaxed); }
static int halt(void) { return gestoppt() || atomic_load_explicit(&g_genug, memory_order_relaxed); }
static int weiter(const Phase *ph) { return !halt() && jetzt() < ph->ende; }

/* Zum Prüfen lassen sich mit -DZSD_PRUEFEN Fehler einbauen (pruefhaken.h). Das ausgelieferte Programm enthält davon nichts. */
#ifdef ZSD_PRUEFEN
#  include "pruefhaken.h"
#else
#  define H_LESEN(a, i, z, erneut) ((void)0)
#  define H_SCHREIBEN(a, i, z) 1
#  define H_RECHNEN(a, wert) (wert)
#  define H_RING(a, i, z) ((void)0)
#  define H_RUHE(a) ((void)0)
#  define H_GROSS(da) (da)
#endif

/* ---------------------------------------------------------------- Fehler festhalten */

static void sperren(void) { while (atomic_flag_test_and_set_explicit(&g_sperre, memory_order_acquire)) _mm_pause(); }
static void freigeben(void) { atomic_flag_clear_explicit(&g_sperre, memory_order_release); }

static void buendel_schliessen(int klasse)
{
    Buendel *b = &g_buendel[klasse];
    if (!b->offen) return;
    b->offen = 0;
    if (klasse != K_LESEN_BIT && klasse != K_SCHREIB_BIT) return;
    Leitungen *l = &g_leitungen[klasse == K_SCHREIB_BIT];
    l->ereignisse++;
    if (__builtin_popcountll(b->leitungen) == 1) l->einzeln++;
    if (__builtin_popcount(b->gruppen) == 1) l->eine_gruppe++;
    for (int k = 0; k < 64; k++) if ((b->leitungen >> k) & 1) l->leitung[k]++;
    for (int k = 0; k < 8; k++) if ((b->gruppen >> k) & 1) l->gruppe[k]++;
    for (int k = 0; k < 16; k++) if ((b->takte >> k) & 1) l->takt[k]++;
}

/* Speicherkanal einer Stelle des Testbereichs, -1 ohne Zuordnung. Jeder Bereich beginnt auf einer 2-MB-Grenze, deshalb sind die
   unteren 21 Bits der Stelle die der Adresse. */
static int kanal_von(uint64_t stelle)
{
    if (!g_karte_gilt) return -1;
    int k = g_karte[0];
    for (int b = 1; b < KARTE; b++) if ((stelle >> (b + 5)) & 1) k ^= g_karte[b];
    return k;
}

/* Spalte in g_cpu, -1 für Fehler, die nichts über den Kern sagen */
static const int SPALTE[KLASSEN] = { 0, 2, 1, 2, 2, 2, -1, 3, 4, 4 };

static void melden(Arbeiter *a, int klasse, const Blick *v)
{
    const double t = jetzt();
    sperren();
    const int ab = g_abschnitt < 0 ? 0 : g_abschnitt, last = g_last;
    Buendel *b = &g_buendel[klasse];
    const int neu = !b->offen || t - b->zuletzt > BUENDEL || t - b->beginn > BUENDEL_LANG;
    if (neu) {
        buendel_schliessen(klasse);
        memset(b, 0, sizeof *b);
        b->offen = 1;
        b->beginn = t;
        g_ereignisse[last][ab][klasse]++;
        g_abschnitt_ereignisse++;
        if (SPALTE[klasse] >= 0) g_cpu[a->index][SPALTE[klasse]]++;
        const int kanal = klasse < K_RECHNEN ? kanal_von(v->stelle) : -1;
        if (kanal >= 0) g_kanal[klasse][kanal]++;
        if (g_beispiele_n < MAX_BEISPIELE) {
            Beispiel *e = &g_beispiele[g_beispiele_n++];
            e->sekunden = t - g_start;
            e->abschnitt = ab;
            e->last = last;
            e->klasse = klasse;
            e->cpu = a->cpu;
            e->kanal = kanal;
            e->b = *v;
        }
    }
    b->zuletzt = t;
    b->leitungen |= v->leitungen;
    b->gruppen |= v->gruppen;
    b->takte |= v->takte;
    g_zeilen[klasse]++;
    g_abschnitt_zeilen++;
    if (v->hart) g_hart++;
    if (g_abschnitt_ereignisse >= GENUG_EREIGNISSE || g_abschnitt_zeilen >= GENUG_ZEILEN) atomic_store(&g_genug, 1);
    freigeben();
}

/* War dieselbe Zeile schon einmal falsch? Bei Hunderten Millionen Zeilen ist das kein Zufall: Dort sind die Zellen schwach. */
static int stelle_bekannt(uint64_t zeile)
{
    int da = 0;
    sperren();
    unsigned n = g_stellen_n < 256 ? g_stellen_n : 256;
    for (unsigned k = 0; k < n && !da; k++) da = g_stellen[k] == zeile;
    if (da) g_wieder++; else g_stellen[g_stellen_n++ % 256] = zeile;
    freigeben();
    return da;
}

static void vermessen(const uint64_t ist[8], const uint64_t soll[8], Blick *v)
{
    uint64_t d[8];
    uint8_t byte[64];
    const int breite = g_bus / 8;
    for (int k = 0; k < 8; k++) {
        d[k] = ist[k] ^ soll[k];
        if (!d[k]) continue;
        if (!v->woerter++) { v->soll = soll[k]; v->ist = ist[k]; }
        v->bits += __builtin_popcountll(d[k]);
    }
    memcpy(byte, d, 64);
    for (int k = 0; k < 64; k++) {
        if (!byte[k]) continue;
        v->leitungen |= (uint64_t)byte[k] << (k % breite * 8);
        v->gruppen |= 1u << (k % breite);
        v->takte |= 1u << (k / breite);
    }
}

/* Datensalat: Im Mittel ist jedes zweite der 512 Bits falsch, in allen Gruppen. */
static int ganze_zeile(const Blick *v) { return v->bits >= 160 && v->gruppen == (1u << (g_bus / 8)) - 1; }

static void fehler_untersuchen(Arbeiter *a, size_t i, const zeile_t *gelesen, uint64_t saat, const uint64_t alt[2], int zustand)
{
    Bereich *b = a->b;
    for (int k = 0; k < b->hart_n; k++) if (b->hart[k] == i) return;
    uint64_t erst[8], soll[8], r[8][8];
    const uint64_t zeile = b->erste + i;
    Blick v = { 0 };
    memcpy(erst, gelesen, 64);
    for (int k = 0; k < 8; k++) soll[k] = wort(zeile * 8 + (uint64_t)k, saat);
    v.stelle = zeile * 64;
    /* Die gelesenen Daten stimmen: Der Kern hat sich beim Vergleichsmuster verrechnet oder falsch verglichen. */
    if (!memcmp(erst, soll, 64)) { melden(a, K_RECHNEN, &v); return; }

    zeile_t *p = &b->zeilen[i];
    for (int k = 0; k < 8; k++) {
        _mm_clflush(p);
        _mm_mfence();
        zeile_holen(p, r[k]);
        H_LESEN(a, i, r[k], 1);
        v.wieder += !memcmp(r[k], soll, 64);
    }
    int haeufig = 0, bester = 0;
    for (int k = 0; k < 8; k++) {
        if (!memcmp(r[k], soll, 64)) continue;
        int zahl = 0;
        for (int m = 0; m < 8; m++) zahl += !memcmp(r[k], r[m], 64);
        if (zahl > haeufig) { haeufig = zahl; bester = k; }
    }
    const int bleibt = v.wieder <= 2 && haeufig >= 5;
    const uint64_t *inhalt = bleibt ? r[bester] : erst;
    vermessen(inhalt, soll, &v);
    uint64_t woher = 0;
    const int fremd = passt_zu_zeile(inhalt, saat, &woher) >= 6 && woher != zeile;
    if (!bleibt) {
        melden(a, fremd ? K_FREMD : ganze_zeile(&v) ? K_LESEN_ZEILE : K_LESEN_BIT, &v);
        return;
    }
    int klasse, noch_alt = 0, woanders = fremd;
    for (int k = 0; k < 2 && zustand == Z_FRISCH; k++) {
        if (!alt[k] || alt[k] == saat || passt_zu_zeile(inhalt, alt[k], &woher) < 6) continue;
        if (woher == zeile) noch_alt = 1; else woanders = 1;
    }
    if (noch_alt) klasse = K_SCHREIB_ALT;
    else if (woanders) klasse = K_FREMD;
    else if (ganze_zeile(&v)) klasse = K_SCHREIB_ZEILE;
    else klasse = stelle_bekannt(zeile) || zustand != Z_FRISCH ? K_HALTEN : K_SCHREIB_BIT;
    /* Neu schreiben und nachsehen. Bleibt es falsch, ist die Stelle fest: einmal melden, dann nicht mehr. */
    int noch = 0;
    for (int k = 0; k < 2; k++) {
        strom(p, muster(zeile, saat));
        _mm_sfence();
        _mm_clflush(p);
        _mm_mfence();
        zeile_holen(p, r[0]);
        H_LESEN(a, i, r[0], 1);
        noch += memcmp(r[0], soll, 64) != 0;
    }
    if (noch == 2) {
        v.hart = 1;
        if (klasse == K_SCHREIB_BIT) klasse = K_HALTEN;
        if (b->hart_n < MAX_HART) b->hart[b->hart_n++] = i;
    }
    melden(a, klasse, &v);
}

/* ---------------------------------------------------------------- Durchgänge über den eigenen Bereich */

#define HALT(k) if (((k) & 0x3FFF) == 0 && halt()) return 0

static int fuellen(Arbeiter *a, uint64_t saat, int art)
{
    Bereich *b = a->b;
    zeile_t *p = b->zeilen;
    const size_t L = b->anzahl;
    const uint64_t g0 = b->erste;
    /* Was vorher dort stand, erkennt später einen verlorenen Schreibbefehl. */
    if (b->saat) { b->alt[0] = b->saat; b->alt[1] = 0; }
    b->saat = 0;
    for (size_t k = 0; k < L; k++) {
        size_t i = folge(k, L, art);
        zeile_t w = muster(g0 + i, saat);
        if (H_SCHREIBEN(a, i, w)) strom(&p[i], w);
        if ((k & 0x3FFF) == 0 && halt()) { b->alt[1] = saat; return 0; }
    }
    _mm_sfence();
    b->saat = saat;
    zaehlen(a, L);
    return 1;
}

static int pruefen(Arbeiter *a, int art, int zustand)
{
    Bereich *b = a->b;
    zeile_t *p = b->zeilen;
    const size_t L = b->anzahl;
    const uint64_t g0 = b->erste, saat = b->saat;
    if (!saat) return 0;
    for (size_t k = 0; k < L; k++) {
        if ((art & F_SPRUNG) && k + VORAUS < L) _mm_prefetch((const char *)&p[folge(k + VORAUS, L, art)], _MM_HINT_T0);
        size_t i = folge(k, L, art);
        zeile_t g = p[i];
        H_LESEN(a, i, g, 0);
        zeile_t e = muster(g0 + i, saat);
        if (!gleich(g, e)) fehler_untersuchen(a, i, &g, saat, b->alt, zustand);
        HALT(k);
    }
    zaehlen(a, L);
    return 1;
}

static uint64_t neue_saat(const Arbeiter *a, const Phase *ph, uint64_t p)
{
    return (ph->saat ^ ((uint64_t)(a->index + 1) * 0xA0761D6478BD642Full)) + p * 0xD1B54A32D192ED03ull;
}
/* Reihenfolge im Wechsel, von Thread zu Thread versetzt: Ein Teil hält den Datenbus voll, der andere öffnet ständig neue Zeilen. */
static int reihe(const Arbeiter *a, uint64_t p) { return (int)((p + (uint64_t)a->ram_index) & 3); }

static void lesen_lauf(Arbeiter *a, const Phase *ph)
{
    if (!fuellen(a, neue_saat(a, ph, 0), F_AUF) || !pruefen(a, F_AUF, Z_FRISCH)) return;
    for (uint64_t p = 0; weiter(ph); p++) if (!pruefen(a, reihe(a, p), Z_GEPRUEFT)) return;
}

static void schreiben_lauf(Arbeiter *a, const Phase *ph)
{
    for (uint64_t p = 0; weiter(ph); p++)
        if (!fuellen(a, neue_saat(a, ph, p + 1), reihe(a, p)) || !pruefen(a, reihe(a, p), Z_FRISCH)) return;
}

/* Kreuz und quer: Zeile lesen, prüfen und mit dem jeweils anderen von zwei Mustern neu beschreiben. Geht ein Schreibbefehl
   verloren, steht beim nächsten Besuch noch das alte Muster da. */
static void befehle_lauf(Arbeiter *a, const Phase *ph)
{
    enum { V = 16 };
    Bereich *b = a->b;
    zeile_t *p = b->zeilen;
    const size_t L = b->anzahl;
    const uint64_t g0 = b->erste;
    const uint64_t s[2] = { neue_saat(a, ph, 0), neue_saat(a, ph, 1) };
    if (!fuellen(a, s[0], F_AUF) || !pruefen(a, F_AUF, Z_FRISCH)) return;
    b->saat = 0;    /* ab jetzt stehen zwei Muster gemischt im Bereich */
    b->alt[0] = s[0];
    b->alt[1] = s[1];
    memset(b->stand, 0, (L + 63) / 64 * 8);
    size_t ring[V];
    uint64_t r = a->zufall;
    for (int k = 0; k < V; k++) {
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        ring[k] = (size_t)(((unsigned __int128)r * L) >> 64);
        _mm_prefetch((const char *)&p[ring[k]], _MM_HINT_T0);
    }
    for (size_t k = 0;; k++) {
        if ((k & 0x3FFF) == 0) {
            if (k) zaehlen(a, 2 * 0x4000);
            if (!weiter(ph)) break;
        }
        size_t i = ring[k % V];
        int m = (int)((b->stand[i >> 6] >> (i & 63)) & 1);
        zeile_t g = p[i];
        H_LESEN(a, i, g, 0);
        if (!gleich(g, muster(g0 + i, s[m]))) fehler_untersuchen(a, i, &g, s[m], b->alt, Z_FRISCH);
        zeile_t w = muster(g0 + i, s[1 - m]);
        if (H_SCHREIBEN(a, i, w)) strom(&p[i], w);
        b->stand[i >> 6] ^= 1ull << (i & 63);
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        size_t j = (size_t)(((unsigned __int128)r * L) >> 64);
        ring[k % V] = j;
        _mm_prefetch((const char *)&p[j], _MM_HINT_T0);
    }
    _mm_sfence();
    a->zufall = r;
    if (halt()) return;
    /* Zum Schluss alles prüfen: Ein Schreibzugriff an die falsche Adresse fällt erst hier auf. */
    for (size_t i = 0; i < L; i++) {
        int m = (int)((b->stand[i >> 6] >> (i & 63)) & 1);
        zeile_t g = p[i];
        H_LESEN(a, i, g, 0);
        if (!gleich(g, muster(g0 + i, s[m]))) fehler_untersuchen(a, i, &g, s[m], b->alt, Z_FRISCH);
        if ((i & 0x3FFF) == 0 && halt()) return;
    }
    zaehlen(a, L);
}

static void halten_lauf(Arbeiter *a, const Phase *ph)
{
    if (((a->ram_index ^ ph->haelfte) & 1) && g_ram_threads > 1) {
        /* Last für die anderen: abwechselnd schreiben und lesen */
        schreiben_lauf(a, ph);
        return;
    }
    if (!fuellen(a, neue_saat(a, ph, 0), F_AUF)) return;
    double t = jetzt();
    if (!pruefen(a, F_AUF, Z_FRISCH)) return;
    double braucht = (jetzt() - t) * 1.5;
    while (weiter(ph) && jetzt() < ph->ende - braucht) schlafen_ms(20);
    H_RUHE(a);
    if (!halt()) pruefen(a, F_AUF, Z_RUHE);
}

/* ---------------------------------------------------------------- Rechenkerne und Ring */

/* Zwölf unabhängige FMA-Ketten über 16 KB im L1-Cache. Das Ergebnis ist auf jedem Kern auf das Bit gleich. */
static uint64_t rechnen(void)
{
    const double *f = g_feld;
    const __m256d k = _mm256_set1_pd(0.99999);
    __m256d x[12];
    for (int n = 0; n < 12; n++) x[n] = _mm256_set1_pd(1.0 + n * 0.0625);
    __m256d a = x[0], b = x[1], c = x[2], d = x[3], e = x[4], g = x[5], h = x[6], i = x[7], j = x[8], l = x[9], m = x[10], o = x[11];
    SPERRE();
    for (int r = 0; r < 200; r++) {
        for (size_t s = 0; s + 48 <= 2048; s += 48) {
            const double *q = f + s;
            a = _mm256_fmadd_pd(a, k, _mm256_loadu_pd(q)); b = _mm256_fmadd_pd(b, k, _mm256_loadu_pd(q + 4));
            c = _mm256_fmadd_pd(c, k, _mm256_loadu_pd(q + 8)); d = _mm256_fmadd_pd(d, k, _mm256_loadu_pd(q + 12));
            e = _mm256_fmadd_pd(e, k, _mm256_loadu_pd(q + 16)); g = _mm256_fmadd_pd(g, k, _mm256_loadu_pd(q + 20));
            h = _mm256_fmadd_pd(h, k, _mm256_loadu_pd(q + 24)); i = _mm256_fmadd_pd(i, k, _mm256_loadu_pd(q + 28));
            j = _mm256_fmadd_pd(j, k, _mm256_loadu_pd(q + 32)); l = _mm256_fmadd_pd(l, k, _mm256_loadu_pd(q + 36));
            m = _mm256_fmadd_pd(m, k, _mm256_loadu_pd(q + 40)); o = _mm256_fmadd_pd(o, k, _mm256_loadu_pd(q + 44));
        }
    }
    x[0] = a; x[1] = b; x[2] = c; x[3] = d; x[4] = e; x[5] = g; x[6] = h; x[7] = i; x[8] = j; x[9] = l; x[10] = m; x[11] = o;
    uint64_t z[48], s = 0;
    memcpy(z, x, sizeof z);
    for (int n = 0; n < 48; n++) s = misch(s ^ z[n]) + KONST;
    return s;
}

static void rechnen_pruefen(Arbeiter *a)
{
    uint64_t s = H_RECHNEN(a, rechnen());
    if (s == g_rechen_soll) return;
    Blick v = { 0 };
    v.soll = g_rechen_soll;
    v.ist = s;
    melden(a, K_RECHNEN, &v);
}

static void last_lauf(Arbeiter *a, const Phase *ph)
{
    while (weiter(ph)) {
        if (!ph->last || atomic_load_explicit(&g_fremdlast, memory_order_relaxed)) schlafen_ms(20);
        else for (int k = 0; k < 40; k++) rechnen_pruefen(a);
    }
}

static void klein_fehler(Arbeiter *a, int klasse, const zeile_t *gelesen, uint64_t zeile, uint64_t saat)
{
    uint64_t ist[8], soll[8];
    Blick v = { 0 };
    memcpy(ist, gelesen, 64);
    for (int k = 0; k < 8; k++) soll[k] = wort(zeile * 8 + (uint64_t)k, saat);
    vermessen(ist, soll, &v);
    melden(a, v.bits ? klasse : K_RECHNEN, &v);
}

static void kern_lauf(Arbeiter *a, const Phase *ph)
{
    const size_t H = KLEIN_ZEILEN / 2;
    zeile_t *x = a->klein, *y = x + H;
    for (uint64_t p = 0; weiter(ph); p++) {
        for (int k = 0; k < 40; k++) rechnen_pruefen(a);
        const uint64_t saat = neue_saat(a, ph, p);
        for (size_t i = 0; i < H; i++) x[i] = muster(i, saat);
        SPERRE();
        for (size_t i = 0; i < H; i++) y[i] = x[i];
        SPERRE();
        for (size_t i = 0; i < H; i++) {
            zeile_t g = y[i];
            if (!gleich(g, muster(i, saat))) { klein_fehler(a, K_RECHNEN, &g, i, saat); if (halt()) return; }
        }
        zaehlen(a, 3 * H);
    }
}

static atomic_int g_b_zahl;
static atomic_uint g_b_stand;
static int g_ring_ende;

/* Alle Threads treffen sich. Der letzte entscheidet für alle, ob der Abschnitt zu Ende ist. */
static void treffpunkt(const Phase *ph)
{
    unsigned s = atomic_load_explicit(&g_b_stand, memory_order_acquire);
    if (atomic_fetch_add_explicit(&g_b_zahl, 1, memory_order_acq_rel) == g_threads - 1) {
        g_ring_ende = !weiter(ph);
        atomic_store_explicit(&g_b_zahl, 0, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_b_stand, 1, memory_order_release);
        return;
    }
    for (unsigned n = 0; atomic_load_explicit(&g_b_stand, memory_order_acquire) == s; n++) {
        if (n < 4000) _mm_pause(); else abgeben();
    }
}

static void ring_lauf(Arbeiter *a, const Phase *ph)
{
    if (g_threads < 2) return;
    const size_t L = KLEIN_ZEILEN / 2;
    for (uint64_t d = 0;; d++) {
        const uint64_t eigene = neue_saat(a, ph, d);
        for (size_t i = 0; i < L; i++) a->klein[i] = muster(i, eigene);
        SPERRE();
        treffpunkt(ph);
        /* Jeder zweite Austausch geht über die halbe Thread-Zahl, bei zwei CCDs also hinüber zum anderen. */
        size_t weite = d & 1 ? (size_t)g_threads / 2 : 1 + (size_t)(d / 2) % ((size_t)g_threads - 1);
        const Arbeiter *b = &g_arbeiter[((size_t)a->index + weite) % (size_t)g_threads];
        const uint64_t saat = neue_saat(b, ph, d);
        for (size_t i = 0; i < L; i++) {
            zeile_t g = b->klein[i];
            H_RING(a, i, g);
            if (!gleich(g, muster(i, saat))) klein_fehler(a, a->ccd == b->ccd ? K_RING : K_IF, &g, i, saat);
        }
        zaehlen(a, 2 * L);
        treffpunkt(ph);
        if (g_ring_ende) return;
    }
}

/* ---------------------------------------------------------------- Arbeiter */

static void phase_laufen(Arbeiter *a, const Phase *ph)
{
    /* Die Bereiche wandern von Phase zu Phase zum nächsten Thread. So bleibt ein Fehler, der an einem Kern liegt, bei diesem
       Kern, und einer, der an einer Stelle im RAM liegt, wandert mit der Stelle. */
    if (a->ram_index >= 0) a->b = &g_bereiche[((unsigned)a->ram_index + ph->nummer) % (unsigned)g_ram_threads];
    if (ph->art == PH_VORBEREITUNG) {
        for (size_t i = 0; i < KLEIN_ZEILEN; i++) a->klein[i] = muster(i, 1);
        if (a->b) fuellen(a, neue_saat(a, ph, 0), F_AUF);
        return;
    }
    if (ph->art == AB_KERN) { kern_lauf(a, ph); return; }
    if (ph->art == AB_RING) { ring_lauf(a, ph); return; }
    if (!a->b) { last_lauf(a, ph); return; }
    switch (ph->art) {
    case AB_LESEN: lesen_lauf(a, ph); break;
    case AB_SCHREIBEN: schreiben_lauf(a, ph); break;
    case AB_WECHSEL: if ((a->ram_index ^ ph->haelfte) & 1) schreiben_lauf(a, ph); else lesen_lauf(a, ph); break;
    case AB_BEFEHLE: befehle_lauf(a, ph); break;
    case AB_HALTEN: halten_lauf(a, ph); break;
    }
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

static char g_puffer[24576];
static size_t g_puffer_n;
static void an(const char *form, ...)
{
    va_list l;
    va_start(l, form);
    int n = vsnprintf(g_puffer + g_puffer_n, sizeof g_puffer - g_puffer_n, form, l);
    va_end(l);
    if (n > 0 && g_puffer_n + (size_t)n < sizeof g_puffer) g_puffer_n += (size_t)n;
}
static void an_zahlen(const char *name, const unsigned *z, int n)
{
    an("\"%s\":[", name);
    for (int i = 0; i < n; i++) an(i ? ",%u" : "%u", z[i]);
    an("]");
}

static uint64_t bytes_bisher(void)
{
    uint64_t s = 0;
    for (int i = 0; i < g_threads; i++) s += atomic_load_explicit(&g_arbeiter[i].bytes, memory_order_relaxed);
    return s;
}

static int status_schreiben(const char *zustand, const char *meldung, int versuche)
{
    const double t = jetzt();
    double anteil = 0;
    if (g_fenster_ende > g_fenster_beginn) {
        anteil = (t - g_fenster_beginn) / (g_fenster_ende - g_fenster_beginn);
        if (anteil < 0) anteil = 0;
        if (anteil > 1) anteil = 1;
    }
    sperren();
    g_puffer_n = 0;
    an("{\"version\":\"%s\",\"pid\":%lu,\"takt\":%u,\"zustand\":\"%s\",\"meldung\":%s%s%s,", VERSION, prozess_id(), ++g_takt, zustand,
       meldung ? "\"" : "", meldung ? meldung : "null", meldung ? "\"" : "");
    an("\"runde\":%d,\"runden\":%d,\"abschnitt\":%d,\"last\":%s,\"anteil\":%.3f,\"sekunden\":%.1f,\"gesamtSekunden\":%.0f,\"vorbereitungSekunden\":%.1f,",
       g_runde, g_runden, g_abschnitt + 1, g_last ? "true" : "false", anteil, g_start > 0 ? t - g_start : 0, g_gesamt, g_vorbereitung);
    an("\"threads\":%d,\"ramThreads\":%d,\"fremdlast\":%s,\"ccds\":%d,\"mbImTest\":%llu,\"bus\":%d,\"grosseSeiten\":%s,\"seitenGrund\":%s,",
       g_threads, g_ram_threads, atomic_load(&g_fremdlast) ? "true" : "false", g_ccds, (unsigned long long)(g_bytes_gesamt / MB), g_bus, g_grosse_seiten ? "true" : "false",
       g_seiten_grund == 1 ? "\"recht\"" : g_seiten_grund == 2 ? "\"speicher\"" : "null");
    /* Zeit und Menge je Last (0 ohne, 1 mit) und Abschnitt */
    an("\"zeit\":[");
    for (int l = 0; l < 2; l++) { an(l ? ",[" : "["); for (int s = 0; s < ABSCHNITTE; s++) an(s ? ",%.1f" : "%.1f", g_zeit[l][s]); an("]"); }
    an("],\"gb\":[");
    for (int l = 0; l < 2; l++) { an(l ? ",[" : "["); for (int s = 0; s < ABSCHNITTE; s++) an(s ? ",%.0f" : "%.0f", g_gb[l][s]); an("]"); }
    an("],\"ereignisse\":[");
    for (int l = 0; l < 2; l++) {
        an(l ? ",[" : "[");
        for (int s = 0; s < ABSCHNITTE; s++) {
            an(s ? ",[" : "[");
            for (int k = 0; k < KLASSEN; k++) an(k ? ",%u" : "%u", g_ereignisse[l][s][k]);
            an("]");
        }
        an("]");
    }
    an("],\"zeilen\":[");
    for (int k = 0; k < KLASSEN; k++) an(k ? ",%llu" : "%llu", (unsigned long long)g_zeilen[k]);
    an("],\"fest\":%u,\"wieder\":%u,", g_hart, g_wieder);
    for (int s = 0; s < 2; s++) {
        const Leitungen *x = &g_leitungen[s];
        an("\"%s\":{\"ereignisse\":%u,\"einzeln\":%u,\"eineGruppe\":%u,", s ? "schreiben" : "lesen", x->ereignisse, x->einzeln, x->eine_gruppe);
        an_zahlen("leitungen", x->leitung, g_bus); an(",");
        an_zahlen("gruppen", x->gruppe, g_bus / 8); an(",");
        an_zahlen("takte", x->takt, 512 / g_bus); an("},");
    }
    /* Je Prozessor mit Ereignissen: Nummer, Lesen, Schreiben, Befehl, Rechnen, Ring */
    an("\"cpus\":[");
    int erster = 1;
    for (int i = 0; i < g_threads; i++) {
        const unsigned *c = g_cpu[i];
        if (!(c[0] | c[1] | c[2] | c[3] | c[4])) continue;
        an("%s[%d,%u,%u,%u,%u,%u]", erster ? "" : ",", g_arbeiter[i].cpu, c[0], c[1], c[2], c[3], c[4]);
        erster = 0;
    }
    /* Ereignisse je Fehlerart und Speicherkanal, null ohne Zuordnung */
    an("],\"kanaele\":%s", g_karte_gilt ? "[" : "null");
    for (int k = 0; k < K_RECHNEN && g_karte_gilt; k++) an("%s[%u,%u,%u,%u]", k ? "," : "", g_kanal[k][0], g_kanal[k][1], g_kanal[k][2], g_kanal[k][3]);
    an("%s,\"beispiele\":[", g_karte_gilt ? "]" : "");
    for (int i = 0; i < g_beispiele_n; i++) {
        const Beispiel *e = &g_beispiele[i];
        an("%s{\"sekunden\":%.1f,\"abschnitt\":%d,\"last\":%s,\"klasse\":%d,\"cpu\":%d,\"bits\":%d,\"wieder\":%d,\"fest\":%s,"
           "\"leitungen\":\"%llX\",\"takte\":\"%X\",\"stelle\":%llu,\"kanal\":%d,\"soll\":\"%016llX\",\"ist\":\"%016llX\"}", i ? "," : "",
           e->sekunden, e->abschnitt + 1, e->last ? "true" : "false", e->klasse, e->cpu, e->b.bits, e->b.wieder, e->b.hart ? "true" : "false",
           (unsigned long long)e->b.leitungen, e->b.takte, (unsigned long long)e->b.stelle, e->kanal, (unsigned long long)e->b.soll, (unsigned long long)e->b.ist);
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
        if (!gestoppt() && datei_da(g_pfad_stopp)) {
            atomic_store(&g_grund, GRUND_ABBRUCH);
            atomic_store(&g_stopp, 1);
        }
        if (atomic_load(&g_fremdlast) && datei_da(g_pfad_eigen)) atomic_store(&g_fremdlast, 0);
    }
    if (t - g_letzte_ausgabe >= 0.5) {
        g_letzte_ausgabe = t;
        status_schreiben(g_start > 0 ? "laeuft" : "vorbereitung", NULL, 3);
    }
}

/* Gibt die Phase an alle Threads und wartet, bis jeder sie beendet hat. */
static void phase_alle(int art, int haelfte, double ende)
{
    static uint64_t saat = 0x6A09E667F3BCC909ull;
    saat = saat * 6364136223846793005ull + 1442695040888963407ull;
    g_phase.art = art;
    g_phase.nummer++;
    g_phase.runde = g_runde;
    g_phase.last = g_last;
    g_phase.haelfte = haelfte;
    g_phase.saat = saat | 1;
    g_phase.ende = ende;
    atomic_store_explicit(&g_fertig, 0, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_generation, 1, memory_order_release);
    while (atomic_load_explicit(&g_fertig, memory_order_acquire) < g_threads) {
        schlafen_ms(20);
        bedienen();
    }
}

static void abschnitt_laufen(int ab, double dauer)
{
    const double t0 = jetzt();
    const uint64_t b0 = bytes_bisher();
    sperren();
    g_abschnitt = ab;
    g_abschnitt_ereignisse = 0;
    g_abschnitt_zeilen = 0;
    freigeben();
    atomic_store(&g_genug, 0);
    g_fenster_beginn = t0;
    g_fenster_ende = t0 + dauer;
    const int teile = ab == AB_WECHSEL || ab == AB_HALTEN ? 2 : 1;
    for (int h = 0; h < teile && !halt(); h++) phase_alle(ab, h, t0 + dauer * (h + 1) / teile);
    sperren();
    for (int k = 0; k < KLASSEN; k++) buendel_schliessen(k);
    g_zeit[g_last][ab] += jetzt() - t0;
    g_gb[g_last][ab] += (double)(bytes_bisher() - b0) / 1e9;
    freigeben();
}

static void bereiche_freigeben(void)
{
    for (int i = 0; i < g_ram_threads; i++) {
        if (g_bereiche[i].zeilen) speicher_frei(g_bereiche[i].zeilen, g_bereiche[i].anzahl * 64);
        g_bereiche[i].zeilen = NULL;
    }
}

/* Teilt den Testbereich gleichmäßig auf die RAM-Threads auf, je Thread ein Vielfaches von 2 MB. */
static int bereiche_anlegen(uint64_t bytes, int gross)
{
    uint64_t je = bytes / (uint64_t)g_ram_threads / (2 * MB) * (2 * MB);
    if (je < 2 * MB) return 0;
    for (int i = 0; i < g_ram_threads; i++) {
        Bereich *b = &g_bereiche[i];
        b->zeilen = speicher_holen((size_t)je, gross);
        if (!b->zeilen) { bereiche_freigeben(); return 0; }
        b->anzahl = (size_t)(je / 64);
        b->erste = (uint64_t)i * (je / 64);
    }
    g_bytes_gesamt = je * (uint64_t)g_ram_threads;
    return 1;
}

/* Sollwert der Rechnung: Jeder Kern rechnet einmal, das häufigste Ergebnis gilt. */
static uint64_t g_probe[MAX_THREADS];
static void soll_bestimmen(void)
{
    int bester = 0;
    for (int i = 0; i < 5; i++) g_probe[i] = rechnen();
    for (int i = 0; i < 5; i++) {
        int zahl = 0;
        for (int k = 0; k < 5; k++) zahl += g_probe[i] == g_probe[k];
        if (zahl > bester) { bester = zahl; g_rechen_soll = g_probe[i]; }
    }
}

/* „0,1,10“ als Maske, 0 bei einem Schreibfehler */
static uint64_t cpus_aus_text(const zeichen *t)
{
    uint64_t maske = 0;
    while (*t) {
        int zahl = 0, ziffern = 0;
        for (; *t >= TX('0') && *t <= TX('9') && ziffern < 3; t++, ziffern++) zahl = zahl * 10 + (int)(*t - TX('0'));
        if (!ziffern || zahl > 63 || (*t && *t != TX(','))) return 0;
        maske |= 1ull << zahl;
        if (*t && !*++t) return 0;
    }
    return maske;
}

/* 16 Ziffern von 0 bis 3 */
static int karte_aus_text(const zeichen *t)
{
    if (text_laenge(t) != KARTE) return 0;
    for (int i = 0; i < KARTE; i++) {
        if (t[i] < TX('0') || t[i] > TX('3')) return 0;
        g_karte[i] = (unsigned char)(t[i] - TX('0'));
    }
    return 1;
}

/* Hilfe beim Messen der Zuordnung. Jede Eingabezeile nennt eine Stelle in der 2-MB-Seite und die Zahl der Runden. Eine Runde
   schreibt diese eine Cachezeile in jeder Seite einmal, am Cache vorbei. Gezählt wird außerhalb, dieses Programm hat keinen
   Zugriff auf den Speichercontroller. */
static int karte_lauf(double wunsch)
{
    if (!(wunsch >= 128 && wunsch <= 4096)) return 4;
    if (!H_GROSS(sperrrecht_holen())) { puts("recht"); return 3; }
    size_t seiten = (size_t)wunsch;
    char *p = NULL;
    for (; seiten >= 128 && !(p = speicher_holen(seiten * 2 * MB, 1)); seiten /= 2) ;
    if (!p) { puts("speicher"); return 3; }
    printf("bereit %u\n", (unsigned)seiten);
    fflush(stdout);
    char eingabe[64];
    while (fgets(eingabe, sizeof eingabe, stdin)) {
        unsigned stelle, runden;
        if (sscanf(eingabe, "%u %u", &stelle, &runden) != 2 || stelle >= 2 * MB || stelle % 64 || runden < 1 || runden > 512) break;
        for (unsigned r = 0; r < runden; r++) {
            for (size_t k = 0; k < seiten; k++) strom((zeile_t *)(p + k * 2 * MB + stelle), muster(k, stelle + r + 1));
            _mm_sfence();
        }
        puts("ok");
        fflush(stdout);
    }
    speicher_frei(p, seiten * 2 * MB);
    return 0;
}

static int stoerung(const char *text)
{
    status_schreiben("stoerung", text, 50);
    return 3;
}

#ifdef _WIN32
int wmain(int argc, wchar_t **argv)
#else
int main(int argc, char **argv)
#endif
{
    const zeichen *status = NULL;
    double minuten = 12, runden = 2, reserve_mb = -1, mb = -1, threads = -1, bus = 32, nachlauf = 0, karte = 0;
    uint64_t last_cpus = 0;
    if ((argc - 1) % 2) return 4;
    for (int i = 1; i < argc; i += 2) {
        const zeichen *o = argv[i], *w = argv[i + 1];
        if (text_gleich(o, TX("--status"))) status = w;
        else if (text_gleich(o, TX("--minuten"))) minuten = text_zahl(w);
        else if (text_gleich(o, TX("--runden"))) runden = text_zahl(w);
        else if (text_gleich(o, TX("--bus"))) bus = text_zahl(w);
        else if (text_gleich(o, TX("--reserve-mb"))) reserve_mb = text_zahl(w);
        else if (text_gleich(o, TX("--last-cpus"))) { if (!(last_cpus = cpus_aus_text(w))) return 4; }
        else if (text_gleich(o, TX("--fremdlast"))) atomic_store(&g_fremdlast, text_zahl(w) == 1);
        else if (text_gleich(o, TX("--nachlauf"))) nachlauf = text_zahl(w);
        else if (text_gleich(o, TX("--kanal"))) { if (!(g_karte_da = karte_aus_text(w))) return 4; }
        else if (text_gleich(o, TX("--karte"))) karte = text_zahl(w);
        else if (text_gleich(o, TX("--mb"))) mb = text_zahl(w);
        else if (text_gleich(o, TX("--threads"))) threads = text_zahl(w);
#ifdef ZSD_PRUEFEN
        else if (haken_option(o, w)) continue;
#endif
        else return 4;
    }
    if (karte != 0 && argc == 3) { plattform_vorbereiten(); return karte_lauf(karte); }
    if (!status || text_laenge(status) + 8 >= PFAD || runden < 1 || runden > 99 || minuten < 0.05 || minuten > 1440 || !(nachlauf >= 0 && nachlauf <= 86400)) return 4;
    if (bus != 32 && bus != 64) return 4;
    size_t l = text_laenge(status);
    memcpy(g_pfad_status, status, (l + 1) * sizeof(zeichen));
    memcpy(g_pfad_neu, status, l * sizeof(zeichen));
    memcpy(g_pfad_neu + l, TX(".neu"), 5 * sizeof(zeichen));
    memcpy(g_pfad_stopp, status, l * sizeof(zeichen));
    memcpy(g_pfad_stopp + l, TX(".stopp"), 7 * sizeof(zeichen));
    memcpy(g_pfad_eigen, status, l * sizeof(zeichen));
    memcpy(g_pfad_eigen + l, TX(".eigen"), 7 * sizeof(zeichen));

    plattform_vorbereiten();
    g_runden = (int)runden;
    g_gesamt = minuten * 60 + nachlauf;
    g_bus = (int)bus;

    int cpus[MAX_THREADS], kern[64], ccd[64];
    int n = cpus_lesen(cpus);
#ifdef ZSD_PRUEFEN
    if (threads > n) { for (int i = n; i < (int)threads; i++) cpus[i] = cpus[i % n]; n = (int)threads; }
#endif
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
        /* Diese Threads belegen den RAM nie. In den Runden mit Last rechnen sie, sonst ruhen sie. */
        const int rechnet = last_cpus ? (int)((last_cpus >> cpus[i]) & 1) : i % 3 == (n == 2 ? 1 : 2);
        a->ram_index = n > 1 && rechnet ? -1 : g_ram_threads++;
        if (a->ccd >= 0 && a->ccd < 64 && !gesehen[a->ccd]) { gesehen[a->ccd] = 1; g_ccds++; }
    }
    if (!g_ram_threads) return stoerung("F\\u00fcr den RAM bleibt kein Prozessor \\u00fcbrig.");
    status_schreiben("vorbereitung", NULL, 20);

    __builtin_cpu_init();
    if (!__builtin_cpu_supports("avx2") || !__builtin_cpu_supports("fma")) return stoerung("Der Prozessor unterst\\u00fctzt AVX2 und FMA nicht.");
    for (int i = 0; i < 2048; i++) g_feld[i] = (double)(wort((uint64_t)i, 7) >> 12) / 4503599627370496.0;
    soll_bestimmen();

    zeile_t *klein = speicher_holen((size_t)n * KLEIN_ZEILEN * 64, 0);
    if (!klein) return stoerung("Der Arbeitsspeicher reicht f\\u00fcr die Diagnose nicht.");
    for (int i = 0; i < n; i++) g_arbeiter[i].klein = klein + (size_t)i * KLEIN_ZEILEN;

    uint64_t gesamt, frei;
    speicherstand(&gesamt, &frei);
    /* Windows behält 10 %, mindestens 4 GB, wie im RAM-Test. */
    uint64_t reserve = reserve_mb >= 0 ? (uint64_t)reserve_mb * MB : gesamt / 10;
    if (reserve_mb < 0 && reserve < 4096 * MB) reserve = 4096 * MB;
    uint64_t bytes = mb > 0 ? (uint64_t)mb * MB : (frei > reserve ? frei - reserve : 0);
    int ok = 0;
    if (sperrrecht_holen()) {
        uint64_t b = bytes;
        for (int versuch = 0; versuch < 3 && !ok && b >= (uint64_t)g_ram_threads * 2 * MB; versuch++) {
            if (bereiche_anlegen(b, 1)) { ok = 1; g_grosse_seiten = 1; }
            else b = b / 10 * 9;
        }
        if (!ok) g_seiten_grund = 2;
    } else {
        g_seiten_grund = 1;
    }
    for (int versuch = 0; versuch < 6 && !ok && bytes >= (uint64_t)g_ram_threads * 2 * MB; versuch++) {
        ok = bereiche_anlegen(bytes, 0);
        if (!ok) bytes = bytes / 10 * 9;
    }
    if (!ok) {
        char m[256];
        snprintf(m, sizeof m, "Zu wenig freier Arbeitsspeicher f\\u00fcr die Diagnose (%llu MB frei).", (unsigned long long)(frei / MB));
        return stoerung(m);
    }
    for (int i = 0; i < g_ram_threads; i++) {
        g_bereiche[i].stand = calloc((g_bereiche[i].anzahl + 63) / 64, 8);
        if (!g_bereiche[i].stand) return stoerung("Der Arbeitsspeicher reicht f\\u00fcr die Diagnose nicht.");
    }
    if (!g_grosse_seiten) arbeitssatz_halten(g_bytes_gesamt);
    g_karte_gilt = g_karte_da && H_GROSS(g_grosse_seiten);

    int gestartet = threads_starten();
    if (gestartet < g_threads) {
        atomic_store(&g_stopp, 1);
        g_phase.art = PH_ENDE;
        atomic_fetch_add_explicit(&g_generation, 1, memory_order_release);
        threads_warten(gestartet);
        return stoerung("Die Test-Threads konnten nicht gestartet werden.");
    }

    /* Vorbereitung: jeder Thread beschreibt seinen Bereich einmal, damit alle Seiten im Speicher liegen. */
    double t0 = jetzt();
    phase_alle(PH_VORBEREITUNG, 0, 0);
    g_vorbereitung = jetzt() - t0;

    g_start = jetzt();
    /* Jeder Abschnitt hat ein festes Ende im Gesamtplan. Ein angefangener Durchgang läuft immer zu Ende, was er überzieht,
       fehlt dem nächsten Abschnitt; mindestens die Hälfte seiner Zeit behält jeder. */
    const double dauer = minuten * 60 / g_runden;
    double plan = g_start;
    for (int r = 1; r <= g_runden && !gestoppt(); r++) {
        g_runde = r;
        g_last = r % 2 == 0;
        for (int ab = 0; ab < ABSCHNITTE && !gestoppt(); ab++) {
            const double teil = dauer * ANTEIL[ab];
            plan += teil;
            const double rest = plan - jetzt();
            abschnitt_laufen(ab, rest > teil / 2 ? rest : teil / 2);
        }
    }

    g_phase.art = PH_ENDE;
    atomic_fetch_add_explicit(&g_generation, 1, memory_order_release);
    threads_warten(g_threads);
    bereiche_freigeben();
    /* Nachlauf: Erst wenn der Speicher frei ist, meldet der Stand Abschnitt 8. Was die Runden überzogen haben, fehlt ihm,
       mindestens die Hälfte seiner Zeit behält er. */
    if (nachlauf > 0 && !gestoppt()) {
        const double ab = jetzt(), rest = g_start + g_gesamt - ab, ende = ab + (rest > nachlauf / 2 ? rest : nachlauf / 2);
        sperren();
        g_abschnitt = ABSCHNITTE;
        g_last = 1;
        g_fenster_beginn = ab;
        g_fenster_ende = ende;
        freigeben();
        while (!gestoppt() && jetzt() < ende) { schlafen_ms(20); bedienen(); }
    }
    const int abbruch = atomic_load(&g_grund) == GRUND_ABBRUCH;
    status_schreiben(abbruch ? "abgebrochen" : "fertig", NULL, 60);
    return abbruch ? 2 : 0;
}
