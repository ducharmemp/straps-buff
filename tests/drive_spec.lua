require("straps").setup({})
local tools = require("straps-buff.tools")
local drive = require("straps-buff.drive")
local sessions = require("straps-buff.session")
local assertion = 0
local function check(value, message)
  assertion = assertion + 1
  if tonumber(vim.env.STRAPS_BUFF_INVERT) == assertion then
    value, message = not value, "COUNTERFACTUAL=" .. assertion .. ": " .. message
  end
  assert(value, message)
end
teardown(function() print("ASSERTIONS=" .. assertion) end)

local browser, tab, other_tab = {}, {}, {}
local mock, buffer, context
local nodes = setmetatable({}, { __index = function(t, key) local value = {}; rawset(t, key, value); return value end })

local function row(name, fields)
  return vim.tbl_extend("force", { node = nodes[name], name = name, role = "StaticText", depth = 1 }, fields or {})
end

local function fixture_rows()
  return {
    row("Site", { role = "RootWebArea", depth = 0, url = "https://site.test/a" }),
    row("Welcome", { role = "heading", level = 1 }),
    row("Welcome text", { name = "Welcome", depth = 2 }),
    row("label", { role = "LabelText", name = "" }),
    row("Name label", { name = "Name ", depth = 2 }),
    row("Name", { role = "textbox", kind = "text", value = "old", editable = true, depth = 2 }),
    row("Name value", { name = "old", depth = 3 }),
    row("Choice", { role = "combobox", kind = "select", value = "Alpha", editable = true }),
    row("popup", { role = "MenuListPopup", name = "", depth = 2 }),
    row("Alpha", { role = "option", depth = 3 }),
    row("Beta", { role = "option", depth = 3 }),
    row("Save", { role = "button" }),
    row("Save text", { name = "Save", depth = 2 }),
    row("Status", { name = "Unsaved" }),
    row("Docs", { role = "link", url = "https://site.test/docs" }),
    row("External", { role = "link", url = "https://other.test/x" }),
    row("blank", { role = "group", name = "" }),
  }
end

local function default_await(start)
  local result
  start(function(value) result = value end)
  if mock.await_nil then return nil end
  return result
end

local function record(request, fields)
  local base = { id = {}, action = request.action, state = "completed", outcome = "succeeded", effect = "none" }
  return vim.tbl_extend("force", base, fields or {})
end
local function failed(request, message, code)
  return record(request, { outcome = "failed", error = { code = code, message = message } })
end

before_each(function()
  mock = { calls = {}, rows = fixture_rows(), document = "doc1", status = { state = "running", browser = browser },
    tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }, results = {}, await_nil = false,
    features = { wait = true, read_text = true, submit = true, select_label = true, select_match = true, document_order = true } }
  package.loaded["buff.api"] = { version = function() return 1 end, features = mock.features, client = function()
    return {
      inspect = function(_, request)
        mock.inspected = (mock.inspected or 0) + 1
        if request.kind == "status" then
          if mock.status_error then error(mock.status_error) end
          return mock.status
        end
        if request.kind == "tabs" then
          if mock.tabs_error then error(mock.tabs_error) end
          local stopped = mock.status and mock.status.state == "stopped" and not mock.tabs_while_stopped
          if mock.tabs_stopped or stopped then return { tabs = {} } end
          return { browser = browser, tabs = mock.tabs }
        end
        if request.kind == "dialogs" then return { browser = mock.dialog_browser or browser, dialogs = mock.dialogs or {} } end
      end,
      generation = function() return mock.generation or 1 end,
      submit = function(_, request, callback)
        mock.calls[#mock.calls + 1] = request
        local scripted = mock.results[request.action]
        local value
        if type(scripted) == "function" then value = scripted(request)
        elseif scripted then value = scripted
        elseif request.action == "snapshot" then
          value = record(request, { value = { browser = browser, tab = request.target.tab, document = mock.document, rows = mock.rows } })
        elseif request.action == "new_tab" then value = record(request, { value = { tab = other_tab } })
        else value = record(request) end
        if type(value) == "table" and value.id == nil and value.outcome == nil then value = record(request, { value = value }) end
        callback(value)
        return { id = {}, cancel_observation = function() end }
      end,
      release = function() end,
      on_observation_disposed = function() return function() end end,
    }
  end }
  buffer = vim.api.nvim_create_buf(false, true)
  context = { bufnr = buffer, on_cancel = function() end, cancelled = function() return mock.cancelled == true end,
    await = default_await }
end)
after_each(function() vim.api.nvim_buf_delete(buffer, { force = true }) end)

local function call(name, input) return tools.call(name, input, context) end
local function add_late_tab(url) mock.tabs[#mock.tabs + 1] = { tab = {}, url = url, title = "Late" } end
local function forget_tabs()
  local seen = {}
  for _, listed in ipairs(mock.tabs) do seen[listed.tab] = true end
  sessions.get(buffer, package.loaded["buff.api"]).seen_tabs = seen
end
local DEAD_NOTE = "note: the click changed nothing; a form may be invalid (action=submit names the field but sends a valid form "
  .. "again, so ask the user first) or sent with no visible response; for later content or tabs, call buff_page with wait.settle"
local EDITED_NOTE = DEAD_NOTE:gsub("nothing;", "nothing outside the edited fields;")
local function actions()
  local result = {}
  for _, request in ipairs(mock.calls) do result[#result + 1] = request.action end
  return table.concat(result, ",")
end
local function lines(text) return vim.split(text, "\n", { plain = true }) end
local function page_body(page) return (page:gsub("^[^\n]*\n?", "", 1)) end
local function kept_check(request)
  local text = request.kind == "checkbox" and "checkbox state did not change" or "control value did not change"
  return failed(request, "node action failed: Error: " .. text .. "\n    at x", "javascript_exception")
end
local function stop_browser(startup_tab)
  mock.status, mock.tabs = { state = "stopped" }, {}
  mock.results.start = function(request)
    mock.status = { state = "running", browser = browser }
    mock.tabs = { { tab = startup_tab, url = "about:blank", title = "" } }
    return record(request)
  end
end
local function body_without_refs(page) return (page_body(page):gsub("%[e%d+%] ", "")) end
local function serve_text(text)
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = text() } })
  end
end
local function resume_line(offset, scope)
  return ("next: buff_read offset=%d%s with the same find, regex and context, or a narrower find"):format(offset, scope or "")
end
local CUT_LINE_FIND = [[hit\|aa\%(.*\%(.*\%(.*Z\)\@=\)\@=\)\@=]]
local function cut_note(line_start, from, after)
  return ("note: the search reached the 2 s deadline inside the line at byte %d and did not search it from byte %d; %s")
    :format(line_start, from, after or "next skips it, or narrow find")
end
local PAGE_MISS = "no line matches find or interactive; long text lines are cut, and buff_read find searches up to 262144 bytes of text"
local function searched_buffer()
  local ticks, found = {}, nil
  for _, listed in ipairs(vim.api.nvim_list_bufs()) do ticks[listed] = vim.api.nvim_buf_get_changedtick(listed) end
  call("buff_read", { find = "again" })
  for _, listed in ipairs(vim.api.nvim_list_bufs()) do
    if ticks[listed] ~= vim.api.nvim_buf_get_changedtick(listed) then found = listed end
  end
  return found
end
local function with_slow_search(slow_here, elapsed, run)
  local real_search, real_float, slow = vim.fn.searchpos, vim.fn.reltimefloat, false
  vim.fn.searchpos = function(...)
    slow = slow_here()
    return slow and { 0, 0 } or real_search(...)
  end
  vim.fn.reltimefloat = function(...) return slow and elapsed or real_float(...) end
  local ok, result = pcall(run)
  vim.fn.searchpos, vim.fn.reltimefloat = real_search, real_float
  assert(ok, result)
  return result
end
local function slow_line() return vim.api.nvim_get_current_line() == "slow" end
local function with_clock(step, run)
  local real, base, calls = vim.uv.hrtime, vim.uv.hrtime(), 0
  vim.uv.hrtime = function() calls = calls + 1; return base + calls * step end
  local ok, result = pcall(run)
  vim.uv.hrtime = real
  assert(ok, result)
  return result
end
local function has_line(text, wanted)
  for _, line in ipairs(lines(text)) do if line == wanted then return true end end
  return false
end

it("renders compact rows with refs, folding and duplicate text removal", function()
  local text = call("buff_page", {})
  local out = lines(text)
  check(out[1]:match('^%[untrusted page%] tab=b%d+:tab:%d+ url="https://site.test/a" title="Site" rows=1%-7/7$') ~= nil,
    "page header: " .. out[1])
  check(out[2] == 'heading "Welcome" level=1', "heading line and dropped heading text: " .. tostring(out[2]))
  check(out[3] == '[e1] textbox "Name" value="old"', "textbox line, label and value text dropped: " .. tostring(out[3]))
  check(out[4] == '[e2] combobox "Choice" value="Alpha" options=["Alpha","Beta"]', "options folded: " .. tostring(out[4]))
  check(out[5] == '[e3] button "Save"', "button text dropped: " .. tostring(out[5]))
  check(out[6] == 'text "Unsaved"', "free text kept: " .. tostring(out[6]))
  check(out[7] == '[e4] link "Docs" url="/docs"', "same-origin url shortened: " .. tostring(out[7]))
  check(out[8] == '[e5] link "External" url="https://other.test/x"', "external url kept: " .. tostring(out[8]))
  check(#out == 8, "root, popup and empty group dropped")
  mock.rows = { row("Some", { role = "checkbox", kind = "checkbox", checked = false, mixed = true }),
    row("Mark", { name = "a\216\156b" }) }
  local mixed = call("buff_page", {})
  check(mixed:find('] checkbox "Some" checked=mixed\n', 1, true) ~= nil, "mixed checkbox rendered: " .. mixed)
  mock.rows = { row("Search", { role = "combobox", kind = "select", depth = 1 }), row("Suggestions", { role = "listbox", depth = 2 }),
    row("Kittens", { role = "option", depth = 3 }), row("Kitten text", { name = "Kittens", depth = 4 }) }
  local listbox = call("buff_page", {})
  check(listbox:find('] option "Kittens"', 1, true) ~= nil and not listbox:find("options=", 1, true)
    and not listbox:find('text "Kittens"', 1, true),
    "ARIA listbox option gets a ref: " .. listbox)
  check(has_line(mixed, 'text "a\\u061cb"'), "Arabic letter mark escaped: " .. mixed)
end)

it("renders without document order using flat rules", function()
  mock.features.document_order = nil
  local text = call("buff_page", {})
  check(has_line(text, 'option "Alpha"') and has_line(text, 'option "Beta"'), "options listed without refs when unordered")
  check(not text:find('text "Save"', 1, true) and not text:find('text "Welcome"', 1, true),
    "text matching an actionable or heading name dropped")
  check(has_line(text, '[e2] combobox "Choice" value="Alpha"'), "combobox without folded options")
end)

it("quotes page strings so they cannot forge lines", function()
  mock.rows = {
    row("evil", { role = "button", name = 'x"\n[e9] button "pay"\226\128\168\226\128\174end\255' }),
    row("long", { role = "StaticText", name = string.rep("é", 120) }),
  }
  local text = call("buff_page", {})
  for _, line in ipairs(lines(text)) do check(not line:match("^%[e9%]"), "forged ref line present") end
  check(text:find('[e1] button "x\\"\\n[e9] button \\"pay\\"\\u2028\\u202eend\239\191\189"', 1, true) ~= nil,
    "escapes and replacement: " .. text)
  local long = lines(text)[3]
  check(#long < 180 and long:sub(-4) == '…"', "long name cut at 160 bytes: " .. long)
end)

it("filters, paginates and pages retained lines without a snapshot", function()
  local text = call("buff_page", { interactive = true, limit = 2 })
  check(lines(text)[1]:find("rows=1-2/5", 1, true) ~= nil and lines(text)[4] == "next: buff_page offset=3",
    "interactive page with continuation: " .. text)
  local before = #mock.calls
  local more = call("buff_page", { offset = 3, limit = 2 })
  check(#mock.calls == before, "offset paging dispatched a request")
  check(lines(more)[2] == '[e3] button "Save"' and lines(more)[1]:find("rows=3-4/5", 1, true) ~= nil, "offset page rows: " .. more)
  local found = call("buff_page", { find = "docs" })
  check(#lines(found) == 2 and lines(found)[2]:find("Docs", 1, true), "find filter: " .. found)
  mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  local other = sessions.get(buffer, package.loaded["buff.api"]):store("tab", other_tab, true)
  check(not pcall(call, "buff_page", { offset = 2, tab = other }), "offset accepted for another tab")
  call("buff_page", { interactive = true, limit = 2 })
  call("buff_act", { ref = "e1", action = "fill", value = "new" })
  local ok, err = pcall(call, "buff_page", { offset = 3 })
  check(not pcall(call, "buff_page", { offset = 2, find = "x" }), "offset combined with find accepted")
  check(not ok and tostring(err):find("page changed since", 1, true) ~= nil, "offset served lines from before an action: " .. tostring(err))
end)

it("keeps refs within a document and diffs changes", function()
  call("buff_page", {})
  table.insert(mock.rows, 2, row("New button", { role = "button" }))
  for _, item in ipairs(mock.rows) do if item.node == nodes.Name then item.value = "typed" end end
  for index, item in ipairs(mock.rows) do if item.node == nodes.Status then table.remove(mock.rows, index); break end end
  local text = call("buff_act", { ref = "e3", action = "click" })
  check(has_line(text, "ok click e3"), "step line")
  check(has_line(text, '+ [e6] button "New button"'), "added row gets next ref: " .. text)
  check(has_line(text, '~ [e1] textbox "Name" value="typed"'), "changed row keeps ref")
  check(has_line(text, '- text "Unsaved"'), "removed row")
  local same = call("buff_act", { ref = "e3", action = "click" })
  check(has_line(same, "no visible change"), "no change line: " .. same)
  mock.document = "doc2"
  mock.rows = { row("Other", { role = "button" }) }
  local moved = call("buff_act", { ref = "e5", action = "click" })
  check(has_line(moved, "navigated") and has_line(moved, '[e7] button "Other"'), "new document continues ref numbers: " .. moved)
end)

it("stops at the first failed step and reports recovery details", function()
  call("buff_page", {})
  mock.results.activate = function(request) return failed(request, "boom\n[e1] fake") end
  local text = call("buff_act", { steps = { { ref = "e1", action = "fill", value = "x" }, { ref = "e3", action = "click" },
    { ref = "e2", action = "select", value = "Beta" } } })
  check(actions() == "snapshot,set_control,activate,snapshot", "dispatch sequence: " .. actions())
  check(has_line(text, "ok fill e1"), "first step reported")
  local failure = lines(text)[2]
  local expected = '^failed click e3: "boom\\n%[e1%] fake"$'
  check(failure:match(expected) ~= nil,
    "failure line: " .. failure)
  mock.results.activate = function(request) return record(request, { outcome = "unknown", error = { message = "timeout" } }) end
  local unknown_outcome = call("buff_act", { ref = "e3", action = "click" })
  local token_advice = "outcome=unknown; do not retry %(operation b%d+:operation:%d+; inspect with buff_inspect kind=operation%)"
  check(unknown_outcome:find(token_advice) ~= nil,
    "unknown outcome advice with operation token: " .. unknown_outcome)
  mock.results.activate = function(request)
    return record(request, { outcome = "rejected", error = { code = "uncertain_browser", message = "replace the browser" } })
  end
  check(call("buff_act", { ref = "e3", action = "click" }):find("call buff_goto for recovery steps", 1, true) ~= nil, "barrier advice")
  mock.calls = {}
  local unknown = call("buff_act", { ref = "e99", action = "click" })
  check(unknown == "failed click e99: unknown ref; pass an [eN] ref from the latest page, or call buff_page" and #mock.calls == 0,
    "unknown ref: " .. unknown)
  mock.results.activate = nil
  local bracketed = call("buff_act", { ref = "[E3]", action = "click", result = "none" })
  check(bracketed == "ok click [E3]", "bracketed upper-case ref accepted: " .. bracketed)
  mock.calls = {}
  check(call("buff_act", { ref = "e1", action = "fill" }) == "failed fill e1: value required", "missing value")
  local forged = call("buff_act", { ref = "x\nok click e3", action = "click" })
  check(#lines(forged) == 1 and forged:find('failed click "x\\nok click e3": unknown ref', 1, true) == 1,
    "model ref echoed raw: " .. forged)
  mock.features.submit = nil
  local gated = call("buff_act", { steps = { { ref = "e1", action = "fill", value = "x" }, { ref = "e1", action = "submit" } } })
  check(gated == "failed submit e1: this Buff lacks features.submit; no step ran" and #mock.calls == 0,
    "submit is gated before any step runs: " .. gated)
  mock.features.select_label = nil
  mock.results.set_control = function(request)
    return failed(request, "node action failed: Error: unsupported select value")
  end
  check(call("buff_act", { ref = "e2", action = "select", value = "Beta" }):find("labels need a newer Buff", 1, true) ~= nil,
    "select label hint")
end)

it("waits after clicks and forwards explicit waits", function()
  call("buff_page", {})
  mock.calls = {}
  call("buff_act", { ref = "e3", action = "click" })
  local wait = mock.calls[2]
  check(wait.action == "wait" and wait.settle == 250 and wait.timeout == 5000 and wait.target.tab == tab, "click settle wait")
  mock.calls = {}
  call("buff_page", { wait = { text = "Ready", gone = "Loading", url = "/done", timeout = 900, settle = 10 } })
  wait = mock.calls[1]
  check(wait.action == "wait" and wait.text == "Ready" and wait.gone == "Loading" and wait.url == "/done" and wait.timeout == 900
    and wait.settle == 10,
    "page wait fields")
  mock.features.wait = nil
  mock.calls = {}
  local text = call("buff_act", { ref = "e3", action = "click" })
  check(actions() == "activate,snapshot" and text:find("result may predate a navigation", 1, true) ~= nil,
    "no-wait fallback note: " .. text)
  check(call("buff_page", { wait = { text = "x" } }):find("wait unsupported", 1, true) ~= nil, "page wait unsupported")
end)

it("handles lifecycle, tab choice and URL normalization in buff_goto", function()
  mock.status = { state = "stopped" }
  mock.results.start = function(request) mock.status = { state = "running", browser = browser }; return record(request) end
  call("buff_goto", { url = "site.test", headless = true })
  check(actions() == "start,navigate,snapshot" and mock.calls[1].options.headless == true, "start then navigate: " .. actions())
  check(mock.calls[2].url == "https://site.test" and mock.calls[2].target.tab == tab, "https assumed and single tab used")
  for given, sent in pairs({ ["localhost:5173/x"] = "https://localhost:5173/x", ["example.com:8080"] = "https://example.com:8080",
    ["about:blank"] = "about:blank", ["DATA:text/plain,hi"] = "DATA:text/plain,hi", ["http://a.test"] = "http://a.test" }) do
    mock.calls = {}
    call("buff_goto", { url = given })
    check(mock.calls[1].url == sent, "scheme handling for " .. given .. ": " .. tostring(mock.calls[1].url))
  end
  mock.calls = {}
  check(call("buff_goto", { url = "https://x.test", headless = false }):find("headless ignored", 1, true) ~= nil, "headless note")
  mock.calls = {}
  call("buff_goto", { url = "https://x.test", new_tab = true })
  check(actions() == "new_tab,navigate,snapshot" and mock.calls[1].url == "about:blank" and mock.calls[2].target.tab == other_tab,
    "new tab loads via navigate")
  mock.status = { state = "running", browser = browser, uncertainty = { message = "unresolved" } }
  mock.calls = {}
  local uncertain = call("buff_goto", { url = "https://x.test" })
  check(uncertain:find("^browser outcome uncertain") ~= nil and uncertain:find("action=stop target.browser=b%d+:browser:%d+, await") ~= nil
    and #mock.calls == 0, "uncertainty refused with the browser to stop: " .. uncertain)
  mock.status = { state = "running", uncertainty = { message = "unresolved" } }
  local advice = call("buff_goto", { url = "https://x.test" })
  check(advice:find("action=stop, await", 1, true) ~= nil and not advice:find("nil", 1, true), "advice without a browser token: " .. advice)
  mock.status = { state = "stopped", uncertainty = { message = "unresolved" } }
  mock.calls = {}
  pcall(call, "buff_goto", { url = "https://x.test" })
  check(mock.calls[1] and mock.calls[1].action == "start", "a stopped browser starts despite a recorded uncertainty: " .. actions())
  mock.status = { state = "starting" }
  check(call("buff_goto", { url = "https://x.test" }) == "browser is starting; retry", "starting refused")
end)

it("reports oversized snapshots and keeps refs", function()
  call("buff_page", {})
  mock.results.snapshot = function(request)
    return record(request, { value = { browser = browser, tab = tab, document = "doc1", rows = {}, truncated = true, bytes = 2000000,
      limit = 1048576 } })
  end
  local text = call("buff_page", {})
  check(text:find("page too large to snapshot (2000000 bytes > 1048576); use buff_read", 1, true) ~= nil, "too large message: " .. text)
  mock.features.read_text = nil
  check(call("buff_page", {}):find("too large to snapshot (2000000 bytes > 1048576); use buff_evaluate", 1, true) ~= nil,
    "advice without read_text")
  mock.results.snapshot = function(request)
    return { id = {}, action = request.action, state = "completed", outcome = "succeeded",
      retention = { truncated = true, bytes = 3000000, limit = 1048576 } }
  end
  check(call("buff_page", {}):find("(3000000 bytes > 1048576)", 1, true) ~= nil, "retention-dropped snapshot figures")
  local attempts = 0
  mock.results.snapshot = function(request)
    attempts = attempts + 1
    if attempts == 1 then return failed(request, "document changed during snapshot") end
    return record(request, { value = { browser = browser, tab = tab, document = mock.document, rows = mock.rows } })
  end
  check(call("buff_page", {}):find('[e3] button "Save"', 1, true) ~= nil and attempts == 2, "snapshot retried once")
  mock.results.snapshot = nil
  check(call("buff_act", { ref = "e3", action = "click" }):find("ok click e3", 1, true) ~= nil, "refs survive oversized snapshot")
end)

it("dispatches the request each action names", function()
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }),
    row("Agree", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Choice", { role = "combobox", kind = "select", editable = true }), row("popup", { role = "MenuListPopup", name = "", depth = 2 }),
    row("Alpha", { role = "option", depth = 3 }), row("Beta", { role = "option", depth = 3 }),
    row("Docs", { role = "link", url = "https://site.test/docs" }) }
  call("buff_page", {})
  mock.calls = {}
  local text = call("buff_act", { result = "none", steps = { { ref = "e1", action = "fill", value = "typed" },
    { ref = "e2", action = "check" }, { ref = "e2", action = "uncheck" }, { ref = "e3", action = "select", value = "Beta" },
    { ref = "e4", action = "follow" } } })
  local sent = {}
  for _, request in ipairs(mock.calls) do
    if request.action ~= "snapshot" and request.action ~= "wait" then sent[#sent + 1] = request end
  end
  check(#sent == 5 and sent[1].action == "set_control" and sent[1].kind == "text" and sent[1].value == "typed", "fill request: " .. text)
  check(sent[2].kind == "checkbox" and sent[2].value == true and sent[3].kind == "checkbox" and sent[3].value == false, "check and uncheck")
  check(sent[4].kind == "select" and sent[4].value == "Beta" and sent[4].match == "label", "select by label")
  check(sent[5].action == "follow" and sent[5].target.node == nodes.Docs and sent[5].target.document == "doc1"
    and sent[5].target.browser == browser and sent[5].target.tab == tab, "follow request")
  mock.features.select_match = nil
  mock.calls = {}
  call("buff_act", { ref = "e3", action = "select", value = "Beta", result = "none" })
  check(mock.calls[1].match == nil, "match sent without select_match")
end)

it("marks controls Buff cannot fill and lists hidden options", function()
  mock.rows = { row("Password", { role = "textbox", kind = "text", editable = false }), row("Qty", { role = "spinbutton", value = "1" }),
    row("Country", { role = "combobox", kind = "select", editable = true, value = "Option 1" }),
    row("popup", { role = "MenuListPopup", name = "", depth = 2 }) }
  for index = 1, 25 do mock.rows[#mock.rows + 1] = row("Option " .. index, { role = "option", depth = 3 }) end
  local text = call("buff_page", {})
  check(has_line(text, '[e1] textbox "Password" not fillable') and has_line(text, '[e2] spinbutton "Qty" value="1" not fillable'),
    "not fillable marks: " .. text)
  check(text:find('"Option 20"] +5', 1, true) ~= nil, "options overflow count: " .. text)
  mock.calls = {}
  local refused = call("buff_act", { ref = "e1", action = "fill", value = "x" })
  check(refused == "failed fill e1: Buff cannot fill this control (number, date, rich-text, or custom input); "
    .. "set it with buff_evaluate" and #mock.calls == 0,
    "fill refused before dispatch: " .. refused)
  local found = call("buff_page", { find = "option 23" })
  check(found:find('matching=["Option 23"]', 1, true) ~= nil, "hidden option found: " .. found)
  mock.results.set_control = function(request)
    return failed(request, "node action failed: Error: unsupported select value")
  end
  local missing = call("buff_act", { ref = "e3", action = "select", value = "Nowhere" })
  check(missing:find("list the options with buff_page find=", 1, true) ~= nil, "select failure points at find: " .. missing)
end)

it("filters diffs, reports new tabs and overflowing changes", function()
  call("buff_page", {})
  for _, item in ipairs(mock.rows) do
    if item.node == nodes.Name then item.value = "typed" end
    if item.node == nodes.Status then item.name = "Saved" end
  end
  mock.results.activate = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://site.test/popup", title = "Popup" }
    return record(request)
  end
  local text = call("buff_act", { ref = "e3", action = "click", interactive = true })
  check(has_line(text, '~ [e1] textbox "Name" value="typed"') and not text:find("Saved", 1, true), "interactive diff: " .. text)
  check(text:find('note: new tab opened tab=b%d+:tab:%d+ url="https://site.test/popup"; pass tab to use it') ~= nil,
    "new tab note: " .. text)
  mock.results.activate = nil
  for _, item in ipairs(mock.rows) do if item.node == nodes.Name then item.value = "again" end end
  table.insert(mock.rows, 2, row("One", { role = "button" }))
  table.insert(mock.rows, 2, row("Two", { role = "button" }))
  local limited = call("buff_act", { ref = "e3", action = "click", limit = 1 })
  check(has_line(limited, "2 more changes; call buff_page"), "diff overflow: " .. limited)
  for _, item in ipairs(mock.rows) do if item.node == nodes.Name then item.value = "third" end end
  table.insert(mock.rows, 2, row("Three", { role = "button" }))
  local single = call("buff_act", { ref = "e3", action = "click", limit = 1 })
  check(has_line(single, "1 more change; call buff_page"), "one cut change is singular: " .. single)
end)

it("escapes invisible characters and keeps cross-origin URLs whole", function()
  local hidden = "a\226\128\139b\243\160\129\129c\239\184\143d\226\129\166e\239\187\191f\226\128\142g\127h\194\133i"
  mock.rows = { row("Hidden", { name = hidden }),
    row("Lookalike", { role = "link", url = "https://site.test.evil.example/x" }) }
  local text = call("buff_page", {})
  check(text:find('text "a\\u200bb\\u{e0041}c\\ufe0fd\\u2066e\\ufefff\\u200eg\\u007fh\\u0085i"', 1, true) ~= nil, "escapes: " .. text)
  check(text:find('url="https://site.test.evil.example/x"', 1, true) ~= nil, "cross-origin URL kept whole: " .. text)
end)

it("cuts reads at character boundaries, caps escaped output and keys text by scope", function()
  mock.results.read_text = function(request)
    local text = request.scope == "body" and string.rep("\1", 8000) or "a\226\130\172\226\130\172"
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = text, truncated = request.scope == "body" } })
  end
  local first = call("buff_read", { limit = 3 })
  check(lines(first)[2] == '"a"' and lines(first)[3] == "next: buff_read offset=2", "multi-byte boundary: " .. first)
  local body = call("buff_read", { scope = "body" })
  check(#body <= 32768 and body:find("truncated_at_source", 1, true) ~= nil and lines(body)[3]:find("^next: buff_read offset=") ~= nil,
    "escaped output capped: " .. #body)
  check(not pcall(call, "buff_read", { offset = 2 }), "body text served as main")
end)

it("keeps repeated text, drops list markers, and shortens unchanged option lists in diffs", function()
  mock.rows = { row("Price", { role = "StaticText" }), row("$5", { role = "StaticText" }),
    row("$5 again", { role = "StaticText", name = "$5" }), row("bullet", { role = "ListMarker", name = "• " }),
    row("Country", { role = "combobox", kind = "select", editable = true, value = "Option 1" }),
    row("popup", { role = "MenuListPopup", name = "", depth = 2 }) }
  for index = 1, 25 do mock.rows[#mock.rows + 1] = row("Option " .. index, { role = "option", depth = 3 }) end
  local text = call("buff_page", {})
  local count = select(2, text:gsub('\ntext "%$5"', ""))
  check(count == 2, "repeated text kept: " .. text)
  check(not text:find("ListMarker", 1, true), "list marker dropped: " .. text)
  local found = call("buff_page", { find = "option 2" })
  check(found:find('[e1] combobox "Country" value="Option 1" matching=["Option 2","Option 20","Option 21","Option 22","Option 23",'
    .. '"Option 24","Option 25"]', 1, true) ~= nil and not found:find("Option 19", 1, true),
    "matches from every option replace the option list: " .. found)
  call("buff_page", {})
  for _, item in ipairs(mock.rows) do if item.node == nodes.Country then item.value = "Option 2" end end
  local diff = call("buff_act", { ref = "e1", action = "select", value = "Option 2" })
  check(has_line(diff, '~ [e1] combobox "Country" value="Option 2"'), "unchanged options omitted from ~ line: " .. diff)
end)

it("strips stack traces and advises on Buff refusals", function()
  call("buff_page", {})
  local refused = function(message)
    mock.results.set_control = function(request) return failed(request, message) end
  end
  refused("node action failed: Error: control cannot be edited\n    at HTMLInputElement.<anonymous> (<anonymous>:9:79)")
  local uneditable = call("buff_act", { ref = "e1", action = "fill", value = "x" })
  check(uneditable == 'failed fill e1: "control cannot be edited"; the field is disabled, read-only, or a password field; '
    .. 'complete the step that enables it, or ask the user', "uncoded uneditable advice names every cause: " .. uneditable)
  refused('submit refused: form validation failed at "unsupported control here": Please fill out this field.')
  mock.results.submit = mock.results.set_control
  local labelled = call("buff_act", { ref = "e1", action = "submit" })
  mock.results.submit = nil
  check(labelled:sub(-52) == "; fill or correct the named field, then submit again",
    "uncoded advice matches the start of the message, not a page label: " .. labelled)
  refused("unsupported control")
  local unchecked = call("buff_act", { ref = "e2", action = "check" })
  check(unchecked == 'failed check e2: "unsupported control"; Buff cannot check this control; '
    .. 'fill text boxes, select native selects, check native checkboxes, click other controls, or use buff_evaluate',
    "unsupported check: " .. unchecked)
  local unfilled = call("buff_act", { ref = "e1", action = "fill", value = "x" })
  check(unfilled == 'failed fill e1: "unsupported control"; Buff cannot fill this control; '
    .. 'fill text boxes, select native selects, check native checkboxes, click other controls, or use buff_evaluate',
    "unsupported fill: " .. unfilled)
  mock.results.submit = function(request)
    return failed(request, "submit refused: node has no form", "submit_refused")
  end
  check(call("buff_act", { ref = "e1", action = "submit" }):find("click the page's search or submit button instead", 1, true) ~= nil,
    "formless submit advice")
  mock.results.wait = function(request) return record(request, { outcome = "unresolved", state = "observer_detached" }) end
  mock.results.set_control = nil
  local waited = call("buff_page", { wait = { text = "x" } })
  check(waited:find("failed wait", 1, true) ~= nil and not waited:find("do not retry", 1, true), "effectless wait never says do not retry")
  mock.status, mock.calls, mock.inspected = { state = "stopped" }, {}, 0
  local ok, err = pcall(call, "buff_goto", { url = "JavaScript:alert(1)", new_tab = true })
  check(not ok and tostring(err):find("javascript: URLs are refused", 1, true) ~= nil and #mock.calls == 0 and mock.inspected == 0,
    "javascript scheme refused before any browser call: " .. tostring(err) .. " " .. actions())
  mock.status = { state = "running", browser = browser }
  mock.rows = { row("Soft", { name = "a\194\173b\240\157\133\179c" }) }
  check(call("buff_page", {}):find('text "a\\u00adb\\u{1d173}c"', 1, true) ~= nil, "soft hyphen and musical format characters escaped")
end)

it("reports missing retained text and empty snapshot values without Lua errors", function()
  local ok, err = pcall(call, "buff_read", { offset = 2 })
  check(not ok and tostring(err):find("retained text expired", 1, true) ~= nil, "offset without retained text: " .. tostring(err))
  mock.results.snapshot = function(request) return record(request, { value = nil }) end
  local text = call("buff_page", {})
  check(text == "snapshot failed: Buff returned no page data; call buff_page", "nil snapshot value: " .. text)
end)

it("handles buff_goto refusals and failures and waits after actions", function()
  mock.status = { state = "stopping" }
  check(call("buff_goto", { url = "https://x.test" }) == "browser is stopping; retry", "stopping refused")
  mock.status = { state = "stopped" }
  mock.calls = {}
  mock.results.start = function(request) return failed(request, "no chrome") end
  check(call("buff_goto", { url = "https://x.test" }):find('^failed start: "no chrome"') ~= nil and actions() == "start",
    "start failure stops")
  mock.status = { state = "running", browser = browser }
  mock.results.navigate = function(request) return failed(request, "net error") end
  check(call("buff_goto", { url = "https://x.test" }):find('failed goto "https://x.test": "net error"', 1, true) ~= nil, "navigate failure")
  mock.results.navigate = nil
  call("buff_page", {})
  mock.calls = {}
  call("buff_act", { ref = "e1", action = "submit", result = "none" })
  check(mock.calls[2].action == "wait" and mock.calls[2].settle == 250, "submit settles before waiting")
  mock.calls = {}
  call("buff_act", { ref = "e3", action = "click", wait = { settle = 10 }, result = "none" })
  check(mock.calls[2].settle == 10, "explicit settle wins")
  mock.calls = {}
  call("buff_act", { ref = "e99", action = "click", wait = { text = "x" }, result = "none" })
  check(actions() == "", "explicit wait skipped after a failed first step: " .. actions())
  mock.results.snapshot = function() error("straps-buff: snapshot exploded", 0) end
  check(call("buff_act", { ref = "e3", action = "click" }):find('snapshot failed: "straps-buff: snapshot exploded"', 1, true) ~= nil,
    "snapshot failure line")
end)

it("renders disabled and read-only controls", function()
  mock.rows = { row("Off", { role = "button", disabled = true }), row("Fixed", { role = "textbox", kind = "text", readonly = true }) }
  local text = call("buff_page", {})
  check(has_line(text, '[e1] button "Off" disabled') and has_line(text, '[e2] textbox "Fixed" readonly'), "flags: " .. text)
end)

it("truncates compact state at its retention cap", function()
  mock.rows = {}
  for index = 1, 7000 do mock.rows[index] = row("n" .. index, { role = "button", name = string.rep("b", 150) .. index }) end
  local header = lines(call("buff_page", { limit = 1 }))[1]
  local kept = tonumber(header:match("truncated kept=(%d+) of 7000"))
  check(kept ~= nil and kept < 7000 and kept > 3000, "truncated header: " .. header)
  table.insert(mock.rows, 1, row("Top", { role = "button" }))
  local diff = call("buff_act", { ref = "e1", action = "click" })
  check(diff:find("partial diff:", 1, true) ~= nil and not diff:find("\n- ", 1, true) and not diff:find("\n+ ", 1, true),
    "truncated diff omits unreliable additions and removals: " .. diff:sub(1, 400))
  check(diff:find("so added and removed rows are omitted", 1, true) ~= nil, "both truncated wording")
  mock.rows = { mock.rows[1], mock.rows[2] }
  local shrunk = call("buff_act", { ref = "e1", action = "click" })
  check(shrunk:find("so added rows are omitted", 1, true) ~= nil and shrunk:find("\n- ", 1, true) ~= nil,
    "previous-only truncation keeps removals: " .. shrunk:sub(1, 400))
end)

it("reads quoted text in byte chunks", function()
  mock.results.read_text = function(request)
    check(request.scope == "main", "default scope")
    local value = { url = "https://site.test/a", title = "Site", text = "line one\nline two\226\128\168é", truncated = false }
    return record(request, { value = value })
  end
  local text = call("buff_read", { limit = 9 })
  local out = lines(text)
  check(out[1]:find("bytes=1-9/22", 1, true) ~= nil and out[2] == '"line one\\n"' and out[3] == "next: buff_read offset=10",
    "first chunk: " .. text)
  local before = #mock.calls
  local rest = call("buff_read", { offset = 10 })
  check(#mock.calls == before and lines(rest)[2] == '"line two\\u2028é"' and #lines(rest) == 2, "retained second chunk: " .. rest)
  check(not pcall(call, "buff_read", { offset = 22 }), "offset inside a character accepted")
  check(not pcall(call, "buff_read", { offset = 99 }), "offset past the end accepted")
  mock.tabs[1].url = "https://site.test/b"
  local stale_ok, stale_err = pcall(call, "buff_read", { offset = 10 })
  check(not stale_ok and tostring(stale_err):find("URL changed", 1, true) ~= nil,
    "stale text served after navigation: " .. tostring(stale_err))
  before = #mock.calls
  call("buff_read", { offset = 1 })
  check(#mock.calls == before + 1, "offset 1 reused retained text")
end)

it("handles cancellation and missing records", function()
  call("buff_page", {})
  mock.cancelled = true
  check(call("buff_act", { steps = { { ref = "e3", action = "click" } } }) == "cancelled before step 1", "cancel before step")
  mock.cancelled = false
  mock.calls = {}
  mock.results.set_control = function(request) mock.cancelled = true; return record(request) end
  local text = call("buff_act", { steps = { { ref = "e1", action = "fill", value = "x" }, { ref = "e3", action = "click" } } })
  check(actions() == "set_control" and lines(text)[1] == "ok fill e1" and lines(text)[2] == "cancelled before step 2",
    "cancel between steps: " .. actions() .. " / " .. text)
  mock.results.set_control, mock.cancelled = nil, false
  context.await = function() error("straps: context transaction stopped", 0) end
  local ok, err = pcall(call, "buff_act", { ref = "e3", action = "click" })
  check(not ok and err == "straps: context transaction stopped", "Straps abort swallowed: " .. tostring(err))
  context.await = default_await
  mock.await_nil = true
  local detached = call("buff_act", { ref = "e3", action = "click" })
  check(detached:find("outcome=unresolved; do not retry", 1, true) ~= nil, "nil record reported as unresolved: " .. detached)
end)

it("replaces each malformed UTF-8 form", function()
  local cases = { surrogate = "\237\160\128", overlong2 = "\192\175", overlong3 = "\224\128\175", overlong4 = "\240\128\128\175",
    above = "\244\144\128\128", lead = "\245\128\128\128", continuation = "\194\192" }
  for label, bad in pairs(cases) do
    mock.rows = { row(label, { name = "a" .. bad .. "b" }) }
    local line = lines(call("buff_page", {}))[2]
    check(not line:find(bad, 1, true) and line:find("\239\191\189", 1, true) ~= nil, "malformed " .. label .. ": " .. line)
  end
end)

it("escapes each control, separator, bidirectional and invisible range", function()
  local cases = { ["\r"] = "\\r", ["\t"] = "\\t", ["\226\128\169"] = "\\u2029", ["\226\128\143"] = "\\u200f",
    ["\226\129\169"] = "\\u2069", ["\226\128\170"] = "\\u202a", ["\194\128"] = "\\u0080", ["\194\159"] = "\\u009f",
    ["\226\129\161"] = "\\u2061", ["\226\128\141"] = "\\u200d", ["\243\160\132\128"] = "\\u{e0100}", ["\243\160\135\175"] = "\\u{e01ef}" }
  for raw, escape in pairs(cases) do
    mock.rows = { row("x", { name = "a" .. raw .. "b" }) }
    local line = lines(call("buff_page", {}))[2]
    check(line == 'text "a' .. escape .. 'b"', "escape " .. escape .. ": " .. line)
  end
end)

it("routes tab selection through tokens, the current tab and the single-tab fallback", function()
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" }, { tab = other_tab, url = "https://site.test/b", title = "B" } }
  local ok, err = pcall(call, "buff_page", {})
  check(not ok and tostring(err):find("no current tab", 1, true) ~= nil, "two tabs without a current tab: " .. tostring(err))
  local s = sessions.get(buffer, package.loaded["buff.api"])
  local other = s:store("tab", other_tab, true)
  mock.calls = {}
  call("buff_goto", { url = "https://x.test", tab = other })
  check(mock.calls[1].target.tab == other_tab, "buff_goto uses its tab token")
  mock.calls = {}
  call("buff_page", {})
  check(mock.calls[1].target.tab == other_tab, "buff_goto sets the current tab")
  call("buff_page", { tab = s:store("tab", tab, true) })
  call("buff_act", { ref = "e3", action = "click", result = "none", tab = other })
  mock.calls = {}
  call("buff_page", {})
  check(mock.calls[1].target.tab == other_tab, "buff_act sets the current tab")
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.calls = {}
  call("buff_page", {})
  check(mock.calls[1].target.tab == tab, "a closed current tab falls back to the single tab")
end)

it("keeps internal requests untracked and settles goto reservations", function()
  local s = sessions.get(buffer, package.loaded["buff.api"])
  local function count(kind, reserved)
    local total = 0
    for _, item in pairs(s.items) do
      if (kind == nil or item.kind == kind) and (reserved == nil or item.reserved == reserved) then total = total + 1 end
    end
    return total
  end
  call("buff_page", { wait = { text = "x" } })
  call("buff_read", {})
  check(count("operation") == 0, "snapshot, wait and read leave no operation tokens: " .. count("operation"))
  call("buff_goto", { url = "https://x.test", new_tab = true })
  check(count(nil, true) == 0 and s.reverse[other_tab] ~= nil, "new_tab reservation bound to the new tab")
  mock.status = { state = "stopped" }
  mock.results.start = function(request) return failed(request, "no chrome") end
  call("buff_goto", { url = "https://x.test" })
  check(count(nil, true) == 0 and count("browser") == 0, "failed start frees its browser reservation")
end)

it("propagates a Straps abort raised after the steps", function()
  call("buff_page", {})
  mock.results.wait = function() error("straps: context transaction stopped", 0) end
  local ok, err = pcall(call, "buff_act", { ref = "e3", action = "click" })
  check(not ok and err == "straps: context transaction stopped", "abort during the settle wait: " .. tostring(err))
end)

it("rejects empty steps, mixed offsets and reports page results and small read limits", function()
  call("buff_page", {})
  local ok, err = pcall(call, "buff_act", { steps = {} })
  check(not ok and tostring(err):find("steps must be an array of 1-20 objects", 1, true) ~= nil, "empty steps: " .. tostring(err))
  ok, err = pcall(call, "buff_page", { offset = 2, interactive = true })
  check(not ok and tostring(err):find("cannot be combined", 1, true) ~= nil, "offset with interactive")
  ok, err = pcall(call, "buff_page", { offset = 2, wait = { text = "x" } })
  check(not ok and tostring(err):find("cannot be combined", 1, true) ~= nil, "offset with wait")
  local paged = call("buff_act", { ref = "e3", action = "click", result = "page" })
  check(paged:find("\n[untrusted page]", 1, true) ~= nil and not paged:find("no visible change", 1, true), "result=page: " .. paged)
  mock.rows = { row("Home", { role = "link", url = "https://site.test" }), row("Same", { role = "textbox", kind = "text", editable = true,
    value = "Same" }) }
  local rendered = call("buff_page", {})
  check(rendered:find('link "Home" url="/"\n', 1, true) ~= nil and rendered:find('textbox "Same"$') ~= nil,
    "origin url and name-equal value: " .. rendered)
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = "\226\130\172", truncated = false } })
  end
  ok, err = pcall(call, "buff_read", { limit = 1 })
  check(not ok and tostring(err):find("limit is smaller than one UTF-8 character", 1, true) ~= nil, "small limit: " .. tostring(err))
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = string.rep("t", 50), truncated = false } })
  end
  call("buff_read", { limit = 10 })
  mock.tabs = { { tab = tab, url = "https://site.test/a/b", title = "Site" } }
  ok, err = pcall(call, "buff_read", { offset = 11 })
  check(not ok and tostring(err):find("URL changed", 1, true) ~= nil, "short URL prefix change refused: " .. tostring(err))
end)

it("renders row details by role and kind", function()
  mock.rows = { row("Exact", { name = string.rep("n", 160) }), row("Note", { value = "hidden value" }),
    row("Tick", { role = "checkbox", kind = "checkbox" }), row("Off", { role = "spinbutton", disabled = true }),
    row("Fixed", { role = "spinbutton", readonly = true }), row("Custom", { role = "combobox", kind = "text", editable = false }),
    row("Widget", { role = "Unknown", kind = "text", editable = true }), row("Panel", { role = "group", depth = 1 }),
    row("Inner", { role = "button", depth = 2 }), row("Panel text", { name = "Panel", depth = 2 }),
    row("Meter", { role = "status", name = "", value = "42" }) }
  local text = call("buff_page", {})
  check(has_line(text, 'text "' .. string.rep("n", 160) .. '"'), "a name of exactly 160 bytes is not cut")
  check(has_line(text, 'text "Note"'), "text rows never show a value: " .. text)
  check(text:find('checkbox "Tick" checked=false\n', 1, true) ~= nil, "checkbox without a checked state shows false")
  check(text:find('spinbutton "Off" disabled\n', 1, true) ~= nil and text:find('spinbutton "Fixed" readonly\n', 1, true) ~= nil,
    "disabled and read-only rows are not marked not fillable: " .. text)
  check(text:find('combobox "Custom" not fillable\n', 1, true) ~= nil, "non-editable text combobox marked")
  check(text:find('] Unknown "Widget"\n', 1, true) ~= nil, "a row with a control kind gets a ref: " .. text)
  check(not text:find('text "Panel"', 1, true), "text equal to a non-adjacent ancestor name dropped")
  check(text:find('status value="42"', 1, true) ~= nil, "unnamed row with a value kept")
  mock.features.document_order = nil
  mock.rows = { row("Hello", {}), row("Again", { name = "Hello" }) }
  check(select(2, call("buff_page", {}):gsub('text "Hello"', "")) == 2, "unordered rules keep text that only repeats text")
end)

it("continues ref numbers on a new document and keeps page state per tab", function()
  mock.rows = { row("Save", { role = "button" }) }
  check(call("buff_page", {}):find('[e1] button "Save"', 1, true) ~= nil, "first page starts at e1")
  mock.document = "doc2"
  check(call("buff_page", {}):find('[e2] button "Save"', 1, true) ~= nil, "same node in a new document gets the next ref")
  check(call("buff_act", { ref = "e1", action = "click" }):find("unknown ref", 1, true) ~= nil, "a ref from the old document fails")
  local s = sessions.get(buffer, package.loaded["buff.api"])
  mock.rows = {}
  for index = 1, 200 do mock.rows[index] = row("b" .. index, { role = "button" }) end
  call("buff_page", { limit = 5 })
  call("buff_page", { limit = 5 })
  local retained = 0
  for _, item in pairs(s.items) do if item.kind == "page_lines" then retained = retained + 1 end end
  check(retained == 1, "one retained page listing: " .. retained)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  local ok, err = pcall(call, "buff_page", { tab = s:store("tab", other_tab, true), offset = 6 })
  check(not ok and tostring(err):find("another tab", 1, true) ~= nil, "offset refused for another tab: " .. tostring(err))
end)

it("applies the output floor, cuts one long change line and caps option matches", function()
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 1500 })
  mock.rows = {}
  for index = 1, 100 do mock.rows[index] = row("f" .. index, { role = "button" }) end
  local floor = call("buff_page", {})
  check(#floor > 476 and #floor <= 1024, "output floor of 1024 bytes: " .. #floor)
  package.loaded.straps.config.max_tool_result_bytes = 3000
  mock.document = "wide"
  mock.rows = { row("Go", { role = "button" }) }
  local go = call("buff_page", {}):match('%[(e%d+)%] button "Go"')
  mock.rows[2] = row("Wide", { role = "combobox", kind = "select", depth = 1 })
  mock.rows[3] = row("popup", { role = "MenuListPopup", name = "", depth = 2 })
  for index = 1, 20 do
    mock.rows[#mock.rows + 1] = row("w" .. index, { role = "option", depth = 3, name = string.rep("w", 150) .. index })
  end
  local diff = call("buff_act", { ref = go, action = "click" })
  package.loaded.straps.config.max_tool_result_bytes = nil
  check(#diff <= 3000 - 1024 and diff:find("…[cut]", 1, true) ~= nil, "single long change line cut: " .. diff)
  mock.rows = { row("Many", { role = "combobox", kind = "select", depth = 1 }),
    row("popup", { role = "MenuListPopup", name = "", depth = 2 }) }
  for index = 1, 80 do mock.rows[#mock.rows + 1] = row("m" .. index, { role = "option", depth = 3, name = "item " .. index }) end
  local found = call("buff_page", { find = "item" })
  local matching = found:match("matching=%[(.-)%]") or ""
  check(select(2, matching:gsub('"item', "")) == 20, "at most 20 option matches: " .. matching)
end)

it("reports unresolved outcomes, malformed snapshots, read text cleaning and context checks", function()
  call("buff_page", {})
  mock.results.activate = function(request) return record(request, { outcome = "unresolved" }) end
  check(call("buff_act", { ref = "e3", action = "click" }):find("outcome=unresolved; do not retry", 1, true) ~= nil, "unresolved advice")
  mock.results.activate = nil
  mock.results.snapshot = function(request)
    return record(request, { value = { browser = browser, tab = tab, document = "d", rows = "x" } })
  end
  check(call("buff_page", {}) == "snapshot failed: Buff returned no page data; call buff_page", "non-table rows")
  mock.results.snapshot = nil
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = "a\255b", truncated = false } })
  end
  check(lines(call("buff_read", {}))[2] == '"a\239\191\189b"', "read text replaces invalid UTF-8")
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = "\255\255abc", truncated = false } })
  end
  local cleaned = lines(call("buff_read", { limit = 3 }))
  check(cleaned[2] == '"\239\191\189"' and cleaned[3] == "next: buff_read offset=4",
    "offsets count cleaned text: " .. table.concat(cleaned, "|"))
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 1500 })
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = string.rep("r", 5000), truncated = false } })
  end
  local floored = call("buff_read", {})
  package.loaded.straps.config.max_tool_result_bytes = nil
  check(#floored > 600 and #floored <= 1024, "read output floor of 1024 bytes: " .. #floored)
  local ok, err = pcall(tools.call, "buff_page", {}, nil)
  check(not ok and tostring(err):find("Straps session context required", 1, true) ~= nil, "drive tools require a context")
  local s = sessions.get(buffer, package.loaded["buff.api"])
  ok, err = pcall(tools.dispatch, s, { action = "start" }, context, { track = false })
  check(not ok and tostring(err):find("untracked dispatch cannot reserve resources", 1, true) ~= nil, "untracked start refused")
  local function operations()
    local total = 0
    for _, item in pairs(s.items) do if item.kind == "operation" then total = total + 1 end end
    return total
  end
  local before = operations()
  mock.cancelled = true
  tools.dispatch(s, { action = "navigate", target = { tab = tab }, url = "https://x.test" }, context)
  mock.cancelled = false
  check(operations() == before, "cancel before submit frees the operation token")
  mock.results.navigate = function() error("submit exploded", 0) end
  check(not pcall(tools.dispatch, s, { action = "navigate", target = { tab = tab }, url = "https://x.test" }, context)
    and operations() == before, "a submit error frees the operation token")
end)

