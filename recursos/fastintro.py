#!/usr/bin/env python3
# RSFastIntro - acelera a sequencia de logos de abertura do Rocksmith 2014 (Mac).
#
# A abertura e uma animacao Flash (gfxassets/views/introsequence.gfx) guardada
# dentro de um .7z, que fica dentro do cache.psarc. O script dela faz
#   introTimeline.timeScale = 0.85
# Esta ferramenta troca SO esse numero (8 bytes) e reempacota tudo, usando
# apenas o que vem no macOS (python3, /usr/bin/tar, /usr/bin/openssl).
#
# Uso:
#   fastintro.py status <cache.psarc>                 -> imprime: original | patched <vel> | unknown
#   fastintro.py patch  <cache.psarc> <saida> <vel>   -> grava a versao acelerada em <saida>
# Codigos de saida: 0 ok, 2 ja acelerado, 3 formato desconhecido, 4 nao coube, 1 outro erro.

import os, re, shutil, struct, subprocess, sys, tempfile

KEY = "C53DB23870A1A2F71CAE64061FDD0E1157309DC85204D4C5BFDF25090DF2572C"  # chave publica da comunidade (TOC do psarc)
GFX = "gfxassets/views/introsequence.gfx"
ORIGINAL = 0.85
TAR = "/usr/bin/tar"
OPENSSL = "/usr/bin/openssl"

# push <double>, <int 1>, r1, 'introTimeline' ; getmember ; push '__set__timeScale' ; callmethod
PATTERN = re.compile(re.escape(b"\x06") + b"(.{8})" + re.escape(b"\x07\x01\x00\x00\x00\x04\x01\x08")
                     + b"." + re.escape(b"\x4e\x96\x02\x00\x08") + b"." + re.escape(b"\x52"), re.S)


class Fail(Exception):
    def __init__(self, code, msg):
        super().__init__(msg); self.code = code


def swf_double(v):           # double no formato do Flash: metades de 32 bits trocadas
    b = struct.pack("<d", v); return b[4:8] + b[0:4]


def read_double(b):
    return struct.unpack("<d", b[4:8] + b[0:4])[0]


def aes(data, decrypt):
    pad = (16 - len(data) % 16) % 16
    args = [OPENSSL, "enc", "-d" if decrypt else "-e", "-aes-256-cfb", "-K", KEY, "-iv", "0" * 32, "-nopad"]
    out = subprocess.run(args, input=data + b"\0" * pad, capture_output=True, check=True).stdout
    return out[:len(data)]


