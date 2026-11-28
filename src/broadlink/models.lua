-- Broadlink RM device types (from python-broadlink 0.19).
-- framing: "legacy" = RM mini 3 / RM pro (old firmware), "rm4" = RM4 and RM mini 3 (new firmware).

local M = {}

local function add(t, framing, rf, ids)
  for id, name in pairs(ids) do
    t[id] = { name = name, framing = framing, rf = rf }
  end
end

local TYPES = {}

add(TYPES, "legacy", false, {
  [0x2737] = "RM mini 3", [0x278F] = "RM mini", [0x27B7] = "RM mini 3", [0x27C2] = "RM mini 3",
  [0x27C7] = "RM mini 3", [0x27CC] = "RM mini 3", [0x27CD] = "RM mini 3", [0x27D0] = "RM mini 3",
  [0x27D1] = "RM mini 3", [0x27D3] = "RM mini 3", [0x27DC] = "RM mini 3", [0x27DE] = "RM mini 3",
})

add(TYPES, "legacy", true, {
  [0x2712] = "RM pro/pro+", [0x272A] = "RM pro", [0x273D] = "RM pro", [0x277C] = "RM home",
  [0x2783] = "RM home", [0x2787] = "RM pro", [0x278B] = "RM plus", [0x2797] = "RM pro+",
  [0x279D] = "RM pro+", [0x27A1] = "RM plus", [0x27A6] = "RM plus", [0x27A9] = "RM pro+",
  [0x27C3] = "RM pro+",
})

add(TYPES, "rm4", false, {
  [0x5F36] = "RM mini 3", [0x6507] = "RM mini 3", [0x6508] = "RM mini 3",
  [0x51DA] = "RM4 mini", [0x5209] = "RM4 TV mate", [0x520C] = "RM4 mini", [0x520D] = "RM4C mini",
  [0x5211] = "RM4C mate", [0x5212] = "RM4 TV mate", [0x5216] = "RM4 mini", [0x521C] = "RM4 mini",
  [0x6070] = "RM4C mini", [0x610E] = "RM4 mini", [0x610F] = "RM4C mini", [0x62BC] = "RM4 mini",
  [0x62BE] = "RM4C mini", [0x6364] = "RM4S", [0x648D] = "RM4 mini", [0x6539] = "RM4C mini",
  [0x653A] = "RM4 mini",
})

add(TYPES, "rm4", true, {
  [0x520B] = "RM4 pro", [0x5213] = "RM4 pro", [0x5218] = "RM4C pro", [0x6026] = "RM4 pro",
  [0x6184] = "RM4C pro", [0x61A2] = "RM4 pro", [0x649B] = "RM4 pro", [0x653C] = "RM4 pro",
})

M.TYPES = TYPES

--- Look up a device type. Returns nil for devices that are not RM remotes.
function M.lookup(devtype)
  return TYPES[devtype]
end

return M
