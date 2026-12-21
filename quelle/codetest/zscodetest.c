/* ZenStep Code-Test: Last wie beim Kompilieren, je Kern prüfbar.
 *
 * Drei Abschnitte wechseln sich ab:
 *   Code      einige tausend verschiedene Funktionen (ct_funktionen.c) in wechselnder Reihenfolge, dazu eine
 *             Symboltabelle wie in einem Compiler. Jede Runde muss genau den beim Bauen errechneten Wert ergeben.
 *   Speicher  frischen Speicher anfordern, beschreiben, prüfen und freigeben. Das erzeugt Seitenfehler, also Arbeit
 *             für die Speicherverwaltung von Windows auf genau diesem Kern.
 *   Compiler  wenn angegeben, übersetzt ein echter Compiler eine feste Quelldatei: cl.exe aus Visual Studio oder
 *             cc1.exe aus GCC (ohne Treiber, erzeugt Assembler). Das Ergebnis muss jedes Mal Bit für Bit gleich sein;
 *             ein Absturz oder interner Fehler des Compilers zählt als Fehler.
 * Mit --wechsel pausiert die Last immer wieder kurz, der Kern springt dann zwischen Leerlauf und vollem Takt.
 *
 * Ausgabe zeilenweise in die Protokolldatei: START, STAND (etwa alle 2 s), OK, HINWEIS, FEHLER. Nach einem FEHLER
 * endet das Programm mit Exitcode 3. Ein HINWEIS betrifft die Umgebung, nicht den Kern: Lässt sich der Compiler gar
 * nicht starten, entfällt nur der Abschnitt Compiler und der Test läuft weiter. Exitcode 2 heißt: falscher Aufruf oder
 * das Protokoll ließ sich nicht öffnen, gerechnet wurde dann nichts.
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <ctype.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <psapi.h>
#include <share.h>
#include <wchar.h>
#else
#include <unistd.h>
#include <signal.h>
#include <ucontext.h>
#include <sched.h>
#include <time.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#endif

#define VERSION "1.2"
typedef uint64_t u64;

extern u64 (*const CT_TAB[])(u64 *);
extern const unsigned CT_ANZAHL;
#ifndef CT_REFERENZ
extern const u64 CT_ERWARTET[];
extern const unsigned CT_RUNDEN;
#endif

#define AUFRUFE      200000u      /* Funktionsaufrufe je Runde */
#define REF_RUNDEN   256u         /* Runden mit festem Erwartungswert */
#define ST_KNOTEN    16384u
#define ST_EIMER     4096u
#define SPEICHER_MB  64u

/* ------------------------------------------------------------------------------------------------ Zustand */

static FILE *g_log;
static const char *volatile g_phase = "Start";
static u64 g_runden, g_speicher, g_kompilate;
static u64 g_runde;
static int g_wechsel;
static int g_testfehler;          /* 1 Code, 2 Ausnahme, 3 Kompilat, 4 Hänger */
static double g_start, g_ende, g_naechster_stand;
static u64 g_zufall = 0x9E3779B97F4A7C15ULL;

