exec(open('lt_fair.py').read())
KS = {'sh': {'B': 0.68, 'C': 1.34}, 'hi': {'B': 0.75, 'C': 0.78}}
fnB, fnC = METHODS['B global (well designed)'], METHODS['C local (single scale)']
def blend_fn(wB, edit):
    """Mix of B and C at their equal-strength settings; k scales both (k = 1 → that strength)."""
    def fn(L, sh, hi):
        k = sh if edit == 'sh' else -hi
        sgn = 1 if edit == 'sh' else -1
        kB, kC = KS[edit]['B']*k, KS[edit]['C']*k
        gB = fnB(L, kB if edit == 'sh' else 0, -kB if edit == 'hi' else 0)
        gC = fnC(L, kC if edit == 'sh' else 0, -kC if edit == 'hi' else 0)
        return wB*gB + (1-wB)*gC
    return fn
