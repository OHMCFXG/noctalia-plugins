--!nonstrict
-- QQ Music QRC (word-timed lyrics) decryption.
--
-- QRC arrives as hex of a zlib stream encrypted block-by-block (ECB) with a
-- Triple-DES variant whose tables differ from standard DES, so openssl cannot
-- decrypt it. Algorithm from WXRIW/QQMusicDecoder (MIT, DESHelper.cs /
-- Decrypter.cs); this is an independent Luau rewrite using precomputed lookup
-- tables. Decryption is resumable: callers advance it a slice at
-- a time to stay inside the host's per-callback CPU budget. Inflating is left to
-- `openssl zlib -d`.

local T = require("./qrc_tables.luau")

local band, bor, bxor = bit32.band, bit32.bor, bit32.bxor
local lshift, rshift, extract = bit32.lshift, bit32.rshift, bit32.extract

local SBOX, P = T.SBOX, T.P
local QRC_KEY = "!@#)(*$%123ZXC!@!@#)(NHL"

-- ── DES core ─────────────────────────────────────────────────────────────────
-- All three permutations are linear in their input bits, so they are folded into
-- per-byte (IP, IP^-1) and per-S-box (S+P) lookup tables built once at load.
-- That turns ~200 single-bit moves per round into a handful of table reads.

local function permute(triples, w0, w1)
  local out = 0
  for i = 1, #triples, 3 do
    local src = if triples[i] == 0 then w0 else w1
    out = bor(out, lshift(extract(src, triples[i + 1]), triples[i + 2]))
  end
  return out
end

local function sboxBit(a)
  return bor(band(a, 32), rshift(band(a, 31), 1), lshift(band(a, 1), 4))
end

local function permuteP(s)
  local out = 0
  for i = 1, #P, 2 do
    out = bor(out, lshift(extract(s, P[i]), P[i + 1]))
  end
  return out
end

-- SP[k][x + 1]: P(S-box k output for 6-bit input x, at its nibble position).
-- Byte tables: input byte i (1..8 of the block / of s0..s1) with value v
-- contributes IP0T/IP1T (initial permutation) or INV0T/INV1T (final, already
-- packed back into the two little-endian output words).
--
-- Building everything takes ~50ms, too much for plugin load (100ms budget) or a
-- single tick, so it happens on first use in small chunks, one per decrypt slice.
local SP, IP0T, IP1T, INV0T, INV1T = {}, {}, {}, {}, {}
local BUILD_CHUNK = 32 -- byte values per step (~0.7ms)
local buildByte, buildValue = 0, 0 -- 0: SP pending; 1..8: byte table in progress; 9: done
local tablesReady = false

local function buildNextTable()
  if buildByte == 0 then
    for k = 1, 8 do
      local row = {}
      for x = 0, 63 do
        row[x + 1] = permuteP(lshift(SBOX[k][sboxBit(x) + 1], 32 - 4 * k))
      end
      SP[k] = row
    end
    buildByte = 1
    return
  end
  local i = buildByte
  if buildValue == 0 then
    IP0T[i], IP1T[i], INV0T[i], INV1T[i] = {}, {}, {}, {}
  end
  for v = buildValue, buildValue + BUILD_CHUNK - 1 do
    local w = lshift(v, 8 * ((i - 1) % 4))
    local w0, w1 = if i <= 4 then w else 0, if i <= 4 then 0 else w
    IP0T[i][v + 1] = permute(T.IP0, w0, w1)
    IP1T[i][v + 1] = permute(T.IP1, w0, w1)
    local o = {}
    for k = 0, 7 do
      o[k + 1] = permute(T.INV[k], w0, w1)
    end
    INV0T[i][v + 1] = bor(o[1], lshift(o[2], 8), lshift(o[3], 16), lshift(o[4], 24))
    INV1T[i][v + 1] = bor(o[5], lshift(o[6], 8), lshift(o[7], 16), lshift(o[8], 24))
  end
  buildValue += BUILD_CHUNK
  if buildValue > 255 then
    buildByte, buildValue = i + 1, 0
    tablesReady = buildByte > 8
  end
end

local function f(state, key)
  local t1 = bor(
    lshift(band(state, 1), 31),
    rshift(band(state, 0xF8000000), 1),
    rshift(band(state, 0x1F800000), 3),
    rshift(band(state, 0x01F80000), 5),
    rshift(band(state, 0x001F8000), 7)
  )
  local t2 = bor(
    lshift(band(state, 0x0001F800), 15),
    lshift(band(state, 0x00001F80), 13),
    lshift(band(state, 0x000001F8), 11),
    lshift(band(state, 0x0000001F), 9),
    rshift(band(state, 0x80000000), 23)
  )
  local k0 = bxor(extract(t1, 24, 8), key[1])
  local k1 = bxor(extract(t1, 16, 8), key[2])
  local k2 = bxor(extract(t1, 8, 8), key[3])
  local k3 = bxor(extract(t2, 24, 8), key[4])
  local k4 = bxor(extract(t2, 16, 8), key[5])
  local k5 = bxor(extract(t2, 8, 8), key[6])
  return bxor(
    SP[1][rshift(k0, 2) + 1],
    SP[2][bor(lshift(band(k0, 0x03), 4), rshift(k1, 4)) + 1],
    SP[3][bor(lshift(band(k1, 0x0F), 2), rshift(k2, 6)) + 1],
    SP[4][band(k2, 0x3F) + 1],
    SP[5][rshift(k3, 2) + 1],
    SP[6][bor(lshift(band(k3, 0x03), 4), rshift(k4, 4)) + 1],
    SP[7][bor(lshift(band(k4, 0x0F), 2), rshift(k5, 6)) + 1],
    SP[8][band(k5, 0x3F) + 1]
  )
