"""The LZMA fixtures of the decoder (tests/run.lua): raw LZMA1 streams of Python's lzma module
(liblzma of xz, an encoder that is not the LZMA SDK's), with an end mark, of
synthetic data. Run: python3 -I gen.py (in this folder). MANIFEST.txt: NAME lc lp pb SIZE ADLER32,
where SIZE and ADLER32 are of the bytes that the stream gives."""
import lzma, random, zlib

random.seed(13)
cases = []


def add(name, data, lc=3, lp=0, pb=2, preset=9 | lzma.PRESET_EXTREME, dict_size=None):
    lp = min(lp, 4 - lc)
    f = {'id': lzma.FILTER_LZMA1, 'preset': preset, 'lc': lc, 'lp': lp, 'pb': pb}
    if dict_size:
        f['dict_size'] = dict_size
    open(name + '.lz', 'wb').write(lzma.compress(data, format=lzma.FORMAT_RAW, filters=[f]))
    cases.append((name, lc, lp, pb, len(data), zlib.adler32(data)))


words = b'the quick brown fox jumps over lazy dog sun moon star sea'.split()
add('empty', b'')
add('one', b'A')
add('two', b'ab')
for i in range(5):
    add(f'rand{i}', random.randbytes(random.choice([10, 300, 3000])), lc=random.randint(0, 4), lp=random.randint(0, 2), pb=random.randint(0, 4))
for i in range(5):
    add(f'text{i}', b' '.join(random.choice(words) for _ in range(random.choice([100, 2000]))), lc=random.randint(0, 4),
        lp=random.randint(0, 2), pb=random.randint(0, 4), preset=random.choice([0, 6, 9 | lzma.PRESET_EXTREME]))
for i in range(4):
    add(f'run{i}', bytes([random.randint(0, 255)]) * random.choice([2, 273, 274, 5000]), pb=random.randint(0, 4))
for i in range(4):
    recs = b''.join(bytes([random.randint(0, 3), random.randint(0, 255), 0, 0]) + random.randint(0, 999).to_bytes(4, 'little')
                    for _ in range(random.choice([10, 500])))
    add(f'rec{i}', recs, lc=random.randint(0, 3), lp=random.choice([0, 2]), pb=random.choice([0, 2]))
for i in range(3):
    chunks = [random.randbytes(random.randint(1, 1500)) for _ in range(10)]
    add(f'mix{i}', b''.join(random.choice(chunks) for _ in range(20)), lc=random.randint(0, 4), lp=random.randint(0, 4), pb=random.randint(0, 4))
add('small-dict', b' '.join(random.choice(words) for _ in range(3000)), dict_size=4096)
with open('MANIFEST.txt', 'w') as fh:
    for c in cases:
        fh.write(' '.join(map(str, c)) + '\n')
print(len(cases), 'streams')