it("reserves output bytes for step lines", function()
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 6000 })
  mock.rows = {}
  local padding = string.rep("p", 60)
  for index = 1, 400 do mock.rows[index] = row("n" .. index, { role = "button", name = padding .. index }) end
  call("buff_page", {})
  mock.results.set_control = function(request) return record(request) end
  local steps = {}
  for index = 1, 20 do steps[index] = { ref = "e1", action = "fill", value = "v" } end
  local same = call("buff_act", { steps = steps, result = "page" })
  check(#same <= 6000 - 1024 and same:find("next: buff_page offset=", 1, true) ~= nil and #same > 6000 - 1024 - 200,
    "page after steps fills the cap without exceeding it: " .. #same)
  for _, item in ipairs(mock.rows) do item.name = item.name .. "x" end
  local diff = call("buff_act", { steps = steps })
  check(#diff <= 6000 - 1024 and #diff > 6000 - 1024 - 500, "diff after steps fills the cap without exceeding it: " .. #diff)
  mock.document = "doc9"
  local navigated = call("buff_act", { steps = steps })
  package.loaded.straps.config.max_tool_result_bytes = nil
  check(#navigated <= 6000 - 1024 and navigated:find("\nnavigated\n", 1, true) ~= nil,
    "navigated page after steps within cap: " .. #navigated)
end)

it("cuts a single line longer than the output cap", function()
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 3000 })
  mock.rows = { row("Wide", { role = "combobox", kind = "select", depth = 1 }),
    row("popup", { role = "MenuListPopup", name = "", depth = 2 }) }
  for index = 1, 20 do
    mock.rows[#mock.rows + 1] = row("o" .. index, { role = "option", depth = 3, name = string.rep("\1", 150) .. index })
  end
  local text = call("buff_page", {})
  package.loaded.straps.config.max_tool_result_bytes = nil
  check(#text <= 3000 - 1024 and lines(text)[2]:sub(-#" …[cut]") == " …[cut]", "oversized line not cut: " .. #text)
end)

it("keeps earlier step lines when a later dispatch raises", function()
  call("buff_page", {})
  mock.results.activate = function() error("straps-buff: handle limit reached", 0) end
  local text = call("buff_act", { steps = { { ref = "e1", action = "fill", value = "x" }, { ref = "e3", action = "click" } } })
  check(lines(text)[1] == "ok fill e1" and lines(text)[2] == 'failed click e3: "straps-buff: handle limit reached"',
    "step report lost on dispatch error: " .. text)
  mock.results.activate = nil
  mock.results.read_text = function(request) return { id = {}, action = request.action, state = "completed", outcome = "succeeded" } end
  check(call("buff_read", {}) == 'failed read: "result dropped by Buff retention limits"', "dropped result message")
  check(not pcall(call, "buff_goto", { url = "https://x.test", tab = "b1:tab:1", new_tab = true }), "tab with new_tab accepted")
  local long = "https://site.test/" .. string.rep("q", 9000)
  mock.tabs[1].url = long
  mock.results.read_text = function(request)
    return record(request, { value = { url = long:sub(1, 8192), title = "", text = string.rep("t", 100), truncated = false } })
  end
  call("buff_read", { limit = 10 })
  check(lines(call("buff_read", { offset = 11, limit = 10 }))[2] == '"\226\128\166tttttttttt"', "paging failed for a URL over 8192 bytes")
  local medium = "https://site.test/" .. string.rep("m", 2000)
  mock.tabs[1].url = medium
  mock.results.read_text = function(request)
    return record(request, { value = { url = medium, title = "", text = string.rep("t", 100), truncated = false } })
  end
  call("buff_read", { limit = 10 })
  mock.tabs[1].url = medium .. "?page=2"
  local moved_ok, moved_err = pcall(call, "buff_read", { offset = 11, limit = 10 })
  check(not moved_ok and tostring(moved_err):find("URL changed", 1, true) ~= nil, "a 2000-byte URL that changes refuses paging")
end)

it("clears the current tab on a browser change without generation support", function()
  local s = sessions.get(buffer, package.loaded["buff.api"])
  s.client.generation = nil
  call("buff_inspect", { kind = "status" })
  call("buff_page", {})
  check(s.current_tab == tab, "current tab set")
  local replacement = {}
  mock.status = { state = "running", browser = replacement }
  call("buff_inspect", { kind = "status" })
  check(s.current_tab == nil, "current tab survived browser change")
end)

it("validates steps and act forms", function()
  local ok, err = pcall(call, "buff_act", { steps = { { ref = "e1", action = "click" }, { ref = "e2", action = "press" } } })
  check(not ok and tostring(err):find("steps[2].action", 1, true) ~= nil, "nested step path: " .. tostring(err))
  ok = pcall(call, "buff_act", { ref = "e1", action = "click", steps = { { ref = "e1", action = "click" } } })
  check(not ok, "ref combined with steps accepted")
  check(not pcall(call, "buff_page", { tab = "b9:tab:1" }), "unknown tab token accepted")
end)

it("bounds retention and clears on generation change and release", function()
  local s = sessions.get(buffer, package.loaded["buff.api"])
  local extra = {}
  for index = 1, 5 do
    extra[index] = {}
    mock.tabs[#mock.tabs + 1] = { tab = extra[index], url = "https://t/" .. index, title = "" }
    call("buff_page", { tab = s:store("tab", extra[index], true) })
  end
  local count = 0
  for _, item in pairs(s.items) do if item.kind == "compact" then count = count + 1 end end
  check(count == 4, "compact states capped at four: " .. count)
  mock.generation = 2
  pcall(call, "buff_page", { offset = 1 })
  local surviving = 0
  for _, item in pairs(s.items) do if item.kind == "compact" or item.kind == "page_lines" then surviving = surviving + 1 end end
  check(surviving == 0 and s.current_tab == nil, "compact state or current tab survived generation change: " .. surviving)
  call("buff_page", { tab = s:store("tab", tab, true) })
  call("buff_release", {})
  local compact = 0
  for _, item in pairs(s.items) do if item.kind == "compact" then compact = compact + 1 end end
  check(compact == 0, "compact state survived release: " .. compact)
end)

it("registers buff_read with the read_text feature", function()
  local registry = require("straps.registry")
  check(drive.names.buff_read and drive.names.buff_goto, "drive names")
  require("straps-buff").setup()
  check(registry.get("tool.buff_read") ~= nil and registry.get("tool.buff_act").capability == "browser", "feature tool registered")
end)

it("escapes every invisible and concatenation-mark code point, keeps escapes whole when cutting, and folds option groups", function()
  for _, cp in ipairs({ 0x34f, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b, 0x180e, 0x180f, 0x2060, 0x2065, 0x206a, 0x206f, 0x3164,
    0xfe00, 0xfff9, 0xfffb, 0xffa0, 0x600, 0x605, 0x6dd, 0x70f, 0x890, 0x891, 0x8e2, 0x110bd, 0x110cd, 0x13430, 0x1343f, 0x1bca0,
    0x1bca3, 0x1d17a, 0xe0000, 0xe007f, 0xe0080, 0xe0fff, 0xfff0, 0xfff8 }) do
    mock.rows = { row("x", { name = "a" .. vim.fn.nr2char(cp, 1) .. "b" }) }
    local wanted = cp > 0xffff and ("\\u{%x}"):format(cp) or ("\\u%04x"):format(cp)
    local line = lines(call("buff_page", {}))[2]
    check(line == 'text "a' .. wanted .. 'b"', ("U+%04X escaped: %s"):format(cp, line))
  end
  mock.rows = { row("slash", { name = "x\\" }) }
  check(lines(call("buff_page", {}))[2] == 'text "x\\\\"', "backslash escaped")
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 2000 })
  for shift = 0, 5 do
    mock.rows = { row("Ctl", { role = "combobox", kind = "select", depth = 1 }),
      row("pop", { role = "MenuListPopup", name = "", depth = 2 })
    }
    for index = 1, 20 do
      mock.rows[#mock.rows + 1] = row("c" .. index, { role = "option", depth = 3, name = string.rep("a", shift) .. string.rep("\1", 150) })
    end
    local cutline = lines(call("buff_page", {}))[2]
    local before = cutline:match("^(.*) …%[cut%]$")
    local tail = before and before:match("\\[^\\]*$")
    check(before ~= nil and (tail == nil or tail:match("^\\u%x%x%x%x") ~= nil), "cut keeps escapes whole: " .. tostring(tail))
  end
  package.loaded.straps.config.max_tool_result_bytes = nil
  mock.rows = { row("Grp", { role = "combobox", kind = "select", depth = 1 }), row("pop", { role = "MenuListPopup", name = "", depth = 2 }),
    row("First", { role = "group", depth = 3 }), row("One", { role = "option", depth = 4 }),
    row("Second", { role = "group", depth = 3 }), row("Two", { role = "option", depth = 4 }) }
  local grouped = call("buff_page", {})
  check(grouped:find('combobox "Grp" options=["One","Two"]', 1, true) ~= nil and not grouped:find("group", 1, true),
    "option groups folded into the select: " .. grouped)
  mock.rows = { row("Price", { role = "heading", level = 2 }), row("Price text", { name = "Price" }),
    row("Go", { role = "button" }), row("Go text", { name = "Go" }) }
  local repeated = call("buff_page", {})
  check(has_line(repeated, 'text "Price"') and not has_line(repeated, 'text "Go"'),
    "text repeating a heading is kept and text repeating a control is dropped: " .. repeated)
  mock.rows = { row("Agree", { role = "checkbox", checked = true }), row("Find", { role = "searchbox" }) }
  local plain = call("buff_page", {})
  check(plain:find('checkbox "Agree" checked=true\n', 1, true) ~= nil, "checked state shown without a kind: " .. plain)
  check(plain:find('searchbox "Find" not fillable', 1, true) ~= nil, "searchbox without a text kind not fillable: " .. plain)
end)

it("advises on refusals, notes dead clicks, shortens diff headers and skips waits after failures", function()
  call("buff_page", {})
  local refusals = {
    { "select", "ambiguous select value",
      "; several options share this label; read the option values with buff_evaluate, then select by value" },
    { "check", "unsupported checkbox", "; Buff checks only native checkboxes; use click" },
    { "fill", "unsupported text control",
      "; Buff cannot fill this control (number, date, rich-text, or custom input); set it with buff_evaluate" },
    { "submit", "form validation failed", "; fill or correct the named field, then submit again" },
    { "follow", "follow refuses javascript: URLs; use activate", "; the link runs page script; use click" },
    { "click", "node expired or unknown", "; call buff_page" },
    { "click", "document replaced", "; call buff_page" },
    { "click", "stale node identity", "; call buff_page" },
  }
  for _, case in ipairs(refusals) do
    local fail = function(request) return failed(request, case[2]) end
    mock.results.set_control, mock.results.submit, mock.results.activate, mock.results.follow = fail, fail, fail, fail
    local text = call("buff_act", { ref = case[1] == "follow" and "e4" or "e3", action = case[1], value = "v" })
    check(text:sub(-#case[3]) == case[3], case[2] .. " advice: " .. text)
  end
  mock.results.set_control, mock.results.submit, mock.results.activate, mock.results.follow = nil, nil, nil, nil
  local dead = call("buff_act", { ref = "e3", action = "click" })
  check(lines(dead)[2]:match("^%[untrusted page%] tab=b%d+:tab:%d+$") ~= nil, "unchanged url and title left out: " .. dead)
  check(has_line(dead, DEAD_NOTE),
    "dead button click note: " .. dead)
  check(not call("buff_act", { ref = "e4", action = "click" }):find("if this button submits", 1, true), "no note for a link click")
  mock.tabs[1].title = "Renamed"
  mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { name = "Renamed" })
  check(call("buff_act", { ref = "e1", action = "fill", value = "x" }):find('title="Renamed"', 1, true) ~= nil,
    "changed title shown in the diff header")
  mock.tabs[1].title = "stale.html?q=1"
  mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { name = "Document title" })
  local titled = call("buff_page", {})
  check(titled:find('title="Document title"', 1, true) ~= nil, "the header takes the title from the document: " .. titled)
  mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { name = "" })
  local untitled = call("buff_page", {})
  check(untitled:find('title="stale.html?q=1"', 1, true) ~= nil, "an untitled document falls back to the tab title: " .. untitled)
  mock.calls = {}
  call("buff_act", { steps = { { ref = "e3", action = "click" }, { ref = "e99", action = "click" } }, wait = { text = "x" } })
  local wait
  for _, request in ipairs(mock.calls) do if request.action == "wait" then wait = request end end
  check(wait ~= nil and wait.text == nil and wait.settle == 250, "a failed later step keeps the settle and drops the wait")
  mock.calls = {}
  call("buff_act", { ref = "e99", action = "click", wait = { text = "x" } })
  check(actions() == "", "a failed first step returns without waiting or a snapshot: " .. actions())
  mock.results.set_control = function(request) mock.cancelled = true; return record(request) end
  mock.calls = {}
  local halted = call("buff_act", { steps = { { ref = "e1", action = "fill", value = "a" }, { ref = "e1", action = "fill", value = "b" } },
    wait = { text = "x" } })
  mock.results.set_control, mock.cancelled = nil, false
  check(actions() == "set_control" and has_line(halted, "cancelled before step 2") and not halted:find("failed wait", 1, true),
    "cancellation between steps drops the wait: " .. halted)
  mock.results.read_text = function(request) return record(request, { outcome = "unresolved", state = "observer_detached" }) end
  local unread = call("buff_read", {})
  check(unread:find("failed read", 1, true) ~= nil and not unread:find("do not retry", 1, true), "unresolved read: " .. unread)
  mock.results.snapshot = function(request) return record(request, { outcome = "unresolved", state = "observer_detached" }) end
  local unsnapped = call("buff_page", {})
  check(unsnapped:find("failed snapshot", 1, true) ~= nil and not unsnapped:find("do not retry", 1, true),
    "unresolved snapshot: " .. unsnapped)
end)

it("starts a browser for a new tab, reports new tab failures and gates early calls", function()
  local ok, err = pcall(call, "buff_act", { ref = "e1", action = "click" })
  check(not ok and tostring(err):find("refs expired or unknown", 1, true) ~= nil, "buff_act before any page: " .. tostring(err))
  mock.features.read_text = nil
  ok, err = pcall(call, "buff_read", {})
  check(not ok and tostring(err):find("requires Buff features.read_text", 1, true) ~= nil, "buff_read feature gate: " .. tostring(err))
  mock.features.read_text = true
  mock.status = { state = "stopped" }
  mock.results.start = function(request) mock.status = { state = "running", browser = browser }; return record(request) end
  call("buff_goto", { url = "https://x.test", new_tab = true })
  check(actions():sub(1, 13) == "start,new_tab" and mock.calls[2].target.browser == browser,
    "new tab after start targets the started browser: " .. actions())
  mock.results.new_tab = function(request) return failed(request, "tab refused") end
  mock.calls = {}
  local refused = call("buff_goto", { url = "https://x.test", new_tab = true })
  check(refused:find('failed new_tab: "tab refused"', 1, true) ~= nil and actions() == "new_tab", "new tab failure: " .. refused)
end)

it("numbers refs per session, renews tab tokens, and refuses locked fields and script links before dispatch", function()
  call("buff_page", {})
  local s = sessions.get(buffer, package.loaded["buff.api"])
  local token = lines(call("buff_page", {}))[1]:match("tab=(%S+)")
  s.items[token].created = s.items[token].created - 590
  call("buff_page", {})
  check(s.items[token].created > vim.uv.hrtime() / 1e9 - 5, "a printed tab token is renewed")
  mock.rows = { row("Off", { role = "textbox", kind = "text", disabled = true, editable = false }),
    row("Fixed", { role = "textbox", kind = "text", readonly = true, editable = false }),
    row("Script", { role = "link", url = " JavaScript:alert(1)" }), row("Pay", { role = "Iframe" }),
    row("blankframe", { role = "Iframe", name = "" }), row("More", { role = "DisclosureTriangle" }),
    row("Note", { role = "link", url = "https://site.test/a#n1" }) }
  mock.document = "locked"
  local text = call("buff_page", {})
  local off, fixed = text:match('%[e(%d+)%] textbox "Off"'), text:match('%[e(%d+)%] textbox "Fixed"')
  local script = text:match('%[e(%d+)%] link "Script"')
  check(tonumber(off) > 1, "refs continue after the earlier pages: " .. text)
  check(has_line(text, 'frame "Pay"') and has_line(text, "frame"), "frames get lines: " .. text)
  check(text:find('%[e%d+%] summary "More"') ~= nil, "a details summary gets a ref: " .. text)
  check(text:find('link "Note" url="#n1"', 1, true) ~= nil, "a same-document link shows its fragment: " .. text)
  mock.calls = {}
  local disabled = call("buff_act", { ref = "e" .. off, action = "fill", value = "x" })
  check(disabled == "failed fill e" .. off .. ": the page made this field disabled; complete the step that enables it, or ask the user",
    "disabled fill refused: " .. disabled)
  local readonly = call("buff_act", { ref = "e" .. fixed, action = "check" })
  check(readonly:find("made this field read-only", 1, true) ~= nil, "read-only check refused: " .. readonly)
  local scripted = call("buff_act", { ref = "e" .. script, action = "follow" })
  check(scripted == "failed follow e" .. script .. ": the link runs page script; use click" and #mock.calls == 0,
    "script link follow refused before dispatch: " .. scripted)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  mock.document = "other"
  mock.rows = { row("Elsewhere", { role = "button" }) }
  local other = call("buff_page", { tab = s:store("tab", other_tab, true) })
  check(not other:find("[e1]", 1, true), "a second tab continues the session's numbering: " .. other)
  local elsewhere = tonumber(other:match('%[e(%d+)%] button "Elsewhere"'))
  check(elsewhere and elsewhere > tonumber(script), "a second tab continues the session's numbering: " .. other)
  mock.calls = {}
  local foreign = call("buff_act", { ref = "e" .. off, action = "click" })
  check(foreign == ("failed click e%s: e%s is from tab=%s; pass that tab"):format(off, off, token) and #mock.calls == 0,
    "a ref from another tab names its tab: " .. foreign)
end)

it("caps new tab notes, places the dead click note, pages past the end, and stops after cancellation", function()
  call("buff_page", {})
  local extra = {}
  mock.results.activate = function(request)
    for index = 1, 7 do
      extra[index] = {}
      mock.tabs[#mock.tabs + 1] = { tab = extra[index], url = "https://site.test/p" .. index, title = "P" }
    end
    return record(request)
  end
  local many = call("buff_act", { ref = "e3", action = "click" })
  mock.results.activate = nil
  check(select(2, many:gsub("note: new tab opened", "")) == 5
    and has_line(many, "note: 2 more new tabs opened; list them with buff_inspect kind=tabs"),
    "new tab notes capped: " .. many)
  check(not many:find("if this button submits", 1, true), "no dead click note when a tab opened: " .. many)
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.rows[#mock.rows + 1] = row("Fresh", { role = "button" })
  local changed = call("buff_act", { ref = "e3", action = "click" })
  check(changed:find("+ [e", 1, true) ~= nil and not changed:find("if this button submits", 1, true),
    "no dead click note when the page changed: " .. changed)
  local filled = call("buff_act", { steps = { { ref = "e3", action = "click" }, { ref = "e1", action = "fill", value = "z" } } })
  check(not filled:find("if this button submits", 1, true), "a later fill clears the clicked ref: " .. filled)
  local paged = call("buff_page", {})
  local total = tonumber(paged:match("rows=%d+%-%d+/(%d+)"))
  local ok, err = pcall(call, "buff_page", { offset = total + 5 })
  check(not ok and tostring(err):find("past the end of the page", 1, true) ~= nil, "offset past the end refused: " .. tostring(err))
  mock.results.activate = function(request) mock.cancelled = true; return record(request) end
  mock.calls = {}
  local halted = call("buff_act", { steps = { { ref = "e3", action = "click" }, { ref = "e3", action = "click" } } })
  mock.results.activate, mock.cancelled = nil, false
  check(actions() == "activate" and has_line(halted, "cancelled before step 2"), "cancellation returns without wait or snapshot: "
    .. actions())
end)

it("changes option lists in diffs, shows URL changes in headers, and cuts tag escapes whole", function()
  mock.rows = { row("Pick", { role = "combobox", kind = "select", value = "A" }),
    row("pop", { role = "MenuListPopup", name = "", depth = 2 }),
    row("A", { role = "option", depth = 3 }), row("B", { role = "option", depth = 3 }) }
  call("buff_page", {})
  mock.rows[1] = row("Pick", { role = "combobox", kind = "select", value = "C" })
  mock.rows[4] = row("C", { role = "option", depth = 3 })
  local diff = call("buff_act", { ref = "e1", action = "select", value = "C" })
  check(diff:find('~ [e1] combobox "Pick" value="C" options=["A","C"]', 1, true) ~= nil, "changed options shown in a ~ line: " .. diff)
  mock.tabs[1].url = "https://site.test/a#moved"
  local moved = call("buff_act", { ref = "e1", action = "select", value = "C" })
  check(lines(moved)[2]:find('url="https://site.test/a#moved"', 1, true) ~= nil, "a URL change shows the full header: " .. moved)
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 2000 })
  for shift = 0, 9 do
    mock.rows = { row("Tag", { role = "combobox", kind = "select", depth = 1 }),
      row("pop", { role = "MenuListPopup", name = "", depth = 2 })
    }
    for index = 1, 20 do
      mock.rows[#mock.rows + 1] = row("t" .. index, { role = "option", depth = 3,
        name = string.rep("a", shift) .. string.rep("\243\160\129\129", 40) })
    end
    local cutline = lines(call("buff_page", {}))[2]
    local before = cutline:match("^(.*) …%[cut%]$")
    local tail = before and before:match("\\[^\\]*$")
    check(before ~= nil and (tail == nil or tail:match("^\\u{%x+}") ~= nil), "cut keeps tag escapes whole: " .. tostring(tail))
  end
  package.loaded.straps.config.max_tool_result_bytes = nil
end)