static u64 splitmix(u64 x)
{
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

static u64 zufall(void)
{
    g_zufall ^= g_zufall >> 12; g_zufall ^= g_zufall << 25; g_zufall ^= g_zufall >> 27;
    return g_zufall * 0x2545F4914F6CDD1DULL;
}

static unsigned zufall_bereich(unsigned von, unsigned bis) { return von + (unsigned)(zufall() % (u64)(bis - von + 1)); }

/* ------------------------------------------------------------------------------------------------ Plattform */

#ifdef _WIN32
static LARGE_INTEGER g_freq;
static double jetzt(void)
{
    LARGE_INTEGER t; QueryPerformanceCounter(&t);
    return (double)t.QuadPart / (double)g_freq.QuadPart;
}
static void schlafen_ms(unsigned ms) { Sleep(ms); }
static void *speicher_holen(size_t n) { return VirtualAlloc(NULL, n, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE); }
static void speicher_freigeben(void *p, size_t n) { (void)n; VirtualFree(p, 0, MEM_RELEASE); }
#else
static double jetzt(void)
{
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}
static void schlafen_ms(unsigned ms) { struct timespec t = { ms / 1000, (long)(ms % 1000) * 1000000L }; nanosleep(&t, NULL); }
static void *speicher_holen(size_t n)
{
    void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return p == MAP_FAILED ? NULL : p;
}
static void speicher_freigeben(void *p, size_t n) { munmap(p, n); }
#endif

static void melde(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    if (g_log) { vfprintf(g_log, format, args); fputc('\n', g_log); fflush(g_log); }
    va_end(args);
}

static void stand(int erzwingen)
{
    double t = jetzt();
    if (!erzwingen && t < g_naechster_stand) return;
    g_naechster_stand = t + 2.0;
    melde("STAND %s runden=%llu speicher=%llu kompilate=%llu", (const char *)g_phase,
          (unsigned long long)g_runden, (unsigned long long)g_speicher, (unsigned long long)g_kompilate);
}

static int zeit_um(void) { return g_ende > 0 && jetzt() >= g_ende; }

/* Ausnahmen (falsch dekodierte Befehle, kaputte Zeiger) als Fehler melden, bevor das Programm endet.
 * Sofort gezählt wird nur, was im Test selbst passiert: im eigenen Programmcode oder als Sprung an eine Stelle ohne
 * Programmcode. Ausnahmen in Windows oder in fremder Software, die sich in den Prozess einklinkt (Overlays,
 * Virenschutz), fängt diese oft selbst ab; sie zählen nur, wenn sie das Programm wirklich abstürzen lassen.
 * Die Meldung nennt den Ort: Ein instabiler Kern trifft wechselnde Stellen, ein Programmfehler immer dieselbe. */
#ifdef _WIN32
static DWORD g_haupt;
static uintptr_t g_bild_von, g_bild_bis, g_ct_von, g_ct_bis;
static volatile LONG g_in_ausnahme;

static void orte_merken(void)
{
    HMODULE m = GetModuleHandleW(NULL);
    const IMAGE_DOS_HEADER *dos = (const IMAGE_DOS_HEADER *)m;
    const IMAGE_NT_HEADERS *nt = (const IMAGE_NT_HEADERS *)((const char *)m + dos->e_lfanew);
    g_haupt = GetCurrentThreadId();
    g_bild_von = (uintptr_t)m;
    g_bild_bis = g_bild_von + nt->OptionalHeader.SizeOfImage;
    g_ct_von = UINTPTR_MAX; g_ct_bis = 0;
    for (unsigned i = 0; i < CT_ANZAHL; i++) {
        uintptr_t f = (uintptr_t)CT_TAB[i];
        if (f < g_ct_von) g_ct_von = f;
        if (f > g_ct_bis) g_ct_bis = f;
    }
    g_ct_bis += 4096;                     /* Ende der letzten Testfunktion; keine ist so lang */
}

/* Liegt an der Adresse ausführbarer Code? VirtualQuery statt Loader-Funktionen, die Sperren brauchen. */
static int ausfuehrbar(uintptr_t a, MEMORY_BASIC_INFORMATION *mbi)
{
    return VirtualQuery((LPCVOID)a, mbi, sizeof *mbi) && mbi->State == MEM_COMMIT &&
           (mbi->Protect & (PAGE_EXECUTE | PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY));
}

static void ort_text(uintptr_t ip, char *ziel, size_t groesse)
{
    MEMORY_BASIC_INFORMATION mbi;
    if (ip >= g_bild_von && ip < g_bild_bis) {
        int nr = -1;
        uintptr_t anfang = 0;
        if (ip >= g_ct_von && ip < g_ct_bis) {
            for (unsigned i = 0; i < CT_ANZAHL; i++) {
                uintptr_t f = (uintptr_t)CT_TAB[i];
                if (f <= ip && f >= anfang) { anfang = f; nr = (int)i; }
            }
        }
        if (nr >= 0) snprintf(ziel, groesse, "in Testfunktion F%d+0x%llX (Code-Test+0x%llX)", nr,
                              (unsigned long long)(ip - anfang), (unsigned long long)(ip - g_bild_von));
        else snprintf(ziel, groesse, "im Code-Test+0x%llX", (unsigned long long)(ip - g_bild_von));
        return;
    }
    if (!ausfuehrbar(ip, &mbi)) {
        snprintf(ziel, groesse, "an 0x%016llX, wo kein Programmcode liegt", (unsigned long long)ip);
        return;
    }
    wchar_t pfad[MAX_PATH];
    char name[MAX_PATH * 3];
    if (mbi.Type == MEM_IMAGE && K32GetMappedFileNameW(GetCurrentProcess(), (LPVOID)ip, pfad, MAX_PATH)) {
        const wchar_t *n = wcsrchr(pfad, L'\\');
        if (!WideCharToMultiByte(CP_UTF8, 0, n ? n + 1 : pfad, -1, name, (int)sizeof name, NULL, NULL)) snprintf(name, sizeof name, "?");
        snprintf(ziel, groesse, "in %s+0x%llX", name, (unsigned long long)(ip - (uintptr_t)mbi.AllocationBase));
    } else {
        snprintf(ziel, groesse, "in fremdem Code an 0x%016llX", (unsigned long long)ip);
    }
}

static const char *ausnahme_name(DWORD code)
{
    switch (code) {
    case EXCEPTION_ACCESS_VIOLATION:      return "Zugriffsverletzung";
    case EXCEPTION_ILLEGAL_INSTRUCTION:   return "unzulässige Anweisung";
    case EXCEPTION_PRIV_INSTRUCTION:      return "privilegierte Anweisung";
    case EXCEPTION_INT_DIVIDE_BY_ZERO:    return "Division durch null";
    case EXCEPTION_INT_OVERFLOW:          return "Ganzzahlüberlauf";
    case EXCEPTION_IN_PAGE_ERROR:         return "Fehler beim Einlesen einer Seite";
    case EXCEPTION_DATATYPE_MISALIGNMENT: return "Ausrichtungsfehler";
    case EXCEPTION_ARRAY_BOUNDS_EXCEEDED: return "Feldgrenze überschritten";
    default:                              return NULL;
    }
}

static void ausnahme_melden(const EXCEPTION_RECORD *rec, int haupt)
{
    char ort[400], zugriff[96] = "";
    const char *name = ausnahme_name(rec->ExceptionCode);
    ort_text((uintptr_t)rec->ExceptionAddress, ort, sizeof ort);
    if ((rec->ExceptionCode == EXCEPTION_ACCESS_VIOLATION || rec->ExceptionCode == EXCEPTION_IN_PAGE_ERROR) &&
        rec->NumberParameters >= 2) {
        ULONG_PTR art = rec->ExceptionInformation[0], adr = rec->ExceptionInformation[1];
        if (adr == (ULONG_PTR)-1) snprintf(zugriff, sizeof zugriff, ", Zugriff auf eine ungültige Adresse");
        else snprintf(zugriff, sizeof zugriff, ", beim %s 0x%016llX",
                      art == 1 ? "Schreiben auf" : art == 8 ? "Ausführen von" : "Lesen von", (unsigned long long)adr);
    }
    melde("FEHLER Ausnahme 0x%08lX (%s) im Abschnitt %s, Befehl %s%s%s", (unsigned long)rec->ExceptionCode,
          name ? name : "unbekannt", (const char *)g_phase, ort, zugriff, haupt ? "" : ", in einem fremden Thread");
}

/* Erster Blick auf jede Ausnahme, noch vor Windows' eigener Fehlerbehandlung. */
static LONG CALLBACK ausnahme(PEXCEPTION_POINTERS info)
{
    const EXCEPTION_RECORD *rec = info->ExceptionRecord;
    uintptr_t ip = (uintptr_t)rec->ExceptionAddress;
    MEMORY_BASIC_INFORMATION mbi;
    if (!ausnahme_name(rec->ExceptionCode) || GetCurrentThreadId() != g_haupt) return EXCEPTION_CONTINUE_SEARCH;
    if ((ip < g_bild_von || ip >= g_bild_bis) && ausfuehrbar(ip, &mbi)) return EXCEPTION_CONTINUE_SEARCH;
    if (!InterlockedExchange(&g_in_ausnahme, 1)) ausnahme_melden(rec, 1);
    TerminateProcess(GetCurrentProcess(), rec->ExceptionCode);
    return EXCEPTION_CONTINUE_SEARCH;
}

/* Was niemand abgefangen hat, ließe das Programm abstürzen: in jedem Fall melden. */
static LONG WINAPI unbehandelt(PEXCEPTION_POINTERS info)
{
    const EXCEPTION_RECORD *rec = info->ExceptionRecord;
    if (!InterlockedExchange(&g_in_ausnahme, 1)) ausnahme_melden(rec, GetCurrentThreadId() == g_haupt);
    TerminateProcess(GetCurrentProcess(), rec->ExceptionCode);
    return EXCEPTION_EXECUTE_HANDLER;
}
#else
static void signal_fehler(int sig, siginfo_t *si, void *kontext)
{
    const char *name = sig == SIGILL ? "unzulässige Anweisung" : sig == SIGSEGV ? "Zugriffsverletzung" :
                       sig == SIGFPE ? "Rechenausnahme" : "Busfehler";
    unsigned long long ip = 0;
#if defined(__x86_64__)
    ip = (unsigned long long)((ucontext_t *)kontext)->uc_mcontext.gregs[REG_RIP];
#else
    (void)kontext;
#endif
    melde("FEHLER Ausnahme Signal %d (%s) im Abschnitt %s, Befehl an 0x%llX, Adresse 0x%llX", sig, name,
          (const char *)g_phase, ip, (unsigned long long)(uintptr_t)si->si_addr);
    _exit(128 + sig);
}
#endif

/* ------------------------------------------------------------------------------------------------ Code */

typedef struct Knoten { u64 schluessel, wert; uint32_t naechster, pad; } Knoten;
static Knoten st_knoten[ST_KNOTEN];
static uint32_t st_eimer[ST_EIMER];
static uint32_t st_frei;

static void st_leeren(void)
{
    for (unsigned i = 0; i < ST_EIMER; i++) st_eimer[i] = UINT32_MAX;
    for (unsigned i = 0; i < ST_KNOTEN; i++) {
        st_knoten[i].naechster = i + 1 < ST_KNOTEN ? i + 1 : UINT32_MAX;
        st_knoten[i].schluessel = 0; st_knoten[i].wert = 0;
    }
    st_frei = 0;
}

/* Einfügen, Suchen und Löschen in einer Hashtabelle mit verketteten Listen, wie bei Symboltabellen. */
static u64 st_op(u64 x)
{
    uint32_t e = (uint32_t)(((x >> 17) * 0x9E3779B97F4A7C15ULL) >> 52) & (ST_EIMER - 1);
    u64 schluessel = x | 1;
    switch (x & 3) {
    case 0: {
        uint32_t k = st_frei;
        if (k == UINT32_MAX) {                 /* voll: den ersten Eintrag dieses Eimers wiederverwenden */
            k = st_eimer[e];
            if (k == UINT32_MAX) return 0;
            st_eimer[e] = st_knoten[k].naechster;
        } else {
            st_frei = st_knoten[k].naechster;
        }
        st_knoten[k].schluessel = schluessel;
        st_knoten[k].wert = x * 0xD6E8FEB86659FD93ULL;
        st_knoten[k].naechster = st_eimer[e];
        st_eimer[e] = k;
        return schluessel;
    }
    case 2: {
        uint32_t k = st_eimer[e];
        if (k == UINT32_MAX) return 0;
        st_eimer[e] = st_knoten[k].naechster;
        st_knoten[k].naechster = st_frei;
        st_frei = k;
        return st_knoten[k].wert;
    }
    default: {
        u64 summe = 0;
        for (uint32_t k = st_eimer[e]; k != UINT32_MAX; k = st_knoten[k].naechster) {
            summe += st_knoten[k].wert ^ (st_knoten[k].schluessel == schluessel);
        }
        return summe;
    }
    }
}

static u64 st_pruefsumme(void)
{
    u64 h = 0;
    for (unsigned e = 0; e < ST_EIMER; e++) {
        for (uint32_t k = st_eimer[e]; k != UINT32_MAX; k = st_knoten[k].naechster) {
            h = (h ^ st_knoten[k].schluessel ^ (st_knoten[k].wert >> 3)) * 0x100000001B3ULL + e;
        }
    }
    return h;
}

static u64 runde(unsigned r)
{
    u64 s[4] = { splitmix(r * 4ULL + 1), splitmix(r * 4ULL + 2), splitmix(r * 4ULL + 3), splitmix(r * 4ULL + 4) };
    u64 h = 0x243F6A8885A308D3ULL ^ r;
    st_leeren();
    for (unsigned i = 0; i < AUFRUFE; i++) {
        u64 w = s[0] ^ (s[1] >> 23) ^ (s[3] << 7);
        unsigned idx = (unsigned)(((w & 0xFFFFFFFFULL) * (u64)CT_ANZAHL) >> 32);
        u64 x = CT_TAB[idx](s);
        h = (h ^ x) * 0x100000001B3ULL;
        if ((i & 3) == 0) h ^= st_op(x ^ h);
    }
    return h ^ st_pruefsumme();
}

#ifndef CT_REFERENZ
static int abschnitt_code(double bis)
{
    g_phase = "Code";
    do {
        unsigned r = (unsigned)(g_runde % CT_RUNDEN);
        u64 h = runde(r);
        if (g_testfehler == 1 && g_runden == 3) h ^= 1;
        if (h != CT_ERWARTET[r]) {
            melde("FEHLER Code: Runde %u ergab %016llX statt %016llX", r, (unsigned long long)h,
                  (unsigned long long)CT_ERWARTET[r]);
            return 1;
        }
        g_runden++; g_runde++;
        stand(0);
        if (g_testfehler == 2 && jetzt() - g_start > 2.0) {
            g_testfehler = 0;
#if defined(__GNUC__)
            __builtin_trap();
#endif
        }
        if (g_testfehler == 4 && jetzt() - g_start > 3.0) {
            volatile u64 z = 1;
            while (z) z++;              /* Hänger ohne STAND-Zeilen, nur zum Prüfen der Überwachung */
        }
    } while (jetzt() < bis && !zeit_um());
    return 0;
}

/* ------------------------------------------------------------------------------------------------ Speicher */

static int abschnitt_speicher(void)
{
    const size_t groesse = (size_t)SPEICHER_MB << 20, n = groesse / sizeof(u64);
    g_phase = "Speicher";
    for (int block = 0; block < 3; block++) {
        u64 *p = (u64 *)speicher_holen(groesse);
        if (!p) return 0;
        u64 saat = splitmix(zufall());
        for (size_t i = 0; i < n; i++) p[i] = ((u64)i * 0x9E3779B97F4A7C15ULL) ^ saat;
#if defined(__GNUC__)
        __asm__ __volatile__("" ::: "memory");
#endif
        for (size_t i = 0; i < n; i++) {
            u64 soll = ((u64)i * 0x9E3779B97F4A7C15ULL) ^ saat;
            if (p[i] != soll) {
                melde("FEHLER Speicher: Block %d, Stelle %llu enthält %016llX statt %016llX", block,
                      (unsigned long long)i, (unsigned long long)p[i], (unsigned long long)soll);
                speicher_freigeben(p, groesse);
                return 1;
            }
        }
        speicher_freigeben(p, groesse);
        g_speicher++;
        stand(0);
    }
    return 0;
}
#endif

/* ------------------------------------------------------------------------------------------------ Compiler */

static char g_compiler[1024], g_quelle[1024], g_arbeit[1024], g_referenz[1024], g_name[64] = "lp";
static int g_gcc;                 /* 0 cl.exe, 1 cc1 aus GCC */
static double g_erste_dauer;

#ifdef _WIN32
static FILE *oeffnen(const char *pfad, const wchar_t *modus)
{
    wchar_t w[1100];
    if (!MultiByteToWideChar(CP_UTF8, 0, pfad, -1, w, 1100)) return NULL;
    return _wfsopen(w, modus, _SH_DENYNO);
}
static void loeschen(const char *pfad) { wchar_t w[1100]; if (MultiByteToWideChar(CP_UTF8, 0, pfad, -1, w, 1100)) _wremove(w); }
#define LESEN L"rbN"
#define SCHREIBEN L"wbN"
#else
static FILE *oeffnen(const char *pfad, const char *modus) { return fopen(pfad, modus); }
static void loeschen(const char *pfad) { remove(pfad); }
#define LESEN "rb"
#define SCHREIBEN "wb"
#endif

static int datei_hash(const char *pfad, u64 *hash, u64 *laenge)
{
    FILE *f = oeffnen(pfad, LESEN);
    if (!f) return 0;
    u64 h = 0xCBF29CE484222325ULL, n = 0;
    unsigned char puffer[65536];
    size_t gelesen;
    while ((gelesen = fread(puffer, 1, sizeof puffer, f)) > 0) {
        for (size_t i = 0; i < gelesen; i++) h = (h ^ puffer[i]) * 0x100000001B3ULL;
        n += gelesen;
    }
    fclose(f);
    *hash = h; *laenge = n;
    return 1;
}

/* Erste Zeile der Compilerausgabe mit "error", nur ASCII, für die Fehlermeldung. */
static void fehlerzeile(const char *pfad, char *ziel, size_t groesse)
{
    ziel[0] = 0;
    FILE *f = oeffnen(pfad, LESEN);
    if (!f) return;
    char zeile[512];
    char erste[512] = "";
    while (fgets(zeile, sizeof zeile, f)) {
        for (char *c = zeile; *c; c++) if ((unsigned char)*c >= 0x80 || *c == '\r' || *c == '\n') *c = (*c == '\r' || *c == '\n') ? 0 : '?';
        if (!erste[0] && zeile[0]) snprintf(erste, sizeof erste, "%s", zeile);
        char klein[512];
        size_t i = 0;
        for (; zeile[i] && i < sizeof klein - 1; i++) klein[i] = (char)tolower((unsigned char)zeile[i]);
        klein[i] = 0;
        if (strstr(klein, "error")) { snprintf(ziel, groesse, "%s", zeile); fclose(f); return; }
    }
    fclose(f);
    snprintf(ziel, groesse, "%s", erste);
}

static const char *exit_name(unsigned long code)
{
    switch (code) {
    case 0xC0000005UL: return "Zugriffsverletzung";
    case 0xC000001DUL: return "unzulässige Anweisung";
    case 0xC0000096UL: return "privilegierte Anweisung";
    case 0xC0000094UL: return "Division durch null";
    case 0xC00000FDUL: return "Stapelüberlauf";
    case 0xC0000409UL: return "Stapelpuffer überschrieben";
    case 0xC0000374UL: return "Heap beschädigt";
    case 0xC0000006UL: return "Fehler beim Einlesen einer Seite";
    default:           return NULL;
    }
}

/* Exitcodes, mit denen Windows ein Programm schon beim Laden abweist: fehlende DLL, fehlender Einsprungpunkt,
 * falsches Dateiformat, DLL-Start gescheitert. Unter Linux meldet der Kindprozess 127, wenn exec scheitert. */
static int nicht_lauffaehig(unsigned long code)
{
    return code == 0xC0000135UL || code == 0xC0000139UL || code == 0xC000007BUL || code == 0xC0000142UL || code == 127UL;
}

#ifdef _WIN32
typedef LONG (NTAPI *NtProzessFn)(HANDLE);
static NtProzessFn g_anhalten, g_fortsetzen;
static HANDLE g_job;

static int utf8_zu_wide(const char *s, wchar_t *ziel, int groesse) { return MultiByteToWideChar(CP_UTF8, 0, s, -1, ziel, groesse); }

/* Startet den Compiler; 0 bei Erfolg. Ausgabe nach $ausgabe, Kindprozess im eigenen Job (endet mit uns). */
static int kind_starten(const char *obj, const char *ausgabe, HANDLE *prozess)
{
    wchar_t cmd[4096], wausgabe[1024], warbeit[1024];
    wchar_t wcl[1024], wobj[1024], wquelle[1024];
    utf8_zu_wide(g_compiler, wcl, 1024); utf8_zu_wide(obj, wobj, 1024); utf8_zu_wide(g_quelle, wquelle, 1024);
    utf8_zu_wide(ausgabe, wausgabe, 1024); utf8_zu_wide(g_arbeit, warbeit, 1024);
    if (g_gcc) _snwprintf(cmd, 4096, L"\"%ls\" -quiet -O2 \"%ls\" -o \"%ls\"", wcl, wquelle, wobj);
    else _snwprintf(cmd, 4096, L"\"%ls\" /nologo /c /O2 /Brepro /Fo\"%ls\" \"%ls\"", wcl, wobj, wquelle);
    cmd[4095] = 0;
    SECURITY_ATTRIBUTES sa = { sizeof sa, NULL, TRUE };
    HANDLE aus = CreateFileW(wausgabe, GENERIC_WRITE, FILE_SHARE_READ, &sa, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (aus == INVALID_HANDLE_VALUE) return 1;
    STARTUPINFOW si; memset(&si, 0, sizeof si); si.cb = sizeof si;
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = GetStdHandle(STD_INPUT_HANDLE); si.hStdOutput = aus; si.hStdError = aus;
    PROCESS_INFORMATION pi;
    BOOL ok = CreateProcessW(NULL, cmd, NULL, NULL, TRUE, CREATE_SUSPENDED | CREATE_NO_WINDOW, NULL, warbeit, &si, &pi);
    CloseHandle(aus);
    if (!ok) return 2;
    if (g_job) AssignProcessToJobObject(g_job, pi.hProcess);
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);
    *prozess = pi.hProcess;
    return 0;
}
static int kind_fertig(HANDLE p, unsigned ms) { return WaitForSingleObject(p, ms) == WAIT_OBJECT_0; }
static void kind_anhalten(HANDLE p) { if (g_anhalten) g_anhalten(p); }
static void kind_fortsetzen(HANDLE p) { if (g_fortsetzen) g_fortsetzen(p); }
static void kind_beenden(HANDLE p) { TerminateProcess(p, 1); WaitForSingleObject(p, 5000); CloseHandle(p); }
static unsigned long kind_code(HANDLE p) { DWORD c = 0; GetExitCodeProcess(p, &c); CloseHandle(p); return c; }
typedef HANDLE KindT;
#else
static int kind_starten(const char *obj, const char *ausgabe, pid_t *prozess)
{
    pid_t p = fork();
    if (p < 0) return 2;
    if (p == 0) {
        int fd = open(ausgabe, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); close(fd); }
        if (chdir(g_arbeit) != 0) _exit(127);
        if (g_gcc) execl(g_compiler, g_compiler, "-quiet", "-O2", g_quelle, "-o", obj, (char *)NULL);
        else execlp(g_compiler, g_compiler, "-c", "-O2", "-o", obj, g_quelle, (char *)NULL);
        _exit(127);
    }
    *prozess = p;
    return 0;
}
static int g_kind_status;
static int kind_fertig(pid_t p, unsigned ms)
{
    double bis = jetzt() + ms / 1000.0;
    for (;;) {
        int st;
        pid_t r = waitpid(p, &st, WNOHANG);
        if (r == p) { g_kind_status = st; return 1; }
        if (jetzt() >= bis) return 0;
        schlafen_ms(10);
    }
}
static void kind_anhalten(pid_t p) { kill(p, SIGSTOP); }
static void kind_fortsetzen(pid_t p) { kill(p, SIGCONT); }
static void kind_beenden(pid_t p) { kill(p, SIGKILL); waitpid(p, &g_kind_status, 0); }
static unsigned long kind_code(pid_t p)
{
    (void)p;
    if (WIFEXITED(g_kind_status)) return (unsigned long)WEXITSTATUS(g_kind_status);
    if (WIFSIGNALED(g_kind_status)) return WTERMSIG(g_kind_status) == SIGILL ? 0xC000001DUL : WTERMSIG(g_kind_status) == SIGSEGV ? 0xC0000005UL : 0xC0000000UL + (unsigned long)WTERMSIG(g_kind_status);
    return 1;
}
typedef pid_t KindT;
#endif

