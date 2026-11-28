-- SmartThings Edge LAN driver for Broadlink RM IR/RF blasters.
--
-- Parent device: the Broadlink itself, with "Learn IR code" / "Learn RF code" switches.
-- Each learned code becomes a child device that is a Button, an On/Off switch or a Bulb
-- (on/off plus Color 1-3 and Mode 1-3 buttons), chosen per device in its settings.

local Driver = require "st.driver"
local capabilities = require "st.capabilities"
local log = require "log"
local cosock = require "cosock"
local socket = cosock.socket

local client_lib = require "broadlink.client"
local codec = require "broadlink.codec"
local models = require "broadlink.models"

pcall(function() math.randomseed(os.time()) end)

local PROFILES = {
  hub_rf = "broadlink-rm-ir-rf",
  hub_ir = "broadlink-rm-ir",
  button = "broadlink-code-button",
  switch = "broadlink-code-switch",
  bulb = "broadlink-code-bulb",
}

-- Bulb buttons (momentary components), each with its own learnable code.
local BULB_BUTTONS = {
  color1 = "Color 1", color2 = "Color 2", color3 = "Color 3",
  mode1 = "Mode 1", mode2 = "Mode 2", mode3 = "Mode 3",
}
local LEARN_ARM_SECONDS = 60

local F = {
  IP = "ip",
  DEVTYPE = "devtype",
  NEXT_KEY = "next_child",
  PENDING = "pending_", -- .. child key, on the parent until the child is added
  CODE_ON = "code_on",
  CODE_OFF = "code_off",
  KIND = "kind",
  RF_FREQ = "rf_freq", -- RF frequency (kHz, e.g. 433920) this device's remote was learned on
  INIT = "init_done",
}

local discovered = {} -- mac_hex -> hello info, bridges discovery and the `added` event
local clients = {}    -- parent device id -> broadlink client
local learning = {}   -- device id .. "/" .. component -> { cancel = bool }
local armed = {}      -- bulb device id -> token while "Learn a code" waits for a control tap

local switch_on = capabilities.switch.switch.on
local switch_off = capabilities.switch.switch.off

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function is_child(device)
  return device.parent_assigned_child_key ~= nil
end

--- device:get_field() returns *no value at all* (not nil) for a missing field, so
--- passing it straight into a C function such as tonumber() raises
--- "bad argument #1 (value expected)". This wrapper always returns exactly one value.
local function field(device, name)
  local value = device:get_field(name)
  return value
end

local function pref(device, name)
  return device.preferences and device.preferences[name]
end

local function emit_switch(device, component_id, on)
  local comp = device.profile.components[component_id]
  if comp then
    device:emit_component_event(comp, on and switch_on() or switch_off())
  end
end

local function ensure_off_state(device, component_id)
  local comp = device.profile.components[component_id]
  if comp and device:get_latest_state(component_id, capabilities.switch.ID, capabilities.switch.switch.NAME) == nil then
    device:emit_component_event(comp, switch_off())
  end
end