it("chooses advice from Buff refusal codes so page text cannot select it", function()
  call("buff_page", {})
  mock.features.refusal_codes = true
  local password = "; Buff does not fill password fields; ask the user to enter the value"
  local cases = {
    { "fill", "control_refused", "password fields cannot be filled", password },
    { "fill", "javascript_exception", "control cannot be edited", nil },
    { "fill", "operation_failed", "password fields cannot be filled", nil },
    { "click", "control_refused", "password fields cannot be filled", nil },
    { "fill", "control_refused", "unsupported text control", "; Buff cannot fill this control (number, date, rich-text, or custom input); "
      .. "set it with buff_evaluate" },
    { "select", "control_refused", "ambiguous select value",
      "; several options share this label; read the option values with buff_evaluate, then select by value" },
    { "select", "control_refused", "unsupported select value", "; list the options with buff_page find=<part of the label>; "
      .. "select a label cut with … by its value, read with buff_evaluate" },
    { "check", "control_refused", "unsupported checkbox", "; Buff checks only native checkboxes; use click" },
    { "select", "control_refused", "unsupported control", "; Buff cannot select this control; fill text boxes, select native selects, "
      .. "check native checkboxes, click other controls, or use buff_evaluate" },
    { "fill", "control_refused", "control cannot be edited", "; the field is disabled or read-only; complete the step that enables it, "
      .. "or ask the user" },
    { "check", "operation_failed", "control cannot be edited", "; the field is disabled or read-only; complete the step that enables it, "
      .. "or ask the user" },
    { "submit", "submit_refused", "submit refused: submit button is disabled", "; complete the step that enables it, or ask the user" },
    { "click", "javascript_exception", "node action failed: Error: control cannot be edited", nil },
    { "click", "control_refused", "control cannot be edited", nil },
    { "submit", "submit_refused", 'submit refused: form validation failed at "x control cannot be edited": bad',
      "; fill or correct the named field, then submit again" },
    { "submit", "submit_refused", "submit refused: node has no form", "; click the page's search or submit button instead" },
    { "click", "operation_failed", "unsupported control", "; Buff cannot click this control; fill text boxes, select native selects, "
      .. "check native checkboxes, click other controls, or use buff_evaluate" },
    { "follow", "operation_failed", "follow refuses file: URLs from this page; use activate", "; use click" },
    { "click", "control_refused", "stale node identity", "; call buff_page" },
    { "click", "operation_failed", "page said node expired or unknown", nil },
    { "submit", "javascript_exception", "node action failed: Error: node has no form", nil },
  }
  for _, case in ipairs(cases) do
    local fail = function(request)
      return failed(request, case[3], case[2])
    end
    mock.results.set_control, mock.results.submit, mock.results.activate, mock.results.follow = fail, fail, fail, fail
    local text = call("buff_act", { ref = case[1] == "follow" and "e4" or "e3", action = case[1], value = "v" })
    if case[4] then
      check(text:sub(-#case[4]) == case[4], case[2] .. " " .. case[3] .. " advice: " .. text)
    else
      check(lines(text)[1]:sub(-1) == '"', case[2] .. " " .. case[3] .. " gets no advice: " .. text)
    end
  end
end)

it("judges the dead click note on unfiltered changes outside edited fields", function()
  call("buff_page", {})
  mock.results.set_control = function(request)
    mock.rows[6] = row("Name", { role = "textbox", kind = "text", value = "new", editable = true, depth = 2 })
    return record(request)
  end
  local combined = call("buff_act", { steps = { { ref = "e1", action = "fill", value = "new" }, { ref = "e3", action = "click" } } })
  check(combined:find('~ [e1] textbox "Name" value="new"', 1, true) ~= nil and has_line(combined, EDITED_NOTE),
    "fill then a dead click still gets the note: " .. combined)
  mock.results.set_control = nil
  mock.results.activate = function(request)
    mock.rows[#mock.rows + 1] = row("Error", { name = "Error: name required" })
    return record(request)
  end
  local filtered = call("buff_act", { ref = "e3", action = "click", interactive = true })
  mock.results.activate = nil
  check(not filtered:find("if this button submits", 1, true), "a change hidden by interactive suppresses the note: " .. filtered)
  mock.results.set_control = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://site.test/pop", title = "Pop" }
    return record(request)
  end
  local filled = call("buff_act", { ref = "e1", action = "fill", value = "z" })
  mock.results.set_control = nil
  check(not filled:find("new tab opened", 1, true), "a fill reports no new tab notes: " .. filled)
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.results.activate = function(request) mock.cancelled = true; return record(request) end
  mock.calls = {}
  local halted = call("buff_act", { ref = "e3", action = "click" })
  mock.results.activate, mock.cancelled = nil, false
  check(actions() == "activate" and halted == "ok click e3", "a cancellation during the last step returns at once: " .. halted)
end)

it("refuses locked edits only before the first success and keeps clicks and script-link clicks dispatching", function()
  mock.features.refusal_codes = true
  mock.rows = { row("Promo", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Code", { role = "textbox", kind = "text", disabled = true, editable = false }),
    row("Sel", { role = "combobox", kind = "select", disabled = true, editable = false }),
    row("Box", { role = "checkbox", kind = "checkbox", checked = true, readonly = true }),
    row("Both", { role = "textbox", kind = "text", disabled = true, readonly = true }),
    row("Script", { role = "link", url = "javascript:void 0" }), row("Local", { role = "link", url = "file:///etc/hostname" }),
    row("D", { role = "Date" }), row("C", { role = "ColorWell", value = "#000000" }), row("T", { role = "InputTime" }),
    row("DT", { role = "DateTime" }) }
  local text = call("buff_page", {})
  check(has_line(text, '[e5] textbox "Both" disabled readonly'), "both flags: " .. text)
  check(has_line(text, '[e8] Date "D" not fillable') and has_line(text, '[e9] ColorWell "C" value="#000000" not fillable')
    and has_line(text, '[e10] InputTime "T" not fillable') and has_line(text, '[e11] DateTime "DT" not fillable'),
    "date and color inputs get refs: " .. text)
  mock.calls = {}
  check(call("buff_act", { ref = "e3", action = "select", value = "x" }):find("made this field disabled", 1, true) ~= nil
    and call("buff_act", { ref = "e4", action = "uncheck" }):find("made this field read-only", 1, true) ~= nil
    and call("buff_act", { ref = "e5", action = "fill", value = "x" }):find("made this field disabled", 1, true) ~= nil
    and #mock.calls == 0, "locked select, uncheck and fill refused before dispatch")
  check(call("buff_act", { ref = "e7", action = "follow" })
    == "failed follow e7: follow does not open file: links from this page; use click"
    and #mock.calls == 0, "follow to a file: link from an https page refused before dispatch")
  call("buff_act", { ref = "e2", action = "click" })
  call("buff_act", { ref = "e6", action = "click" })
  check(actions():find("^activate.*activate") ~= nil, "clicks on a disabled field and a script link dispatch: " .. actions())
  local enabled = call("buff_act", { steps = { { ref = "e1", action = "check" }, { ref = "e2", action = "fill", value = "X" } } })
  check(enabled:find("ok fill e2", 1, true) ~= nil, "a field enabled by an earlier step is filled: " .. enabled)
  mock.results.set_control = function(request)
    if request.kind == "text" then
      return failed(request, "control cannot be edited", "operation_failed")
    end
    return record(request)
  end
  local still = call("buff_act", { steps = { { ref = "e1", action = "check" }, { ref = "e2", action = "fill", value = "X" } } })
  mock.results.set_control = nil
  check(lines(still)[2] == 'failed fill e2: "control cannot be edited"; the field is disabled or read-only; '
    .. "complete the step that enables it, or ask the user", "a field still locked after earlier steps gets the locked advice: " .. still)
end)

it("pages to the last line, matches escaped options, renders fragments, and refuses moved cut URLs", function()
  local paged = call("buff_page", {})
  local total = tonumber(paged:match("rows=%d+%-%d+/(%d+)"))
  check(lines(call("buff_page", { offset = total }))[2] ~= nil, "offset equal to the line count is accepted")
  check(not pcall(call, "buff_page", { offset = total + 1 }), "offset one past the last line is refused")
  check(has_line(call("buff_page", { find = "zzz" }), PAGE_MISS), "an empty find result says so")
  mock.rows = { row("Pick", { role = "combobox", kind = "select", value = "A" }),
    row("pop", { role = "MenuListPopup", name = "", depth = 2 }), row("A", { role = "option", depth = 3 }),
    row('Say "hi"', { role = "option", depth = 3 }) }
  check(call("buff_page", { find = 'say \\"hi' }):find('matching=["Say \\"hi\\""]', 1, true) ~= nil, "escaped find matches an option")
  check(not call("buff_page", { find = 'say "hi' }):find("matching=", 1, true), "raw find does not match the escaped option")
  mock.tabs[1].url = "https://site.test/a#top"
  mock.rows = { row("N", { role = "link", url = "https://site.test/a#n1" }), row("AB", { role = "link", url = "https://site.test/ab" }),
    row("AX", { role = "link", url = "https://site.test/a/x" }) }
  mock.document = "frag"
  local frag = call("buff_page", {})
  check(frag:find('link "N" url="#n1"', 1, true) and frag:find('link "AB" url="/ab"', 1, true)
    and frag:find('link "AX" url="/a/x"', 1, true), "fragment links on a page with a fragment: " .. frag)
  local long = "https://site.test/" .. string.rep("q", 9000)
  mock.tabs[1].url = long
  mock.results.read_text = function(request)
    return record(request, { value = { url = long:sub(1, 8192), title = "", text = string.rep("t", 100), truncated = false } })
  end
  call("buff_read", { limit = 10 })
  mock.tabs[1].url = "https://elsewhere.test/"
  check(not pcall(call, "buff_read", { offset = 11, limit = 10 }), "a cut URL that no longer prefixes the tab URL refuses paging")
  local ok, err = pcall(call, "buff_goto", { url = " javascript:alert(1)" })
  check(not ok and tostring(err):find("javascript: URLs are refused", 1, true) ~= nil, "goto refuses leading-space javascript")
end)

it("counts hidden removals for the dead click note, skips the snapshot after a cancelled wait, and follows same-scheme links", function()
  call("buff_page", {})
  mock.results.activate = function(request)
    table.remove(mock.rows, 14)
    return record(request)
  end
  local removed = call("buff_act", { ref = "e3", action = "click", interactive = true })
  mock.results.activate = nil
  check(has_line(removed, "no line matches find or interactive") and not removed:find("if this button submits", 1, true),
    "a hidden removed row suppresses the note: " .. removed)
  mock.results.wait = function(request) mock.cancelled = true; return record(request) end
  mock.calls = {}
  local waited = call("buff_act", { ref = "e3", action = "click" })
  mock.results.wait, mock.cancelled = nil, false
  check(actions() == "activate,wait" and waited == "ok click e3",
    "a cancellation during the post-click wait skips the snapshot: " .. waited)
  mock.tabs[1].url = "data:text/html,a"
  mock.rows = { row("Next", { role = "link", url = "data:text/html,b" }) }
  mock.document = "data"
  local next_ref = call("buff_page", {}):match('%[e(%d+)%] link "Next"')
  mock.calls = {}
  local followed = call("buff_act", { ref = "e" .. next_ref, action = "follow" })
  check(actions():find("^follow") ~= nil, "a link with the page's scheme is followed: " .. followed)
end)

it("folds date sub-fields, keeps refs for re-rendered rows, and keeps numbering across release", function()
  mock.rows = { row("When", { role = "Date" }), row("Month", { role = "spinbutton", value = "0", depth = 2 }),
    row("Picker", { role = "button", name = "Show date picker", depth = 2 }), row("Go", { role = "button" }),
    row("Docs", { role = "link", url = "https://site.test/docs" }), row("Docs text", { name = "Read the docs" }) }
  local text = call("buff_page", {})
  check(has_line(text, '[e1] Date "When" not fillable') and not text:find("spinbutton", 1, true)
    and not text:find("date picker", 1, true), "date sub-fields fold into the date row: " .. text)
  local fresh = {}
  mock.results.activate = function(request)
    mock.rows[5] = vim.tbl_extend("force", mock.rows[5], { node = fresh })
    mock.rows[6] = vim.tbl_extend("force", mock.rows[6], { node = {} })
    return record(request)
  end
  local rebuilt = call("buff_act", { ref = "e2", action = "click" })
  mock.results.activate = nil
  check(has_line(rebuilt, "no visible change") and not rebuilt:find("\n[+-] ") and has_line(rebuilt, DEAD_NOTE),
    "identical re-rendered rows print no change: " .. rebuilt)
  mock.calls = {}
  call("buff_act", { ref = "e3", action = "follow" })
  check(mock.calls[1].target.node == fresh, "the re-rendered link keeps its ref")
  mock.results.activate = function(request)
    mock.rows[5] = vim.tbl_extend("force", mock.rows[5], { node = {} })
    mock.rows[#mock.rows + 1] = vim.tbl_extend("force", mock.rows[5], { node = {} })
    return record(request)
  end
  local doubled = call("buff_act", { ref = "e2", action = "click" })
  mock.results.activate = nil
  check(has_line(doubled, '- [e3] link "Docs" url="/docs"') and has_line(doubled, '+ [e4] link "Docs" url="/docs"'),
    "unequal counts of identical rows print both sides: " .. doubled)
  sessions.get(buffer, package.loaded["buff.api"]):release()
  local after = call("buff_page", {})
  check(has_line(after, '[e6] Date "When" not fillable'), "ref numbers continue after release: " .. after)
end)

it("advises after enabling steps, radio checks, disabled clicks, failed later steps, and cancelled page waits", function()
  mock.features.refusal_codes = true
  mock.rows = { row("Promo", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Secret", { role = "textbox", kind = "text", disabled = true, editable = false }),
    row("Pro", { role = "radio", checked = false }), row("Send", { role = "button", disabled = true }),
    row("Go", { role = "button" }) }
  call("buff_page", {})
  mock.results.set_control = function(request)
    if request.kind == "text" then
      return failed(request, "password fields cannot be filled", "control_refused")
    end
    return record(request)
  end
  local pw = call("buff_act", { steps = { { ref = "e1", action = "check" }, { ref = "e2", action = "fill", value = "x" } } })
  mock.results.set_control = nil
  check(lines(pw)[2] == 'failed fill e2: "password fields cannot be filled"; Buff does not fill password fields; '
    .. "ask the user to enter the value",
    "a refusal after an enabling step keeps Buff's reason: " .. pw)
  mock.calls = {}
  check(call("buff_act", { ref = "e3", action = "check" })
    == "failed check e3: Buff checks only native checkboxes; use click on the radio button" and #mock.calls == 0,
    "check on a radio button is refused before dispatch")
  check(call("buff_act", { ref = "e3", action = "uncheck" })
    == "failed uncheck e3: Buff checks only native checkboxes; use click on the radio button" and #mock.calls == 0,
    "uncheck on a radio button is refused before dispatch")
  local disabled = call("buff_act", { ref = "e4", action = "click" })
  check(has_line(disabled, "note: the button is disabled; complete the step that enables it, or ask the user")
    and not disabled:find("if this button submits", 1, true), "a click on a disabled button says how to enable it: " .. disabled)
  mock.results.activate = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://site.test/popup", title = "Popup" }
    return record(request)
  end
  local opened = call("buff_act", { ref = "e4", action = "click" })
  mock.results.activate = function(request)
    mock.tabs[2].url = "https://site.test/chat"
    return record(request)
  end
  local moved = call("buff_act", { ref = "e5", action = "click" })
  mock.results.activate = function(request)
    mock.tabs[2].url = "https://site.test/chat#t1"
    return record(request)
  end
  local hashed = call("buff_act", { ref = "e5", action = "click" })
  mock.results.activate = function(request)
    mock.tabs[2].url = "https://site.test/" .. string.rep("p", 400)
    return record(request)
  end
  local long = call("buff_act", { ref = "e5", action = "click" })
  local long_url = long:match('navigated to url=("[^"]*")')
  check(long_url ~= nil and #long_url < 200, "a navigated note cuts a long URL: " .. long)
  mock.tabs[2].url = "https://site.test/chat#t1"
  check(not hashed:find("navigated to", 1, true) and has_line(hashed, DEAD_NOTE),
    "a fragment change in another tab is not a navigation and keeps the dead-click note: " .. hashed)
  mock.results.activate = function(request)
    mock.tabs[1].url = "https://site.test/next"
    return record(request)
  end
  local own = call("buff_act", { ref = "e5", action = "click" })
  mock.tabs[1].url = "https://site.test/a"
  check(not own:find("navigated to", 1, true), "a click that navigates the acted tab prints no other-tab note: " .. own)
  for index = 3, 8 do mock.tabs[index] = { tab = "b1:tab:" .. (90 + index), url = "https://other.test/" .. index, title = "O" } end
  call("buff_page", {})
  mock.results.activate = function(request)
    for index = 3, 8 do mock.tabs[index].url = "https://other.test/next" .. index end
    return record(request)
  end
  local many = call("buff_act", { ref = "e5", action = "click" })
  for index = 8, 3, -1 do mock.tabs[index] = nil end
  local _, notes = many:gsub("navigated to url=", "")
  check(notes == 5 and many:find("\nnote: 1 more tab navigated; list them with buff_inspect kind=tabs\n", 1, true) ~= nil,
    "navigated tabs past five are counted: " .. many)
  mock.results.activate = nil
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  check(moved:find('note: tab=b%d+:tab:%d+ navigated to url="https://site.test/chat"; pass tab to use it') ~= nil
    and not moved:find("changed nothing", 1, true),
    "a click that navigates another open tab notes it and gets no dead-click note: " .. moved)
  check(opened:find("note: new tab opened", 1, true) ~= nil and not opened:find("navigated to", 1, true)
    and not opened:find("the button is disabled", 1, true),
    "a click on a disabled button that opened a tab gets no disabled note: " .. opened)
  local later = call("buff_act", { steps = { { ref = "e5", action = "click" }, { ref = "e2", action = "fill" } } })
  check(later:find("failed fill e2: value required", 1, true) ~= nil and not later:find("note: the", 1, true),
    "a failed later step suppresses the click note: " .. later)
  mock.results.wait = function(request) mock.cancelled = true; return record(request) end
  mock.calls = {}
  local waited = call("buff_page", { wait = { text = "x" } })
  mock.results.wait, mock.cancelled = nil, false
  check(actions() == "wait" and waited == "", "a cancelled page wait skips the snapshot: " .. waited)
end)

it("makes offset calls set the current tab and renew the token, and pages text on error pages", function()
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" }, { tab = other_tab, url = "https://site.test/b", title = "B" } }
  local s = sessions.get(buffer, package.loaded["buff.api"])
  s.current_tab = tab
  local first = call("buff_page", { limit = 2 })
  local token = first:match("tab=(%S+)")
  local aged = s.items[token].created - 300
  s.items[token].created = aged
  s.current_tab = other_tab
  call("buff_page", { tab = token, offset = 3 })
  check(s.current_tab == tab, "offset with tab makes that tab current")
  check(s.items[token].created > aged, "an offset call renews the tab token")
  mock.tabs = { { tab = tab, url = "https://nonexistent.invalid/", title = "" } }
  mock.results.read_text = function(request)
    local value = { url = "chrome-error://chromewebdata/", title = "", text = string.rep("t", 100), truncated = false }
    return record(request, { value = value })
  end
  call("buff_read", { limit = 10 })
  local ok, paged = pcall(call, "buff_read", { offset = 11, limit = 10 })
  check(ok and lines(paged)[2] == '"\226\128\166tttttttttt"',
    "paging works when the read URL differs from the tab URL: " .. tostring(paged))
  call("buff_read", { tab = token, limit = 10 })
  s.current_tab = other_tab
  call("buff_read", { tab = token, offset = 11, limit = 10 })
  check(s.current_tab == tab, "buff_read offset with tab makes that tab current")
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  local other_token = s:store("tab", other_tab, true)
  local elsewhere = call("buff_act", { tab = other_token, ref = "e1", action = "click" })
  check(s.current_tab == other_tab, "buff_act with tab makes that tab current even when that tab has no page")
  check(elsewhere:find("^failed click e1: e1 is from tab=") ~= nil, "a ref from another tab is named when this tab has no page: "
    .. elsewhere)
  mock.tabs[1], mock.tabs[2] = mock.tabs[2], nil
  local closed_ok, closed = pcall(call, "buff_act", { tab = other_token, ref = "e1", action = "click" })
  check(not closed_ok and tostring(closed):find("refs expired or unknown for this tab", 1, true) ~= nil,
    "a ref from a closed tab is not named as another tab's ref: " .. tostring(closed))
end)

it("follows web links from other schemes, keeps locked advice to edits, and explains an empty interactive page", function()
  mock.tabs[1].url = "data:text/html,a"
  mock.rows = { row("Web", { role = "link", url = "https://site.test/x" }), row("Plain", { role = "link", url = "http://site.test/y" }),
    row("Off", { role = "button", disabled = true }) }
  mock.document = "data"
  call("buff_page", {})
  mock.calls = {}
  call("buff_act", { ref = "e1", action = "follow" })
  call("buff_act", { ref = "e2", action = "follow" })
  check(actions() == "follow,snapshot,follow,snapshot", "https and http links are followed from a data: page: " .. actions())
  mock.results.activate = function(request)
    return failed(request, "unsupported control", "operation_failed")
  end
  local refused = call("buff_act", { ref = "e3", action = "click" })
  mock.results.activate = nil
  check(lines(refused)[1] == 'failed click e3: "unsupported control"; Buff cannot click this control; fill text boxes, select native '
    .. "selects, check native checkboxes, click other controls, or use buff_evaluate",
    "a refused click on a disabled button gets the generic advice: " .. refused)
  mock.rows = { row("Only text", { name = "Just words" }) }
  check(has_line(call("buff_page", { interactive = true }), "no line matches find or interactive"),
    "interactive on a page without refs says no line matches")
end)

it("keeps refs off reordered rows, notes replaced elements, marks filtered counts, and ignores page text for locked advice", function()
  mock.rows = { row("Alice", { name = "Alice" }), row("DelA", { role = "button", name = "Delete" }),
    row("Bob", { name = "Bob" }), row("DelB", { role = "button", name = "Delete" }), row("Sort", { role = "button" }) }
  call("buff_page", {})
  local bob_delete = {}
  mock.results.activate = function(request)
    mock.rows = { vim.tbl_extend("force", row("Bob", { name = "Bob" }), { node = {} }),
      vim.tbl_extend("force", row("DelB", { role = "button", name = "Delete" }), { node = bob_delete }),
      vim.tbl_extend("force", row("Alice", { name = "Alice" }), { node = {} }),
      vim.tbl_extend("force", row("DelA", { role = "button", name = "Delete" }), { node = {} }), row("Sort", { role = "button" }) }
    return record(request)
  end
  local sorted = call("buff_act", { ref = "e3", action = "click" })
  mock.results.activate = nil
  check(lines(sorted)[2] == "most rows changed; the page follows" and has_line(sorted, '[e4] button "Delete"')
    and not sorted:find("[e1]", 1, true), "a re-rendered list prints the page with new refs: " .. sorted)
  mock.calls = {}
  check(call("buff_act", { ref = "e1", action = "click" }):find("unknown ref", 1, true) ~= nil and #mock.calls == 0,
    "an old ref from a reordered list does not name another item")
  local replacement = {}
  mock.results.activate = function(request)
    if request.target.node == nodes["Sort"] then return record(request) end
    mock.rows[2] = vim.tbl_extend("force", mock.rows[2], { node = replacement })
    return failed(request, "node expired or unknown", "operation_failed")
  end
  local expired = call("buff_act", { steps = { { ref = "e3", action = "click" }, { ref = "e4", action = "click" } } })
  mock.results.activate = nil
  check(has_line(expired, "note: e4 now names the element that replaced it; retry the step"),
    "a step whose element the page replaced says to retry the ref: " .. expired)
  check(call("buff_page", { find = "delete" }):match("rows=1%-2/2 filtered") ~= nil, "a filtered page marks its row count")
  check(call("buff_page", {}):find(" filtered", 1, true) == nil, "an unfiltered page has no filtered mark")
  mock.features.refusal_codes = true
  mock.rows = { row("Promo", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Code", { role = "textbox", kind = "text", disabled = true, editable = false }) }
  local locked_page = call("buff_page", {})
  local promo, code = locked_page:match('%[e(%d+)%] checkbox'), locked_page:match('%[e(%d+)%] textbox')
  mock.results.set_control = function(request)
    if request.kind == "text" then
      return failed(request, "Uncaught Error: page says control cannot be edited", "javascript_exception")
    end
    return record(request)
  end
  local steps = { { ref = "e" .. promo, action = "check" }, { ref = "e" .. code, action = "fill", value = "x" } }
  local thrown = call("buff_act", { steps = steps })
  mock.results.set_control = nil
  check(lines(thrown)[2] == "failed fill e" .. code .. ': page script threw "Uncaught Error: page says control cannot be edited"',
    "page error text on a locked ref selects no advice: " .. thrown)
end)

it("gives the disabled-button note despite earlier changes and turns off ref inheritance after a cut state", function()
  mock.rows = { row("Box", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Off", { role = "button", disabled = true }) }
  call("buff_page", {})
  mock.results.set_control = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { checked = true })
    return record(request)
  end
  call("buff_act", { ref = "e1", action = "check", result = "none" })
  mock.results.set_control = nil
  local off = call("buff_act", { ref = "e2", action = "click" })
  check(has_line(off, "note: the button is disabled; complete the step that enables it, or ask the user"),
    "the disabled-button note survives changes left by a result=none call: " .. off)
  mock.rows = { row("Save", { role = "button" }) }
  local saving = call("buff_page", {}):match('%[e(%d+)%] button "Save"')
  mock.results.activate = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { disabled = true })
    return record(request)
  end
  local saved = call("buff_act", { ref = "e" .. saving, action = "click" })
  mock.results.activate = nil
  check(not saved:find("note: the button is", 1, true), "a button the click disabled gets no disabled-button note: " .. saved)
  mock.rows = {}
  for index = 1, 4724 do mock.rows[index] = row("F" .. index, { name = ("%075d"):format(index):rep(2) }) end
  mock.rows[#mock.rows + 1] = row("Del1", { role = "button", name = "Delete" })
  mock.rows[#mock.rows + 1] = row("Del2", { role = "button", name = "Delete" })
  local page = call("buff_page", { find = "Delete" })
  check(page:find("truncated kept=4725 of 4726", 1, true) ~= nil, "the fixture state is cut between the two buttons: " .. page)
  local first = page:match('%[e(%d+)%] button "Delete"')
  mock.results.activate = function(request)
    table.remove(mock.rows, 4725)
    return record(request)
  end
  call("buff_act", { ref = "e" .. first, action = "click" })
  mock.results.activate = nil
  mock.calls = {}
  check(call("buff_act", { ref = "e" .. first, action = "click" }):find("unknown ref", 1, true) ~= nil and #mock.calls == 0,
    "a row that existed past the cut does not take a removed row's ref")
end)

it("keeps unchanged rows out of inheritance and reports an unfiltered no-change with find", function()
  mock.rows = { row("Docs1", { role = "link", name = "Docs", url = "https://site.test/docs" }),
    row("Docs2", { role = "link", name = "Docs", url = "https://site.test/docs" }), row("Go", { role = "button" }) }
  local first = call("buff_page", {})
  local second_ref = select(2, first:match('%[e(%d+)%] link "Docs".-%[e(%d+)%] link "Docs"'))
  local go = first:match('%[e(%d+)%] button "Go"')
  local fresh = {}
  mock.results.activate = function(request)
    mock.rows[2] = vim.tbl_extend("force", mock.rows[2], { node = fresh })
    return record(request)
  end
  local partial = call("buff_act", { ref = "e" .. go, action = "click" })
  mock.results.activate = nil
  check(has_line(partial, "no visible change"), "a re-render of one of two identical rows prints no change: " .. partial)
  mock.calls = {}
  call("buff_act", { ref = "e" .. second_ref, action = "follow" })
  check(mock.calls[1].target.node == fresh, "the re-rendered row keeps its own ref, not the unchanged row's")
  check(has_line(call("buff_act", { ref = "e" .. go, action = "click", find = "Go" }), "no visible change"),
    "find with no change at all says no visible change")
end)

it("keeps refs off buttons whose neighbours moved and notes a retry only for a replaced node", function()
  mock.rows = { row("Alice", { name = "Alice" }), row("DelA", { role = "button", name = "Delete" }),
    row("Bob", { name = "Bob" }), row("DelB", { role = "button", name = "Delete" }), row("Sort", { role = "button" }) }
  local page = call("buff_page", {})
  local alice_delete, sort = page:match('%[e(%d+)%] button "Delete"'), page:match('%[e(%d+)%] button "Sort"')
  mock.results.activate = function(request)
    mock.rows = { row("Bob", { name = "Bob" }), vim.tbl_extend("force", row("DelB", { role = "button", name = "Delete" }), { node = {} }),
      row("Alice", { name = "Alice" }), vim.tbl_extend("force", row("DelA", { role = "button", name = "Delete" }), { node = {} }),
      row("Sort", { role = "button" }) }
    return record(request)
  end
  call("buff_act", { ref = "e" .. sort, action = "click" })
  mock.results.activate = nil
  mock.calls = {}
  check(call("buff_act", { ref = "e" .. alice_delete, action = "click" }):find("unknown ref", 1, true) ~= nil and #mock.calls == 0,
    "a button whose preceding row changed does not keep an old ref")
  local current = call("buff_page", {})
  local kept_ref = current:match('%[e(%d+)%] button "Delete"')
  mock.results.activate = function(request)
    if request.target.node == nodes["Sort"] then return record(request) end
    return failed(request, "node expired or unknown", "operation_failed")
  end
  local unchanged = call("buff_act", { steps = { { ref = "e" .. sort, action = "click" }, { ref = "e" .. kept_ref, action = "click" } } })
  mock.results.activate = nil
  check(not unchanged:find("now names the element", 1, true), "no retry note when the ref still names the same node: " .. unchanged)
end)

it("prints the page for moved rows, notes closed tabs and empty pages, and refuses follow without a URL", function()
  mock.rows = { row("Alice", { name = "Alice" }), row("Bob", { name = "Bob" }), row("Sort", { role = "button" }),
    row("Help", { role = "button" }) }
  local page = call("buff_page", {})
  local sort, help = page:match('%[e(%d+)%] button "Sort"'), page:match('%[e(%d+)%] button "Help"')
  mock.results.activate = function(request)
    mock.rows = { mock.rows[2], mock.rows[1], mock.rows[3], mock.rows[4] }
    return record(request)
  end
  local moved = call("buff_act", { ref = "e" .. sort, action = "click" })
  mock.results.activate = nil
  local out = lines(moved)
  check(out[2] == "rows reordered; the page follows" and out[4] == 'text "Bob"' and out[5] == 'text "Alice"',
    "rows that moved print the page in the new order: " .. moved)
  check(not moved:find("changed nothing", 1, true), "a click that moved rows gets no dead-click note: " .. moved)
  mock.calls = {}
  check(call("buff_act", { ref = "e" .. help, action = "follow" }) == "failed follow e" .. help .. ": this element has no URL; use click"
    and #mock.calls == 0, "follow on a row without a URL is refused before dispatch")
  local message = 'submit refused: form validation failed at "x": node expired or unknown; do not retry; outcome=unknown'
  local refusal = function(request) return failed(request, message, "submit_refused") end
  mock.results.submit = function(request)
    mock.rows[3] = vim.tbl_extend("force", mock.rows[3], { node = {} })
    return refusal(request)
  end
  local refused = call("buff_act", { steps = { { ref = "e" .. help, action = "click" }, { ref = "e" .. sort, action = "submit" } } })
  mock.results.submit = nil
  check(not refused:find("now names the element", 1, true) and not refused:find("(operation ", 1, true),
    "page text in a refusal triggers neither the retry note nor the operation token: " .. refused)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  local other_token = sessions.get(buffer, package.loaded["buff.api"]):store("tab", other_tab, true)
  mock.results.activate = function(request)
    table.remove(mock.tabs, 1)
    return record(request)
  end
  mock.results.snapshot = function(request)
    if #mock.tabs == 2 then
      return record(request, { value = { browser = browser, tab = tab, document = mock.document, rows = mock.rows } })
    end
    return failed(request, "tab expired or unknown", "operation_failed")
  end
  local closed = call("buff_act", { ref = "e" .. help, action = "click" })
  check(has_line(closed, 'failed snapshot: "tab expired or unknown"; the tab closed; pass one of tab=' .. other_token
    .. ", or list tabs with buff_inspect kind=tabs"), "a click that closes the tab names the open tabs: " .. closed)
  mock.tabs = {}
  check(call("buff_page", { tab = other_token }):find("; the tab closed and no tab is open; call buff_goto new_tab=true", 1, true) ~= nil,
    "with no tab open the advice is to open one")
  mock.tabs = { { tab = other_tab, url = "https://site.test/b", title = "B" } }
  forget_tabs()
  check(call("buff_page", { tab = other_token }) == 'failed snapshot: "tab expired or unknown"',
    "a tab that is still listed gets no closed-tab advice")
  mock.results.activate, mock.results.snapshot = nil, nil
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.rows = {}
  check(has_line(call("buff_goto", { url = "https://site.test/app" }),
    "note: the page shows nothing yet; call buff_page with wait.settle, or wait.text for text you expect"),
    "an empty page after goto names the wait to use")
end)

it("gives locked advice for an older Buff's unsupported control on a disabled field", function()
  mock.rows = { row("Agree", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Code", { role = "textbox", kind = "text", disabled = true }), row("Go", { role = "button" }) }
  local page = call("buff_page", {})
  local agree, code, go = page:match('%[e(%d+)%] checkbox'), page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button')
  mock.results.set_control = function(request)
    if request.target.node == nodes["Code"] then
      return failed(request, "unsupported control", "operation_failed")
    end
    return record(request)
  end
  local locked = call("buff_act", { steps = { { ref = "e" .. agree, action = "check" },
    { ref = "e" .. code, action = "fill", value = "1" } } })
  check(has_line(locked, ('failed fill e%s: "unsupported control"; the page made this field disabled; complete the step that enables it, '
    .. "or ask the user"):format(code)), "an older Buff's unsupported control on a disabled field gets locked advice: " .. locked)
  mock.results.activate = function(request)
    return failed(request, "unsupported control", "operation_failed")
  end
  mock.results.set_control = function(request)
    if request.target.node == nodes["Code"] then
      return failed(request, "control cannot be edited", "operation_failed")
    end
    return record(request)
  end
  local other = call("buff_act", { steps = { { ref = "e" .. agree, action = "check" },
    { ref = "e" .. code, action = "fill", value = "1" } } })
  check(has_line(other, ('failed fill e%s: "control cannot be edited"; the field is disabled, read-only, or a password field; '
    .. "complete the step that enables it, or ask the user"):format(code)), "other refusals on a locked field keep their advice: " .. other)
  local clicked = call("buff_act", { steps = { { ref = "e" .. agree, action = "check" }, { ref = "e" .. go, action = "click" } } })
  check(not clicked:find("the page made this field", 1, true), "an unlocked click keeps the generic advice: " .. clicked)
  mock.features.refusal_codes = true
  mock.results.set_control = function(request)
    if request.target.node == nodes["Code"] then return failed(request, "unsupported control", "operation_failed") end
    return record(request)
  end
  local coded = call("buff_act", { steps = { { ref = "e" .. agree, action = "check" },
    { ref = "e" .. code, action = "fill", value = "1" } } })
  mock.features.refusal_codes = nil
  mock.results.set_control, mock.results.activate = nil, nil
  check(coded:find('"unsupported control"; Buff cannot fill this control', 1, true) ~= nil,
    "with refusal codes, unsupported control keeps its own advice: " .. coded)
end)

it("covers inheritance at the first row, gone refs, filters, cannot-edit actions and enabled buttons", function()
  mock.rows = { row("Del1", { role = "button", name = "Delete" }), row("Go", { role = "button" }) }
  call("buff_page", {})
  local fresh = {}
  mock.results.activate = function(request)
    if request.target.node == nodes["Go"] then mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { node = fresh }) end
    return record(request)
  end
  call("buff_act", { ref = "e2", action = "click" })
  mock.calls = {}
  call("buff_act", { ref = "e1", action = "click", result = "none" })
  mock.results.activate = nil
  check(mock.calls[1] and mock.calls[1].target.node == fresh, "a re-rendered first row inherits its ref")
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }), row("Go", { role = "button" }) }
  local page = call("buff_page", {})
  local name, go = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button "Go"')
  mock.results.set_control = function(request)
    table.remove(mock.rows, 1)
    return failed(request, "node expired or unknown", "operation_failed")
  end
  local gone = call("buff_act", { steps = { { ref = "e" .. go, action = "click" }, { ref = "e" .. name, action = "fill", value = "x" } } })
  mock.results.set_control = nil
  check(not gone:find("now names the element", 1, true), "no retry note when the ref names nothing now: " .. gone)
  check(call("buff_page", { interactive = true }):match("rows=1%-1/1 filtered") ~= nil, "interactive marks the count filtered")
  mock.features.refusal_codes = true
  mock.rows = { row("Box", { role = "checkbox", kind = "checkbox", checked = true, editable = true }),
    row("Choice", { role = "combobox", kind = "select", value = "A", editable = true }) }
  page = call("buff_page", {})
  local box, choice = page:match('%[e(%d+)%] checkbox'), page:match('%[e(%d+)%] combobox')
  mock.results.set_control = function(request)
    return failed(request, "control cannot be edited", "operation_failed")
  end
  local unchecked = call("buff_act", { ref = "e" .. box, action = "uncheck" })
  local selected = call("buff_act", { ref = "e" .. choice, action = "select", value = "A" })
  mock.results.set_control, mock.features.refusal_codes = nil, nil
  check(unchecked:find("; the field is disabled or read-only; complete", 1, true) ~= nil, "uncheck gets cannot-edit advice: " .. unchecked)
  check(selected:find("; the field is disabled or read-only; complete", 1, true) ~= nil, "select gets cannot-edit advice: " .. selected)
  mock.rows = { row("Off", { role = "button", disabled = true }) }
  local off = call("buff_page", {}):match('%[e(%d+)%] button')
  mock.results.activate = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { disabled = false })
    return record(request)
  end
  local enabled = call("buff_act", { ref = "e" .. off, action = "click" })
  mock.results.activate = nil
  check(not enabled:find("note: the button is", 1, true) and not enabled:find("snapshot failed", 1, true),
    "a button the click enabled gets no disabled-button note: " .. enabled)
end)

it("keeps the empty-page note to empty pages, caps closed-tab advice, and keeps diffs for cut states", function()
  local full = lines(call("buff_goto", { url = "https://site.test/a" }))
  check(not table.concat(full, "\n"):find("shows nothing yet", 1, true), "a page with rows gets no empty-page note")
  mock.rows = {}
  local empty = lines(call("buff_goto", { url = "https://site.test/app" }))
  check(#empty == 2 and empty[1]:find("^%[untrusted page%]") ~= nil and empty[2]:find("^note: the page shows nothing yet") ~= nil,
    "the empty-page note follows the page header: " .. table.concat(empty, "\n"))
  mock.rows = { row("Go", { role = "button" }) }
  local go = call("buff_page", {}):match('%[e(%d+)%] button "Go"')
  for index = 1, 7 do mock.tabs[#mock.tabs + 1] = { tab = { index }, url = "https://x.test/" .. index, title = "x" } end
  mock.results.activate = function(request) table.remove(mock.tabs, 1); return record(request) end
  mock.results.snapshot = function(request)
    return failed(request, "tab expired or unknown", "operation_failed")
  end
  forget_tabs()
  local closed = call("buff_act", { ref = "e" .. go, action = "click" })
  mock.results.snapshot = function(request)
    return failed(request, "document changed", "operation_failed")
  end
  local other = call("buff_page", { tab = sessions.get(buffer, package.loaded["buff.api"]):store("tab", tab, true) })
  mock.results.activate, mock.results.snapshot = nil, nil
  check(select(2, closed:gsub(" tab=b", "")) == 5, "closed-tab advice names at most five tabs: " .. closed)
  check(other:find('^failed snapshot: "document changed"; the tab closed; pass one of tab=') ~= nil,
    "any failure on a tab that is no longer listed gets closed-tab advice: " .. other)
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.rows = { row("A", { name = "Alpha" }), row("B", { name = "Beta" }), row("Sort", { role = "button" }) }
  for index = 1, 4700 do mock.rows[#mock.rows + 1] = row("F" .. index, { name = ("%075d"):format(index):rep(2) }) end
  local before = call("buff_page", { find = "Sort" })
  check(not before:find("truncated", 1, true), "the first state is not cut: " .. lines(before)[1])
  mock.results.activate = function(request)
    mock.rows[1], mock.rows[2] = mock.rows[2], mock.rows[1]
    for index = 4701, 4800 do mock.rows[#mock.rows + 1] = row("F" .. index, { name = ("%075d"):format(index):rep(2) }) end
    return record(request)
  end
  local cut = call("buff_act", { ref = before:match('%[e(%d+)%] button "Sort"') and "e" .. before:match('%[e(%d+)%] button "Sort"'),
    action = "click", find = "Sort" })
  mock.results.activate = nil
  check(cut:find("partial diff", 1, true) ~= nil and not cut:find("rows reordered", 1, true),
    "a cut current state keeps the partial diff: " .. cut:sub(1, 300))
end)

it("matches the start of an older Buff's message before giving locked advice", function()
  mock.rows = { row("Agree", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Code", { role = "textbox", kind = "text", disabled = true }) }
  local page = call("buff_page", {})
  local agree, code = page:match('%[e(%d+)%] checkbox'), page:match('%[e(%d+)%] textbox')
  mock.results.set_control = function(request)
    if request.target.node == nodes["Code"] then
      return failed(request, "Uncaught Error: page says unsupported control", "javascript_exception")
    end
    return record(request)
  end
  local thrown = call("buff_act", { steps = { { ref = "e" .. agree, action = "check" },
    { ref = "e" .. code, action = "fill", value = "1" } } })
  mock.results.set_control = nil
  check(not thrown:find("the page made this field", 1, true), "page text containing unsupported control gets no locked advice: " .. thrown)
end)

it("keeps double-slash paths whole, advises on closed tabs everywhere, and folds table cells", function()
  mock.rows = { row("Bank", { role = "link", name = "Bank login", url = "https://site.test//bank.example/login" }),
    row("Docs", { role = "link", url = "https://site.test/docs" }) }
  local page = call("buff_page", {})
  check(has_line(page, '[e' .. page:match('%[e(%d+)%] link "Bank') .. '] link "Bank login" url="https://site.test//bank.example/login"'),
    "a same-origin path that starts with // keeps its origin: " .. page)
  check(page:find('link "Docs" url="/docs"', 1, true) ~= nil, "an ordinary same-origin path is still shortened")
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }), row("Go", { role = "button" }) }
  page = call("buff_page", {})
  local name, go = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button "Go"')
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  local session = sessions.get(buffer, package.loaded["buff.api"])
  local token, closed = session:store("tab", other_tab, true), session:store("tab", tab, true)
  local gone = function(request) return failed(request, "tab expired or unknown", "operation_failed") end
  mock.results.activate, mock.results.read_text, mock.results.navigate = gone, gone, gone
  table.remove(mock.tabs, 1)
  local advice = "; the tab closed; pass one of tab=" .. token .. ", or list tabs with buff_inspect kind=tabs"
  forget_tabs()
  local acted = call("buff_act", { tab = closed, ref = "e" .. go, action = "click" })
  check(acted == ('failed click e%s: "tab expired or unknown"'):format(go) .. advice,
    "a step on a closed tab names the open tabs: " .. acted)
  local read = call("buff_read", { tab = closed })
  check(read == 'failed read: "tab expired or unknown"' .. advice, "a read of a closed tab names the open tabs: " .. read)
  local went = call("buff_goto", { tab = closed, url = "https://site.test/c" })
  check(lines(went)[#lines(went)] == 'failed goto "https://site.test/c": "tab expired or unknown"' .. advice,
    "a goto in a closed tab names the open tabs: " .. went)
  mock.results.activate, mock.results.read_text, mock.results.navigate = nil, nil, nil
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.results.set_control = function(request) return failed(request, "node expired or unknown", "javascript_exception") end
  mock.results.activate = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { node = {} })
    return record(request)
  end
  local thrown = call("buff_act", { steps = { { ref = "e" .. go, action = "click" },
    { ref = "e" .. name, action = "fill", value = "x" } } })
  mock.results.set_control, mock.results.activate = nil, nil
  check(not thrown:find("now names the element", 1, true), "a page exception with the expired text gets no retry note: " .. thrown)
  mock.rows = { row("Table", { role = "table", name = "" }), row("Cell", { role = "LayoutTableCell", name = "Ship A-1", depth = 2 }),
    row("Ship", { role = "button", name = "Ship A-1", depth = 3 }), row("Price", { role = "LayoutTableCell", name = "12", depth = 2 }),
    row("Price text", { name = "12", depth = 3 }), row("Grid", { role = "row", name = "Order 7 Delete", depth = 2 }),
    row("Order", { role = "gridcell", name = "Order 7", depth = 3 }), row("Order text", { name = "Order 7", depth = 4 }),
    row("Delete cell", { role = "cell", name = "Delete", depth = 3 }), row("Delete", { role = "button", depth = 4 }),
    row("Mixed", { role = "cell", name = "Total: $5", depth = 2 }), row("Total", { name = "Total:", depth = 3 }),
    row("Sum", { name = " $5", depth = 3 }) }
  local cells = call("buff_page", {})
  check(not cells:find("LayoutTableCell", 1, true) and has_line(cells, 'cell "12"') and not has_line(cells, 'text "12"'),
    "a cell holding only text prints as one cell line: " .. cells)
  check(not cells:find('cell "Ship A-1"', 1, true) and cells:find('button "Ship A-1"', 1, true) ~= nil,
    "a cell that holds a control is dropped: " .. cells)
  check(has_line(cells, 'gridcell "Order 7"') and not has_line(cells, 'text "Order 7"') and not cells:find('row "', 1, true)
    and not cells:find('cell "Delete"', 1, true) and cells:find('button "Delete"', 1, true) ~= nil,
    "a row that holds cells and a cell that holds a control are dropped: " .. cells)
  check(has_line(cells, 'cell "Total: $5"') and not has_line(cells, 'text "Total:"') and not has_line(cells, 'text "$5"'),
    "text inside a kept cell is dropped: " .. cells)
  mock.rows = { row("Only", { name = "Only text" }) }
  check(not call("buff_goto", { url = "https://site.test/one" }):find("shows nothing yet", 1, true), "a one-row page gets no empty note")
end)

it("prefers the shorter of diff and page and keys locked advice to fitting controls", function()
  mock.rows = { row("Open", { role = "button" }), row("A", { name = "a" }), row("B", { name = "b" }) }
  local page = call("buff_page", {})
  local open = page:match('%[e(%d+)%] button "Open"')
  mock.results.activate = function(request)
    mock.rows = { row("Open", { role = "button" }) }
    return record(request)
  end
  local collapsed = call("buff_act", { ref = "e" .. open, action = "click" })
  mock.results.activate = nil
  check(has_line(collapsed, '- text "a"') and has_line(collapsed, '- text "b"') and not collapsed:find("the page follows", 1, true),
    "a short diff is printed even when it has more lines than the page: " .. collapsed)
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }),
    row("Box", { role = "checkbox", kind = "checkbox", checked = false, disabled = true }) }
  page = call("buff_page", {})
  local name, box = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] checkbox')
  mock.results.set_control = function(request)
    if request.target.node == nodes["Box"] then return failed(request, "unsupported control", "operation_failed") end
    return record(request)
  end
  local wrong = call("buff_act", { steps = { { ref = "e" .. name, action = "fill", value = "x" },
    { ref = "e" .. box, action = "fill", value = "y" } } })
  mock.results.set_control = nil
  check(not wrong:find("the page made this field", 1, true), "a wrong action on a locked row keeps the generic advice: " .. wrong)
end)

it("keeps changes visible, notes a click that only enabled its button, and advises on tabs closed mid-call", function()
  mock.rows = { row("Load", { role = "button" }) }
  for index = 1, 30 do mock.rows[#mock.rows + 1] = row("h" .. index, { role = "heading", name = "h" .. index }) end
  local page = call("buff_page", { limit = 10 })
  local load = page:match('%[e(%d+)%] button "Load"')
  mock.results.activate = function(request)
    for index = 1, 3 do
      mock.rows[#mock.rows + 1] = row("n" .. index, { role = "heading", name = "added " .. index .. string.rep("w", 90) })
    end
    return record(request)
  end
  local added = call("buff_act", { ref = "e" .. load, action = "click", limit = 10 })
  mock.results.activate = nil
  check(not added:find("the page follows", 1, true) and added:find('+ heading "added 1', 1, true) ~= nil,
    "changes past the page limit print as a diff: " .. added)
  mock.rows = { row("Terms", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Create", { role = "button", name = "Create account", disabled = true }) }
  page = call("buff_page", {})
  local terms, create = page:match('%[e(%d+)%] checkbox'), page:match('%[e(%d+)%] button')
  mock.results.set_control = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { checked = true })
    mock.rows[2] = vim.tbl_extend("force", mock.rows[2], { disabled = false })
    return record(request)
  end
  local enabled = call("buff_act", { steps = { { ref = "e" .. terms, action = "check" }, { ref = "e" .. create, action = "click" } } })
  mock.results.set_control = nil
  check(enabled:find("note: the click changed nothing outside the edited fields", 1, true) ~= nil,
    "a click whose only change is its own button's enabling gets the dead-click note: " .. enabled)
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }), row("Go", { role = "button" }),
    row("Spaced", { name = "  Total $5 " }) }
  page = call("buff_page", {})
  check(has_line(page, 'text "Total $5"'), "names print trimmed: " .. page)
  local go = page:match('%[e(%d+)%] button "Go"')
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  local session = sessions.get(buffer, package.loaded["buff.api"])
  local token, closed = session:store("tab", other_tab, true), session:store("tab", tab, true)
  mock.results.read_text = function(request) return failed(request, "tab closed", "tab_closed") end
  mock.results.activate = function(request) return failed(request, "tab closed during attach") end
  table.remove(mock.tabs, 1)
  local advice = "; the tab closed; pass one of tab=" .. token .. ", or list tabs with buff_inspect kind=tabs"
  local read = call("buff_read", { tab = closed })
  check(read == 'failed read: "tab closed"' .. advice, "a tab_closed read names the open tabs: " .. read)
  forget_tabs()
  local acted = call("buff_act", { tab = closed, ref = "e" .. go, action = "click" })
  check(acted == ('failed click e%s: "tab closed during attach"'):format(go) .. advice,
    "a step whose tab closed during attach names the open tabs: " .. acted)
  table.insert(mock.tabs, 1, { tab = tab, url = "https://site.test/a", title = "Site" })
  forget_tabs()
  local listed = call("buff_act", { tab = closed, ref = "e" .. go, action = "click" })
  check(listed == ('failed click e%s: "tab closed during attach"'):format(go) .. advice,
    "a tab Buff reports closed gets advice that leaves it out while it is still listed: " .. listed)
  local coded = call("buff_read", { tab = closed })
  check(coded == 'failed read: "tab closed"' .. advice, "a tab_closed code on a listed tab gets advice: " .. coded)
  mock.results.activate = function(request) return failed(request, "node action failed: Error: tab closed during attach") end
  local thrown = call("buff_act", { tab = closed, ref = "e" .. go, action = "click" })
  check(not thrown:find("the tab closed", 1, true), "page text that contains the closed-tab phrase gets no tab advice: " .. thrown)
  mock.results.read_text, mock.results.activate = nil, nil
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
end)

it("gives older-Buff locked advice for every fitting action and keeps cells whole without document order", function()
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }),
    row("Pick", { role = "combobox", kind = "text", editable = true, disabled = true }),
    row("Box", { role = "checkbox", kind = "checkbox", checked = false, disabled = true }),
    row("Menu", { role = "combobox", kind = "select", value = "A", disabled = true }),
    row("Find", { role = "searchbox", kind = "text", editable = true, disabled = true }),
    row("Count", { role = "spinbutton", kind = "text", editable = true, disabled = true }),
    row("List", { role = "listbox", kind = "select", disabled = true }) }
  local page = call("buff_page", {})
  local name = page:match('%[e(%d+)%] textbox')
  local refs = { Pick = page:match('%[e(%d+)%] combobox "Pick"'), Box = page:match('%[e(%d+)%] checkbox'),
    Menu = page:match('%[e(%d+)%] combobox "Menu"'), Find = page:match('%[e(%d+)%] searchbox'),
    Count = page:match('%[e(%d+)%] spinbutton'), List = page:match('%[e(%d+)%] listbox') }
  local refuse = function(request)
    if request.target.node == nodes["Name"] then return record(request) end
    return failed(request, "unsupported control", "operation_failed")
  end
  mock.results.set_control = refuse
  for _, case in ipairs({ { "Pick", "fill", "x" }, { "Box", "check" }, { "Box", "uncheck" }, { "Menu", "select", "B" },
    { "Find", "fill", "q" }, { "Count", "fill", "3" }, { "List", "select", "B" } }) do
    local text = call("buff_act", { steps = { { ref = "e" .. name, action = "fill", value = "n" },
      { ref = "e" .. refs[case[1]], action = case[2], value = case[3] } } })
    check(text:find("the page made this field disabled", 1, true) ~= nil,
      case[2] .. " on a disabled " .. case[1] .. " gets locked advice: " .. text)
  end
  mock.results.set_control = nil
  mock.features.document_order = nil
  mock.rows = { row("Cell", { role = "LayoutTableCell", name = "Ship" }), row("Ship", { role = "button" }) }
  local flat = call("buff_page", {})
  mock.features.document_order = true
  check(has_line(flat, 'cell "Ship"'), "without document order a cell is never dropped: " .. flat)
end)

it("compares the diff with the filtered page", function()
  mock.rows = { row("Go", { role = "button" }) }
  for index = 1, 8 do mock.rows[#mock.rows + 1] = row("Old " .. index, { role = "button" }) end
  for index = 1, 40 do mock.rows[#mock.rows + 1] = row("t" .. index, { name = "filler text number " .. index }) end
  local page = call("buff_page", {})
  local go = page:match('%[e(%d+)%] button "Go"')
  mock.results.activate = function(request)
    for index = 1, 8 do mock.rows[index + 1] = row("New " .. index, { role = "button" }) end
    return record(request)
  end
  local filtered = call("buff_act", { ref = "e" .. go, action = "click", interactive = true })
  mock.results.activate = nil
  check(filtered:find("most rows changed; the page follows", 1, true) ~= nil and not filtered:find("filler", 1, true),
    "a filtered diff larger than the filtered page prints the filtered page: " .. filtered)
end)

it("keeps notes and the partial diff line inside the output cap", function()
  finally(function() package.loaded.straps.config.max_tool_result_bytes = nil end)
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 3048 })
  mock.rows = {}
  for index = 1, 20 do
    mock.rows[index] = row("f" .. index, { role = "textbox", kind = "text", editable = true, name = "Field " .. index })
  end
  mock.rows[21] = row("Go", { role = "button" })
  local page = call("buff_page", {})
  local go = page:match('%[e(%d+)%] button "Go"')
  mock.results.set_control = function(request)
    for index, item in ipairs(mock.rows) do
      if item.node == request.target.node then mock.rows[index] = vim.tbl_extend("force", item, { value = request.value }) end
    end
    return record(request)
  end
  local steps = {}
  for index = 1, 19 do steps[index] = { ref = page:match('%[e(%d+)%] textbox "Field ' .. index .. '"'), action = "fill",
    value = string.rep("v", 150) } end
  for _, step in ipairs(steps) do step.ref = "e" .. step.ref end
  steps[20] = { ref = "e" .. go, action = "click" }
  local noted = call("buff_act", { steps = steps })
  mock.results.set_control = nil
  local body = noted:gsub("\nnote: [^\n]*$", "")
  check(#noted <= 3048 - 1024 and #body <= 3048 - 1024 - 256 and noted:find("note: the click changed nothing", 1, true) ~= nil,
    "a diff leaves room for the note after it: " .. #noted .. " " .. #body)
  mock.rows = {}
  for index = 1, 7000 do mock.rows[index] = row("n" .. index, { role = "button", name = string.rep("b", 150) .. index }) end
  local first = call("buff_page", { limit = 1 }):match("%[e(%d+)%]")
  for _, item in ipairs(mock.rows) do item.name = item.name .. "x" end
  local partial = call("buff_act", { ref = "e" .. first, action = "click" })
  local more = partial:match("\n(%d+ more changes; call buff_page)$") or ""
  check(partial:find("partial diff:", 1, true) ~= nil and #more > 0 and #partial <= 3048 - 1024 - 256 - 128 + #more + 1,
    "a partial diff leaves room for a note and counts its partial line: " .. #partial)
end)

it("gives no retry note when an older Buff's page exception quotes the expired-node text", function()
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }), row("Go", { role = "button" }) }
  local page = call("buff_page", {})
  local name, go = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button "Go"')
  mock.results.set_control = function(request) return failed(request, "node action failed: Error: node expired or unknown") end
  mock.results.activate = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { node = {} })
    return record(request)
  end
  local thrown = call("buff_act", { steps = { { ref = "e" .. go, action = "click" },
    { ref = "e" .. name, action = "fill", value = "x" } } })
  mock.results.set_control, mock.results.activate = nil, nil
  check(not thrown:find("now names the element", 1, true), "an uncoded page exception gets no retry note: " .. thrown)
end)

it("keeps cell text the cell line cannot carry, marks grid rows, and words notes for the call's own steps", function()
  mock.rows = { row("Labelled", { role = "cell", name = "Order summary", depth = 1 }),
    row("Warning", { name = "Warning: this purchase is non-refundable", depth = 2 }),
    row("Long", { role = "cell", name = string.rep("a", 150) .. " " .. string.rep("b", 30), depth = 1 }),
    row("Long a", { name = string.rep("a", 150), depth = 2 }), row("Long b", { name = string.rep("b", 30), depth = 2 }),
    row("File", { role = "cell", name = "Report.pdf", depth = 1 }), row("File text", { name = "Report.pdf", depth = 2 }),
    row("Icon", { role = "button", name = "", depth = 2 }),
    row("Sum row", { role = "row", name = "Total: $5", depth = 1 }), row("Sum cell", { role = "cell", name = "Total: $5", depth = 2 }),
    row("Sum a", { name = "Total:", depth = 3 }), row("Sum b", { name = " $5", depth = 3 }),
    row("Order cell", { role = "cell", name = "Order 7 Delete", depth = 1 }), row("Order 7", { name = "Order 7", depth = 2 }),
    row("Delete", { role = "button", depth = 2 }), row("Edit cell", { role = "gridcell", name = "Edit", depth = 1 }),
    row("Edit", { role = "button", depth = 2 }),
    row("Grid row", { role = "row", name = "Alice Go", depth = 1 }), row("Alice", { role = "gridcell", depth = 2 }),
    row("Go", { role = "button", depth = 2 }) }
  local page = call("buff_page", {})
  check(has_line(page, 'cell "Order summary"') and has_line(page, 'text "Warning: this purchase is non-refundable"'),
    "a cell whose name differs from its text keeps the text: " .. page)
  check(has_line(page, 'text "' .. string.rep("b", 30) .. '"'), "a cell whose name exceeds the name cut keeps its text: " .. page)
  check(has_line(page, 'text "Report.pdf"') and not page:find('cell "Report.pdf"', 1, true),
    "a covered cell's text survives the ancestor-name rule: " .. page)
  check(select(2, ("\n" .. page .. "\n"):gsub("\nrow\n", "")) == 2 and not page:find('row "Alice Go"', 1, true)
    and has_line(page, 'gridcell "Alice"'),
    "a grid row that holds controls prints as a bare row line: " .. page)
  check(has_line(page, 'cell "Total: $5"') and not has_line(page, 'text "Total:"') and not has_line(page, 'text "$5"'),
    "text folds into its innermost cell, not the row around it: " .. page)
  check(has_line(page, 'text "Order 7"') and page:find('button "Delete"', 1, true) ~= nil and not page:find('cell "Order 7', 1, true),
    "a cell holding text and a control keeps the text and drops the cell line: " .. page)
  check(not page:find('gridcell "Edit"', 1, true) and page:find('button "Edit"', 1, true) ~= nil,
    "a gridcell holding a control is dropped: " .. page)
  mock.rows = { row("Terms", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Follow", { role = "button", disabled = true }) }
  page = call("buff_page", {})
  local terms, follow = page:match('%[e(%d+)%] checkbox'), page:match('%[e(%d+)%] button')
  mock.results.set_control = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { checked = true })
    mock.rows[2] = vim.tbl_extend("force", mock.rows[2], { disabled = false })
    return record(request)
  end
  mock.results.activate = function(request)
    mock.rows[2] = vim.tbl_extend("force", mock.rows[2], { name = "Following" })
    return record(request)
  end
  local relabelled = call("buff_act", { steps = { { ref = "e" .. terms, action = "check" }, { ref = "e" .. follow, action = "click" } } })
  check(not relabelled:find("changed nothing", 1, true),
    "a click that also changed its enabled button gets no dead-click note: " .. relabelled)
  mock.results.set_control = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { checked = true })
    return record(request)
  end
  mock.rows = { row("Terms", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Plain", { role = "button" }) }
  page = call("buff_page", {})
  terms = page:match('%[e(%d+)%] checkbox')
  local plain = page:match('%[e(%d+)%] button')
  mock.results.activate = function(request)
    mock.rows[2] = vim.tbl_extend("force", mock.rows[2], { name = "Pressed" })
    return record(request)
  end
  local pressed = call("buff_act", { steps = { { ref = "e" .. terms, action = "check" }, { ref = "e" .. plain, action = "click" } } })
  check(not pressed:find("changed nothing", 1, true), "a click that relabels an enabled button gets no dead-click note: " .. pressed)
  mock.rows = { row("Terms", { role = "checkbox", kind = "checkbox", checked = false, editable = true }),
    row("Slow", { role = "button", disabled = true }) }
  page = call("buff_page", {})
  terms = page:match('%[e(%d+)%] checkbox')
  local slow = page:match('%[e(%d+)%] button')
  mock.results.activate = nil
  local delayed = call("buff_act", { steps = { { ref = "e" .. terms, action = "check" }, { ref = "e" .. slow, action = "click" } } })
  check(delayed:find("note: the button is disabled; if an earlier step enables it after a delay, call buff_page with wait.settle, "
    .. "then click again; else complete the step that enables it, or ask the user", 1, true) ~= nil,
    "a disabled button after an edit names the delayed-enable path: " .. delayed)
  mock.results.set_control = nil
  mock.rows = { row("Late", { role = "button", disabled = true }) }
  local late = call("buff_page", {}):match('%[e(%d+)%] button')
  mock.results.activate = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { disabled = false })
    return record(request)
  end
  local lone = call("buff_act", { ref = "e" .. late, action = "click" })
  mock.results.activate = nil
  check(not lone:find("changed nothing", 1, true), "a lone click on a button the page enabled gets no dead-click note: " .. lone)
  mock.results.wait = function(request) return failed(request, "wait condition not met within 300 ms", "wait_timeout") end
  local waited = call("buff_page", { wait = { text = "never" } })
  mock.results.wait = nil
  check(waited:find('failed wait: "wait condition not met within 300 ms"; pass a longer wait.timeout or another wait condition, '
    .. "or act on the current page", 1, true) ~= nil, "a wait timeout names the next call: " .. waited)
end)

it("limits the click exemption to enabling, keeps closed-tab advice to live browsers, and folds cells beside equal neighbours", function()
  mock.rows = { row("Query", { role = "textbox", kind = "text", editable = true }), row("Search", { role = "button" }) }
  local page = call("buff_page", {})
  local query, search = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button')
  mock.results.set_control = function(request)
    mock.rows[1] = vim.tbl_extend("force", mock.rows[1], { value = request.value })
    return record(request)
  end
  mock.results.activate = function(request)
    mock.rows[2] = vim.tbl_extend("force", mock.rows[2], { disabled = true })
    return record(request)
  end
  local sending = call("buff_act", { steps = { { ref = "e" .. query, action = "fill", value = "cats" },
    { ref = "e" .. search, action = "click" } } })
  check(has_line(sending, '~ [e' .. search .. '] button "Search" disabled') and not sending:find("changed nothing", 1, true),
    "a click that disabled its button gets no dead-click note: " .. sending)
  mock.rows = { row("Go", { role = "button" }) }
  local go = call("buff_page", {}):match('%[e(%d+)%] button')
  mock.results.activate = function(request)
    mock.tabs, mock.status = {}, { state = "stopped" }
    return record(request, { outcome = "unknown", error = { code = "browser_disconnected", message = "browser disconnected" } })
  end
  local died = call("buff_act", { ref = "e" .. go, action = "click" })
  check(died:find('failed click e' .. go .. ': "browser disconnected" outcome=unknown; do not retry', 1, true) ~= nil
    and not died:find("the tab closed", 1, true), "a browser that died gets no closed-tab advice: " .. died)
  mock.status = { state = "running", browser = browser }
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" }, { tab = other_tab, url = "https://site.test/b", title = "B" } }
  forget_tabs()
  go = call("buff_page", {}):match('%[e(%d+)%] button')
  local limit = sessions.limits.handles
  finally(function() sessions.limits.handles = limit end)
  local session = sessions.get(buffer, package.loaded["buff.api"])
  mock.results.activate = function(request)
    sessions.limits.handles = session.handle_count
    table.remove(mock.tabs, 1)
    return failed(request, "tab closed during attach", "tab_closed")
  end
  forget_tabs()
  local full = call("buff_act", { ref = "e" .. go, action = "click" })
  sessions.limits.handles = limit
  check(full == ('failed click e%s: "tab closed during attach"; the tab closed; list tabs with buff_inspect kind=tabs'):format(go),
    "closed-tab advice falls back to buff_inspect when no handle is free: " .. full)
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.rows = { row("Total cell", { role = "cell", name = "Total 5", depth = 1 }), row("Total", { name = "Total", depth = 2 }),
    row("Total five", { name = "5", depth = 2 }), row("Five cell", { role = "cell", name = "5", depth = 1 }),
    row("Five", { name = "5", depth = 2 }) }
  local cells = call("buff_page", {})
  check(has_line(cells, 'cell "Total 5"') and not has_line(cells, 'text "Total"') and has_line(cells, 'cell "5"'),
    "a cell whose last text equals the next cell's name still folds: " .. cells)
end)

it("marks native table rows, keeps long and relabelled cell text, and reports wait failures", function()
  local long = string.rep("w", 100)
  mock.rows = { row("Tr", { role = "row", name = "", depth = 1 }), row("Box", { role = "checkbox", kind = "checkbox", depth = 2 }),
    row("Name cell", { role = "cell", name = "Carol", depth = 2 }), row("Carol", { depth = 3 }),
    row("Long cell", { role = "cell", name = long .. " " .. long, depth = 1 }), row("First", { name = long, depth = 2 }),
    row("Second", { name = long, depth = 2 }), row("Pay cell", { role = "cell", name = "Pay $10 0 to Bob", depth = 1 }),
    row("Pay", { name = "Pay $100 to Bob", depth = 2 }), row("Edge cell", { role = "cell", name = string.rep("e", 160), depth = 1 }),
    row("Edge", { name = string.rep("e", 160), depth = 2 }), row("Split cell", { role = "cell", name = "Price", depth = 1 }),
    row("Split a", { name = "Pr", depth = 2 }),
    row("Split b", { name = "ice", depth = 2 }) }
  local page = call("buff_page", {})
  check(has_line(page, "row") and has_line(page, 'cell "Carol"'), "a native table row holding a control prints as a bare row: " .. page)
  check(has_line(page, "cell") and select(2, page:gsub('\ntext "' .. long .. '"', "")) == 2 and not page:find('cell "w', 1, true),
    "a cell whose text exceeds the name cut prints as a bare cell line before its text: " .. page)
  check(has_line(page, 'cell "Pay $10 0 to Bob"') and has_line(page, 'text "Pay $100 to Bob"'),
    "a cell name that differs from its text only in spacing keeps the text: " .. page)
  check(has_line(page, 'cell "' .. string.rep("e", 160) .. '"') and not has_line(page, 'text "' .. string.rep("e", 160) .. '"'),
    "a cell name of exactly 160 bytes still folds its text: " .. page)
  check(has_line(page, 'cell "Price"') and not has_line(page, 'text "Pr"'), "a cell named from text split inside a word folds: " .. page)
  mock.rows = { row("Load", { role = "button" }) }
  local load = call("buff_page", {}):match('%[e(%d+)%] button')
  mock.results.wait = function(request) return failed(request, "wait condition not met within 300 ms", "wait_timeout") end
  local timed = call("buff_act", { ref = "e" .. load, action = "click", wait = { text = "never" } })
  check(timed:find("pass a longer wait.timeout", 1, true) ~= nil and has_line(timed, DEAD_NOTE),
    "a click whose wait timed out on an unchanged page gets the dead-click note: " .. timed)
  mock.results.wait = function(request) return failed(request, "wait broke", "operation_failed") end
  local broke = call("buff_page", { wait = { text = "x" } })
  check(broke:find('failed wait: "wait broke"\n', 1, true) ~= nil, "a wait failure other than a timeout gets no timeout advice: " .. broke)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  local token = sessions.get(buffer, package.loaded["buff.api"]):store("tab", other_tab, true)
  mock.results.wait = function(request)
    table.remove(mock.tabs, 1)
    return failed(request, "tab expired or unknown", "operation_failed")
  end
  forget_tabs()
  local closed = call("buff_act", { ref = "e" .. load, action = "click", wait = { text = "x" }, result = "none" })
  check(closed == 'ok click e' .. load .. '\nfailed wait: "tab expired or unknown"; the tab closed; pass one of tab=' .. token
    .. ", or list tabs with buff_inspect kind=tabs", "a wait on a tab that closed names the open tabs: " .. closed)
end)

it("drops cell text that repeats the control after it when the cell does not fold", function()
  mock.rows = { row("Del cell", { role = "cell", name = "Delete", depth = 1 }), row("Del text", { name = "Delete", depth = 2 }),
    row("Delete", { role = "button", depth = 2 }), row("Blank cell", { role = "cell", name = "", depth = 1 }),
    row("Save text", { name = "Save", depth = 2 }), row("Save", { role = "button", depth = 2 }),
    row("Num cell", { role = "cell", name = "5", depth = 1 }), row("Num", { name = "5", depth = 2 }),
    row("Next cell", { role = "cell", name = "5", depth = 1 }), row("Next num", { name = "5", depth = 2 }),
    row("Qty cell", { role = "cell", name = "Qty: 7", depth = 1 }), row("Qty", { name = "7", depth = 2 }),
    row("Seven", { role = "cell", name = "7", depth = 1 }), row("Seven text", { name = "7", depth = 2 }) }
  local page = call("buff_page", {})
  check(page:find('cell "Qty: 7"\ntext "7"\ncell "7"', 1, true) ~= nil, "an uncovered cell that does not fold keeps its text: " .. page)
  check(not has_line(page, 'text "Delete"') and not has_line(page, 'text "Save"') and page:find('button "Delete"', 1, true) ~= nil,
    "text that repeats the next control's name is dropped inside a covered or unnamed cell: " .. page)
  local fives = 0
  for _, line in ipairs(lines(page)) do if line == 'cell "5"' then fives = fives + 1 end end
  check(fives == 2, "a folding cell keeps its text beside an equal neighbour: " .. page)
end)

it("marks only page-thrown errors, and gives no dead-click note when no wait could run", function()
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }), row("Go", { role = "button" }) }
  local page = call("buff_page", {})
  local name, go = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button')
  mock.results.set_control = function(request)
    return failed(request, "node action failed: Error: control cannot be edited\n    at x", "javascript_exception")
  end
  local older = call("buff_act", { ref = "e" .. name, action = "fill", value = "x" })
  mock.results.set_control = function(request)
    return failed(request, "node action failed: TypeError: trap setter\n    at x", "javascript_exception")
  end
  mock.features.refusal_codes = true
  local trap = call("buff_act", { ref = "e" .. name, action = "fill", value = "x" })
  check(trap:find('page script threw "TypeError: trap setter"', 1, true) ~= nil, "Buff's prefix leaves a page error: " .. trap)
  mock.features.refusal_codes = nil
  local older_advice = '"control cannot be edited"; the field is disabled, read-only, or a password field'
  check(older:find('failed fill e' .. name .. ': ' .. older_advice, 1, true) ~= nil and not older:find("page script", 1, true),
    "a Buff without refusal codes gets advice and no page-script marker: " .. older)
  mock.features.refusal_codes = true
  mock.results.set_control = kept_check
  local unchanged = call("buff_act", { ref = "e" .. name, action = "fill", value = "x" })
  check(unchanged:find('failed fill e' .. name .. ': "control value did not change"', 1, true) ~= nil,
    "Buff's own value check gets no page-script marker: " .. unchanged)
  mock.results.set_control = nil
  mock.features.wait = nil
  local plain = call("buff_act", { ref = "e" .. go, action = "click" })
  check(plain:find("may predate a navigation", 1, true) ~= nil and not plain:find("changed nothing", 1, true),
    "a click without a wait feature gets no dead-click note: " .. plain)
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }), row("Go", { role = "button", disabled = true }),
    row("Carol", { role = "row", name = "Carol row" }) }
  mock.features.document_order = nil
  page = call("buff_page", {})
  check(page:find('row "Carol row"', 1, true) ~= nil, "a named row prints without document order: " .. page)
  local locked = call("buff_act", { ref = "e" .. page:match('%[e(%d+)%] button'), action = "click" })
  check(locked:find("note: the button is disabled; complete the step", 1, true) ~= nil,
    "a disabled button keeps its note without a wait feature: " .. locked)
  local after_edit = call("buff_act", { steps = { { ref = "e" .. page:match('%[e(%d+)%] textbox'), action = "fill", value = "x" },
    { ref = "e" .. page:match('%[e(%d+)%] button'), action = "click" } } })
  check(after_edit:find("note: the button is disabled; complete the step", 1, true) ~= nil and not after_edit:find("wait.settle", 1, true),
    "without a wait feature the disabled note after an edit does not suggest a wait: " .. after_edit)
  mock.features.document_order = true
  mock.rows = { row("Carol", { role = "row", name = "Carol row" }), row("After", { name = "After" }) }
  page = call("buff_page", {})
  check(page:find('row "Carol row"', 1, true) ~= nil, "a named row with no content prints in document order: " .. page)
