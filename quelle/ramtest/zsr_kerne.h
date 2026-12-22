/*
 * ZenStep RAM-Test: Testkerne. Diese Datei wird zweimal eingebunden, einmal für AVX-512 (ISA 512)
 * und einmal für AVX2 (ISA 256). Jede Funktion bekommt dabei das Kürzel der Befehlssatzbreite.
 *
 * Eine Zeile ist eine 64-Byte-Cachezeile (8 x 64 Bit). Geschrieben wird immer mit Non-Temporal-Stores:
 * Die Daten gehen am Cache vorbei in den Speicher, damit auch der 3D V-Cache keine Zugriffe abfängt
 * und das anschließende Lesen wirklich aus dem DRAM kommt.
 *
 * Reihenfolge: Ein Durchgang läuft am Stück oder mit Zeilensprung. Am Stück bleibt eine Zeile im DRAM für
 * viele Zugriffe offen, der Datenbus ist am besten ausgelastet. Mit Zeilensprung liegt jeder Zugriff innerhalb
 * eines Fensters von 1 MB rund 633 KB hinter dem vorigen (Fenster mal Goldener Schnitt) und trifft damit eine
 * andere Zeile im DRAM, meist auch eine andere Bank. Der Speichercontroller muss für jeden Zugriff eine Zeile
 * öffnen und wieder schließen. Das prüft tRCD, tRP, tRAS, tWR, tRTP, tRRD und tFAW bei jedem Zugriff. Laut
 * Datenblatt braucht ein Modul bei ständig wechselnden Zeilen (IDD7) auch deutlich mehr Strom als beim Lesen oder
 * Schreiben am Stück (IDD4R, IDD4W), solange der Datenbus dabei ausgelastet bleibt. Die Zugriffe innerhalb einer
 * Speicherseite kommen nicht der Reihe nach, damit kein Prefetcher der CPU daraus wieder einen Datenstrom am
 * Stück macht.
 * Jede Cachezeile kommt trotzdem genau einmal je Durchgang an die Reihe, denn der Sprung ist ungerade und das
 * Fenster eine Zweierpotenz. Gehämmert wird nicht: Eine Zeile im DRAM wird je Durchgang nur so oft geöffnet,
 * wie sie Cachezeilen hat (64 je Teilkanal), danach zieht das Fenster weiter.
 */

#define VERBINDE2(a, b) a##b
#define VERBINDE(a, b) VERBINDE2(a, b)
#define N(name) VERBINDE(name, ISA)

/* ---------------------------------------------------------------- Grundbausteine */

static inline void N(strom)(zeile_t *ziel, zeile_t wert)
{
#if ISA == 512
    _mm512_stream_si512((__m512i *)ziel, (__m512i)wert);
#else
    union { zeile_t v; __m256i h[2]; } u;
    u.v = wert;
    _mm256_stream_si256((__m256i *)ziel, u.h[0]);
    _mm256_stream_si256((__m256i *)ziel + 1, u.h[1]);
#endif
}

static inline int N(gleich)(zeile_t a, zeile_t b)
{
#if ISA == 512
    return _mm512_cmpneq_epu64_mask((__m512i)a, (__m512i)b) == 0;
#else
    union { zeile_t v; __m256i h[2]; } u;
    u.v = a ^ b;
    return _mm256_testz_si256(u.h[0], u.h[0]) & _mm256_testz_si256(u.h[1], u.h[1]);
#endif
}

/* Zufallsmuster aus Zeilennummer und Startwert, ohne Tabelle reproduzierbar (zweimal Xorshift). */
static inline zeile_t N(zufallsmuster)(uint64_t zeile, uint64_t saat)
{
    const zeile_t spuren = { 0, 1, 2, 3, 4, 5, 6, 7 };
    zeile_t x = spuren + zeile * 8;
    x ^= saat;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    x += 0x9E3779B97F4A7C15ull;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return x;
}

/* Muster mit vielen Bitwechseln: Grundmuster je Spur verschieden rotiert, jede zweite Zeile invertiert. */
static inline zeile_t N(wechselmuster)(uint64_t zeile, uint64_t grund)
{
    const zeile_t spuren = { 0, 1, 2, 3, 4, 5, 6, 7 };
    zeile_t r = (spuren + zeile * 8) & 63;
    zeile_t m = { grund, grund, grund, grund, grund, grund, grund, grund };
    zeile_t x = (m << r) | (m >> ((64 - r) & 63));
    if (zeile & 1) x = ~x;
    return x;
}