local function children_of(driver, parent)
  local list = {}
  for _, d in ipairs(driver:get_devices()) do
    if d.parent_device_id == parent.id then list[#list + 1] = d end
  end
  return list
end

local function set_online(driver, parent, online)
  if parent:get_field("online_state") == online then return end
  parent:set_field("online_state", online)
  local devices = children_of(driver, parent)
  devices[#devices + 1] = parent
  for _, d in ipairs(devices) do
    if online then d:online() else d:offline() end
  end
end

local function manual_ip(device)
  local ip = pref(device, "ipAddress")
  if type(ip) == "string" then
    ip = ip:match("^%s*(%d+%.%d+%.%d+%.%d+)%s*$")
    if ip then return ip end
  end
  return nil
end

local function model_for(devtype)
  return models.lookup(devtype) or { name = string.format("RM (0x%04x)", devtype or 0), framing = "rm4", rf = true }
end

--------------------------------------------------------------------------------
-- Network discovery
--------------------------------------------------------------------------------

local function hub_ip(driver)
  return driver.environment_info and driver.environment_info.hub_ipv4
end

local function broadcast_targets(driver)
  local targets = { "255.255.255.255" }
  local a, b, c = (hub_ip(driver) or ""):match("^(%d+)%.(%d+)%.(%d+)%.%d+$")
  if a then targets[#targets + 1] = string.format("%s.%s.%s.255", a, b, c) end
  return targets
end

local function sweep_targets(driver)
  local a, b, c, me = (hub_ip(driver) or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return nil end
  local targets = {}
  for i = 1, 254 do
    if tostring(i) ~= me then targets[#targets + 1] = string.format("%s.%s.%s.%d", a, b, c, i) end
  end
  return targets
end

--- Find Broadlink devices. opts: mac (stop when found), ip (unicast only), timeout
local function scan(driver, opts)
  opts = opts or {}
  local base = { socket = socket, local_ip = hub_ip(driver), log = log, stop_on_mac = opts.mac }
  if opts.ip then
    base.targets, base.timeout = { opts.ip }, opts.timeout or 3
    return client_lib.discover(base) or {}
  end
  base.targets, base.timeout = broadcast_targets(driver), opts.timeout or 3
  local found = client_lib.discover(base) or {}
  local wanted_seen = false
  for _, f in ipairs(found) do if f.mac_hex == opts.mac then wanted_seen = true end end
  if #found == 0 or (opts.mac and not wanted_seen) then
    -- broadcast may be filtered: probe each address of the hub's /24 once
    local targets = sweep_targets(driver)
    if targets then
      base.targets, base.timeout, base.send_once = targets, 3, true
      for _, f in ipairs(client_lib.discover(base) or {}) do found[#found + 1] = f end
    end
  end
  return found
end

local function find_by_mac(driver, device)
  local ip = manual_ip(device)
  for _, info in ipairs(scan(driver, { mac = device.device_network_id, ip = ip })) do
    if info.mac_hex == device.device_network_id then return info end
  end
  return nil
end

local function store_info(device, info)
  if info.ip then device:set_field(F.IP, info.ip, { persist = true }) end
  if info.devtype then device:set_field(F.DEVTYPE, info.devtype, { persist = true }) end
end

--------------------------------------------------------------------------------
-- Client management
--------------------------------------------------------------------------------

local function get_client(driver, parent)
  local c = clients[parent.id]
  if c then return c end
  local devtype = parent:get_field(F.DEVTYPE)
  if not devtype then
    local info = discovered[parent.device_network_id] or find_by_mac(driver, parent)
    if not info then return nil, "Broadlink not found on the network" end
    store_info(parent, info)
    devtype = info.devtype
  end
  local mac_raw = codec.fromhex(parent.device_network_id)
  if not mac_raw or #mac_raw ~= 6 then return nil, "invalid device network id" end
  c = client_lib.new({
    socket = socket,
    ip = manual_ip(parent) or parent:get_field(F.IP),
    mac_raw = mac_raw:reverse(),
    devtype = devtype,
    framing = model_for(devtype).framing,
    timeout = 4,
    log = log,
  })
  clients[parent.id] = c
  return c
end

--- Run `fn(client)`; if the device does not answer, look for it again (its IP may have changed).
local function with_client(driver, parent, fn)
  local c, err = get_client(driver, parent)
  if not c then
    log.warn(string.format("[%s] %s", parent.label, err))
    return nil, err
  end
  local res, e1, code = fn(c)
  if res == nil and (e1 == "timeout" or e1 == "device IP unknown") then
    local info = find_by_mac(driver, parent)
    if info and info.ip then
      log.info(string.format("[%s] found at %s (was %s)", parent.label, info.ip, tostring(c.ip)))
      c.ip, c.authed = info.ip, false
      store_info(parent, info)
      res, e1, code = fn(c)
    end
  end
  if res == nil and (e1 == "timeout" or e1 == "device IP unknown") then
    set_online(driver, parent, false)
  elseif res ~= nil then
    set_online(driver, parent, true)
  end
  return res, e1, code
end

--------------------------------------------------------------------------------
-- Learning
--------------------------------------------------------------------------------

local function parent_of(driver, device)
  if is_child(device) then return driver:get_device_info(device.parent_device_id) end
  return device
end

--- RF frequency (MHz) to learn on, or nil to let the Broadlink sweep for it.
--- A learned device reuses the frequency its first RF code was found on, so its other
--- buttons only need one short press.
local function rf_frequency(parent, device)
  local v = device and pref(device, "rfFrequency")
  if v == "auto" then return nil end
  if v ~= "f433" and v ~= "f315" then
    local stored = device and tonumber(field(device, F.RF_FREQ))
    if stored and stored > 0 then return stored / 1000 end
    v = pref(parent, "rfFrequency")
  end
  if v == "f433" then return 433.92 end
  if v == "f315" then return 315.0 end
  return nil -- auto-detect
end

--- What a learned device should learn next: "rf" or "ir".
local function device_kind(device)
  local kind = device:get_field(F.KIND)
  if kind == "ir" or kind == "rf" then return kind end
  if tonumber(field(device, F.RF_FREQ)) then return "rf" end
  -- older versions saved "unknown" for RF codes starting 0xB1: look at the code itself
  local b64 = device:get_field(F.CODE_ON)
  local learned = b64 and codec.code_kind(codec.b64decode(b64))
  if learned == "ir" or learned == "rf" then
    device:set_field(F.KIND, learned, { persist = true })
    return learned
  end
  for _, name in ipairs({ "codeOverride", "codeOffOverride" }) do
    local raw = codec.parse_user_code(pref(device, name))
    if raw then return codec.code_kind(raw) end
  end
  return "ir"
end

--- Kind of a freshly learned code: from its type byte, else from how it was learned.
local function learned_kind(code, learned_as)
  local k = codec.code_kind(code)
  if k == "unknown" then return learned_as end
  return k
end

--- Start a background learning task. `on_code(raw, kind, rf_freq)` is called with the learned
--- code, its kind ("ir"/"rf") and, for RF, the frequency it was captured on (kHz).
local function start_learning(driver, device, component_id, kind, on_code)
  local key = device.id .. "/" .. component_id
  if learning[key] then return end
  local parent = parent_of(driver, device)
  if not parent then
    log.error("parent Broadlink not found")
    emit_switch(device, component_id, false)
    return
  end
  if kind == "rf" and not model_for(field(parent, F.DEVTYPE)).rf then
    log.warn(string.format("[%s] this model has no RF transmitter, learning IR instead", parent.label))
    kind = "ir"
  end

  local state = { cancel = false }
  learning[key] = state
  emit_switch(device, component_id, true)

  cosock.spawn(function()
    local timeout = tonumber(pref(parent, "learnTimeout")) or 30
    local stop = function() return state.cancel end
    local fixed = kind == "rf" and rf_frequency(parent, is_child(device) and device or nil) or nil
    local captured_freq
    if kind == "rf" and not fixed then
      log.info(string.format("[%s] RF learning: press and HOLD the remote button until it is detected...", parent.label))
    elseif kind == "ir" then
      log.info(string.format("[%s] IR learning: point the remote at the Broadlink and press the button", parent.label))
    end
    local ok, code, err = pcall(with_client, driver, parent, function(c)
      if kind == "rf" then
        return c:learn_rf(timeout, stop, function(phase, freq)
          if phase == "press" then captured_freq = freq end
          if phase == "press" and fixed then
            log.info(string.format("[%s] listening on %.2f MHz: press the remote button (a short press)",
              parent.label, freq / 1000))
          elseif phase == "press" then
            log.info(string.format("[%s] RF frequency detected: release, then press the button briefly", parent.label))
          end
        end, fixed)
      end
      return c:learn_ir(timeout, stop)
    end)
    learning[key] = nil
    emit_switch(device, component_id, false)
    if not ok then
      log.error(string.format("[%s] learning crashed: %s", device.label, tostring(code)))
    elseif code then
      local got = learned_kind(code, kind)
      log.info(string.format("[%s] learned %s code (%d bytes, type 0x%02x%s): %s", device.label, got:upper(), #code,
        code:byte(1), captured_freq and string.format(", %.2f MHz", captured_freq / 1000) or "", codec.b64encode(code)))
      if is_child(device) then
        if got == "rf" and captured_freq then device:set_field(F.RF_FREQ, captured_freq, { persist = true }) end
      end
      on_code(code, got, captured_freq)
    else
      log.warn(string.format("[%s] %s learning stopped: %s", device.label, kind:upper(),
        tostring(err or "no code received (no error from the Broadlink)")))
      if fixed and err ~= "cancelled" then
        log.info(string.format("[%s] nothing received on %.2f MHz: keep the remote close to the Broadlink and try "
          .. "again. If the frequency is wrong, set 'RF frequency' to Auto-detect in "
          .. (is_child(device) and "this device's" or "the Broadlink's") .. " settings", device.label, fixed))
      end
    end
  end, "broadlink learn " .. key)
end

local function stop_learning(device, component_id)
  local state = learning[device.id .. "/" .. component_id]
  if state then state.cancel = true else emit_switch(device, component_id, false) end
end

--- Create a child device for a code learned on the parent.
local function create_child(driver, parent, code, kind, rf_freq)
  local existing = {}
  for _, d in ipairs(children_of(driver, parent)) do existing[d.parent_assigned_child_key] = true end
  local n = math.floor(tonumber(field(parent, F.NEXT_KEY)) or 1)
  while existing["code" .. n] do n = n + 1 end
  parent:set_field(F.NEXT_KEY, n + 1, { persist = true })

  local key = "code" .. n
  parent:set_field(F.PENDING .. key, codec.b64encode(code), { persist = true })
  parent:set_field(F.PENDING .. key .. "_kind", kind, { persist = true })
  if kind == "rf" and rf_freq then parent:set_field(F.PENDING .. key .. "_freq", rf_freq, { persist = true }) end
  local label = string.format("%s code %d", kind == "rf" and "RF" or "IR", n)
  log.info(string.format("[%s] creating device '%s'", parent.label, label))
  driver:try_create_device({
    type = "EDGE_CHILD",
    label = label,
    profile = PROFILES.button,
    manufacturer = "Broadlink",
    model = kind == "rf" and "Learned RF code" or "Learned IR code",
    vendor_provided_label = label,
    parent_device_id = parent.id,
    parent_assigned_child_key = key,
  })
end

--------------------------------------------------------------------------------
-- Sending
--------------------------------------------------------------------------------

--- Device field holding the learned code for a target ("on", "off", "color1", "mode2", ...).
local function code_field(which)
  if which == "on" then return F.CODE_ON end
  if which == "off" then return F.CODE_OFF end
  return "code_" .. which
end

--- Preference that overrides the code for a target: codeOverride, codeOffOverride, codeColor1Override...
local function code_pref(which)
  if which == "on" then return "codeOverride" end
  return "code" .. which:sub(1, 1):upper() .. which:sub(2) .. "Override"
end

local function child_code(device, which)
  local pref_name = code_pref(which)
  local text = pref(device, pref_name)
  local raw, perr = codec.parse_user_code(text)
  if raw then return raw end
  if perr then log.warn(string.format("[%s] ignoring setting '%s': %s", device.label, pref_name, perr)) end
  local b64 = device:get_field(code_field(which))
  if b64 then return codec.b64decode(b64) end
  if which == "off" then return child_code(device, "on") end -- toggle-style devices: same code
  return nil
end

local function send_child(driver, device, which)
  local code = child_code(device, which)
  if not code then
    log.warn(string.format("[%s] no %s code yet: learn one first", device.label, BULB_BUTTONS[which] or which:upper()))
    return false
  end
  code = codec.with_repeats(code, pref(device, "repeats"))
  local parent = parent_of(driver, device)
  if not parent then
    log.error(string.format("[%s] parent Broadlink not found", device.label))
    return false
  end
  local ok, err = with_client(driver, parent, function(c) return c:send_code(code) end)
  if not ok then log.error(string.format("[%s] send failed: %s", device.label, tostring(err))) end
  return ok
end

--------------------------------------------------------------------------------
-- Capability handlers
--------------------------------------------------------------------------------

local function is_bulb(device)
  return device.profile.components.learn ~= nil and device.profile.components.color1 ~= nil
end

local function disarm(device)
  armed[device.id] = nil
  if not learning[device.id .. "/learn"] then emit_switch(device, "learn", false) end
end

--- Bulb "Learn a code" switch turned on: the next control tapped learns its code.
local function arm_learning(device)
  local token = {}
  armed[device.id] = token
  emit_switch(device, "learn", true)
  log.info(string.format("[%s] learn mode: tap the control to learn (ON, OFF, a color or a mode) within %d s",
    device.label, LEARN_ARM_SECONDS))
  device.thread:call_with_delay(LEARN_ARM_SECONDS, function()
    if armed[device.id] == token then
      log.info(string.format("[%s] learn mode timed out", device.label))
      disarm(device)
    end
  end)
end

--- If the bulb is in learn mode, learn the code for `which` and return true.
local function learn_if_armed(driver, device, which)
  if not armed[device.id] then return false end
  armed[device.id] = nil
  local name = BULB_BUTTONS[which] or which:upper()
  log.info(string.format("[%s] learning the %s code", device.label, name))
  start_learning(driver, device, "learn", device_kind(device), function(code, kind)
    device:set_field(code_field(which), codec.b64encode(code), { persist = true })
    if which == "on" then device:set_field(F.KIND, kind, { persist = true }) end
    log.info(string.format("[%s] %s code saved", device.label, name))
  end)
  return true
end

local function handle_switch(driver, device, command, on)
  local comp = command.component
  if not is_child(device) then
    -- parent: learning switches
    if comp == "learnIr" or comp == "learnRf" then
      if on then
        start_learning(driver, device, comp, comp == "learnRf" and "rf" or "ir", function(code, kind, rf_freq)
          create_child(driver, device, code, kind, rf_freq)
        end)
      else
        stop_learning(device, comp)
      end
    end
    return
  end

  if is_bulb(device) then
    if comp == "learn" then
      if on then
        arm_learning(device)
      elseif learning[device.id .. "/learn"] then
        stop_learning(device, "learn")
      else
        disarm(device)
      end
      return
    end
    if comp == "main" and learn_if_armed(driver, device, on and "on" or "off") then
      -- keep the light's shown state: this tap was for learning, nothing was sent
      local previous = device:get_latest_state("main", capabilities.switch.ID, capabilities.switch.switch.NAME)
      emit_switch(device, "main", previous == "on")
      return
    end
  end

  local kind = device_kind(device)
  if comp == "relearn" or comp == "learnOn" or comp == "learnOff" then
    if not on then return stop_learning(device, comp) end
    local field = comp == "learnOff" and F.CODE_OFF or F.CODE_ON
    start_learning(driver, device, comp, kind, function(code, got)
      device:set_field(field, codec.b64encode(code), { persist = true })
      if field == F.CODE_ON then device:set_field(F.KIND, got, { persist = true }) end
    end)
    return
  end

  -- main component
  if device.profile.components.learnOn or is_bulb(device) then
    -- On/Off switch and Bulb profiles
    local previous = device:get_latest_state("main", capabilities.switch.ID, capabilities.switch.switch.NAME)
    if send_child(driver, device, on and "on" or "off") then
      emit_switch(device, "main", on)
    else
      emit_switch(device, "main", previous == "on")
    end
  else
    -- Button profile: "on" sends the code and springs back to off (voice assistants / routines)
    if on then
      send_child(driver, device, "on")
      emit_switch(device, "main", true)
      device.thread:call_with_delay(1, function() emit_switch(device, "main", false) end)
    else
      emit_switch(device, "main", false)
    end
  end
end

local function handle_push(driver, device, command)
  if not is_child(device) then return end
  local comp = command.component
  if BULB_BUTTONS[comp] then
    if not learn_if_armed(driver, device, comp) then send_child(driver, device, comp) end
    return
  end
  send_child(driver, device, "on")
end

local function handle_refresh(driver, device, command)
  if is_child(device) then return end
  clients[device.id] = nil
  local ok, err = with_client(driver, device, function(c) return c:auth() end)
  if ok then
    log.info(string.format("[%s] connected at %s", device.label, tostring(clients[device.id] and clients[device.id].ip)))
  else
    log.warn(string.format("[%s] not reachable: %s", device.label, tostring(err)))
  end
end

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

local function init_states(device)
  for id, _ in pairs(device.profile.components) do
    if device:supports_capability_by_id(capabilities.switch.ID, id) then
      ensure_off_state(device, id)
    end
  end
end

local function parent_init(driver, device)
  local info = discovered[device.device_network_id]
  if info then store_info(device, info) end
  init_states(device)

  cosock.spawn(function()
    local ok, err = with_client(driver, device, function(c) return c:auth() end)
    if ok then
      log.info(string.format("[%s] ready (%s at %s)", device.label, model_for(field(device, F.DEVTYPE)).name,
        tostring(clients[device.id] and clients[device.id].ip)))
    else
      log.warn(string.format("[%s] not reachable yet: %s%s", device.label, tostring(err),
        (info and info.locked) and " (the device is LOCKED: unlock it in the Broadlink app)" or ""))
    end
  end, "broadlink init " .. device.id)

  -- Firmware >= v53 reboots when it cannot reach the cloud unless pinged every ~2 minutes.
  device.thread:call_on_schedule(110, function()
    local c = clients[device.id]
    if c and c.ip then client_lib.ping(socket, c.ip) end
  end, "broadlink ping")
end

local function child_init(driver, device)
  if not device:get_field(F.CODE_ON) then
    local parent = driver:get_device_info(device.parent_device_id)
    local key = F.PENDING .. tostring(device.parent_assigned_child_key)
    local pending = parent and parent:get_field(key)
    if pending then
      device:set_field(F.CODE_ON, pending, { persist = true })
      local kind = parent:get_field(key .. "_kind")
      if kind ~= "ir" and kind ~= "rf" then kind = codec.code_kind(codec.b64decode(pending)) end
      device:set_field(F.KIND, kind, { persist = true })
      parent:set_field(key, nil, { persist = true })
      parent:set_field(key .. "_kind", nil, { persist = true })
      local freq = parent:get_field(key .. "_freq")
      if freq then
        device:set_field(F.RF_FREQ, freq, { persist = true })
        parent:set_field(key .. "_freq", nil, { persist = true })
      end
    end
  end
  init_states(device)
  device:online()
end

local function device_init(driver, device)
  if device:get_field(F.INIT) then return end
  device:set_field(F.INIT, true)
  if is_child(device) then child_init(driver, device) else parent_init(driver, device) end
end

local function device_added(driver, device)
  device_init(driver, device)
end

local function device_removed(driver, device)
  clients[device.id] = nil
  armed[device.id] = nil
  for key, state in pairs(learning) do
    if key:sub(1, #device.id + 1) == device.id .. "/" then state.cancel = true end
  end
end

local function info_changed(driver, device, event, args)
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  if is_child(device) then
    local wanted = PROFILES[pref(device, "controlType") or "button"] or PROFILES.button
    local current = is_bulb(device) and PROFILES.bulb
      or (device.profile.components.learnOn and PROFILES.switch) or PROFILES.button
    if wanted ~= current then
      log.info(string.format("[%s] switching to %s", device.label, wanted))
      armed[device.id] = nil
      device:try_update_metadata({ profile = wanted })
      -- The new profile is not applied yet: its components (Learn ON/OFF code, bulb
      -- buttons...) only exist on the infoChanged event that follows, which initialises them.
      return
    end
  elseif old.ipAddress ~= pref(device, "ipAddress") then
    local ip = manual_ip(device)
    if ip then device:set_field(F.IP, ip, { persist = true }) end
    clients[device.id] = nil
  end
  init_states(device)
end

--------------------------------------------------------------------------------
-- Discovery ("Scan for nearby devices")
--------------------------------------------------------------------------------

local function discovery_handler(driver, _, should_continue)
  local existing_devices, handled = {}, {}
  for _, d in ipairs(driver:get_devices()) do
    if not is_child(d) then existing_devices[d.device_network_id] = d end
  end
  log.info("Broadlink discovery started")
  while should_continue() do
    for _, info in ipairs(scan(driver, { timeout = 3 })) do
      local model = models.lookup(info.devtype)
      local existing = existing_devices[info.mac_hex]
      if existing then
        -- already added: just keep its IP up to date
        if existing:get_field(F.IP) ~= info.ip and not manual_ip(existing) then
          store_info(existing, info)
          if clients[existing.id] then clients[existing.id].ip = info.ip end
        end
      elseif handled[info.mac_hex] then
        -- creation already requested during this scan
      elseif not model then
        log.info(string.format("ignoring Broadlink device type 0x%04x at %s (not an RM remote)", info.devtype, info.ip))
        handled[info.mac_hex] = true
      else
        handled[info.mac_hex] = true
        discovered[info.mac_hex] = info
        if info.locked then
          log.warn(string.format("%s at %s is LOCKED: unlock it in the Broadlink app or it cannot be controlled",
            model.name, info.ip))
        end
        log.info(string.format("creating %s '%s' at %s", model.name, info.name, info.ip))
        driver:try_create_device({
          type = "LAN",
          device_network_id = info.mac_hex,
          label = info.name ~= "" and ("Broadlink " .. info.name) or ("Broadlink " .. model.name),
          profile = model.rf and PROFILES.hub_rf or PROFILES.hub_ir,
          manufacturer = "Broadlink",
          model = model.name,
          vendor_provided_label = model.name,
        })
      end
    end
  end
  log.info("Broadlink discovery stopped")
end

--------------------------------------------------------------------------------

local driver = Driver("broadlink-rm", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    removed = device_removed,
    infoChanged = info_changed,
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = function(d, dev, cmd) handle_switch(d, dev, cmd, true) end,
      [capabilities.switch.commands.off.NAME] = function(d, dev, cmd) handle_switch(d, dev, cmd, false) end,
    },
    [capabilities.momentary.ID] = {
      [capabilities.momentary.commands.push.NAME] = handle_push,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },
  },
})

driver:run()
