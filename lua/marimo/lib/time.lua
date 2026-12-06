local M = {}

--- Seconds since the Unix epoch for a UTC calendar time.
function M.epoch(year, month, day, hour, minute, second)
  local y = month <= 2 and year - 1 or year
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (month + (month > 2 and -3 or 9)) + 2) / 5) + day - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400 + hour * 3600 + minute * 60 + second
end

--- Read an RFC 3339 timestamp, including fractional seconds and its UTC offset.
---@param stamp string?
---@return number? seconds
function M.parse(stamp)
  if not stamp then return end
  local y, m, d, h, min, s, zone = stamp:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt](%d%d):(%d%d):(%d%d%.?%d*)(.+)$")
  if not y then return end
  local offset = 0
  if zone:upper() ~= "Z" then
    local sign, hours, minutes = zone:match("^([+-])(%d%d):(%d%d)$")
    if not sign then return end
    offset = (tonumber(hours) * 3600 + tonumber(minutes) * 60) * (sign == "+" and 1 or -1)
  end
  return M.epoch(tonumber(y), tonumber(m), tonumber(d), tonumber(h), tonumber(min), tonumber(s)) - offset
end

return M
