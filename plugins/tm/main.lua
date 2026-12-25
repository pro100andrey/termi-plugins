-- Tasks of the tracker `tm` beside the panes: what waits for you, who is at
-- work on what and in which pane, and agents started on what is ready. A
-- verdict on a review stays yours, in tm itself.
--
-- A reading of tm is a program started, about 0.3 s of a core, so there is one
-- when the panel is shown, when an agent begins or ends its work, and once a
-- minute while one works. With nobody at work nothing of this runs.
local view = require("view")

local store, ui, json = host.storage, host.ui, host.json

local SHOWN = 12 -- seconds between readings of the first project in the panel
local LONG = 60 -- of the others, and with no panel
local LEAST = 15 -- between two readings that nobody waits for
local FOLDERS = 4 -- the new folders looked at in one reading
local AGAIN = 600 -- after that a folder with no project is looked at anew
local ALIASES = 500

-- by its id: {id, name, dir, status, resources, claims, at}
local projects = {}
local panes = {} -- by its id: {id, folder, session, state}
local where = {} -- by the session of its agent: {pane, state}
local badged -- what stands on the panes; nil until this copy has said it
local shown, first -- the panel, and the project it was opened in
local busy, again, later, timer, said_missing

local function tm(folder, ...)
  local got = host.run{argv = {"tm", "--json", ...}, cwd = folder, timeout = 30}
  if got.code == 0 and not got.cut then return json.decode(got.out) end
  return nil, got.out .. got.err
end

-- ------------------------------------------------------------ the panes --

local RANK = {idle = 1, done = 2, working = 3, error = 4, blocked = 5}

local function look()
  panes, where = {}, {}
  for _, p in ipairs(host.call("pane.list").panes) do
    if p.state ~= "exited" then
      panes[p.id] = {id = p.id, folder = p.cwd, session = p.session}
    end
  end
  for _, a in ipairs(host.call("agents.list").panes) do
    local pane = panes[a.pane]
    if pane then
      for _, s in ipairs(a.status or {}) do
        if (RANK[s.state] or 0) > (RANK[pane.state] or 0) then
          pane.state = s.state
        end
      end
      -- the agent's own word, never a guess by the folder
      if a.agent_session then
        where[a.agent_session] = {pane = pane.id, state = pane.state}
      end
    end
  end
end

-- the project of a folder; what was found is kept, and `left` is how many
-- more may be asked for
local function project_of(folder, left)
  if not folder or folder == "" then return nil end
  local known = store.get("folders") or {}
  local found = known[folder]
  if found and (found.id or host.time() - found.at < AGAIN) then
    return found.id and found or nil
  end
  if left and left.n <= 0 then return nil end
  if left then left.n = left.n - 1 end
  local ran, got, why = pcall(tm, folder, "project", "get")
  if not ran then
    -- there is no tm, or no such folder any more
    if not said_missing then print(got) end
    said_missing = true
    return nil
  end
  if not got and not why:find("INVALID_FIELD", 1, true) then
    print("tm project get: " .. why:sub(1, 300))
    return nil
  end
  found = {at = host.time(), id = got and got.id, name = got and got.name,
    dir = got and (got.checkout or folder)}
  -- others may have been found while tm ran
  known = store.get("folders") or {}
  known[folder] = found
  for f, k in pairs(known) do
    if not k.id and host.time() - k.at > AGAIN then known[f] = nil end
  end
  store.set("folders", known)
  return found.id and found or nil
end

-- ---------------------------------------------------------- the readings --