end)

it("keeps empty cells in rows with content, drops spacer rows, folds header cells, and advises on page-reset values", function()
  mock.rows = { row("Head", { role = "row", name = "", depth = 1 }), row("Col", { role = "columnheader", name = "Full name", depth = 2 }),
    row("Full", { name = "Full", depth = 3 }), row("Rest", { name = "name", depth = 3 }),
    row("All", { role = "columnheader", name = "Select all", depth = 2 }),
    row("All box", { role = "checkbox", kind = "checkbox", name = "Select all", depth = 3 }),
    row("Pen row", { role = "row", name = "", depth = 1 }), row("Pen", { role = "cell", name = "Pen", depth = 2 }),
    row("Pen text", { name = "Pen", depth = 3 }), row("Qty", { role = "cell", name = "", depth = 2 }),
    row("Price", { role = "cell", name = "$1", depth = 2 }), row("Price text", { name = "$1", depth = 3 }),
    row("Spacer", { role = "row", name = "", depth = 1 }), row("Gap a", { role = "cell", name = "", depth = 2 }),
    row("Gap b", { role = "cell", name = "", depth = 2 }), row("Void", { role = "row", name = "", depth = 1 }),
    row("After", { name = "After", depth = 1 }) }
  local page = call("buff_page", {})
  local box = page:match('%[e(%d+)%]')
  check(page_body(page) == 'row\ncolumnheader "Full name"\ncolumnheader\n[e' .. box .. '] checkbox "Select all" checked=false\n'
    .. 'row\ncell "Pen"\ncell\ncell "$1"\ntext "After"',
    "empty cells keep their column, spacer rows drop, and header cells fold or drop: " .. page)
  mock.features.refusal_codes = true
  mock.rows = { row("Phone", { role = "textbox", kind = "text", editable = true }),
    row("News", { role = "checkbox", kind = "checkbox", checked = false, editable = true }) }
  page = call("buff_page", {})
  local phone, news = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] checkbox')
  mock.results.set_control = kept_check
  local reset = call("buff_act", { ref = "e" .. phone, action = "fill", value = "+1 (555)" })
  local blocked = call("buff_act", { ref = "e" .. news, action = "check" })
  check(reset == ('failed fill e%s: "control value did not change"; the page changed or rejected the value; '
    .. "call buff_page to see the field"):format(phone), "a value the page reset names buff_page: " .. reset)
  check(blocked == ('failed check e%s: "checkbox state did not change"; the page kept the box unchanged; '
    .. "call buff_page to see its state and any message"):format(news), "a checkbox the page blocked names buff_page: " .. blocked)