end

local function byteAt(w, i)
  return extract(w, 8 * ((i - 1) % 4), 8) + 1
end

-- One DES pass over a block held as two little-endian words.
local function crypt(v0, v1, schedule)
  local s0, s1 = 0, 0
  for i = 1, 8 do
    local b = byteAt(if i <= 4 then v0 else v1, i)
    s0 = bxor(s0, IP0T[i][b])
    s1 = bxor(s1, IP1T[i][b])
  end
  for round = 1, 15 do
    local prev = s1
    s1 = bxor(f(s1, schedule[round]), s0)
    s0 = prev
  end
  s0 = bxor(f(s1, schedule[16]), s0)

  local o0, o1 = 0, 0
  for i = 1, 8 do
    local b = byteAt(if i <= 4 then s0 else s1, i)
    o0 = bxor(o0, INV0T[i][b])
    o1 = bxor(o1, INV1T[i][b])
  end
  return o0, o1
end

local function keySchedule(key, offset, decrypt)
  local function byte(i)
    return string.byte(key, offset + i)
  end
  local v0 = bor(byte(1), lshift(byte(2), 8), lshift(byte(3), 16), lshift(byte(4), 24))
  local v1 = bor(byte(5), lshift(byte(6), 8), lshift(byte(7), 16), lshift(byte(8), 24))
  local function keyBit(b)
    if b < 32 then
      return extract(v0, 31 - b)
    end
    return extract(v1, 63 - b)
  end

  local c, d = 0, 0
  for i, b in ipairs(T.KEY_PERM_C) do
    c = bor(c, lshift(keyBit(b), 32 - i))
  end
  for i, b in ipairs(T.KEY_PERM_D) do
    d = bor(d, lshift(keyBit(b), 32 - i))
  end

  local schedule = {}
  for i = 1, 16 do
    local sh = T.KEY_SHIFT[i]
    c = band(bor(lshift(c, sh), rshift(c, 28 - sh)), 0xFFFFFFF0)
    d = band(bor(lshift(d, sh), rshift(d, 28 - sh)), 0xFFFFFFF0)
    local sub = { 0, 0, 0, 0, 0, 0 }
    for j = 0, 47 do
      local bit
      if j < 24 then
        bit = extract(c, 31 - T.KEY_COMPRESSION[j + 1])
      else
        bit = extract(d, 31 - (T.KEY_COMPRESSION[j + 1] - 27))
      end
      local idx = (j // 8) + 1
      sub[idx] = bor(sub[idx], lshift(bit, 7 - (j % 8)))
    end
    schedule[if decrypt then 17 - i else i] = sub
  end
  return schedule
end

-- Decrypt order of the triple: D(k3), E(k2), D(k1).
local SCHEDULES = {
  keySchedule(QRC_KEY, 16, true),
  keySchedule(QRC_KEY, 8, false),
  keySchedule(QRC_KEY, 0, true),
}

-- ── Sliced decryptor ─────────────────────────────────────────────────────────

local function newDecrypt(hex)
  hex = tostring(hex or "")
  -- 400 KB of hex is ~200 KB compressed, far beyond any real lyric.
  if #hex == 0 or #hex > 400000 or #hex % 16 ~= 0 or string.find(hex, "[^%x]") then
    return nil
  end
  return { hex = hex, pos = 1, out = {}, done = false }
end

-- Decrypt blocks until `budgetSec` of CPU (os.clock) is spent. True when done;
-- job.bytes then holds the decrypted zlib stream.
local function stepDecrypt(job, budgetSec)
  if not tablesReady then
    buildNextTable()
    return false
  end
  local started = os.clock()
  local hex, out = job.hex, job.out
  while job.pos <= #hex do
    local b = {}
    for i = 0, 7 do
      b[i + 1] = tonumber(string.sub(hex, job.pos + i * 2, job.pos + i * 2 + 1), 16)
    end
    local v0 = bor(b[1], lshift(b[2], 8), lshift(b[3], 16), lshift(b[4], 24))
    local v1 = bor(b[5], lshift(b[6], 8), lshift(b[7], 16), lshift(b[8], 24))
    for k = 1, 3 do
      v0, v1 = crypt(v0, v1, SCHEDULES[k])
    end
    table.insert(out, string.char(
      extract(v0, 0, 8), extract(v0, 8, 8), extract(v0, 16, 8), extract(v0, 24, 8),
      extract(v1, 0, 8), extract(v1, 8, 8), extract(v1, 16, 8), extract(v1, 24, 8)
    ))
    job.pos += 16
    if os.clock() - started >= budgetSec then
      break
    end
  end
  if job.pos > #hex then
    job.bytes = table.concat(out)
    job.done = true
  end
  return job.done
end

-- ── Decrypted XML → LyricContent ─────────────────────────────────────────────

local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

local function lyricContent(xml)
  local content = string.match(tostring(xml or ""), 'LyricContent="(.-)"%s*/>')
  if content == nil then
    return ""
  end
  return (string.gsub(content, "&(#?x?)(%w+);", function(kind, name)
    if kind == "" then
      return ENTITIES[name]
    end
    local code = tonumber(name, if kind == "#x" then 16 else 10)
    return if code then utf8.char(code) else nil
  end))
end

return {
  newDecrypt = newDecrypt,
  stepDecrypt = stepDecrypt,
  lyricContent = lyricContent,
}