/* Merkmal des Compilers und der Quelle: Ändert sich eins davon, gilt eine gespeicherte Referenz nicht mehr. */
static u64 g_merkmal;

static int referenz_lesen(u64 *hash)
{
    if (!g_referenz[0]) return 0;
    FILE *f = oeffnen(g_referenz, LESEN);
    if (!f) return 0;
    unsigned long long m = 0, h = 0;
    int n = fscanf(f, "merkmal=%llx hash=%llx", &m, &h);
    fclose(f);
    if (n != 2 || m != g_merkmal) return 0;
    *hash = h;
    return 1;
}

static void referenz_schreiben(u64 hash)
{
    char temp[1100];
    if (!g_referenz[0]) return;
    snprintf(temp, sizeof temp, "%s.%s.tmp", g_referenz, g_name);
    FILE *f = oeffnen(temp, SCHREIBEN);
    if (!f) return;
    fprintf(f, "merkmal=%016llx hash=%016llx\n", (unsigned long long)g_merkmal, (unsigned long long)hash);
    fclose(f);
#ifdef _WIN32
    wchar_t wt[1100], wz[1100];
    utf8_zu_wide(temp, wt, 1100); utf8_zu_wide(g_referenz, wz, 1100);
    if (!MoveFileExW(wt, wz, MOVEFILE_REPLACE_EXISTING)) DeleteFileW(wt);
#else
    if (rename(temp, g_referenz) != 0) remove(temp);
#endif
}