end)

it("folds cells across spacing and wrappers, and keeps failure lines when browser status breaks", function()
  local function folded(rows, stray, cell)
    mock.rows = rows
    local page = call("buff_page", {})
    check(not has_line(page, stray) and has_line(page, cell), "the cell folds its text " .. stray .. ": " .. page)
  end
  folded({ row("C", { role = "cell", name = "Total\t 5", depth = 1 }), row("T", { name = "Total", depth = 2 }),
    row("F", { name = "5", depth = 2 }) }, 'text "Total"', 'cell "Total\\t 5"')
  folded({ row("C", { role = "cell", name = "Price x", depth = 1 }), row("A", { name = "Pr", depth = 2 }),
    row("B", { name = "ice  x", depth = 2 }) }, 'text "Pr"', 'cell "Price x"')
  folded({ row("C", { role = "cell", name = "Price", depth = 1 }), row("A", { name = " Pr", depth = 2 }),
    row("B", { name = "ice", depth = 2 }) }, 'text "Pr"', 'cell "Price"')
  folded({ row("TC", { role = "cell", name = "Total 5", depth = 1 }), row("G", { role = "generic", name = "", depth = 2 }),
    row("Total", { name = "Total", depth = 3 }), row("Five t", { name = "5", depth = 3 }),
    row("FC", { role = "cell", name = "5", depth = 1 }), row("Five", { name = "5", depth = 2 }) }, 'text "Total"', 'cell "Total 5"')
  mock.rows = { row("Go", { role = "button" }) }
  local go = call("buff_page", {}):match('%[e(%d+)%] button')
  mock.results.activate = function(request) return failed(request, "tab closed during attach", "tab_closed") end
  mock.status_error = "inspect broke"
  local ok, raised = pcall(call, "buff_act", { ref = "e" .. go, action = "click" })
  check(ok and raised:find("failed click e" .. go, 1, true) ~= nil,
    "a status call that raises still prints the failure: " .. tostring(raised))
  mock.status_error, mock.status = nil, nil
  local fine, missing = pcall(call, "buff_act", { ref = "e" .. go, action = "click" })
  check(fine and missing:find("failed click e" .. go, 1, true) ~= nil, "a missing status still prints the failure: " .. tostring(missing))
end)

it("gives no dead-click note when an edit and a click reorder the rows", function()
  mock.rows = { row("Query", { role = "textbox", kind = "text", editable = true }), row("Search", { role = "button" }) }
  local page = call("buff_page", {})
  local query, search = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button')
  mock.results.activate = function(request)
    mock.rows = { mock.rows[2], mock.rows[1] }
    return record(request)
  end
  local out = call("buff_act", { steps = { { ref = "e" .. query, action = "fill", value = "cats" },
    { ref = "e" .. search, action = "click" } } })
  check(out:find("rows reordered", 1, true) ~= nil and not out:find("changed nothing", 1, true), "a reorder is not a dead click: " .. out)
end)

it("reports tabs that opened between calls once, without naming an opener", function()
  local first = call("buff_page", {})
  check(not first:find("tab opened", 1, true), "the first call reports no tab: " .. first)
  local late = {}
  mock.tabs[#mock.tabs + 1] = { tab = late, url = "https://login.test/oauth", title = "Sign in" }
  local second = call("buff_page", {})
  local oauth = '^note: tab opened since the last call tab=%S+ url="https://login.test/oauth"; pass tab only if your task opened it\n'
  check(second:match(oauth) ~= nil,
    "a tab that opened after the last call is reported before the page: " .. second)
  local third = call("buff_page", {})
  check(not third:find("tab opened", 1, true), "a reported tab is not reported again: " .. third)
  mock.rows = { row("Go", { role = "button" }) }
  local go = call("buff_page", {}):match('%[e(%d+)%] button')
  mock.results.activate = function(request)
    add_late_tab("https://popup.test/")
    return record(request)
  end
  local clicked = call("buff_act", { ref = "e" .. go, action = "click" })
  check(clicked:find('note: new tab opened tab=%S+ url="https://popup.test/"') ~= nil and not clicked:find("since the last call", 1, true),
    "a tab the click opened gets the click's note only: " .. clicked)
  mock.results.activate = nil
  local after = call("buff_page", {})
  check(not after:find("tab opened", 1, true), "the click's tab is not reported again: " .. after)
  add_late_tab("https://late.test/act")
  local acted = call("buff_act", { ref = "e" .. go, action = "click" })
  check(acted:find('^note: tab opened since the last call tab=%S+ url="https://late.test/act"') ~= nil,
    "buff_act reports a tab that opened before it: " .. acted)
  add_late_tab("https://late.test/goto")
  local went = call("buff_goto", { url = "https://site.test/a" })
  check(went:find('^note: tab opened since the last call tab=%S+ url="https://late.test/goto"') ~= nil,
    "buff_goto reports a tab that opened before it: " .. went)
  local limit = sessions.limits.handles
  finally(function() sessions.limits.handles = limit end)
  sessions.limits.handles = sessions.get(buffer, package.loaded["buff.api"]).handle_count
  add_late_tab("https://late.test/full")
  local ok, full = pcall(call, "buff_page", {})
  check(ok and full:find("^note: 1 more tab opened since the last call; list them with buff_inspect kind=tabs\n") ~= nil,
    "a late tab with no free handle is counted: " .. tostring(full))
end)

it("marks rows of tables without headers, keeps empty header cells, and keeps text a hidden row name repeats", function()
  mock.rows = { row("Tr1", { role = "LayoutTableRow", name = "", depth = 1 }), row("Del1", { role = "button", name = "Delete", depth = 2 }),
    row("Td1", { role = "LayoutTableCell", name = "Alice", depth = 2 }), row("Alice", { depth = 3 }),
    row("Td1b", { role = "LayoutTableCell", name = "", depth = 2 }),
    row("Tr2", { role = "LayoutTableRow", name = "", depth = 1 }), row("Del2", { role = "button", name = "Delete", depth = 2 }),
    row("Td2", { role = "LayoutTableCell", name = "Bob", depth = 2 }), row("Bob", { depth = 3 }) }
  local page = call("buff_page", {})
  check(body_without_refs(page)
    == 'row\nbutton "Delete"\ncell "Alice"\ncell\nrow\nbutton "Delete"\ncell "Bob"',
    "rows of a table without headers print and an empty layout cell keeps its column: " .. page)
  mock.rows = { row("Head", { role = "row", name = "", depth = 1 }), row("Corner", { role = "columnheader", name = "", depth = 2 }),
    row("Price", { role = "columnheader", name = "Price", depth = 2 }), row("Price text", { name = "Price", depth = 3 }),
    row("Spacer", { role = "row", name = "Spacer", depth = 1 }), row("Gap", { role = "cell", name = "", depth = 2 }),
    row("Erin row", { role = "row", name = "", depth = 1 }), row("Pay cell", { role = "cell", name = "Pay Do not pay Erin", depth = 2 }),
    row("Pay", { role = "button", depth = 3 }), row("Warn", { name = "Do not pay Erin", depth = 3 }),
    row("Frank row", { role = "row", name = "Do not pay Erin", depth = 1 }), row("Pay 2", { role = "button", name = "Pay", depth = 2 }) }
  page = call("buff_page", {})
  check(body_without_refs(page)
    == 'row\ncolumnheader\ncolumnheader "Price"\nrow "Spacer"\nrow\ncell\nbutton "Pay"\ntext "Do not pay Erin"\nrow\nbutton "Pay"',
    "an empty header cell keeps its column, a named row of empty cells prints its name, and text a bare row repeats stays: " .. page)
  mock.features.document_order = nil
  mock.rows = { row("Value cell", { role = "cell", name = "", value = "42" }), row("Go", { role = "button" }) }
  page = call("buff_page", {})
  check(page:find('\ncell value="42"\n', 1, true) ~= nil, "a nameless cell with a value prints without document order: " .. page)
end)

it("marks page throws of Buff's check text, prints both no-wait lines, and caps late tab notes", function()
  mock.features.refusal_codes = true
  mock.rows = { row("Name", { role = "textbox", kind = "text", editable = true }), row("Go", { role = "button" }) }
  local page = call("buff_page", {})
  local name, go = page:match('%[e(%d+)%] textbox'), page:match('%[e(%d+)%] button')
  mock.results.activate = function(request)
    return failed(request, "node action failed: Error: control value did not change\n    at x", "javascript_exception")
  end
  local clicked = call("buff_act", { ref = "e" .. go, action = "click" })
  check(clicked == ('failed click e%s: page script threw "control value did not change"'):format(go),
    "Buff's check text thrown from a click is page text with no advice: " .. clicked)
  mock.results.activate = nil
  mock.results.set_control = function(request)
    return failed(request, "node action failed: Error: control value did not change; page says hi\n    at x", "javascript_exception")
  end
  local filled = call("buff_act", { ref = "e" .. name, action = "fill", value = "x" })
  check(filled == ('failed fill e%s: page script threw "control value did not change; page says hi"'):format(name),
    "a page throw that starts with Buff's check text gets no advice: " .. filled)
  mock.results.set_control = nil
  mock.features.wait = nil
  local nowait = call("buff_act", { ref = "e" .. go, action = "click", wait = { text = "x" } })
  check(nowait:find("wait unsupported: this Buff lacks features.wait\nnote: result may predate a navigation", 1, true) ~= nil,
    "a click with an unsupported wait says the result may predate a navigation: " .. nowait)
  for index = 1, 7 do add_late_tab("https://x.test/" .. index) end
  local many = call("buff_page", {})
  check(select(2, many:gsub("note: tab opened since the last call", "")) == 5
    and many:find("note: 2 more tabs opened since the last call; list them with buff_inspect kind=tabs", 1, true) ~= nil,
    "late tab notes stop at five: " .. many)
end)

it("drops a row whose only content is an empty nested table", function()
  mock.rows = { row("Outer", { role = "row", name = "", depth = 1 }), row("Holder", { role = "cell", name = "", depth = 2 }),
    row("Inner", { role = "row", name = "", depth = 3 }), row("Inner gap", { role = "cell", name = "", depth = 4 }),
    row("Outer gap", { role = "cell", name = "", depth = 2 }), row("After", { name = "After", depth = 1 }) }
  local page = call("buff_page", {})
  check(page_body(page) == 'text "After"', "an empty nested table leaves its outer row empty: " .. page)
end)

it("advises on page-kept values for every edit action with or without refusal codes, and folds row headers", function()
  mock.rows = { row("Size", { role = "combobox", kind = "select", value = "S", editable = true }),
    row("News", { role = "checkbox", kind = "checkbox", checked = true, editable = true }) }
  local page = call("buff_page", {})
  local size, news = page:match('%[e(%d+)%] combobox'), page:match('%[e(%d+)%] checkbox')
  mock.results.set_control = kept_check
  for _, coded in ipairs({ true, false }) do
    mock.features.refusal_codes = coded or nil
    local selected = call("buff_act", { ref = "e" .. size, action = "select", value = "M" })
    local unchecked = call("buff_act", { ref = "e" .. news, action = "uncheck" })
    check(selected:find("; the page changed or rejected the value; call buff_page to see the field", 1, true) ~= nil,
      "a select the page reset gets advice (codes " .. tostring(coded) .. "): " .. selected)
    check(unchecked:find("; the page kept the box unchanged; call buff_page to see its state and any message", 1, true) ~= nil,
      "an uncheck the page blocked gets advice (codes " .. tostring(coded) .. "): " .. unchecked)
  end
  mock.results.set_control = nil
  mock.rows = { row("Body row", { role = "row", name = "", depth = 1 }), row("Head", { role = "rowheader", name = "Alice", depth = 2 }),
    row("Alice", { name = "Alice", depth = 3 }), row("Act", { role = "rowheader", name = "Edit", depth = 2 }),
    row("Edit", { role = "button", depth = 3 }), row("Total row", { role = "row", name = "Totals", depth = 1 }),
    row("Total text", { name = "Total", depth = 2 }), row("Total button", { role = "button", name = "Total", depth = 1 }) }
  page = call("buff_page", {})
  check(body_without_refs(page)
    == 'row\nrowheader "Alice"\nrowheader\nbutton "Edit"\nrow "Totals"\ntext "Total"\nbutton "Total"',
    "a row header folds its text, a header holding a control prints the control, and row text beside an equal button stays: " .. page)
end)

it("leaves tabs that opened before a read for the next page call", function()
  call("buff_page", {})
  add_late_tab("https://late.test/read")
  mock.results.read_text = { url = "https://site.test/a", title = "Site", text = "body", bytes = 4, truncated = false }
  call("buff_read", {})
  local page = call("buff_page", {})
  check(page:find('^note: tab opened since the last call tab=%S+ url="https://late.test/read"') ~= nil,
    "a read does not absorb a tab that opened before it: " .. page)
end)

it("keeps tabs that open during a call, after a cancelled click, before an early return, or across release for the next note", function()
  local function noted(text, url)
    return text:find('note: tab opened since the last call tab=%S+ url="' .. url:gsub("%p", "%%%0") .. '"') ~= nil
  end
  local page = call("buff_page", {})
  local save = page:match('%[e(%d+)%] button "Save"')
  mock.results.wait = function(request) add_late_tab("https://during.test/wait"); return record(request) end
  local waited = call("buff_page", { wait = { text = "x" } })
  mock.results.wait = nil
  check(noted(waited, "https://during.test/wait"), "a tab that opened during a page wait is noted in that call")
  mock.results.navigate = function(request) add_late_tab("https://during.test/nav"); return record(request) end
  call("buff_goto", { url = "https://site.test/a" })
  mock.results.navigate = nil
  check(noted(call("buff_page", {}), "https://during.test/nav"), "a tab that opened during a goto is noted next")
  local snaps = 0
  mock.results.snapshot = function(request)
    snaps = snaps + 1
    if snaps == 1 then add_late_tab("https://during.test/snap") end
    return record(request, { value = { browser = browser, tab = request.target.tab, document = mock.document, rows = mock.rows } })
  end
  call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.snapshot = nil
  check(noted(call("buff_page", {}), "https://during.test/snap"), "a tab that opened during the post-click snapshot is noted next")
  mock.results.activate = function(request)
    add_late_tab("https://during.test/cancel")
    mock.cancelled = true
    return record(request)
  end
  call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate, mock.cancelled = nil, false
  check(noted(call("buff_page", {}), "https://during.test/cancel"), "a tab a cancelled click opened is noted next")
  call("buff_page", { limit = 2 })
  add_late_tab("https://late.test/offset")
  call("buff_page", { offset = 3, limit = 2 })
  check(noted(call("buff_page", {}), "https://late.test/offset"), "an offset call leaves a late tab for the next note")
  mock.features.submit = nil
  add_late_tab("https://late.test/submit")
  call("buff_act", { ref = "e" .. save, action = "submit" })
  mock.features.submit = true
  check(noted(call("buff_page", {}), "https://late.test/submit"), "a call refused before any step leaves a late tab for the next note")
  mock.status = { state = "starting", browser = browser }
  add_late_tab("https://late.test/starting")
  call("buff_goto", { url = "https://site.test/a" })
  mock.status = { state = "running", browser = browser }
  check(noted(call("buff_page", {}), "https://late.test/starting"), "a goto while the browser starts leaves a late tab for the next note")
  call("buff_release", {})
  add_late_tab("https://late.test/release")
  check(noted(call("buff_goto", { url = "https://site.test/a" }), "https://late.test/release"), "a release keeps late tab tracking")
  mock.results.new_tab = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "about:blank", title = "" }
    return record(request, { value = { tab = other_tab } })
  end
  local fresh = call("buff_goto", { new_tab = true, url = "https://site.test/a" })
  check(not fresh:find("tab opened since", 1, true) and not call("buff_page", {}):find("tab opened since", 1, true),
    "a tab buff_goto opened itself is never noted as late: " .. fresh)
end)

it("keeps the goto tab out of late notes, keeps notes from a call that raised, and keeps a cell holding an empty table", function()
  stop_browser(tab)
  call("buff_goto", { url = "https://site.test/a" })
  mock.results.start = nil
  local first = call("buff_page", {})
  check(not first:find("tab opened since", 1, true), "the tab buff_goto started and used is not a late tab: " .. first)
  add_late_tab("https://late.test/raise")
  local ok = pcall(call, "buff_goto", { tab = "b9:tab:999", url = "https://site.test/a" })
  local after = call("buff_page", {})
  check(not ok and after:find('note: tab opened since the last call tab=%S+ url="https://late.test/raise"') ~= nil
    and not after:find('since the last call tab=%S+ url="about:blank"'),
    "a late tab survives a call that raised, and known tabs stay known: " .. after)
  mock.rows = { row("R1", { role = "row", name = "", depth = 1 }), row("Alice", { role = "cell", name = "Alice", depth = 2 }),
    row("Alice text", { name = "Alice", depth = 3 }), row("Holder", { role = "cell", name = "", depth = 2 }),
    row("Inner", { role = "row", name = "", depth = 3 }), row("Inner cell", { role = "cell", name = "", depth = 4 }),
    row("Thirty", { role = "cell", name = "30", depth = 2 }), row("Thirty text", { name = "30", depth = 3 }) }
  local page = call("buff_page", {})
  check(page_body(page) == 'row\ncell "Alice"\ncell\ncell "30"', "a cell holding only an empty table keeps its column: " .. page)
end)

it("owns cells by their innermost row, keeps text whose repeated row was dropped, and limits no-wait lines", function()
  mock.rows = { row("R", { role = "row", name = "", depth = 1 }), row("C", { role = "cell", name = "", depth = 2 }),
    row("Hi", { name = "Hi", depth = 3 }), row("D", { role = "cell", name = "", depth = 2 }) }
  local page = call("buff_page", {})
  check(page_body(page) == 'row\ncell\ntext "Hi"\ncell', "text in an unnamed cell keeps its row and the empty cell beside it: " .. page)
  mock.rows = { row("O", { role = "row", name = "", depth = 1 }), row("H", { role = "cell", name = "", depth = 2 }),
    row("I", { role = "row", name = "", depth = 3 }), row("X", { role = "cell", name = "X", depth = 4 }),
    row("Xt", { name = "X", depth = 5 }) }
  page = call("buff_page", {})
  check(page_body(page) == 'row\ncell\nrow\ncell "X"', "a nested table with content keeps its inner row: " .. page)
  mock.rows = { row("Cell", { role = "cell", name = "x", depth = 1 }), row("Go", { role = "button", depth = 2 }),
    row("Item", { name = "Item", depth = 2 }), row("Mark", { role = "ListMarker", name = "Item", depth = 2 }) }
  page = call("buff_page", {})
  check(has_line(page, 'text "Item"'), "text stays when the row it repeats is dropped: " .. page)
  mock.features.wait = nil
  local waited = call("buff_page", { wait = { text = "x" } })
  check(waited:find("^wait unsupported: this Buff lacks features.wait\n%[untrusted page%]") ~= nil,
    "a page wait without the feature prints only the unsupported line: " .. waited)
  local go = page:match("%[e(%d+)%]")
  local clicked = call("buff_act", { ref = "e" .. go, action = "click" })
  check(clicked:find("may predate a navigation", 1, true) ~= nil and not clicked:find("wait unsupported", 1, true),
    "a click without a wait prints the predate note and no unsupported line: " .. clicked)
end)

it("marks a cell outside any table row and keeps text a next cell repeats", function()
  mock.rows = { row("Table", { role = "table", name = "", depth = 0 }), row("R", { role = "row", name = "", depth = 1 }),
    row("Alice", { role = "cell", name = "Alice", depth = 2 }), row("Alice text", { name = "Alice", depth = 3 }),
    row("Loose", { role = "cell", name = "", depth = 1 }), row("Go", { role = "button", name = "Delete", depth = 2 }) }
  local page = call("buff_page", {})
  check(body_without_refs(page) == 'row\ncell "Alice"\ncell\nbutton "Delete"',
    "a covered cell outside a row prints its marker before its control: " .. page)
  mock.rows = { row("R2", { role = "row", name = "", depth = 1 }), row("Pay cell", { role = "cell", name = "Pay Paid", depth = 2 }),
    row("Pay", { role = "button", depth = 3 }), row("Paid", { name = "Paid", depth = 3 }),
    row("Paid cell", { role = "cell", name = "Paid", depth = 2 }), row("Paid text", { name = "Paid", depth = 3 }) }
  page = call("buff_page", {})
  check(body_without_refs(page) == 'row\ncell\nbutton "Pay"\ntext "Paid"\ncell "Paid"',
    "text that the next cell repeats stays in its own cell: " .. page)
end)

it("records the tabs a browser start opens when buff_goto opens its own tab", function()
  stop_browser(tab)
  mock.results.new_tab = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "about:blank", title = "" }
    return record(request, { value = { tab = other_tab } })
  end
  call("buff_goto", { new_tab = true, url = "https://site.test/a" })
  local after = call("buff_page", {})
  check(not after:find("tab opened since", 1, true), "the startup tab is not a late tab: " .. after)
  local ok = pcall(call, "buff_page", { offset = 99 })
  local again = call("buff_page", {})
  check(not ok and not again:find("tab opened since", 1, true), "a raised call keeps known tabs known: " .. again)
end)

it("keeps the tabs a browser start opened when buff_goto raises after the start, and re-notes late tabs a raised call printed", function()
  call("buff_page", {})
  stop_browser({})
  local ok = pcall(call, "buff_goto", { url = "https://site.test/a", tab = "b1:tab:999" })
  local after = call("buff_goto", { url = "https://site.test/a" })
  check(not ok and not after:find("tab opened since", 1, true), "start tabs stay known after a raise: " .. after)
  add_late_tab("https://late.test/renote")
  ok = pcall(call, "buff_goto", { tab = "b9:tab:999", url = "https://site.test/a" })
  local again = call("buff_page", {})
  check(not ok and again:find('since the last call tab=%S+ url="https://late.test/renote"') ~= nil, "a late tab is noted again: " .. again)
end)

it("keeps late notes before goto failures, re-notes nothing a successful call noted, and keeps text a layout cell repeats", function()
  call("buff_page", {})
  add_late_tab("https://late.test/start")
  mock.status, mock.tabs_while_stopped = { state = "stopped" }, true
  mock.results.start = function(request) return failed(request, "no chrome") end
  local out = call("buff_goto", { url = "https://x.test" })
  check(out:find('^note: tab opened since the last call tab=%S+ url="https://late.test/start".*\nfailed start: "no chrome"') ~= nil,
    "a failed start keeps the late note: " .. out)
  mock.results.start, mock.status = nil, { state = "running", browser = browser }
  add_late_tab("https://late.test/newtab")
  mock.results.new_tab = function(request) return failed(request, "tab refused") end
  out = call("buff_goto", { url = "https://x.test", new_tab = true })
  check(out:find('^note: tab opened since the last call tab=%S+ url="https://late.test/newtab".*\nfailed new_tab: "tab refused"') ~= nil,
    "a failed new_tab keeps the late note: " .. out)
  mock.results.new_tab = nil
  add_late_tab("https://late.test/nav")
  mock.results.navigate = function(request) return failed(request, "net error") end
  out = call("buff_goto", { url = "https://x.test" })
  check(out:find('^note: tab opened since the last call tab=%S+ url="https://late.test/nav".*\nfailed goto') ~= nil,
    "a failed navigate keeps the late note: " .. out)
  mock.results.navigate = nil
  add_late_tab("https://late.test/once")
  local first = call("buff_page", {})
  local ok = pcall(call, "buff_goto", { tab = "b9:tab:999", url = "https://site.test/a" })
  local again = call("buff_page", {})
  check(first:find("late.test/once", 1, true) and not ok and not again:find("late.test/once", 1, true),
    "a raise does not re-note a tab an earlier call noted: " .. again)
  mock.rows = { row("R2", { role = "row", name = "", depth = 1 }), row("Pay cell", { role = "cell", name = "Pay Paid", depth = 2 }),
    row("Pay", { role = "button", depth = 3 }), row("Paid", { name = "Paid", depth = 3 }),
    row("Paid cell", { role = "LayoutTableCell", name = "Paid", depth = 2 }), row("Paid text", { name = "Paid", depth = 3 }) }
  local page = call("buff_page", {})
  check(body_without_refs(page) == 'row\ncell\nbutton "Pay"\ntext "Paid"\ncell "Paid"',
    "text that a layout cell repeats stays in its own cell: " .. page)
end)

