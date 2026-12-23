local MARK_BYTES = 32

return function(value, bytes)
  if type(value) ~= "string" then return nil end
  if #value <= bytes then return value end
  local kept = bytes - MARK_BYTES
  while kept > 0 and vim.str_utf_start(value, kept + 1) ~= 0 do kept = kept - 1 end
  return ("%s (%d more bytes)"):format(value:sub(1, kept), #value - kept)
end