static int abschnitt_compiler(void)
{
    static u64 erster_hash;
    static int erster;
    char obj[1200], ausgabe[1200];
    g_phase = "Compiler";
#ifdef _WIN32
    snprintf(obj, sizeof obj, "%s\\kompilat-%s.%s", g_arbeit, g_name, g_gcc ? "s" : "obj");
    snprintf(ausgabe, sizeof ausgabe, "%s\\kompilat-%s.txt", g_arbeit, g_name);
#else
    snprintf(obj, sizeof obj, "%s/kompilat-%s.%s", g_arbeit, g_name, g_gcc ? "s" : "o");
    snprintf(ausgabe, sizeof ausgabe, "%s/kompilat-%s.txt", g_arbeit, g_name);
#endif
    loeschen(obj);
    KindT kind;
    int s = kind_starten(obj, ausgabe, &kind);
    if (s) { melde("HINWEIS Compiler: %s ließ sich nicht starten, der Abschnitt Compiler entfällt", g_compiler); return 2; }
    double beginn = jetzt();
    double grenze = g_erste_dauer > 0 ? (g_erste_dauer * 6 > 120 ? g_erste_dauer * 6 : 120) : 900;
    double naechster = beginn + zufall_bereich(1000, 4000) / 1000.0;
    for (;;) {
        if (kind_fertig(kind, 200)) break;
        stand(0);
        double t = jetzt();
        if (t - beginn > grenze) {
            kind_beenden(kind);
            melde("FEHLER Compiler: hängt seit %.0f s (sonst %.0f s)", t - beginn, g_erste_dauer);
            return 1;
        }
        if (zeit_um()) { kind_beenden(kind); return 0; }
        if (g_wechsel && t >= naechster) {
            kind_anhalten(kind);
            schlafen_ms(zufall_bereich(50, 700));
            kind_fortsetzen(kind);
            naechster = jetzt() + zufall_bereich(1000, 4000) / 1000.0;
        }
    }
    double dauer = jetzt() - beginn;
    unsigned long code = kind_code(kind);
    if (code != 0) {
        const char *name = exit_name(code);
        char zeile[300];
        if (!g_kompilate && nicht_lauffaehig(code)) {
            melde("HINWEIS Compiler: %s ist nicht lauffähig (0x%08lX), der Abschnitt Compiler entfällt", g_compiler, code);
            return 2;
        }
        fehlerzeile(ausgabe, zeile, sizeof zeile);
        if (name) melde("FEHLER Compiler abgestürzt: 0x%08lX (%s)", code, name);
        else melde("FEHLER Compiler: Exitcode %lu%s%s", code, zeile[0] ? ", " : "", zeile);
        return 1;
    }
    u64 h = 0, n = 0;
    if (!datei_hash(obj, &h, &n) || n == 0) { melde("FEHLER Compiler: keine Ausgabe in %s", obj); return 1; }
    if (g_testfehler == 3 && g_kompilate == 1) h ^= 1;
    u64 ref;
    if (referenz_lesen(&ref)) {
        if (h != ref) {
            melde("FEHLER Kompilat weicht ab: Prüfsumme %016llX statt %016llX", (unsigned long long)h, (unsigned long long)ref);
            return 1;
        }
    } else if (erster) {
        if (h != erster_hash) {
            melde("FEHLER Kompilat weicht ab: Prüfsumme %016llX, vorher %016llX", (unsigned long long)h, (unsigned long long)erster_hash);
            return 1;
        }
        referenz_schreiben(h);
    }
    if (!erster) { erster = 1; erster_hash = h; }
    if (g_erste_dauer <= 0) g_erste_dauer = dauer;
    g_kompilate++;
    melde("OK Kompilat %llu in %.1f s", (unsigned long long)g_kompilate, dauer);
    return 0;
}

