--[[
The tests of LZMA.lua. Run them from the repository's root with Lua 5.1 (the game's Lua) or LuaJIT:

    lua5.1 tests/run.lua

The last line counts the checks that pass and fail; the exit status is 1 when one fails.

The decoder: tests/fixtures/lzma holds raw LZMA1 streams of Python's lzma module (liblzma of xz,
an encoder that is not the SDK's), with an end mark, of synthetic data (gen.py writes them).
MANIFEST.txt: NAME lc lp pb SIZE ADLER32, of the bytes that the stream gives.

The encoder: tests/fixtures/lzma-enc/MANIFEST.txt: NAME SOURCE lc lp pb dict fb mc algo endMark.
The input is the bytes of the stream SOURCE of tests/fixtures/lzma; NAME.lzma is the stream of the
SDK's LzmaEncode with the same properties (tests/sdk/test_lzma_enc.cpp checks it). Lzma.encode must
give the same stream to the byte, and Lzma.decode must read it back.
--]]

local root = arg and arg[1] or "."
local Lzma = dofile(root .. "/LZMA.lua")

local passed, failed = 0, 0
local function check(name, ok, detail)
    if ok then
        passed = passed + 1
        print("ok    " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. "  (" .. tostring(detail) .. ")")
    end
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
end

-- The Adler-32 of a string (RFC 1950), with arithmetic only
local function adler32(s)
    local a, b = 1, 0
    for i = 1, #s do
        a = (a + s:byte(i)) % 65521
        b = (b + a) % 65521
    end
    return b * 65536 + a
end

