local M = {}
local installed = {}

function M.setup(options)
  assert(options == nil or type(options) == "table", "straps-buff: setup options must be a table")
  options = options or {}
  for key in pairs(options) do
    if key ~= "screenshot" then vim.notify("straps-buff: unknown option " .. tostring(key), vim.log.levels.WARN) end
  end
  assert(options.screenshot == nil or type(options.screenshot) == "boolean", "straps-buff: screenshot must be boolean")
  local ok, api = pcall(require, "buff.api")
  assert(ok, "straps-buff: Buff API v1 is required; install the compatible Buff revision before setup")
  assert(type(api.version) == "function" and api.version() == 1 and type(api.client) == "function",
    "straps-buff: incompatible Buff API; expected version 1 with client()")
  local found, registry = pcall(require, "straps.registry")
  assert(found and type(registry.define) == "function" and type(registry.get) == "function",
    "straps-buff: Straps registry is required; install Straps before setup")
  assert(registry.active_scope() == nil, "straps-buff: setup must run from trusted configuration outside a Straps session")
  assert(registry.get("fn.capability"), "straps-buff: Straps setup must run before adapter setup")
  local available = api.features or {}
  local specs = vim.tbl_filter(function(spec) return spec.feature == nil or available[spec.feature] == true end,
    require("straps-buff.tools").specs)
  local screenshot
  if options.screenshot then
    screenshot = require("straps-buff.screenshot")
    assert(api.features and api.features.screenshot == true, "straps-buff: Buff screenshot feature required")
    local has_images, images = pcall(require, "straps.images")
    assert(has_images and type(images.register_command) == "function", "straps-buff: Straps image command registration required")
    specs[#specs + 1] = screenshot.spec
  end
  local targets = registry.get("fn.browser_targets")
  assert(not targets or (installed["fn.browser_targets"] and vim.deep_equal(targets, installed["fn.browser_targets"])),
    "straps-buff: registry collision at fn.browser_targets")
  for _, spec in ipairs(specs) do
    local name = "tool." .. spec.name
    local existing = registry.get(name)
    if existing then
      assert(installed[name] and vim.deep_equal(existing, installed[name]), "straps-buff: registry collision at " .. name)
    else
      assert(not installed[name], "straps-buff: registered tool was removed: " .. name)
    end
  end
  if screenshot and not installed["tool.buff_screenshot"] then
    require("straps.images").register_command("StrapsCaptureBrowser", "browser", screenshot.capture)
  end
  if registry.add_category and not vim.tbl_contains(registry.call("fn.capability"), "browser") then
    registry.add_category("browser")
  end
  if not vim.tbl_contains(registry.call("fn.capability"), "browser") then
    registry.define({ name = "fn.capability", kind = "fn",
      doc = "Delegate tool classification and add the browser grantable category.",
      source = [==[
local base = require("straps.registry").bind("fn.capability")
return function(name, input)
  if name ~= nil then return base(name, input) end
  local categories = vim.list_extend({}, base())
  if not vim.tbl_contains(categories, "browser") then categories[#categories + 1] = "browser" end
  return categories
end
]==],
    }, { scope = "global" })
  end
  for _, spec in ipairs(specs) do
    local name = "tool." .. spec.name
    if not installed[name] then
      registry.define({ name = name, kind = "tool", capability = spec.capability, doc = spec.doc,
        input_schema = spec.schema,
        source = spec.source or ('return function(input, ctx) return require("straps-buff.tools").call(%q, input, ctx) end'):format(spec.name),
      }, { scope = "global" })
      installed[name] = registry.get(name)
    end
  end
  if not installed["fn.browser_targets"] then
    registry.define({ name = "fn.browser_targets", kind = "fn",
      doc = "(bufnr, input, name) -> { tab = { handle, url, title, current }?, node = { handle, role, name, url }?,"
        .. " nodes = { { handle, role, name, url } }? } or nil, from this session's cached Buff state. name is the tool"
        .. " the input belongs to; without it only input.target is read.",
      source = 'return function(bufnr, input, name) return require("straps-buff.session").targets(bufnr, input, name) end',
    }, { scope = "global" })
    installed["fn.browser_targets"] = registry.get("fn.browser_targets")
  end
  return M
end

return M