class Psarc:
    def __init__(self, path):
        self.d = bytearray(open(path, "rb").read())
        magic, ver, comp, self.toclen, self.esz, self.n, self.bs, flags = struct.unpack(">4sI4sIIIII", self.d[:32])
        if magic != b"PSAR" or comp != b"zlib" or self.esz != 30 or not flags & 4:
            raise Fail(3, "cache.psarc em formato desconhecido")
        self.toc = bytearray(aes(bytes(self.d[32:self.toclen]), True))
        self.nb = (self.toclen - 32 - self.n * self.esz) // 2
        self.bsz = list(struct.unpack(">%dH" % self.nb, self.toc[self.n * self.esz:self.n * self.esz + self.nb * 2]))
        self.ents = []
        for i in range(self.n):
            e = self.toc[i * self.esz:(i + 1) * self.esz]
            self.ents.append([struct.unpack(">I", e[16:20])[0], int.from_bytes(e[20:25], "big"), int.from_bytes(e[25:30], "big")])
        self.names = self.read(0).decode("utf8").split("\n")

    def read(self, i):
        import zlib
        bi, ln, off = self.ents[i]; out = b""; p = off
        while len(out) < ln:
            want = min(self.bs, ln - len(out)); z = self.bsz[bi] or self.bs
            blk = bytes(self.d[p:p + z]); p += z; bi += 1
            out += blk if z == want else zlib.decompress(blk)
        return out

    def entry(self, name):
        return self.names.index(name) + 1

    def replace(self, name, new):
        idx = self.entry(name); bi, ln, off = self.ents[idx]
        oldnb, newnb = -(-ln // self.bs), -(-len(new) // self.bs)
        nxt = min([e[2] for e in self.ents if e[2] > off] + [len(self.d)])
        if len(new) > nxt - off or newnb > oldnb:
            raise Fail(4, "o arquivo modificado nao coube no espaco original")
        self.d[off:nxt] = new + b"\0" * (nxt - off - len(new))
        for k in range(oldnb): self.bsz[bi + k] = 0
        for k in range(newnb):
            sz = min(self.bs, len(new) - k * self.bs); self.bsz[bi + k] = 0 if sz == self.bs else sz
        self.ents[idx][1] = len(new)
        self.toc[idx * self.esz + 20:idx * self.esz + 25] = len(new).to_bytes(5, "big")
        self.toc[self.n * self.esz:self.n * self.esz + self.nb * 2] = struct.pack(">%dH" % self.nb, *self.bsz)
        self.d[32:self.toclen] = aes(bytes(self.toc), False)


def find_intro(ps, tmp):
    """Acha qual .7z tem a abertura; devolve (nome_7z, bytes_7z, lista_de_arquivos)."""
    for name in ps.names:
        if not name.endswith(".7z"): continue
        data = ps.read(ps.entry(name))
        p = os.path.join(tmp, "probe.7z"); open(p, "wb").write(data)
        files = subprocess.run([TAR, "-tf", p], capture_output=True, text=True).stdout.splitlines()
        if GFX in files: return name, data, files
    raise Fail(3, "nao achei a animacao de abertura no cache.psarc")


def gfx_state(gfx):
    m = list(PATTERN.finditer(gfx))
    if len(m) != 1: return None, None
    return m[0], read_double(m[0].group(1))


def status(path):
    with tempfile.TemporaryDirectory() as tmp:
        ps = Psarc(path); name, data, files = find_intro(ps, tmp)
        x = os.path.join(tmp, "x"); os.mkdir(x)
        open(os.path.join(tmp, "a.7z"), "wb").write(data)
        subprocess.run([TAR, "-xf", os.path.join(tmp, "a.7z"), "-C", x, GFX], check=True)
        m, v = gfx_state(open(os.path.join(x, GFX), "rb").read())
        if m is None: return "unknown", None
        return ("original", v) if abs(v - ORIGINAL) < 1e-9 else ("patched", v)


def patch(src, dst, speed):
    with tempfile.TemporaryDirectory() as tmp:
        ps = Psarc(src); name, data, files = find_intro(ps, tmp)
        a7 = os.path.join(tmp, "a.7z"); open(a7, "wb").write(data)
        x = os.path.join(tmp, "x"); os.mkdir(x)
        subprocess.run([TAR, "-xf", a7, "-C", x], check=True)
        gp = os.path.join(x, GFX); gfx = bytearray(open(gp, "rb").read())
        m, v = gfx_state(gfx)
        if m is None: raise Fail(3, "a animacao de abertura tem um formato desconhecido")
        if abs(v - ORIGINAL) > 1e-9: raise Fail(2, "a abertura ja esta acelerada (%gx)" % v)
        gfx[m.start(1):m.end(1)] = swf_double(speed)
        open(gp, "wb").write(gfx)

        # reempacota o .7z na mesma ordem de arquivos (LZMA, como o original)
        lst = os.path.join(tmp, "files.txt"); open(lst, "w").write("\n".join(files) + "\n")
        n7 = os.path.join(tmp, "n.7z"); new7 = None
        for lvl in ("6", "9"):
            if os.path.exists(n7): os.remove(n7)
            subprocess.run([TAR, "--format", "7zip", "--options", "7zip:compression=lzma1,7zip:compression-level=" + lvl,
                            "-cf", n7, "-T", lst], cwd=x, check=True)
            cand = open(n7, "rb").read()
            if len(cand) <= len(data): new7 = cand; break
        if new7 is None: raise Fail(4, "o arquivo modificado ficou maior que o original")

        # confere o .7z novo: extrai e compara arquivo por arquivo
        y = os.path.join(tmp, "y"); os.mkdir(y)
        subprocess.run([TAR, "-xf", n7, "-C", y], check=True)
        for f in files:
            if open(os.path.join(x, f), "rb").read() != open(os.path.join(y, f), "rb").read():
                raise Fail(1, "verificacao do .7z falhou em " + f)

        ps.replace(name, new7)
        out = os.path.join(tmp, "out.psarc"); open(out, "wb").write(ps.d)

        # confere o psarc novo: tudo igual ao original, exceto o .7z trocado
        orig, chk = Psarc(src), Psarc(out)
        if orig.names != chk.names: raise Fail(1, "verificacao do psarc falhou (nomes)")
        for i, nm in enumerate(orig.names):
            want = new7 if nm == name else orig.read(i + 1)
            if chk.read(i + 1) != want: raise Fail(1, "verificacao do psarc falhou em " + nm)
        shutil.copyfile(out, dst)


def main():
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "status":
            s, v = status(sys.argv[2]); print(s if v is None or s == "original" else "%s %g" % (s, v)); return 0
        if len(sys.argv) == 5 and sys.argv[1] == "patch":
            patch(sys.argv[2], sys.argv[3], float(sys.argv[4])); print("ok"); return 0
        print(__doc__ or "uso: status|patch", file=sys.stderr); return 1
    except Fail as e:
        print(str(e), file=sys.stderr); return e.code
    except Exception as e:
        print("erro: %s" % e, file=sys.stderr); return 1


if __name__ == "__main__":
    sys.exit(main())