/* ------------------------------------------------------------------------------------------------ Start */

#ifdef CT_REFERENZ
int main(void)
{
    printf("/* Von bauen.sh erzeugt: erwartete Ergebnisse der Runden. */\n#include <stdint.h>\n");
    printf("const unsigned CT_RUNDEN = %uu;\nconst uint64_t CT_ERWARTET[%u] = {\n", REF_RUNDEN, REF_RUNDEN);
    for (unsigned r = 0; r < REF_RUNDEN; r++) printf("    0x%016llXULL,\n", (unsigned long long)runde(r));
    printf("};\n");
    return 0;
}
#else

static void hilfe(void)
{
    fprintf(stderr, "ZenStep Code-Test " VERSION "\n"
            "  --log DATEI  --dauer SEKUNDEN  --wechsel  --maske HEX  --name TEXT\n"
            "  --compiler PFAD --compiler-art msvc|gcc --quelle DATEI --arbeit ORDNER --referenz DATEI\n");
}

static int lauf(int argc, char **argv)
{
    const char *log = NULL;
    double dauer = 0;
    unsigned long long maske = 0;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *w = i + 1 < argc ? argv[i + 1] : NULL;
        if (!strcmp(a, "--log") && w) { log = w; i++; }
        else if (!strcmp(a, "--dauer") && w) { dauer = atof(w); i++; }
        else if (!strcmp(a, "--wechsel")) g_wechsel = 1;
        else if (!strcmp(a, "--maske") && w) { maske = strtoull(w, NULL, 16); i++; }
        else if (!strcmp(a, "--name") && w) { snprintf(g_name, sizeof g_name, "%s", w); i++; }
        else if (!strcmp(a, "--compiler") && w) { snprintf(g_compiler, sizeof g_compiler, "%s", w); i++; }
        else if (!strcmp(a, "--compiler-art") && w) { g_gcc = !strcmp(w, "gcc"); i++; }
        else if (!strcmp(a, "--quelle") && w) { snprintf(g_quelle, sizeof g_quelle, "%s", w); i++; }
        else if (!strcmp(a, "--arbeit") && w) { snprintf(g_arbeit, sizeof g_arbeit, "%s", w); i++; }
        else if (!strcmp(a, "--referenz") && w) { snprintf(g_referenz, sizeof g_referenz, "%s", w); i++; }
        else if (!strcmp(a, "--test-fehler") && w) {
            g_testfehler = !strcmp(w, "code") ? 1 : !strcmp(w, "ausnahme") ? 2 : !strcmp(w, "kompilat") ? 3 : !strcmp(w, "haenger") ? 4 : 0;
            i++;
        } else { hilfe(); return 2; }
    }
