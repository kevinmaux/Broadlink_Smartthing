-- Pure-Lua AES-128 (CBC mode, no padding) for SmartThings Edge (Lua 5.3).
-- The Broadlink protocol only needs AES-128-CBC with zero padding done by the caller.

local M = {}

local sbox, inv_sbox = {}, {}
local m2, m3, m9, m11, m13, m14 = {}, {}, {}, {}, {}, {}

local function xtime(a)
  a = a << 1
  if a & 0x100 ~= 0 then a = a ~ 0x11B end
  return a & 0xFF
end

local function gmul(a, b)
  local p = 0
  while b > 0 do
    if b & 1 == 1 then p = p ~ a end
    a = xtime(a)
    b = b >> 1
  end
  return p
end

local function rotl8(x, s)
  return ((x << s) | (x >> (8 - s))) & 0xFF
end

-- Build the S-box (Wikipedia "Rijndael S-box" generation algorithm).
do
  local p, q = 1, 1
  repeat
    -- p = p * 3 in GF(2^8)
    p = p ~ xtime(p)
    -- q = q / 3
    q = q ~ (q << 1)
    q = q ~ (q << 2)
    q = q ~ (q << 4)
    q = q & 0xFF
    if q & 0x80 ~= 0 then q = q ~ 0x09 end
    local x = q ~ rotl8(q, 1) ~ rotl8(q, 2) ~ rotl8(q, 3) ~ rotl8(q, 4)
    sbox[p] = (x ~ 0x63) & 0xFF
  until p == 1
  sbox[0] = 0x63
  for i = 0, 255 do
    inv_sbox[sbox[i]] = i
    m2[i], m3[i] = gmul(i, 2), gmul(i, 3)
    m9[i], m11[i], m13[i], m14[i] = gmul(i, 9), gmul(i, 11), gmul(i, 13), gmul(i, 14)
  end
end

local RCON = { 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1B, 0x36 }

-- Expand a 16-byte key string into 176 round-key bytes (1-indexed table).
local function expand_key(key)
  assert(#key == 16, "AES-128 key must be 16 bytes")
  local w = { key:byte(1, 16) }
  for i = 17, 176, 4 do
    local t0, t1, t2, t3 = w[i - 4], w[i - 3], w[i - 2], w[i - 1]
    if (i - 1) % 16 == 0 then
      t0, t1, t2, t3 = sbox[t1] ~ RCON[(i - 1) // 16], sbox[t2], sbox[t3], sbox[t0]
    end
    w[i] = w[i - 16] ~ t0
    w[i + 1] = w[i - 15] ~ t1
    w[i + 2] = w[i - 14] ~ t2
    w[i + 3] = w[i - 13] ~ t3
  end
  return w
end

local function add_round_key(s, w, round)
  local o = round * 16
  for i = 1, 16 do s[i] = s[i] ~ w[o + i] end
end

-- State layout: s[1 + r + 4c] = row r, column c (same order as the input bytes).
local function encrypt_block(s, w)
  add_round_key(s, w, 0)
  for round = 1, 10 do
    for i = 1, 16 do s[i] = sbox[s[i]] end
    -- ShiftRows
    s[2], s[6], s[10], s[14] = s[6], s[10], s[14], s[2]
    s[3], s[7], s[11], s[15] = s[11], s[15], s[3], s[7]
    s[4], s[8], s[12], s[16] = s[16], s[4], s[8], s[12]
    if round < 10 then
      for c = 0, 3 do
        local b = 4 * c
        local a0, a1, a2, a3 = s[b + 1], s[b + 2], s[b + 3], s[b + 4]
        s[b + 1] = m2[a0] ~ m3[a1] ~ a2 ~ a3
        s[b + 2] = a0 ~ m2[a1] ~ m3[a2] ~ a3
        s[b + 3] = a0 ~ a1 ~ m2[a2] ~ m3[a3]
        s[b + 4] = m3[a0] ~ a1 ~ a2 ~ m2[a3]
      end
    end
    add_round_key(s, w, round)
  end
end

local function decrypt_block(s, w)
  add_round_key(s, w, 10)
  for round = 9, 0, -1 do
    -- InvShiftRows
    s[2], s[6], s[10], s[14] = s[14], s[2], s[6], s[10]
    s[3], s[7], s[11], s[15] = s[11], s[15], s[3], s[7]
    s[4], s[8], s[12], s[16] = s[8], s[12], s[16], s[4]
    for i = 1, 16 do s[i] = inv_sbox[s[i]] end
    add_round_key(s, w, round)
    if round > 0 then
      for c = 0, 3 do
        local b = 4 * c
        local a0, a1, a2, a3 = s[b + 1], s[b + 2], s[b + 3], s[b + 4]
        s[b + 1] = m14[a0] ~ m11[a1] ~ m13[a2] ~ m9[a3]
        s[b + 2] = m9[a0] ~ m14[a1] ~ m11[a2] ~ m13[a3]
        s[b + 3] = m13[a0] ~ m9[a1] ~ m14[a2] ~ m11[a3]
        s[b + 4] = m11[a0] ~ m13[a1] ~ m9[a2] ~ m14[a3]
      end
    end
  end
end

--- AES-128-CBC encrypt. `data` length must be a multiple of 16.
function M.encrypt_cbc(key, iv, data)
  assert(#data % 16 == 0, "data length must be a multiple of 16")
  local w = expand_key(key)
  local prev = { iv:byte(1, 16) }
  local out = {}
  for off = 1, #data, 16 do
    local s = { data:byte(off, off + 15) }
    for i = 1, 16 do s[i] = s[i] ~ prev[i] end
    encrypt_block(s, w)
    out[#out + 1] = string.char(table.unpack(s))
    prev = s
  end
  return table.concat(out)
end

--- AES-128-CBC decrypt. Trailing bytes that do not fill a block are ignored.
function M.decrypt_cbc(key, iv, data)
  local w = expand_key(key)
  local prev = { iv:byte(1, 16) }
  local out = {}
  local usable = #data - (#data % 16)
  for off = 1, usable, 16 do
    local c = { data:byte(off, off + 15) }
    local s = { table.unpack(c) }
    decrypt_block(s, w)
    for i = 1, 16 do s[i] = s[i] ~ prev[i] end
    out[#out + 1] = string.char(table.unpack(s))
    prev = c
  end
  return table.concat(out)
end

return M