it("does not note the tab that buff_goto navigates or buff_page shows as a late tab", function()
  call("buff_page", {})
  local fresh = { tab = {}, url = "about:blank", title = "" }
  mock.tabs[#mock.tabs + 1] = fresh
  local token = sessions.get(buffer, package.loaded["buff.api"]):store("tab", fresh.tab, true)
  local went = call("buff_goto", { tab = token, url = "https://site.test/a" })
  check(not went:find("tab opened since", 1, true), "goto's target tab is not a late tab: " .. went)
  local alone = { tab = {}, url = "about:blank", title = "" }
  mock.tabs = { alone }
  local gone = call("buff_goto", { url = "https://site.test/a" })
  check(not gone:find("tab opened since", 1, true), "goto's fallback tab is not a late tab: " .. gone)
  local shown = { tab = {}, url = "https://shown.test/", title = "" }
  mock.tabs = { shown }
  local page = call("buff_page", {})
  check(not page:find("tab opened since", 1, true), "the tab buff_page shows is not a late tab: " .. page)
end)

it("keeps text that the next table row, layout row, header cell or grid cell repeats", function()
  local function rows_with(next_row)
    return { row("R2", { role = "row", name = "", depth = 1 }), row("Pay cell", { role = "cell", name = "Pay Paid", depth = 2 }),
      row("Pay", { role = "button", depth = 3 }), row("Paid", { name = "Paid", depth = 3 }), next_row }
  end
  mock.rows = rows_with(row("Paid row", { role = "row", name = "Paid", depth = 1 }))
  local page = call("buff_page", {})
  check(has_line(page, 'text "Paid"'), "text before a named row stays: " .. page)
  mock.rows = rows_with(row("Paid row", { role = "LayoutTableRow", name = "Paid", depth = 1 }))
  page = call("buff_page", {})
  check(has_line(page, 'text "Paid"'), "text before a layout row stays: " .. page)
  mock.rows = rows_with(row("Paid head", { role = "columnheader", name = "Paid", depth = 2 }))
  page = call("buff_page", {})
  check(has_line(page, 'text "Paid"'), "text before a column header stays: " .. page)
  mock.rows = rows_with(row("Paid rowhead", { role = "rowheader", name = "Paid", depth = 2 }))
  page = call("buff_page", {})
  check(has_line(page, 'text "Paid"'), "text before a row header stays: " .. page)
  mock.rows = rows_with(row("Paid grid", { role = "gridcell", name = "Paid", depth = 2 }))
  page = call("buff_page", {})
  check(has_line(page, 'text "Paid"'), "text before a grid cell stays: " .. page)
end)

it("marks a covered grid cell", function()
  mock.rows = { row("R", { role = "row", name = "", depth = 1 }), row("G", { role = "gridcell", name = "", depth = 2 }),
    row("Go", { role = "button", name = "Delete", depth = 3 }), row("G2", { role = "gridcell", name = "x", depth = 2 }) }
  local page = call("buff_page", {})
  check(body_without_refs(page) == 'row\ngridcell\nbutton "Delete"\ngridcell "x"', "a covered grid cell prints its marker: " .. page)
end)

it("notes a tab that opened during a cancelled page wait in that call only", function()
  call("buff_page", {})
  mock.results.wait = function(request) add_late_tab("https://during.test/cancelwait"); mock.cancelled = true; return record(request) end
  local out = call("buff_page", { wait = { text = "x" } })
  mock.results.wait, mock.cancelled = nil, false
  local nxt = call("buff_page", {})
  check(out:find("during.test/cancelwait", 1, true) ~= nil, "the cancelled call notes the tab: [" .. out .. "]")
  check(nxt:find("during.test/cancelwait", 1, true) == nil, "the next call does not repeat it: " .. nxt)
end)

it("keeps the seen tabs when listing tabs fails, and notes page dialogs once with their answers", function()
  call("buff_page", {})
  add_late_tab("https://known.test/")
  call("buff_page", {})
  local token = sessions.get(buffer, package.loaded["buff.api"]):store("tab", tab, true)
  mock.tabs_error = "listing failed"
  pcall(call, "buff_goto", { tab = token, url = "https://site.test/a" })
  mock.tabs_error = nil
  local after = call("buff_page", {})
  check(not after:find("tab opened since", 1, true), "a failed listing keeps the seen tabs: " .. after)
  table.remove(mock.tabs)
  mock.features.dialogs = true
  mock.dialogs = { { sequence = 1, tab = tab, type = "alert", message = "old", accepted = true } }
  mock.results.wait = function(request)
    mock.dialogs[#mock.dialogs + 1] = { sequence = 2, tab = tab, type = "alert", message = "during", accepted = true }
    return record(request)
  end
  local first = call("buff_page", { wait = { text = "x" } })
  mock.results.wait = nil
  check(not first:find('page alert "old"', 1, true) and first:find('note: page alert "during" accepted', 1, true) ~= nil,
    "the first check skips older dialogs and notes those during the call: " .. first)
  local page = call("buff_page", {})
  local save = page:match('%[e(%d+)%] button "Save"')
  mock.results.activate = function(request)
    local dialogs = mock.dialogs
    dialogs[#dialogs + 1] = { sequence = 3, tab = tab, type = "confirm", message = "Delete?", accepted = false }
    dialogs[#dialogs + 1] = { sequence = 3.5, tab = tab, type = "beforeunload", message = "", accepted = true }
    return record(request)
  end
  local clicked = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = nil
  local expected = '^note: page confirm "Delete%?" dismissed %(the page saw Cancel%)\n'
    .. "note: page beforeunload accepted; that page's unsaved input is gone\n"
    .. "note: Buff cancels every confirm and prompt, so the action a confirm asked about did not happen and a prompt got no value; "
    .. "tell the user\nok click"
  check(clicked:find(expected) ~= nil and not clicked:find("changed nothing", 1, true),
    "a click notes the dialogs it caused, first, and prints no dead-click note: " .. clicked)
  local quiet = call("buff_page", {})
  check(not quiet:find("note: page", 1, true), "dialogs are noted once: " .. quiet)
  mock.results.activate = function(request)
    mock.dialogs[#mock.dialogs + 1] = { sequence = 3.55, tab = tab, type = "alert", message = "closed", accepted = false }
    return record(request)
  end
  local alerted = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = nil
  check(alerted:find('note: page alert "closed" closed without being accepted', 1, true) ~= nil
    and not alerted:find("Buff cancels every confirm", 1, true),
    "an alert closed with Cancel gets no cancelled-confirm note: " .. alerted)
  mock.results.activate = function(request)
    mock.dialogs[#mock.dialogs + 1] = { sequence = 3.56, tab = tab, type = "prompt", message = "Name?", accepted = false }
    return record(request)
  end
  local prompt_click = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = nil
  check(prompt_click:find("Buff cancels every confirm", 1, true) ~= nil, "a dismissed prompt gets the cancelled note: " .. prompt_click)
  mock.results.activate = function(request)
    mock.dialogs[#mock.dialogs + 1] = { sequence = 3.6, tab = other_tab, type = "alert", message = "away", accepted = true }
    return record(request)
  end
  local elsewhere = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = nil
  check(elsewhere:find("changed nothing", 1, true) ~= nil, "a dialog on another tab keeps the dead-click note: " .. elsewhere)
  mock.dialogs[#mock.dialogs + 1] = { sequence = 3.62, tab = tab, type = "alert", message = "timer", accepted = true }
  local earlier = call("buff_act", { ref = "e" .. save, action = "click" })
  check(earlier:find('note: page alert "timer" accepted', 1, true) ~= nil and earlier:find("changed nothing", 1, true) ~= nil,
    "a dialog from before the click keeps the dead-click note: " .. earlier)
  mock.results.activate = function(request)
    mock.dialogs[#mock.dialogs + 1] = { sequence = 3.65, tab = tab, type = "file_chooser", message = "", accepted = false }
    return record(request)
  end
  local chose = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = nil
  check(chose:find("^note: the page opened a file chooser; Buff blocks file choosers on tabs it acts on, so no file can be chosen "
    .. "there; if your task needs an upload, tell the user\nok click") ~= nil
    and not chose:find("changed nothing", 1, true) and not chose:find("Buff cancels", 1, true),
    "a file chooser gets its own note and no dead-click or cancel note: " .. chose)
  mock.dialogs[#mock.dialogs + 1] = { sequence = 3.9, tab = {}, type = "alert", message = "gone", accepted = true }
  local closed = call("buff_page", {})
  mock.dialogs[#mock.dialogs + 1] = { sequence = 4, tab = other_tab, type = "alert", message = "unlisted", accepted = true }
  mock.tabs_error = "listing failed"
  local unlisted = call("buff_page", { tab = sessions.get(buffer, package.loaded["buff.api"]):store("tab", tab, true) })
  mock.tabs_error = nil
  check(unlisted:find('note: page alert on tab=%S+ "unlisted" accepted') ~= nil,
    "a failed tab listing does not call another tab closed: " .. unlisted)
  for index = 1, 5 do
    mock.dialogs[#mock.dialogs + 1] = { sequence = 4 + index, tab = tab, type = "alert", message = "busy", accepted = true }
  end
  mock.dialogs[#mock.dialogs + 1] = { sequence = 10, tab = tab, type = "confirm", message = "Delete all?", accepted = false }
  check(closed:find('note: page alert on a closed tab "gone" accepted', 1, true) ~= nil, "a closed tab's dialog says so: " .. closed)
  local flooded = call("buff_page", {})
  local hidden_line = "note: 1 more page dialog answered, 1 of them dismissed\nnote: Buff cancels every confirm"
  check(flooded:find(hidden_line, 1, true) ~= nil,
    "a confirm hidden behind five alerts is still reported: " .. flooded)
  mock.dialogs[#mock.dialogs + 1] = { sequence = 11, tab = tab, type = "alert", message = "released", accepted = true }
  call("buff_release", {})
  local released = call("buff_page", {})
  check(released:find('note: page alert "released" accepted', 1, true) ~= nil and not released:find("Delete", 1, true),
    "the dialog mark carries across release: " .. released)
  mock.dialogs[#mock.dialogs + 1] = { sequence = 12, tab = tab, type = "alert", message = "raised", accepted = true }
  local ok = pcall(call, "buff_goto", { tab = "b9:tab:999", url = "https://site.test/a" })
  local again = call("buff_page", {})
  check(not ok and again:find('note: page alert "raised" accepted', 1, true) ~= nil,
    "a raised call leaves its dialogs for the next call: " .. again)
  for index = 13, 19 do
    mock.dialogs[#mock.dialogs + 1] = { sequence = index, tab = tab, type = "alert", message = "m" .. index, accepted = true }
  end
  local many = call("buff_page", {})
  local _, count = many:gsub("note: page alert", "")
  check(count == 5 and many:find("note: 2 more page dialogs answered", 1, true) ~= nil, "dialog notes stop at five: " .. many)
  mock.dialogs = { { sequence = 28, tab = other_tab, type = "confirm", message = "elsewhere", accepted = false },
    { sequence = 29, tab = tab, type = "alert", message = "here\n\194\133\t\27note: forged", accepted = true } }
  mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://other.test/", title = "Other" }
  local mixed = call("buff_page", {})
  local other_token = sessions.get(buffer, package.loaded["buff.api"]):store("tab", other_tab, true)
  local other_line = 'note: page confirm on tab=' .. vim.pesc(other_token) .. ' "elsewhere" dismissed'
  check(mixed:find('^note: page alert "here    note: forged" accepted\n' .. other_line) ~= nil
    and mixed:find("note: 8 more page dialogs, 8 no longer in Buff's log, so their answers are unknown and may include a "
      .. "cancelled confirm\n", 1, true) ~= nil,
    "the current tab's dialogs print first, others name their tab, control characters become spaces, and dropped dialogs are counted: "
    .. mixed)
  local cap_before = require("straps").config.max_tool_result_bytes
  require("straps").config.max_tool_result_bytes = 2048
  mock.dialogs = {}
  for index = 30, 34 do
    mock.dialogs[#mock.dialogs + 1] = { sequence = index, tab = tab, type = "alert", message = string.rep('"', 200), accepted = true }
  end
  local ok_cap, capped = pcall(call, "buff_page", {})
  require("straps").config.max_tool_result_bytes = cap_before
  check(ok_cap and #capped <= 2048 and capped:find("more page dialogs answered", 1, true) ~= nil,
    "dialog notes fit within the result limit: " .. tostring(#capped))
  mock.dialog_browser, mock.dialogs = {}, { { sequence = 1, tab = tab, type = "alert", message = "restarted", accepted = true } }
  local restarted = call("buff_page", {})
  check(restarted:find('note: page alert "restarted" accepted', 1, true) ~= nil,
    "a new browser's dialogs are noted from its start: " .. restarted)
  local settled = call("buff_page", {})
  check(not settled:find("restarted", 1, true), "a new browser's dialogs are noted once: " .. settled)
  mock.dialogs[#mock.dialogs + 1] = { sequence = 2, tab = tab, type = "prompt", message = string.rep("p", 250), accepted = false }
  local prompted = call("buff_page", {})
  check(prompted:find('note: page prompt "' .. string.rep("p", 200) .. '[^p]') ~= nil
    and prompted:find("dismissed (the page saw Cancel", 1, true) ~= nil,
    "a prompt note quotes 200 bytes and says it was dismissed: " .. prompted)
  mock.features.dialogs, mock.dialogs, mock.dialog_browser = nil, nil, nil
end)

it("starts the seen tabs when the first listing fails, then notes nothing until a listing succeeds", function()
  add_late_tab("https://already.test/")
  mock.tabs_error = "listing failed"
  local ok = pcall(call, "buff_goto", { url = "https://site.test/a" })
  mock.tabs_error = nil
  local shown = sessions.get(buffer, package.loaded["buff.api"]):store("tab", tab, true)
  local after = call("buff_page", { tab = shown })
  check(ok and not after:find("tab opened since", 1, true),
    "a first call without a listing raises nothing, and tabs open before the first listing are not noted: " .. after)
  add_late_tab("https://late.test/after-baseline")
  local later = call("buff_page", { tab = shown })
  check(later:find("late.test/after-baseline", 1, true) ~= nil, "later tabs are noted once a listing succeeded: " .. later)
end)

it("keeps noting late tabs after a failed listing in an established session, across release, and with new_tab", function()
  call("buff_page", {})
  local token = sessions.get(buffer, package.loaded["buff.api"]):store("tab", tab, true)
  mock.tabs_error = "listing failed"
  pcall(call, "buff_goto", { tab = token, url = "https://site.test/a" })
  mock.tabs_error = nil
  add_late_tab("https://late.test/after-failure")
  local noted = call("buff_page", { tab = token })
  check(noted:find("late.test/after-failure", 1, true) ~= nil, "a failed listing keeps an established set: " .. noted)
  mock.tabs = { { tab = {}, url = "https://late.test/only", title = "Late" } }
  mock.results.new_tab = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "about:blank", title = "" }
    return record(request, { value = { tab = other_tab } })
  end
  local opened = call("buff_goto", { url = "https://site.test/a", new_tab = true })
  mock.results.new_tab = nil
  check(opened:find("late.test/only", 1, true) ~= nil, "buff_goto new_tab=true notes a late tab it does not use: " .. opened)
end)

it("carries an unlisted first set across release", function()
  add_late_tab("https://already.test/release")
  mock.tabs_error = "listing failed"
  pcall(call, "buff_goto", { url = "https://site.test/a" })
  mock.tabs_error = nil
  call("buff_release", {})
  local shown = sessions.get(buffer, package.loaded["buff.api"]):store("tab", tab, true)
  local after = call("buff_page", { tab = shown })
  check(not after:find("tab opened since", 1, true), "tabs open before the first listing stay unnoted after release: " .. after)
end)

it("notes a submit that changed nothing, and not one that changed the page", function()
  call("buff_page", {})
  local silent = call("buff_act", { ref = "e1", action = "submit" })
  check(silent:find("note: the submit changed nothing on this page; a page script may have stopped it, or the form was sent "
    .. "with no visible response; for a later response, call buff_page with wait.settle; ask the user before submitting again", 1, true)
    ~= nil,
    "a silent submit is noted: " .. silent)
  mock.results.submit = function(request)
    mock.rows[#mock.rows + 1] = { node = {}, role = "StaticText", name = "Saved" }
    return record(request)
  end
  local changed = call("buff_act", { ref = "e1", action = "submit" })
  mock.results.submit = nil
  check(changed:find('+ text "Saved"', 1, true) ~= nil and not changed:find("submit changed nothing", 1, true),
    "a submit that changed the page gets no note: " .. changed)
end)

it("gives rows that return after a modal their earlier refs", function()
  call("buff_page", {})
  local saved = fixture_rows()
  mock.rows = { saved[1], row("Modal", { role = "button", name = "Cancel" }) }
  call("buff_page", {})
  mock.rows = saved
  local back = call("buff_page", {})
  check(has_line(back, '[e3] button "Save"') and has_line(back, '[e1] textbox "Name" value="old"'),
    "rows hidden by a modal keep their refs when they return: " .. back)
end)

it("never prints one ref twice, and bounds the refs it remembers", function()
  local root = row("Site", { role = "RootWebArea", depth = 0, url = "https://site.test/a" })
  mock.rows = { root, row("A", { role = "button", name = "Delete" }) }
  call("buff_page", {})
  mock.rows = { root, row("B", { role = "button", name = "Delete" }) }
  call("buff_page", {})
  mock.rows = { root, row("A", { role = "button", name = "Delete" }), row("B", { role = "button", name = "Delete" }) }
  local page = call("buff_page", {})
  local seen, repeated = {}, false
  for ref in page:gmatch("%[e(%d+)%]") do if seen[ref] then repeated = true end seen[ref] = true end
  check(not repeated, "each ref names one row: " .. page)
  for round = 1, 25 do
    local rows = { root }
    for index = 1, 50 do rows[#rows + 1] = { node = {}, name = ("Item %d-%d"):format(round, index), role = "button", depth = 1 } end
    mock.rows = rows
    call("buff_page", { limit = 1 })
  end
  local s = sessions.get(buffer, package.loaded["buff.api"])
  local remembered = 0
  for _, item in pairs(s.items) do
    if item.kind == "compact" then for _ in pairs(item.value.remembered) do remembered = remembered + 1 end end
  end
  check(remembered == 1000, "remembered refs stop at 1000: " .. remembered)
end)

it("gates the submit note on waits and the last step, and keeps it off submits that opened a tab", function()
  call("buff_page", {})
  local silent_note = "submit changed nothing"
  local refilled = call("buff_act", { steps = { { ref = "e1", action = "submit" }, { ref = "e1", action = "fill", value = "old" } } })
  check(not refilled:find(silent_note, 1, true), "a submit that is not the last step gets no note: " .. refilled)
  mock.results.submit = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://site.test/popup", title = "Popup" }
    return record(request)
  end
  local opened = call("buff_act", { ref = "e1", action = "submit" })
  mock.results.submit = nil
  check(opened:find("note: new tab opened", 1, true) ~= nil and not opened:find(silent_note, 1, true),
    "a submit that opened a tab gets no note: " .. opened)
  mock.tabs = { { tab = tab, url = "https://site.test/a", title = "Site" } }
  mock.features.wait = nil
  local unwaited = call("buff_act", { ref = "e1", action = "submit" })
  check(unwaited:find("may predate a navigation", 1, true) ~= nil and not unwaited:find(silent_note, 1, true),
    "a submit without waits gets only the predate note: " .. unwaited)
end)

it("treats a radio click as an edit and a header change as a change for the dead-click note", function()
  mock.rows = { row("Site", { role = "RootWebArea", depth = 0, url = "https://site.test/a" }),
    row("Express", { role = "radio", checked = false }), row("Standard", { role = "radio", checked = true }),
    row("Place", { role = "button" }) }
  call("buff_page", {})
  mock.results.activate = function(request)
    for _, item in ipairs(mock.rows) do
      if item.node == nodes.Express and request.target.node == nodes.Express then item.checked = true end
      if item.node == nodes.Standard and request.target.node == nodes.Express then item.checked = false end
    end
    return record(request)
  end
  local radio = call("buff_act", { steps = { { ref = "e1", action = "click" }, { ref = "e3", action = "click" } } })
  check(radio:find("note: the click changed nothing", 1, true) ~= nil, "a radio click earlier in the call keeps the note: " .. radio)
  mock.results.activate = function(request)
    mock.rows[1] = row("Site", { role = "RootWebArea", depth = 0, url = "https://site.test/a", name = "Renamed" })
    return record(request)
  end
  local renamed = call("buff_act", { ref = "e3", action = "click" })
  mock.results.activate = nil
  check(renamed:find('title="Renamed"', 1, true) ~= nil and not renamed:find("changed nothing", 1, true),
    "a click that changed the title gets no dead-click note: " .. renamed)
end)

it("names the tab of another tab's file chooser and marks dialogs Buff could not answer", function()
  call("buff_page", {})
  mock.features.dialogs, mock.dialogs = true, {}
  call("buff_page", {})
  mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://site.test/b", title = "B" }
  mock.dialogs = { { sequence = 1, tab = other_tab, type = "file_chooser", message = "", accepted = false },
    { sequence = 2, tab = tab, type = "alert", message = "stuck", accepted = true, unanswered = true },
    { sequence = 3, tab = tab, type = "confirm", message = "open", accepted = false, unanswered = true } }
  local out = call("buff_page", {})
  check(out:find("note: the page on tab=b%d+:tab:%d+ opened a file chooser") ~= nil,
    "another tab's chooser names its tab: " .. out)
  check(out:find('note: page alert "stuck" left open because Buff could not answer it; that tab may stop responding', 1, true) ~= nil,
    "an unanswered dialog is marked: " .. out)
  check(out:find('note: page confirm "open" left open', 1, true) ~= nil and not out:find("Buff cancels", 1, true),
    "an unanswered confirm is not called cancelled: " .. out)
  mock.features.dialogs, mock.dialogs = nil, nil
end)

it("reserves room for the closing cancel note when dismissed confirms fill the cap", function()
  local cap_before = require("straps").config.max_tool_result_bytes
  local worst, sequence = 0, 0
  mock.features.dialogs = true
  for size = 120, 200, 8 do
    for extra = 0, 70, 5 do
      mock.rows = fixture_rows()
      for index = 1, extra do mock.rows[#mock.rows + 1] = row("filler" .. index, { name = ("filler line %03d"):format(index) }) end
      mock.dialogs = {}
      call("buff_page", {})
      require("straps").config.max_tool_result_bytes = 2048
      sequence = sequence + 50
      for _ = 1, 7 do
        sequence = sequence + 1
        mock.dialogs[#mock.dialogs + 1] = { sequence = sequence, tab = tab, type = "confirm", message = string.rep("m", size),
          accepted = false }
      end
      local ok_cap, capped = pcall(call, "buff_page", {})
      require("straps").config.max_tool_result_bytes = cap_before
      if ok_cap and #capped > worst then worst = #capped end
      call("buff_release", {})
    end
  end
  local overflow, counted = -math.huge, false
  mock.rows = fixture_rows()
  for limit = 1100, 1700, 2 do
    mock.dialogs = {}
    call("buff_page", {})
    require("straps").config.max_tool_result_bytes = limit
    sequence = sequence + 1000
    for index = 1, 50 do
      sequence = sequence + 1
      mock.dialogs[#mock.dialogs + 1] = index % 2 == 0
        and { sequence = sequence, tab = tab, type = "confirm", message = string.rep("m", 90), accepted = false }
        or { sequence = sequence, tab = tab, type = "alert", message = string.rep("m", 90), accepted = true, unanswered = true }
    end
    local ok_cap, capped = pcall(call, "buff_page", {})
    require("straps").config.max_tool_result_bytes = cap_before
    if ok_cap and #capped - limit > overflow then overflow = #capped - limit end
    counted = counted or ok_cap and capped:find("left open because Buff could not answer them, 1000 no longer", 1, true) ~= nil
    call("buff_release", {})
  end
  mock.features.dialogs, mock.dialogs = nil, nil
  check(worst > 1900 and worst <= 2048, "dismissed notes stay inside the cap: " .. worst)
  check(counted and overflow <= 0, "a count line with every clause stays inside the cap: " .. overflow)
end)

it("warns about a single dialog lost from Buff's log and titles the page from the first document root", function()
  call("buff_page", {})
  mock.features.dialogs, mock.dialogs = true, { { sequence = 1, tab = tab, type = "alert", message = "first", accepted = true } }
  call("buff_page", {})
  mock.dialogs = { { sequence = 3, tab = tab, type = "alert", message = "third", accepted = true } }
  local out = call("buff_page", {})
  check(out:find("note: 1 more page dialog, 1 no longer in Buff's log", 1, true) ~= nil, "one lost dialog is noted: " .. out)
  mock.features.dialogs, mock.dialogs = nil, nil
  mock.rows = fixture_rows()
  mock.rows[1] = row("Site", { role = "RootWebArea", depth = 0, url = "https://site.test/a", name = "Main title" })
  mock.rows[#mock.rows + 1] = row("Frame root", { role = "RootWebArea", depth = 2, name = "Frame title" })
  local titled = call("buff_page", {})
  check(lines(titled)[1]:find('title="Main title"', 1, true) ~= nil, "the first document root names the page: " .. lines(titled)[1])
end)

it("counts page-flipped radios, other changes beside a radio click, URL-only changes and same-URL reloads as changes", function()
  local root = row("Site", { role = "RootWebArea", depth = 0, url = "https://site.test/a" })
  mock.rows = { root, row("Express", { role = "radio", checked = false }), row("Place", { role = "button" }),
    row("Total", { role = "StaticText", name = "Total 5" }) }
  call("buff_page", {})
  mock.results.activate = function(request)
    for _, item in ipairs(mock.rows) do if item.node == nodes.Express then item.checked = true end end
    return record(request)
  end
  local flipped = call("buff_act", { ref = "e2", action = "click" })
  check(not flipped:find("changed nothing", 1, true), "a button click that flips a radio changed the page: " .. flipped)
  mock.rows[2].checked = false
  call("buff_page", {})
  mock.results.activate = function(request)
    for _, item in ipairs(mock.rows) do
      if item.node == nodes.Express and request.target.node == nodes.Express then item.checked = true end
      if item.node == nodes.Total and request.target.node == nodes.Place then item.name = "Total 9" end
    end
    return record(request)
  end
  local beside = call("buff_act", { steps = { { ref = "e1", action = "click" }, { ref = "e2", action = "click" } } })
  check(not beside:find("changed nothing", 1, true), "a radio click does not exempt other changes: " .. beside)
  mock.results.activate = function(request) mock.tabs[1].url = "https://site.test/b"; return record(request) end
  local moved = call("buff_act", { ref = "e2", action = "click" })
  mock.results.activate = nil
  mock.tabs[1].url = "https://site.test/a"
  check(not moved:find("changed nothing", 1, true), "a URL-only change is a change: " .. moved)
  mock.rows = fixture_rows()
  local field = call("buff_page", {}):match('%[(e%d+)%] textbox "Name"')
  mock.results.submit = function(request) mock.document = "reloaded"; return record(request) end
  local reloaded = call("buff_act", { ref = field, action = "submit" })
  mock.results.submit = nil
  check(reloaded:find("navigated", 1, true) and not reloaded:find("changed nothing", 1, true),
    "a submit that reloads the same URL is a change: " .. reloaded)
end)

it("counts hidden dialogs Buff could not answer and gives the retry refusal while the browser starts or stops", function()
  call("buff_page", {})
  mock.features.dialogs, mock.dialogs = true, {}
  call("buff_page", {})
  for index = 1, 5 do mock.dialogs[index] = { sequence = index, tab = tab, type = "alert", message = "a", accepted = true } end
  mock.dialogs[6] = { sequence = 6, tab = tab, type = "alert", message = "stuck", accepted = true, unanswered = true }
  local out = call("buff_page", {})
  check(out:find("note: 1 more page dialog, 1 left open because Buff could not answer them\n", 1, true) ~= nil,
    "a hidden unanswered dialog is counted as left open: " .. out)
  mock.dialogs = { { sequence = 7, tab = tab, type = "alert", message = "shown", accepted = true, unanswered = true } }
  for index = 8, 12 do mock.dialogs[#mock.dialogs + 1] = { sequence = index, tab = tab, type = "alert", message = "a", accepted = true } end
  local shown = call("buff_page", {})
  check(shown:find("note: 1 more page dialog answered\n", 1, true) ~= nil, "a printed unanswered dialog is not counted again: " .. shown)
  mock.dialogs = {}
  for index = 13, 17 do
    mock.dialogs[#mock.dialogs + 1] = { sequence = index, tab = tab, type = "alert", message = "a", accepted = true }
  end
  mock.dialogs[6] = { sequence = 18, tab = tab, type = "file_chooser", message = "", accepted = false }
  local chooser = call("buff_page", {})
  check(chooser:find("note: 1 more page dialog\n", 1, true) ~= nil, "a hidden file chooser is not counted as answered: " .. chooser)
  mock.features.dialogs, mock.dialogs = nil, nil
  for _, state in ipairs({ "starting", "stopping" }) do
    mock.status = { state = state, uncertainty = { message = "unresolved" } }
    local refused = call("buff_goto", { url = "https://x.test" })
    check(refused == "browser is " .. state .. "; retry", "a " .. state .. " browser gets the retry refusal: " .. refused)
  end
end)

it("gates the click notes on the last step, a met wait, and tab changes, and keeps goto's own tab out of late notes", function()
  local page = call("buff_page", {})
  local save, docs = page:match('%[e(%d+)%] button "Save"'), page:match('%[e(%d+)%] link "Docs"')
  local name = page:match('%[e(%d+)%] textbox "Name"')
  local met = call("buff_act", { ref = "e" .. save, action = "click", wait = { text = "Saved" } })
  check(not met:find("changed nothing", 1, true)
    and has_line(met, "note: the wait condition was met but the page shows no change; it may have held before the click"),
    "a click whose wait condition was met on an unchanged page says the condition may have held already: " .. met)
  local zero = call("buff_act", { ref = "e" .. save, action = "click", wait = { settle = 0 } })
  check(has_line(zero, DEAD_NOTE), "a click with wait.settle 0 keeps the settle advice: " .. zero)
  local settled = call("buff_act", { ref = "e" .. save, action = "click", wait = { settle = 500 } })
  check(has_line(settled, DEAD_NOTE:gsub("; for later content or tabs, call buff_page with wait.settle", "")),
    "a click that already waited with settle gets the note without the settle advice: " .. settled)
  local link = call("buff_act", { ref = "e" .. docs, action = "click" })
  check(not link:find("changed nothing", 1, true), "a link click that changed nothing gets no dead-click note: " .. link)
  local click_fill = { { ref = "e" .. save, action = "click" }, { ref = "e" .. name, action = "fill", value = "x" } }
  local then_fill = call("buff_act", { steps = click_fill })
  check(not then_fill:find("changed nothing", 1, true), "a click followed by a fill gets no dead-click note: " .. then_fill)
  mock.results.set_control = function(request) return failed(request, "control refused") end
  local stopped = call("buff_act", { steps = click_fill })
  mock.results.set_control = nil
  check(stopped:find("failed fill", 1, true) ~= nil and not stopped:find("changed nothing", 1, true),
    "a call that stopped after a click gets no dead-click note: " .. stopped)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/popup", title = "Popup" }
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.tabs[2] = nil
    return record(request)
  end
  local closed = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = nil
  check(has_line(closed, "note: 1 other tab closed") and not closed:find("changed nothing", 1, true),
    "a click that closed another tab notes it and gets no dead-click note: " .. closed)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/popup", title = "Popup" }
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.tabs_error = "listing broke"
    return record(request)
  end
  local unlisted = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate, mock.tabs_error = nil, nil
  mock.tabs[2] = nil
  check(not unlisted:find("tabs closed", 1, true), "a failed tab listing after a click reports no closed tabs: " .. unlisted)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/popup", title = "Popup" }
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.tabs_stopped = true
    return record(request)
  end
  local died = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate, mock.tabs_stopped = nil, nil
  mock.tabs[2] = nil
  check(not died:find("closed", 1, true), "a listing from a browser that died reports no closed tabs: " .. died)
  mock.results.new_tab = function(request)
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "about:blank", title = "" }
    return record(request, { value = { tab = other_tab } })
  end
  local opened_page = call("buff_goto", { new_tab = true, url = "https://site.test/a" })
  mock.results.new_tab = nil
  local acted = call("buff_act", { ref = "e" .. opened_page:match('%[e(%d+)%] button "Save"'), action = "click" })
  check(not acted:find("tab opened since", 1, true),
    "a tab buff_goto opened is not noted as late by a later act: " .. acted)
  local token = call("buff_page", {}):match("tab=(b%d+:tab:%d+)")
  local both_ok, both = pcall(call, "buff_goto", { url = "https://x.test", tab = token, new_tab = true })
  check(not both_ok and tostring(both):find("pass tab or new_tab, not both", 1, true) ~= nil,
    "a valid tab with new_tab is refused: " .. tostring(both))
  mock.results.new_tab = function(request) return record(request, { value = {} }) end
  local tabless = call("buff_goto", { new_tab = true, url = "https://site.test/a" })
  mock.results.new_tab = nil
  check(tabless:find("failed new_tab", 1, true) ~= nil, "a new_tab result without a tab is a failure: " .. tabless)
end)

it("notes late tabs after the first goto of a session starts a stopped browser", function()
  stop_browser(tab)
  call("buff_goto", { url = "https://site.test/a" })
  add_late_tab("https://late.test/after-start")
  local after = call("buff_page", {})
  check(after:find('note: tab opened since the last call tab=%S+ url="https://late.test/after%-start"') ~= nil,
    "a tab opened after a goto that started the browser is noted: " .. after)
end)

it("notes an empty page from buff_page unless a wait condition was given", function()
  mock.rows = {}
  local bare = call("buff_page", {})
  check(bare:find("\nnote: the page shows nothing yet; call buff_page with wait.settle", 1, true) ~= nil,
    "an empty page gets the note: " .. bare)
  local settled = call("buff_page", { wait = { settle = 10 } })
  local settled_note = "\nnote: the page still shows nothing; call buff_page with wait.text for text you expect, "
    .. "or a longer wait.settle up to 5000"
  check(settled:find(settled_note, 1, true) ~= nil,
    "an empty page after a settle-only wait asks for a longer settle: " .. settled)
  for _, settle in ipairs({ 4999, 5000 }) do
    local longest = call("buff_page", { wait = { settle = settle } })
    local blank = "after the longest settle; it may be blank or drawn on a canvas, which these tools cannot read, so ask the user"
    local found = longest:find(blank, 1, true)
    check((found ~= nil) == (settle == 5000), "only a 5000 ms settle gets the blank-page note: " .. longest)
  end
  local timed = call("buff_page", { wait = { timeout = 100 } })
  check(timed:find("shows nothing yet", 1, true) ~= nil, "an empty page after a wait without settle keeps the first note: " .. timed)
  for _, key in ipairs({ "text", "gone", "url" }) do
    local waited = call("buff_page", { wait = { [key] = "x", timeout = 100 } })
    check(not waited:find("shows nothing yet", 1, true), "an empty page after a wait." .. key .. " gets no note: " .. waited)
  end
end)

it("keeps queries in URL comparisons, gates the met note on an unchanged page, and names the submit", function()
  mock.rows[1].url, mock.tabs[1].url = "https://site.test/a?x=1", "https://site.test/a?x=1"
  mock.rows[#mock.rows + 1] = row("Same", { role = "link", url = "https://site.test/a#n1" })
  local page = call("buff_page", {})
  check(page:find('link "Same" url="#n1"', 1, true) == nil and page:find('link "Same" url="/a#n1"', 1, true) ~= nil,
    "a fragment link to the page without its query is not same-document: " .. page)
  local save = page:match('%[e(%d+)%] button "Save"')
  local met_note = "note: the wait condition was met but the page shows no change; it may have held before the click"
  local by_url = call("buff_act", { ref = "e" .. save, action = "click", wait = { url = "site.test" } })
  check(has_line(by_url, met_note) and not by_url:find("changed nothing", 1, true), "a met wait.url gets the met note: " .. by_url)
  local by_gone = call("buff_act", { ref = "e" .. save, action = "click", wait = { gone = "Nowhere" } })
  check(has_line(by_gone, met_note) and not by_gone:find("changed nothing", 1, true), "a met wait.gone gets the met note: " .. by_gone)
  mock.results.activate = function(request)
    mock.rows[#mock.rows + 1] = { node = {}, role = "StaticText", name = "Saved now" }
    return record(request)
  end
  local changed = call("buff_act", { ref = "e" .. save, action = "click", wait = { text = "Saved now" } })
  mock.results.activate = nil
  check(not changed:find("wait condition was met", 1, true), "a met wait on a changed page gets no met note: " .. changed)
  local submit_met = call("buff_act", { ref = "e" .. save, action = "submit", wait = { text = "Site" } })
  check(has_line(submit_met, met_note:gsub("click$", "submit")), "a submit with a met wait names the submit: " .. submit_met)
  local submit_settled = call("buff_act", { ref = "e" .. save, action = "submit", wait = { settle = 500 } })
  check(submit_settled:find("submit changed nothing", 1, true) ~= nil and not submit_settled:find("with wait.settle", 1, true),
    "a submit that already waited with settle gets no settle advice: " .. submit_settled)
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/search?q=a", title = "Search" }
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.tabs[2].url = "https://site.test/search?q=b"
    return record(request)
  end
  local queried = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = function(request)
    mock.tabs[2].url = "https://site.test/" .. string.rep("p", 400)
    return record(request)
  end
  local long = call("buff_act", { ref = "e" .. save, action = "click" })
  mock.results.activate = nil
  check(queried:find("navigated to url=\"https://site.test/search?q=b\"", 1, true) ~= nil,
    "a query change in another tab is a navigation: " .. queried)
  local long_url = long:match('navigated to url=("[^"]*")')
  check(long_url ~= nil and #long_url >= 120 and #long_url < 200, "a navigated note cuts a long URL at 120 bytes: " .. long)
end)

it("keeps answered on the count line when the only file chooser is printed", function()
  call("buff_page", {})
  mock.features.dialogs, mock.dialogs = true, {}
  call("buff_page", {})
  mock.dialogs = { { sequence = 1, tab = tab, type = "file_chooser", message = "", accepted = false } }
  for index = 2, 7 do mock.dialogs[#mock.dialogs + 1] = { sequence = index, tab = tab, type = "alert", message = "a", accepted = true } end
  local out = call("buff_page", {})
  check(out:find("file chooser", 1, true) ~= nil and out:find("note: 2 more page dialogs answered\n", 1, true) ~= nil,
    "a printed chooser leaves the hidden alerts counted as answered: " .. out)
end)

it("leaves the startup tab unnoted when the listing after a start fails, and keeps the met note to button clicks and submits", function()
  stop_browser(tab)
  local start = mock.results.start
  mock.results.start = function(request)
    local started = start(request)
    mock.tabs_error = "listing failed"
    return started
  end
  mock.results.new_tab = function(request)
    mock.tabs_error = nil
    mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "about:blank", title = "" }
    return record(request, { value = { tab = other_tab } })
  end
  call("buff_goto", { url = "https://site.test/a" })
  local after = call("buff_page", {})
  check(not after:find("tab opened since the last call", 1, true), "a failed start listing notes no startup tab: " .. after)
  mock.results.start, mock.results.new_tab = nil, nil
  local page = call("buff_page", {})
  local docs, name = page:match('%[e(%d+)%] link "Docs"'), page:match('%[e(%d+)%] textbox "Name"')
  local link = call("buff_act", { ref = "e" .. docs, action = "click", wait = { text = "Welcome" } })
  check(not link:find("wait condition was met", 1, true), "a link click with a met wait gets no met note: " .. link)
  local fill = call("buff_act", { ref = "e" .. name, action = "fill", value = "old", wait = { text = "Welcome" } })
  check(not fill:find("wait condition was met", 1, true), "a fill with a met wait gets no met note: " .. fill)
end)

it("gives the empty-page notes only when a wait can run and the settle wait succeeded", function()
  mock.rows = {}
  mock.features.wait = nil
  local bare = call("buff_page", {})
  check(not bare:find("shows nothing", 1, true), "a Buff without features.wait gets no empty-page note from buff_page: " .. bare)
  local opened = call("buff_goto", { url = "https://site.test/a" })
  check(not opened:find("shows nothing", 1, true), "a Buff without features.wait gets no empty-page note from buff_goto: " .. opened)
  local unsupported = call("buff_page", { wait = { settle = 500 } })
  check(not unsupported:find("shows nothing", 1, true), "an unsupported settle wait gets no empty-page note: " .. unsupported)
  mock.features.wait = true
  mock.results.wait = function(request) return failed(request, "timed out", "timeout") end
  local timed_out = call("buff_page", { wait = { settle = 500 } })
  mock.results.wait = nil
  check(timed_out:find("failed wait", 1, true) ~= nil and not timed_out:find("shows nothing", 1, true),
    "a settle wait that failed gets its own advice and no empty-page note: " .. timed_out)
end)

it("forgets a buff_act call for stall detection only when it changed the page", function()
  local forgotten = {}
  context.forget_call = function(name, input) forgotten[#forgotten + 1] = { name = name, input = input } end
  call("buff_page", {})
  local still = { ref = "e1", action = "click" }
  call("buff_act", still)
  check(#forgotten == 0, "a click that changed nothing stays a repeat")
  mock.results.activate = function(request)
    mock.rows[#mock.rows + 1] = { node = {}, role = "StaticText", name = "Page 2" }
    return record(request)
  end
  local paged = { ref = "e1", action = "click" }
  call("buff_act", paged)
  mock.results.activate = nil
  check(#forgotten == 1 and forgotten[1].name == "buff_act" and forgotten[1].input == paged,
    "a click that changed the page is forgotten so the same click next turn is not a repeat")
  call("buff_page", {})
  check(#forgotten == 1, "buff_page is never forgotten")
  mock.results.activate = function(request)
    add_late_tab("https://site.test/opened")
    return record(request)
  end
  local opened_page = { ref = "e1", action = "click", result = "page" }
  call("buff_act", opened_page)
  mock.results.activate = nil
  check(#forgotten == 2 and forgotten[2].input == opened_page, "a page-result click that opened a tab is forgotten")
  call("buff_act", { ref = "e1", action = "click", result = "none" })
  check(#forgotten == 2, "a none-result click that opened nothing stays a repeat")
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.tabs[1].url = "https://site.test/a?page=2"
    return record(request)
  end
  local routed = { ref = "e1", action = "click" }
  call("buff_act", routed)
  mock.results.activate = nil
  mock.tabs[1].url = "https://site.test/a"
  check(#forgotten == 3 and forgotten[3].input == routed, "a click that changed only the URL is forgotten")
  call("buff_page", {})
  local root_name = mock.rows[1].name
  mock.results.activate = function(request)
    mock.rows[1].name = "Site 2"
    return record(request)
  end
  call("buff_act", { ref = "e1", action = "click", wait = { settle = 1 } })
  mock.results.activate = nil
  mock.rows[1].name = root_name
  check(#forgotten == 4, "a click that changed only the title is forgotten")
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.tabs[1].url = "https://site.test/a?page=3"
    return record(request)
  end
  local routed_page = { ref = "e1", action = "click", result = "page" }
  call("buff_act", routed_page)
  mock.results.activate = nil
  mock.tabs[1].url = "https://site.test/a"
  check(#forgotten == 5 and forgotten[5].input == routed_page, "a page-result click that navigated this tab is forgotten")
  local ticking = 0
  mock.results.activate = function(request)
    ticking = ticking + 1
    mock.rows[#mock.rows] = { node = {}, role = "StaticText", name = "tick " .. ticking }
    return record(request)
  end
  for _ = 1, 25 do call("buff_act", { ref = "e1", action = "click", result = "diff" }) end
  mock.results.activate = nil
  check(#forgotten == 25, "one identical input is forgotten at most 20 times, so a self-changing page still stalls: " .. #forgotten)
  context.forget_call = nil
end)

it("tells the model to start the browser when a step fails because it stopped", function()
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.status = { state = "stopped" }
    return failed(request, "browser disconnected", "browser_disconnected")
  end
  local out = call("buff_act", { ref = "e1", action = "click" })
  mock.results.activate = nil
  check(out:find('"browser disconnected"; the browser stopped; call buff_goto to start it', 1, true) ~= nil,
    "a step failure on a stopped browser names buff_goto: " .. out)
end)

it("says the browser stopped when a call needs a tab after the browser died", function()
  call("buff_page", {})
  stop_browser(tab)
  local ok, err = pcall(call, "buff_page", {})
  check(not ok and tostring(err):find("the browser stopped, so its tabs are gone; call buff_goto to start it", 1, true) ~= nil,
    "a call after the browser died names buff_goto: " .. tostring(err))
end)

it("forgets a default-diff click that opened a tab", function()
  local forgotten = {}
  context.forget_call = function(_, input) forgotten[#forgotten + 1] = input end
  call("buff_page", {})
  mock.results.activate = function(request) add_late_tab("https://site.test/opened"); return record(request) end
  local input = { ref = "e1", action = "click" }
  local out = call("buff_act", input)
  mock.results.activate = nil
  context.forget_call = nil
  check(#forgotten == 1 and forgotten[1] == input, "a tab-opening click is forgotten: " .. out)
end)

it("forgets a none-result click that opened a tab", function()
  local forgotten = {}
  context.forget_call = function(_, input) forgotten[#forgotten + 1] = input end
  call("buff_page", {})
  mock.results.activate = function(request) add_late_tab("https://site.test/opened"); return record(request) end
  local input = { ref = "e1", action = "click", result = "none" }
  local out = call("buff_act", input)
  mock.results.activate = nil
  context.forget_call = nil
  check(#forgotten == 1 and forgotten[1] == input, "a none-result tab-opening click is forgotten: " .. out)
end)

it("forgets a click that navigated another listed tab", function()
  local forgotten = {}
  context.forget_call = function(_, input) forgotten[#forgotten + 1] = input end
  call("buff_page", {})
  mock.tabs[2] = { tab = other_tab, url = "https://site.test/chat", title = "Chat" }
  call("buff_page", {})
  mock.results.activate = function(request) mock.tabs[2].url = "https://site.test/next"; return record(request) end
  local input = { ref = "e1", action = "click" }
  local out = call("buff_act", input)
  mock.results.activate = nil
  context.forget_call = nil
  check(out:find("navigated to", 1, true) ~= nil and #forgotten == 1 and forgotten[1] == input,
    "a click that navigated another tab is forgotten: " .. out)
end)

it("forgets a click that loaded a new document with the same rows", function()
  local forgotten = {}
  context.forget_call = function(_, input) forgotten[#forgotten + 1] = input end
  call("buff_page", {})
  mock.results.activate = function(request) mock.document = "doc2"; return record(request) end
  local input = { ref = "e1", action = "click" }
  local out = call("buff_act", input)
  mock.results.activate = nil
  context.forget_call = nil
  check(#forgotten == 1 and forgotten[1] == input, "a new-document click is forgotten: " .. out)
end)

it("does not say the browser stopped for a step failure while it is stopping", function()
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.status = { state = "stopping" }
    return failed(request, "browser disconnected", "browser_disconnected")
  end
  local out = call("buff_act", { ref = "e1", action = "click" })
  mock.results.activate = nil
  check(not out:find("the browser stopped", 1, true), "a stopping browser gets no stopped advice: " .. out)
end)

it("searches read text with find, context, regex and a byte budget", function()
  local article = "Intro line\nThe Price is 5\nmiddle\nprice again\nlast line"
  serve_text(function() return article end)
  local found = lines(call("buff_read", { find = "PRICE" }))
  check(found[1]:find(" bytes=1-54/54 matches=2", 1, true) ~= nil, "the header counts matches: " .. found[1])
  check(found[2] == '@12 "The Price is 5"' and found[3] == "-- 1 skipped" and found[4] == '@34 "price again"'
    and found[5] == nil,
    "matching lines print with their byte offsets, case-insensitive: " .. table.concat(found, "|"))
  local near = lines(call("buff_read", { find = "price again", context = 1 }))
  check(near[2] == '  @27 "middle"' and near[3] == '@34 "price again"' and near[4] == '  @46 "last line"' and near[5] == nil,
    "context prints the lines around a match: " .. table.concat(near, "|"))
  local overlap = lines(call("buff_read", { find = "price", context = 1 }))
  check(#overlap == 6 and overlap[2] == '  @1 "Intro line"' and overlap[3] == '@12 "The Price is 5"' and overlap[5] == '@34 "price again"'
    and overlap[6] == '  @46 "last line"',
    "overlapping context prints each line once: " .. table.concat(overlap, "|"))
  local later = lines(call("buff_read", { find = "price", offset = 20 }))
  check(later[1]:find("matches=1", 1, true) ~= nil and later[2] == '@34 "price again"',
    "offset starts the search: " .. table.concat(later, "|"))
  local none = lines(call("buff_read", { find = "absent" }))
  check(none[1]:find("matches=0", 1, true) ~= nil
    and none[2] == "no line matches find; text outside main needs scope=body",
    "no match: " .. table.concat(none, "|"))
  local sensitive = lines(call("buff_read", { find = [[\Cprice]], regex = true }))
  check(sensitive[2] == '@34 "price again"' and sensitive[3] == nil, "\\C makes a regex case-sensitive: " .. table.concat(sensitive, "|"))
  local insensitive = lines(call("buff_read", { find = [[\<PRICE\>]], regex = true }))
  check(insensitive[2] == '@12 "The Price is 5"'
    and insensitive[3] == "-- 1 skipped" and insensitive[4] == '@34 "price again"', "a regex is case-insensitive: "
    .. table.concat(insensitive, "|"))
  for _, extra in ipairs({ { regex = true }, { context = 1 } }) do
    local refused, message = pcall(call, "buff_read", extra)
    check(not refused and tostring(message):find("regex and context need find", 1, true) ~= nil, "needs find: " .. tostring(message))
  end
  local budget = lines(call("buff_read", { find = "price", limit = 20 }))
  check(budget[2] == '@12 "The Price is 5"'
    and budget[3] == resume_line(34),
    "a match past the byte budget resumes there: " .. table.concat(budget, "|"))
  local first_only = lines(call("buff_read", { find = "price", limit = 1 }))
  check(first_only[2] == '@12 "The Price is 5"', "the first match prints even past the budget: " .. table.concat(first_only, "|"))
  local resumed = lines(call("buff_read", { find = "price", context = 1, limit = 50 }))
  check(resumed[5] == resume_line(34),
    "a resume starts at the first line the cut block did not print: " .. table.concat(resumed, "|"))
  article = "First para\n\nSecond has the fact\n\n   \nThird para"
  local paragraphs = lines(call("buff_read", { find = "fact", context = 1 }))
  check(paragraphs[2] == '  @1 "First para"' and paragraphs[3] == '@13 "Second has the fact"'
    and paragraphs[4] == '  @38 "Third para"' and paragraphs[5] == nil,
    "context skips blank lines without a mark: " .. table.concat(paragraphs, "|"))
  article = "intro\n\nhit"
  local first = lines(call("buff_read", { find = "hit" }))
  check(first[2] == '@8 "hit"' and first[3] == nil, "no separator precedes the first printed line: " .. table.concat(first, "|"))
end)

it("cuts a long matching line around the match and keeps the source truncation flag", function()
  local long = string.rep("x", 400) .. "needle" .. string.rep("y", 400)
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = long, truncated = true } })
  end
  local out = lines(call("buff_read", { find = "needle" }))
  check(out[1]:find("truncated_at_source", 1, true) ~= nil, "the header keeps truncated_at_source: " .. out[1])
  check(out[2]:find('^@321 "\226\128\166x+needley+') ~= nil and #out[2] < 280,
    "a long line is cut to a window around the match: " .. out[2])
  local window = call("buff_read", { find = "needle", regex = true })
  check(lines(window)[2]:find('^@321 "') ~= nil, "a regex match is windowed the same way: " .. lines(window)[2])
end)

it("points a missed buff_page find at buff_read find when Buff reads text", function()
  local missed = call("buff_page", { find = "absent" })
  local hint = PAGE_MISS
  check(missed:find(hint, 1, true) ~= nil,
    "a missed find names buff_read find: " .. missed)
  mock.features.read_text = nil
  local plain = call("buff_page", { find = "absent" })
  check(plain:find("no line matches find or interactive", 1, true) ~= nil and not plain:find("buff_read", 1, true),
    "without read_text the hint is left out: " .. plain)
  local filtered = call("buff_page", { interactive = true, find = "absent" })
  check(not filtered:find("buff_read", 1, true), "still no hint without read_text: " .. filtered)
end)

it("marks adjacent matches, resumes at unprinted context, and marks only mid-line windows", function()
  local text = "a hit\nb hit"
  serve_text(function() return text end)
  local adjacent = lines(call("buff_read", { find = "hit", context = 1, limit = 22 }))
  check(adjacent[2] == '@1 "a hit"' and adjacent[3] == '@7 "b hit"' and adjacent[4] == nil,
    "a match inside another match's context prints once, as a match, with no resume: " .. table.concat(adjacent, "|"))
  text = "x1 hit\ny2\nz3\nw4 hit"
  local cut = lines(call("buff_read", { find = "hit", context = 1, limit = 10 }))
  check(cut[4] == resume_line(11),
    "a resume starts at the cut block's unprinted context line: " .. table.concat(cut, "|"))
  text = "needle" .. string.rep("y", 400)
  local early = lines(call("buff_read", { find = "needle" }))
  check(early[2]:find('^@1 "needley') ~= nil, "a window at the line start has no leading mark: " .. early[2])
end)

it("gives every match its context, bounds search output by the result cap, and windows multibyte lines", function()
  local text = "A before\nM1 hit\nM2 hit\nB after"
  serve_text(function() return text end)
  local chained = lines(call("buff_read", { find = "hit", context = 1 }))
  check(chained[2] == '  @1 "A before"' and chained[3] == '@10 "M1 hit"' and chained[4] == '@17 "M2 hit"'
    and chained[5] == '  @24 "B after"',
    "a match printed inside earlier context still gets its own context: " .. table.concat(chained, "|"))
  text = "one hit\ntwo hit\nthree hit\nfour hit"
  local three = lines(call("buff_read", { find = "hit", limit = 26 }))
  check(three[1]:find("matches=4", 1, true) ~= nil and three[2] == '@1 "one hit"' and three[3] == '@9 "two hit"'
    and three[4] == resume_line(17),
    "the budget covers the whole output and the header counts every match: " .. table.concat(three, "|"))
  local exact = lines(call("buff_read", { find = "hit", limit = 41 }))
  check(exact[4] == resume_line(17),
    "each printed line costs its bytes plus a newline: " .. table.concat(exact, "|"))
  local fits = lines(call("buff_read", { find = "hit", limit = 42 }))
  check(fits[4] == '@17 "three hit"', "a block that exactly fills the budget prints: " .. table.concat(fits, "|"))
  text = string.rep("a", 30) .. " hit\n" .. string.rep("b", 30) .. " hit\nc hit"
  local resumed = lines(call("buff_read", { find = "hit", limit = 40 }))
  check(resumed[3] == resume_line(36) and resumed[4] == nil,
    "after the cut no later match prints: " .. table.concat(resumed, "|"))
  local later = lines(call("buff_read", { find = "hit", offset = 36 }))
  check(later[1]:find(" bytes=36-75/75 matches=2", 1, true) ~= nil, "the header names the search start: " .. later[1])
  package.loaded.straps.config = vim.tbl_extend("force", package.loaded.straps.config or {}, { max_tool_result_bytes = 1500 })
  text = string.rep("a hit line\n", 400)
  local capped = call("buff_read", { find = "hit", limit = 60000 })
  package.loaded.straps.config.max_tool_result_bytes = nil
  check(#capped <= 1500 and capped:find("\nnext: buff_read offset=", 1, true) ~= nil,
    "search output stays under the result cap: " .. #capped)
  text = string.rep("\226\130\172", 150) .. "needle"
  local euro = lines(call("buff_read", { find = "needle" }))
  check(euro[2]:find('^@370 "\226\128\166\226\130\172') ~= nil, "a window starts on a whole character: " .. euro[2])
  text = string.rep("c", 300) .. "\nneedle"
  local long_context = lines(call("buff_read", { find = "needle", context = 1 }))
  check(long_context[2]:find('^  @1 "c+') ~= nil and #long_context[2] < 260,
    "a long context line is cut from its start: " .. long_context[2])
  text = string.rep("x", 200) .. "needle" .. string.rep("y", 34)
  local whole = lines(call("buff_read", { find = "needle" }))
  check(whole[2] == '@1 "' .. text .. '"', "a 240-byte line prints whole: " .. whole[2])
  local ok, err = pcall(call, "buff_read", { find = [[\v(]], regex = true })
  check(not ok and tostring(err):find("find is not a valid Vim regex: E54: Unmatched (", 1, true) ~= nil,
    "regex error text: " .. tostring(err))
end)

it("runs regex search on long lines with the automaton engine and handles CR and partial lines", function()
  local text = string.rep("a", 200000) .. "\nend"
  serve_text(function() return text end)
  local started = vim.uv.hrtime()
  local nested = lines(call("buff_read", { find = [[\v(a+)+c]], regex = true }))
  local elapsed = (vim.uv.hrtime() - started) / 1e6
  check(nested[2]:find("^no line matches find") ~= nil and elapsed < 5000,
    "a nested quantifier on a 200000-byte line returns: " .. elapsed .. " ms")
  local ok, err = pcall(call, "buff_read", { find = [[\v(a)\1]], regex = true })
  check(not ok and tostring(err):find("find cannot use back-references", 1, true) ~= nil, "back-references are refused: " .. tostring(err))
  local zref, zerr = pcall(call, "buff_read", { find = [[\z1]], regex = true })
  check(not zref and tostring(zerr):find("find cannot use back-references", 1, true) ~= nil,
    "\\z back-references are refused: " .. tostring(zerr))
  text = "alpha\r\nbeta needle\r\ngamma"
  local crlf = lines(call("buff_read", { find = "needle$", regex = true }))
  check(crlf[2] == '@8 "beta needle"', "a CR line end is stripped for matching and printing: " .. table.concat(crlf, "|"))
  local partial = lines(call("buff_read", { find = "needle", offset = 10 }))
  check(partial[2] == '@10 "\226\128\166ta needle"', "a line started mid-way is marked: " .. table.concat(partial, "|"))
  local fresh = lines(call("buff_read", { find = "needle", offset = 8 }))
  check(fresh[2] == '@8 "beta needle"', "a search from a line start is unmarked: " .. table.concat(fresh, "|"))
  text = string.rep("q", 300) .. "needle" .. string.rep("q", 300)
  call("buff_read", { find = "needle" })
  local window = lines(call("buff_read", { find = "needle", offset = 2 }))
  check(window[2]:find('^@221 "\226\128\166q+needle') ~= nil, "a partial long line keeps one leading mark: " .. window[2])
  text = "x" .. "needle" .. string.rep("q", 300)
  call("buff_read", { find = "needle" })
  local head = lines(call("buff_read", { find = "needle", offset = 2 }))
  check(head[2]:find('^@2 "\226\128\166needleq+') ~= nil, "a partial long line windowed at its start is marked: " .. head[2])
end)

it("treats literal find as plain text, honours regex=false, reads empty text, and hints in diffs", function()
  local text = "cost 5x00 here\n(note one\npath C:\\1dir"
  serve_text(function() return text end)
  local dotted = lines(call("buff_read", { find = "5.00" }))
  check(dotted[1]:find("matches=0", 1, true) ~= nil, "a literal find does not treat . as a pattern: " .. table.concat(dotted, "|"))
  local paren = lines(call("buff_read", { find = "(note" }))
  check(paren[2] == '@16 "(note one"', "a literal find with ( matches plainly: " .. table.concat(paren, "|"))
  local plain = lines(call("buff_read", { find = "cost.5", regex = false }))
  check(plain[1]:find("matches=0", 1, true) ~= nil, "regex=false keeps find literal: " .. table.concat(plain, "|"))
  local escaped = lines(call("buff_read", { find = [[C:\\1]], regex = true }))
  check(escaped[2] == '@26 "path C:\\\\1dir"',
    "an escaped backslash before a digit is not a back-reference: " .. table.concat(escaped, "|"))
  text = ""
  local empty = lines(call("buff_read", {}))
  check(empty[1]:find(" bytes=0-0/0", 1, true) ~= nil and empty[2] == '""', "an empty text reads as empty: " .. table.concat(empty, "|"))
  call("buff_page", {})
  mock.results.activate = function(request)
    mock.rows[#mock.rows + 1] = { node = {}, role = "StaticText", name = "Changed" }
    return record(request)
  end
  local diffed = call("buff_act", { ref = "e1", action = "click", find = "absent" })
  mock.results.activate = nil
  check(has_line(diffed, PAGE_MISS),
    "a diff with no matching line hints buff_read find: " .. diffed)
end)

it("refuses counted repetition, matches past NUL, keeps trailing context across pages, and stops slow searches", function()
  local text = "zero\0hidden needle\nm1 hit\nm2 hit\nafter\ngap1\ngap2\nm3 hit"
  serve_text(function() return text end)
  for _, pattern in ipairs({ [[a\{2,5}]], [[\va{2}]], [[\v.{0,80}price]] }) do
    local ok, err = pcall(call, "buff_read", { find = pattern, regex = true })
    check(not ok and tostring(err):find("find cannot use counted repetition", 1, true) ~= nil, pattern .. " is refused: " .. tostring(err))
  end
  local lazy = lines(call("buff_read", { find = [[m\{-}1]], regex = true }))
  check(lazy[2] == '@20 "m1 hit"', "\\{- } stays allowed: " .. table.concat(lazy, "|"))
  local nul = lines(call("buff_read", { find = "needle", regex = true }))
  check(nul[1]:find("matches=1", 1, true) ~= nil and nul[2]:find('^@1 "zero') ~= nil,
    "a regex matches past a NUL byte: " .. table.concat(nul, "|"))
  local page = lines(call("buff_read", { find = "hit", context = 1, limit = 30 }))
  local resume = tonumber(page[#page]:match("^next: buff_read offset=(%d+)"))
  check(resume == 27, "a cut match whose line already printed resumes at that match: " .. table.concat(page, "|"))
  local rest = call("buff_read", { find = "hit", context = 1, offset = resume })
  check(rest:find('  @34 "after"', 1, true) ~= nil, "the trailing context of the cut match prints on the next page: " .. rest)
  local slow = lines(with_clock(1e9, function() return call("buff_read", { find = "hit" }) end))
  check(slow[1]:find("matches=>=1", 1, true) ~= nil and slow[2] == '@20 "m1 hit"' and slow[3] == resume_line(27)
    and slow[4] == "note: the search stopped after 2 s at byte 27; continue from next, or narrow find" and slow[5] == nil,
    "a search past the deadline stops and names the byte to continue from: " .. table.concat(slow, "|"))
end)

it("shows up to three windows for repeated matches in one long line and points at the rest", function()
  local text = string.rep("x", 300) .. "warranty one" .. string.rep("y", 300) .. "warranty two" .. string.rep("z", 300)
    .. "warranty three" .. string.rep("w", 300) .. "warranty four" .. string.rep("v", 300)
  serve_text(function() return text end)
  local out = lines(call("buff_read", { find = "warranty" }))
  check(out[1]:find("matches=1", 1, true) ~= nil, "matches counts matching lines: " .. out[1])
  check(out[2] == '@221 "\226\128\166' .. text:sub(221, 460) .. '\226\128\166"',
    "the first window is 240 bytes from 80 before the match: " .. out[2])
  check(out[3]:find('^@533 "\226\128\166y+warranty two') ~= nil, "a later match gets its own window: " .. out[3])
  check(out[4]:find('^@845 "\226\128\166z+warranty three') ~= nil, "a third match gets a third window: " .. out[4])
  check(out[5] == "  more matches in this line: buff_read offset=1239 with the same find" and out[6] == nil,
    "a fourth match is named by its byte: " .. table.concat(out, "|"))
  text = string.rep("x", 300) .. "warranty one" .. string.rep("y", 188) .. "warranty two" .. string.rep("z", 300)
  local close = lines(call("buff_read", { find = "warranty" }))
  check(close[3]:find('^@461 "\226\128\166y+warranty two') ~= nil, "a later window starts where the previous one ended: " .. close[3])
  text = string.rep("q", 100) .. "warranty a warranty b" .. string.rep("q", 300)
  local near = lines(call("buff_read", { find = "warranty" }))
  check(near[2]:find('^@21 "\226\128\166q+warranty a warranty bq+') ~= nil and near[3] == nil,
    "matches inside one window print once: " .. table.concat(near, "|"))
end)

it("matches no-break spaces, curly quotes and NUL with a literal find, and refuses editor-state regex atoms", function()
  local text = "lasts 5\194\160years\nDon\226\128\153t stop\nsay \226\128\156hi\226\128\157 now\nzero\0hidden"
  serve_text(function() return text end)
  check(lines(call("buff_read", { find = "5 years" }))[2] == '@1 "lasts 5\194\160years"', "a space matches a no-break space")
  check(lines(call("buff_read", { find = "don't" }))[2] == '@16 "Don\226\128\153t stop"', "a straight apostrophe matches a curly one")
  check(lines(call("buff_read", { find = 'say "hi"' }))[2] == '@29 "say \226\128\156hi\226\128\157 now"',
    "straight quotes match curly ones")
  check(lines(call("buff_read", { find = "5\194\160years" }))[2] == '@1 "lasts 5\194\160years"', "a no-break space in find still matches")
  local nul = lines(call("buff_read", { find = "o\0h" }))
  check(nul[2] == '@46 "zero\\u0000hidden"', "a literal find matches a NUL byte: " .. table.concat(nul, "|"))
  text = "lasts 5 years\nDon't stop\nsay \"hi\" now"
  check(lines(call("buff_read", { find = "5\194\160years" }))[2] == '@1 "lasts 5 years"', "a no-break space in find matches a space")
  check(lines(call("buff_read", { find = "Don\226\128\153t" }))[2] == '@15 "Don\'t stop"',
    "a curly apostrophe in find matches a straight one")
  check(lines(call("buff_read", { find = "\226\128\156hi\226\128\157" }))[2] == '@26 "say \\"hi\\" now"',
    "curly double quotes in find match straight ones")
  text = "lasts 5\194\160years"
  local raw = lines(call("buff_read", { find = "5 years", regex = true }))
  check(raw[1]:find("matches=0", 1, true) ~= nil, "a regex matches the raw text: " .. table.concat(raw, "|"))
  for _, pattern in ipairs({ "a~", [[\%Vx]], [[\%23l]], [[\%>5cx]], [[\%'ax]],
    [[\%<'ax]], [[\%#x]], [[\v%23l]], [[\%.l]], [[\%<.lx]], [[\%.c]], [[\%.vx]] }) do
    local ok, err = pcall(call, "buff_read", { find = pattern, regex = true })
    check(not ok and tostring(err):find("which read editor state", 1, true) ~= nil, pattern .. " is refused: " .. tostring(err))
  end
  local ok, err = pcall(call, "buff_read", { find = "a\0b", regex = true })
  check(not ok and tostring(err):find("find cannot contain NUL when regex=true", 1, true) ~= nil, "NUL in a regex: " .. tostring(err))
  text = "m1 hit"
  check(lines(call("buff_read", { find = [[\vm.{-}1]], regex = true }))[2] == '@1 "m1 hit"', "{-} after \\v stays allowed")
end)

it("searches long lines with full line context, refuses many quantifiers, and skips a line the deadline cannot finish", function()
  local text = string.rep("a", 5000) .. " price " .. string.rep("b", 5000)
  serve_text(function() return text end)
  for _, pattern in ipairs({ "^price", "a$", "^b", [[price\ze\s*$]], [[price\(\s*$\)\@=]] }) do
    local out = lines(call("buff_read", { find = pattern, regex = true }))
    check(out[1]:find("matches=0", 1, true) ~= nil, pattern .. " sees the whole line: " .. out[1])
  end
  check(lines(call("buff_read", { find = [[\(a\{-}a \)\@<=price]], regex = true }))[1]:find("matches=1", 1, true) ~= nil,
    "a lookbehind sees the whole line")
  check(lines(call("buff_read", { find = "b$", regex = true }))[2]:find('^@9927 "') ~= nil, "$ matches at the real line end")
  text = "id: " .. string.rep("t", 3000) .. " end"
  local greedy = lines(call("buff_read", { find = [[id: \S\+]], regex = true }))
  check(greedy[2]:find('^@1 "id: t+') ~= nil, "a greedy match over 3000 bytes starts at its real byte: " .. greedy[2])
  text = string.rep("a", 5000)
  check(lines(call("buff_read", { find = [[\w\+]], regex = true }))[2]:find('^@1 "a+') ~= nil, "\\w\\+ starts at byte 1")
  local ok, err = pcall(call, "buff_read", { find = string.rep(".*", 9) .. "x", regex = true })
  check(not ok and tostring(err):find("find can use at most 8 of", 1, true) ~= nil, "a ninth quantifier is refused: " .. tostring(err))
  local eight = lines(call("buff_read", { find = string.rep(".*", 8) .. "x", regex = true }))
  check(eight[1]:find("matches=0", 1, true) ~= nil, "eight quantifiers are allowed: " .. eight[1])
  local real_search = vim.fn.searchpos
  vim.fn.searchpos = function() error("Vim(call):E363: Pattern uses more memory than 'maxmempattern'") end
  local search_ok, search_error = pcall(call, "buff_read", { find = "hit" })
  vim.fn.searchpos = real_search
  check(not search_ok and tostring(search_error) == "straps-buff: the search failed: E363: Pattern uses more memory than 'maxmempattern'",
    "an error inside the search is reported: " .. tostring(search_error))
  text = "intro\nhit x\n" .. string.rep("a", 262144) .. "\nlast hit"
  local slow_find = [[\%(.*\%(.*\%(.*Z\)\@=\)\@=\)\@=\|hit]]
  local started = vim.uv.hrtime()
  local slow = lines(call("buff_read", { find = slow_find, regex = true, context = 2 }))
  local elapsed = (vim.uv.hrtime() - started) / 1e6
  check(elapsed < 5000 and slow[1]:find("matches=>=1", 1, true) ~= nil and slow[3] == '@7 "hit x"' and slow[5] == resume_line(262158)
    and slow[6] == cut_note(13, 13),
    "a nested lookahead on one 262144-byte line stops at the deadline and next skips that line: " .. elapsed .. " ms "
    .. table.concat(slow, "|"))
  local after = lines(call("buff_read", { find = slow_find, regex = true, offset = 262158 }))
  check(after[2] == '@262158 "last hit"', "the next page searches the following line: " .. table.concat(after, "|"))
end)

it("prints one continuation when the budget and the deadline both cut, and keeps trailing context and partial lines", function()
  local text = "hit a\nhit b\nhit c"
  serve_text(function() return text end)
  local both = lines(with_clock(1e9, function() return call("buff_read", { find = "hit", limit = 1 }) end))
  check(both[2] == '@1 "hit a"' and both[3] == resume_line(7)
    and both[4] == "note: the search stopped after 2 s at byte 13; continue from next, or narrow find" and both[5] == nil,
    "one next line, at the budget cut: " .. table.concat(both, "|"))
  text = "aaa\nbbb\nccc\nhit"
  local none = lines(with_clock(1e9, function() return call("buff_read", { find = "hit" }) end))
  check(none[1]:find("matches=>=0", 1, true) ~= nil and none[2] == resume_line(9)
    and none[3]:find("^note: the search stopped after") ~= nil,
    "a stop before any match does not claim no line matches: " .. table.concat(none, "|"))
  text = "c1\nm hit\nt1\nt2\nt3\nz hit"
  local trailing = lines(with_clock(5e8, function() return call("buff_read", { find = "hit", context = 3 }) end))
  local stop_byte = tonumber(trailing[#trailing]:match("^note: the search stopped after 2 s at byte (%d+);"))
  local beyond = false
  for _, printed in ipairs(trailing) do
    local at = tonumber(printed:match("^ *@(%d+)"))
    if at and stop_byte and at >= stop_byte then beyond = true end
  end
  check(not beyond and trailing[#trailing - 1] == resume_line(4) and stop_byte,
    "a stop that cuts a match's trailing context resumes at that match: " .. table.concat(trailing, "|"))
  text = string.rep("a", 10000) .. "hit"
  call("buff_read", { find = "hit" })
  local rest = lines(call("buff_read", { find = "hit", offset = 3584 }))
  check(rest[2]:find('^@9921 "\226\128\166a+hit"$') ~= nil,
    "a search from a mid-line offset finds the rest of the line: " .. table.concat(rest, "|"))
end)

it("carries scope into continuations, refuses stale resumes, marks mid-word offsets, and strips every trailing CR", function()
  local text = "hello world\nhit one\nhit two"
  serve_text(function() return text end)
  check(lines(call("buff_read", { find = "absent", scope = "body" }))[2] == "no line matches find", "no scope hint when scope is passed")
  local scoped = lines(call("buff_read", { find = "hit", limit = 1, scope = "body" }))
  check(scoped[3] == resume_line(21, " scope=body"), "a search continuation names scope: " .. table.concat(scoped, "|"))
  check(lines(call("buff_read", { offset = 21, find = "hit", scope = "body" }))[2] == '@21 "hit two"', "the scoped resume works")
  local plain = lines(call("buff_read", { limit = 3, scope = "body" }))
  check(plain[3] == "next: buff_read offset=4 scope=body", "a paging continuation names scope: " .. table.concat(plain, "|"))
  local first = lines(call("buff_read", { limit = 3 }))
  check(first[3] == "next: buff_read offset=4", "the default scope is not named: " .. table.concat(first, "|"))
  check(lines(call("buff_read", { offset = 4, limit = 3 }))[2] == '"\226\128\166lo "', "a mid-word offset is marked")
  check(lines(call("buff_read", { offset = 7, limit = 5 }))[2] == '"world"', "an offset after a space is unmarked")
  mock.cancelled = true
  local cancelled = call("buff_read", { offset = 4 })
  mock.cancelled = nil
  check(cancelled == 'failed read: "cancelled"', "a cancelled resume does no work: " .. cancelled)
  local token = first[1]:match("tab=(%S+)")
  local saved = mock.tabs
  mock.tabs = {}
  local ok, err = pcall(call, "buff_read", { tab = token, offset = 4 })
  mock.tabs = saved
  check(not ok and tostring(err):find("the tab closed", 1, true) ~= nil, "a resume on a closed tab is refused: " .. tostring(err))
  text = "end\r\r\nlast"
  check(lines(call("buff_read", { find = "end$", regex = true }))[2] == '@1 "end"', "every trailing CR is stripped")
  text = "x A\\CB y"
  check(lines(call("buff_read", { find = [[a\\Cb]], regex = true }))[2] == '@1 "x A\\\\CB y"', "an escaped \\C stays case-insensitive")
  text = "a\\d here\nnumber 7"
  check(lines(call("buff_read", { find = [[\d]] }))[2] == '@1 "a\\\\d here"', "a literal find matches a backslash as text")
  local hinted = lines(call("buff_read", { find = [[say \"hi\"]] }))
  check(hinted[2] == 'no line matches find; find matches the raw text of one line: type a printed \\" as ", \\\\ as \\, \\t as a tab '
    .. "and \\uXXXX or \\u{X} as that character, and search one line's text instead of \\n (context=1 shows the next line); "
    .. "text outside main needs scope=body",
    "a find holding a printed escape gets the raw-text hint: " .. table.concat(hinted, "|"))
  text = "alpha beta\nhit here"
  call("buff_read", {})
  local partial = lines(call("buff_read", { find = "hit", context = 1, offset = 3 }))
  check(partial[2] == '  @3 "\226\128\166pha beta"', "a context line started mid-way is marked: " .. table.concat(partial, "|"))
  check(not lines(call("buff_read", { find = "hit" }))[1]:find("truncated_at_source", 1, true), "untruncated text has no flag")
  text = "h1\nhit a\nfill\nfill2\nhit b\n\nhit c"
  local apart = lines(call("buff_read", { find = "hit" }))
  check(apart[2] == '@4 "hit a"' and apart[3] == "-- 2 skipped" and apart[4] == '@21 "hit b"' and apart[5] == '@28 "hit c"'
    and apart[6] == nil, "skipped nonblank lines are counted and a blank gap is unmarked: " .. table.concat(apart, "|"))
  text = "hit a\nnext b\nc d\ne f"
  local guarded = lines(with_clock(1e9, function() return call("buff_read", { find = "hit", context = 2 }) end))
  check(guarded[#guarded - 1] == resume_line(14), "a stop never resumes at the call's own offset: " .. table.concat(guarded, "|"))
  text = string.rep("x", 100) .. "\195\169b" .. string.rep("y", 156) .. "\195\169b" .. string.rep("z", 300)
  local multibyte = lines(call("buff_read", { find = "\195\169b" }))
  check(multibyte[2]:find('^@21 "') ~= nil and multibyte[3]:find('^@260 "') ~= nil,
    "a window cut inside a character still lets the next match start a window there: " .. table.concat(multibyte, "|"))
  local main, body = "main hit one\nmain hit two", "body hit one\nbody hit two"
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = request.scope == "body" and body or main } })
  end
  call("buff_read", { find = "hit", scope = "body", limit = 1 })
  check(lines(call("buff_read", { find = "hit", scope = "body", offset = 14 }))[2] == '@14 "body hit two"',
    "a scoped resume reads the body text")
  local unscoped_ok, unscoped = pcall(call, "buff_read", { find = "hit", offset = 14 })
  check(not unscoped_ok and tostring(unscoped):find("retained text expired, is for another tab", 1, true) ~= nil,
    "a resume without scope does not use the body text: " .. tostring(unscoped))
end)

it("handles line ends, line breaks and dense matches on long lines", function()
  local text = string.rep("w", 300) .. "\nnext line"
  serve_text(function() return text end)
  local ends = lines(call("buff_read", { find = "$", regex = true }))
  check(ends[1]:find("matches=2", 1, true) ~= nil and ends[2] == '@221 "\226\128\166' .. string.rep("w", 80) .. '"'
    and ends[3] == '@302 "next line"', "a match at the end of a long line prints its window: " .. table.concat(ends, "|"))
  local crossed = lines(call("buff_read", { find = [[\n\zs]], regex = true }))
  check(crossed[1]:find("matches=2", 1, true) ~= nil and crossed[3] == '@302 "next line"',
    "a match after a line break stays on its own line: " .. table.concat(crossed, "|"))
  check(lines(call("buff_read", { find = [[w\_snext]], regex = true }))[1]:find("matches=0", 1, true) ~= nil,
    "a regex does not match across lines")
  text = string.rep("x", 300) .. "Q"
  local last_byte = lines(call("buff_read", { find = "q" }))
  check(last_byte[2] == '@221 "\226\128\166' .. string.rep("x", 80) .. 'Q"',
    "a match on the last byte of a long line prints: " .. table.concat(last_byte, "|"))
  text = string.rep("x", 300) .. "hit" .. string.rep("y", 140) .. "hit" .. string.rep("z", 300)
  local tail = lines(call("buff_read", { find = "hit" }))
  check(tail[2]:find("^@221 ") ~= nil and tail[3]:find('^@421 "\226\128\166' .. string.rep("y", 23) .. "hit") ~= nil,
    "a match in the last 40 bytes of a window opens a window from 40 bytes before the shown end: " .. table.concat(tail, "|"))
  text = string.rep(string.rep("a", 241) .. "\n", 1000)
  local dense = lines(call("buff_read", { find = "a" }))
  check(dense[1]:find("matches=1000$") ~= nil, "dense matches do not exhaust the deadline: " .. dense[1])
  for _, find in ipairs({ "a\nb", "a\rb" }) do
    local refused, message = pcall(call, "buff_read", { find = find })
    check(not refused
      and message == "straps-buff: find matches within one line and cannot contain a line break; "
        .. "search for the text of one line (context=1 shows the next line)",
      "a line break in find is refused: " .. tostring(message))
  end
end)

it("stops before a line started with under 1 s left, skips one that had more, and words the note by what next does", function()
  local text = "hit a\nslow\nhit b"
  serve_text(function() return text end)
  local function slow_read(step)
    local function read() return call("buff_read", { find = "hit" }) end
    return lines(with_slow_search(slow_line, 1e6, function() return with_clock(step, read) end))
  end
  local late, early = slow_read(7e8), slow_read(1e8)
  check(late[2] == '@1 "hit a"' and late[3] == resume_line(7)
    and late[4] == "note: the search stopped after 2 s at byte 7; continue from next, or narrow find",
    "a line started with under half the deadline left stops the search before it: " .. table.concat(late, "|"))
  check(early[2] == '@1 "hit a"' and early[3] == resume_line(12) and early[4] == cut_note(7, 7),
    "a line that had at least half the deadline is skipped: " .. table.concat(early, "|"))
  text = "hit " .. string.rep("a", 262144)
  local last = lines(call("buff_read", { find = CUT_LINE_FIND, regex = true }))
  check(last[3] == cut_note(1, 202, "narrow find") and last[4] == nil,
    "a cut last line prints no next and does not promise one: " .. table.concat(last, "|"))
end)

it("refuses every quantifier past the cap, hints every printed escape, and matches a space to a tab", function()
  local text = "a\tb\nx y"
  serve_text(function() return text end)
  for _, quantifier in ipairs({ "a\\{-}", "a\\+", "a\\=", "a\\?", "\\%[ab]" }) do
    local refused, message = pcall(call, "buff_read", { find = string.rep(quantifier, 9), regex = true })
    check(not refused and tostring(message):find("find can use at most 8 of", 1, true) ~= nil,
      "nine of " .. quantifier .. " are refused: " .. tostring(message))
  end
  for _, find in ipairs({ [[x\\y]], [[x\ty]], [[x\ny]], [[x\u00a0y]] }) do
    check(lines(call("buff_read", { find = find, scope = "body" }))[2]:find("find matches the raw text of one line", 1, true) ~= nil,
      "a literal find holding " .. find .. " gets the raw-text hint")
  end
  check(lines(call("buff_read", { find = [[x\"y]], regex = true, scope = "body" }))[2] == "no line matches find",
    "a regex find gets no raw-text hint")
  check(lines(call("buff_read", { find = "a b" }))[2] == '@1 "a\\tb"', "a space in a literal find matches a tab")
end)

it("creates one unlisted buffer without autocommands, keeps no text or undo, and reads regex as magic under nomagic", function()
  local text = "price again"
  serve_text(function() return text end)
  vim.cmd("bwipeout! " .. searched_buffer())
  local listed_count = #vim.fn.getbufinfo({ buflisted = 1 })
  local buffers, fired, magic, verbose = #vim.api.nvim_list_bufs(), 0, vim.o.magic, vim.o.verbose
  vim.o.magic, vim.o.verbose = false, 2
  local group = vim.api.nvim_create_augroup("drive_spec_scratch", {})
  vim.api.nvim_create_autocmd({ "BufNew", "BufAdd", "BufEnter", "BufLeave", "BufWipeout", "BufDelete", "OptionSet", "TextChanged" },
    { group = group, callback = function() fired = fired + 1 end })
  local found_ok, found = pcall(function() return lines(call("buff_read", { find = "pri.*ag", regex = true })) end)
  local created = vim.api.nvim_list_bufs()[#vim.api.nvim_list_bufs()]
  local made, undo = #vim.api.nvim_list_bufs(), vim.fn.undotree(created).seq_last
  local real_search = vim.fn.searchpos
  vim.fn.searchpos = function() error("Keyboard interrupt") end
  local interrupted_ok, interrupted = pcall(call, "buff_read", { find = "hit" })
  vim.fn.searchpos = real_search
  local holding = {}
  for _, listed in ipairs(vim.api.nvim_list_bufs()) do
    if table.concat(vim.api.nvim_buf_get_lines(listed, 0, -1, false), "\n"):find("price", 1, true) then holding[#holding + 1] = listed end
  end
  vim.api.nvim_del_augroup_by_id(group)
  vim.o.magic, vim.o.verbose = magic, verbose
  check(found_ok and found[2] == '@1 "price again"', "a regex reads as magic when the user set nomagic: "
    .. (found_ok and table.concat(found, "|") or tostring(found)))
  check(fired == 0, "searching fires no autocommand: " .. fired)
  check(made == buffers + 1 and #vim.api.nvim_list_bufs() == made and #vim.fn.getbufinfo({ buflisted = 1 }) == listed_count,
    "the first search creates one unlisted buffer and later searches reuse it: "
    .. buffers .. ", " .. made .. ", " .. #vim.api.nvim_list_bufs())
  check(undo == 0, "the scratch buffer keeps no undo history: " .. undo)
  check(#holding == 0, "a failed search leaves no page text in a buffer: " .. table.concat(holding, ","))
  check(not interrupted_ok and interrupted == "straps-buff: the search was interrupted",
    "an interrupt is reported: " .. tostring(interrupted))
end)

it("reuses one scratch buffer, recovers when it is unloaded, and works with nomodifiable", function()
  local text = "price again"
  serve_text(function() return text end)
  call("buff_read", { find = "again" })
  local before = vim.api.nvim_create_buf(false, true)
  call("buff_read", { find = "again" })
  call("buff_read", { find = "again" })
  local after = vim.api.nvim_create_buf(false, true)
  check(after == before + 1, "searches create no buffer once one exists: " .. before .. " then " .. after)
  local scratch = searched_buffer()
  vim.bo[scratch].readonly = true
  call("buff_read", { find = "again" })
  local readonly = vim.bo[scratch].readonly
  vim.cmd("bunload! " .. scratch)
  local modifiable = vim.go.modifiable
  vim.go.modifiable = false
  local ok, out = pcall(call, "buff_read", { find = "again" })
  vim.go.modifiable = modifiable
  check(ok and lines(out)[2] == '@1 "price again"', "a search after the buffer was unloaded, with nomodifiable, works: " .. tostring(out))
  check(not readonly and vim.bo[scratch].buftype == "nofile" and vim.bo[scratch].bufhidden == "hide" and not vim.bo[scratch].swapfile,
    "the reused buffer gets its options back after an unload")
  local kept = {}
  for _, listed in ipairs(vim.api.nvim_list_bufs()) do
    local held = table.concat(vim.api.nvim_buf_get_lines(listed, 0, -1, false), "\n")
    if vim.bo[listed].modified or held:find("price", 1, true) then kept[#kept + 1] = listed end
  end
  check(#kept == 0, "no buffer is left modified or holding page text: " .. table.concat(kept, ","))
  vim.cmd("bwipeout! " .. scratch)
  local real_exec = vim.api.nvim_exec2
  vim.api.nvim_exec2 = function() error("E999: no buffer", 0) end
  local made_ok, made = pcall(call, "buff_read", { find = "again" })
  vim.api.nvim_exec2 = real_exec
  check(not made_ok and made == "straps-buff: the search failed: E999: no buffer",
    "a failed buffer creation is reported: " .. tostring(made))
  local real_call, real_cursor = vim.api.nvim_buf_call, vim.api.nvim_win_set_cursor
  vim.api.nvim_buf_call = function() error("E11: boom", 0) end
  local call_ok, call_error = pcall(call, "buff_read", { find = "again" })
  vim.api.nvim_buf_call = real_call
  vim.api.nvim_win_set_cursor = function() error("Invalid cursor line") end
  local cursor_ok, cursor_error = pcall(call, "buff_read", { find = "again" })
  vim.api.nvim_win_set_cursor = real_cursor
  check(not call_ok and call_error == "straps-buff: the search failed: E11: boom",
    "a failed buffer call is an error: " .. tostring(call_error))
  check(not cursor_ok and cursor_error == "straps-buff: the search failed: Invalid cursor line",
    "an error raised inside the search carries no file position: " .. tostring(cursor_error))
  local bracket_ok, bracket = pcall(call, "buff_read", { find = "[a", regex = true })
  local operator_ok, operator = pcall(call, "buff_read", { find = "\\%s", regex = true })
  check(not bracket_ok and bracket == "straps-buff: find is not a valid Vim regex: E769: Missing ] after [",
    "a regex error carries no format placeholder: " .. tostring(bracket))
  check(not operator_ok and operator:find("'\\%s'", 1, true) ~= nil,
    "a regex error keeps the operator the model typed: " .. tostring(operator))
  vim.api.nvim_buf_delete(before, { force = true })
  vim.api.nvim_buf_delete(after, { force = true })
end)

it("pins the timeout floor, the elapsed comparison, the stop byte, and the note after a budget cut", function()
  local text = "hit a"
  serve_text(function() return text end)
  local real_search, seen = vim.fn.searchpos, nil
  vim.fn.searchpos = function(pattern, flags, stopline, timeout) seen = timeout; return real_search(pattern, flags, stopline, timeout) end
  local floor_ok = pcall(with_clock, 3e9, function() return call("buff_read", { find = "hit" }) end)
  vim.fn.searchpos = real_search
  text = "hit a\nslow\nhit b"
  local quick_ok, quick = pcall(with_slow_search, slow_line, 1.5,
    function() return with_clock(1e3, function() return call("buff_read", { find = "hit" }) end) end)
  local function inside_long_line()
    return vim.api.nvim_get_current_line():find("^hit s") ~= nil and vim.api.nvim_win_get_cursor(0)[2] > 0
  end
  text = "hit a\nhit " .. string.rep("s", 300) .. "\nhit c"
  local stopped_ok, stopped = pcall(with_slow_search, inside_long_line, 1e6,
    function() return with_clock(7e8, function() return call("buff_read", { find = "hit" }) end) end)
  check(floor_ok and seen == 50, "a line searched after the deadline gets the 50 ms floor: " .. tostring(seen))
  check(quick_ok and lines(quick)[4] == '@12 "hit b"' and lines(quick)[5] == nil,
    "a line that finishes under its timeout is not a cut: " .. tostring(quick))
  check(stopped_ok and lines(stopped)[#lines(stopped)]
    == "note: the search stopped after 2 s at byte 7; continue from next, or narrow find",
    "a stop inside a line started with under 1 s left names the line's start: " .. tostring(stopped))
  text = "hit one\nhit two\n" .. string.rep("a", 262144) .. "\nlast hit"
  local cut = lines(call("buff_read", { find = CUT_LINE_FIND, regex = true, limit = 1 }))
  check(cut[3] == resume_line(9) and cut[4] == cut_note(17, 17, "narrow find"),
    "a budget cut before a skippable line does not say next skips it: " .. table.concat(cut, "|"))
end)

it("keeps windows, more rows and notes on character boundaries, and names the cut and buff_evaluate on a truncated miss", function()
  local text = string.rep("x", 300) .. "hit" .. string.rep("y", 116) .. "\195\169" .. string.rep("y", 18) .. "hit" .. string.rep("z", 300)
  serve_text(function() return text end)
  local tail = lines(call("buff_read", { find = "hit" }))
  check(tail[3]:find('^@420 "\226\128\166\195\169') ~= nil, "a tail window starts on a character: " .. table.concat(tail, "|"))
  text = "a" .. string.rep("x", 300) .. "a" .. string.rep("x", 300) .. "a" .. string.rep("x", 300)
  local ends = lines(call("buff_read", { find = [[a\|$]], regex = true }))
  check(#ends == 4 and not table.concat(ends, "|"):find("more matches", 1, true),
    "a line-end match after three windows prints no more row: " .. table.concat(ends, "|"))
  text = "X" .. string.rep("\195\169", 16384) .. "\nnext X"
  local split = lines(call("buff_read", { find = [[X\|\(b.*\)\@<=\%u00e9]], regex = true }))
  local from = tonumber((split[#split] or ""):match("did not search it from byte (%d+);"))
  check(from and text:byte(from) ~= nil and (text:byte(from) < 0x80 or text:byte(from) >= 0xc0),
    "a cut note names the start of a character: " .. table.concat(split, "|"))
  mock.results.read_text = function(request)
    return record(request, { value = { url = "https://site.test/a", title = "Site", text = "short text", truncated = true } })
  end
  local missing = lines(call("buff_read", { find = "absent" }))
  local later = lines(call("buff_read", { find = "absent", offset = 3 }))
  check(missing[2] == "no line matches find; find did not see text past byte 10 (truncated_at_source); "
    .. "buff_page find searches the page rows, and buff_evaluate reads past the cut" and later[2] == missing[2],
    "a miss on cut text names the cut, from any offset, instead of scope=body: "
    .. table.concat(missing, "|") .. " / " .. table.concat(later, "|"))
  local page_miss = call("buff_page", { find = "absent" })
  check(has_line(page_miss, "no line matches find or interactive; long text lines are cut, buff_read find searches up to byte 10, "
    .. "and buff_evaluate reads past it"), "a buff_page miss on a tab whose text was cut names the cut and buff_evaluate: " .. page_miss)
  local first = mock.tabs[#mock.tabs]
  for _, listed in ipairs(mock.tabs) do if listed.url == "https://site.test/a" then first = listed end end
  first.url = "https://site.test/next"
  local moved_miss = call("buff_page", { find = "absent" })
  first.url = "https://site.test/a"
  check(has_line(moved_miss, PAGE_MISS), "a buff_page miss after the tab moved to another URL keeps the buff_read hint: " .. moved_miss)
  local first_token = page_miss:match("tab=(%S+)")
  mock.tabs_error = "listing failed"
  call("buff_read", { tab = first_token, find = "absent" })
  first.url = "https://site.test/next"
  local blind_miss = call("buff_page", { tab = first_token, find = "absent" })
  mock.tabs_error = nil
  first.url = "https://site.test/a"
  check(has_line(blind_miss, PAGE_MISS), "a buff_page miss while the tab listing fails keeps the buff_read hint: " .. blind_miss)
  call("buff_read", { tab = first_token, find = "absent" })
  local second_tab = call("buff_goto", { url = "https://x.test", new_tab = true }):match("tab=(%S+)")
  mock.tabs[#mock.tabs + 1] = { tab = other_tab, url = "https://site.test/a", title = "B" }
  local other_miss = call("buff_page", { tab = second_tab, find = "absent" })
  check(has_line(other_miss, PAGE_MISS), "a buff_page miss on another tab at the same URL keeps the buff_read hint: " .. other_miss)
end)

it("trims whitespace in linear time, blanks invisible-only lines, prints no window twice, and marks a last-byte more row", function()
  local text = "start " .. string.rep("\r", 200000) .. "MARK\nhit"
  serve_text(function() return text end)
  local started = vim.uv.hrtime()
  local carriage = lines(call("buff_read", { find = "hit" }))
  local carriage_ms = (vim.uv.hrtime() - started) / 1e6
  check(carriage[2]:find("^@200012 ") ~= nil and carriage_ms < 1000,
    "a long CR run inside a line costs linear time: " .. carriage_ms .. " ms " .. table.concat(carriage, "|"))
  mock.rows = { row("Other", { role = "button", name = "Go" .. string.rep(" ", 100000) .. "x" }) }
  started = vim.uv.hrtime()
  call("buff_page", {})
  local trimmed_ms = (vim.uv.hrtime() - started) / 1e6
  check(trimmed_ms < 1000, "a long space run in a row name costs linear time: " .. trimmed_ms .. " ms")
  mock.rows = { row("Other", { role = "button", name = "Save \t\n\11\12\r" }) }
  local trimmed = call("buff_page", {})
  check(trimmed:find('button "Save"', 1, true) ~= nil, "trailing tab, LF, VT, FF and CR leave a row name: " .. trimmed)
  text = "intro\n\194\160\nhit  \n\226\128\139\n\226\128\135\226\128\175\239\187\191\226\129\160\227\128\128\nend\n\0"
  local invisible = lines(call("buff_read", { find = "hit", context = 2 }))
  check(invisible[2] == '  @1 "intro"' and invisible[3] == '@10 "hit  "' and invisible[4] == '  @36 "end"'
    and invisible[5] == '  @40 "\\u0000"' and invisible[6] == nil,
    "lines of only space or invisible characters are blank, a NUL line is not, and trailing spaces stay: " .. table.concat(invisible, "|"))
  local blanks = { "\t", "\194\133", "\225\154\128", "\216\156", "\226\129\159", "\226\128\128", "\226\128\138", "\226\128\143",
    "\226\128\168", "\226\129\166", "\226\129\169", "\226\160\128", "\220\143", " \r \r" }
  local shown = {}
  for _, blank in ipairs(blanks) do
    text = "intro\n" .. blank .. "\nhit"
    local around = lines(call("buff_read", { find = "hit", context = 1 }))
    if around[2] ~= '  @1 "intro"' then shown[#shown + 1] = around[2] end
  end
  local hidden = {}
  for _, glyph in ipairs({ "\226\160\129", "\216\128", "\219\157", "\240\145\130\189" }) do
    text = "intro\n" .. glyph .. "\nhit"
    local around = lines(call("buff_read", { find = "hit", context = 1 }))
    if not around[2]:find("^  @7 ") then hidden[#hidden + 1] = around[2] end
  end
  check(#shown == 0 and #hidden == 0, "every blank code point edge is skipped as context, and a braille dot and the visible "
    .. "concatenation marks are not: " .. table.concat(shown, "|") .. " / " .. table.concat(hidden, "|"))
  text = string.rep("x", 240) .. "Q" .. string.rep("x", 153) .. "Q" .. string.rep("x", 5)
  local single = lines(call("buff_read", { find = "q" }))
  check(single[2]:find("^@161 ") ~= nil and single[3] == nil,
    "no window repeats one that reaches the line's end: " .. table.concat(single, "|"))
  text = "a" .. string.rep("x", 300) .. "a" .. string.rep("x", 300) .. "a" .. string.rep("x", 300) .. "a"
  local last = lines(call("buff_read", { find = "a" }))
  check(last[5] == "  more matches in this line: buff_read offset=904 with the same find",
    "a fourth match on the line's last byte gets a more row: " .. table.concat(last, "|"))
end)

it("strips a stack after a whitespace run in linear time and keeps a line that only starts with at", function()
  call("buff_page", {})
  mock.features.refusal_codes = true
  local function click_error(text)
    mock.results.activate = function(request) return failed(request, text, "javascript_exception") end
    local started = vim.uv.hrtime()
    local result = call("buff_act", { ref = "e3", action = "click" })
    return lines(result), (vim.uv.hrtime() - started) / 1e6
  end
  local long, long_ms = click_error("node action failed: Error: boom" .. string.rep("\n", 100000) .. "x")
  local stacked = click_error("node action failed: Error: boom\n\n    at x (y:1:2)\n    at z")
  local plain = click_error("node action failed: Error: boom\nat noon")
  local attribute = click_error("node action failed: Error: boom\n   attribute x")
  mock.results.activate = nil
  check(long_ms < 1000 and long[1]:sub(1, 48) == 'failed click e3: page script threw "boom\\n\\n\\n\\n',
    "a newline run in page error text costs linear time and is kept: " .. long_ms .. " ms " .. long[1]:sub(1, 60))
  check(stacked[1] == 'failed click e3: page script threw "boom"', "a stack after blank lines is stripped: " .. table.concat(stacked, "|"))
  check(plain[1] == 'failed click e3: page script threw "boom\\nat noon"',
    "a line starting with at and no indent is kept: " .. table.concat(plain, "|"))
  check(attribute[1] == 'failed click e3: page script threw "boom\\n   attribute x"',
    "an indented word that starts with at is kept: " .. table.concat(attribute, "|"))
end)

it("searches with Neovim's default cpoptions, reports a failure, and restores the user's cpoptions without an OptionSet event", function()
  local text = "price again"
  serve_text(function() return text end)
  local cpoptions, fired = vim.go.cpoptions, 0
  vim.go.cpoptions = cpoptions .. "S"
  local group = vim.api.nvim_create_augroup("drive_spec_cpoptions", {})
  vim.api.nvim_create_autocmd("OptionSet", { group = group, callback = function() fired = fired + 1 end })
  local results, real_search, default_windows, user_windows, bracket, failed_ok, failure, seen = {}, vim.fn.searchpos, "", "", nil
  local done, problem = pcall(function()
    for index = 1, 3 do
      local ok, result = pcall(function() return lines(call("buff_read", { find = "again" }))[2] end)
      results[index] = tostring(ok) .. " " .. tostring(result)
    end
    text = "h" .. string.rep("a", 298) .. "h" .. string.rep("a", 300) .. "y"
    default_windows = call("buff_read", { find = "h.*y", regex = true })
    vim.cmd("noautocmd set cpoptions=aABeFs_l")
    user_windows = call("buff_read", { find = "h.*y", regex = true })
    text = "tx"
    bracket = lines(call("buff_read", { find = "[\\t]x", regex = true }))[2]
    vim.cmd("noautocmd let &cpoptions = " .. vim.fn.string(cpoptions .. "S"))
    vim.fn.searchpos = function() error("E1: broken", 0) end
    failed_ok, failure = pcall(call, "buff_read", { find = "again" })
    seen = vim.go.cpoptions
  end)
  vim.fn.searchpos = real_search
  vim.api.nvim_del_augroup_by_id(group)
  vim.go.cpoptions = cpoptions
  check(done, "the cpoptions searches raise nothing: " .. tostring(problem))
  local hit = 'true @1 "price again"'
  check(results[1] == hit and results[2] == hit and results[3] == hit,
    "every search succeeds with cpoptions S: " .. table.concat(results, "|"))
  check(#lines(default_windows) == 2 and user_windows == default_windows
    and bracket == "no line matches find; text outside main needs scope=body",
    "the default cpoptions print one window for a match that covers the line, and cpoptions without c and with l "
    .. "leave windows and [\\t] unchanged: " .. user_windows .. " / " .. tostring(bracket))
  check(not failed_ok and failure == "straps-buff: the search failed: E1: broken",
    "a failed search with cpoptions S is an error: " .. tostring(failure))
  check(seen == cpoptions .. "S" and fired == 0, "cpoptions comes back unchanged without OptionSet: " .. seen .. " " .. fired)
end)

it("reports the tab and every element a compact call names, from cached state", function()
  local function targets(name, input) return sessions.targets(buffer, input, name) end
  mock.rows[#mock.rows + 1] = row("Long", { role = "link", name = string.rep("n", 300), url = "https://site.test/" .. string.rep("u", 3000) })
  local page = call("buff_page", {})
  local token = page:match("tab=(b%d+:tab:%d+)")
  local requests = #mock.calls
  local click = targets("buff_act", { ref = "e3", action = "click" })
  check(click.tab.url == "https://site.test/a" and click.tab.title == "Site", "the current tab's page is reported when no tab is given")
  check(click.tab.current == true, "the current tab is marked as current")
  check(click.tab.handle == token, "the current tab carries its session token")
  check(#click.nodes == 1 and vim.deep_equal(click.nodes[1], { handle = "e3", role = "button", name = "Save" }),
    "a ref resolves to its role and name: " .. vim.inspect(click.nodes))
  local steps = targets("buff_act", { tab = token, steps = { { ref = "[e4]", action = "follow" }, { ref = "e1", action = "fill", value = "x" },
    { ref = "e1", action = "submit" }, { ref = "e99", action = "click" } } })
  check(steps.tab.current == nil and steps.tab.handle == token, "a named tab is not marked as current")
  check(#steps.nodes == 2, "each step's ref is reported once and an unknown ref is left out: " .. vim.inspect(steps.nodes))
  check(vim.deep_equal(steps.nodes[1], { handle = "[e4]", role = "link", name = "Docs", url = "https://site.test/docs" }),
    "a link carries the handle as written and its whole URL: " .. vim.inspect(steps.nodes[1]))
  check(steps.nodes[2].handle == "e1" and steps.nodes[2].role == "textbox", "the second step's element follows the first")
  local long = targets("buff_act", { ref = "e6", action = "follow" }).nodes[1]
  check(long.name == string.rep("n", 168) .. " (132 more bytes)", "a cut name states the bytes left out: " .. long.name)
  check(#long.url <= 2048 and long.url:match("^https://site%.test/u+ %(%d+ more bytes%)$") ~= nil, "a cut URL states the bytes left out")
  check(targets("buff_page", {}).nodes == nil and targets("buff_page", {}).tab.handle == token, "a call without refs reports the tab alone")
  check(targets("buff_goto", { url = "https://x.test/", new_tab = true }) == nil, "a call that opens its own tab reports no current tab")
  check(targets("buff_act", { tab = "b1:tab:999", ref = "e3", action = "click" }) == nil, "an unknown tab reports nothing")
  check(targets("buff_operate", { ref = "e3" }) == nil and sessions.targets(buffer, { ref = "e3" }) == nil,
    "refs are read for compact tools only")
  mock.tabs[2] = { tab = other_tab, url = "https://other.test/", title = "Other" }
  check(targets("buff_act", { ref = "e3", action = "click" }).tab.url == "https://site.test/a", "the current tab stays the target with two tabs open")
  local other_token = sessions.get(buffer, package.loaded["buff.api"]):store("tab", other_tab, true)
  local crossed = targets("buff_act", { tab = other_token, ref = "e3", action = "click" })
  check(crossed.tab.url == "https://other.test/", "the named tab is reported instead of the current one")
  check(crossed.nodes == nil, "a ref from another tab's page does not resolve")
  mock.tabs = { mock.tabs[2] }
  local fallback = targets("buff_act", { ref = "e3", action = "click" })
  check(fallback.tab.url == "https://other.test/" and fallback.nodes == nil, "the only open tab is the target after the current tab closed")
  mock.tabs = {}
  check(targets("buff_act", { ref = "e3", action = "click" }) == nil, "nothing is reported when no tab is open")
  mock.tabs_error = "no browser"
  check(targets("buff_act", { ref = "e3", action = "click" }) == nil, "nothing is reported when the tab list fails")
  check(#mock.calls == requests, "resolving targets submits no browser request")
end)

it("resolves targets through fn.browser_targets for the tool the call names", function()
  require("straps-buff").setup()
  call("buff_page", {})
  local found = require("straps.registry").call("fn.browser_targets", buffer, { ref = "e3", action = "click" }, "buff_act")
  check(found ~= nil and found.nodes[1].name == "Save", "the registry entry passes the tool name on")
end)