-- ---------------------------------------------------------------- the decoder
-- Each stream gives its bytes; a size one too large is an error. Each stream cut at 1/3, 1/2 and
-- its length - 1, or with one byte changed, gives an error or a result in less than 1 s (no
-- endless loop).
local sources = {}
do
    local folder = root .. "/tests/fixtures/lzma"
    local n, wrong = 0, {}
    for line in (readFile(folder .. "/MANIFEST.txt") or ""):gmatch("[^\n]+") do
        local name, lc, lp, pb, len, sum = line:match("^(%S+) (%d+) (%d+) (%d+) (%d+) (%d+)$")
        if name then
            local props = { lc = tonumber(lc), lp = tonumber(lp), pb = tonumber(pb) }
            len = tonumber(len)
            local z = readFile(folder .. "/" .. name .. ".lz") or ""
            n = n + 1
            local ok, got = pcall(Lzma.decode, z, props, len)
            if ok and #got == len and adler32(got) == tonumber(sum) then
                sources[name] = { props = props, bytes = got }
            else
                wrong[#wrong + 1] = name
            end
            if pcall(Lzma.decode, z, props, len + 1) then wrong[#wrong + 1] = name .. " size + 1" end
            local tries = { z:sub(1, math.floor(#z / 3)), z:sub(1, math.floor(#z / 2)), z:sub(1, #z - 1) }
            local at = math.floor(#z / 2) + 1
            if at > 5 and at <= #z then
                tries[#tries + 1] = z:sub(1, at - 1) .. string.char((z:byte(at) + 1) % 256) .. z:sub(at + 1)
            end
            for k, bad in ipairs(tries) do
                local t0 = os.clock()
                pcall(Lzma.decode, bad, props, len)
                if os.clock() - t0 > 1 then wrong[#wrong + 1] = name .. " try " .. k end
            end
        end
    end
    check("decode: Lzma.decode reads every stream of the fixtures; a cut or changed stream stops",
        n >= 25 and #wrong == 0, n .. " streams; " .. table.concat(wrong, ", "))
end

-- ---------------------------------------------------------------- the encoder
do
    local lines, same, back, wrong = 0, 0, 0, {}
    for line in (readFile(root .. "/tests/fixtures/lzma-enc/MANIFEST.txt") or ""):gmatch("[^\n]+") do
        if line:sub(1, 1) ~= "#" then
            local name, source, lc, lp, pb, dict, fb, mc, algo, endMark =
                line:match("^(%S+) (%S+) (%d+) (%d+) (%d+) (%d+) (%d+) (%d+) (%d+) (%d+)$")
            local s = sources[source]
            if name and s then
                lines = lines + 1
                local input = s.bytes
                dict = tonumber(dict)
                local props = { lc = tonumber(lc), lp = tonumber(lp), pb = tonumber(pb), dict = dict > 0 and dict or nil,
                    fb = tonumber(fb), mc = tonumber(mc), algo = tonumber(algo), endMark = endMark == "1" }
                local got = Lzma.encode(input, props)
                if got == readFile(root .. "/tests/fixtures/lzma-enc/" .. name .. ".lzma") then
                    same = same + 1
                else
                    wrong[#wrong + 1] = name
                end
                local ok, text = pcall(Lzma.decode, got, props, #input)
                if ok and text == input then back = back + 1 end
            else
                wrong[#wrong + 1] = "line " .. line
            end
        end
    end
    check("encode: Lzma.encode gives the stream of the SDK's encoder to the byte, for every fixture",
        lines >= 60 and same == lines and #wrong == 0, ("%d of %d; %s"):format(same, lines, table.concat(wrong, " ")))
    check("encode: Lzma.decode reads every stream of Lzma.encode back", back == lines, ("%d of %d"):format(back, lines))
end

-- The yield hook: called while the encoder runs (an addon spreads the packing over frames with it).
local text = ("observation "):rep(2000)
local z
do
    local calls = 0
    z = Lzma.encode(text, { lc = 3, lp = 0, pb = 0, fb = 64, mc = 48 }, function() calls = calls + 1 end)
    check("encode: Lzma.encode calls the yield hook while it runs",
        calls > 10 and Lzma.decode(z, { lc = 3, lp = 0, pb = 0 }, #text) == text, calls)
end

-- A first encode that stops inside the setup of the tables (an addon lets its packing coroutine go
-- when the player logs out or reloads): the next encode must still be right. A fresh copy of the
-- module, so that its tables are not made yet.
do
    local fresh = dofile(root .. "/LZMA.lua")
    local co = coroutine.create(function()
        return fresh.encode(text, { lc = 3, lp = 0, pb = 0, fb = 64, mc = 48 }, coroutine.yield)
    end)
    local okFirst = coroutine.resume(co)
    local stopped = okFirst and coroutine.status(co) == "suspended"
    co = nil
    local ok2, z2 = pcall(fresh.encode, text, { lc = 3, lp = 0, pb = 0, fb = 64, mc = 48 })
    check("encode: an encode after a first encode that stopped in the table setup gives the same stream",
        stopped and ok2 and z2 == z, tostring(z2):sub(1, 80))
end

-- A dictionary below 4096 bytes is used as given, as the SDK does.
do
    local words, seed = {}, 1
    for i = 1, 3000 do
        seed = (seed * 1103515245 + 12345) % 2147483648
        words[i] = ("w%d"):format(seed % 500)
    end
    local mixed = table.concat(words, " ")
    local small = Lzma.encode(mixed, { lc = 3, lp = 0, pb = 0, dict = 1000, fb = 64, mc = 48 })
    local big = Lzma.encode(mixed, { lc = 3, lp = 0, pb = 0, dict = 4096, fb = 64, mc = 48 })
    check("encode: Lzma.encode uses a dictionary below 4096 bytes as given",
        small ~= big and Lzma.decode(small, { lc = 3, lp = 0, pb = 0 }, #mixed) == mixed, #small .. " " .. #big)
    check("encode: Lzma.encode refuses bad properties and a dictionary over 32 MiB",
        not pcall(Lzma.encode, "x", { lc = 9 }) and not pcall(Lzma.encode, "x", { dict = 0.5 })
            and not pcall(Lzma.encode, "x", { dict = 2 ^ 26 }))
end

-- ---------------------------------------------------------------- the fast encoder
do
    local n, wrong = 0, {}
    local function try(name, input, props)
        n = n + 1
        local ok, got = pcall(Lzma.encodeFast, input, props)
        local ok2, back = pcall(Lzma.decode, ok and got or "", { lc = props.lc, lp = 0, pb = 0 }, #input)
        if not (ok and ok2 and back == input) then wrong[#wrong + 1] = name .. ": " .. tostring(ok and back or got):sub(1, 60) end
    end
    for name, s in pairs(sources) do
        for _, props in ipairs({ { lc = 3 }, { lc = 0, depth = 1, nice = 8 }, { lc = 8, depth = 200, nice = 256 } }) do
            try(name, s.bytes, props)
        end
    end
    check("encodeFast: Lzma.decode reads the stream of each source back, with three sets of properties",
        n >= 75 and #wrong == 0, n .. "; " .. table.concat(wrong, ", "))

    -- Short data, long runs, few letters (many matches at the last 4 distances), and bytes 0 and 255.
    n, wrong = 0, {}
    local seed = 7
    local function random(k)
        seed = (seed * 1103515245 + 12345) % 2147483648
        return math.floor(seed / 65536) % k
    end
    for size = 0, 40 do
        for letters = 1, 3 do
            local t = {}
            for i = 1, size do t[i] = string.char(97 + random(letters)) end
            try("short " .. size, table.concat(t), { lc = 3 })
        end
    end
    for run = 1, 60 do
        local t, len = {}, 0
        while len < 3000 do
            local kind, piece = random(4), nil
            if kind == 0 then piece = string.char(random(2) * 255):rep(1 + random(600))
            elseif kind == 1 and len > 0 then
                local all = table.concat(t)
                local from = 1 + random(#all)
                piece = all:sub(from, from + random(300))
            else
                local x = {}
                for i = 1, 1 + random(12) do x[i] = string.char(random(256)) end
                piece = table.concat(x)
            end
            t[#t + 1] = piece
            len = len + #piece
        end
        try("mixed " .. run, table.concat(t), { lc = run % 9, depth = 1 + run % 40, nice = 8 + run })
    end
    check("encodeFast: short data, long runs and mixed data come back", n == 183 and #wrong == 0,
        n .. "; " .. table.concat(wrong, ", "))

    local calls = 0
    local got = Lzma.encodeFast(text, { lc = 3 }, function() calls = calls + 1 end)
    check("encodeFast: it calls the yield hook, and the hook does not change the stream",
        calls > 10 and got == Lzma.encodeFast(text, { lc = 3 }), calls)
    check("encodeFast: it refuses bad properties", not pcall(Lzma.encodeFast, "x", { lc = 9 })
        and not pcall(Lzma.encodeFast, "x", { pb = 2 }) and not pcall(Lzma.encodeFast, "x", { nice = 257 })
        and not pcall(Lzma.encodeFast, "x", { depth = 0 }))
end

-- ---------------------------------------------------------------- the loading
-- In an addon the file is loaded with the addon's name and namespace: it puts the module in the
-- namespace as ns.Lzma and makes no global name.
do
    local before = {}
    for k in pairs(_G) do before[k] = true end
    local ns = {}
    local returned = assert(loadfile(root .. "/LZMA.lua"))("SomeAddon", ns)
    local newGlobals = {}
    for k in pairs(_G) do
        if not before[k] then newGlobals[#newGlobals + 1] = tostring(k) end
    end
    check("load: in an addon the module goes to ns.Lzma, and no global name is made",
        type(ns.Lzma) == "table" and ns.Lzma == returned and type(ns.Lzma.decode) == "function"
            and type(ns.Lzma.encode) == "function" and #newGlobals == 0, table.concat(newGlobals, " "))
    check("load: the module has its version", type(Lzma.VERSION) == "string", tostring(Lzma.VERSION))
end

print(("%d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
