local api = { features = {}, version = function() return 1 end }
package.loaded['buff.api'] = api
require('straps').setup({})
local plugin = require('straps-buff')
local sessions = require('straps-buff.session')
local registry = require('straps.registry')
local capture_source
package.loaded['straps.images'] = { register = function() end }
local buf = vim.api.nvim_get_current_buf()
local n = 0
local function check(value, message)
  n = n + 1
  if tonumber(vim.env.STRAPS_BUFF_INVERT) == n then value, message = not value, 'COUNTERFACTUAL=' .. n .. ': ' .. message end
  assert(value, message)
end
teardown(function() print('ASSERTIONS=' .. n) end)
it('keeps the suggestion inert and captures only the independently selected target', function()
  local submitted, complete, taken, discarded, detached, result, guard, label, choices, select_item
  local generation, valid = 1, true
  local browser, tabs, docs = {}, { {}, {} }, { {}, {} }
  local client = {}
  function client:generation() return generation end
  function client:on_observation_disposed() return function() end end
  function client:inspect(q)
    if q.kind == 'tabs' then return {browser = browser, tabs = {{tab = tabs[1]}, {tab = tabs[2], title = '\nsecret title'}}} end
    return {document = docs[q.target.tab == tabs[1] and 1 or 2]}
  end
  function client:screenshot_target_valid(t)
    return valid and t.browser == browser and ((t.tab == tabs[1] and t.document == docs[1]) or (t.tab == tabs[2] and t.document == docs[2]))
  end
  function client:submit(request, cb)
    submitted, complete = request, cb
    return {id = 'only', cancel_observation = function() detached = true end}
  end
  function client:take_screenshot(id) taken = id; return 'fixture' end
  function client:discard_screenshot(id) discarded = id end
  api.client = function() return client end
  plugin.setup()
  check(not registry.get('tool.buff_screenshot'), 'enabled without opt-in')
  check(not pcall(plugin.setup, {screenshot = true}), 'accepted missing feature')
  api.features.screenshot = true
  check(not pcall(plugin.setup, {screenshot = true}) and not registry.get('tool.buff_screenshot'), 'accepted legacy registration or installed suggestion')
  package.loaded['straps.images'].register_command = function(command, source, capture)
    if command == 'StrapsCaptureBrowser' and source == 'browser' then capture_source = capture end
  end
  plugin.setup()
  check(not registry.get('tool.buff_screenshot') and not capture_source, 'registered screenshot surfaces without opt-in')
  plugin.setup({screenshot = true})
  check(registry.call('fn.capability', 'buff_screenshot', {}) == 'agent_tool', 'suggestion inherits a browser grant')
  local s = sessions.get(buf, api)
  local target = {browser = s:store('browser', browser, true), tab = s:store('tab', tabs[1], true), document = s:store('document', docs[1], true)}
  local reply = registry.call('tool.buff_screenshot', {target = target}, {bufnr = buf})
  local suggestion = vim.json.decode(reply)
  check(vim.deep_equal(suggestion.suggested, target) and suggestion.instruction:find(':StrapsCaptureBrowser', 1, true) and not submitted and not taken, 'incorrect suggestion or captured pixels')
  vim.ui.select = function(items, opts, cb) choices, select_item = items, cb end
  local request_valid = true
  local function capture()
    return capture_source(buf, function(bytes, _, g, l) result, guard, label = bytes, g, l end, function() return request_valid end)
  end
  capture()
  check(#choices == 2 and not submitted, 'picker submitted before human selection')
  request_valid = false
  select_item(choices[1])
  check(not submitted, 'expired request launched a capture')
  request_valid = true
  capture()
  select_item(choices[2])
  check(submitted.action == 'screenshot' and submitted.target.browser == browser and submitted.target.tab == tabs[2] and submitted.target.document == docs[2], 'ignored selected document')
  complete({outcome = 'succeeded'})
  vim.wait(1000, function() return guard ~= nil end)
  check(result == 'fixture' and taken == 'only' and guard and guard(), 'one-shot operation not consumed')
  check(label == s:store('tab', tabs[2], true) .. ' / ' .. s:store('document', docs[2], true), 'label contained hostile title or wrong identity')
  valid = false
  check(not guard(), 'document invalidation accepted after capture')
  valid, generation = true, 2
  check(not guard(), 'replacement generation accepted after capture')
  taken, result = nil, nil
  capture()
  select_item(choices[2])
  request_valid = false
  complete({outcome = 'succeeded'})
  vim.wait(1000, function() return discarded ~= nil or taken ~= nil end)
  check(discarded == 'only' and not taken and not result, 'expired in-flight request consumed pixels or failed to discard')
  discarded, request_valid = nil, true
  local cancel = capture()
  select_item(choices[1])
  taken, result = nil, nil
  cancel()
  complete({outcome = 'succeeded'})
  vim.wait(40)
  check(detached and discarded == 'only' and not taken and not result, 'cancelled operation leaked a capture')
end)
