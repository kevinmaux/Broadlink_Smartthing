-- Broadlink RM client: discovery, authentication, sending and learning codes.
-- `socket` is injected (cosock.socket on the hub, luasocket in tests).

local protocol = require "broadlink.protocol"
local codec = require "broadlink.codec"

local CMD = protocol.CMD

local M = {}

local Client = {}
Client.__index = Client

local AUTH_ERRORS = { [-1] = true, [-2] = true, [-7] = true }

local function err_text(code)
  return string.format("device error %d (%s)", code, protocol.ERRORS[code] or "unknown")
end

--- Broadcast (or unicast) hello packets and collect replies.
-- opts: socket, timeout (s), targets = { "255.255.255.255", ... }, local_ip, log
function M.discover(opts)
  local socket = assert(opts.socket, "socket module required")
  local sock, err = socket.udp()
  if not sock then return nil, "udp socket: " .. tostring(err) end
  sock:setoption("broadcast", true)
  local ok, bind_err = sock:setsockname("0.0.0.0", 0)
  if not ok and opts.log then opts.log.warn("broadlink: bind failed: " .. tostring(bind_err)) end
  local _, local_port = sock:getsockname()

  local tz_hours = 0
  local now
  if os and os.date then
    local ok_t, t = pcall(os.date, "*t")
    if ok_t then now = t end
    local ok_u, utc = pcall(os.date, "!*t")
    if ok_t and ok_u and os.time then
      local ok_d, diff = pcall(function() return os.time(t) - os.time(utc) end)
      if ok_d then tz_hours = math.floor(diff / 3600 + 0.5) end
    end
  end

  local packet = protocol.hello_packet({
    local_ip = opts.local_ip,
    local_port = tonumber(local_port) or 0,
    time = now,
    tz_hours = tz_hours,
  })

  local targets = opts.targets or { "255.255.255.255" }
  local found, seen = {}, {}
  local deadline = socket.gettime() + (opts.timeout or 3)
  local next_send = 0
  sock:settimeout(0.25)
  while socket.gettime() < deadline do
    if next_send and socket.gettime() >= next_send then
      for _, ip in ipairs(targets) do sock:sendto(packet, ip, opts.port or protocol.PORT) end
      -- a sweep of many unicast targets is sent once; broadcasts are repeated every second
      next_send = (not opts.send_once) and (socket.gettime() + 1) or nil
    end
    local data, ip, port = sock:receivefrom()
    if data then
      local info = protocol.parse_hello(data)
      if info and not seen[info.mac_hex] then
        seen[info.mac_hex] = true
        info.ip, info.port = ip, port
        found[#found + 1] = info
        if opts.stop_on_mac and opts.stop_on_mac == info.mac_hex then break end
      end
    end
  end
  sock:close()
  return found
end

--- Send a ping (no reply expected).
function M.ping(socket, ip, port)
  local sock = socket.udp()
  if not sock then return end
  sock:sendto(protocol.ping_packet(), ip, port or protocol.PORT)
  sock:close()
end

--- Create a client.
-- opts: socket, ip, port, mac_raw (6 bytes, packet order), devtype, framing, timeout, log
function M.new(opts)
  local self = setmetatable({}, Client)
  self.socket = assert(opts.socket, "socket module required")
  self.ip = opts.ip
  self.port = opts.port or protocol.PORT
  self.mac_raw = assert(opts.mac_raw, "mac required")
  self.devtype = math.floor(assert(tonumber(opts.devtype), "devtype required"))
  self.framing = opts.framing or "rm4"
  self.timeout = opts.timeout or 5
  self.log = opts.log
  self.count = math.random(0x8000, 0xFFFF)
  self.id = 0
  self.key = protocol.DEFAULT_KEY
  self.authed = false
  self.busy = false
  return self
end

function Client:_lock()
  local waited = 0
  while self.busy and waited < 30 do
    self.socket.sleep(0.05)
    waited = waited + 0.05
  end
  self.busy = true
end

function Client:_unlock()
  self.busy = false
end

-- One request/response exchange. Returns error_code, decrypted payload  or nil, err.
function Client:_exchange(packet_type, payload)
  if not self.ip then return nil, "device IP unknown" end
  self.count = ((self.count + 1) | 0x8000) & 0xFFFF
  local packet = protocol.build_packet({
    devtype = self.devtype, mac_raw = self.mac_raw, id = self.id, key = self.key, count = self.count,
  }, packet_type, payload)

  local socket = self.socket
  local sock, err = socket.udp()
  if not sock then return nil, "udp socket: " .. tostring(err) end
  local deadline = socket.gettime() + self.timeout
  local resp
  repeat
    sock:settimeout(math.max(0.05, math.min(1, deadline - socket.gettime())))
    sock:sendto(packet, self.ip, self.port)
    local data, from = sock:receivefrom()
    if data then resp = data end
  until resp or socket.gettime() >= deadline
  sock:close()
  if not resp then return nil, "timeout" end

  local code, enc = protocol.parse_response(resp)
  if not code then return nil, enc end
  local plain = (enc and #enc >= 16) and protocol.decrypt(self.key, enc) or ""
  return code, plain
end

function Client:_auth_locked()
  self.id = 0
  self.key = protocol.DEFAULT_KEY
  self.authed = false
  local code, plain = self:_exchange(protocol.TYPE_AUTH, protocol.auth_payload())
  if not code then return nil, plain end
  if code ~= 0 then return nil, err_text(code) end
  local id, key = protocol.parse_auth(plain)
  if not id then return nil, key end
  self.id, self.key, self.authed = id, key, true
  return true
end

--- Authenticate (also used as a reachability check).
function Client:auth()
  self:_lock()
  local ok, res, err = pcall(self._auth_locked, self)
  self:_unlock()
  if not ok then return nil, tostring(res) end
  return res, err
end

--- Run an RM command. Returns data or nil, err, device_error_code.
function Client:command(command, data)
  self:_lock()
  local ok, res, err, code = pcall(function()
    local last_err
    for _ = 1, 2 do
      if not self.authed then
        local a_ok, a_err = self:_auth_locked()
        if not a_ok then return nil, a_err end
      end
      local c, plain = self:_exchange(protocol.TYPE_CMD, protocol.rm_payload(self.framing, command, data))
      if not c then
        self.authed = false -- timeout or garbage: re-authenticate on the next try
        last_err = plain
      elseif c == 0 then
        return protocol.rm_response(self.framing, plain)
      elseif AUTH_ERRORS[c] then
        self.authed = false
        last_err = err_text(c)
      else
        return nil, err_text(c), c
      end
    end
    return nil, last_err
  end)
  self:_unlock()
  if not ok then return nil, tostring(res) end
  return res, err, code
end

function Client:send_code(code)
  local res, err = self:command(CMD.SEND, code)
  if res == nil then return nil, err end
  return true
end

function Client:enter_learning() return self:command(CMD.ENTER_LEARNING) end
function Client:check_data() return self:command(CMD.CHECK_DATA) end
function Client:sweep_frequency() return self:command(CMD.SWEEP_FREQUENCY) end
function Client:cancel_sweep() return self:command(CMD.CANCEL_SWEEP) end

function Client:check_frequency()
  local res, err = self:command(CMD.CHECK_FREQUENCY)
  if not res then return nil, err end
  if #res < 5 then return false end
  return res:byte(1) ~= 0, protocol.u32(res, 1)
end

function Client:find_rf_packet(freq_raw)
  local data = ""
  if freq_raw and freq_raw > 0 then
    data = string.char(freq_raw & 0xFF, (freq_raw >> 8) & 0xFF, (freq_raw >> 16) & 0xFF, (freq_raw >> 24) & 0xFF)
  end
  return self:command(CMD.FIND_RF_PACKET, data)
end

-- Poll check_data until a code arrives. `should_stop()` lets the caller cancel.
local function wait_for_code(self, timeout, should_stop)
  local deadline = self.socket.gettime() + timeout
  while self.socket.gettime() < deadline do
    if should_stop and should_stop() then return nil, "cancelled" end
    self.socket.sleep(1)
    local data = self:check_data()
    if data and #data > 0 then return data end
  end
  return nil, "nothing received within " .. timeout .. "s"
end

--- Learn an IR code. Returns the raw code or nil, err.
function Client:learn_ir(timeout, should_stop)
  local ok, err = self:enter_learning()
  if ok == nil then return nil, err end
  return wait_for_code(self, timeout or 30, should_stop)
end

--- Learn an RF code (RM Pro models).
-- `frequency` (MHz, e.g. 433.92) skips the frequency sweep: the Broadlink listens on that
-- frequency straight away and one short press is enough. Without it the Broadlink first sweeps
-- for the remote's frequency, which needs the button held down until it locks on.
-- `on_phase("hold"|"press", freq_raw)` reports progress.
function Client:learn_rf(timeout, should_stop, on_phase, frequency)
  timeout = timeout or 30
  local freq
  if frequency and frequency > 0 then
    freq = math.floor(frequency * 1000 + 0.5)
  else
    local ok, err = self:sweep_frequency()
    if ok == nil then return nil, err end
    if on_phase then on_phase("hold") end

    local last_err
    local deadline = self.socket.gettime() + timeout
    while self.socket.gettime() < deadline do
      if should_stop and should_stop() then
        self:cancel_sweep()
        return nil, "cancelled"
      end
      self.socket.sleep(1)
      local found, raw = self:check_frequency()
      if found then
        freq = raw
        break
      elseif found == nil and raw ~= last_err then
        last_err = raw
        if self.log then self.log.warn("broadlink: frequency check failed: " .. tostring(raw)) end
      end
    end
    if not freq then
      self:cancel_sweep()
      return nil, "no RF frequency detected within " .. timeout .. "s" .. (last_err and (" (" .. last_err .. ")") or "")
    end
    if self.log then self.log.info(string.format("broadlink: RF frequency found: %.2f MHz", freq / 1000)) end
  end

  if on_phase then on_phase("press", freq) end
  local ok, err = self:find_rf_packet(freq)
  if ok == nil then return nil, "could not start RF capture: " .. tostring(err) end
  local code, werr = wait_for_code(self, timeout, should_stop)
  if not code then self:cancel_sweep() end -- leave learning mode
  return code, werr
end

M.Client = Client
M.codec = codec
return M