-- tm says a claim and a review by their ids: the names are asked for once
local function learn(p)
  local names = store.get("names") or {}
  local function lacks(list, key)
    for _, t in ipairs(list or {}) do
      if not names[t[key]] then return true end
    end
    return false
  end
  local changed = false
  local function put(task, alias)
    if task and names[task] ~= (alias or "") then
      names[task], changed = alias or "", true
    end
  end
  for _, t in ipairs(p.status.front or {}) do put(t.id, t.alias) end
  for _, q in ipairs(p.status.waiting and p.status.waiting.questions or {}) do
    put(q.task, q.alias)
  end
  if lacks(p.status.claims, "task") then
    local got = tm(p.dir, "sessions") or {}
    for _, role in ipairs(got.roles or {}) do
      for _, s in ipairs(role.sessions or {}) do
        for _, c in ipairs(s.claims or {}) do put(c.task, c.alias) end
      end
    end
  end
  if lacks(p.status.reviews, "id") then
    local got = tm(p.dir, "list", "--status", "inReview") or {}
    for _, t in ipairs(got.tasks or {}) do put(t.id, t.alias) end
  end
  -- one that has none is not asked for again
  for _, c in ipairs(p.status.claims or {}) do
    if not names[c.task] then put(c.task, nil) end
  end
  for _, r in ipairs(p.status.reviews or {}) do
    if not names[r.id] then put(r.id, nil) end
  end
  if changed then
    local n = 0
    for _ in pairs(names) do n = n + 1 end
    store.set("names", n <= ALIASES and names or {})
  end
end

