--[[
LZMA.lua: LZMA1 in plain Lua 5.1, for World of Warcraft addons (no bit library, no C). A port to
Lua of the LZMA SDK by Igor Pavlov (https://www.7-zip.org/sdk.html), which is in the public
domain: the decoder of LzmaSpec.cpp, and the encoder of LzmaEnc.c with the BT4 match finder of
LzFind.c (SDK 24.09). The encoder gives the same stream as the SDK's LzmaEncode to the byte. A
second encoder, Lzma.encodeFast, is not a port: it is written for the speed of Lua.
README.md has the credit, the use and the tests.

How to load it:
  - an addon lists LZMA.lua in its .toc: the file puts the module in the addon's namespace, as
    ns.Lzma (the second value of ...). It makes no global name.
  - outside the game: local Lzma = dofile("LZMA.lua") (the file returns the module).

  Lzma.encode(data, props, yield)      the SDK's stream (see "the encoder")
  Lzma.encodeFast(data, props, yield)  a stream in much less time, not the SDK's (see "the fast encoder")
  Lzma.decode(data, props, size)   the decoded string; error (a short text) where data is not
                                   a valid stream
    data   the raw LZMA1 stream (5 bytes of range coder start, then the coded bits)
    props  { lc = 0..8, lp = 0..4, pb = 0..4, dict = bytes } (dict is optional: the window)
    size   the number of bytes out (required); an end marker after them is accepted

The window is the whole output (a table of byte numbers), so a distance can reach to its
start. Each step of the main loop puts at least one byte out or stops, and every read past the
end of data is an error: a bad stream cannot loop for ever.
Numbers are doubles: the range coder uses floor and multiplication on values below 2^32.
--]]

local _, ns = ...
local Lzma = {}
Lzma.VERSION = "1.1.0"
if type(ns) == "table" then ns.Lzma = Lzma end

local byte, char, concat, floor = string.byte, string.char, table.concat, math.floor

local function probs(n)
    local t = {}
    for k = 1, n do t[k] = 1024 end
    return t
end

function Lzma.decode(data, props, size)
    local lc, lp, pb = props.lc or 3, props.lp or 0, props.pb or 2
    if lc > 8 or lp > 4 or pb > 4 then error("bad properties", 0) end
    local dictSize = props.dict or 4294967296
    if dictSize < 4096 then dictSize = 4096 end
    local inSize = #data
    if inSize < 5 then error("the text ends too soon", 0) end
    if byte(data, 1) ~= 0 then error("a bad first byte", 0) end

    -- the range decoder
    local range, code, at = 4294967295, 0, 6
    for k = 2, 5 do code = code * 256 + byte(data, k) end
    if code == range then error("a bad range coder start", 0) end

    local function bit(p, i)
        local v = p[i]
        local bound = (range - range % 2048) / 2048 * v
        local b
        if code < bound then
            range = bound
            p[i] = v + (2048 - v - (2048 - v) % 32) / 32
            b = 0
        else
            range = range - bound
            code = code - bound
            p[i] = v - (v - v % 32) / 32
            b = 1
        end
        if range < 16777216 then
            if at > inSize then error("the text ends too soon", 0) end
            range = range * 256
            code = code * 256 + byte(data, at)
            at = at + 1
        end
        return b
    end

    local function direct(numBits)
        local res = 0
        for _ = 1, numBits do
            range = (range - range % 2) / 2
            local b = 0
            if code >= range then
                code = code - range
                b = 1
            end
            res = res * 2 + b
            if range < 16777216 then
                if at > inSize then error("the text ends too soon", 0) end
                range = range * 256
                code = code * 256 + byte(data, at)
                at = at + 1
            end
        end
        return res
    end

    -- a bit tree of numBits at p[base + 1 ..]
    local function tree(p, base, numBits)
        local m = 1
        for _ = 1, numBits do m = m * 2 + bit(p, base + m) end
        return m - 2 ^ numBits
    end

    local function reverse(p, base, numBits)
        local m, sym, w = 1, 0, 1
        for _ = 1, numBits do
            local b = bit(p, base + m)
            m = m * 2 + b
            sym = sym + b * w
            w = w * 2
        end
        return sym
    end

    -- the models
    local POS_STATES = 2 ^ pb
    local LP_MOD, LC_MUL, LC_DIV = 2 ^ lp, 2 ^ lc, 2 ^ (8 - lc)
    local literal = probs(0x300 * 2 ^ (lc + lp))
    local isMatch, isRep0Long = probs(192), probs(192)
    local isRep, isRepG0, isRepG1, isRepG2 = probs(12), probs(12), probs(12), probs(12)
    local posSlot = probs(4 * 64) -- 4 trees of 6 bits: tree k at (k * 64)
    local posDec = probs(115)
    local align = probs(16)

    local function lenDecoder()
        -- choice, choice2; low: 16 trees of 3 bits at 2 + s * 8; mid at 130 + s * 8; high at 258
        local p = probs(2 + 128 + 128 + 256)
        return function(posState)
            if bit(p, 1) == 0 then return tree(p, 2 + posState * 8, 3) end
            if bit(p, 2) == 0 then return 8 + tree(p, 130 + posState * 8, 3) end
            return 16 + tree(p, 258, 8)
        end
    end
    local lenDec, repLenDec = lenDecoder(), lenDecoder()

    local out, n = {}, 0
    local state, rep0, rep1, rep2, rep3 = 0, 0, 0, 0, 0

    while true do
        if n >= size and code == 0 then break end
        local posState = n % POS_STATES
        local isLit
        do
            local i = state * 16 + posState + 1
            local v = isMatch[i]
            local bound = (range - range % 2048) / 2048 * v
            if code < bound then
                range = bound
                isMatch[i] = v + (2048 - v - (2048 - v) % 32) / 32
                isLit = true
            else
                range = range - bound
                code = code - bound
                isMatch[i] = v - (v - v % 32) / 32
                isLit = false
            end
            if range < 16777216 then
                if at > inSize then error("the text ends too soon", 0) end
                range = range * 256
                code = code * 256 + byte(data, at)
                at = at + 1
            end
        end
        if isLit then
            -- a literal
            if n >= size then error("bytes past the size", 0) end
            local prev = n > 0 and out[n] or 0
            local base = 0x300 * ((n % LP_MOD) * LC_MUL + floor(prev / LC_DIV))
            local sym = 1
            if state >= 7 then
                local matchByte = out[n - rep0]
                repeat
                    local matchBit = matchByte >= 128 and 1 or 0
                    matchByte = (matchByte * 2) % 256
                    local b = bit(literal, base + (1 + matchBit) * 256 + sym)
                    sym = sym * 2 + b
                    if matchBit ~= b then break end
                until sym >= 256
            end
            -- (the bit decoder, inline: the hot loop)
            while sym < 256 do
                local i = base + sym
                local v = literal[i]
                local bound = (range - range % 2048) / 2048 * v
                if code < bound then
                    range = bound
                    literal[i] = v + (2048 - v - (2048 - v) % 32) / 32
                    sym = sym * 2
                else
                    range = range - bound
                    code = code - bound
                    literal[i] = v - (v - v % 32) / 32
                    sym = sym * 2 + 1
                end
                if range < 16777216 then
                    if at > inSize then error("the text ends too soon", 0) end
                    range = range * 256
                    code = code * 256 + byte(data, at)
                    at = at + 1
                end
            end
            n = n + 1
            out[n] = sym - 256
            if state < 4 then state = 0 elseif state < 10 then state = state - 3 else state = state - 6 end
        else
            local len
            if bit(isRep, state + 1) == 1 then
                if n >= size then error("bytes past the size", 0) end
                if n == 0 then error("a repeat at the start", 0) end
                if bit(isRepG0, state + 1) == 0 then
                    if bit(isRep0Long, state * 16 + posState + 1) == 0 then
                        state = state < 7 and 9 or 11
                        n = n + 1
                        out[n] = out[n - rep0 - 1]
                        len = -1
                    end
                else
                    local dist
                    if bit(isRepG1, state + 1) == 0 then
                        dist = rep1
                    else
                        if bit(isRepG2, state + 1) == 0 then
                            dist = rep2
                        else
                            dist = rep3
                            rep3 = rep2
                        end
                        rep2 = rep1
                    end
                    rep1 = rep0
                    rep0 = dist
                end
                if not len then
                    len = repLenDec(posState)
                    state = state < 7 and 8 or 11
                end
            else
                rep3, rep2, rep1 = rep2, rep1, rep0
                len = lenDec(posState)
                state = state < 7 and 7 or 10
                -- the distance
                local lenState = len < 3 and len or 3
                local slot = tree(posSlot, lenState * 64, 6)
                local dist
                if slot < 4 then
                    dist = slot
                else
                    local numDirect = floor(slot / 2) - 1
                    dist = (2 + slot % 2) * 2 ^ numDirect
                    if slot < 14 then
                        dist = dist + reverse(posDec, dist - slot, numDirect)
                    else
                        dist = dist + direct(numDirect - 4) * 16 + reverse(align, 0, 4)
                    end
                end
                if dist == 4294967295 then
                    -- the end marker
                    if code ~= 0 or n ~= size then error("an end marker at the wrong place", 0) end
                    break
                end
                if n >= size then error("bytes past the size", 0) end
                if dist >= dictSize or dist >= n then error("a distance past the start", 0) end
                rep0 = dist
            end
            if len >= 0 then -- (a short rep has put its byte: len is -1)
                len = len + 2
                if n + len > size then error("a match past the size", 0) end
                local from = n - rep0 - 1
                for j = 1, len do out[n + j] = out[from + j] end
                n = n + len
            end
        end
    end

    local parts = {}
    for k = 1, n, 4096 do
        parts[#parts + 1] = char(unpack(out, k, math.min(n, k + 4095)))
    end
    return concat(parts)
end


-- ---------------------------------------------------------------- the encoder
--[[
Lzma.encode(data, props, yield)   the raw LZMA1 stream of the string data (no header)
    props  { lc = 0..8, lp = 0..4, pb = 0..4, dict = bytes (1 .. 2^25; default max(4096, size)), fb = 5..273 (the fast
           bytes), mc = the cut value of the match finder (1 or more), algo = 1 (the optimum
           parser) or 0 (the fast parser), endMark = true for an end marker }
    yield  optional: called after every 16 positions of the match finder (an addon can yield
           a coroutine from it when the frame has used its time, to spread the work over frames)

Our port of LzmaEnc.c and of the BT4 match finder of LzFind.c (LZMA SDK 24.09, Igor Pavlov, public
domain): the same parser, the same prices and the same hashes, so the stream is the same to the byte
as the stream of LzmaEncode with the same properties (numHashBytes 4, btMode 1, one thread). The
test is tests/run.lua against tests/fixtures/lzma-enc (tests/sdk/test_lzma_enc.cpp writes the
fixtures with the SDK and checks them). The window is the cyclic buffer of LzFind (dict + 1 positions);
the data is a table of byte numbers.
Numbers are doubles. The bit operations of the C code are arithmetic on values below 2^33; the
exclusive or of the hashes uses a table of the 65,536 byte pairs (made at the first encode).
--]]

local MARK_LIT = 4294967295
local INFINITY = 1073741824
local NUM_OPTS = 2048
local MATCH_LEN_MAX = 273
local LIT_NEXT = { [0] = 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 4, 5 }
local MATCH_NEXT = { [0] = 7, 7, 7, 7, 7, 7, 7, 10, 10, 10, 10, 10 }
local REP_NEXT = { [0] = 8, 8, 8, 8, 8, 8, 8, 11, 11, 11, 11, 11 }
local SHORT_REP_NEXT = { [0] = 9, 9, 9, 9, 9, 9, 9, 11, 11, 11, 11, 11 }

-- the tables that do not change: made at the first encode
local P0, P1          -- the price of a bit 0 and of a bit 1, by probability (0 .. 2047)
local XOR             -- XOR[a * 256 + b] = a xor b (bytes)
local CRC0, CRC1, CRC2, SH0, SH1, SH2 -- the bytes of crc[c] and of (crc[c] << 5) mod 2^24
local FAST_POS        -- the slot of a distance below 2^14

local function xor32(a, b)
    local r, w = 0, 1
    for _ = 1, 32 do
        local x, y = a % 2, b % 2
        if x ~= y then r = r + w end
        a, b, w = (a - x) / 2, (b - y) / 2, w * 2
    end
    return r
end

local function or32(a, b)
    local r, w = 0, 1
    for _ = 1, 32 do
        local x, y = a % 2, b % 2
        if x + y > 0 then r = r + w end
        a, b, w = (a - x) / 2, (b - y) / 2, w * 2
    end
    return r
end

local function makeTables(yield)
    -- LzmaEnc_InitPriceTables
    local probPrices = {}
    for i = 0, 127 do
        local w, bitCount = i * 16 + 8, 0
        for _ = 1, 4 do
            w = w * w
            bitCount = bitCount * 2
            while w >= 65536 do
                w = floor(w / 2)
                bitCount = bitCount + 1
            end
        end
        probPrices[i] = 176 - 15 - bitCount
    end
    -- (the tables are made in locals and kept at the end only: a packing that is left at a yield
    -- inside leaves no table half made)
    local p0, p1 = {}, {}
    for prob = 0, 2047 do
        p0[prob] = probPrices[floor(prob / 16)]
        p1[prob] = probPrices[floor((2047 - prob) / 16)]
    end
    -- (a xor b = 2 (a' xor b') + the low bits' xor, with a' = floor(a / 2): from the smaller pairs)
    local x = { [0] = 0 }
    for a = 0, 255 do
        local ha, la = floor(a / 2), a % 2
        for b = 0, 255 do
            if a + b > 0 then
                local lb = b % 2
                x[a * 256 + b] = 2 * x[ha * 256 + floor(b / 2)] + (la ~= lb and 1 or 0)
            end
        end
        yield()
    end
    local c0, c1, c2, s0, s1, s2 = {}, {}, {}, {}, {}, {}
    for i = 0, 255 do
        local r = i
        for _ = 1, 8 do
            if r % 2 == 1 then r = xor32((r - 1) / 2, 0xEDB88320) else r = r / 2 end
        end
        c0[i], c1[i], c2[i] = r % 256, floor(r / 256) % 256, floor(r / 65536) % 256
        local sh = (r * 32) % 16777216
        s0[i], s1[i], s2[i] = sh % 256, floor(sh / 256) % 256, floor(sh / 65536)
    end
    -- LzmaEnc_FastPosInit (kNumLogBits 14)
    local fastPos = { [0] = 0, 1 }
    local at = 2
    for slot = 2, 27 do
        for _ = 1, 2 ^ (floor(slot / 2) - 1) do
            fastPos[at] = slot
            at = at + 1
        end
        yield()
    end
    XOR, CRC0, CRC1, CRC2, SH0, SH1, SH2, FAST_POS = x, c0, c1, c2, s0, s1, s2, fastPos
    P0, P1 = p0, p1 -- (last: P0 tells that the tables are made)
end

-- The hash mask of LzFind (MatchFinder_GetHashMask, numHashBytes 4) for a history of hs bytes.
local function hashMaskFor(hs)
    if hs ~= 0 then hs = hs - 1 end
    hs = or32(hs, floor(hs / 2))
    hs = or32(hs, floor(hs / 4))
    hs = or32(hs, floor(hs / 16))
    hs = or32(hs, floor(hs / 256))
    hs = floor(hs / 2)
    if hs >= 16777216 then hs = floor(hs / 2) end
    return or32(hs, 65535)
end

local function zeros(n, v, yield)
    local t = {}
    for i = 0, n - 1 do
        t[i] = v
        if yield and i % 4096 == 4095 then yield() end
    end
    return t
end

function Lzma.encode(data, props, yield)
    props = props or {}
    local lc, lp, pb = props.lc or 3, props.lp or 0, props.pb or 2
    if lc > 8 or lp > 4 or pb > 4 then error("bad properties", 0) end
    local size = #data
    local dictSize = props.dict or math.max(4096, size)
    if dictSize < 1 then error("bad properties", 0) end
    if dictSize > 33554432 then error("the dictionary is too large", 0) end
    local fb = props.fb or 32
    if fb < 5 then fb = 5 end
    if fb > MATCH_LEN_MAX then fb = MATCH_LEN_MAX end
    local cutValue = props.mc or (16 + floor(fb / 2))
    local fastMode = props.algo == 0
    local endMark = props.endMark and true or false
    yield = yield or function() end
    if not P0 then makeTables(yield) end
    local P0, P1, XOR = P0, P1, XOR
    local CRC0, CRC1, CRC2, SH0, SH1, SH2 = CRC0, CRC1, CRC2, SH0, SH1, SH2
    local FAST_POS = FAST_POS

    -- the data, one byte number a position: buf[k] is the byte at offset k - 1
    local buf = {}
    for k = 1, size, 4096 do
        local part = { byte(data, k, math.min(size, k + 4095)) }
        for j = 1, #part do buf[k + j - 1] = part[j] end
        yield()
    end

    -- ------------------------------------------------ the match finder (BT4 of LzFind.c)
    local cbs = dictSize + 1 -- cyclicBufferSize
    local hashMask = hashMaskFor(dictSize)
    if size < dictSize then
        local m = hashMaskFor(size)
        if m < hashMask then hashMask = m end
    end
    local hashSize = hashMask + 1
    local h2t, h3t, h4t = zeros(1024, 0), zeros(65536, 0, yield), zeros(hashSize, 0, yield)
    local son = zeros(2 * math.min(cbs, size + 2), 0, yield)
    local mfPos, cbp = 1, 1 -- pos and cyclicBufferPos; buf[mfPos] is the current byte
    local ticks = 0

    local function movePos()
        mfPos = mfPos + 1
        cbp = cbp + 1
        if cbp == cbs then cbp = 0 end
    end

    local function skipSpec(lenLimit, curMatch, pos)
        local ptr0, ptr1 = cbp * 2 + 1, cbp * 2
        local len0, len1 = 0, 0
        local cmCheck = pos - cbs
        if pos <= cbs then cmCheck = 0 end
        local cut = cutValue
        if cmCheck < curMatch then
            repeat
                local delta = pos - curMatch
                local pair = cbp - delta
                if delta > cbp then pair = pair + cbs end
                pair = pair * 2
                local pbk = pos - delta
                local len = len0 < len1 and len0 or len1
                if buf[pbk + len] == buf[pos + len] then
                    len = len + 1
                    while len ~= lenLimit do
                        if buf[pbk + len] ~= buf[pos + len] then break end
                        len = len + 1
                    end
                    if len == lenLimit then
                        son[ptr1] = son[pair]
                        son[ptr0] = son[pair + 1]
                        return
                    end
                end
                if buf[pbk + len] < buf[pos + len] then
                    son[ptr1] = curMatch
                    curMatch = son[pair + 1]
                    ptr1 = pair + 1
                    len1 = len
                else
                    son[ptr0] = curMatch
                    curMatch = son[pair]
                    ptr0 = pair
                    len0 = len
                end
                cut = cut - 1
            until cut == 0 or cmCheck >= curMatch
        end
        son[ptr0] = 0
        son[ptr1] = 0
    end

    -- GetMatches: the pairs (length, distance - 1) into M[0 ..]; returns their count of numbers
    local M = {}
    local function getMatches()
        ticks = ticks + 1
        if ticks % 16 == 0 then yield() end
        local pos = mfPos
        local avail = size + 1 - pos
        local lenLimit = avail < fb and avail or fb
        if lenLimit < 4 then
            movePos()
            return 0
        end
        local c0, c1, c2, c3 = buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]
        local a1 = CRC1[c0]
        local lo = XOR[CRC0[c0] * 256 + c1]
        local b1 = XOR[a1 * 256 + c2]
        local h2 = lo + 256 * (a1 % 4)
        local h3 = lo + 256 * b1
        local hv = (XOR[lo * 256 + SH0[c3]] + 256 * XOR[b1 * 256 + SH1[c3]] + 65536 * XOR[CRC2[c0] * 256 + SH2[c3]]) % hashSize
        local d2 = pos - h2t[h2]
        local d3 = pos - h3t[h3]
        local curMatch = h4t[hv]
        h2t[h2], h3t[h3], h4t[hv] = pos, pos, pos
        local mmm = cbs
        if pos < mmm then mmm = pos end
        local maxLen, n = 3, 0
        local found = false
        if d2 < mmm and buf[pos - d2] == c0 then
            M[0], M[1], n = 2, d2 - 1, 2
            if buf[pos - d2 + 2] == c2 then
                found = true
            elseif d3 < mmm and buf[pos - d3] == c0 then
                d2 = d3
                M[3], n = d3 - 1, 4
                found = true
            end
        elseif d3 < mmm and buf[pos - d3] == c0 then
            d2 = d3
            M[1], n = d3 - 1, 2
            found = true
        end
        if found then
            local c, lim = pos + maxLen, pos + lenLimit
            while c ~= lim and buf[c - d2] == buf[c] do c = c + 1 end
            maxLen = c - pos
            M[n - 2] = maxLen
            if maxLen == lenLimit then
                skipSpec(lenLimit, curMatch, pos)
                movePos()
                return n
            end
        end
        -- GetMatchesSpec1
        local ptr0, ptr1 = cbp * 2 + 1, cbp * 2
        local len0, len1 = 0, 0
        local cmCheck = pos - cbs
        if pos <= cbs then cmCheck = 0 end
        local cut = cutValue
        if cmCheck < curMatch then
            repeat
                local delta = pos - curMatch
                local pair = cbp - delta
                if delta > cbp then pair = pair + cbs end
                pair = pair * 2
                local pbk = pos - delta
                local len = len0 < len1 and len0 or len1
                local pair0 = son[pair]
                if buf[pbk + len] == buf[pos + len] then
                    len = len + 1
                    if len ~= lenLimit and buf[pbk + len] == buf[pos + len] then
                        len = len + 1
                        while len ~= lenLimit do
                            if buf[pbk + len] ~= buf[pos + len] then break end
                            len = len + 1
                        end
                    end
                    if maxLen < len then
                        maxLen = len
                        M[n], M[n + 1] = len, delta - 1
                        n = n + 2
                        if len == lenLimit then
                            son[ptr1] = pair0
                            son[ptr0] = son[pair + 1]
                            movePos()
                            return n
                        end
                    end
                end
                if buf[pbk + len] < buf[pos + len] then
                    son[ptr1] = curMatch
                    curMatch = son[pair + 1]
                    ptr1 = pair + 1
                    len1 = len
                else
                    son[ptr0] = curMatch
                    curMatch = pair0
                    ptr0 = pair
                    len0 = len
                end
                cut = cut - 1
            until cut == 0 or cmCheck >= curMatch
        end
        son[ptr0] = 0
        son[ptr1] = 0
        movePos()
        return n
    end

    local function skip(num)
        for _ = 1, num do
            ticks = ticks + 1
            if ticks % 16 == 0 then yield() end
            local pos = mfPos
            local avail = size + 1 - pos
            local lenLimit = avail < fb and avail or fb
            if lenLimit >= 4 then
                local c0, c1, c2, c3 = buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]
                local a1 = CRC1[c0]
                local lo = XOR[CRC0[c0] * 256 + c1]
                local b1 = XOR[a1 * 256 + c2]
                local h2 = lo + 256 * (a1 % 4)
                local h3 = lo + 256 * b1
                local hv = (XOR[lo * 256 + SH0[c3]] + 256 * XOR[b1 * 256 + SH1[c3]] + 65536 * XOR[CRC2[c0] * 256 + SH2[c3]]) % hashSize
                local curMatch = h4t[hv]
                h2t[h2], h3t[h3], h4t[hv] = pos, pos, pos
                skipSpec(lenLimit, curMatch, pos)
            end
            movePos()
        end
    end

    -- ------------------------------------------------ the range encoder
    local out, nOut = {}, 0
    local range, low, cache, cacheSize = 4294967295, 0, 0, 0

    local function shiftLow()
        local low32 = low % 4294967296
        local high = (low - low32) / 4294967296
        low = (low32 % 16777216) * 256
        if low32 < 4278190080 or high ~= 0 then
            nOut = nOut + 1
            out[nOut] = (cache + high) % 256
            cache = (low32 - low32 % 16777216) / 16777216
            if cacheSize == 0 then return end
            local b = (high + 255) % 256
            for _ = 1, cacheSize do
                nOut = nOut + 1
                out[nOut] = b
            end
            cacheSize = 0
            return
        end
        cacheSize = cacheSize + 1
    end

    local function encBit(probs, i, bit)
        local v = probs[i]
        local bound = (range - range % 2048) / 2048 * v
        if bit == 0 then
            range = bound
            probs[i] = v + (2048 - v - (2048 - v) % 32) / 32
        else
            low = low + bound
            range = range - bound
            probs[i] = v - (v - v % 32) / 32
        end
        if range < 16777216 then
            range = range * 256
            shiftLow()
        end
    end

    -- ------------------------------------------------ the models
    local lclp = lc + lp
    local litProbs = zeros(0x300 * 2 ^ lclp, 1024, yield)
    local isMatch, isRep0Long = zeros(192, 1024), zeros(192, 1024)
    local isRep, isRepG0, isRepG1, isRepG2 = zeros(12, 1024), zeros(12, 1024), zeros(12, 1024), zeros(12, 1024)
    local posSlotEnc = zeros(256, 1024) -- [lenToPosState * 64 + i]
    local posEnc = zeros(128, 1024)
    local posAlign = zeros(16, 1024)
    local lenLow, lenHigh = zeros(256, 1024), zeros(256, 1024)
    local repLow, repHigh = zeros(256, 1024), zeros(256, 1024)
    local state = 0
    local reps0, reps1, reps2, reps3 = 1, 1, 1, 1
    local pbMask = 2 ^ pb -- (a modulus here: x % pbMask is x & p->pbMask)
    local lpMod, lcMul, lcDiv = 2 ^ lp, 2 ^ lc, 2 ^ (8 - lc)
    local function litBase(pos, prevByte)
        return 0x300 * ((pos % lpMod) * lcMul + floor(prevByte / lcDiv))
    end

    local distTableSize
    do
        local i = 7
        while i < 32 and dictSize > 2 ^ i do i = i + 1 end
        distTableSize = i * 2
    end

    -- prices
    local alignPrices = zeros(16, 0)
    local posSlotPrices = zeros(256, 0) -- [lps * 64 + slot]
    local distancesPrices = zeros(512, 0) -- [lps * 128 + dist]
    local lenPrices, repLenPrices = zeros(16 * 272, 0), zeros(16 * 272, 0) -- [posState * 272 + len - 2]
    local tableSize = fb + 1 - 2
    local numPosStates = 2 ^ pb
    local matchPriceCount = 0
    local repLenEncCounter = 64

    local function litPrice(base, sym)
        local price, m = 0, 1
        for i = 7, 0, -1 do
            local bit = floor(sym / 2 ^ i) % 2
            if bit == 0 then price = price + P0[litProbs[base + m]] else price = price + P1[litProbs[base + m]] end
            m = m * 2 + bit
        end
        return price
    end

    local function litMatchedPrice(base, sym, matchByte)
        local price, m, offs = 0, 1, 0x100
        for i = 7, 0, -1 do
            local bit = floor(sym / 2 ^ i) % 2
            local idx = base + m
            if offs ~= 0 then
                local matchBit = floor(matchByte / 2 ^ i) % 2
                idx = idx + 0x100 + matchBit * 0x100
                if matchBit ~= bit then offs = 0 end
            end
            if bit == 0 then price = price + P0[litProbs[idx]] else price = price + P1[litProbs[idx]] end
            m = m * 2 + bit
        end
        return price
    end

    local function price(prob, bit)
        if bit == 0 then return P0[prob] end
        return P1[prob]
    end

    local function setPrices3(probs, base, startPrice, prices, at)
        for i = 0, 6, 2 do
            local pr = startPrice + price(probs[base + 1], floor(i / 4)) + price(probs[base + 2 + floor(i / 4)], floor(i / 2) % 2)
            local prob = probs[base + 4 + floor(i / 2)]
            prices[at + i] = pr + P0[prob]
            prices[at + i + 1] = pr + P1[prob]
        end
    end

    local function lenUpdateTables(prices, lowP, highP)
        local prob = lowP[0]
        local b = P1[prob]
        local a = P0[prob]
        local c = b + P0[lowP[8]]
        for posState = 0, numPosStates - 1 do
            setPrices3(lowP, posState * 16, a, prices, posState * 272)
            setPrices3(lowP, posState * 16 + 8, c, prices, posState * 272 + 8)
        end
        local i = tableSize
        if i > 16 then
            i = floor((i - 15) / 2)
            b = b + P1[lowP[8]]
            repeat
                i = i - 1
                local sym = i + 128
                local pr = b
                repeat
                    local bit = sym % 2
                    sym = (sym - bit) / 2
                    pr = pr + price(highP[sym], bit)
                until sym < 2
                local pr2 = highP[i + 128]
                prices[16 + i * 2] = pr + P0[pr2]
                prices[16 + i * 2 + 1] = pr + P1[pr2]
            until i == 0
            for posState = 1, numPosStates - 1 do
                for k = 16, tableSize - 1 do prices[posState * 272 + k] = prices[k] end
            end
        end
    end

    local function fillAlignPrices()
        for i = 0, 7 do
            local pr, sym, m = 0, i, 1
            for _ = 1, 3 do
                local bit = sym % 2
                sym = (sym - bit) / 2
                pr = pr + price(posAlign[m], bit)
                m = m * 2 + bit
            end
            local prob = posAlign[m]
            alignPrices[i] = pr + P0[prob]
            alignPrices[i + 8] = pr + P1[prob]
        end
    end

    local tempPrices = zeros(128, 0)
    local function fillDistancesPrices()
        matchPriceCount = 0
        for i = 2, 63 do
            local posSlot = FAST_POS[i]
            local footerBits = floor(posSlot / 2) - 1
            local base = (2 + posSlot % 2) * 2 ^ footerBits
            local pbase = base * 2
            local pr, m, sym = 0, 1, i
            local offset = 2 ^ footerBits
            base = base + i
            for _ = 1, footerBits do
                local bit = sym % 2
                sym = (sym - bit) / 2
                pr = pr + price(posEnc[pbase + m], bit)
                m = m * 2 + bit
            end
            local prob = posEnc[pbase + m]
            tempPrices[base] = pr + P0[prob]
            tempPrices[base + offset] = pr + P1[prob]
        end
        local distTableSize2 = floor((distTableSize + 1) / 2)
        for lps = 0, 3 do
            local pbase = lps * 64
            for slot = 0, distTableSize2 - 1 do
                local sym = slot + 32
                local pr = 0
                for _ = 1, 5 do
                    local bit = sym % 2
                    sym = (sym - bit) / 2
                    pr = pr + price(posSlotEnc[pbase + sym], bit)
                end
                local prob = posSlotEnc[pbase + slot + 32]
                posSlotPrices[pbase + slot * 2] = pr + P0[prob]
                posSlotPrices[pbase + slot * 2 + 1] = pr + P1[prob]
            end
            local delta = (7 - 1 - 4) * 16
            for slot = 7, distTableSize2 - 1 do
                posSlotPrices[pbase + slot * 2] = posSlotPrices[pbase + slot * 2] + delta
                posSlotPrices[pbase + slot * 2 + 1] = posSlotPrices[pbase + slot * 2 + 1] + delta
                delta = delta + 16
            end
            local dbase = lps * 128
            for i = 0, 3 do distancesPrices[dbase + i] = posSlotPrices[pbase + i] end
            for i = 4, 127, 2 do
                local slotPrice = posSlotPrices[pbase + FAST_POS[i]]
                distancesPrices[dbase + i] = slotPrice + tempPrices[i]
                distancesPrices[dbase + i + 1] = slotPrice + tempPrices[i + 1]
            end
        end
    end

    local function posSlotOf(dist) -- GetPosSlot2, for dist >= 4 (also right below)
        if dist < 16384 then return FAST_POS[dist] end
        if dist < 1048576 then return FAST_POS[floor(dist / 64)] + 12 end
        return FAST_POS[floor(dist / 524288)] + 38
    end

    -- ------------------------------------------------ encoding the symbols
    local function encodeLiteral(base, sym)
        local m = 1
        for i = 7, 0, -1 do
            local bit = floor(sym / 2 ^ i) % 2
            encBit(litProbs, base + m, bit)
            m = m * 2 + bit
        end
    end

    local function encodeLiteralMatched(base, sym, matchByte)
        local m, offs = 1, true
        for i = 7, 0, -1 do
            local bit = floor(sym / 2 ^ i) % 2
            local idx = base + m
            if offs then
                local matchBit = floor(matchByte / 2 ^ i) % 2
                idx = idx + 0x100 + matchBit * 0x100
                if matchBit ~= bit then offs = false end
            end
            encBit(litProbs, idx, bit)
            m = m * 2 + bit
        end
    end

    local function encodeLen(lowP, highP, sym, posState)
        if sym >= 8 then
            encBit(lowP, 0, 1)
            if sym >= 16 then
                encBit(lowP, 8, 1)
                local m, s = 1, sym - 16
                for i = 7, 0, -1 do
                    local bit = floor(s / 2 ^ i) % 2
                    encBit(highP, m, bit)
                    m = m * 2 + bit
                end
                return
            end
            sym = sym - 8
            encBit(lowP, 8, 0)
            local base = 8 + posState * 16
            local b2 = floor(sym / 4)
            encBit(lowP, base + 1, b2)
            local m = 2 + b2
            local b1 = floor(sym / 2) % 2
            encBit(lowP, base + m, b1)
            m = m * 2 + b1
            encBit(lowP, base + m, sym % 2)
            return
        end
        encBit(lowP, 0, 0)
        local base = posState * 16
        local b2 = floor(sym / 4)
        encBit(lowP, base + 1, b2)
        local m = 2 + b2
        local b1 = floor(sym / 2) % 2
        encBit(lowP, base + m, b1)
        m = m * 2 + b1
        encBit(lowP, base + m, sym % 2)
    end

    -- ------------------------------------------------ the parser
    local additionalOffset = 0
    local numAvail = 0
    local longestMatchLen, numPairsSaved = 0, 0
    local backRes = 0
    local optCur, optEnd = 0, 0
    local optPrice, optState, optExtra, optLen, optDist = zeros(NUM_OPTS, INFINITY), zeros(NUM_OPTS, 0),
        zeros(NUM_OPTS, 0), zeros(NUM_OPTS, 0), zeros(NUM_OPTS, 0)
    local optR0, optR1, optR2, optR3 = zeros(NUM_OPTS, 0), zeros(NUM_OPTS, 0), zeros(NUM_OPTS, 0), zeros(NUM_OPTS, 0)

    -- ReadMatchDistances: the longest length; the count of numbers in M
    local function readMatchDistances()
        additionalOffset = additionalOffset + 1
        numAvail = size + 1 - mfPos
        local numPairs = getMatches()
        if numPairs == 0 then return 0, 0 end
        local len = M[numPairs - 2]
        if len ~= fb then return len, numPairs end
        local na = numAvail
        if na > MATCH_LEN_MAX then na = MATCH_LEN_MAX end
        local p1 = mfPos - 1 -- buf index of the byte that GetMatches took
        local p2 = p1 + len
        local dif = -1 - M[numPairs - 1]
        local lim = p1 + na
        while p2 ~= lim and buf[p2] == buf[p2 + dif] do p2 = p2 + 1 end
        return p2 - p1, numPairs
    end

    local function lenPrice(prices, posState, len) return prices[posState * 272 + len - 2] end

    local function priceShortRep(st, posState)
        return P0[isRepG0[st]] + P0[isRep0Long[st * 16 + posState]]
    end

    local function priceRep0(st, posState)
        return P1[isMatch[st * 16 + posState]] + P1[isRep0Long[st * 16 + posState]] + P1[isRep[st]] + P0[isRepG0[st]]
    end

    local function pricePureRep(repIndex, st, posState)
        local pr
        local prob = isRepG0[st]
        if repIndex == 0 then
            pr = P0[prob] + P1[isRep0Long[st * 16 + posState]]
        else
            pr = P1[prob]
            prob = isRepG1[st]
            if repIndex == 1 then
                pr = pr + P0[prob]
            else
                pr = pr + P1[prob] + price(isRepG2[st], repIndex - 2)
            end
        end
        return pr
    end

    local function backward(cur)
        local wr = cur + 1
        optEnd = wr
        while true do
            local dist = optDist[cur]
            local len = optLen[cur]
            local extra = optExtra[cur]
            cur = cur - len
            if extra ~= 0 then
                wr = wr - 1
                optLen[wr] = len
                cur = cur - extra
                len = extra
                if extra == 1 then
                    optDist[wr] = dist
                    dist = MARK_LIT
                else
                    optDist[wr] = 0
                    len = len - 1
                    wr = wr - 1
                    optDist[wr] = MARK_LIT
                    optLen[wr] = 1
                end
            end
            if cur == 0 then
                backRes = dist
                optCur = wr
                return len
            end
            wr = wr - 1
            optDist[wr] = dist
            optLen[wr] = len
        end
    end

    local repsT, repLens = { [0] = 0, 0, 0, 0 }, { [0] = 0, 0, 0, 0 }

    local function getOptimum(position)
        local last, cur
        local reps, repLens = repsT, repLens
        local numPairs, mainLen
        optCur, optEnd = 0, 0
        if additionalOffset == 0 then
            mainLen, numPairs = readMatchDistances()
        else
            mainLen, numPairs = longestMatchLen, numPairsSaved
        end
        local na = numAvail
        if na < 2 then
            backRes = MARK_LIT
            return 1
        end
        if na > MATCH_LEN_MAX then na = MATCH_LEN_MAX end
        local d0 = mfPos - 1 -- data[k] is buf[d0 + k]
        local repMaxIndex = 0
        reps[0], reps[1], reps[2], reps[3] = reps0, reps1, reps2, reps3
        for i = 0, 3 do
            local d2 = d0 - reps[i]
            if buf[d0] ~= buf[d2] or buf[d0 + 1] ~= buf[d2 + 1] then
                repLens[i] = 0
            else
                local len = 2
                while len < na and buf[d0 + len] == buf[d2 + len] do len = len + 1 end
                repLens[i] = len
                if len > repLens[repMaxIndex] then repMaxIndex = i end
                if len == MATCH_LEN_MAX then break end
            end
        end
        if repLens[repMaxIndex] >= fb then
            backRes = repMaxIndex
            local len = repLens[repMaxIndex]
            additionalOffset = additionalOffset + len - 1
            skip(len - 1)
            return len
        end
        if mainLen >= fb then
            backRes = M[numPairs - 1] + 4
            additionalOffset = additionalOffset + mainLen - 1
            skip(mainLen - 1)
            return mainLen
        end
        local curByte = buf[d0]
        local matchByte = buf[d0 - reps[0]]
        last = repLens[repMaxIndex]
        if last <= mainLen then last = mainLen end
        if last < 2 and curByte ~= matchByte then
            backRes = MARK_LIT
            return 1
        end
        optState[0] = state
        local posState = position % pbMask
        do
            local base = litBase(position, buf[d0 - 1])
            optPrice[1] = P0[isMatch[state * 16 + posState]] +
                (state >= 7 and litMatchedPrice(base, curByte, matchByte) or litPrice(base, curByte))
        end
        optDist[1], optExtra[1] = MARK_LIT, 0
        local matchPrice = P1[isMatch[state * 16 + posState]]
        local repMatchPrice = matchPrice + P1[isRep[state]]
        if matchByte == curByte and repLens[0] == 0 then
            local shortRepPrice = repMatchPrice + priceShortRep(state, posState)
            if shortRepPrice < optPrice[1] then
                optPrice[1] = shortRepPrice
                optDist[1], optExtra[1] = 0, 0
            end
            if last < 2 then
                backRes = optDist[1]
                return 1
            end
        end
        optLen[1] = 1
        optR0[0], optR1[0], optR2[0], optR3[0] = reps[0], reps[1], reps[2], reps[3]
        -- REP
        for i = 0, 3 do
            local repLen = repLens[i]
            if repLen >= 2 then
                local pr = repMatchPrice + pricePureRep(i, state, posState)
                repeat
                    local price2 = pr + repLenPrices[posState * 272 + repLen - 2]
                    if price2 < optPrice[repLen] then
                        optPrice[repLen] = price2
                        optLen[repLen] = repLen
                        optDist[repLen] = i
                        optExtra[repLen] = 0
                    end
                    repLen = repLen - 1
                until repLen < 2
            end
        end
        -- MATCH
        do
            local len = repLens[0] + 1
            if len <= mainLen then
                local offs = 0
                local normalMatchPrice = matchPrice + P0[isRep[state]]
                if len < 2 then
                    len = 2
                else
                    while len > M[offs] do offs = offs + 2 end
                end
                while true do
                    local dist = M[offs + 1]
                    local pr = normalMatchPrice + lenPrices[posState * 272 + len - 2]
                    local lenToPosState = len < 5 and len - 2 or 3
                    if dist < 128 then
                        pr = pr + distancesPrices[lenToPosState * 128 + dist]
                    else
                        local slot = posSlotOf(dist)
                        pr = pr + alignPrices[dist % 16] + posSlotPrices[lenToPosState * 64 + slot]
                    end
                    if pr < optPrice[len] then
                        optPrice[len] = pr
                        optLen[len] = len
                        optDist[len] = dist + 4
                        optExtra[len] = 0
                    end
                    if len == M[offs] then
                        offs = offs + 2
                        if offs == numPairs then break end
                    end
                    len = len + 1
                end
            end
        end
        cur = 0

        -- optimal parsing
        while true do
            cur = cur + 1
            if cur == last then break end
            if cur >= NUM_OPTS - 64 then
                local pr = optPrice[cur]
                local best = cur
                for j = cur + 1, last do
                    local price2 = optPrice[j]
                    if pr >= price2 then
                        pr = price2
                        best = j
                    end
                end
                local delta = best - cur
                if delta ~= 0 then
                    additionalOffset = additionalOffset + delta
                    skip(delta)
                end
                cur = best
                break
            end
            local newLen
            newLen, numPairs = readMatchDistances()
            if newLen >= fb then
                numPairsSaved = numPairs
                longestMatchLen = newLen
                break
            end
            position = position + 1
            local prev = cur - optLen[cur]
            local st
            if optLen[cur] == 1 then
                st = optState[prev]
                if optDist[cur] == 0 then st = SHORT_REP_NEXT[st] else st = LIT_NEXT[st] end
            else
                local dist = optDist[cur]
                local extra = optExtra[cur]
                if extra ~= 0 then
                    prev = prev - extra
                    st = 8
                    if extra == 1 then st = dist < 4 and 8 or 7 end
                else
                    st = optState[prev]
                    if dist < 4 then st = REP_NEXT[st] else st = MATCH_NEXT[st] end
                end
                local b0 = optR0[prev]
                if dist < 4 then
                    if dist == 0 then
                        reps[0], reps[1], reps[2], reps[3] = b0, optR1[prev], optR2[prev], optR3[prev]
                    else
                        reps[1] = b0
                        b0 = optR1[prev]
                        if dist == 1 then
                            reps[0], reps[2], reps[3] = b0, optR2[prev], optR3[prev]
                        else
                            reps[2] = b0
                            if dist == 2 then
                                reps[0], reps[3] = optR2[prev], optR3[prev]
                            else
                                reps[0], reps[3] = optR3[prev], optR2[prev]
                            end
                        end
                    end
                else
                    reps[0], reps[1], reps[2], reps[3] = dist - 4 + 1, b0, optR1[prev], optR2[prev]
                end
            end
            optState[cur] = st
            optR0[cur], optR1[cur], optR2[cur], optR3[cur] = reps[0], reps[1], reps[2], reps[3]

            d0 = mfPos - 1
            curByte = buf[d0]
            matchByte = buf[d0 - reps[0]]
            posState = position % pbMask
            local litPr
            do
                local curPrice = optPrice[cur]
                local prob = isMatch[st * 16 + posState]
                matchPrice = curPrice + P1[prob]
                litPr = curPrice + P0[prob]
            end
            local nxt = cur + 1
            local nextIsLit = false
            if (optPrice[nxt] < INFINITY and matchByte == curByte) or litPr > optPrice[nxt] then
                litPr = 0
            else
                local base = litBase(position, buf[d0 - 1])
                litPr = litPr + (st >= 7 and litMatchedPrice(base, curByte, matchByte) or litPrice(base, curByte))
                if litPr < optPrice[nxt] then
                    optPrice[nxt] = litPr
                    optLen[nxt] = 1
                    optDist[nxt], optExtra[nxt] = MARK_LIT, 0
                    nextIsLit = true
                end
            end
            repMatchPrice = matchPrice + P1[isRep[st]]
            local numAvailFull = numAvail
            do
                local temp = NUM_OPTS - 1 - cur
                if numAvailFull > temp then numAvailFull = temp end
            end
            -- SHORT_REP
            if st < 7 and matchByte == curByte and repMatchPrice < optPrice[nxt]
                and (optLen[nxt] < 2 or optDist[nxt] ~= 0) then
                local shortRepPrice = repMatchPrice + priceShortRep(st, posState)
                if shortRepPrice < optPrice[nxt] then
                    optPrice[nxt] = shortRepPrice
                    optLen[nxt] = 1
                    optDist[nxt], optExtra[nxt] = 0, 0
                    nextIsLit = false
                end
            end
            if numAvailFull >= 2 then
                na = numAvailFull <= fb and numAvailFull or fb
                -- LIT : REP_0
                if not nextIsLit and litPr ~= 0 and matchByte ~= curByte and numAvailFull > 2 then
                    local d2 = d0 - reps[0]
                    if buf[d0 + 1] == buf[d2 + 1] and buf[d0 + 2] == buf[d2 + 2] then
                        local limit = fb + 1
                        if limit > numAvailFull then limit = numAvailFull end
                        local len = 3
                        while len < limit and buf[d0 + len] == buf[d2 + len] do len = len + 1 end
                        local state2 = LIT_NEXT[st]
                        local posState2 = (position + 1) % pbMask
                        local pr = litPr + priceRep0(state2, posState2)
                        local offset = cur + len
                        if last < offset then last = offset end
                        len = len - 1
                        local price2 = pr + repLenPrices[posState2 * 272 + len - 2]
                        if price2 < optPrice[offset] then
                            optPrice[offset] = price2
                            optLen[offset] = len
                            optDist[offset] = 0
                            optExtra[offset] = 1
                        end
                    end
                end
                local startLen = 2
                -- REP
                for repIndex = 0, 3 do
                    local d2 = d0 - reps[repIndex]
                    if buf[d0] == buf[d2] and buf[d0 + 1] == buf[d2 + 1] then
                        local len = 2
                        while len < na and buf[d0 + len] == buf[d2 + len] do len = len + 1 end
                        do
                            local offset = cur + len
                            if last < offset then last = offset end
                        end
                        local len2 = len
                        local pr = repMatchPrice + pricePureRep(repIndex, st, posState)
                        repeat
                            local price2 = pr + repLenPrices[posState * 272 + len2 - 2]
                            local o = cur + len2
                            if price2 < optPrice[o] then
                                optPrice[o] = price2
                                optLen[o] = len2
                                optDist[o] = repIndex
                                optExtra[o] = 0
                            end
                            len2 = len2 - 1
                        until len2 < 2
                        if repIndex == 0 then startLen = len + 1 end
                        -- REP : LIT : REP_0
                        len2 = len + 1
                        local limit = len2 + fb
                        if limit > numAvailFull then limit = numAvailFull end
                        len2 = len2 + 2
                        if len2 <= limit and buf[d0 + len2 - 2] == buf[d2 + len2 - 2]
                            and buf[d0 + len2 - 1] == buf[d2 + len2 - 1] then
                            local state2 = REP_NEXT[st]
                            local posState2 = (position + len) % pbMask
                            pr = pr + repLenPrices[posState * 272 + len - 2]
                                + P0[isMatch[state2 * 16 + posState2]]
                                + litMatchedPrice(litBase(position + len, buf[d0 + len - 1]), buf[d0 + len], buf[d2 + len])
                            state2 = 5
                            posState2 = (posState2 + 1) % pbMask
                            pr = pr + priceRep0(state2, posState2)
                            while len2 < limit and buf[d0 + len2] == buf[d2 + len2] do len2 = len2 + 1 end
                            len2 = len2 - len
                            local offset = cur + len + len2
                            if last < offset then last = offset end
                            len2 = len2 - 1
                            local price2 = pr + repLenPrices[posState2 * 272 + len2 - 2]
                            if price2 < optPrice[offset] then
                                optPrice[offset] = price2
                                optLen[offset] = len2
                                optExtra[offset] = len + 1
                                optDist[offset] = repIndex
                            end
                        end
                    end
                end
                -- MATCH
                if newLen > na then
                    newLen = na
                    numPairs = 0
                    while newLen > M[numPairs] do numPairs = numPairs + 2 end
                    M[numPairs] = newLen
                    numPairs = numPairs + 2
                end
                if newLen >= startLen then
                    local normalMatchPrice = matchPrice + P0[isRep[st]]
                    do
                        local offset = cur + newLen
                        if last < offset then last = offset end
                    end
                    local offs = 0
                    while startLen > M[offs] do offs = offs + 2 end
                    local dist = M[offs + 1]
                    local posSlot = posSlotOf(dist)
                    local len = startLen
                    while true do
                        local pr = normalMatchPrice + lenPrices[posState * 272 + len - 2]
                        local lenNorm = len - 2
                        if lenNorm > 3 then lenNorm = 3 end
                        if dist < 128 then
                            pr = pr + distancesPrices[lenNorm * 128 + dist]
                        else
                            pr = pr + posSlotPrices[lenNorm * 64 + posSlot] + alignPrices[dist % 16]
                        end
                        local o = cur + len
                        if pr < optPrice[o] then
                            optPrice[o] = pr
                            optLen[o] = len
                            optDist[o] = dist + 4
                            optExtra[o] = 0
                        end
                        if len == M[offs] then
                            -- MATCH : LIT : REP_0
                            local d2 = d0 - dist - 1
                            local len2 = len + 1
                            local limit = len2 + fb
                            if limit > numAvailFull then limit = numAvailFull end
                            len2 = len2 + 2
                            if len2 <= limit and buf[d0 + len2 - 2] == buf[d2 + len2 - 2]
                                and buf[d0 + len2 - 1] == buf[d2 + len2 - 1] then
                                while len2 < limit and buf[d0 + len2] == buf[d2 + len2] do len2 = len2 + 1 end
                                len2 = len2 - len
                                local state2 = MATCH_NEXT[st]
                                local posState2 = (position + len) % pbMask
                                pr = pr + P0[isMatch[state2 * 16 + posState2]]
                                pr = pr + litMatchedPrice(litBase(position + len, buf[d0 + len - 1]), buf[d0 + len], buf[d2 + len])
                                state2 = 4
                                posState2 = (posState2 + 1) % pbMask
                                pr = pr + priceRep0(state2, posState2)
                                local offset = cur + len + len2
                                if last < offset then last = offset end
                                len2 = len2 - 1
                                local price2 = pr + repLenPrices[posState2 * 272 + len2 - 2]
                                if price2 < optPrice[offset] then
                                    optPrice[offset] = price2
                                    optLen[offset] = len2
                                    optExtra[offset] = len + 1
                                    optDist[offset] = dist + 4
                                end
                            end
                            offs = offs + 2
                            if offs == numPairs then break end
                            dist = M[offs + 1]
                            posSlot = posSlotOf(dist)
                        end
                        len = len + 1
                    end
                end
            end
        end
        repeat
            optPrice[last] = INFINITY
            last = last - 1
        until last == 0
        return backward(cur)
    end

    local function changePair(smallDist, bigDist) return floor(bigDist / 128) > smallDist end

    local function getOptimumFast()
        local mainLen, numPairs
        if additionalOffset == 0 then
            mainLen, numPairs = readMatchDistances()
        else
            mainLen, numPairs = longestMatchLen, numPairsSaved
        end
        local na = numAvail
        backRes = MARK_LIT
        if na < 2 then return 1 end
        if na > MATCH_LEN_MAX then na = MATCH_LEN_MAX end
        local d0 = mfPos - 1
        local repLen, repIndex = 0, 0
        local rs = { [0] = reps0, reps1, reps2, reps3 }
        for i = 0, 3 do
            local d2 = d0 - rs[i]
            if buf[d0] == buf[d2] and buf[d0 + 1] == buf[d2 + 1] then
                local len = 2
                while len < na and buf[d0 + len] == buf[d2 + len] do len = len + 1 end
                if len >= fb then
                    backRes = i
                    additionalOffset = additionalOffset + len - 1
                    skip(len - 1)
                    return len
                end
                if len > repLen then repIndex, repLen = i, len end
            end
        end
        if mainLen >= fb then
            backRes = M[numPairs - 1] + 4
            additionalOffset = additionalOffset + mainLen - 1
            skip(mainLen - 1)
            return mainLen
        end
        local mainDist = 0
        if mainLen >= 2 then
            mainDist = M[numPairs - 1]
            while numPairs > 2 do
                if mainLen ~= M[numPairs - 4] + 1 then break end
                local dist2 = M[numPairs - 3]
                if not changePair(dist2, mainDist) then break end
                numPairs = numPairs - 2
                mainLen = mainLen - 1
                mainDist = dist2
            end
            if mainLen == 2 and mainDist >= 0x80 then mainLen = 1 end
        end
        if repLen >= 2 and (repLen + 1 >= mainLen or (repLen + 2 >= mainLen and mainDist >= 512)
            or (repLen + 3 >= mainLen and mainDist >= 32768)) then
            backRes = repIndex
            additionalOffset = additionalOffset + repLen - 1
            skip(repLen - 1)
            return repLen
        end
        if mainLen < 2 or na <= 2 then return 1 end
        do
            local len1
            len1, numPairsSaved = readMatchDistances()
            longestMatchLen = len1
            if len1 >= 2 then
                local newDist = M[numPairsSaved - 1]
                if (len1 >= mainLen and newDist < mainDist)
                    or (len1 == mainLen + 1 and not changePair(mainDist, newDist))
                    or (len1 > mainLen + 1)
                    or (len1 + 1 >= mainLen and mainLen >= 3 and changePair(newDist, mainDist)) then
                    return 1
                end
            end
        end
        d0 = mfPos - 1
        for i = 0, 3 do
            local d2 = d0 - rs[i]
            if buf[d0] == buf[d2] and buf[d0 + 1] == buf[d2 + 1] then
                local limit = mainLen - 1
                local len = 2
                while true do
                    if len >= limit then return 1 end
                    if buf[d0 + len] ~= buf[d2 + len] then break end
                    len = len + 1
                end
            end
        end
        backRes = mainDist + 4
        if mainLen ~= 2 then
            additionalOffset = additionalOffset + mainLen - 2
            skip(mainLen - 2)
        end
        return mainLen
    end

    -- ------------------------------------------------ LzmaEnc_InitPrices, CodeOneBlock, Flush
    if not fastMode then
        fillDistancesPrices()
        fillAlignPrices()
    end
    lenUpdateTables(lenPrices, lenLow, lenHigh)
    lenUpdateTables(repLenPrices, repLow, repHigh)

    local nowPos = 0
    if size > 0 then
        readMatchDistances()
        encBit(isMatch, 0, 0)
        encodeLiteral(0, buf[mfPos - additionalOffset])
        additionalOffset = additionalOffset - 1
        nowPos = 1
        while size + 1 - mfPos ~= 0 or additionalOffset ~= 0 do
            local len
            if fastMode then
                len = getOptimumFast()
            elseif optEnd == optCur then
                len = getOptimum(nowPos)
            else
                len = optLen[optCur]
                backRes = optDist[optCur]
                optCur = optCur + 1
            end
            local posState = nowPos % pbMask
            local dist = backRes
            if dist == MARK_LIT then
                encBit(isMatch, state * 16 + posState, 0)
                local at = mfPos - additionalOffset -- buf index of the byte
                local base = litBase(nowPos, buf[at - 1])
                local curByte = buf[at]
                local st = state
                state = LIT_NEXT[st]
                if st < 7 then
                    encodeLiteral(base, curByte)
                else
                    encodeLiteralMatched(base, curByte, buf[at - reps0])
                end
            else
                encBit(isMatch, state * 16 + posState, 1)
                if dist < 4 then
                    encBit(isRep, state, 1)
                    if dist == 0 then
                        encBit(isRepG0, state, 0)
                        if len ~= 1 then
                            encBit(isRep0Long, state * 16 + posState, 1)
                        else
                            encBit(isRep0Long, state * 16 + posState, 0)
                            state = SHORT_REP_NEXT[state]
                        end
                    else
                        encBit(isRepG0, state, 1)
                        if dist == 1 then
                            encBit(isRepG1, state, 0)
                            dist = reps1
                        else
                            encBit(isRepG1, state, 1)
                            if dist == 2 then
                                encBit(isRepG2, state, 0)
                                dist = reps2
                            else
                                encBit(isRepG2, state, 1)
                                dist = reps3
                                reps3 = reps2
                            end
                            reps2 = reps1
                        end
                        reps1 = reps0
                        reps0 = dist
                    end
                    if len ~= 1 then
                        encodeLen(repLow, repHigh, len - 2, posState)
                        repLenEncCounter = repLenEncCounter - 1
                        state = REP_NEXT[state]
                    end
                else
                    encBit(isRep, state, 0)
                    state = MATCH_NEXT[state]
                    encodeLen(lenLow, lenHigh, len - 2, posState)
                    dist = dist - 4
                    reps3, reps2, reps1, reps0 = reps2, reps1, reps0, dist + 1
                    matchPriceCount = matchPriceCount + 1
                    local posSlot = dist < 128 and FAST_POS[dist] or posSlotOf(dist)
                    local lps = len < 5 and len - 2 or 3
                    do
                        local m = 1
                        for i = 5, 0, -1 do
                            local bit = floor(posSlot / 2 ^ i) % 2
                            encBit(posSlotEnc, lps * 64 + m, bit)
                            m = m * 2 + bit
                        end
                    end
                    if dist >= 4 then
                        local footerBits = floor(posSlot / 2) - 1
                        if dist < 128 then
                            local base = (2 + posSlot % 2) * 2 ^ footerBits
                            local m, sym = 1, dist
                            for _ = 1, footerBits do
                                local bit = sym % 2
                                sym = (sym - bit) / 2
                                encBit(posEnc, base + m, bit)
                                m = m * 2 + bit
                            end
                        else
                            for i = footerBits - 1, 4, -1 do
                                range = (range - range % 2) / 2
                                if floor(dist / 2 ^ i) % 2 == 1 then low = low + range end
                                if range < 16777216 then
                                    range = range * 256
                                    shiftLow()
                                end
                            end
                            local m, sym = 1, dist % 16
                            for _ = 1, 4 do
                                local bit = sym % 2
                                sym = (sym - bit) / 2
                                encBit(posAlign, m, bit)
                                m = m * 2 + bit
                            end
                        end
                    end
                end
            end
            nowPos = nowPos + len
            additionalOffset = additionalOffset - len
            if additionalOffset == 0 then
                if not fastMode then
                    if matchPriceCount >= 64 then
                        fillAlignPrices()
                        fillDistancesPrices()
                        lenUpdateTables(lenPrices, lenLow, lenHigh)
                    end
                    if repLenEncCounter <= 0 then
                        repLenEncCounter = 64
                        lenUpdateTables(repLenPrices, repLow, repHigh)
                    end
                end
                if size + 1 - mfPos == 0 then break end
            end
        end
    end
    if endMark then
        local posState = nowPos % pbMask
        encBit(isMatch, state * 16 + posState, 1)
        encBit(isRep, state, 0)
        state = MATCH_NEXT[state]
        encodeLen(lenLow, lenHigh, 0, posState)
        local m = 1
        for _ = 1, 6 do
            encBit(posSlotEnc, m, 1)
            m = m * 2 + 1
        end
        for _ = 1, 26 do
            range = (range - range % 2) / 2
            low = low + range
            if range < 16777216 then
                range = range * 256
                shiftLow()
            end
        end
        m = 1
        for _ = 1, 4 do
            encBit(posAlign, m, 1)
            m = m * 2 + 1
        end
    end
    for _ = 1, 5 do shiftLow() end

    local parts = {}
    for k = 1, nOut, 4096 do
        parts[#parts + 1] = char(unpack(out, k, math.min(nOut, k + 4095)))
        yield()
    end
    return concat(parts)
end

-- ---------------------------------------------------------------- the fast encoder
--[[
Lzma.encodeFast(data, props, yield)   a raw LZMA1 stream of the string data (no header), made in
                                      much less time than Lzma.encode, and a little longer
    props  { lc = 0..8, depth = the most earlier places tried for a match at one position (default
           32), nice = the length that ends a search (8..256, default 128) }. lp and pb are 0:
           decode it with { lc = lc, lp = 0, pb = 0 }.
    yield  optional: called often, as in Lzma.encode

It is not a port: the stream is a valid LZMA1 stream, and not the stream of the SDK. It is written for
the costs of Lua 5.1, where a table read, a function call and an upvalue cost more than arithmetic:

  - K[p] is the 4 bytes from position p as one number, so one comparison compares 4 bytes.
  - One pass over the data makes K and the chains prev[p] (the last place before p with the same
    hash of 4 bytes). The search only follows the chain: it inserts nothing and has no binary tree.
  - The parser looks one position ahead (as the SDK's fast parser), and has no prices.
  - The parser writes a list of the symbols, and a second loop writes the stream. Each loop has its
    values in locals. The bits of a symbol go into a list first, so the range coder is there once.
  - A carry goes into the bytes that are written already, so there is no cache byte.
--]]

local HASH = 65521 -- (the largest prime below 2^16)
local UP, DOWN, SLOT -- the next probability after a bit 0 and a bit 1; the slot of a distance below 2^14

local function makeFastTables()
    local up, down = {}, {}
    for v = 0, 2047 do
        up[v] = v + floor((2048 - v) / 32)
        down[v] = v - floor(v / 32)
    end
    local slots = { [0] = 0, 1, 2, 3 }
    local at = 4
    for slot = 4, 27 do
        for _ = 1, 2 ^ (floor(slot / 2) - 1) do
            slots[at] = slot
            at = at + 1
        end
    end
    UP, DOWN, SLOT = up, down, slots
end

-- The words and the chains of data: K[p], and prev[p] (0: no earlier place).
local function wordsOf(data, yield)
    local K, prev = {}, {}
    local size = #data
    local last = zeros(HASH, 0, yield)
    local text = data .. ("\0"):rep(11)
    local a, b, c = byte(text, 1, 3)
    local k, h = (a * 256 + b) * 256 + c, nil -- the 3 bytes before the next one
    for p = 1, size, 8 do
        local b1, b2, b3, b4, b5, b6, b7, b8 = byte(text, p + 3, p + 10)
        k = k * 256 + b1; K[p] = k; h = k % HASH; prev[p] = last[h]; last[h] = p; k = k % 16777216
        k = k * 256 + b2; K[p + 1] = k; h = k % HASH; prev[p + 1] = last[h]; last[h] = p + 1; k = k % 16777216
        k = k * 256 + b3; K[p + 2] = k; h = k % HASH; prev[p + 2] = last[h]; last[h] = p + 2; k = k % 16777216
        k = k * 256 + b4; K[p + 3] = k; h = k % HASH; prev[p + 3] = last[h]; last[h] = p + 3; k = k % 16777216
        k = k * 256 + b5; K[p + 4] = k; h = k % HASH; prev[p + 4] = last[h]; last[h] = p + 4; k = k % 16777216
        k = k * 256 + b6; K[p + 5] = k; h = k % HASH; prev[p + 5] = last[h]; last[h] = p + 5; k = k % 16777216
        k = k * 256 + b7; K[p + 6] = k; h = k % HASH; prev[p + 6] = last[h]; last[h] = p + 6; k = k % 16777216
        k = k * 256 + b8; K[p + 7] = k; h = k % HASH; prev[p + 7] = last[h]; last[h] = p + 7; k = k % 16777216
        if p % 512 == 1 then yield() end
    end
    -- (a comparison can read past the end: the search cuts the length there)
    for p = size + 1, size + 280 do K[p] = 0 end
    return K, prev
end

-- The symbols of the data: lens[i] and dists[i], and their count. A distance above 0 is a match; -1
-- to -4 is a match at the last distance 1 to 4; 0 is one byte (a literal or a short rep).
local function parseFast(K, prev, size, depth, nice, yield)
    local lens, dists, n = {}, {}, 0
    local r0, r1, r2, r3 = 1, 1, 1, 1

    -- The matches at pos: the length and the index (0 to 3) of the best one at the last 4 distances
    -- (length 0: none of 2 or more), the length and the distance of the best other one (0: none).
    local function search(pos)
        local K = K
        local w = K[pos]
        local room = size + 1 - pos
        local repLen, repIndex = 0, 0
        local r = r0
        for i = 0, 3 do
            if i == 1 then r = r1 elseif i == 2 then r = r2 elseif i == 3 then r = r3 end
            local q = pos - r
            local x = K[q]
            if x == w then
                local len = 4
                local y, z = K[q + 4], K[pos + 4]
                while y == z and len < 268 do
                    len = len + 4
                    y, z = K[q + len], K[pos + len]
                end
                -- (0 to 3 more bytes)
                if floor(y / 16777216) == floor(z / 16777216) then
                    if floor(y / 65536) ~= floor(z / 65536) then len = len + 1
                    elseif floor(y / 256) ~= floor(z / 256) then len = len + 2
                    else len = len + 3 end
                end
                if len > repLen then repLen, repIndex = len, i end
            elseif x and repLen < 3 then
                local e = x - w
                if e < 65536 and e > -65536 then
                    if floor(x / 256) == floor(w / 256) then repLen, repIndex = 3, i
                    elseif repLen < 2 and floor(x / 65536) == floor(w / 65536) then repLen, repIndex = 2, i end
                end
            end
        end
        if repLen > room then repLen = room end
        if repLen >= nice then return repLen, repIndex, 0, 0 end

        local prev = prev
        local best, dist = 3, 0
        local cand = prev[pos]
        local tail = w -- (the last 4 of the best + 1 bytes from pos)
        for _ = 1, depth do
            if cand == 0 then break end
            if K[cand + best - 3] == tail and K[cand] == w then
                local len = 4
                local y, z = K[cand + 4], K[pos + 4]
                while y == z and len < 268 do
                    len = len + 4
                    y, z = K[cand + len], K[pos + len]
                end
                if floor(y / 16777216) == floor(z / 16777216) then
                    if floor(y / 65536) ~= floor(z / 65536) then len = len + 1
                    elseif floor(y / 256) ~= floor(z / 256) then len = len + 2
                    else len = len + 3 end
                end
                if len > best then
                    best, dist = len, pos - cand
                    if len >= nice then break end
                    tail = K[pos + len - 3]
                end
            end
            cand = prev[cand]
        end
        if best > room then best = room end
        -- (4 bytes from far away cost about as much as 4 literals)
        if dist == 0 or best < 4 or (best == 4 and dist > 1024) then best = 0 end
        return repLen, repIndex, best, dist
    end

    if size == 0 then return lens, dists, 0 end
    n = 1
    lens[1], dists[1] = 1, 0
    local pos = 2
    local repLen, repIndex, len, dist
    if size > 1 then repLen, repIndex, len, dist = search(2) end
    while pos <= size do
        local useRep = repLen >= 2 and (repLen + 1 >= len or (repLen + 2 >= len and dist >= 512)
            or (repLen + 3 >= len and dist >= 32768))
        local take = useRep and repLen or len
        local repLen2, repIndex2, len2, dist2
        if take >= 2 and take < nice and pos < size then
            -- (a better match one byte on: this byte alone first)
            repLen2, repIndex2, len2, dist2 = search(pos + 1)
            if useRep then
                if len2 > take + 1 then take = 0 end
            elseif len2 > take or (len2 == take and dist2 < dist / 128) or (repLen2 > 2 and repLen2 + 1 >= take) then
                take = 0
            end
        end
        n = n + 1
        if take < 2 then
            lens[n], dists[n] = 1, 0
            pos = pos + 1
            if not repLen2 and pos <= size then repLen2, repIndex2, len2, dist2 = search(pos) end
            repLen, repIndex, len, dist = repLen2, repIndex2, len2, dist2
        else
            lens[n] = take
            if useRep then
                dists[n] = -1 - repIndex
                if repIndex == 1 then r0, r1 = r1, r0
                elseif repIndex == 2 then r0, r1, r2 = r2, r0, r1
                elseif repIndex == 3 then r0, r1, r2, r3 = r3, r0, r1, r2 end
            else
                dists[n] = dist
                r0, r1, r2, r3 = dist, r0, r1, r2
            end
            pos = pos + take
            if pos <= size then repLen, repIndex, len, dist = search(pos) end
        end
        if n % 16 == 0 then yield() end
    end
    return lens, dists, n
end

-- The places of the probabilities in one table (from 1). The tables of a state have 12 places.
local AT_MATCH, AT_REP, AT_G0, AT_G1, AT_G2, AT_LONG = 1, 13, 25, 37, 49, 61
local AT_SLOT, AT_POS, AT_ALIGN, AT_LEN, AT_REPLEN, AT_LIT = 73, 329, 457, 473, 985, 1497
local DIRECT = 1000000 -- (above each place: AT_LIT + 0x300 * 2^8)

-- The bytes of the stream of the symbols (a table), and their count.
local function codeFast(K, lens, dists, n, lc, yield)
    local UP, DOWN, SLOT = UP, DOWN, SLOT
    local P = zeros(AT_LIT + 0x300 * 2 ^ lc, 1024, yield)
    local out, nOut = { 0 }, 1 -- (the first byte of each LZMA stream is 0)
    local range, low = 4294967295, 0
    local prevDiv = 2 ^ (8 - lc) * 16777216 -- (K / prevDiv: the high lc bits of its first byte)
    local state = 0
    local r0, r1, r2, r3 = 1, 1, 1, 1
    local pos = 1
    -- The bits of one symbol: i is a bit 1 and -i a bit 0 with the probability P[i]; DIRECT is a bit 1
    -- and 0 a bit 0 with no probability.
    local bits = {}
    for k = 1, n do
        local len, d = lens[k], dists[k]
        local q -- the count of bits
        if d == 0 then
            local x = K[pos]
            local s = (x - x % 16777216) / 16777216 -- the byte
            local y = pos > 1 and K[pos - r0] or 0
            y = (y - y % 16777216) / 16777216 -- the byte at the last distance
            if y == s and pos > 1 then
                -- a short rep
                bits[1], bits[2], bits[3], bits[4] = AT_MATCH + state, AT_REP + state, -AT_G0 - state, -AT_LONG - state
                q = 4
                state = state < 7 and 9 or 11
            else
                bits[1] = -AT_MATCH - state
                q = 1
                local i = AT_LIT
                if pos > 1 then
                    local before = K[pos - 1]
                    i = AT_LIT + 0x300 * ((before - before % prevDiv) / prevDiv)
                end
                local m, w = 1, 128
                if state >= 7 then
                    -- (with the byte at the last distance, up to the first bit that is not the same)
                    repeat
                        q = q + 1
                        local same
                        if y >= w then
                            y = y - w
                            same = s >= w
                            if same then
                                s = s - w
                                bits[q] = i + 512 + m
                                m = m + m + 1
                            else
                                bits[q] = -i - 512 - m
                                m = m + m
                            end
                        else
                            same = s < w
                            if same then
                                bits[q] = -i - 256 - m
                                m = m + m
                            else
                                s = s - w
                                bits[q] = i + 256 + m
                                m = m + m + 1
                            end
                        end
                        w = w / 2
                    until not same or w < 1
                end
                while w >= 1 do
                    q = q + 1
                    if s >= w then
                        s = s - w
                        bits[q] = i + m
                        m = m + m + 1
                    else
                        bits[q] = -i - m
                        m = m + m
                    end
                    w = w / 2
                end
                state = state < 4 and 0 or state < 10 and state - 3 or state - 6
            end
        else
            bits[1] = AT_MATCH + state
            local base
            if d < 0 then
                bits[2] = AT_REP + state
                if d == -1 then
                    bits[3], bits[4], q = -AT_G0 - state, AT_LONG + state, 4
                else
                    bits[3] = AT_G0 + state
                    if d == -2 then
                        bits[4], q = -AT_G1 - state, 4
                        r0, r1 = r1, r0
                    elseif d == -3 then
                        bits[4], bits[5], q = AT_G1 + state, -AT_G2 - state, 5
                        r0, r1, r2 = r2, r0, r1
                    else
                        bits[4], bits[5], q = AT_G1 + state, AT_G2 + state, 5
                        r0, r1, r2, r3 = r3, r0, r1, r2
                    end
                end
                base = AT_REPLEN
                state = state < 7 and 8 or 11
            else
                bits[2], q = -AT_REP - state, 2
                base = AT_LEN
                state = state < 7 and 7 or 10
            end
            -- the length: choice, choice2; then a tree of 3, 3 or 8 bits
            local s = len - 2
            local i, w
            if s < 8 then
                q = q + 1
                bits[q] = -base
                i, w = base + 8, 4
            elseif s < 16 then
                bits[q + 1], bits[q + 2], q = base, -base - 1, q + 2
                s, i, w = s - 8, base + 16, 4
            else
                bits[q + 1], bits[q + 2], q = base, base + 1, q + 2
                s, i, w = s - 16, base + 256, 128
            end
            local m = 1
            repeat
                q = q + 1
                if s >= w then
                    s = s - w
                    bits[q] = i + m
                    m = m + m + 1
                else
                    bits[q] = -i - m
                    m = m + m
                end
                w = w / 2
            until w < 1
            if d > 0 then
                r0, r1, r2, r3 = d, r0, r1, r2
                d = d - 1
                local slot
                if d < 16384 then slot = SLOT[d]
                elseif d < 1048576 then slot = SLOT[floor(d / 64)] + 12
                elseif d < 67108864 then slot = SLOT[floor(d / 4096)] + 24
                else slot = SLOT[floor(d / 262144)] + 36 end
                s = slot
                i = AT_SLOT + (len < 6 and len - 2 or 3) * 64
                m, w = 1, 32
                repeat
                    q = q + 1
                    if s >= w then
                        s = s - w
                        bits[q] = i + m
                        m = m + m + 1
                    else
                        bits[q] = -i - m
                        m = m + m
                    end
                    w = w / 2
                until w < 1
                if slot >= 4 then
                    local odd = slot % 2
                    local count = (slot - odd) / 2 - 1
                    w = 2 ^ count
                    i = (2 + odd) * w
                    s = d - i
                    if d < 128 then
                        i = AT_POS + i
                    else
                        -- (the high bits with no probability, the low 4 with the align tree)
                        i, count = AT_ALIGN, 4
                        w = w / 2
                        while w >= 16 do
                            q = q + 1
                            if s >= w then
                                s = s - w
                                bits[q] = DIRECT
                            else
                                bits[q] = 0
                            end
                            w = w / 2
                        end
                    end
                    m = 1
                    for _ = 1, count do
                        q = q + 1
                        if s % 2 == 1 then
                            s = (s - 1) / 2
                            bits[q] = i + m
                            m = m + m + 1
                        else
                            s = s / 2
                            bits[q] = -i - m
                            m = m + m
                        end
                    end
                end
            end
        end
        pos = pos + len
        -- the range coder
        for j = 1, q do
            local i = bits[j]
            if i < 0 then
                i = -i
                local v = P[i]
                range = (range - range % 2048) / 2048 * v
                P[i] = UP[v]
            elseif i > 0 and i < DIRECT then
                local v = P[i]
                local bound = (range - range % 2048) / 2048 * v
                low = low + bound
                range = range - bound
                P[i] = DOWN[v]
            else
                range = (range - range % 2) / 2
                if i > 0 then low = low + range end
            end
            if range < 16777216 then
                range = range * 256
                if low >= 4294967296 then
                    low = low - 4294967296
                    local c = nOut
                    while out[c] == 255 do
                        out[c] = 0
                        c = c - 1
                    end
                    out[c] = out[c] + 1
                end
                local rest = low % 16777216
                nOut = nOut + 1
                out[nOut] = (low - rest) / 16777216
                low = rest * 256
            end
        end
        if k % 32 == 0 then yield() end
    end
    -- the end: the 4 bytes of low
    if low >= 4294967296 then
        low = low - 4294967296
        local c = nOut
        while out[c] == 255 do
            out[c] = 0
            c = c - 1
        end
        out[c] = out[c] + 1
    end
    for _ = 1, 4 do
        local rest = low % 16777216
        nOut = nOut + 1
        out[nOut] = (low - rest) / 16777216
        low = rest * 256
    end
    return out, nOut
end

function Lzma.encodeFast(data, props, yield)
    props = props or {}
    local lc, depth, nice = props.lc or 3, props.depth or 32, props.nice or 128
    if lc < 0 or lc > 8 or (props.lp or 0) ~= 0 or (props.pb or 0) ~= 0 then error("bad properties", 0) end
    if depth < 1 or nice < 8 or nice > 256 then error("bad properties", 0) end
    yield = yield or function() end
    if not UP then makeFastTables() end
    local size = #data
    local K, prev = {}, {}
    if size > 0 then K, prev = wordsOf(data, yield) end
    local lens, dists, n = parseFast(K, prev, size, depth, nice, yield)
    local out, nOut = codeFast(K, lens, dists, n, lc, yield)
    local parts = {}
    for k = 1, nOut, 4096 do
        parts[#parts + 1] = char(unpack(out, k, math.min(nOut, k + 4095)))
        yield()
    end
    return concat(parts)
end

return Lzma
