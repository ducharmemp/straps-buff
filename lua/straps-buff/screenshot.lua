local M = {}
local sessions = require("straps-buff.session")
local token = { type = "string", minLength = 1, maxLength = 128 }
M.spec = { name = "buff_screenshot", capability = "agent_tool",
  schema = { type = "object", required = { "target" }, additionalProperties = false, properties = {
    target = { type = "object", additionalProperties = false, required = { "browser", "tab", "document" },
      properties = { browser = token, tab = token, document = token } },
  } },
  doc = "Suggest a browser viewport PNG to the human using the browser, tab and document tokens from a snapshot. Does not capture, stage or send an image. The human must select the document and approve sending separately.",
  source = 'return require("straps-buff.screenshot").suggest',
}

local function session(bufnr)
  local api = require("buff.api")
  assert(api.features and api.features.screenshot == true, "straps-buff: screenshot feature unavailable")
  local s = sessions.get(bufnr, api)
  local generation = assert(s.client:generation(), "straps-buff: browser generation unavailable")
  sessions.generation(generation)
  return s, generation
end

local function current(s, target, generation)
  if s.released or s.client:generation() ~= generation then return false end
  local ok, valid = pcall(s.client.screenshot_target_valid, s.client, target)
  return ok and valid == true
end

function M.suggest(input, ctx)
  assert(type(input) == "table" and type(input.target) == "table" and vim.tbl_count(input) == 1
    and vim.tbl_count(input.target) == 3, "straps-buff: expected only target.browser, tab and document")
  local s, generation = session(ctx.bufnr)
  local target = {}
  for _, key in ipairs({ "browser", "tab", "document" }) do target[key] = s:resolve(input.target[key], key) end
  assert(current(s, target, generation), "straps-buff: snapshot expired")
  return sessions.encode({ suggested = input.target, instruction = "To capture, run :StrapsCaptureBrowser and choose the document. Nothing has been captured or sent." })
end

function M.capture(bufnr, done, valid)
  local s, generation = session(bufnr)
  local client = s.client
  local tabs = client:inspect({ kind = "tabs" })
  local choices = {}
  for _, row in ipairs(tabs.tabs) do
    local target = { browser = tabs.browser, tab = row.tab }
    local snapshot = client:inspect({ kind = "snapshot", target = target })
    if snapshot then
      target.document = snapshot.document
      if current(s, target, generation) then
        local label = s:store("tab", target.tab, true) .. " / " .. s:store("document", target.document, true)
        local title = tostring(row.title or ""):sub(1, 80):gsub("[^ -~]", "?")
        choices[#choices + 1] = { target = target, label = label, display = label .. " " .. title }
      end
    end
  end
  if #choices == 0 then return done(nil, "No current browser snapshot; take a Buff snapshot first") end
  local op, stopped
  local function cancel()
    stopped = true
    if op then client:discard_screenshot(op.id); op.cancel_observation() end
  end
  vim.ui.select(choices, { prompt = "Choose browser document to capture:", format_item = function(item) return item.display end }, function(choice)
    if stopped then return end
    if not choice then return done(nil, "No document selected") end
    local function guard() return not stopped and current(s, choice.target, generation) end
    if not valid() then return done(nil, "Browser capture request expired") end
    if not guard() then return done(nil, "Browser document expired") end
    local ok, handle = pcall(client.submit, client, { action = "screenshot", target = choice.target }, vim.schedule_wrap(function(record)
      if stopped then return end
      if not op or record.outcome ~= "succeeded" or not valid() or not guard() then
        if op then client:discard_screenshot(op.id) end
        return done(nil, "Browser capture failed or document expired")
      end
      local bytes = client:take_screenshot(op.id)
      if type(bytes) ~= "string" then return done(nil, "Browser screenshot expired") end
      done(bytes, nil, guard, choice.label)
    end))
    if not ok or not handle then return done(nil, "Browser capture unavailable") end
    op = handle
  end)
  return cancel
end

return M
