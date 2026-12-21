#!/usr/bin/env python3
# Erzeugt den Code für den ZenStep-Code-Test.
# ct_funktionen.c: einige tausend verschiedene Funktionen mit Sprüngen, Sprungtabellen, Schleifen, Divisionen,
# Tabellenzugriffen und Aufrufen untereinander. Der Kern muss dadurch wie beim Kompilieren ständig neuen Code laden
# und Sprünge vorhersagen, statt eine kleine Schleife zu wiederholen.
# kompilat.c: eigenständige Quelldatei ohne Header, die der Code-Test mit cl.exe oder cc1 (GCC) übersetzt.
# Alles ist mit festen Startwerten erzeugt, also bei jedem Lauf gleich.
import random
import sys
import os

VARS = ['a', 'b', 'c', 'd']


def konst(z):
    return '0x%016XULL' % z.getrandbits(64)


def ungerade(z):
    return '0x%016XULL' % (z.getrandbits(64) | 1)


def drei(z):
    x, y, w = z.sample(VARS, 3)
    return x, y, w


def op(z, praefix, nummer, aufrufbar):
    x, y, w = drei(z)
    k = z.randint(1, 63)
    art = z.choices(range(13), weights=[9, 9, 7, 6, 6, 1, 5, 7, 4, 2, 5, 2, 0 if not aufrufbar else 2])[0]
    if art == 0:
        return '%s += %s ^ %s;' % (x, y, konst(z))
    if art == 1:
        return '%s ^= ROTL(%s, %d);' % (x, y, k)
    if art == 2:
        return '%s -= %s * %s;' % (x, y, ungerade(z))
    if art == 3:
        return '%s = (%s ^ (%s >> %d)) * %s;' % (x, x, x, k, ungerade(z))
    if art == 4:
        return '%s += (%s & %s) | (%s >> %d);' % (x, y, konst(z), w, k)
    if art == 5:
        return '%s ^= %s / ((%s & 0xFFFFFFFFULL) | 1);' % (x, y, w)
    if art == 6:
        return '%s += (%s < %s) ? %s : %s;' % (x, y, w, konst(z), konst(z))
    if art == 7:
        return 'if (%s & 0x%XULL) { %s += %s; %s ^= %s; } else { %s ^= ROTL(%s, %d); }' % (
            x, 1 << z.randint(0, 63), y, konst(z), w, x, y, w, k)
    if art == 8:
        k2, k3 = z.randint(1, 63), z.randint(1, 63)
        return ('switch ((%s >> %d) & 7) { case 0: %s += %s; break; case 1: %s ^= %s; break; '
                'case 2: %s = ROTL(%s, %d); break; case 3: %s -= %s; break; case 4: %s *= %s; break; '
                'case 5: %s ^= %s >> %d; break; case 6: %s += TAB[%s & 255]; break; default: %s = ~%s; break; }') % (
            y, z.randint(0, 61), x, konst(z), x, konst(z), x, x, k2, x, w, x, ungerade(z), x, w, k3, x, w, x, x)
    if art == 9:
        return 'for (unsigned i = 0; i < (unsigned)(%s & 3) + 1; i++) { %s = ROTL(%s, %d) + %s; }' % (x, y, y, k, w)
    if art == 10:
        return '%s ^= TAB[(%s >> %d) & 255];' % (x, y, z.randint(0, 56))
    if art == 11:
        return '%s = %s * %s + (%s >> %d);' % (x, y, ungerade(z), w, k)
    ziel = z.randrange(nummer)
    return '{ u64 t[4] = { a, b, c, d }; %s ^= %s%d(t); }' % (x, praefix, ziel)


def funktion(z, praefix, nummer, speicher):
    zeilen = ['%su64 %s%d(u64 *s)' % (speicher, praefix, nummer), '{', '    u64 a = s[0], b = s[1], c = s[2], d = s[3];']
    anzahl = z.randint(10, 16)
    sprung = 0
    for _ in range(anzahl):
        zeile = op(z, praefix, nummer, nummer > 0)
        if zeile.startswith(('if', 'switch', 'for')):
            sprung += 1
        zeilen.append('    ' + zeile)
    while sprung < 2:
        while True:
            zeile = op(z, praefix, nummer, False)
            if zeile.startswith(('if', 'switch', 'for')):
                break
        zeilen.append('    ' + zeile)
        sprung += 1
    a, b = z.randint(1, 63), z.randint(1, 63)
    zeilen.append('    s[0] = a; s[1] = b; s[2] = c; s[3] = d;')
    zeilen.append('    return a ^ ROTL(c, %d) ^ (d >> %d) ^ b;' % (a, b))
    zeilen.append('}')
    return '\n'.join(zeilen)


def tabelle(z):
    werte = [konst(z) for _ in range(256)]
    teile = []
    for i in range(0, 256, 4):
        teile.append('    ' + ', '.join(werte[i:i + 4]) + ',')
    return 'static const u64 TAB[256] = {\n' + '\n'.join(teile) + '\n};'


def datei(z, praefix, anzahl, speicher, kopf, tabname, extern_anzahl):
    teile = [kopf, 'typedef unsigned long long u64;', '#define ROTL(v, k) (((v) << (k)) | ((v) >> (64 - (k))))', tabelle(z)]
    for i in range(anzahl):
        teile.append(funktion(z, praefix, i, speicher))
    namen = ',\n'.join('    %s%d' % (praefix, i) for i in range(anzahl))
    teile.append('u64 (*const %s[%d])(u64 *) = {\n%s\n};' % (tabname, anzahl, namen))
    if extern_anzahl:
        teile.append('const unsigned %s = %du;' % (extern_anzahl, anzahl))
    return '\n\n'.join(teile) + '\n'


def main():
    ziel = sys.argv[1] if len(sys.argv) > 1 else '.'
    anzahl = int(sys.argv[2]) if len(sys.argv) > 2 else 8000
    kompilat = int(sys.argv[3]) if len(sys.argv) > 3 else 1500
    kopf = '/* Von erzeugen.py erzeugt, bitte nicht von Hand ändern. */'
    with open(os.path.join(ziel, 'ct_funktionen.c'), 'w', encoding='utf-8', newline='\n') as f:
        f.write(datei(random.Random(20261122), 'F', anzahl, 'static ', kopf, 'CT_TAB', 'CT_ANZAHL'))
    kopf2 = ('/* ZenStep Code-Test: Quelldatei für den Compiler. Der Code-Test übersetzt sie immer wieder und vergleicht\n'
             '   das Ergebnis. Von erzeugen.py erzeugt, bitte nicht von Hand ändern. */')
    with open(os.path.join(ziel, 'kompilat.c'), 'w', encoding='utf-8', newline='\n') as f:
        f.write(datei(random.Random(31415926), 'K', kompilat, '', kopf2, 'K_TAB', None))


if __name__ == '__main__':
    main()