#ifdef _WIN32
    QueryPerformanceFrequency(&g_freq);
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
    orte_merken();
    AddVectoredExceptionHandler(1, ausnahme);
    SetUnhandledExceptionFilter(unbehandelt);
    if (maske) SetProcessAffinityMask(GetCurrentProcess(), (DWORD_PTR)maske);
    SetPriorityClass(GetCurrentProcess(), BELOW_NORMAL_PRIORITY_CLASS);
    HMODULE nt = GetModuleHandleW(L"ntdll.dll");
    g_anhalten = (NtProzessFn)(void *)GetProcAddress(nt, "NtSuspendProcess");
    g_fortsetzen = (NtProzessFn)(void *)GetProcAddress(nt, "NtResumeProcess");
    g_job = CreateJobObjectW(NULL, NULL);
    if (g_job) {
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION li; memset(&li, 0, sizeof li);
        li.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(g_job, JobObjectExtendedLimitInformation, &li, sizeof li);
    }
    if (log) g_log = oeffnen(log, L"abN");
    g_zufall ^= (u64)GetCurrentProcessId() * 0x9E3779B97F4A7C15ULL ^ (u64)GetTickCount64();
#else
    struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_sigaction = signal_fehler; sa.sa_flags = SA_SIGINFO;
    sigaction(SIGILL, &sa, NULL); sigaction(SIGSEGV, &sa, NULL); sigaction(SIGFPE, &sa, NULL); sigaction(SIGBUS, &sa, NULL);
    if (maske) {
        cpu_set_t satz; CPU_ZERO(&satz);
        for (int b = 0; b < 64; b++) if (maske >> b & 1) CPU_SET(b, &satz);
        sched_setaffinity(0, sizeof satz, &satz);
    }
    if (log) g_log = fopen(log, "ab");
    g_zufall ^= (u64)getpid() * 0x9E3779B97F4A7C15ULL ^ (u64)time(NULL);