-- what is new since the last reading, also since one before this copy ran
local function tell(p)
  local seen = store.get("seen") or {}
  local before, now, new = seen[p.id], {}, {}
  local names = store.get("names") or {}
  for _, w in ipairs(view.waiting{p}) do
    local key = w.kind .. " " .. (w.question or w.task)
    now[key] = true
    if w.kind ~= "lapsed" and before and not before[key] then
      new[#new + 1] = w
    end
  end
  seen[p.id] = now
  store.set("seen", seen)
  if #new == 1 then
    local w = new[1]
    ui.notice{
      title = view.name(names, w.task, w.title)
        .. (w.kind == "review" and " is to be looked at" or " asks"),
      body = w.text or w.title,
      tone = "waits",
      action = "look",
    }
  elseif #new > 1 then
    ui.notice{title = #new .. " more wait for you", body = p.name,
      tone = "waits", action = "look"}
  end
end

local function claims_of(status)
  local all = {}
  for i, c in ipairs(status.claims or {}) do
    all[i] = c.task .. (c.session or "") .. (c.subagent or "")
  end
  table.sort(all)
  return table.concat(all, " ")
end

local function read(p)
  p.at = host.time()
  local status, why = tm(p.dir, "status")
  if not status then
    print("tm status in " .. p.name .. ": " .. why:sub(1, 300))
    return
  end
  p.status = status
  local claims = claims_of(status)
  -- a resource is taken and given back with a claim
  if claims ~= p.claims then
    local got = tm(p.dir, "resources")
    if got then p.resources, p.claims = got.resources, claims end
  end
  learn(p)
  tell(p)
end

-- the first one is the one the panel was opened in, the rest by their names
local function listed()
  local all = {}
  for _, p in pairs(projects) do
    if p.status then all[#all + 1] = p end
  end
  table.sort(all, function(a, b)
    if (a.id == first) ~= (b.id == first) then return a.id == first end
    if a.name ~= b.name then return a.name < b.name end
    return a.id < b.id
  end)
  return all
end

local function publish()
  local all, names = listed(), store.get("names") or {}
  ui.panel(view.panel(all, names, where))
  ui.status(view.status(all))
  local want = view.badges(all, names, where)
  local said = {}
  for pane, badge in pairs(want) do
    said[pane] = badge.tone .. badge.text
    if not badged or badged[pane] ~= said[pane] then
      -- the pane may have closed by now, or be one too many
      if not pcall(ui.badge, pane, badge) then said[pane] = nil end
    end
  end
  for pane in pairs(badged or store.get("badged") or {}) do
    if not want[pane] and panes[pane] then pcall(ui.badge, pane) end
  end
  badged = said
  store.set("badged", said)
end

-- reads what is due, `least` seconds after it was last read; with the panel
-- shown the projects but the first one wait longer, unless `all` are wanted
local function refresh(least, all)
  if busy then
    again = true
    return
  end
  busy = true
  local ok, why = pcall(function()
    repeat
      again = false
      look()
      local left, here = {n = FOLDERS}, {}
      for _, pane in pairs(panes) do
        local found = project_of(pane.folder, left)
        if found then
          local p = projects[found.id] or {id = found.id}
          p.name, p.dir = found.name, found.dir
          p.works = p.works or pane.state == "working"
          here[found.id] = p
        end
      end
      projects = here
      for id, p in pairs(here) do
        local wait = shown and not all and id ~= first and LONG or least
        if not p.at or host.time() - p.at >= wait then read(p) end
      end
      first = first and here[first] and first or (listed()[1] or {}).id
      publish()
    until not again
  end)
  busy = false
  if not ok then print(why) end
  if timer then host.cancel(timer) end
  timer = nil
  local works = false
  for _, p in pairs(projects) do
    works, p.works = works or p.works, nil
  end
  if shown or works then
    timer = host.after(shown and SHOWN or LONG, function()
      timer = nil
      refresh(0)
    end)
  end
end

-- soon, once for all that happens until then
local function soon(seconds, least)
  if not later then
    later = host.after(seconds, function()
      later = nil
      refresh(least)
    end)
  end
end

host.on("pane.program_status_changed", function() soon(2, LEAST) end)

host.on("panel.shown", function(at)
  shown = true
  local found = at and project_of(at.cwd)
  first = found and found.id
  refresh(0, true)
end)

host.on("panel.hidden", function() shown, first = false, nil end)

-- ----------------------------------------------------------- the actions --

-- what an action is of: the project and the task of its row, else those of
-- the pane it was asked for in
local function target(at)
  local kind, id, task
  if at.row then kind, id, task = view.of(at.row) end
  if id then
    local p = projects[id]
    if not (p and p.status) then
      for _, found in pairs(store.get("folders") or {}) do
        if found.id == id then
          p = {id = id, name = found.name, dir = found.dir}
        end
      end
    end
    if not p then error("this project is in no pane any more", 0) end
    return p, task, kind
  end
  local found = project_of(at.cwd)
  if not found then
    error("this pane is in no project of tm", 0)
  end
  return projects[found.id] or {id = found.id, name = found.name,
    dir = found.dir}
end

local function status_of(p)
  if not p.status then
    local why
    p.status, why = tm(p.dir, "status")
    if not p.status then error("tm did not answer: " .. why:sub(1, 200), 0) end
    learn(p)
  end
  return p.status
end

-- a pane of tm itself, one for each project
local function open(p, at)
  look()
  local open_in = store.get("open") or {}
  local pane = open_in[p.id]
  if not (pane and panes[pane]) then
    pane = host.call("pane.split", {pane = at.pane, dir = "row", cwd = p.dir,
      command = {"tm", "tui"}, label = "tm"}).pane
    open_in[p.id] = pane
    store.set("open", open_in)
  end
  ui.show{pane = pane}
end

local function review(p, r, at)
  local commits = view.commits(r)
  local commit = commits[1]
  if #commits > 1 then
    local rows = {}
    for i, hash in ipairs(commits) do
      rows[i] = {id = hash, title = hash:sub(1, 8)}
    end
    rows[#rows + 1] = {id = "tm", title = "Open tm"}
    commit = ui.pick{title = r.title, rows = rows}
    if not commit then return end
  end
  if commit and commit ~= "tm" then
    ui.diff{commit = commit}
  else
    open(p, at)
  end
end

host.on("action.open", function(at) open((target(at)), at) end)

-- with no row it is of all the projects: a notice names none
host.on("action.look", function(at)
  local waits, chosen
  if at.row then
    local p, task = target(at)
    status_of(p)
    for _, w in ipairs(view.waiting{p}) do
      if w.kind == "review" and w.task == task then chosen = w end
    end
    if not chosen then error("it waits no more", 0) end
  else
    if #listed() == 0 then refresh(0) end
    waits = view.waiting(listed())
    if #waits == 0 then error("nothing waits", 0) end
    chosen = waits[1]
  end
  if waits and #waits > 1 then
    local names, rows = store.get("names") or {}, {}
    for i, w in ipairs(waits) do
      rows[i] = {id = tostring(i), title = view.name(names, w.task, w.title),
        detail = w.project.name .. ": " .. view.said(w)}
    end
    local id = ui.pick{title = "What waits for you", rows = rows}
    if not id then return end
    chosen = waits[tonumber(id)]
  end
  if chosen.kind == "review" then
    review(chosen.project, chosen.review, at)
  else
    open(chosen.project, at)
  end
end)

host.on("action.go", function(at)
  local p, task = target(at)
  look()
  local names, rows, found = store.get("names") or {}, {}, {}
  for _, c in ipairs(status_of(p).claims or {}) do
    local pane = where[c.session]
    if pane and (not task or task == c.task) and not found[c.task] then
      found[c.task] = pane.pane
      rows[#rows + 1] = {id = c.task, detail = c.title,
        title = view.name(names, c.task, c.title)}
    end
  end
  if #rows == 0 then error("no agent here holds it", 0) end
  local id = rows[1].id
  if #rows > 1 then
    id = ui.pick{title = "At work in " .. p.name, rows = rows}
  end
  if id then ui.show{pane = found[id]} end
end)

-- how each agent takes its first words and goes on asking
local WORDS = {agy = {"-i"}, gemini = {"-i"}, opencode = {"--prompt"}}

local function form(p, name)
  local agent = host.settings.get("agent")
  local words = {table.unpack(WORDS[agent] or {})}
  words[#words + 1] = {field = "words"}
  -- a function, as a `%` in the name would mean something in a text
  local take = host.settings.get("words"):gsub("{task}", function()
    return name
  end)
  return {
    title = "Start " .. agent .. " on " .. name,
    submit = "Start",
    fields = {
      {key = "words", type = "text", title = "First words", value = take},
      {key = "model", type = "text", title = "Model",
        value = (store.get("models") or {})[agent] or ""},
      {key = "dir", type = "text", title = "Folder", value = p.dir},
    },
    run = {
      argv = {agent, {when = "model", args = {"--model", {field = "model"}}},
        {when = "words", args = words}},
      cwd = {field = "dir"},
      where = host.settings.get("where"),
    },
  }, agent
end

host.on("action.start", function(at)
  local p, task, kind = target(at)
  if kind ~= "ready" then task = nil end
  local front, why = tm(p.dir, "front")
  if not front then error("tm did not answer: " .. why:sub(1, 200), 0) end
  local rows, name = {}, nil
  for i, t in ipairs(front.front or {}) do
    if t.id == task then name = t.alias or t.id end
    if i <= 200 then
      rows[i] = {id = t.alias or t.id, title = t.alias or t.title,
        detail = t.title}
    end
  end
  if task and not name then error("it is ready no more", 0) end
  if #rows == 0 then error("nothing is ready in " .. p.name, 0) end
  name = name or ui.pick{title = "Start an agent on", rows = rows}
  if not name then return end

  local ask, agent = form(p, name)
  local answer = ui.form(ask)
  if not answer then return end
  local models = store.get("models") or {}
  models[agent] = answer.values.model
  store.set("models", models)

  local new = {cwd = answer.cwd, command = answer.argv, label = name}
  local made
  if answer.where == "background" then
    host.call("session.create", new)
  elseif answer.where == "tab" then
    new.session = at.session
    made = host.call("window.create", new)
  else
    new.pane = at.pane
    new.dir = answer.where == "below" and "column" or "row"
    made = host.call("pane.split", new)
  end
  if made then ui.show{pane = made.pane} end
  soon(5, 0)
end)