/* Byte-Adresse jedes 64-Bit-Worts der Zeile im gesamten Testbereich, mit Startwert verknüpft. */
static inline zeile_t N(adressmuster)(uint64_t byte, uint64_t saat)
{
    const zeile_t spuren = { 0, 8, 16, 24, 32, 40, 48, 56 };
    zeile_t x = spuren + byte;
    return x ^ saat;
}

/* Nummer der k-ten Zeile eines Durchgangs über L Zeilen. Ein Rest, der kein ganzes Fenster füllt, läuft am Stück. */
static inline size_t N(folge)(size_t k, size_t L, int art)
{
    size_t i = k;
    if (art & F_SPRUNG) {
        size_t f = k & ~(ZSR_FENSTER - 1);
        if (f + ZSR_FENSTER <= L) i = f | (((k - f) * ZSR_SPRUNG) & (ZSR_FENSTER - 1));
    }
    return (art & F_AB) ? L - 1 - i : i;
}

/* Beim Zeilensprung hilft kein Prefetcher der CPU: Die übernächsten Zeilen werden von Hand angefordert,
   damit genug Zugriffe gleichzeitig unterwegs sind und der Speicher ausgelastet bleibt. */
#define N_VORAUS(zeiger, k, L, art) do { \
        if (((art) & F_SPRUNG) && (k) + ZSR_VORAUS < (L)) \
            _mm_prefetch((const char *)&(zeiger)[N(folge)((k) + ZSR_VORAUS, (L), (art))], _MM_HINT_T0); \
    } while (0)

#define N_PRUEFE(arbeiter, zeiger, erwartet, index) do { \
        zeile_t _gelesen = *(zeiger); \
        zeile_t _erwartet = (erwartet); \
        if (!N(gleich)(_gelesen, _erwartet)) { \
            uint64_t _g[8], _e[8]; \
            memcpy(_g, &_gelesen, 64); memcpy(_e, &_erwartet, 64); \
            fehler_melden((arbeiter), (index), _g, _e); \
        } \
    } while (0)

#define N_STOPP(k) if (((k) & 0x3FFF) == 0 && atomic_load_explicit(&g_stopp, memory_order_relaxed)) return

/* ---------------------------------------------------------------- Schritt 1: Zufallsmuster, volle Bandbreite */

static void N(k_zufall)(Arbeiter *a, uint64_t saat, int art)
{
    zeile_t *p = a->zeilen;
    const size_t L = a->anzahl;
    const uint64_t g0 = a->erste;
    for (size_t k = 0; k < L; k++) {
        size_t i = N(folge)(k, L, art);
        N(strom)(&p[i], N(zufallsmuster)(g0 + i, saat));
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < L; k++) {
        N_VORAUS(p, k, L, art);
        size_t i = N(folge)(k, L, art);
        N_PRUEFE(a, &p[i], N(zufallsmuster)(g0 + i, saat), i);
        N_STOPP(k);
    }
    zaehlen(a, 2 * L);
}

/* Für „Refresh unter Last“: Füllen und Prüfen getrennt, dazwischen ruht der Bereich. */
static void N(k_fuellen)(Arbeiter *a, uint64_t saat)
{
    zeile_t *p = a->zeilen;
    const size_t L = a->anzahl;
    const uint64_t g0 = a->erste;
    for (size_t i = 0; i < L; i++) {
        N(strom)(&p[i], N(zufallsmuster)(g0 + i, saat));
        N_STOPP(i);
    }
    _mm_sfence();
    zaehlen(a, L);
}

static void N(k_pruefen)(Arbeiter *a, uint64_t saat)
{
    zeile_t *p = a->zeilen;
    const size_t L = a->anzahl;
    const uint64_t g0 = a->erste;
    for (size_t i = 0; i < L; i++) {
        N_PRUEFE(a, &p[i], N(zufallsmuster)(g0 + i, saat), i);
        N_STOPP(i);
    }
    zaehlen(a, L);
}

/* ---------------------------------------------------------------- Schritt 2: Spiegelkopie 512 Bit
 * Wie MirrorMove128 von anta777, aber mit 64-Byte-Zeilen: Hälfte A füllen, gespiegelt und invertiert
 * nach B kopieren (Lesen und Schreiben im Wechsel), B prüfen, zurückkopieren, A prüfen.
 * Mit Zeilensprung springen Quelle und Ziel gleichzeitig durch ihre Hälften. */

