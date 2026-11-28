-- Small encoding helpers: base64, hex, and parsing of user-supplied IR/RF codes.

local M = {}

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_REV = {}
for i = 1, 64 do B64_REV[B64:byte(i)] = i - 1 end
B64_REV[("-"):byte()] = 62 -- accept url-safe variants too
B64_REV[("_"):byte()] = 63

function M.b64encode(data)
  local out = {}
  for i = 1, #data, 3 do
    local a, b, c = data:byte(i, i + 2)
    local n = (a << 16) | ((b or 0) << 8) | (c or 0)
    out[#out + 1] = B64:sub((n >> 18) + 1, (n >> 18) + 1)
    out[#out + 1] = B64:sub(((n >> 12) & 63) + 1, ((n >> 12) & 63) + 1)
    out[#out + 1] = b and B64:sub(((n >> 6) & 63) + 1, ((n >> 6) & 63) + 1) or "="
    out[#out + 1] = c and B64:sub((n & 63) + 1, (n & 63) + 1) or "="
  end
  return table.concat(out)
end

function M.b64decode(text)
  local vals = {}
  for i = 1, #text do
    local v = B64_REV[text:byte(i)]
    if v then
      vals[#vals + 1] = v
    elseif text:sub(i, i) == "=" then
      break
    elseif not text:sub(i, i):match("%s") then
      return nil, "invalid base64 character"
    end
  end
  local out = {}
  for i = 1, #vals, 4 do
    local v1, v2, v3, v4 = vals[i], vals[i + 1], vals[i + 2], vals[i + 3]
    if not v2 then break end
    local n = (v1 << 18) | (v2 << 12) | ((v3 or 0) << 6) | (v4 or 0)
    out[#out + 1] = string.char((n >> 16) & 0xFF)
    if v3 then out[#out + 1] = string.char((n >> 8) & 0xFF) end
    if v4 then out[#out + 1] = string.char(n & 0xFF) end
  end
  return table.concat(out)
end

function M.tohex(data, sep)
  return (data:gsub(".", function(c) return string.format("%02x", c:byte()) .. (sep or "") end))
end

function M.fromhex(hex)
  hex = hex:gsub("[%s:]", "")
  if #hex % 2 ~= 0 or hex:find("[^%x]") then return nil, "invalid hex" end
  return (hex:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end))
end

--- Broadlink code kind from its first byte: 0x26 = IR; 0xB1 / 0xB2 = RF 433 MHz (0xB1 is what
--- the RM4 Pro returns when learning on a set frequency), 0xD7 = RF 315 MHz.
local RF_TYPES = { [0xB1] = true, [0xB2] = true, [0xD7] = true }
function M.code_kind(code)
  local b = code and code:byte(1)
  if b == 0x26 then return "ir" end
  if RF_TYPES[b] then return "rf" end
  return "unknown"
end

--- Parse a code typed by the user (base64 like Home Assistant / SmartIR, or hex).
function M.parse_user_code(text)
  if type(text) ~= "string" then return nil end
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then return nil end
  local raw
  if #text % 2 == 0 and not text:find("[^%x%s:]") then
    raw = M.fromhex(text)
  else
    raw = M.b64decode(text)
  end
  if not raw or #raw < 4 then return nil, "code is too short or not valid base64/hex" end
  if M.code_kind(raw) == "unknown" then
    return nil, string.format("unrecognised code type 0x%02x (expected 0x26 IR, 0xb1/0xb2/0xd7 RF)", raw:byte(1))
  end
  return raw
end

--- Return a copy of `code` with its repeat counter (byte 2) set.
function M.with_repeats(code, repeats)
  repeats = math.max(0, math.min(255, math.floor(tonumber(repeats) or 0)))
  if repeats == 0 or #code < 2 then return code end
  return code:sub(1, 1) .. string.char(repeats) .. code:sub(3)
end

return M
