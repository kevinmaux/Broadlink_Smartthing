-- Broadlink LAN protocol: packet building and parsing (no I/O here).
-- Byte offsets follow python-broadlink (0-based in comments, Lua strings are 1-based).

local aes = require "broadlink.aes"
local codec = require "broadlink.codec"

local M = {}

M.PORT = 80
M.DEFAULT_KEY = assert(codec.fromhex("097628343fe99e23765c1513accf8b02"))
M.IV = assert(codec.fromhex("562e17996d093d28ddb3ba695a2e6f58"))

M.TYPE_AUTH = 0x65
M.TYPE_CMD = 0x6A

M.CMD = {
  SEND = 0x02,
  ENTER_LEARNING = 0x03,
  CHECK_DATA = 0x04,
  SWEEP_FREQUENCY = 0x19,
  CHECK_FREQUENCY = 0x1A,
  FIND_RF_PACKET = 0x1B,
  CANCEL_SWEEP = 0x1E,
}

M.ERRORS = {
  [-1] = "Authentication failed",
  [-2] = "You have been logged out",
  [-3] = "The device is offline",
  [-4] = "Command not supported",
  [-5] = "The device storage is full",
  [-6] = "Structure is abnormal",
  [-7] = "Control key is expired",
  [-8] = "Send error",
  [-9] = "Write error",
  [-10] = "Read error",
}

local function zeros(n)
  local t = {}
  for i = 1, n do t[i] = 0 end
  return t
end

local function put(t, offset, str) -- offset is 0-based
  for i = 1, #str do t[offset + i] = str:byte(i) end
end

local function put_u16(t, offset, v)
  t[offset + 1] = v & 0xFF
  t[offset + 2] = (v >> 8) & 0xFF
end

local function put_u32(t, offset, v)
  for i = 0, 3 do t[offset + 1 + i] = (v >> (8 * i)) & 0xFF end
end