#endif
    /* Ohne das angegebene Protokoll sähe ZenStep nur einen stummen Prozess und hielte das für einen hängenden Kern. */
    if (log && !g_log) { fprintf(stderr, "Protokoll nicht beschreibbar: %s\n", log); return 2; }
    if (!g_log) g_log = stdout;
    if (!g_zufall) g_zufall = 1;
    g_start = jetzt();
    g_ende = dauer > 0 ? g_start + dauer : 0;
    g_runde = zufall() % CT_RUNDEN;
    int compiler = g_compiler[0] && g_quelle[0] && g_arbeit[0], quelle_fehlt = 0;
    if (compiler) {
        u64 hq = 0, nq = 0, hc = 0, nc = 0;
        if (datei_hash(g_quelle, &hq, &nq)) {
            datei_hash(g_compiler, &hc, &nc);
            g_merkmal = splitmix(hq ^ splitmix(nq) ^ splitmix(hc ^ nc));
        } else {
            quelle_fehlt = 1; compiler = 0;
        }
    }
    melde("START Code-Test " VERSION ": %u Funktionen, %u Runden, Lastwechsel %s, Compiler %s", CT_ANZAHL, CT_RUNDEN,
          g_wechsel ? "ja" : "nein", compiler ? g_compiler : "nein");
    if (quelle_fehlt) melde("HINWEIS Compiler: Quelldatei %s fehlt, der Abschnitt Compiler entfällt", g_quelle);
    stand(1);
    double naechste_kompilierung = g_start + 3.0;
    unsigned schub = 0;
    while (!zeit_um()) {
        if (compiler && jetzt() >= naechste_kompilierung) {
            int f = abschnitt_compiler();
            if (f == 2) compiler = 0;
            else if (f) return 3;
            naechste_kompilierung = jetzt() + zufall_bereich(6, 12);
            continue;
        }
        if (abschnitt_code(jetzt() + zufall_bereich(1000, 4000) / 1000.0)) return 3;
        if (++schub % 5 == 0 && abschnitt_speicher()) return 3;
        if (g_wechsel && !zeit_um()) { g_phase = "Pause"; schlafen_ms(zufall_bereich(50, 700)); }
    }
    stand(1);
    melde("ENDE ohne Fehler");
    return 0;
}

#ifdef _WIN32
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
#else
int main(int argc, char **argv) { return lauf(argc, argv); }
#endif
#endif