static void N(k_spiegel)(Arbeiter *a, uint64_t saat, int art)
{
    zeile_t *p = a->zeilen;
    const size_t H = a->anzahl / 2, L = 2 * H;
    const uint64_t g0 = a->erste;
    const zeile_t maske = { 0x5A5A5A5A5A5A5A5Aull, 0x5A5A5A5A5A5A5A5Aull, 0x5A5A5A5A5A5A5A5Aull, 0x5A5A5A5A5A5A5A5Aull,
                            0x5A5A5A5A5A5A5A5Aull, 0x5A5A5A5A5A5A5A5Aull, 0x5A5A5A5A5A5A5A5Aull, 0x5A5A5A5A5A5A5A5Aull };
    zeile_t *q = p + (L - 1);           /* q[-i] ist das Spiegelbild von p[i] */
    for (size_t k = 0; k < H; k++) {
        size_t i = N(folge)(k, H, art);
        N(strom)(&p[i], N(zufallsmuster)(g0 + i, saat));
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < H; k++) {
        N_VORAUS(p, k, H, art);
        size_t i = N(folge)(k, H, art);
        zeile_t v = p[i];
        N(strom)(q - i, ~v);
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < H; k++) {
        if ((art & F_SPRUNG) && k + ZSR_VORAUS < H) _mm_prefetch((const char *)(q - N(folge)(k + ZSR_VORAUS, H, art)), _MM_HINT_T0);
        size_t i = N(folge)(k, H, art);
        N_PRUEFE(a, q - i, ~N(zufallsmuster)(g0 + i, saat), L - 1 - i);
        N_STOPP(k);
    }
    for (size_t k = 0; k < H; k++) {
        if ((art & F_SPRUNG) && k + ZSR_VORAUS < H) _mm_prefetch((const char *)(q - N(folge)(k + ZSR_VORAUS, H, art)), _MM_HINT_T0);
        size_t i = N(folge)(k, H, art);
        zeile_t v = *(q - i);
        N(strom)(&p[i], v ^ maske);
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < H; k++) {
        N_VORAUS(p, k, H, art);
        size_t i = N(folge)(k, H, art);
        N_PRUEFE(a, &p[i], ~N(zufallsmuster)(g0 + i, saat) ^ maske, i);
        N_STOPP(k);
    }
    zaehlen(a, 7 * H);
}

/* ---------------------------------------------------------------- Schritt 3: Blockgrößen 1 bis 32 MB
 * Wie im Profil DDR5 Ryzen3D: Block schreiben und sofort prüfen, Block für Block.
 * Mit Zeilensprung springen die Zugriffe innerhalb des Blocks. */

static void N(k_bloecke)(Arbeiter *a, uint64_t saat, size_t block, int art)
{
    const size_t L = a->anzahl;
    const uint64_t g0 = a->erste;
    if (block == 0 || block > L) block = L;
    for (size_t b0 = 0; b0 < L; b0 += block) {
        const size_t n = b0 + block < L ? block : L - b0;
        zeile_t *p = a->zeilen + b0;
        const uint64_t g = g0 + b0;
        uint64_t s = saat ^ (b0 * 0x2545F4914F6CDD1Dull);
        for (size_t k = 0; k < n; k++) {
            size_t i = N(folge)(k, n, art);
            N(strom)(&p[i], N(zufallsmuster)(g + i, s));
        }
        _mm_sfence();
        for (size_t k = 0; k < n; k++) {
            N_VORAUS(p, k, n, art);
            size_t i = N(folge)(k, n, art);
            N_PRUEFE(a, &p[i], N(zufallsmuster)(g + i, s), b0 + i);
        }
        if (atomic_load_explicit(&g_stopp, memory_order_relaxed)) return;
    }
    zaehlen(a, 2 * L);
}

/* ---------------------------------------------------------------- Schritt 4: Bitmuster mit vielen Wechseln
 * Lauf mit Invertierung (MATS+): Muster schreiben, aufsteigend lesen und invertiert zurückschreiben,
 * absteigend lesen und wieder umdrehen, zum Schluss prüfen. Die Grundmuster kippen zwischen den
 * beiden 32-Bit-Hälften jedes Worts alle Bits, also bei jedem Datentakt auf dem Bus.
 * Mit Zeilensprung folgt weiter auf jede Zeile eine invertierte, weil der Sprung ungerade ist. */