local function bytes_of(t)
  -- string.char has an argument limit, build in chunks
  local parts = {}
  for i = 1, #t, 4096 do
    parts[#parts + 1] = string.char(table.unpack(t, i, math.min(#t, i + 4095)))
  end
  return table.concat(parts)
end

function M.checksum(data, init)
  local c = init or 0xBEAF
  for i = 1, #data do c = c + data:byte(i) end
  return c & 0xFFFF
end

local function u16(s, offset) -- offset is 0-based
  local a, b = s:byte(offset + 1, offset + 2)
  return a | (b << 8)
end

local function i16(s, offset)
  local v = u16(s, offset)
  if v >= 0x8000 then v = v - 0x10000 end
  return v
end

local function u32(s, offset)
  local a, b, c, d = s:byte(offset + 1, offset + 4)
  return a | (b << 8) | (c << 16) | (d << 24)
end

M.u16, M.i16, M.u32 = u16, i16, u32

--- Build the 0x30-byte discovery ("hello") packet.
-- opts.local_ip (string "a.b.c.d"), opts.local_port, opts.time (os.date("*t") table), opts.tz_hours
function M.hello_packet(opts)
  opts = opts or {}
  local t = zeros(0x30)
  local now = opts.time
  if now then
    local tz = math.floor(opts.tz_hours or 0)
    put_u32(t, 0x08, tz & 0xFFFFFFFF)
    put_u16(t, 0x0C, now.year)
    t[0x0E + 1] = now.min
    t[0x0F + 1] = now.hour
    t[0x10 + 1] = now.year % 100
    t[0x11 + 1] = ((now.wday + 5) % 7) + 1 -- os.date wday: Sunday=1; protocol: ISO weekday Monday=1
    t[0x12 + 1] = now.day
    t[0x13 + 1] = now.month
  end
  if opts.local_ip then
    local a, b, c, d = opts.local_ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if a then
      t[0x18 + 1], t[0x19 + 1], t[0x1A + 1], t[0x1B + 1] = tonumber(d), tonumber(c), tonumber(b), tonumber(a)
    end
  end
  put_u16(t, 0x1C, opts.local_port or 0)
  t[0x26 + 1] = 6
  local packet = bytes_of(t)
  put_u16(t, 0x20, M.checksum(packet))
  return bytes_of(t)
end

--- Parse a hello response. Returns a table or nil.
function M.parse_hello(resp)
  if type(resp) ~= "string" or #resp < 0x40 then return nil end
  local devtype = u16(resp, 0x34)
  local mac_raw = resp:sub(0x3A + 1, 0x40) -- order used inside packets
  local mac_hex = codec.tohex(mac_raw:reverse()) -- human order, e.g. 24dfa7xxxxxx
  local name = resp:sub(0x40 + 1):match("^([^%z]*)") or ""
  local locked = #resp > 0x7F and resp:byte(0x7F + 1) ~= 0 or false
  return { devtype = devtype, mac_raw = mac_raw, mac_hex = mac_hex, name = name, locked = locked }
end

--- Ping packet (feeds the firmware watchdog when the Broadlink cloud is unreachable).
function M.ping_packet()
  local t = zeros(0x30)
  t[0x26 + 1] = 1
  return bytes_of(t)
end

--- Build an encrypted command packet.
-- s = { devtype, mac_raw, id, key, count }
function M.build_packet(s, packet_type, payload)
  local t = zeros(0x38)
  put(t, 0x00, "\x5a\xa5\xaa\x55\x5a\xa5\xaa\x55")
  put_u16(t, 0x24, s.devtype)
  put_u16(t, 0x26, packet_type)
  put_u16(t, 0x28, s.count)
  put(t, 0x2A, s.mac_raw)
  put_u32(t, 0x30, s.id or 0)
  put_u16(t, 0x34, M.checksum(payload))

  local padding = (16 - (#payload % 16)) % 16
  local enc = aes.encrypt_cbc(s.key, M.IV, payload .. string.rep("\0", padding))
  put(t, 0x38, enc)

  put_u16(t, 0x20, M.checksum(bytes_of(t)))
  return bytes_of(t)
end

--- Validate a response. Returns error_code, encrypted_payload or nil, err.
function M.parse_response(resp)
  if type(resp) ~= "string" or #resp < 0x30 then
    return nil, "response too short"
  end
  local nominal = u16(resp, 0x20)
  local real = (M.checksum(resp) - resp:byte(0x21) - resp:byte(0x22)) & 0xFFFF
  if nominal ~= real then
    return nil, string.format("bad checksum (expected %04x, got %04x)", nominal, real)
  end
  return i16(resp, 0x22), resp:sub(0x38 + 1)
end

function M.decrypt(key, data)
  return aes.decrypt_cbc(key, M.IV, data)
end

--- Payload for the authentication request.
function M.auth_payload()
  local t = zeros(0x50)
  for i = 0x04, 0x13 do t[i + 1] = 0x31 end
  t[0x1E + 1] = 0x01
  t[0x2D + 1] = 0x01
  put(t, 0x30, "Test 1")
  return bytes_of(t)
end

--- Parse the decrypted authentication reply: returns id, key.
function M.parse_auth(plain)
  if #plain < 0x14 then return nil, "auth reply too short" end
  return u32(plain, 0), plain:sub(5, 20)
end

--- Wrap an RM command for the given framing ("legacy" or "rm4").
function M.rm_payload(framing, command, data)
  data = data or ""
  local t = {}
  if framing == "rm4" then
    put_u16(t, 0, #data + 4)
    put_u32(t, 2, command)
  else
    put_u32(t, 0, command)
  end
  return bytes_of(t) .. data
end

--- Extract RM response data from the decrypted payload.
function M.rm_response(framing, plain)
  if framing == "rm4" then
    if #plain < 6 then return "" end
    local p_len = u16(plain, 0)
    return plain:sub(7, p_len + 2)
  end
  return plain:sub(5)
end

return M
