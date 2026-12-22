# LZMA.lua

LZMA1 compression and decompression in plain Lua 5.1, for World of Warcraft addons: a port to
Lua of the [LZMA SDK](https://www.7-zip.org/sdk.html) by Igor Pavlov, the author of 7-Zip.

It needs no bit library and no C, so it runs in the game, in Lua 5.1, and in LuaJIT. The encoder
gives the same stream as the SDK's own encoder to the byte.

## Credit and licence

The algorithms and the structure of the code are the LZMA SDK's: the decoder follows
`LzmaSpec.cpp`, and the encoder follows `LzmaEnc.c` and the BT4 match finder of `LzFind.c`, of
SDK version 24.09. The LZMA SDK is placed in the public domain by Igor Pavlov, and so is this
port; see `LICENSE`. LZMA.lua is not an official LZMA SDK release and is not endorsed by its
author. If you use it in work you publish, credit the LZMA SDK by Igor Pavlov
(https://www.7-zip.org/sdk.html).

## Use

In an addon, list the file in the `.toc`. The file puts the module in the addon's namespace and
makes no global name:

```
Libs\LZMA\LZMA.lua
MyAddon.lua
```

```lua
local _, ns = ...
local Lzma = ns.Lzma

local props = { lc = 3, lp = 0, pb = 0 }
local packed = Lzma.encode(text, props)
local back = Lzma.decode(packed, props, #text)
```

Outside the game, `local Lzma = dofile("LZMA.lua")`.

- `Lzma.decode(data, props, size)` returns the decoded string, or raises an error (a short text)
  when `data` is not a valid stream. `data` is a raw LZMA1 stream (no header). `props` is
  `{ lc = 0..8, lp = 0..4, pb = 0..4, dict = bytes }` (`dict` is optional). `size` is the number
  of bytes out; an end marker after them is accepted. A cut or changed stream stops with an
  error: it cannot loop for ever.
- `Lzma.encode(data, props, yield)` returns the raw LZMA1 stream of the string `data` (no
  header). `props` is `{ lc, lp, pb, dict, fb, mc, algo, endMark }`, as the SDK's
  `CLzmaEncProps`: `dict` 1 to 2^25 bytes (the default is the size of the data, at least 4096),
  `fb` 5 to 273 (the fast bytes), `mc` the cut value of the match finder, `algo` 1 (the optimum
  parser) or 0 (the fast parser), `endMark` true for an end marker. `yield` is optional: it is
  called after every 16 positions, so an addon can yield a coroutine from it and spread a long
  encode over frames.
- `Lzma.encodeFast(data, props, yield)` returns a raw LZMA1 stream of `data` in much less time
  than `Lzma.encode`, and the stream is a little longer. `props` is `{ lc, depth, nice }`: `lc` 0
  to 8 (default 3), `depth` the most earlier places that it tries for a match at one position
  (default 32), `nice` the match length that ends a search (8 to 256, default 128). `lp` and `pb`
  are always 0, so decode it with `{ lc = lc, lp = 0, pb = 0 }`. It is not a port of the SDK and
  its stream is not the SDK's, but each LZMA1 decoder reads it. `yield` is as above.
- `Lzma.VERSION` is the version of the library.

The stream carries no properties and no size: store `lc`, `lp`, `pb` and the size next to it.
The equal call of the SDK is `LzmaEncode` with the same properties, `btMode` 1, `numHashBytes` 4
and one thread.

## Speed

One example, with Lua 5.1.5 (`gcc -O2`) on a 2.1 GHz Xeon: 351,543 bytes of JSON.

| Encoder | Bytes | Seconds |
|---|---|---|
| `Lzma.encode`, `fb` 64, `mc` 48, `algo` 1 (level 9 of the SDK) | 23,439 | 2.49 |
| `Lzma.encodeFast`, `depth` 128, `nice` 256 | 24,237 | 0.16 |
| `Lzma.encodeFast`, `depth` 32, `nice` 128 (the default) | 25,292 | 0.13 |
| `Lzma.encodeFast`, `depth` 8, `nice` 64 | 27,489 | 0.12 |

## Tests

```
make test                 # tests/run.lua with lua5.1 (LUA=luajit for LuaJIT)
make test-sdk             # the SDK's encoder gives the committed fixtures (a C and C++ compiler)
```

| Folder | Holds |
|---|---|
| `tests/fixtures/lzma/` | Streams of Python's `lzma` module (liblzma of xz, not the SDK), of synthetic data, for the decoder. `gen.py` writes them. |
| `tests/fixtures/lzma-enc/` | Streams of the SDK's encoder, for the encoder. The Lua encoder must give each to the byte. |
| `tests/sdk/` | The C++ test that makes and checks `lzma-enc` with the SDK. |
| `third_party/lzma-sdk/` | The SDK's C files that the C++ test needs (public domain). The game does not load them. |

The same fixtures check the Lua encoder and the SDK's encoder, so the two agree.