static void N(k_bitmuster)(Arbeiter *a, uint64_t grund, int art)
{
    zeile_t *p = a->zeilen;
    const size_t L = a->anzahl;
    const uint64_t g0 = a->erste;
    const int zurueck = art ^ F_AB;
    for (size_t k = 0; k < L; k++) {
        size_t i = N(folge)(k, L, art);
        N(strom)(&p[i], N(wechselmuster)(g0 + i, grund));
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < L; k++) {
        N_VORAUS(p, k, L, art);
        size_t i = N(folge)(k, L, art);
        zeile_t m = N(wechselmuster)(g0 + i, grund);
        N_PRUEFE(a, &p[i], m, i);
        N(strom)(&p[i], ~m);
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < L; k++) {
        N_VORAUS(p, k, L, zurueck);
        size_t i = N(folge)(k, L, zurueck);
        zeile_t m = N(wechselmuster)(g0 + i, grund);
        N_PRUEFE(a, &p[i], ~m, i);
        N(strom)(&p[i], m);
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < L; k++) {
        N_VORAUS(p, k, L, art);
        size_t i = N(folge)(k, L, art);
        N_PRUEFE(a, &p[i], N(wechselmuster)(g0 + i, grund), i);
        N_STOPP(k);
    }
    zaehlen(a, 6 * L);
}

/* ---------------------------------------------------------------- Schritt 5: Zufallszugriffe
 * Füllen, dann einzelne Zeilen kreuz und quer lesen, prüfen und zurückschreiben. Fast jeder Zugriff
 * öffnet eine andere Zeile im DRAM (tRRD, tFAW, tRC). 16 Zugriffe sind per Prefetch gleichzeitig unterwegs. */

static void N(k_zugriffe)(Arbeiter *a, uint64_t saat)
{
    zeile_t *p = a->zeilen;
    const size_t L = a->anzahl;
    const uint64_t g0 = a->erste;
    for (size_t i = 0; i < L; i++) {
        N(strom)(&p[i], N(zufallsmuster)(g0 + i, saat));
        N_STOPP(i);
    }
    _mm_sfence();
    enum { V = 16 };
    size_t ring[V];
    uint64_t r = a->zufall;
    for (int k = 0; k < V; k++) {
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        ring[k] = (size_t)(((unsigned __int128)r * L) >> 64);
        _mm_prefetch((const char *)&p[ring[k]], _MM_HINT_T0);
    }
    const size_t M = L;
    for (size_t k = 0; k < M; k++) {
        size_t i = ring[k % V];
        zeile_t e = N(zufallsmuster)(g0 + i, saat);
        N_PRUEFE(a, &p[i], e, i);
        N(strom)(&p[i], e);
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        size_t j = (size_t)(((unsigned __int128)r * L) >> 64);
        ring[k % V] = j;
        _mm_prefetch((const char *)&p[j], _MM_HINT_T0);
        N_STOPP(k);
    }
    _mm_sfence();
    a->zufall = r;
    for (size_t i = 0; i < L; i++) {
        N_PRUEFE(a, &p[i], N(zufallsmuster)(g0 + i, saat), i);
        N_STOPP(i);
    }
    zaehlen(a, 2 * L + 2 * M);
}

/* ---------------------------------------------------------------- Schritt 6: Adresstest
 * Jedes Wort enthält seine eigene Adresse: Fehler in der Adressierung landen an der falschen Stelle. */

static void N(k_adresse)(Arbeiter *a, uint64_t saat)
{
    zeile_t *p = a->zeilen;
    const size_t L = a->anzahl;
    const uint64_t b0 = a->erste * 64;
    for (size_t i = 0; i < L; i++) {
        N(strom)(&p[i], N(adressmuster)(b0 + i * 64, saat));
        N_STOPP(i);
    }
    _mm_sfence();
    for (size_t i = 0; i < L; i++) {
        N_PRUEFE(a, &p[i], N(adressmuster)(b0 + i * 64, saat), i);
        N_STOPP(i);
    }
    for (size_t k = 0; k < L; k++) {
        size_t i = L - 1 - k;
        N(strom)(&p[i], ~N(adressmuster)(b0 + i * 64, saat));
        N_STOPP(k);
    }
    _mm_sfence();
    for (size_t k = 0; k < L; k++) {
        size_t i = L - 1 - k;
        N_PRUEFE(a, &p[i], ~N(adressmuster)(b0 + i * 64, saat), i);
        N_STOPP(k);
    }
    zaehlen(a, 4 * L);
}

const Kerne N(kerne) = {
    N(k_zufall), N(k_fuellen), N(k_pruefen), N(k_spiegel), N(k_bloecke), N(k_bitmuster), N(k_zugriffe), N(k_adresse)
};

#undef N
#undef N_PRUEFE
#undef N_VORAUS
#undef N_STOPP
#undef VERBINDE
#undef VERBINDE2
